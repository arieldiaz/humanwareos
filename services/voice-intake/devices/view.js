// The Devices page's logic, free of the DOM so its tests run in Node.

/** The Mac app's pairing link. The app shows the pairing address's host and asks before it does anything. */
export const MAC_SCHEME = 'humanwareos-mac';

/** `humanwareos-mac://pair?url=<https pairing address>&ticket=<ticket>`, or null for anything but an https address. */
export function pairingLink(pairUrl, ticket, scheme = MAC_SCHEME) {
  let url;
  try { url = new URL(pairUrl); } catch { return null; }
  if (url.protocol !== 'https:' || url.username || url.password || !/^[A-Za-z0-9_-]{43}$/.test(String(ticket))) return null;
  return `${scheme}://pair?${new URLSearchParams({url: url.href, ticket})}`;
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
