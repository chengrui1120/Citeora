import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { util } from '@kit.ArkTS'

/**
 * Crypto helpers for the translation services, reimplemented on top of
 * @ohos.security.cryptoFramework (the plugin used WebCrypto).
 *
 * Covers every signature dependency of the ported services:
 * - MD5 hex (baidu, iciba)
 * - SHA-256 hex/base64 (youdaozhiyun, xftrans)
 * - HMAC-SHA1 base64/hex (tencent, aliyun)
 * - HMAC-SHA256 base64 (xftrans)
 * - AES-128-ECB/PKCS7 encrypt/decrypt base64 (cnki, iciba)
 * - UTF-8 <-> Base64 conversions
 *
 * cryptoFramework's granular SysCaps (MessageDigest / Mac / Key.SymKey /
 * Cipher) are not declared by every device profile, so each crypto entry
 * point is gated with a canIUse() condition (runtime safety) and every
 * throwing API call is wrapped in try/catch, rethrown as an Error naming
 * the failing operation (translation services already surface rejection
 * messages to the user). Since the calls are canIUse-guarded at runtime,
 * the compile-time multi-device warnings are suppressed line-by-line with
 * "// @SuppressWarnings syscap" comments.
 */

function textUtil(): util.TextEncoder {
  return util.TextEncoder.create('utf-8')
}

function encodeUtf8(text: string): Uint8Array {
  return textUtil().encodeInto(text)
}

function decodeUtf8(bytes: Uint8Array): string {
  const decoder: util.TextDecoder = util.TextDecoder.create('utf-8')
  return decoder.decodeToString(bytes)
}

function toHex(bytes: Uint8Array): string {
  let out: string = ''
  for (let i: number = 0; i < bytes.length; i++) {
    const b: number = bytes[i]
    out += (b < 16 ? '0' : '') + b.toString(16)
  }
  return out
}

function toBase64(bytes: Uint8Array): string {
  const helper: util.Base64Helper = new util.Base64Helper()
  return helper.encodeToStringSync(bytes)
}

function fromBase64(text: string): Uint8Array {
  const helper: util.Base64Helper = new util.Base64Helper()
  return helper.decodeSync(text)
}

/** Message digest (MD5 / SHA-256) over UTF-8 text. */
async function digestData(text: string, alg: string): Promise<Uint8Array> {
  if (!canIUse('SystemCapability.Security.CryptoFramework.MessageDigest')) {
    throw new Error(alg + ' digest is not supported on this device')
  }
  try {
    // @SuppressWarnings syscap
    const md: cryptoFramework.Md = cryptoFramework.createMd(alg)
    // @SuppressWarnings syscap
    await md.update({ data: encodeUtf8(text) })
    // @SuppressWarnings syscap
    const digest: cryptoFramework.DataBlob = await md.digest()
    return digest.data
  } catch (e) {
    throw new Error(alg + ' digest failed: ' + (e as Error).message)
  }
}

/** MD5 digest as lowercase hex. */
export async function md5Hex(text: string): Promise<string> {
  return toHex(await digestData(text, 'MD5'))
}

/** SHA-256 digest as lowercase hex. */
export async function sha256Hex(text: string): Promise<string> {
  return toHex(await digestData(text, 'SHA256'))
}

/** SHA-256 digest as Base64. */
export async function sha256Base64(text: string): Promise<string> {
  return toBase64(await digestData(text, 'SHA256'))
}

async function hmacDigest(text: string, secretKey: string, alg: string): Promise<Uint8Array> {
  if (!canIUse('SystemCapability.Security.CryptoFramework.Mac') ||
    !canIUse('SystemCapability.Security.CryptoFramework.Key.SymKey')) {
    throw new Error('HMAC-' + alg + ' is not supported on this device')
  }
  try {
    // @SuppressWarnings syscap
    const mac: cryptoFramework.Mac = cryptoFramework.createMac(alg)
    // @SuppressWarnings syscap
    const symKeyGenerator: cryptoFramework.SymKeyGenerator = cryptoFramework.createSymKeyGenerator('HMAC')
    // @SuppressWarnings syscap
    const key: cryptoFramework.SymKey = await symKeyGenerator.convertKey({ data: encodeUtf8(secretKey) })
    // @SuppressWarnings syscap
    await mac.init(key)
    // @SuppressWarnings syscap
    await mac.update({ data: encodeUtf8(text) })
    // @SuppressWarnings syscap
    const result: cryptoFramework.DataBlob = await mac.doFinal()
    return result.data
  } catch (e) {
    throw new Error('HMAC-' + alg + ' failed: ' + (e as Error).message)
  }
}

/** HMAC-SHA1 as Base64 (tencent / aliyun signatures). */
export async function hmacSha1Base64(text: string, secretKey: string): Promise<string> {
  return toBase64(await hmacDigest(text, secretKey, 'SHA1'))
}

/** HMAC-SHA1 as lowercase hex. */
export async function hmacSha1Hex(text: string, secretKey: string): Promise<string> {
  return toHex(await hmacDigest(text, secretKey, 'SHA1'))
}

/** HMAC-SHA256 as Base64 (xftrans signature). */
export async function hmacSha256Base64(text: string, secretKey: string): Promise<string> {
  return toBase64(await hmacDigest(text, secretKey, 'SHA256'))
}

/** HMAC-SHA256 as lowercase hex. */
export async function hmacSha256Hex(text: string, secretKey: string): Promise<string> {
  return toHex(await hmacDigest(text, secretKey, 'SHA256'))
}

/** UTF-8 text -> Base64. */
export function utf8Base64Encode(text: string): string {
  return toBase64(encodeUtf8(text))
}

/** Base64 -> UTF-8 text ('' on failure). */
export function utf8Base64Decode(text: string): string {
  try {
    return decodeUtf8(fromBase64(text))
  } catch (_e) {
    return ''
  }
}

async function aesEcbCipher(input: Uint8Array, keyStr: string, encrypt: boolean): Promise<Uint8Array> {
  if (!canIUse('SystemCapability.Security.CryptoFramework.Cipher') ||
    !canIUse('SystemCapability.Security.CryptoFramework.Key.SymKey')) {
    throw new Error('AES cipher is not supported on this device')
  }
  if (keyStr.length !== 16) {
    throw new Error(`AES-128 key must be 16 bytes, got ${keyStr.length}`)
  }
  try {
    // @SuppressWarnings syscap
    const mode: cryptoFramework.CryptoMode = encrypt ? cryptoFramework.CryptoMode.ENCRYPT_MODE : cryptoFramework.CryptoMode.DECRYPT_MODE
    // @SuppressWarnings syscap
    const cipher: cryptoFramework.Cipher = cryptoFramework.createCipher('AES128|ECB|PKCS7')
    // @SuppressWarnings syscap
    const keyGen: cryptoFramework.SymKeyGenerator = cryptoFramework.createSymKeyGenerator('AES128')
    // @SuppressWarnings syscap
    const key: cryptoFramework.SymKey = await keyGen.convertKey({ data: encodeUtf8(keyStr) })
    // @SuppressWarnings syscap
    await cipher.init(mode, key, null)
    // @SuppressWarnings syscap
    const out: cryptoFramework.DataBlob = await cipher.doFinal({ data: input })
    return out.data
  } catch (e) {
    throw new Error('AES-ECB ' + (encrypt ? 'encrypt' : 'decrypt') + ' failed: ' + (e as Error).message)
  }
}

/** AES-128-ECB/PKCS7 encrypt, result as Base64 (cnki words / iciba sign). */
export async function aesEcbEncryptBase64(text: string, keyStr: string): Promise<string> {
  const encrypted: Uint8Array = await aesEcbCipher(encodeUtf8(text), keyStr, true)
  return toBase64(encrypted)
}

/** AES-128-ECB/PKCS7 decrypt a Base64 payload back to UTF-8 text (iciba content). */
export async function aesEcbDecryptBase64(base64Text: string, keyStr: string): Promise<string> {
  const decrypted: Uint8Array = await aesEcbCipher(fromBase64(base64Text), keyStr, false)
  return decodeUtf8(decrypted)
}

/** Random alphanumeric string (aliyun SignatureNonce). */
export function randomTranslateString(length: number): string {
  const chars: string = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
  let out: string = ''
  for (let i: number = 0; i < length; i++) {
    out += chars.charAt(Math.floor(Math.random() * chars.length))
  }
  return out
}
