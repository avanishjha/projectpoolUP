/**
 * Where winnings go (F5.8).
 *
 * This only earns its place on the screen when it matters: you have money
 * waiting, or you have told us where to send it. A member who has never won
 * anything should not be asked for bank details.
 *
 * A payout with no destination is NOT a failure and is never styled as one.
 * The money is already yours and already queued; we simply do not know where
 * to put it.
 */
import { useState } from 'react';
import { StyleSheet, View } from 'react-native';
import { toast } from '../../stores/toastStore';
import {
  Button,
  formatINR,
  GlassCard,
  haptic,
  Input,
  space,
  Text,
  useTheme,
} from '../../ui';
import {
  destinationErrorCopy,
  useAddPayoutDestination,
  usePayoutDestinations,
} from './useWallet';

export function PayoutDestinationCard({ awaiting }: { awaiting: number }) {
  const theme = useTheme();
  const destinations = usePayoutDestinations();
  const add = useAddPayoutDestination();

  const [open, setOpen] = useState(false);
  const [handle, setHandle] = useState('');

  const existing = destinations.data ?? [];
  const hasAny = existing.length > 0;

  // Nothing waiting and nothing saved: this card has nothing to say yet.
  if (!hasAny && awaiting <= 0) return null;

  const save = async () => {
    try {
      await add.mutateAsync({ kind: 'upi', handle: handle.trim() });
      haptic.success();
      setOpen(false);
      setHandle('');
      toast.success('Saved', 'Your winnings will land there.');
    } catch (e) {
      haptic.error();
      toast.error(destinationErrorCopy(e instanceof Error ? e.message : ''));
    }
  };

  return (
    <GlassCard tone={awaiting > 0 && !hasAny ? 'shame' : 'default'}>
      <View style={{ gap: space.sm }}>
        <View>
          <Text variant="bodyMedium">
            {awaiting > 0 && !hasAny
              ? `${formatINR(awaiting)} is waiting for you`
              : 'Where your winnings go'}
          </Text>
          <Text variant="footnote" color="secondary" style={{ marginTop: 2 }}>
            {awaiting > 0 && !hasAny
              ? 'We just need a UPI ID to send it to. Nothing is lost — it stays queued.'
              : 'Winnings and refunds are sent here.'}
          </Text>
        </View>

        {existing.map((d) => (
          <View
            key={d.id}
            style={{
              flexDirection: 'row',
              alignItems: 'center',
              gap: space.sm,
              paddingTop: space.xs,
              borderTopWidth: StyleSheet.hairlineWidth,
              borderTopColor: theme.glassBorder,
            }}
          >
            <View style={{ flex: 1 }}>
              <Text variant="footnote">{d.handle}</Text>
              {d.is_default ? (
                <Text variant="caption" color="muted" style={{ marginTop: 1 }}>
                  Default
                </Text>
              ) : null}
            </View>
          </View>
        ))}

        {open ? (
          <View style={{ gap: space.sm }}>
            <Input
              value={handle}
              onChangeText={setHandle}
              placeholder="yourname@bank"
              autoCapitalize="none"
              autoCorrect={false}
              accessibilityLabel="Your UPI ID"
            />
            <View style={{ flexDirection: 'row', gap: space.sm }}>
              <View style={{ flex: 1 }}>
                <Button
                  label="Cancel"
                  variant="ghost"
                  onPress={() => {
                    haptic.tap();
                    setOpen(false);
                  }}
                />
              </View>
              <View style={{ flex: 1 }}>
                <Button
                  label="Save"
                  disabled={handle.trim().length < 3 || add.isPending}
                  loading={add.isPending}
                  onPress={save}
                />
              </View>
            </View>
          </View>
        ) : (
          <Button
            label={hasAny ? 'Add another' : 'Add your UPI ID'}
            variant={hasAny ? 'ghost' : 'primary'}
            onPress={() => {
              haptic.tap();
              setOpen(true);
            }}
          />
        )}
      </View>
    </GlassCard>
  );
}
