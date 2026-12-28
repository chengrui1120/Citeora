import { url } from '@kit.ArkTS'

export function validFeedAddress(value: string): boolean {
  const address = value.trim()
  if (!/^https?:\/\/[^/?#\s\\]+(?:[/?#]|$)/i.test(address) || /[\s\\]/.test(address)) return false
  try {
    const parsed = url.URL.parseURL(address)
    return (parsed.protocol === 'https:' || parsed.protocol === 'http:') &&
      !!parsed.hostname && !/^\.+$/.test(parsed.hostname)
  } catch (_) {
    return false
  }
}
