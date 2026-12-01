/**
 * An install-scoped id, sent with every check-in (F11.2).
 *
 * This is NOT a device fingerprint and is not labelled as one anywhere a
 * moderator reads it. It is a UUID in AsyncStorage: a reinstall resets it, and
 * anyone who wants to defeat it can. What it catches is the ordinary case —
 * two accounts checking in from one phone in the same pool — which is worth
 * putting in front of a human.
 *
 * A harder id would mean a native module, and the app is pinned to Expo Go
 * until the first custom native dependency (see apps/mobile/AGENTS.md).
 */
import AsyncStorage from '@react-native-async-storage/async-storage';
import * as Crypto from 'expo-crypto';

const KEY = 'conqr.install.id';

let cached: string | null = null;

export async function getInstallId(): Promise<string | null> {
  if (cached) return cached;
  try {
    const stored = await AsyncStorage.getItem(KEY);
    if (stored) {
      cached = stored;
      return stored;
    }
    const fresh = Crypto.randomUUID();
    await AsyncStorage.setItem(KEY, fresh);
    cached = fresh;
    return fresh;
  } catch {
    // Storage can be unavailable. A missing id must never block a check-in —
    // it is a signal, and the day is what matters.
    return null;
  }
}
