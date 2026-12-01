/**
 * Check-in submission + today's state (migrations 0014, 0020, 0034).
 *
 * The liveness prompt is NOT sent from here any more. The server issues it,
 * persists it per pool/user/day and attaches it itself — a prompt the client
 * could choose is a prompt a cheat could re-roll or omit. Ask for it with
 * `useCheckInChallenge` before opening the camera; the submit RPC has no
 * parameter for it at all.
 */
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { supabase } from '../../lib/supabase';
import { checkInPath } from './image';
import { getInstallId } from './device';

export interface TodayCheckIn {
  checked_in: boolean;
  check_in_id: string | null;
  image_path: string | null;
  image_status: 'pending' | 'ready' | 'failed' | null;
  caption: string | null;
  created_at: string | null;
}

export function useTodayCheckIn(poolId: string | undefined) {
  return useQuery({
    queryKey: ['checkInToday', poolId],
    enabled: !!poolId,
    queryFn: async (): Promise<TodayCheckIn | null> => {
      const { data, error } = await supabase.rpc('my_check_in_today', { p_pool_id: poolId });
      if (error) throw error;
      return (data as TodayCheckIn) ?? null;
    },
  });
}

export interface CheckInChallenge {
  ok: boolean;
  error?: string;
  /** What the server is asking of you today, or null for an unchallenged day. */
  prompt: string | null;
  issued_at: string;
  checkin_date: string;
  window_open: boolean;
  window_start_utc: number | null;
  deadline_at: string;
  deadline_passed: boolean;
  day_already_judged: boolean;
  already_checked_in: boolean;
  replacements_left: number;
}

/** Ask the server what it wants BEFORE the camera opens. */
export function useCheckInChallenge(poolId: string | undefined) {
  return useQuery({
    queryKey: ['checkInChallenge', poolId],
    enabled: !!poolId,
    // The deadline is a moving target; do not serve a stale one.
    staleTime: 30_000,
    queryFn: async (): Promise<CheckInChallenge | null> => {
      const { data, error } = await supabase.rpc('check_in_challenge', { p_pool_id: poolId });
      if (error) throw error;
      return (data as CheckInChallenge) ?? null;
    },
  });
}

export interface SubmitArgs {
  poolId: string;
  userId: string;
  base64: string;
  caption: string;
  blurScore: number | null;
  capturedAt: Date;
  /**
   * What the camera said about the capture. A CLAIM: the compression step
   * strips EXIF before upload, so nothing server-side can verify it. It is
   * shown to moderators as a label and never gates anything.
   */
  exif: Record<string, unknown> | null;
}

export interface SubmitResult {
  checkInId: string;
  replaced: boolean;
  currentStreak: number;
  poolName: string;
}

const SUBMIT_ERROR_COPY: Record<string, string> = {
  not_authenticated: 'Please sign in again.',
  pool_not_found: 'This pool no longer exists.',
  pool_not_active: 'This pool isn’t running yet.',
  not_a_member: 'You’re not a member of this pool.',
  membership_eliminated: 'You’ve been eliminated from this pool.',
  membership_pending: 'Your membership isn’t active yet.',
  membership_delinquent: 'Clear your pending fines to check in.',
  window_not_open: 'The check-in window hasn’t opened yet today.',
  deadline_passed: 'Today’s deadline has passed. Tomorrow starts fresh.',
  account_suspended: 'Your account is suspended. You can’t check in right now.',
  account_banned: 'This account has been closed.',
  day_already_judged: 'Today has already been counted. Nothing can change it now.',
  rate_limited: 'Too many attempts. Give it an hour.',
  too_many_replacements: 'You’ve already swapped today’s photo as often as allowed.',
  buy_in_unpaid: 'Pay your buy-in first — you’re not in the pot yet.',
  not_started: 'This pool hasn’t started yet.',
  pool_ended: 'This pool has finished.',
};

export function submitErrorCopy(code: string): string {
  return SUBMIT_ERROR_COPY[code] ?? 'Could not post your check-in. Please try again.';
}

export function useSubmitCheckIn() {
  const queryClient = useQueryClient();

  return useMutation({
    mutationFn: async (args: SubmitArgs): Promise<SubmitResult> => {
      const path = checkInPath(args.poolId, args.userId);

      // The photo goes to the RAW bucket, which nobody else can read. The
      // stamped copy in `check-ins` is written by the watermark worker and
      // by nothing else — members have no write access to it at all.
      const bytes = Uint8Array.from(atob(args.base64), (c) => c.charCodeAt(0));
      if (bytes.byteLength === 0) throw new Error('empty_image');
      const { error: upErr } = await supabase.storage
        .from('check-ins-raw')
        .upload(path, bytes.buffer, { contentType: 'image/jpeg', upsert: true });
      if (upErr) throw new Error(upErr.message);

      const { data, error } = await supabase.rpc('submit_check_in', {
        p_pool_id: args.poolId,
        p_raw_path: path,
        p_caption: args.caption.trim() || null,
        p_blur_score: args.blurScore,
        p_client_captured_at: args.capturedAt.toISOString(),
        p_exif: args.exif,
        p_device_id: await getInstallId(),
      });
      if (error) throw new Error(error.message);

      const result = data as {
        ok: boolean;
        error?: string;
        check_in_id?: string;
        replaced?: boolean;
        current_streak?: number;
        pool_name?: string;
      };
      if (!result.ok) throw new Error(result.error ?? 'unknown');

      // Ask the worker to stamp it now, so the photo is usually ready before
      // the success screen settles. Deliberately not awaited for success: the
      // day has ALREADY counted, and a worker that is down must never turn a
      // completed check-in into an error. The sweeper retries either way.
      void supabase.functions
        .invoke('watermark-check-in', { body: { check_in_id: result.check_in_id } })
        .catch(() => undefined);

      return {
        checkInId: result.check_in_id!,
        replaced: !!result.replaced,
        currentStreak: result.current_streak ?? 0,
        poolName: result.pool_name ?? '',
      };
    },
    onSuccess: (_r, args) => {
      queryClient.invalidateQueries({ queryKey: ['checkInToday', args.poolId] });
      queryClient.invalidateQueries({ queryKey: ['checkInChallenge', args.poolId] });
      queryClient.invalidateQueries({ queryKey: ['poolDetail', args.poolId] });
      queryClient.invalidateQueries({ queryKey: ['poolLeaderboard', args.poolId] });
    },
  });
}
