import { xml, util } from '@kit.ArkTS'
import { BusinessError } from '@kit.BasicServicesKit'
import { RssFeed } from '../model/RssFeed'
import { RssArticle } from '../model/RssArticle'
import { DBHelper } from '../model/DBHelper'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { HttpClient, HttpError, HttpTextResult } from './HttpClient'

const DOMAIN: number = 0xA000
const TAG: string = 'RssParser'

class AttrPair {
  name: string = ''
  value: string = ''
}

export class RssFeedParseResult {
  feedTitle: string = ''
  feedDescription: string = ''
  feedLink: string = ''
  articles: Array<RssArticle> = []
  /** True when the server answered 304: content unchanged since the last
   * fetch, nothing below was parsed. */
  notModified: boolean = false
  /** Fresh validators from the response, persisted per feed. */
  etag: string = ''
  lastModified: string = ''
}

interface RssSyncTask {
  feed: RssFeed
  result: Promise<number>
}

// Article inserts commit independently. A failed response must not advance
// validators, but observers still need to publish the rows already stored.
class RssWriteFailure extends Error {
  readonly inserted: number

  constructor(message: string, inserted: number) {
    super(message)
    this.inserted = inserted
  }
}

export class RssParser {
  private static inFlightSyncs: Map<string, RssSyncTask> = new Map<string, RssSyncTask>()

  static insertedBeforeFailure(error: Error): number | undefined {
    return error instanceof RssWriteFailure ? error.inserted : undefined
  }

  static downloadKey(feed: RssFeed): string {
    return (feed.subscriptionResetAt ?? 0).toString() + ':' + feed.url
  }

  // The numeric row ID survives URL changes. Joining a retired task would
  // skip the download even though its writes are correctly rejected.
  private static requestKey(feed: RssFeed): string {
    return feed.id.toString() + ':' + RssParser.downloadKey(feed)
  }

  /** Consecutive-304 fallback: some CDN edges answer 304 from a stale edge
   * object even after the origin changed. The counter lives on the feed row
   * (rss_feeds.notModifiedStreak) so it survives restarts; after this many
   * 304s in a row the next automatic sync drops the validators and fetches
   * the full body. Reset by any non-304 answer and by the forced fetch. */
  private static readonly NOT_MODIFIED_STREAK_FULL_FETCH_THRESHOLD: number = 3
  /** Upper bound for the persisted streak; any value >= the threshold means
   * "force full", so the cap only keeps the counter from creeping. */
  private static readonly NOT_MODIFIED_STREAK_CAP: number = 6
  private isInItem: boolean = false
  private currentTag: string = ''
  private currentHref: string = ''
  private feedTitle: string = ''
  private feedDescription: string = ''
  private feedLink: string = ''
  private articles: Array<RssArticle> = []
  private currentArticle: RssArticle = new RssArticle()
  private itemAbout: string = ''
  private linkText: string = ''
  private feedFormat: string = ''
  private documentRoot: string = ''
  private depth: number = 0
  private inChannel: boolean = false
  private hasEntries: boolean = false
  private itemDepth: number = 0
  private titleDepth: number = 0
  private titleText: string = ''
  private articleTitleKey: string = ''
  private pendingAttrs: Array<AttrPair> = []

  // A well-formed web page can also be valid XML. A replacement must prove
  // that it is a subscription before the writer can retire the old cache.
  async fetchSubscription(address: string): Promise<RssFeedParseResult> {
    const result = await this.fetchFeed(address)
    if (result.notModified || (!result.feedTitle.trim() && !result.articles.length)) {
      throw new Error('Invalid RSS or Atom document')
    }
    return result
  }

  async fetchFeed(url: string, etag: string = '', lastModified: string = ''): Promise<RssFeedParseResult> {
    const result: RssFeedParseResult = new RssFeedParseResult()
    try {
      // Conditional request (beyond Zotero, which always re-downloads fully):
      // send the stored validators and let the server answer 304 for an
      // unchanged feed — zero body traffic on the common path.
      const headers: Record<string, string> = {
        'Accept': 'application/rss+xml, application/atom+xml, application/xml, text/xml, text/html, */*',
        'Cache-Control': 'no-cache',
        'User-Agent': 'Mozilla/5.0 (Linux; HarmonyOS) Citeora/2.5.3 RSS Reader',
        'Accept-Encoding': 'identity'
      }
      if (etag.length > 0) {
        headers['If-None-Match'] = etag
      }
      if (lastModified.length > 0) {
        headers['If-Modified-Since'] = lastModified
      }
      const response: HttpTextResult = await HttpClient.getConditionalText({
        url: url,
        connectTimeout: HttpClient.RSS_CONNECT_TIMEOUT_MS,
        readTimeout: HttpClient.RSS_READ_TIMEOUT_MS,
        maxRetries: 0,
        headers: headers,
        tag: TAG
      })
      if (response.status === 304) {
        result.notModified = true
        return result
      }
      result.etag = response.headers['etag'] ?? ''
      result.lastModified = response.headers['last-modified'] ?? ''
      const xmlText: string = response.body
      const trimmed: string = xmlText.trim()
      if (trimmed.length === 0) {
        throw new Error('订阅源返回空内容')
      }
      if (!trimmed.startsWith('<')) {
        throw new Error('返回内容不是 XML 格式，可能不是有效的 RSS 地址')
      }
      this.resetState()
      try {
        this.parseXml(xmlText)
      } catch (parseErr) {
        throw new Error('XML 解析失败: ' + (parseErr as Error).message)
      }
      // A captive portal can reply HTTP 200 with a well-formed HTML page.
      // Never advance refresh time or validators for that response.
      if (this.hasEntries ? !this.articles.length : !this.feedTitle) {
        throw new Error('Invalid RSS or Atom document')
      }
      result.feedTitle = this.feedTitle
      result.feedDescription = this.feedDescription
      result.feedLink = this.feedLink
      result.articles = this.articles
      hilog.info(DOMAIN, TAG, `fetchFeed: format=${this.feedFormat}, title="${this.feedTitle}", articles=${this.articles.length}`)
    } catch (e) {
      if (e instanceof HttpError) {
        throw new Error(`服务器返回状态码 ${e.status}`)
      }
      throw new Error((e as Error).message)
    }
    return result
  }

  async syncFeed(feed: RssFeed, forceFull: boolean = false, canStart?: () => boolean): Promise<number> {
    const key: string = RssParser.requestKey(feed)
    if (feed.id > 0) {
      const existing: Promise<number> | undefined = RssParser.inFlightSyncs.get(key)?.result
      if (existing !== undefined) {
        if (!forceFull) {
          return existing
        }
        // A manual full pass must never silently reuse the in-flight
        // (background, likely-304) result: wait for it to drain the write
        // queue, then run one unconditional full fetch of our own. The
        // retry is bounded to a single attempt — if a NEW task appeared in
        // the meantime (continuous background refresh), join it instead of
        // recursing further.
        hilog.info(DOMAIN, TAG,
          `manual full pass deferred behind in-flight sync for "${feed.title}" (id=${feed.id})`)
        try {
          await existing
        } catch (e) {
          // The in-flight task's failure must not cancel the manual pass.
        }
        const retryExisting: Promise<number> | undefined = RssParser.inFlightSyncs.get(key)?.result
        if (retryExisting !== undefined) {
          return retryExisting
        }
        // Fall through and register a fresh full task below.
      }
    }
    // The caller may have left the foreground while the earlier request
    // finished. Keep its committed rows, without starting another download.
    if (canStart && !canStart()) return 0
    const task: Promise<number> = this.syncFeedOnce(feed, forceFull)
    if (feed.id > 0) {
      RssParser.inFlightSyncs.set(key, { feed: feed, result: task })
    }
    try {
      return await task
    } finally {
      if (feed.id > 0 && RssParser.inFlightSyncs.get(key)?.result === task) {
        RssParser.inFlightSyncs.delete(key)
      }
    }
  }

  private async syncFeedOnce(feed: RssFeed, forceFull: boolean = false): Promise<number> {
    // Manual refreshes and stale-304 recoveries skip the conditional headers:
    // the stored validators only prove the CDN edge still holds the object we
    // saw last time, not that the origin has not changed since. Fetching the
    // full body here re-aligns the local view with what the browser shows.
    let sendValidators: boolean = !forceFull
    if (!forceFull && feed.notModifiedStreak >= RssParser.NOT_MODIFIED_STREAK_FULL_FETCH_THRESHOLD) {
      sendValidators = false
      hilog.info(DOMAIN, TAG,
        `syncFeed: ${feed.notModifiedStreak} consecutive 304s for "${feed.title}", forcing full fetch`)
      feed.notModifiedStreak = 0
    }
    const requestedUrl: string = feed.url
    const parseResult: RssFeedParseResult = sendValidators ?
      await this.fetchFeed(requestedUrl, feed.etag, feed.lastModified) :
      await this.fetchFeed(requestedUrl)
    if (parseResult.notModified) {
      // Nothing changed since the last fetch: bump the check time so the
      // interval gate schedules the next attempt a full interval away. The
      // streak rides the feed row (persisted by the updateFeed below) so it
      // survives restarts and accumulates toward the full-fetch fallback.
      feed.notModifiedStreak = Math.min(RssParser.NOT_MODIFIED_STREAK_CAP, feed.notModifiedStreak + 1)
      feed.lastSyncTime = Date.now()
      await DBHelper.updateFeedRefreshState(feed, requestedUrl)
      hilog.info(DOMAIN, TAG,
        `syncFeed: 304 not modified for "${feed.title}" (streak=${feed.notModifiedStreak})`)
      return 0
    }
    feed.notModifiedStreak = 0
    let newCount: number = 0
    let writeError: string = ''
    const failed: RssArticle[] = []
    const batch = RssParser.articlesForInsert(parseResult.articles)
    const skippedFrontMatter = parseResult.articles.length - batch.length
    for (const article of batch) {
      article.feedId = feed.id
      try {
        const inserted: boolean = await DBHelper.insertArticleIfAbsent(article, requestedUrl, feed.subscriptionResetAt)
        if (inserted) {
          newCount++
        }
      } catch (articleError) {
        // Keep processing the rest of the response, but never acknowledge
        // a validator whose corresponding articles were not all stored.
        writeError = (articleError as Error).message || 'RSS article write failed'
        failed.push(article)
        hilog.error(DOMAIN, TAG,
          `syncFeed: article insert failed for "${article.title.substring(0, 40)}": ${(articleError as Error).message}`)
      }
    }
    if (failed.length > 0) {
      if (newCount === 0) throw new RssWriteFailure(writeError, newCount)
      // Partial success leaves a non-empty cache, which will not trigger
      // the page's empty-feed retry. Retry only the failed writes once.
      writeError = ''
      for (let i: number = 0; i < failed.length; i++) {
        try {
          if (await DBHelper.insertArticleIfAbsent(failed[i], requestedUrl, feed.subscriptionResetAt)) newCount++
        } catch (e) {
          writeError = (e as Error).message || 'RSS article write failed'
        }
      }
      if (writeError) throw new RssWriteFailure(writeError, newCount)
    }
    // Only a 304 can reuse the previous body's validators. A new response
    // may drop either or both headers independently.
    feed.etag = parseResult.etag ?? ''
    feed.lastModified = parseResult.lastModified ?? ''
    feed.lastSyncTime = Date.now()
    try {
      await DBHelper.updateFeedRefreshState(feed, requestedUrl)
    } catch (e) {
      throw new RssWriteFailure((e as Error).message, newCount)
    }
    hilog.info(DOMAIN, TAG, `syncFeed: ${newCount} new articles for "${feed.title}"` +
      (skippedFrontMatter > 0 ? `, ${skippedFrontMatter} front-matter skipped` : ''))
    return newCount
  }

  async syncAllFeeds(downloaded?: Map<number, string>, forceFull: boolean = false,
    onSuccess?: (feed: RssFeed) => void, canStart?: () => boolean): Promise<void> {
    const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
    for (let i = 0; i < feeds.length; i++) {
      if (canStart && !canStart()) break
      let inserted: number = 0
      try {
        if (!forceFull || downloaded?.get(feeds[i].id) !== RssParser.downloadKey(feeds[i])) {
          // A joined background task updates its own feed object, not this snapshot.
          const current: RssSyncTask | undefined = RssParser.inFlightSyncs.get(RssParser.requestKey(feeds[i]))
          const source: RssFeed = forceFull ? feeds[i] : (current?.feed ?? feeds[i])
          inserted = await this.syncFeed(feeds[i], forceFull, canStart)
          if (!canStart || canStart()) {
            onSuccess?.(feeds[i])
            // A 304 still needs a full retry when the selected feed has no cache.
            if (!source.notModifiedStreak) downloaded?.set(feeds[i].id, RssParser.downloadKey(source))
          }
        }
      } catch (e) {
        inserted = RssParser.insertedBeforeFailure(e as Error) ?? 0
        const err = e as BusinessError
        hilog.error(DOMAIN, TAG, `Failed to sync feed ${feeds[i].title}: ${err.message}`)
      }
      if (forceFull || inserted > 0) {
        try {
          await DBHelper.cleanupExpiredArticles(feeds[i].id, feeds[i].unreadRetentionDays,
            feeds[i].readRetentionDays, 'read')
        } catch (e) {
          hilog.warn(DOMAIN, TAG, `Failed to expire feed ${feeds[i].id}: ${(e as Error).message}`)
        }
      }
    }
  }

  // The list reads newest insert first. Insert in reverse source order on
  // both initial download and refresh, omitting recurring covers and TOCs.
  static articlesForInsert(articles: RssArticle[]): RssArticle[] {
    const batch: RssArticle[] = []
    for (let i = articles.length - 1; i >= 0; i--) {
      const article = articles[i]
      if (RssParser.isFrontMatterArticle(article.title)) continue
      if (!article.contentFingerprint) {
        article.contentFingerprint = RssParser.generateFingerprint(article.title, article.author, article.publishDate)
      }
      batch.push(article)
    }
    return batch
  }

  static generateFingerprint(title: string, author: string, date: string): string {
    const combined: string = title + '|' + author + '|' + date
    let hash: number = 0
    for (let i = 0; i < combined.length; i++) {
      const charCode: number = combined.charCodeAt(i)
      hash = ((hash << 5) - hash) + charCode
      hash = hash & 0xFFFFFFFF
    }
    return hash.toString()
  }

  /**
   * TOC-alert front/back matter that is not a readable paper. Matched as
   * exact title, prefix (e.g. "Table of Contents (Continued)") or suffix
   * (e.g. "... Publication Information") after case folding.
   */
  private static readonly FRONT_MATTER_PATTERNS: Array<string> = [
    'table of contents',
    'publication information',
    'scanning the issue',
    'blank page',
    'front cover',
    'back cover'
  ]

  static isFrontMatterArticle(title: string): boolean {
    const normalized: string = title.trim().toLowerCase()
    if (normalized.length === 0) {
      return false
    }
    for (let i = 0; i < RssParser.FRONT_MATTER_PATTERNS.length; i++) {
      const pattern: string = RssParser.FRONT_MATTER_PATTERNS[i]
      if (normalized === pattern || normalized.indexOf(pattern) === 0 ||
        (normalized.length > pattern.length && normalized.endsWith(pattern))) {
        return true
      }
    }
    return false
  }

  static parseDate(dateStr: string): number {
    if (dateStr.length === 0) {
      return 0
    }
    const timestamp: number = Date.parse(dateStr)
    if (isNaN(timestamp)) {
      return 0
    }
    return timestamp
  }

  static formatDate(dateStr: string): string {
    const ts: number = RssParser.parseDate(dateStr)
    if (ts === 0) {
      return dateStr
    }
    const d: Date = new Date(ts)
    const year: number = d.getFullYear()
    const month: number = d.getMonth() + 1
    const day: number = d.getDate()
    const monthStr: string = month < 10 ? '0' + month.toString() : month.toString()
    const dayStr: string = day < 10 ? '0' + day.toString() : day.toString()
    return `${year}/${monthStr}/${dayStr}`
  }

  private resetState(): void {
    this.isInItem = false
    this.itemAbout = ''
    this.linkText = ''
    this.currentTag = ''
    this.currentHref = ''
    this.feedTitle = ''
    this.feedDescription = ''
    this.feedLink = ''
    this.articles = []
    this.currentArticle = new RssArticle()
    this.feedFormat = ''
    this.documentRoot = ''
    this.depth = 0
    this.inChannel = false
    this.hasEntries = false
    this.itemDepth = 0
    this.titleDepth = 0
    this.titleText = ''
    this.articleTitleKey = ''
    this.pendingAttrs = []
  }

  private parseXml(xmlText: string): void {
    const encoder: util.TextEncoder = new util.TextEncoder()
    const bytes: Uint8Array = encoder.encodeInto(xmlText)
    const buffer: ArrayBuffer = new ArrayBuffer(bytes.byteLength)
    const view: Uint8Array = new Uint8Array(buffer)
    view.set(bytes)
    const parser: xml.XmlPullParser = new xml.XmlPullParser(buffer, 'UTF-8')
    const options: xml.ParseOptions = {
      ignoreNameSpace: true,
      tokenValueCallbackFunction: (eventType: xml.EventType, parseInfo: xml.ParseInfo): boolean => {
        this.handleToken(eventType, parseInfo)
        return true
      },
      attributeValueCallbackFunction: (name: string, value: string): boolean => {
        this.handleAttribute(name, value)
        return true
      }
    }
    try {
      parser.parseXml(options)
    } catch (e) {
      throw new Error('XML parse error: ' + (e as Error).message)
    }

    this.finishItem()
  }

  private finishItem(): void {
    if (!this.isInItem) return
    // Explicit GUIDs take precedence over the RSS 1.0 resource identity.
    if (!this.currentArticle.guid && this.itemAbout) {
      this.currentArticle.guid = this.itemAbout
      this.currentArticle.guidFromRdf = true
    }
    if (this.currentArticle.title.length > 0) {
      // Earlier releases trimmed each XML fragment individually. Preserve
      // that identity for GUID-less items while displaying the full title.
      if (this.articleTitleKey && this.articleTitleKey !== this.currentArticle.title &&
        this.articleTitleKey.replace(/\s/g, '') === this.currentArticle.title.replace(/\s/g, '')) {
        this.currentArticle.contentFingerprint = RssParser.generateFingerprint(this.articleTitleKey,
          this.currentArticle.author, this.currentArticle.publishDate)
      }
      this.articles.push(this.currentArticle)
    }
    this.articleTitleKey = ''
    this.itemDepth = 0
    this.itemAbout = ''
    this.isInItem = false
  }

  private handleToken(eventType: xml.EventType, parseInfo: xml.ParseInfo): void {
    if (eventType === xml.EventType.START_TAG) {
      const tagName: string = parseInfo.getName()
      this.depth++
      // Atom titles may contain XHTML. Nested tags and their attributes
      // are presentation only, never a link or another feed entry.
      if (this.titleDepth) {
        this.pendingAttrs = []
        return
      }
      if (this.depth === 1) this.documentRoot = tagName === 'rdf:RDF' ? 'RDF' : tagName
      if (this.depth === 2) {
        this.inChannel = (this.documentRoot === 'rss' || this.documentRoot === 'RDF') && tagName === 'channel'
      }
      this.currentTag = tagName
      this.currentHref = ''
      this.linkText = ''

      if (tagName === 'title') {
        const mainTitle = this.isInItem ? this.depth === this.itemDepth + 1 :
          (this.documentRoot === 'feed' && this.depth === 2) || (this.inChannel && this.depth === 3)
        if (mainTitle) this.titleDepth = this.depth
        this.titleText = ''
        this.currentTag = ''
        this.pendingAttrs = []
        return
      }

      if (tagName === 'item' || tagName === 'entry') {
        if ((this.documentRoot === 'feed' && this.depth === 2 && tagName === 'entry') ||
          (this.documentRoot === 'RDF' && this.depth === 2 && tagName === 'item') ||
          (this.inChannel && this.depth === 3 && tagName === 'item')) this.hasEntries = true
        this.finishItem()
        this.isInItem = true
        this.itemDepth = this.depth
        this.currentArticle = new RssArticle()
        this.flushPendingAttrs(tagName)
        return
      }

      this.flushPendingAttrs(tagName)
      if (tagName === 'RDF' || tagName === 'rss') {
        if (tagName === 'RDF') {
          this.feedFormat = 'RSS 1.0/RDF'
        } else {
          this.feedFormat = 'RSS 2.0'
        }
      } else if (tagName === 'feed') {
        this.feedFormat = 'Atom'
      }
    } else if (eventType === xml.EventType.END_TAG) {
      const tagName: string = parseInfo.getName()
      if (this.titleDepth) {
        if (this.titleDepth === this.depth) {
          const title = this.titleText.trim()
          if (this.isInItem) this.applyArticleField('title', title)
          else this.feedTitle = title
          this.titleDepth = 0
          this.titleText = ''
        }
        this.depth--
        return
      }
      if (this.depth === 2) this.inChannel = false
      this.depth--
      if (tagName === 'item' || tagName === 'entry') {
        this.finishItem()
        this.currentArticle = new RssArticle()
      }
      this.currentTag = ''
      this.currentHref = ''
    } else if (eventType === xml.EventType.TEXT || eventType === xml.EventType.CDSECT ||
      eventType === xml.EventType.ENTITY_REFERENCE) {
      const text: string = parseInfo.getText()
      if (this.titleDepth) {
        this.titleText += text
        if (this.isInItem && this.titleDepth === this.depth) this.articleTitleKey += text.trim()
        return
      }
      const trimmed: string = text.trim()
      if (trimmed.length === 0 || this.currentTag.length === 0) {
        return
      }
      if (this.currentTag === 'item' || this.currentTag === 'entry') {
        return
      }
      if (!this.isInItem) {
        this.applyFeedField(this.currentTag, trimmed)
      } else {
        this.applyArticleField(this.currentTag, trimmed)
      }
    }
  }

  private handleAttribute(name: string, value: string): boolean {
    const pair: AttrPair = new AttrPair()
    pair.name = name
    pair.value = value
    this.pendingAttrs.push(pair)
    return true
  }

  private flushPendingAttrs(tagName: string): void {
    for (let i = 0; i < this.pendingAttrs.length; i++) {
      this.applyAttribute(tagName, this.pendingAttrs[i].name, this.pendingAttrs[i].value)
    }
    this.pendingAttrs = []
  }

  private applyAttribute(tagName: string, attrName: string, attrValue: string): void {
    if (attrName === 'href') {
      this.currentHref = attrValue
      if (tagName === 'link') {
        if (this.isInItem) {
          if (this.currentArticle.link.length === 0) {
            this.currentArticle.link = attrValue
          } else if (attrValue.toLowerCase().endsWith('.pdf') && this.currentArticle.pdfLink.length === 0) {
            this.currentArticle.pdfLink = attrValue
          }
        } else {
          if (this.feedLink.length === 0) {
            this.feedLink = attrValue
          }
        }
      }
    }
    if (attrName === 'type' && attrValue === 'application/pdf' && this.currentHref.length > 0) {
      if (this.isInItem && tagName === 'link') {
        this.currentArticle.pdfLink = this.currentHref
      }
    }
    if ((attrName === 'about' || attrName === 'rdf:about') && tagName === 'item') {
      this.itemAbout = attrValue.trim()
    }
    if (attrName === 'version' && tagName === 'rss') {
      this.feedFormat = 'RSS ' + attrValue
    }
  }

  private applyFeedField(tagName: string, value: string): void {
    if (tagName === 'description' || tagName === 'subtitle') {
      this.feedDescription = value
    } else if (tagName === 'link') {
      if (value.length > 0) {
        this.linkText += value
        this.feedLink = this.linkText
      } else if (this.currentHref.length > 0) {
        this.feedLink = this.currentHref
      }
    }
  }

  private applyArticleField(tagName: string, value: string): void {
    // SAX can deliver ONE logical text node as several fragments (TEXT /
    // CDSECT / ENTITY_REFERENCE events, e.g. "A &amp; B" splits around the
    // entity), so every fragment of the same field must be appended in
    // arrival order. Overwriting kept only the last fragment: truncated
    // titles/summaries and drifting fingerprints. keywords already appends
    // (', ' separator); link keeps its href/text dual-channel semantics.
    if (tagName === 'title') {
      this.currentArticle.title =
        this.currentArticle.title.length > 0 ? this.currentArticle.title + value : value
    } else if (tagName === 'author' || tagName === 'creator' || tagName === 'authors') {
      this.currentArticle.author =
        this.currentArticle.author.length > 0 ? this.currentArticle.author + value : value
    } else if (tagName === 'pubDate' || tagName === 'published' || tagName === 'updated' || tagName === 'date') {
      this.currentArticle.publishDate =
        this.currentArticle.publishDate.length > 0 ? this.currentArticle.publishDate + value : value
    } else if (tagName === 'description' || tagName === 'summary' || tagName === 'content') {
      this.currentArticle.summary =
        this.currentArticle.summary.length > 0 ? this.currentArticle.summary + value : value
    } else if (tagName === 'guid' || tagName === 'id') {
      this.currentArticle.guid =
        this.currentArticle.guid.length > 0 ? this.currentArticle.guid + value : value
    } else if (tagName === 'link') {
      if (value.length > 0) {
        // TEXT, CDSECT and entity callbacks belong to one link element.
        // Reset on the next start tag so separate Atom hrefs stay separate.
        this.linkText += value
        this.currentArticle.link = this.linkText
      } else if (this.currentHref.length > 0) {
        this.currentArticle.link = this.currentHref
      }
    } else if (tagName === 'doi') {
      this.currentArticle.doi = value
    } else if (tagName === 'keywords' || tagName === 'category') {
      if (this.currentArticle.keywords.length > 0) {
        this.currentArticle.keywords = this.currentArticle.keywords + ', ' + value
      } else {
        this.currentArticle.keywords = value
      }
    } else if (tagName === 'source' || tagName === 'publisher') {
      this.currentArticle.publication = value
    }
  }
}
