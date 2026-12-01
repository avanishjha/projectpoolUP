/**
 * watermark-check-in (F11.1, pass 2)
 *
 * Takes the raw photo a member uploaded to the private `check-ins-raw`
 * bucket, and produces the only version anyone else will ever see:
 *
 *   1. SHA-256 of the RAW bytes — hashing the stamped output would be useless
 *      for duplicate detection, because the stamp embeds a timestamp.
 *   2. A real blur measure (Laplacian variance), replacing the client's
 *      compressed-size proxy.
 *   3. The stamp itself: pool, pool-local date, server time, @handle, and the
 *      liveness challenge if one was issued that day.
 *   4. Publish to `check-ins`, which members can read and nobody can write.
 *
 * This is NOT on the critical path. The check-in already counted when
 * submit_check_in returned; if this fails the photo shows as processing, the
 * sweeper retries, and nobody is fined for an outage.
 *
 * Callable two ways, and it checks which:
 *   - a member's JWT, right after their own submit (the fast path), or
 *   - the service role, from the retry sweeper.
 */
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.45.4';
import { Image } from 'https://deno.land/x/imagescript@1.3.0/mod.ts';
import { drawText, measure } from '../_shared/font.ts';

const SUPABASE_URL = Deno.env.get('SUPABASE_URL')!;
const SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;

const RAW_BUCKET = 'check-ins-raw';
const PUB_BUCKET = 'check-ins';

const admin = createClient(SUPABASE_URL, SERVICE_KEY, {
  auth: { persistSession: false, autoRefreshToken: false },
});

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json' },
  });
}

async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', bytes);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

const luma = (px: number) =>
  0.299 * ((px >> 24) & 0xff) + 0.587 * ((px >> 16) & 0xff) + 0.114 * ((px >> 8) & 0xff);

/**
 * dHash (F11.2): 9x8 grayscale, then one bit per horizontal gradient.
 *
 * This is what catches the cheat the SHA-256 cannot — a photo re-saved,
 * re-compressed or lightly cropped has completely different bytes but nearly
 * the same gradients, so the hashes stay a handful of bits apart.
 *
 * Returned as a SIGNED 64-bit value because that is what a Postgres bigint
 * holds; the comparison is bitwise either way.
 */
function dHash(img: Image): bigint {
  const small = img.clone().resize(9, 8);
  let bits = 0n;
  for (let y = 0; y < 8; y++) {
    for (let x = 0; x < 8; x++) {
      const left = luma(small.getPixelAt(x + 1, y + 1));
      const right = luma(small.getPixelAt(x + 2, y + 1));
      bits = (bits << 1n) | (left > right ? 1n : 0n);
    }
  }
  return BigInt.asIntN(64, bits);
}

/**
 * Laplacian variance on a downscaled grayscale copy — the standard sharpness
 * measure, and a real one this time.
 *
 * The 0..1 score it returns is a CALIBRATION, not a measurement: variance is
 * unbounded and scene-dependent, so the mapping below is a judgement call
 * tuned to phone photos, and is only meant to separate obviously-smeared from
 * everything else. The raw variance is what a moderator should argue about.
 */
function blurScore(img: Image): { score: number; variance: number } {
  const target = 256;
  const small = img.width > target ? img.clone().resize(target, Image.RESIZE_AUTO) : img.clone();
  const w = small.width;
  const h = small.height;

  const gray = new Float64Array(w * h);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const px = small.getPixelAt(x + 1, y + 1);
      const r = (px >> 24) & 0xff;
      const g = (px >> 16) & 0xff;
      const b = (px >> 8) & 0xff;
      gray[y * w + x] = 0.299 * r + 0.587 * g + 0.114 * b;
    }
  }

  let sum = 0;
  let sumSq = 0;
  let n = 0;
  for (let y = 1; y < h - 1; y++) {
    for (let x = 1; x < w - 1; x++) {
      const lap =
        4 * gray[y * w + x]! -
        gray[(y - 1) * w + x]! -
        gray[(y + 1) * w + x]! -
        gray[y * w + x - 1]! -
        gray[y * w + x + 1]!;
      sum += lap;
      sumSq += lap * lap;
      n++;
    }
  }
  if (n === 0) return { score: 0, variance: 0 };

  const mean = sum / n;
  const variance = sumSq / n - mean * mean;

  // Anchored on the conventional "variance < 100 is blurry" threshold:
  // 1/(1 + v/100) gives 1.0 at a flat image, 0.5 at v=100, and tails off
  // instead of saturating — a first pass used 1 - v/300, which pinned every
  // real photo at 0 because a sharp phone photo measures in the thousands.
  const score = 1 / (1 + variance / 100);
  return { score: Number(score.toFixed(2)), variance: Math.round(variance) };
}

function istParts(d: Date, timeZone: string) {
  const fmt = new Intl.DateTimeFormat('en-GB', {
    timeZone,
    day: '2-digit',
    month: 'short',
    year: 'numeric',
    hour: '2-digit',
    minute: '2-digit',
    hour12: false,
  });
  const p = Object.fromEntries(fmt.formatToParts(d).map((x) => [x.type, x.value]));
  return {
    date: `${p.day} ${String(p.month).toUpperCase()} ${p.year}`,
    time: `${p.hour}:${p.minute}`,
  };
}

/** Burn the stamp into the bottom of the image, in place. */
function stamp(img: Image, lines: string[]): void {
  const w = img.width;
  const h = img.height;
  const scale = Math.max(2, Math.round(w / 300));
  const pad = Math.round(6 * scale);
  const lineH = measure('A', scale).height;
  const gap = Math.round(lineH * 0.45);
  const barH = pad * 2 + lines.length * lineH + (lines.length - 1) * gap;
  const barTop = Math.max(0, h - barH);

  // A darkened band rather than a flat fill, so the photo still shows through
  // and the stamp cannot be mistaken for part of the scene.
  for (let y = barTop; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const px = img.getPixelAt(x + 1, y + 1);
      const r = Math.round(((px >> 24) & 0xff) * 0.32);
      const g = Math.round(((px >> 16) & 0xff) * 0.32);
      const b = Math.round(((px >> 8) & 0xff) * 0.32);
      img.setPixelAt(x + 1, y + 1, (r << 24) | (g << 16) | (b << 8) | 0xff);
    }
  }

  const white = 0xffffffff;
  const dim = 0xd6d6e0ff;
  lines.forEach((line, i) => {
    const y = barTop + pad + i * (lineH + gap);
    drawText(line, pad, y, scale, (px, py) => {
      if (px < 0 || py < 0 || px >= w || py >= h) return;
      img.setPixelAt(px + 1, py + 1, i === 0 ? white : dim);
    });
  });
}

Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ ok: false, error: 'method_not_allowed' }, 405);

  let checkInId: string;
  try {
    const body = await req.json();
    checkInId = String(body.check_in_id ?? '');
    if (!checkInId) return json({ ok: false, error: 'check_in_id_required' }, 400);
  } catch {
    return json({ ok: false, error: 'bad_body' }, 400);
  }

  const { data: ci, error: ciErr } = await admin
    .from('check_ins')
    .select('id, user_id, pool_id, raw_path, checkin_date, liveness_prompt, image_status')
    .eq('id', checkInId)
    .maybeSingle();

  if (ciErr) return json({ ok: false, error: ciErr.message }, 500);
  if (!ci) return json({ ok: false, error: 'not_found' }, 404);

  // Who is asking. The service role is the sweeper; anyone else must own the
  // row. A member must never be able to drive processing of someone else's
  // photo, even though the work itself is harmless.
  const authHeader = req.headers.get('Authorization') ?? '';
  const token = authHeader.replace(/^Bearer\s+/i, '');
  const isService = token === SERVICE_KEY;
  if (!isService) {
    const { data: who } = await admin.auth.getUser(token);
    if (!who?.user || who.user.id !== ci.user_id) {
      return json({ ok: false, error: 'forbidden' }, 403);
    }
  }

  if (ci.image_status === 'ready') return json({ ok: true, already: true });
  if (!ci.raw_path) return json({ ok: false, error: 'no_raw_path' }, 409);

  try {
    const { data: blob, error: dlErr } = await admin.storage.from(RAW_BUCKET).download(ci.raw_path);
    if (dlErr || !blob) throw new Error(`download: ${dlErr?.message ?? 'missing'}`);
    const raw = new Uint8Array(await blob.arrayBuffer());
    if (raw.byteLength === 0) throw new Error('empty raw object');

    const sha = await sha256Hex(raw);

    const img = await Image.decode(raw);
    const { score, variance } = blurScore(img);
    const phash = dHash(img);

    const [{ data: pool }, { data: user }] = await Promise.all([
      admin.from('pools').select('name, timezone').eq('id', ci.pool_id).single(),
      admin.from('users').select('username').eq('id', ci.user_id).single(),
    ]);

    const tz = pool?.timezone ?? 'Asia/Kolkata';
    const now = istParts(new Date(), tz);
    const lines = [
      String(pool?.name ?? 'CONQR'),
      `${now.date} · ${now.time} IST · @${user?.username ?? 'MEMBER'}`,
    ];
    if (ci.liveness_prompt) lines.push(`ASKED: ${ci.liveness_prompt}`);

    stamp(img, lines);
    const out = await img.encodeJPEG(82);

    const { error: upErr } = await admin.storage
      .from(PUB_BUCKET)
      .upload(ci.raw_path, out, { contentType: 'image/jpeg', upsert: true });
    if (upErr) throw new Error(`upload: ${upErr.message}`);

    const { data: done, error: rpcErr } = await admin.rpc('complete_check_in_image', {
      p_check_in_id: ci.id,
      p_image_path: ci.raw_path,
      p_sha256: sha,
      p_blur_score: score,
      // A string, not a number: a 64-bit hash does not survive a JS double.
      p_phash: phash.toString(),
      // EXIF was recorded at submit time from the device's own claim; passing
      // null here keeps it. Nothing server-side can verify it — the client
      // compresses before upload, which strips it.
      p_exif: null,
      // No classifier is wired. Unconfigured means no score, which means the
      // NSFW path below stays dormant rather than guessing.
      p_nsfw_score: null,
    });
    if (rpcErr) throw new Error(`complete: ${rpcErr.message}`);

    return json({
      ok: true,
      sha256: sha,
      blur_score: score,
      laplacian_variance: variance,
      phash: phash.toString(),
      duplicate_of: (done as { duplicate_of?: string | null })?.duplicate_of ?? null,
      near_duplicate_of: (done as { near_duplicate_of?: string | null })?.near_duplicate_of ?? null,
      hamming_distance: (done as { hamming_distance?: number | null })?.hamming_distance ?? null,
      bytes: out.byteLength,
    });
  } catch (e) {
    const reason = e instanceof Error ? e.message : String(e);
    await admin.rpc('fail_check_in_image', { p_check_in_id: ci.id, p_reason: reason });
    // 200 on purpose: the sweeper reads the recorded attempt count, and a
    // retry storm from the client would not help anything here.
    return json({ ok: false, error: reason });
  }
});
