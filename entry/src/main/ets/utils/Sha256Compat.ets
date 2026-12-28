import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { util } from '@kit.ArkTS'

/**
 * Incremental async SHA-256 hasher. One instance hashes one input stream:
 * call update() with arbitrary chunks, then digestHex() exactly once.
 */
export interface AsyncHasher {
  update(data: Uint8Array): Promise<void>
  digestHex(): Promise<string>
}

export interface SyncHasher {
  updateSync(data: Uint8Array): void
  digestHexSync(): string
}

/** Fast path backed by the native cryptoFramework digest. */
class NativeSha256Hasher implements AsyncHasher, SyncHasher {
  private md: cryptoFramework.Md

  constructor(md: cryptoFramework.Md) {
    this.md = md
  }

  updateSync(data: Uint8Array): void {
    try {
      // @SuppressWarnings syscap
      this.md.updateSync({ data: data })
    } catch (e) {
      throw e as Error
    }
  }

  digestHexSync(): string {
    try {
      // @SuppressWarnings syscap
      return this.toHex(this.md.digestSync())
    } catch (e) {
      throw e as Error
    }
  }

  private toHex(output: cryptoFramework.DataBlob): string {
    let hex: string = ''
    for (let i: number = 0; i < output.data.length; i++) {
      hex += output.data[i].toString(16).padStart(2, '0')
    }
    return hex
  }

  async update(data: Uint8Array): Promise<void> {
    const blob: cryptoFramework.DataBlob = { data: data }
    try {
      // @SuppressWarnings syscap
      await this.md.update(blob)
    } catch (e) {
      throw e as Error
    }
  }

  async digestHex(): Promise<string> {
    try {
      // @SuppressWarnings syscap
      const output: cryptoFramework.DataBlob = await this.md.digest()
      return this.toHex(output)
    } catch (e) {
      throw e as Error
    }
  }
}

/**
 * Dependency-free SHA-256 fallback for devices whose
 * SystemCapability.Security.CryptoFramework.MessageDigest syscap is absent.
 * Produces digests identical to the native implementation.
 */
class PureSha256Hasher implements AsyncHasher, SyncHasher {
  updateSync(data: Uint8Array): void {
    this.absorb(data)
  }

  digestHexSync(): string {
    return this.finish()
  }

  private state: Uint32Array
  private pending: Uint8Array = new Uint8Array(64)
  private pendingLen: number = 0
  private totalBytes: number = 0
  private schedule: Uint32Array = new Uint32Array(64)

  constructor() {
    const initial: Array<number> = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
      0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    this.state = new Uint32Array(initial)
  }

  async update(data: Uint8Array): Promise<void> {
    this.absorb(data)
  }

  async digestHex(): Promise<string> {
    return this.finish()
  }

  /** Synchronous path for small preference keys only. */
  static hashSmallInput(bytes: Uint8Array): string {
    const hasher: PureSha256Hasher = new PureSha256Hasher()
    hasher.absorb(bytes)
    return hasher.finish()
  }

  private finish(): string {
    const pad: Uint8Array = new Uint8Array(128)
    pad[0] = 0x80
    let padLen: number = 0
    if (this.pendingLen < 56) {
      padLen = 56 - this.pendingLen
    } else {
      padLen = 120 - this.pendingLen
    }
    const totalBits: number = this.totalBytes * 8
    let cursor: number = totalBits
    for (let i: number = 7; i >= 0; i--) {
      pad[padLen + i] = cursor % 256
      cursor = Math.floor(cursor / 256)
    }
    this.absorb(pad.subarray(0, padLen + 8))
    let hex: string = ''
    for (let i: number = 0; i < this.state.length; i++) {
      hex += this.state[i].toString(16).padStart(8, '0')
    }
    return hex
  }

  private absorb(data: Uint8Array): void {
    this.totalBytes += data.length
    let offset: number = 0
    if (this.pendingLen > 0) {
      const take: number = Math.min(64 - this.pendingLen, data.length)
      this.pending.set(data.subarray(0, take), this.pendingLen)
      this.pendingLen += take
      offset = take
      if (this.pendingLen === 64) {
        this.transform(this.pending)
        this.pendingLen = 0
      }
    }
    while (offset + 64 <= data.length) {
      this.transform(data.subarray(offset, offset + 64))
      offset += 64
    }
    if (offset < data.length) {
      this.pending.set(data.subarray(offset), this.pendingLen)
      this.pendingLen += data.length - offset
    }
  }

  private transform(block: Uint8Array): void {
    for (let i: number = 0; i < 16; i++) {
      const j: number = i * 4
      this.schedule[i] = ((block[j] << 24) | (block[j + 1] << 16) |
        (block[j + 2] << 8) | block[j + 3]) >>> 0
    }
    for (let i: number = 16; i < 64; i++) {
      const w15: number = this.schedule[i - 15]
      const w2: number = this.schedule[i - 2]
      const s0: number = (PureSha256Hasher.rotr(w15, 7) ^
        PureSha256Hasher.rotr(w15, 18) ^ (w15 >>> 3)) >>> 0
      const s1: number = (PureSha256Hasher.rotr(w2, 17) ^
        PureSha256Hasher.rotr(w2, 19) ^ (w2 >>> 10)) >>> 0
      this.schedule[i] = (this.schedule[i - 16] + s0 +
        this.schedule[i - 7] + s1) >>> 0
    }
    let a: number = this.state[0]
    let b: number = this.state[1]
    let c: number = this.state[2]
    let d: number = this.state[3]
    let e: number = this.state[4]
    let f: number = this.state[5]
    let g: number = this.state[6]
    let h: number = this.state[7]
    for (let i: number = 0; i < 64; i++) {
      const bigS1: number = (PureSha256Hasher.rotr(e, 6) ^
        PureSha256Hasher.rotr(e, 11) ^ PureSha256Hasher.rotr(e, 25)) >>> 0
      const ch: number = ((e & f) ^ (~e & g)) >>> 0
      const t1: number = h + bigS1 + ch + PureSha256Hasher.K[i] + this.schedule[i]
      const bigS0: number = (PureSha256Hasher.rotr(a, 2) ^
        PureSha256Hasher.rotr(a, 13) ^ PureSha256Hasher.rotr(a, 22)) >>> 0
      const maj: number = ((a & b) ^ (a & c) ^ (b & c)) >>> 0
      const t2: number = bigS0 + maj
      h = g
      g = f
      f = e
      e = (d + t1) >>> 0
      d = c
      c = b
      b = a
      a = (t1 + t2) >>> 0
    }
    this.state[0] = (this.state[0] + a) >>> 0
    this.state[1] = (this.state[1] + b) >>> 0
    this.state[2] = (this.state[2] + c) >>> 0
    this.state[3] = (this.state[3] + d) >>> 0
    this.state[4] = (this.state[4] + e) >>> 0
    this.state[5] = (this.state[5] + f) >>> 0
    this.state[6] = (this.state[6] + g) >>> 0
    this.state[7] = (this.state[7] + h) >>> 0
  }

  private static rotr(x: number, n: number): number {
    return ((x >>> n) | (x << (32 - n))) >>> 0
  }

  private static readonly K: Array<number> = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
  ]
}

/**
 * SHA-256 entry point with device-compatibility safeguard: uses the native
 * cryptoFramework digest when the MessageDigest syscap is available and falls
 * back to a pure ArkTS implementation otherwise.
 */
export class Sha256Compat {
  static createSyncHasher(): SyncHasher {
    return Sha256Compat.newHasher()
  }

  static hashSmallStringSync(input: string): string {
    const encoder: util.TextEncoder = new util.TextEncoder()
    return PureSha256Hasher.hashSmallInput(encoder.encodeInto(input))
  }

  static nativeSupported(): boolean {
    return canIUse('SystemCapability.Security.CryptoFramework.MessageDigest')
  }

  static createHasher(): AsyncHasher {
    return Sha256Compat.newHasher()
  }

  private static newHasher(): NativeSha256Hasher | PureSha256Hasher {
    if (!Sha256Compat.nativeSupported()) {
      return new PureSha256Hasher()
    }
    try {
      // @SuppressWarnings syscap
      const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256')
      return new NativeSha256Hasher(md)
    } catch (_e) {
      // Native digest unavailable at runtime despite the syscap — degrade safely.
      return new PureSha256Hasher()
    }
  }

  static async hashString(input: string): Promise<string> {
    const hasher: AsyncHasher = Sha256Compat.createHasher()
    const encoder: util.TextEncoder = new util.TextEncoder()
    await hasher.update(encoder.encodeInto(input))
    return await hasher.digestHex()
  }
}
