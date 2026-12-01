#!/usr/bin/env node
/**
 * Watermark pipeline harness (F11.1 pass 2).
 *
 * The SQL suites cover the database contract. This covers the parts that
 * only exist over HTTP: storage policies, the Edge Function, and who is
 * allowed to drive it. It talks to the LOCAL stack with real JWTs.
 *
 * Needs: supabase start, pnpm db:reset, and supabase functions serve.
 * Run it against a freshly reset database — it writes check-ins.
 *
 *   pnpm test:pipeline
 */
import { execSync } from 'node:child_process';
import { deflateSync } from 'node:zlib';

const status = JSON.parse(execSync('supabase status -o json', { encoding: 'utf8' }));
const url = status.API_URL;
const anon = status.ANON_KEY;
// ── A minimal PNG encoder, lifted from scripts/seed-images.mjs. ──
function crc32(buf) {
  let c;
  const table = [];
  for (let n = 0; n < 256; n++) {
    c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    table[n] = c >>> 0;
  }
  let crc = 0xffffffff;
  for (const byte of buf) crc = table[(crc ^ byte) & 0xff] ^ (crc >>> 8);
  return (crc ^ 0xffffffff) >>> 0;
}

function chunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length);
  const typeBuf = Buffer.from(type, 'ascii');
  const crcBuf = Buffer.alloc(4);
  crcBuf.writeUInt32BE(crc32(Buffer.concat([typeBuf, data])));
  return Buffer.concat([len, typeBuf, data, crcBuf]);
}

/** A soft diagonal gradient between two RGB colours. */
function gradientPng(size, from, to) {
  const raw = Buffer.alloc(size * (size * 3 + 1));
  let p = 0;
  for (let y = 0; y < size; y++) {
    raw[p++] = 0; // filter: none
    for (let x = 0; x < size; x++) {
      const t = (x / size) * 0.5 + (y / size) * 0.5;
      raw[p++] = Math.round(from[0] + (to[0] - from[0]) * t);
      raw[p++] = Math.round(from[1] + (to[1] - from[1]) * t);
      raw[p++] = Math.round(from[2] + (to[2] - from[2]) * t);
    }
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(size, 0);
  ihdr.writeUInt32BE(size, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 2; // colour type: truecolour
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', ihdr),
    chunk('IDAT', deflateSync(raw, { level: 9 })),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}

const PALETTES = [
  [[46, 53, 59], [26, 31, 36]],
  [[58, 44, 38], [30, 24, 22]],
  [[38, 50, 46], [22, 30, 28]],
  [[48, 42, 58], [26, 23, 34]],
];


// A deterministic high-frequency image: the sharp counterpart to the smooth
// gradient, so the blur measure has something to discriminate between.
function noisyPng(size, seed = 7) {
  let s = seed >>> 0;
  const rnd = () => ((s = (s * 1664525 + 1013904223) >>> 0) / 4294967296);
  const raw = Buffer.alloc(size * (size * 3 + 1));
  let p = 0;
  for (let y = 0; y < size; y++) {
    raw[p++] = 0;
    for (let x = 0; x < size; x++) {
      const checker = ((x >> 1) + (y >> 1)) % 2 === 0 ? 235 : 20;
      const jitter = Math.round(rnd() * 30) - 15;
      const v = Math.max(0, Math.min(255, checker + jitter));
      raw[p++] = v; raw[p++] = v; raw[p++] = v;
    }
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(size, 0);
  ihdr.writeUInt32BE(size, 4);
  ihdr[8] = 8;
  ihdr[9] = 2;
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', ihdr),
    chunk('IDAT', deflateSync(raw, { level: 9 })),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}


const POOL = '900d0001-0000-4000-a000-000000000001';
const AVANISH = '5eed0000-0000-4000-a000-000000000001';

let total = 0;
let fails = 0;
const check = (name, cond, extra = '') => {
  total++;
  console.log(`${cond ? 'PASS' : 'FAIL'}: ${name}${extra ? ' — ' + extra : ''}`);
  if (!cond) fails++;
};

async function signIn(phone) {
  await fetch(`${url}/auth/v1/otp`, {
    method: 'POST',
    headers: { apikey: anon, 'content-type': 'application/json' },
    body: JSON.stringify({ phone }),
  });
  const r = await fetch(`${url}/auth/v1/verify`, {
    method: 'POST',
    headers: { apikey: anon, 'content-type': 'application/json' },
    body: JSON.stringify({ phone, token: '123456', type: 'sms' }),
  });
  const j = await r.json();
  if (!j.access_token) throw new Error('sign-in failed ' + JSON.stringify(j).slice(0, 150));
  return j.access_token;
}

const rpc = async (jwt, fn, body) => {
  const r = await fetch(`${url}/rest/v1/rpc/${fn}`, {
    method: 'POST',
    headers: { apikey: anon, authorization: `Bearer ${jwt}`, 'content-type': 'application/json' },
    body: JSON.stringify(body ?? {}),
  });
  return { status: r.status, body: await r.json().catch(() => null) };
};

const upload = (jwt, bucket, path, bytes, type) =>
  fetch(`${url}/storage/v1/object/${bucket}/${path}`, {
    method: 'POST',
    headers: {
      apikey: anon,
      authorization: `Bearer ${jwt}`,
      'content-type': type,
      'x-upsert': 'true',
    },
    body: bytes,
  });

const callWorker = (jwt, id) =>
  fetch(`${url}/functions/v1/watermark-check-in`, {
    method: 'POST',
    headers: { authorization: `Bearer ${jwt}`, 'content-type': 'application/json' },
    body: JSON.stringify({ check_in_id: id }),
  });

const jwt = await signIn('919800000001');
const png = gradientPng(480, [18, 20, 28], [210, 90, 62]);
const path = `${POOL}/${AVANISH}/${Date.now()}.png`;

const up = await upload(jwt, 'check-ins-raw', path, png, 'image/png');
check('member can upload to check-ins-raw', up.status === 200, `status ${up.status}`);

const direct = await upload(jwt, 'check-ins', `${POOL}/${AVANISH}/sneaky.png`, png, 'image/png');
check('member CANNOT write the published bucket', direct.status >= 400, `status ${direct.status}`);

const peek = await fetch(`${url}/storage/v1/object/check-ins-raw/${path}`, {
  headers: { apikey: anon, authorization: `Bearer ${jwt}` },
});
check('you can read back your OWN original', peek.status === 200, `status ${peek.status}`);

const sub = await rpc(jwt, 'submit_check_in', {
  p_pool_id: POOL,
  p_raw_path: path,
  p_caption: 'pipeline test',
  p_blur_score: 0.9,
  p_client_captured_at: new Date().toISOString(),
});
check('submit accepted', sub.body?.ok === true, JSON.stringify(sub.body).slice(0, 140));
check('it lands pending, not published', sub.body?.image_status === 'pending');
const id = sub.body?.check_in_id;

const bad = await rpc(jwt, 'submit_check_in', {
  p_pool_id: POOL,
  p_raw_path: `${POOL}/5eed0000-0000-4000-a000-000000000002/theirs.png`,
});
check('a raw path in another member folder is refused', bad.body?.error === 'bad_raw_path',
  JSON.stringify(bad.body).slice(0, 90));

const feed = await rpc(jwt, 'pool_feed', { p_pool_id: POOL, p_limit: 40, p_before: null });
const mine = (feed.body ?? []).find((r) => r.id === id);
check('feed reports it processing and hands out no path',
  mine?.image_status === 'pending' && mine?.image_path === null,
  `status=${mine?.image_status} path=${mine?.image_path}`);

const other = await signIn('919800000002');
const stolen = await callWorker(other, id);
check('another member is refused by the worker', stolen.status === 403, `status ${stolen.status}`);

const t0 = Date.now();
const wmj = await (await callWorker(jwt, id)).json();
const elapsed = Date.now() - t0;
check('watermark succeeded', wmj.ok === true, JSON.stringify(wmj).slice(0, 200));
check('a real Laplacian variance came back', typeof wmj.laplacian_variance === 'number',
  `variance=${wmj.laplacian_variance} score=${wmj.blur_score}`);
check(`it is quick enough (${elapsed}ms)`, elapsed < 25000);

const pub = await fetch(`${url}/storage/v1/object/check-ins/${path}`, {
  headers: { apikey: anon, authorization: `Bearer ${jwt}` },
});
const pubBytes = new Uint8Array(await pub.arrayBuffer());
check('members can read the published object', pub.status === 200, `status ${pub.status}`);
check('it is a JPEG, not the PNG that went in',
  pubBytes[0] === 0xff && pubBytes[1] === 0xd8,
  `magic ${pubBytes[0]?.toString(16)}${pubBytes[1]?.toString(16)}`);

const againJ = await (await callWorker(jwt, id)).json();
check('replaying the worker is a no-op', againJ.ok === true && againJ.already === true,
  JSON.stringify(againJ).slice(0, 90));

// A DIFFERENT member posting the identical bytes is reuse. (The same member
// on the same day only ever replaces one row, so there is nothing to compare.)
const priya = await signIn('919800000002');
const PRIYA = '5eed0000-0000-4000-a000-000000000002';
const path2 = `${POOL}/${PRIYA}/${Date.now() + 1}.png`;
await upload(priya, 'check-ins-raw', path2, png, 'image/png');
const sub2 = await rpc(priya, 'submit_check_in', {
  p_pool_id: POOL,
  p_raw_path: path2,
  p_caption: 'someone else photo',
  p_blur_score: 0.9,
  p_client_captured_at: new Date().toISOString(),
});
const id2 = sub2.body?.check_in_id;
check('second member submitted', sub2.body?.ok === true, JSON.stringify(sub2.body).slice(0, 110));
const wm2j = await (await callWorker(priya, id2)).json();
check('byte-identical reuse is detected', !!wm2j.duplicate_of, JSON.stringify(wm2j).slice(0, 170));

const q = await rpc(jwt, 'moderation_queue', { p_kind: 'check_in' });
const flagged = (q.body ?? []).find((r) => r.id === id2);
check('reuse reaches the moderation queue with nobody reporting it',
  !!flagged && flagged.reasons?.includes('duplicate_image') && flagged.report_count === 0,
  flagged ? `reasons=${flagged.reasons} reports=${flagged.report_count}` : 'not in queue');

// The blur measure has to actually discriminate, or it is theatre.
const rahul = await signIn('919800000003');
const RAHUL = '5eed0000-0000-4000-a000-000000000003';
const sharp = noisyPng(480);
const path3 = `${POOL}/${RAHUL}/${Date.now() + 2}.png`;
await upload(rahul, 'check-ins-raw', path3, sharp, 'image/png');
const sub3 = await rpc(rahul, 'submit_check_in', {
  p_pool_id: POOL, p_raw_path: path3, p_blur_score: 0.5,
  p_client_captured_at: new Date().toISOString(),
});
const wm3j = await (await callWorker(rahul, sub3.body?.check_in_id)).json();
check('a sharp image measures far sharper than a smooth one',
  wm3j.laplacian_variance > 200 && wm3j.blur_score < 0.5,
  `sharp variance=${wm3j.laplacian_variance} score=${wm3j.blur_score} vs smooth variance=${wmj.laplacian_variance} score=${wmj.blur_score}`);


// ── F11.2: the perceptual hash, on real pixels ─────────────────────────────
// The SQL suite proves the matching logic with synthetic hashes. This proves
// the hash function itself: the same scene re-encoded has completely
// different bytes, and must still land within a few bits.
check('the worker returns a perceptual hash', typeof wm3j.phash === 'string' && wm3j.phash !== '0',
  `phash=${wm3j.phash}`);

// Posted by a DIFFERENT member of the same pool: the same checkerboard scene
// with different per-pixel noise, which is the analogue of one photo re-saved
// at another compression quality and passed between two people.
// (Not kabir — he is delinquent in the seed, which correctly refuses him.)
const reSaved = noisyPng(480, 11);
const path4 = `${POOL}/${PRIYA}/${Date.now() + 3}.png`;
await upload(priya, 'check-ins-raw', path4, reSaved, 'image/png');
const sub4 = await rpc(priya, 'submit_check_in', {
  p_pool_id: POOL, p_raw_path: path4, p_blur_score: 0.5,
  p_client_captured_at: new Date().toISOString(),
  p_device_id: 'install-shared-pipeline',
});
check('the re-encode was accepted', sub4.body?.ok === true, JSON.stringify(sub4.body).slice(0, 120));
const wm4j = await (await callWorker(priya, sub4.body?.check_in_id)).json();

check('a re-encode has a completely different SHA-256', wm4j.sha256 !== wm3j.sha256,
  `${String(wm3j.sha256).slice(0, 10)} vs ${String(wm4j.sha256).slice(0, 10)}`);
check('the byte hash therefore does NOT catch it', !wm4j.duplicate_of);
check('but the perceptual hash does', !!wm4j.near_duplicate_of,
  `near=${wm4j.near_duplicate_of} distance=${wm4j.hamming_distance}`);
check('at a small Hamming distance', (wm4j.hamming_distance ?? 99) <= 10,
  `distance=${wm4j.hamming_distance} of 64`);

// And the negative control: a wholly different image must not match it.
const gq = await rpc(jwt, 'moderation_queue', { p_kind: 'check_in' });
const smoothRow = (gq.body ?? []).find((r) => r.id === id);
check('a genuinely different photo is not dragged in as a near-duplicate',
  !smoothRow || !smoothRow.near_duplicate_of,
  smoothRow ? `near=${smoothRow.near_duplicate_of}` : 'not flagged at all');

const nearRow = (gq.body ?? []).find((r) => r.id === sub4.body?.check_in_id);
check('the re-encode reaches a moderator unreported, labelled as such',
  !!nearRow && nearRow.reasons?.includes('near_duplicate_image') && nearRow.report_count === 0,
  nearRow ? `reasons=${nearRow.reasons}` : 'not in queue');
check('with the distance attached for the human to weigh',
  (nearRow?.hamming_distance ?? null) !== null, `d=${nearRow?.hamming_distance}`);

// The device id is a claim the client sends; the queue surfaces how many
// OTHER members of the pool share it.
check('the queue reports shared installs', nearRow?.shared_device_with !== undefined,
  `shared_device_with=${nearRow?.shared_device_with}`);

console.log(fails === 0 ? `
Green: ${total} checks` : `
${fails} of ${total} FAILED`);
process.exit(fails === 0 ? 0 : 1);
