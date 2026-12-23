// The Devices page's logic, free of the DOM so its tests run in Node.

/** The Mac app's pairing link. The app names both hosts and asks before it does anything. */
export const MAC_SCHEME = 'humanwareos-mac';
/** The iOS app's pairing link, drawn as a QR code. The app does not register it: it only reads it from its own scanner. The Swift side is `PrivateNetworkPairing.scheme`. */
export const PHONE_SCHEME = 'humanwareos-ios';

const httpsUrl = (value) => {
  let url;
  try { url = new URL(value); } catch { return null; }
  return url.protocol === 'https:' && !url.username && !url.password ? url : null;
};

/**
 * `humanwareos-mac://pair?url=<https pairing address>&capture=<https capture address>&ticket=<ticket>`,
 * or null unless both addresses are https and the ticket is well formed.
 */
export function pairingLink(pairUrl, ticket, captureUrl, scheme = MAC_SCHEME) {
  const url = httpsUrl(pairUrl), capture = httpsUrl(captureUrl);
  if (!url || !capture || !/^[A-Za-z0-9_-]{43}$/.test(String(ticket))) return null;
  return `${scheme}://pair?${new URLSearchParams({url: url.href, capture: capture.href, ticket})}`;
}

/** Time left before a ticket expires, as `m:ss`, or null once it has. */
export function timeLeft(expiresAt, now = Date.now()) {
  const seconds = Math.ceil((expiresAt - now) / 1000);
  if (!Number.isFinite(seconds) || seconds <= 0) return null;
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`;
}

const when = (iso, locale) => iso ? new Intl.DateTimeFormat(locale, {dateStyle: 'medium', timeStyle: 'short'}).format(new Date(iso)) : null;

/** One row per device, in the order the service sends them (active first, newest first). */
export function rows(devices, locale = undefined) {
  return (devices ?? []).map((device) => ({
    id: device.id,
    name: device.name,
    detail: [device.model, `Paired ${when(device.pairedAt, locale)}`,
      device.lastCaptureAt ? `Last capture ${when(device.lastCaptureAt, locale)}` : 'No captures yet'].join(' · '),
    revoked: device.revokedAt ? `Revoked ${when(device.revokedAt, locale)}` : null,
  }));
}

/** The question Revoke asks first. */
export const revokeQuestion = (name) => `Revoke ${name}? Its next capture will be refused, and it has to be paired again to send.`;
