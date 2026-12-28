import { fileIo as fs } from '@kit.CoreFileKit'
import { Sha256Compat, SyncHasher } from './Sha256Compat'

// The caller owns the locked descriptor until the task completes. Do not
// reopen the path, which may already refer to a different document.
@Concurrent
export function verifyLockedImport(fd: number, size: number, expected: string): boolean {
  try {
    const hash: SyncHasher = Sha256Compat.createSyncHasher()
    const buffer: ArrayBuffer = new ArrayBuffer(256 * 1024)
    let total: number = 0
    while (total < size) {
      const count: number = fs.readSync(fd, buffer)
      if (count <= 0 || count > size - total || count > buffer.byteLength) return false
      hash.updateSync(new Uint8Array(buffer, 0, count))
      total += count
    }
    return hash.digestHexSync() === expected
  } catch (_unavailable) {
    return false
  }
}
