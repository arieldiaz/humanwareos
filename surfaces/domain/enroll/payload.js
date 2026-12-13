/* The enrollment code's content, in the format the iOS and Mac apps read
   (surfaces/shared/HumanwareKit/Sources/HumanwareKit/Enrollment.swift): one JSON object.
   The limits here match the app's, so a code this page draws is one it accepts. */
export const LIMITS = {device: 100, clientId: 200, clientSecret: 200};
const HOST = /^(?=.{1,253}$)([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$/;
const DEVICE = /^[a-z0-9][a-z0-9 _.-]*$/;

/** Returns `{ok: true, text}` or `{ok: false, error}`. Nothing is stored or sent. */
export function buildPayload({host, device, clientId, clientSecret}) {
  const fields = {
    host: String(host ?? '').trim().toLowerCase(),
    device: String(device ?? '').trim().toLowerCase(),
    clientId: String(clientId ?? '').trim(),
    clientSecret: String(clientSecret ?? '').trim(),
  };
  if (!HOST.test(fields.host)) return {ok: false, error: 'The capture host should look like intake.example.com.'};
  if (!fields.device || fields.device.length > LIMITS.device || !DEVICE.test(fields.device)) {
    return {ok: false, error: 'Name the device with letters, numbers, spaces, dots, dashes or underscores, such as iphone or ipad.'};
  }
  if (!fields.clientId || fields.clientId.length > LIMITS.clientId || /\s/.test(fields.clientId)) {
    return {ok: false, error: 'Paste the token’s Client ID from Cloudflare.'};
  }
  if (!fields.clientSecret || fields.clientSecret.length > LIMITS.clientSecret || /\s/.test(fields.clientSecret)) {
    return {ok: false, error: 'Paste the token’s Client Secret from Cloudflare.'};
  }
  return {ok: true, text: JSON.stringify({v: 1, host: fields.host, device: fields.device, clientId: fields.clientId, clientSecret: fields.clientSecret})};
}
