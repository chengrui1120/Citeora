import { StorageService } from '../services/StorageService'

@Concurrent
export async function scanCloudPdf(path: string): Promise<string> {
  return StorageService.scanCloudSource(path)
}

// Cloud mounts can block even a single stat/read. Keep bulk verification
// off the UI thread, including on devices without native HashStream.
@Concurrent
export async function hashCloudFile(path: string): Promise<string> {
  return StorageService.sha256File(path, true, '', false, false, { digestOnly: true })
}
