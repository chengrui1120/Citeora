export class RssFeed {
  id: number = 0
  url: string = ''
  title: string = ''
  description: string = ''
  link: string = ''
  lastSyncTime: number = 0
  autoRefreshInterval: number = 30
  unreadRetentionDays: number = 30
  readRetentionDays: number = 3
  refreshIntervalMinutes: number = 60
  // Only explicit settings edits advance this clock. Reads and network
  // refreshes do not supersede settings from another device.
  settingsAt: number = 0
  // Local snapshot of the subscription generation. A URL may be edited
  // away and back while a refresh is in flight.
  subscriptionResetAt?: number
  // HTTP conditional-request validators (If-None-Match / If-Modified-Since).
  // Empty = never fetched or the server sent none; a 304 then skips the
  // whole download+parse for unchanged feeds.
  etag: string = ''
  lastModified: string = ''
  /** Consecutive 304 answers, persisted with the feed row so it survives
   * restarts. Local-only network state (this device's dialogue with its CDN
   * edge): never adopted from a cloud archive. Once it reaches the parser's
   * full-fetch threshold the next automatic sync drops the validators. */
  notModifiedStreak: number = 0

  static of(url: string, title: string, description: string, link: string): RssFeed {
    const feed: RssFeed = new RssFeed()
    feed.url = url
    feed.title = title
    feed.description = description
    feed.link = link
    return feed
  }
}
