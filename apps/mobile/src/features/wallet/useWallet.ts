/**
 * Wallet data (F7.1 / F7.2).
 *
 * This is a STATEMENT, not a stored-value wallet. CONQR holds no balance —
 * buy-ins and fines are pulled from the user's own bank through the UPI
 * Autopay mandate, and payouts go back out through Razorpay Route. Every
 * figure here is derived from the transaction ledger.
 *
 * There is deliberately no "add money": holding customer funds in India is a
 * Prepaid Payment Instrument and needs an RBI licence.
 */
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { supabase } from '../../lib/supabase';
import type { PayoutRule } from '../pools/draft';

export interface WalletSummary {
  deposited: number;
  fined: number;
  won: number;
  refunded: number;
  owed: number;
  /** Already yours and already queued — waiting only on a destination. */
  awaiting_payout: number;
  /** Winnings and refunds back, minus everything that has left. */
  net: number;
  /** Committed to pools that have not finished yet. */
  in_play: number;
  pools_completed: number;
  pools_active: number;
  pools_eliminated: number;
  win_rate: number | null;
}

export interface PoolPosition {
  pool_id: string;
  pool_name: string;
  emoji: string;
  pool_status: 'pending' | 'active' | 'completed' | 'cancelled';
  my_status: string;
  paid_in: number;
  fines_paid: number;
  fines_owed: number;
  total_pot: number;
  my_rank: number | null;
  members: number;
  payout_rule: PayoutRule;
  /** Net of the 5% platform fee and 18% GST on that fee. An estimate. */
  estimated_payout: number;
  ends_at: string;
}

export type LedgerFilter = 'all' | 'money_in' | 'money_out' | 'fines' | 'payouts' | 'pending';

export interface LedgerRow {
  id: string;
  pool_id: string | null;
  pool_name: string | null;
  emoji: string | null;
  amount: number;
  direction: 'in' | 'out';
  transaction_type: 'deposit' | 'fine' | 'payout' | 'refund' | 'power_up' | 'subscription' | 'platform_fee';
  status: 'pending' | 'succeeded' | 'failed' | 'retry_scheduled' | 'written_off';
  failure_reason: string | null;
  retry_count: number;
  provider_payment_id: string | null;
  utr_number: string | null;
  gst_amount: number | null;
  created_at: string;
  settled_at: string | null;
}

export function useWalletSummary() {
  return useQuery({
    queryKey: ['walletSummary'],
    queryFn: async (): Promise<WalletSummary> => {
      const { data, error } = await supabase.rpc('my_wallet_summary');
      if (error) throw error;
      return data as WalletSummary;
    },
  });
}

export function usePoolPositions() {
  return useQuery({
    queryKey: ['poolPositions'],
    queryFn: async (): Promise<PoolPosition[]> => {
      const { data, error } = await supabase.rpc('my_pool_positions');
      if (error) throw error;
      return (data as PoolPosition[]) ?? [];
    },
  });
}

export function useLedger(filter: LedgerFilter = 'all') {
  return useQuery({
    queryKey: ['ledger', filter],
    queryFn: async (): Promise<LedgerRow[]> => {
      const { data, error } = await supabase.rpc('my_ledger', {
        p_filter: filter,
        p_limit: 100,
        p_before: null,
      });
      if (error) throw error;
      return (data as LedgerRow[]) ?? [];
    },
  });
}

/** What a ledger row is, in one phrase. */
export function ledgerLabel(row: LedgerRow): string {
  switch (row.transaction_type) {
    case 'deposit':
      return 'Buy-in';
    case 'fine':
      return 'Missed day';
    case 'payout':
      return 'Winnings';
    case 'refund':
      return 'Refund';
    case 'power_up':
      return 'Power-up';
    case 'subscription':
      return 'CONQR Pro';
    default:
      return 'Platform fee';
  }
}

export function statusLabel(row: LedgerRow): { text: string; tone: 'ok' | 'warn' | 'bad' | 'muted' } {
  switch (row.status) {
    case 'succeeded':
      return { text: 'Settled', tone: 'ok' };
    case 'pending':
      return { text: 'Scheduled', tone: 'muted' };
    case 'retry_scheduled':
      return { text: `Retrying (${row.retry_count}/3)`, tone: 'warn' };
    case 'failed':
      return { text: 'Needs paying', tone: 'bad' };
    default:
      return { text: 'Written off', tone: 'muted' };
  }
}

export const PAYOUT_RULE_LABEL: Record<PayoutRule, string> = {
  winner_takes_all: 'Winner takes all',
  top_3_split: 'Top 3 split',
  proportional: 'Split by consistency',
};

// ── Money out (F5.8, F5.9) ─────────────────────────────────────────────────
// A payout is written the moment a pool completes, but it cannot be sent until
// the winner says where. That waiting state is not an error, and the UI says
// so rather than showing a failure.

export interface PayoutDestination {
  id: string;
  kind: 'upi' | 'bank';
  handle: string;
  label: string | null;
  is_default: boolean;
  verified_at: string | null;
}

export interface PoolResult {
  ok: boolean;
  settled: boolean;
  final_rank?: number;
  of?: number;
  eligible?: boolean;
  reason?: string;
  gross?: number;
  fee?: number;
  gst?: number;
  net?: number;
  payout_status?: 'pending' | 'succeeded' | 'failed' | 'retry_scheduled' | 'written_off';
  awaiting_destination?: boolean;
}

export function usePayoutDestinations() {
  return useQuery({
    queryKey: ['payoutDestinations'],
    queryFn: async (): Promise<PayoutDestination[]> => {
      const { data, error } = await supabase
        .from('payout_destinations')
        .select('id, kind, handle, label, is_default, verified_at')
        .order('is_default', { ascending: false });
      if (error) throw error;
      return (data as PayoutDestination[]) ?? [];
    },
  });
}

const DESTINATION_ERROR_COPY: Record<string, string> = {
  bad_upi_handle: 'That doesn’t look like a UPI ID. It should read like name@bank.',
  bad_kind: 'Only UPI and bank accounts can receive a payout.',
  bad_handle: 'Enter your UPI ID.',
  not_authenticated: 'Please sign in again.',
};

export function destinationErrorCopy(code: string): string {
  return DESTINATION_ERROR_COPY[code] ?? 'Could not save that. Please try again.';
}

export function useAddPayoutDestination() {
  const qc = useQueryClient();
  return useMutation({
    mutationFn: async (v: { kind: 'upi' | 'bank'; handle: string; label?: string }) => {
      const { data, error } = await supabase.rpc('add_payout_destination', {
        p_kind: v.kind,
        p_handle: v.handle,
        p_label: v.label ?? null,
      });
      if (error) throw error;
      const r = data as { ok: boolean; error?: string };
      if (!r.ok) throw new Error(r.error ?? 'failed');
      return r;
    },
    onSuccess: () => {
      qc.invalidateQueries({ queryKey: ['payoutDestinations'] });
      // A waiting payout can go out as soon as there is somewhere to send it.
      qc.invalidateQueries({ queryKey: ['walletSummary'] });
      qc.invalidateQueries({ queryKey: ['ledger'] });
    },
  });
}

/** What a finished pool paid you, frozen at completion. */
export function usePoolResult(poolId: string | undefined) {
  return useQuery({
    queryKey: ['poolResult', poolId],
    enabled: !!poolId,
    queryFn: async (): Promise<PoolResult | null> => {
      const { data, error } = await supabase.rpc('my_pool_result', { p_pool_id: poolId });
      if (error) throw error;
      return (data as PoolResult) ?? null;
    },
  });
}
