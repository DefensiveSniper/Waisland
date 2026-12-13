// Node.js 原生密码学实现，与共享包 MobileBridgeCrypto 逐字节对齐。
import crypto from 'node:crypto';

const BASE32 = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
const X25519_SPKI_PREFIX = Buffer.from('302a300506032b656e032100', 'hex');

export const Direction = Object.freeze({ island: 0, client: 1 });

export function normalizePairingCode(input) {
  return [...String(input).toUpperCase()].filter((ch) => BASE32.includes(ch)).join('');
}

export function generateKeyPair() {
  const { publicKey, privateKey } = crypto.generateKeyPairSync('x25519');
  const spki = publicKey.export({ type: 'spki', format: 'der' });
  const rawPublic = spki.subarray(spki.length - 32);
  return { privateKey, publicKey, rawPublic };
}

export function publicKeyFromRaw(raw) {
  return crypto.createPublicKey({
    key: Buffer.concat([X25519_SPKI_PREFIX, raw]),
    format: 'der',
    type: 'spki',
  });
}

export function fingerprint(rawPublic) {
  const digest = crypto.createHash('sha256').update(rawPublic).digest().subarray(0, 8);
  const hex = digest.toString('hex').toUpperCase();
  return hex.match(/.{1,4}/g).join(' ');
}

export function pairingKey(code) {
  const normalized = normalizePairingCode(code);
  return Buffer.from(
    crypto.hkdfSync('sha256', Buffer.from(normalized, 'utf8'), Buffer.from('waisland.mobile.pairing.v2', 'utf8'), Buffer.alloc(0), 32)
  );
}

export function staticSessionKey(privateKey, peerRawPublic, deviceId, code) {
  const shared = crypto.diffieHellman({ privateKey, publicKey: publicKeyFromRaw(peerRawPublic) });
  const normalized = normalizePairingCode(code);
  return Buffer.from(
    crypto.hkdfSync(
      'sha256',
      shared,
      Buffer.from('waisland.mobile.session.v2', 'utf8'),
      Buffer.from(`${deviceId}|${normalized}`, 'utf8'),
      32
    )
  );
}

export function liveSessionKey(staticKey, ephemeralPrivate, peerEphemeralRawPublic, deviceId) {
  const shared = crypto.diffieHellman({
    privateKey: ephemeralPrivate,
    publicKey: publicKeyFromRaw(peerEphemeralRawPublic),
  });
  return Buffer.from(
    crypto.hkdfSync(
      'sha256',
      shared,
      staticKey,
      Buffer.from(`waisland.mobile.live.v2|${deviceId}`, 'utf8'),
      32
    )
  );
}

export function nonceBytes(direction, counter) {
  const buf = Buffer.alloc(12);
  buf[3] = direction;
  buf.writeBigUInt64BE(BigInt(counter), 4);
  return buf;
}

export function sealRandom(plaintext, key) {
  const nonce = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('chacha20-poly1305', key, nonce, { authTagLength: 16 });
  const ct = Buffer.concat([cipher.update(plaintext), cipher.final()]);
  return Buffer.concat([nonce, ct, cipher.getAuthTag()]);
}

export function sealCounted(plaintext, key, direction, counter) {
  const nonce = nonceBytes(direction, counter);
  const cipher = crypto.createCipheriv('chacha20-poly1305', key, nonce, { authTagLength: 16 });
  const ct = Buffer.concat([cipher.update(plaintext), cipher.final()]);
  return Buffer.concat([nonce, ct, cipher.getAuthTag()]);
}

export function openCombined(combined, key) {
  if (combined.length < 28) throw new Error('invalid ciphertext');
  const nonce = combined.subarray(0, 12);
  const tag = combined.subarray(combined.length - 16);
  const ct = combined.subarray(12, combined.length - 16);
  const decipher = crypto.createDecipheriv('chacha20-poly1305', key, nonce, { authTagLength: 16 });
  decipher.setAuthTag(tag);
  const plaintext = Buffer.concat([decipher.update(ct), decipher.final()]);
  return {
    plaintext,
    direction: nonce[3],
    counter: Number(nonce.readBigUInt64BE(4)),
  };
}
