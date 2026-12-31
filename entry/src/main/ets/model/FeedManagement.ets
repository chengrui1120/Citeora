import { RssFeed } from './RssFeed'
import { RssArticle } from './RssArticle'
import { validFeedAddress } from '../utils/FeedAddress'

// New drafts use negative IDs until the writer has committed. Existing rows are
// always matched by database ID, even in old libraries containing duplicate URLs.
@Observed
export class FeedDraft {
  id: number
  title: string
  url: string
  refreshIntervalMinutes: number
  unreadRetentionDays: number
  readRetentionDays: number
  readonly original: RssFeed

  constructor(feed: RssFeed = new RssFeed()) {
    this.original = feed
    this.id = feed.id
    this.title = feed.title
    this.url = feed.url
    this.refreshIntervalMinutes = feed.refreshIntervalMinutes
    this.unreadRetentionDays = feed.unreadRetentionDays
    this.readRetentionDays = feed.readRetentionDays
  }

  get addressChanged(): boolean {
    return this.id < 0 || this.url.trim() !== this.original.url.trim()
  }

  get changed(): boolean {
    return this.addressChanged || this.title.trim() !== this.original.title.trim() ||
      this.refreshIntervalMinutes !== this.original.refreshIntervalMinutes ||
      this.unreadRetentionDays !== this.original.unreadRetentionDays ||
      this.readRetentionDays !== this.original.readRetentionDays
  }

  // Copy only user settings. The writer preserves live HTTP state for an
  // existing address, and takes fresh metadata only for a new address.
  settings(): RssFeed {
    const feed = new RssFeed()
    feed.id = this.id
    feed.title = this.title.trim()
    feed.url = this.addressChanged ? this.url.trim() : this.original.url
    feed.refreshIntervalMinutes = this.refreshIntervalMinutes
    feed.unreadRetentionDays = this.unreadRetentionDays
    feed.readRetentionDays = this.readRetentionDays
    return feed
  }

  problem(rows: FeedDraft[], baseline: RssFeed[]): string {
    if (this.id > 0 && !this.title.trim() && this.original.title.trim()) return 'name'
    if (!this.addressChanged) return ''
    const address = this.url.trim()
    if (!validFeedAddress(address)) return 'address'
    // Do not implicitly swap/recycle a registered address. It owns cached
    // articles and read markers on other devices as well as this one.
    if (baseline.some((row: RssFeed) => row.id !== this.id && row.url.trim() === address) ||
      rows.some((row: FeedDraft) => row.id !== this.id && row.url.trim() === address)) return 'duplicate'
    return ''
  }
}

export class FeedManagementPlan {
  expected: RssFeed[]
  order: number[] = []
  edits: RssFeed[] = []
  removed: number[]
  articles: Map<number, RssArticle[]> = new Map<number, RssArticle[]>()

  constructor(original: RssFeed[], rows: FeedDraft[], removed: number[]) {
    this.expected = original.slice()
    this.removed = removed.slice()
    for (const row of rows) {
      this.order.push(row.id)
      if (row.changed) this.edits.push(row.settings())
    }
  }

  get dataChanged(): boolean {
    return this.edits.length > 0 || this.removed.length > 0
  }
}

export class FeedOrder {
  static move(rows: FeedDraft[], from: number, to: number): FeedDraft[] {
    if (!Number.isInteger(from) || !Number.isInteger(to) || from === to ||
      from < 0 || from >= rows.length || to < 0 || to >= rows.length) return rows
    const copy = rows.slice()
    copy.splice(to, 0, copy.splice(from, 1)[0])
    return copy
  }

  static offset(index: number, count: number, height: number, dy: number, scroll: number): number {
    const distance = dy + scroll
    if (!Number.isFinite(distance) || !(height > 0) || index < 0 || index >= count) return 0
    return Math.max(-index * height, Math.min(distance, (count - index - 1) * height))
  }

  static shift(index: number, from: number, to: number, height: number, offset: number): number {
    if (from < 0 || to < 0) return 0
    if (index === from) return offset
    if (from < index && index <= to) return -height
    if (to <= index && index < from) return height
    return 0
  }
}
