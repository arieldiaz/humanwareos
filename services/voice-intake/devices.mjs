import {createHash, createPublicKey, randomBytes, verify} from 'node:crypto';

// Paired devices: each holds its own P-256 key, and the service keeps only the
// public half. The contract is "Paired devices" in services/voice-intake/README.md.

export const DEVICE_CAPTURE_PATH = '/device/capture';
// Where a paired device sends: beside the Devices page, on the private origin and the same private-domain route.
export const deviceCaptureUrl = (devicesUrl) => new URL(`..${DEVICE_CAPTURE_PATH}`, devicesUrl);
// Recorded video sessions go to the same address with its last component replaced (docs/video-sessions.md).
export const DEVICE_VIDEO_PATH = '/device/video';
export const deviceVideoUrl = (devicesUrl) => new URL(`..${DEVICE_VIDEO_PATH}`, devicesUrl);
export const SIGNATURE_VERSION = 'HUMANWARE-DEVICE-SIGNATURE-V1';
export const PAIRING_VERSION = 'HUMANWARE-DEVICE-PAIRING-V1';
export const HEADERS = {device: 'x-humanware-device', digest: 'x-humanware-content-sha256', signature: 'x-humanware-signature'};
export const TICKET_SECONDS = 300;
const MAX_OPEN_TICKETS = 10;
const ID = /^[0-9a-f]{32}$/;
const DIGEST = /^[0-9a-f]{64}$/;
const BASE64 = /^[A-Za-z0-9+/]{16,200}={0,2}$/;
const TICKET = /^[A-Za-z0-9_-]{43}$/;
const sha = (value) => createHash('sha256').update(value).digest('hex');

// What a device signs for one capture upload. Every line is a header the service
// has before it reads a byte of the body, so the signature is checked first and
// the digest is compared once the body has arrived. The digest binds the body,
// so its length is not signed and a proxy may re-frame it.
export function canonicalRequest({method, path, deviceId, contentType, digest}) {
  return [SIGNATURE_VERSION, method, path, deviceId, contentType, digest].join('\n');
}

// What a device signs when it pairs: proof that it holds the key it registers.
export function canonicalPairing({ticket, publicKey}) {
  return [PAIRING_VERSION, ticket, publicKey].join('\n');
}

// A device's public key as stored: base64 SubjectPublicKeyInfo DER, P-256 only.
export function publicKeyDer(text) {
  if (typeof text !== 'string' || !/^[A-Za-z0-9+/]{80,200}={0,2}$/.test(text)) return null;
  try {
    const key = createPublicKey({key: Buffer.from(text, 'base64'), format: 'der', type: 'spki'});
    if (key.asymmetricKeyType !== 'ec' || key.asymmetricKeyDetails?.namedCurve !== 'prime256v1') return null;
    return key.export({format: 'der', type: 'spki'}).toString('base64');
  } catch { return null; }
}

// ECDSA P-256 with SHA-256, DER-encoded signature. A malformed signature is false, never a throw.
export function verifySignature(publicKey, message, signature) {
  try {
    return verify('sha256', Buffer.from(message, 'utf8'), {key: Buffer.from(publicKey, 'base64'), format: 'der', type: 'spki'}, Buffer.from(signature, 'base64'));
  } catch { return false; }
}

const label = (value) => {
  const text = String(value ?? '').replace(/[\x00-\x1f\x7f]/g, ' ').replace(/\s+/g, ' ').trim();
  return text && text.length <= 100 ? text : null;
};

// Device and ticket records in the capture ledger's database. Tickets are stored
// as digests, so the database never holds one that could still be used.
export class Devices {
  constructor(db, {now = () => new Date()} = {}) {
    this.db = db;
    this.now = now;
    // A device is usable only once confirmed: after the owner has been told it paired.
    db.exec(`CREATE TABLE IF NOT EXISTS paired_devices (
        id TEXT PRIMARY KEY, name TEXT NOT NULL, model TEXT NOT NULL, public_key TEXT NOT NULL,
        paired_at TEXT NOT NULL, last_capture_at TEXT, revoked_at TEXT, confirmed_at TEXT);
      CREATE TABLE IF NOT EXISTS pairing_tickets (hash TEXT PRIMARY KEY, expires_at TEXT NOT NULL, used_at TEXT);`);
  }

  // A one-time ticket, returned once and kept only as its digest.
  mint() {
    const at = this.now();
    this.db.prepare('DELETE FROM pairing_tickets WHERE expires_at <= ? OR used_at IS NOT NULL').run(at.toISOString());
    if (this.db.prepare('SELECT count(*) AS n FROM pairing_tickets').get().n >= MAX_OPEN_TICKETS) return null;
    const ticket = randomBytes(32).toString('base64url');
    const expiresAt = new Date(at.getTime() + TICKET_SECONDS * 1000).toISOString();
    this.db.prepare('INSERT INTO pairing_tickets (hash, expires_at) VALUES (?, ?)').run(sha(ticket), expiresAt);
    return {ticket, expiresAt};
  }

  // Spends the ticket and records the device, unconfirmed, in one transaction,
  // so a ticket pairs at most one device even across concurrent requests or a
  // restart. The caller confirms it once the owner has been told, or forgets it.
  pair({ticket, publicKey, proof, name, model}) {
    if (typeof ticket !== 'string' || !TICKET.test(ticket)) return {error: 'invalid_ticket'};
    const key = publicKeyDer(publicKey);
    const deviceName = label(name), deviceModel = label(model);
    if (!key || !deviceName || !deviceModel || typeof proof !== 'string' || !BASE64.test(proof)) return {error: 'invalid_request'};
    if (!verifySignature(key, canonicalPairing({ticket, publicKey}), proof)) return {error: 'invalid_proof'};
    const at = this.now().toISOString();
    const id = randomBytes(16).toString('hex');
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const spent = this.db.prepare('UPDATE pairing_tickets SET used_at=? WHERE hash=? AND used_at IS NULL AND expires_at > ?').run(at, sha(ticket), at).changes === 1;
      if (!spent) { this.db.exec('ROLLBACK'); return {error: 'invalid_ticket'}; }
      this.db.prepare('INSERT INTO paired_devices (id, name, model, public_key, paired_at) VALUES (?, ?, ?, ?, ?)').run(id, deviceName, deviceModel, key, at);
      this.db.exec('COMMIT');
    } catch (error) { this.db.exec('ROLLBACK'); throw error; }
    return {deviceId: id, name: deviceName, model: deviceModel, pairedAt: at};
  }

  confirm(id) { this.db.prepare('UPDATE paired_devices SET confirmed_at=? WHERE id=? AND confirmed_at IS NULL').run(this.now().toISOString(), id); }

  // An unconfirmed pairing that could not be announced is removed, never left usable.
  forget(id) { this.db.prepare('DELETE FROM paired_devices WHERE id=? AND confirmed_at IS NULL').run(id); }

  get(id) { return ID.test(String(id)) ? this.db.prepare('SELECT * FROM paired_devices WHERE id=?').get(id) : undefined; }

  list() {
    return this.db.prepare('SELECT id, name, model, paired_at, last_capture_at, revoked_at FROM paired_devices WHERE confirmed_at IS NOT NULL ORDER BY revoked_at IS NOT NULL, paired_at DESC').all()
      .map(row => ({id: row.id, name: row.name, model: row.model, pairedAt: row.paired_at, lastCaptureAt: row.last_capture_at, revokedAt: row.revoked_at}));
  }

  revoke(id) {
    return ID.test(String(id)) && this.db.prepare('UPDATE paired_devices SET revoked_at=? WHERE id=? AND revoked_at IS NULL').run(this.now().toISOString(), id).changes === 1;
  }

  touch(id) { this.db.prepare('UPDATE paired_devices SET last_capture_at=? WHERE id=?').run(this.now().toISOString(), id); }

  // Checks a signed capture request from its headers alone, before any of its
  // body is read: well-formed headers, a declared length (if any) within the
  // limit, a known, confirmed and unrevoked device, and a signature over the
  // canonical request. Costs one primary-key lookup and at most one P-256
  // verification; a valid signature always passes. `path` is the one the device
  // signed, which a route that strips its prefix hides from request.url. Returns {device} or {reason}.
  authenticate(request, {maxBytes, path = request.url}) {
    const header = (name) => { const value = request.headers[name]; return typeof value === 'string' ? value : null; };
    const deviceId = header(HEADERS.device), digest = header(HEADERS.digest), signature = header(HEADERS.signature);
    const contentType = header('content-type'), length = header('content-length');
    if (!deviceId || !ID.test(deviceId) || !digest || !DIGEST.test(digest) || !signature || !BASE64.test(signature)
      || !contentType || contentType.length > 300) return {status: 401, reason: 'malformed_signature'};
    if (length != null && Number(length) > maxBytes) return {status: 413, reason: 'oversized'};
    const device = this.get(deviceId);
    if (!device || !device.confirmed_at) return {status: 401, reason: 'unknown_device'};
    if (device.revoked_at) return {status: 401, reason: 'revoked_device', deviceId};
    const message = canonicalRequest({method: request.method, path, deviceId, contentType, digest});
    if (!verifySignature(device.public_key, message, signature)) return {status: 401, reason: 'bad_signature', deviceId};
    return {device, digest};
  }
}

const mrkdwn = (value) => String(value).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

// The one notice a pairing posts: plain text, naming no agent, with the page where it can be revoked.
export function pairingNotice({name, model, pairedAt}, {devicesUrl, timeZone} = {}) {
  const when = new Intl.DateTimeFormat('en-US', {year: 'numeric', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit', timeZone: timeZone || 'UTC', timeZoneName: 'short'}).format(new Date(pairedAt));
  return `A device was paired to send captures: ${mrkdwn(name)} (${mrkdwn(model)}), ${when}. If you did not pair it, revoke it on the Devices page: <${devicesUrl}|Devices>`;
}
