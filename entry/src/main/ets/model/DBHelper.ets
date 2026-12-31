import relationalStore from '@ohos.data.relationalStore'
import { fileUri } from '@kit.CoreFileKit'
import common from '@ohos.app.ability.common'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { util } from '@kit.ArkTS'
import { RssFeed } from './RssFeed'
import { FeedManagementPlan } from './FeedManagement'
import { RssArticle } from './RssArticle'
import { LiteratureItem } from './LiteratureItem'
import { Attachment } from './Attachment'
import { ReadStatus } from './ReadStatus'
import { Collection } from './Collection'
import { Tag } from './Tag'
import { CloudOrganization, OrganizationLinkChange } from './CloudOrganization'
import { Note } from './Note'
import { Website } from './Website'
import { AiChat, AiMessage } from './AiChat'
import { PdfReadingState } from './PdfReadingState'
import { Sha256Compat } from '../utils/Sha256Compat'
import { ServiceMsg } from '../utils/ServiceMsg'

const DOMAIN: number = 0xA000
const TAG: string = 'DBHelper'

export interface WorkspaceSearchPage {
  rows: LiteratureItem[]
  total: number
}

export interface ArchiveFeedRevision {
  // Last unsubscribe preceding this registration. An offline peer may
  // receive the re-subscription without ever seeing the deletion itself.
  resetAt?: number
  // An old duplicate removal that left this URL subscribed. It must not
  // become a reset when the same event arrives from an offline device.
  repairedRemovalAt?: number
  // Additional independently repaired events for this subscription.
  repairedRemovals?: number[]
  // When a later, independent registration only saw older tombstones,
  // retain the confirmed cutoff followed by those inferred resets.
  observedResets?: number[]
  url: string
  changedAt: number
  active: boolean
}

export interface ArchiveNoteRevision {
  digest: string
  through: number
}

export interface ArchiveNoteUpdate {
  original: Note
  updated: Note
}

export interface BibtexSaveResult {
  id: number
  created: boolean
  linked: boolean
  createdItem?: LiteratureItem
}

interface RssDeferredOwner {
  id: number
  feedId: number
  contentFingerprint: string
  readModifiedAt: number
}

export interface ArchiveReadState {
  feedUrl: string
  addedKeys: Array<string>
  removedKeys: Array<string>
  addedAt?: Array<number>
  removedAt?: Array<number>
  guidEvidence?: Array<string>
}

/** A switch is authorized against both the attachment and the marks shown in the preview. */
export interface RssReadStamp {
  id: number
  feedId: number
  added: number
  clock: number
  favorite: boolean
}

interface RssIncomingReads {
  lastPending: number
  previouslyRead: Set<number>
}

interface RssReadBoundary extends RssIncomingReads {
  firstArticle: number
}

export interface PdfVersionSwitch {
  mergeHistory?: boolean
  historyBaseline?: PdfAnnotationSnapshot | null
  reviewedDigest?: string
  previousDigest?: string
  baseline: PdfAnnotationSnapshot | null
  migrated: string
  archive: boolean
  invalidate: () => void
}

export interface PdfVersionData {
  digest?: string
  cloud?: boolean
  // Local download hints are not part of a portable reader snapshot.
  cloudTarget?: string
  supplement?: boolean
  removedSupplement?: boolean
  marks: PdfAnnotationSnapshot | null
  reading: PdfReadingState | null
  archive: boolean
}

export class PdfAnnotationSnapshot {
  annotationsJson: string = '[]'
  modifiedTime: number = 0

  // Object field order varies across ArkWeb and backup versions. Preserve
  // array order (including ink paths and highlight rectangles) and the raw
  // stored JSON used for conditional updates and rollback.
  private static annotationValueKey(value: Object): string {
    if (value === null || typeof value !== 'object') return JSON.stringify(value)
    if (Array.isArray(value)) {
      const entries: Object[] = value as Object[]
      return '[' + entries.map((entry: Object): string =>
        PdfAnnotationSnapshot.annotationValueKey(entry)).join(',') + ']'
    }
    const fields: Record<string, Object> = value as Record<string, Object>
    return '{' + Object.keys(fields).sort().map((key: string): string =>
      JSON.stringify(key) + ':' + PdfAnnotationSnapshot.annotationValueKey(fields[key])).join(',') + '}'
  }

  static annotationKey(raw: string): string {
    try {
      return PdfAnnotationSnapshot.annotationValueKey(JSON.parse(raw) as Object)
    } catch (_invalid) {
      return raw
    }
  }

  private static objectList(value: Object): boolean {
    if (!Array.isArray(value)) return false
    return (value as Object[]).every((entry: Object): boolean =>
      entry !== null && typeof entry === 'object' && !Array.isArray(entry))
  }

  // Legacy geometry is page-relative. Preserve numeric strings accepted by
  // the old viewer, but never let a missing coordinate turn into NaN on export.
  private static validGeometry(value: Object, rectangle: boolean): boolean {
    if (!PdfAnnotationSnapshot.objectList(value)) return false
    const entries: Record<string, Object>[] = value as Record<string, Object>[]
    const keys: string[] = rectangle ? ['x', 'y', 'w', 'h'] : ['x', 'y']
    for (let i: number = 0; i < entries.length; i++) {
      for (let j: number = 0; j < keys.length; j++) {
        const part: Object = entries[i][keys[j]]
        if (typeof part !== 'number' && !(typeof part === 'string' && part.trim().length > 0)) return false
        const n: number = Number(part)
        if (!Number.isFinite(n) || Math.abs(n) > Number.MAX_SAFE_INTEGER) return false
      }
    }
    return true
  }

  private static validPage(value: Object, first: number): boolean {
    if (typeof value !== 'number' && !(typeof value === 'string' && value.trim().length > 0)) return false
    return Number.isSafeInteger(Number(value)) && Number(value) >= first
  }

  /** Older readers could drag an area outside the sheet or create a note
   * exactly on a clipped edge. Repair a parsed copy only for local display
   * and backup. Remote snapshots still have to pass strict validation. */
  static recoverLocalBounds(raw: string): string {
    if (!raw.includes('area') && !raw.includes('note') && !raw.includes('text')) return raw
    try {
      const parsed: Object = JSON.parse(raw) as Object
      const value: Object = typeof parsed === 'string' ? JSON.parse(parsed) as Object : parsed
      if (!PdfAnnotationSnapshot.objectList(value)) return raw
      const items: Record<string, Object>[] = value as Record<string, Object>[]
      let changed: boolean = false
      for (let i: number = 0; i < items.length; i++) {
        const row: Record<string, Object> = items[i]
        const box: boolean = row['type'] === 'area'
        if (!box && row['type'] !== 'note' && row['type'] !== 'text') continue
        if (!PdfAnnotationSnapshot.validGeometry([row], box)) return raw
        const x: number = Number(row['x'])
        const y: number = Number(row['y'])
        if (box) {
          const w: number = Number(row['w'])
          const h: number = Number(row['h'])
          if (w <= 0 || h <= 0) return raw
          if (x >= 1 || x + w <= 0) {
            row['x'] = x >= 1 ? Math.max(0, 1 - Math.max(w, 0.004)) : 0
            changed = true
          }
          if (y >= 1 || y + h <= 0) {
            row['y'] = y >= 1 ? Math.max(0, 1 - Math.max(h, 0.004)) : 0
            changed = true
          }
        } else {
          if (x === 1) {
            row['x'] = 0.95
            changed = true
          }
          if (y === 1) {
            row['y'] = 0.95
            changed = true
          }
        }
      }
      if (changed && PdfAnnotationSnapshot.validPayload(items)) return JSON.stringify(items)
    } catch (_invalid) {
      // Retain the original for the reader's existing read-only recovery.
    }
    return raw
  }

  /** Reject malformed elements before rendering or comparing a remote clear.
   * Unknown fields remain intact for newer viewer versions. */
  static validPayload(value: Object): boolean {
    if (!PdfAnnotationSnapshot.objectList(value)) return false
    const items: Record<string, Object>[] = value as Record<string, Object>[]
    const ids: Set<string> = new Set<string>()
    for (let i: number = 0; i < items.length; i++) {
      const item: Record<string, Object> = items[i]
      // The viewer and DOM address annotations by ID. A duplicate could
      // remove multiple annotations with one delete command.
      const id: Object = item['id']
      if (typeof id !== 'string' && !(typeof id === 'number' && Number.isSafeInteger(id))) return false
      const key: string = String(id).trim()
      if (!key || ids.has(key)) return false
      ids.add(key)
      if (item['rects'] !== undefined && !PdfAnnotationSnapshot.validGeometry(item['rects'], true)) return false
      if (item['points'] !== undefined && !PdfAnnotationSnapshot.validGeometry(item['points'], false)) return false
      if (item['type'] === 'ink') {
        const points: Record<string, Object>[] = item['points'] as Record<string, Object>[]
        if (!points || points.length < 2 || !PdfAnnotationSnapshot.validPage(item['page'], 1)) return false
        if (points.some((point: Record<string, Object>): boolean =>
          Number(point['x']) < 0 || Number(point['x']) > 1 ||
          Number(point['y']) < 0 || Number(point['y']) > 1)) return false
      }
      if (item['positions'] !== undefined && !PdfAnnotationSnapshot.objectList(item['positions'])) return false
      const positions: Object[] = item['positions'] === undefined ? [] : (item['positions'] as Object[]).slice()
      // The viewer consults positions before position, even for an empty array.
      const textMark: boolean = item['type'] === 'textHighlight' || item['type'] === 'underline'
      const box: boolean = item['type'] === 'area'
      const anchored: boolean = box || item['type'] === 'note' || item['type'] === 'text'
      const needsPage: boolean = textMark || anchored || item['type'] === 'ink'
      if (needsPage && item['positions'] !== undefined && positions.length === 0) return false
      if (item['position'] !== undefined) positions.push(item['position'])
      if (!PdfAnnotationSnapshot.objectList(positions)) return false
      if (anchored) {
        if (positions.length === 0 && !PdfAnnotationSnapshot.validPage(item['page'], 1)) return false
        if (!PdfAnnotationSnapshot.validGeometry([item], box)) return false
        const x: number = Number(item['x'])
        const y: number = Number(item['y'])
        if (box) {
          const w: number = Number(item['w'])
          const h: number = Number(item['h'])
          if (w <= 0 || h <= 0 || x >= 1 || y >= 1 || x + w <= 0 || y + h <= 0) return false
        } else if (x < 0 || y < 0 || x >= 1 || y >= 1) return false
      }
      if (textMark && positions.length === 0) {
        const legacy: Record<string, Object>[] = item['rects'] as Record<string, Object>[]
        if (!legacy || legacy.length === 0 || !PdfAnnotationSnapshot.validPage(item['page'], 1)) return false
        // Partly clipped legacy highlights are still visible. Rects in
        // PDF coordinates below use document units, not page fractions.
        if (legacy.some((r: Record<string, Object>): boolean =>
          Number(r['w']) <= 0 || Number(r['h']) <= 0 || Number(r['x']) >= 1 || Number(r['y']) >= 1 ||
          Number(r['x']) + Number(r['w']) <= 0 || Number(r['y']) + Number(r['h']) <= 0)) return false
      }
      for (let j: number = 0; j < positions.length; j++) {
        const position: Record<string, Object> = positions[j] as Record<string, Object>
        const rects: Object = position['rects']
        if (needsPage && !PdfAnnotationSnapshot.validPage(position['pageIndex'], 0)) return false
        if (textMark && rects === undefined) return false
        if (rects === undefined) continue
        if (!Array.isArray(rects)) return false
        const list: Object[] = rects as Object[]
        if (textMark && list.length === 0) return false
        for (let k: number = 0; k < list.length; k++) {
          const rect: number[] = list[k] as number[]
          if (!Array.isArray(rect) || rect.length < 4 || !rect.every((n: number): boolean => Number.isFinite(n))) {
            return false
          }
          if (textMark && (rect[0] === rect[2] || rect[1] === rect[3])) return false
        }
      }
    }
    return true
  }
}
// Bump only when a one-time, potentially full-table maintenance operation changes.
// 4: seen-memory backfill (rss_seen_articles) — devices that already ran v3
// (AI-chat orphan cleanup, intermediate 2.4.17 builds) must still backfill.
// 5: purge TOC-alert front-matter rows ("Table of Contents", "... Publication
// Information", "Scanning the Issue", ...) that older builds inserted.
// 6: separate cached articles that reused a previous RDF owner's GUID.
// 15: retry paired reads retained across late DOI assignment and v14 upgrades.
// 16: recover confirmed retired DOI aliases and v12 reset cohorts.
// 17: preserve read-only DOI provenance and replay parked companion keys.
// 18: preserve scoped read keys across eviction and deferred restoration.
// 19: separate independent retired DOI choices and recover proven link reads.
// 20: release verified choices cached during a GUID source change.
// 21: retain DOI scope across old archive relays and publisher corrections.
const DATABASE_MAINTENANCE_VERSION: number = 21
const CITEORA_MAINTENANCE_KEY: string = 'databaseMaintenanceVersion'
// FTS is an optional capability and therefore has an independent marker. A
// failed FTS rebuild must never mark the required database maintenance as
// failed, or claim that the optional index is current.
const FTS_MAINTENANCE_VERSION: number = 1
const CITEORA_FTS_MAINTENANCE_KEY: string = 'ftsMaintenanceVersion'
const SQL_CREATE_APP_METADATA_TABLE: string = `
  CREATE TABLE IF NOT EXISTS citeora_app_metadata (
    metadataKey TEXT PRIMARY KEY,
    metadataValue TEXT DEFAULT ''
  )
`

const SQL_CREATE_FEEDS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS rss_feeds (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    url TEXT NOT NULL,
    title TEXT NOT NULL,
    description TEXT DEFAULT '',
    link TEXT DEFAULT '',
    lastSyncTime INTEGER DEFAULT 0,
    autoRefreshInterval INTEGER DEFAULT 30,
    unreadRetentionDays INTEGER DEFAULT 30,
    readRetentionDays INTEGER DEFAULT 3,
    refreshIntervalMinutes INTEGER DEFAULT 60,
    settingsAt INTEGER NOT NULL DEFAULT 0,
    notModifiedStreak INTEGER DEFAULT 0
  )
`

const SQL_ALTER_FEEDS_ADD_UNREAD_RETENTION: string = `
  ALTER TABLE rss_feeds ADD COLUMN unreadRetentionDays INTEGER DEFAULT 30
`
const SQL_ALTER_FEEDS_ADD_READ_RETENTION: string = `
  ALTER TABLE rss_feeds ADD COLUMN readRetentionDays INTEGER DEFAULT 3
`
const SQL_ALTER_FEEDS_ADD_REFRESH_INTERVAL: string = `
  ALTER TABLE rss_feeds ADD COLUMN refreshIntervalMinutes INTEGER DEFAULT 60
`

const SQL_CREATE_ARTICLES_TABLE: string = `
  CREATE TABLE IF NOT EXISTS rss_articles (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    feedId INTEGER NOT NULL,
    title TEXT DEFAULT '',
    author TEXT DEFAULT '',
    publishDate TEXT DEFAULT '',
    publication TEXT DEFAULT '',
    summary TEXT DEFAULT '',
    doi TEXT DEFAULT '',
    keywords TEXT DEFAULT '',
    link TEXT DEFAULT '',
    pdfLink TEXT DEFAULT '',
    guid TEXT DEFAULT '',
    contentFingerprint TEXT DEFAULT '',
    isRead INTEGER DEFAULT 0,
    readModifiedAt INTEGER NOT NULL DEFAULT 0,
    readDoiKey TEXT NOT NULL DEFAULT '',
    dateAdded INTEGER DEFAULT 0
  )
`

// RDF publishers may change the URL used as a GUID. Older peers still
// address the same cached article by the previous key.
const SQL_CREATE_RSS_ALIASES_TABLE: string =
  'CREATE TABLE IF NOT EXISTS rss_guid_aliases (' +
  'feedId INTEGER NOT NULL, articleKey TEXT NOT NULL, articleId INTEGER NOT NULL, PRIMARY KEY(feedId,articleKey))'

const SQL_DELETE_RSS_ALIASES: string =
  'CREATE TRIGGER IF NOT EXISTS rss_delete_aliases AFTER DELETE ON rss_articles BEGIN ' +
  'DELETE FROM rss_guid_aliases WHERE articleId=OLD.id; END'

// Keep the GUIDs for an evicted article together for the lifetime of its
// seen markers. Article ids are AUTOINCREMENT and never sent to other peers.
const SQL_CREATE_RSS_RDF_KEYS: string =
  'CREATE TABLE IF NOT EXISTS rss_rdf_keys (feedId INTEGER NOT NULL, articleKey TEXT NOT NULL, ' +
  'articleId INTEGER NOT NULL, doi TEXT NOT NULL, fingerprint TEXT NOT NULL, link TEXT NOT NULL, ' +
  "readDoiKey TEXT NOT NULL DEFAULT '', " +
  'PRIMARY KEY(feedId,articleKey))'

const SQL_RESET_RSS_RDF_KEYS: string =
  'CREATE TRIGGER IF NOT EXISTS rss_reset_rdf_keys AFTER UPDATE OF url ON rss_feeds WHEN OLD.url<>NEW.url ' +
  'BEGIN DELETE FROM rss_rdf_keys WHERE feedId=OLD.id; END'

// An archive can arrive before the feed's first refresh. Keep the read
// clock on disk and on the wire until the article itself has arrived.
const SQL_CREATE_RSS_PENDING_TABLE: string = `
  CREATE TABLE IF NOT EXISTS rss_pending_reads (
    feedId INTEGER NOT NULL,
    articleKey TEXT NOT NULL,
    isRead INTEGER NOT NULL,
    readModifiedAt INTEGER NOT NULL,
    PRIMARY KEY (feedId, articleKey)
  )
`

// A provisional removal may later be identified as the old duplicate
// subscription bug. Keep suppressed choices local and out of archives.
const SQL_CREATE_RSS_DEFERRED_TABLE: string = `
  CREATE TABLE IF NOT EXISTS rss_deferred_reads (
    feedId INTEGER NOT NULL,
    articleKey TEXT NOT NULL,
    isRead INTEGER NOT NULL,
    readModifiedAt INTEGER NOT NULL,
    barrier INTEGER NOT NULL,
    PRIMARY KEY (feedId,articleKey,barrier,readModifiedAt,isRead)
  )
`

// The DOI and the citation fingerprint stay stable across tracking
// parameters and late GUID assignment. Never turn URL-like metadata,
// private keys or an empty fingerprint into a portable DOI alias.
function rssDoiReadKeySql(prefix: string, fingerprint: string = 'contentFingerprint'): string {
  const fp: string = prefix + fingerprint
  // Match localRssKeyUnlocked on both components. SQLite GLOB '*' also
  // matches non-digits, so check the entire registrant before using this
  // alias in place of a portable URL. Preserve the publisher's stored DOI.
  const spaces: string = 'char(9,10,11,12,13,32,160,5760,8192,8193,8194,8195,8196,8197,8198,' +
    '8199,8200,8201,8202,8232,8233,8239,8287,12288,65279)'
  return "(SELECT char(31)||'rssdoi:'||fp||':'||identifier FROM (" +
    "SELECT substr(raw,instr(raw,'10.')) AS identifier," + fp + ' AS fp FROM (' +
    "SELECT CASE WHEN substr(source,1,4)='doi:' THEN ltrim(substr(source,5)," + spaces + ') ELSE source END AS raw ' +
    'FROM (SELECT lower(trim(' + prefix + 'doi,' + spaces + ')) AS source)) ' +
    "WHERE rtrim(substr(raw,1,instr(raw,'10.')-1)," + spaces + ') IN ' +
    "('','https://doi.org/','http://doi.org/','https://dx.doi.org/','http://dx.doi.org/')) " +
    "WHERE (fp GLOB '[0-9]*' OR fp GLOB '-[0-9]*') AND substr(fp,2) NOT GLOB '*[^0-9]*' " +
    "AND identifier GLOB '10.*/?*' AND instr(identifier,'/') BETWEEN 8 AND 13 " +
    "AND substr(identifier,4,instr(identifier,'/')-4) NOT GLOB '*[^0-9]*' " +
    "AND identifier NOT GLOB ('*[?#@'||char(31)||" + spaces + "||']*'))"
}

// An invalid publisher DOI cannot identify an article by itself. A bare
// URL fallback would transfer reads across two different DOI values.
// Include both fields locally and export only the digest of that pair.
function rssOpaqueKeySql(prefix: string): string {
  const fp: string = prefix + 'contentFingerprint'
  return "CASE WHEN " + prefix + "guid='' AND trim(" + prefix + "doi)<>'' AND " + fp + "<>'' " +
    "AND substr(" + fp + ",1,1)<>char(31) AND (" + rssDoiReadKeySql(prefix) + ') IS NULL THEN ' +
    "char(31)||'rssraw:'||" + fp + "||':'||trim(" + prefix + 'link)||char(31)||trim(' + prefix + 'doi) END'
}

// Keep a verified DOI constraint on the read, without changing article
// metadata. A later DOI supplied by the feed always takes precedence.
function rssLiveDoiKeySql(prefix: string): string {
  return "CASE WHEN trim(" + prefix + "doi)='' THEN nullif(" + prefix + "readDoiKey,'') ELSE " +
    rssDoiReadKeySql(prefix) + ' END'
}

const SQL_RETIRED_DOI_KEY: string = "CASE WHEN k.doi='' THEN nullif(k.readDoiKey,'') ELSE " +
  rssDoiReadKeySql('k.', 'fingerprint') + ' END'

const SQL_RSS_OPAQUE: string = rssOpaqueKeySql('')

// Use the same normalized clock and unread tie break as exportReadState.
// When promoting a cached RDF row, its existing choice also competes.
const SQL_RSS_LINKED_KEY: string = "CASE WHEN NEW.guid='' AND NEW.contentFingerprint<>'' AND trim(NEW.link)<>'' " +
  "THEN char(31)||'rssread:'||NEW.contentFingerprint||':'||trim(NEW.link) END"
const SQL_RSS_TRIGGER_KEYS: string = '(NEW.guid,NEW.contentFingerprint,' + SQL_RSS_LINKED_KEY + ',' +
  rssLiveDoiKeySql('NEW.') + ',' + rssOpaqueKeySql('NEW.') + ')'
const SQL_RSS_PENDING_BODY: string = `
  WHEN EXISTS (SELECT 1 FROM rss_pending_reads WHERE feedId = NEW.feedId
    AND articleKey IN ${SQL_RSS_TRIGGER_KEYS})
  BEGIN
    -- A scoped DOI and a reused GUID can arrive before the first
    -- download. Discard only the unscoped duplicate once the article
    -- confirms the DOI. The winning DOI edit still uses the normal clock.
    DELETE FROM rss_pending_reads WHERE feedId=NEW.feedId AND articleKey=NEW.guid AND NEW.guid<>''
      AND EXISTS (SELECT 1 FROM rss_pending_reads p JOIN rss_seen_articles s
        ON s.feedId=p.feedId AND s.identityKey=char(31)||'rdfprivate:scope:'||p.articleKey
        WHERE p.feedId=NEW.feedId AND p.articleKey=${rssLiveDoiKeySql('NEW.')});
    INSERT OR REPLACE INTO rss_seen_articles(feedId,identityKey,lastSeenAt)
      SELECT feedId,articleKey,strftime('%s','now')*1000 FROM rss_pending_reads
      WHERE feedId=NEW.feedId AND articleKey=${SQL_RSS_LINKED_KEY};
    UPDATE rss_articles SET (isRead, readModifiedAt) =
      (SELECT isRead, CASE WHEN typeof(readModifiedAt)='integer' AND readModifiedAt BETWEEN 0 AND 8640000000000000
         THEN readModifiedAt ELSE coalesce((SELECT r.resetAt+1 FROM feed_revisions r
           JOIN rss_feeds f ON f.url=r.url WHERE f.id=NEW.feedId AND r.active=1
           AND r.resetAt>=0 AND r.resetAt<8640000000000000),1) END AS stamp
       FROM (SELECT isRead,readModifiedAt FROM rss_pending_reads WHERE feedId=NEW.feedId
             AND articleKey IN ${SQL_RSS_TRIGGER_KEYS}
             UNION ALL SELECT NEW.isRead,NEW.readModifiedAt WHERE NEW.readModifiedAt<>0)
       ORDER BY stamp DESC, isRead ASC LIMIT 1)
      WHERE id = NEW.id;
    DELETE FROM rss_pending_reads WHERE feedId = NEW.feedId
      AND articleKey IN ${SQL_RSS_TRIGGER_KEYS};
  END
`

const SQL_APPLY_RSS_PENDING: string = `
  CREATE TRIGGER IF NOT EXISTS rss_apply_pending_read_v2 AFTER INSERT ON rss_articles
  ${SQL_RSS_PENDING_BODY}
`

const SQL_APPLY_RSS_PROMOTED: string = `
  CREATE TRIGGER IF NOT EXISTS rss_apply_promoted_guid AFTER UPDATE OF guid ON rss_articles
  ${SQL_RSS_PENDING_BODY}
`

const SQL_RESET_RSS_PENDING: string = `
  CREATE TRIGGER IF NOT EXISTS rss_reset_feed_cache AFTER UPDATE OF url ON rss_feeds
  WHEN OLD.url <> NEW.url
  BEGIN
    DELETE FROM rss_pending_reads WHERE feedId = OLD.id;
    DELETE FROM rss_articles WHERE feedId = OLD.id;
    DELETE FROM rss_seen_articles WHERE feedId = OLD.id;
    DELETE FROM read_state_snapshots WHERE feedId = OLD.id;
    UPDATE rss_feeds SET etag = '', lastModified = '', lastSyncTime = 0, notModifiedStreak = 0 WHERE id = NEW.id;
  END
`

const SQL_CREATE_RSS_SEEN_ARTICLES_TABLE: string = `
  CREATE TABLE IF NOT EXISTS rss_seen_articles (
    feedId INTEGER NOT NULL,
    identityKey TEXT NOT NULL,
    lastSeenAt INTEGER DEFAULT 0,
    retainedAt INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (feedId, identityKey)
  )
`

const SQL_ALTER_ARTICLES_ADD_DATE_ADDED: string = `
  ALTER TABLE rss_articles ADD COLUMN dateAdded INTEGER DEFAULT 0
`

const SQL_CREATE_LOCAL_ARTICLES_TABLE: string = `
  CREATE TABLE IF NOT EXISTS local_articles (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    title TEXT NOT NULL DEFAULT '',
    author TEXT DEFAULT '',
    year INTEGER DEFAULT 0,
    publication TEXT DEFAULT '',
    doi TEXT DEFAULT '',
    keywords TEXT DEFAULT '',
    summary TEXT DEFAULT '',
    filePath TEXT DEFAULT '',
    fileType TEXT DEFAULT 'pdf',
    link TEXT DEFAULT '',
    readStatus INTEGER DEFAULT 0,
    isStarred INTEGER DEFAULT 0,
    dateAdded INTEGER DEFAULT 0,
    dateModified INTEGER DEFAULT 0,
    deletedAt INTEGER DEFAULT 0,
    itemType TEXT DEFAULT '',
    volume TEXT DEFAULT '',
    issue TEXT DEFAULT '',
    pages TEXT DEFAULT '',
    publisher TEXT DEFAULT '',
    conference TEXT DEFAULT ''
  )
`

const SQL_CREATE_COLLECTIONS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS collections (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL DEFAULT '',
    parentId INTEGER DEFAULT 0,
    sortOrder INTEGER DEFAULT 0,
    dateAdded INTEGER DEFAULT 0
  )
`

const SQL_CREATE_COLLECTION_ARTICLES_TABLE: string = `
  CREATE TABLE IF NOT EXISTS collection_articles (
    collectionId INTEGER NOT NULL,
    articleId INTEGER NOT NULL,
    PRIMARY KEY (collectionId, articleId)
  )
`

const SQL_CREATE_TAGS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS tags (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL UNIQUE
  )
`

const SQL_CREATE_ARTICLE_TAGS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS article_tags (
    articleId INTEGER NOT NULL,
    tagId INTEGER NOT NULL,
    PRIMARY KEY (articleId, tagId)
  )
`

const SQL_CREATE_NOTE_REVISIONS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS note_revisions (
    articleId INTEGER NOT NULL, digest TEXT NOT NULL, through INTEGER NOT NULL,
    PRIMARY KEY(articleId, digest)
  )
`
const SQL_CREATE_FEED_REVISIONS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS feed_revisions (
    url TEXT PRIMARY KEY, changedAt INTEGER NOT NULL, active INTEGER NOT NULL, resetAt INTEGER NOT NULL DEFAULT 0
  )
`

const SQL_CREATE_NOTES_TABLE: string = `
  CREATE TABLE IF NOT EXISTS notes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    articleId INTEGER NOT NULL,
    content TEXT DEFAULT '',
    dateAdded INTEGER DEFAULT 0,
    dateModified INTEGER DEFAULT 0
  )
`

const SQL_CREATE_PDF_ANNOTATIONS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS pdf_annotations (
    articleId INTEGER PRIMARY KEY,
    annotationsJson TEXT DEFAULT '[]',
    modifiedTime INTEGER DEFAULT 0
  )
`

const SQL_CREATE_AI_CHATS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS ai_chats (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    articleId INTEGER NOT NULL,
    title TEXT DEFAULT '',
    model TEXT DEFAULT '',
    sourceId TEXT NOT NULL DEFAULT '',
    createdAt INTEGER DEFAULT 0,
    updatedAt INTEGER DEFAULT 0
  )
`

const SQL_CREATE_PDF_READING_STATES_TABLE: string = `
  CREATE TABLE IF NOT EXISTS pdf_reading_states (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    articleId INTEGER NOT NULL UNIQUE,
    currentPage INTEGER DEFAULT 0,
    totalPages INTEGER DEFAULT 0,
    lastReadTime INTEGER DEFAULT 0,
    zoomScale REAL DEFAULT 1.0,
    viewMode TEXT DEFAULT 'continuous',
    fitMode TEXT DEFAULT 'width'
  )
`

const SQL_CREATE_AI_MESSAGES_TABLE: string = `
  CREATE TABLE IF NOT EXISTS ai_messages (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    chatId INTEGER NOT NULL,
    role TEXT DEFAULT 'assistant',
    kind TEXT DEFAULT 'followup',
    content TEXT DEFAULT '',
    promptTokens INTEGER DEFAULT 0,
    completionTokens INTEGER DEFAULT 0,
    createdAt INTEGER DEFAULT 0
  )
`

const SQL_CREATE_WEBSITES_TABLE: string = `
  CREATE TABLE IF NOT EXISTS websites (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    url TEXT NOT NULL,
    iconUrl TEXT DEFAULT '',
    sortOrder INTEGER DEFAULT 0,
    dateAdded INTEGER DEFAULT 0,
    isBuiltin INTEGER DEFAULT 0
  )
`

const SQL_CREATE_ATTACHMENTS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS attachments (
    id TEXT PRIMARY KEY,
    itemId INTEGER NOT NULL,
    fileName TEXT DEFAULT 'original.pdf',
    relativePath TEXT DEFAULT '',
    fileSize INTEGER DEFAULT 0,
    mimeType TEXT DEFAULT 'application/pdf',
    isPrimary INTEGER DEFAULT 1,
    createdTime INTEGER DEFAULT 0,
    promotionDigest TEXT NOT NULL DEFAULT ''
  )
`

const SQL_CREATE_EXTERNAL_MANAGED_PATHS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS external_managed_paths (
    rootUri TEXT NOT NULL,
    pathType TEXT NOT NULL,
    relativePath TEXT NOT NULL,
    itemId INTEGER DEFAULT 0,
    PRIMARY KEY (rootUri, pathType, relativePath)
  )
`

// Local synchronization bookkeeping. These tables are indexes/queues only;
// the user-visible local and WebDAV trees keep the same relative paths.
const SQL_CREATE_CLOUD_SYNC_EVENTS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS cloud_sync_events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    itemId INTEGER DEFAULT 0,
    itemKey TEXT DEFAULT '',
    attachmentId TEXT DEFAULT '',
    operation TEXT NOT NULL DEFAULT 'update',
    revision INTEGER DEFAULT 0,
    createdAt INTEGER DEFAULT 0,
    deviceId TEXT DEFAULT '',
    status TEXT DEFAULT 'pending',
    retryCount INTEGER DEFAULT 0
  )
`

const SQL_CREATE_READ_SNAPSHOTS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS read_state_snapshots (
    feedId INTEGER NOT NULL,
    articleKey TEXT NOT NULL,
    PRIMARY KEY (feedId, articleKey)
  )
`

const SQL_CREATE_CLOUD_SYNC_OBJECTS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS cloud_sync_objects (
    objectKey TEXT PRIMARY KEY,
    itemId INTEGER DEFAULT 0,
    itemKey TEXT DEFAULT '',
    attachmentId TEXT DEFAULT '',
    localPath TEXT DEFAULT '',
    remotePath TEXT NOT NULL UNIQUE,
    sha256 TEXT DEFAULT '',
    etag TEXT DEFAULT '',
    revision INTEGER DEFAULT 0,
    syncState TEXT DEFAULT 'synced',
    modifiedAt INTEGER DEFAULT 0
  )
`

/** Zotero-style stable per-item sync identity: generated locally at first
 * use, survives metadata edits (DOI/title changes) and never depends on
 * server assignment. */
const SQL_CREATE_ITEM_SYNC_KEYS_TABLE: string = `
  CREATE TABLE IF NOT EXISTS item_sync_keys (
    itemId INTEGER PRIMARY KEY,
    syncKey TEXT NOT NULL
  )
`

const SQL_CREATE_CLOUD_SYNC_DEVICES_TABLE: string = `
  CREATE TABLE IF NOT EXISTS cloud_sync_devices (
    deviceId TEXT PRIMARY KEY,
    displayName TEXT DEFAULT '',
    lastPullRevision INTEGER DEFAULT 0,
    lastPushRevision INTEGER DEFAULT 0,
    lastSeenAt INTEGER DEFAULT 0
  )
`

// Unlike object-path cleanup, an archive deletion may arrive before a device
// has received an article. No placeholder literature row should be created.
const SQL_CREATE_REMOTE_DELETES: string = `
  CREATE TABLE IF NOT EXISTS archive_remote_deletes (
    identityKey TEXT PRIMARY KEY, deletedAt INTEGER NOT NULL, payload TEXT NOT NULL
  )
`

const SQL_CREATE_CLOUD_SYNC_TOMBSTONES_TABLE: string = `
  CREATE TABLE IF NOT EXISTS cloud_sync_tombstones (
    objectKey TEXT PRIMARY KEY,
    itemKey TEXT DEFAULT '',
    attachmentId TEXT DEFAULT '',
    remotePath TEXT DEFAULT '',
    deletedAt INTEGER DEFAULT 0,
    revision INTEGER DEFAULT 0,
    deviceId TEXT DEFAULT '',
    acknowledgedAt INTEGER DEFAULT 0
  )
`

const STORE_CONFIG: relationalStore.StoreConfig = {
  name: 'Citeora.db',
  securityLevel: relationalStore.SecurityLevel.S1
}

export class CloudSyncTombstoneRecord {
  itemKey: string = ''
  deletedAt: number = 0
}

export class CloudSyncObjectRecord {
  itemId: number = 0
  itemKey?: string
  attachmentId: string = ''
  remotePath: string = ''
  sha256: string = ''
  etag: string = ''
}

/** A scheduling snapshot, never authorization to replace an existing cloud file. */
export class CloudAutoWork {
  eventId: number = 0
  hasChanges: boolean = false
  uploadIds: number[] = []
  identityIds: number[] = []
  downloadIds: number[] = []
  remoteIds: number[] = []
  deleted: number = 0
}

interface PendingCloudPdf extends PdfVersionData {
  preservedPdfProof?: string
}

/** Lightweight row update used by updateCollectionSortOrders (drag-sort persistence). */
export class CollectionSortUpdate {
  id: number = 0
  sortOrder: number = 0
}

// ---- FTS5 full-text search ----

const SQL_CREATE_FTS_TABLE: string = `
  CREATE VIRTUAL TABLE IF NOT EXISTS local_articles_fts USING fts5(
    title, author, keywords, summary, publication, doi,
    content='local_articles',
    content_rowid='id',
    tokenize='unicode61'
  )
`

const SQL_FTS_INSERT_TRIGGER: string = `
  CREATE TRIGGER IF NOT EXISTS local_articles_ai AFTER INSERT ON local_articles BEGIN
    INSERT INTO local_articles_fts(rowid, title, author, keywords, summary, publication, doi)
    VALUES (new.id, new.title, new.author, new.keywords, new.summary, new.publication, new.doi);
  END
`

const SQL_FTS_DELETE_TRIGGER: string = `
  CREATE TRIGGER IF NOT EXISTS local_articles_ad AFTER DELETE ON local_articles BEGIN
    INSERT INTO local_articles_fts(local_articles_fts, rowid, title, author, keywords, summary, publication, doi)
    VALUES ('delete', old.id, old.title, old.author, old.keywords, old.summary, old.publication, old.doi);
  END
`

const SQL_FTS_UPDATE_TRIGGER: string = `
  CREATE TRIGGER IF NOT EXISTS local_articles_au
  AFTER UPDATE OF title, author, keywords, summary, publication, doi ON local_articles BEGIN
    INSERT INTO local_articles_fts(local_articles_fts, rowid, title, author, keywords, summary, publication, doi)
    VALUES ('delete', old.id, old.title, old.author, old.keywords, old.summary, old.publication, old.doi);
    INSERT INTO local_articles_fts(rowid, title, author, keywords, summary, publication, doi)
    VALUES (new.id, new.title, new.author, new.keywords, new.summary, new.publication, new.doi);
  END
`

export interface CollectionDeletionPreview {
  ids: number[]
  articleCount: number
  stamp: string
}

interface BibKeyRules {
  alternative?: (base: string, item: LiteratureItem) => string
  generate: (item: LiteratureItem, legacy: boolean) => string
  suffix: (base: string, index: number) => string
  isValid: (key: string) => boolean
}

export class DBHelper {
  static store: relationalStore.RdbStore | null = null
  // Search methods use this process-local flag so a partially initialized or
  // stale FTS table is never queried after initialization/rebuild failed.
  private static ftsAvailable: boolean = false
  /**
   * RdbStore transactions are connection-wide. Every write is chained through
   * this promise so no unrelated async task can enter the same store while a
   * transaction body is suspended at an await point.
   */
  private static writeQueue: Promise<void> = Promise.resolve()
  private static unconfirmedStore: relationalStore.RdbStore | null = null
  // A click may occur inside a suspended transaction. Reading max(id) on
  // this connection then would include rows that have not committed yet.
  // Only commits ahead of the queued mark-all can narrow its scope.
  private static rssReadBoundaries: Set<RssReadBoundary> = new Set<RssReadBoundary>()

  private static runSerializedWrite<T>(operation: () => Promise<T>): Promise<T> {
    const result: Promise<T> = DBHelper.writeQueue.then((): Promise<T> => {
      const store: relationalStore.RdbStore | null = DBHelper.store
      if (store && store === DBHelper.unconfirmedStore) {
        // A failed rollback may have left a transaction open. Never let
        // another write or a recovery read join that transaction.
        try {
          store.rollBack()
        } catch (_noTransaction) {
          // A lost commit acknowledgement also makes rollback fail. Prove
          // the connection is usable with a fresh, empty transaction.
          store.beginTransaction()
          store.rollBack()
        }
        DBHelper.unconfirmedStore = null
      }
      return operation()
    })
    DBHelper.writeQueue = result.then((): void => {}, (): void => {})
    return result
  }

  // Reconcile an ambiguous import after the failed writer has left the
  // queue. A later writer must not expose its uncommitted rows either.
  static readCommittedImport<T>(read: () => Promise<T>): Promise<T> {
    return DBHelper.runSerializedWrite<T>(read)
  }

  // Reconcile the previous transaction even if this import will only read
  // existing rows. A retry may otherwise deduplicate against a failed write.
  static async prepareImport(): Promise<void> {
    await DBHelper.runSerializedWrite<void>(async (): Promise<void> => {
      DBHelper.requireOwnershipStore()
    })
  }

  private static requireOwnershipStore(): void {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    if (DBHelper.store === DBHelper.unconfirmedStore) {
      throw new Error('Cannot verify ownership after an unconfirmed rollback')
    }
  }

  private static readonly PRIMARY_FLAGS: string = `UPDATE local_articles SET hasPrimaryAttachment = ` +
    `CASE WHEN EXISTS (SELECT 1 FROM attachments a WHERE a.itemId = local_articles.id ` +
    `AND a.isPrimary = 1) THEN 1 ELSE 0 END WHERE hasPrimaryAttachment != ` +
    `CASE WHEN EXISTS (SELECT 1 FROM attachments a WHERE a.itemId = local_articles.id ` +
    `AND a.isPrimary = 1) THEN 1 ELSE 0 END`

  // One commit per DDL batch. The transaction owns the writer queue, so its
  // statements must not enqueue another serialized write behind themselves.
  private static runSchemaBatch(statements: string[]): Promise<void> {
    return DBHelper.runTransaction<void>(async (): Promise<void> => {
      for (const sql of statements) await DBHelper.executeSqlUnlocked(sql)
    })
  }

  static async init(context: common.UIAbilityContext): Promise<void> {
    try {
      DBHelper.store = await relationalStore.getRdbStore(context, STORE_CONFIG)
    } catch (openErr) {
      DBHelper.store = null
      const openMessage: string = (openErr as Error).message
      hilog.error(DOMAIN, TAG, `getRdbStore failed; database was preserved: ${openMessage}`)
      throw new Error(`Database open failed; original database was preserved: ${openMessage}`)
    }
    try {
      await DBHelper.runSchemaBatch([
        SQL_CREATE_FEEDS_TABLE, SQL_CREATE_ARTICLES_TABLE, SQL_CREATE_RSS_SEEN_ARTICLES_TABLE,
        SQL_CREATE_LOCAL_ARTICLES_TABLE, SQL_CREATE_COLLECTIONS_TABLE, SQL_CREATE_COLLECTION_ARTICLES_TABLE,
        SQL_CREATE_TAGS_TABLE, SQL_CREATE_ARTICLE_TAGS_TABLE, SQL_CREATE_NOTES_TABLE,
        SQL_CREATE_NOTE_REVISIONS_TABLE, SQL_CREATE_FEED_REVISIONS_TABLE,
        SQL_CREATE_PDF_ANNOTATIONS_TABLE, SQL_CREATE_PDF_READING_STATES_TABLE,
        SQL_CREATE_AI_CHATS_TABLE, SQL_CREATE_AI_MESSAGES_TABLE,
        SQL_CREATE_WEBSITES_TABLE, SQL_CREATE_ATTACHMENTS_TABLE,
        SQL_CREATE_EXTERNAL_MANAGED_PATHS_TABLE,
        SQL_CREATE_CLOUD_SYNC_EVENTS_TABLE, SQL_CREATE_READ_SNAPSHOTS_TABLE,
        SQL_CREATE_CLOUD_SYNC_OBJECTS_TABLE, SQL_CREATE_ITEM_SYNC_KEYS_TABLE,
        'CREATE INDEX IF NOT EXISTS idx_item_sync_origin ON item_sync_keys(syncKey)',
        SQL_CREATE_CLOUD_SYNC_DEVICES_TABLE, SQL_CREATE_CLOUD_SYNC_TOMBSTONES_TABLE,
        SQL_CREATE_REMOTE_DELETES, SQL_CREATE_APP_METADATA_TABLE
      ])
      await DBHelper.addColumnIfMissing('rss_seen_articles', 'retainedAt',
        'ALTER TABLE rss_seen_articles ADD COLUMN retainedAt INTEGER NOT NULL DEFAULT 0')
      await DBHelper.addColumnIfMissing('feed_revisions', 'resetAt',
        'ALTER TABLE feed_revisions ADD COLUMN resetAt INTEGER NOT NULL DEFAULT 0')
      // Legacy transcripts have no provable attachment identity; keep them read-only.
      await DBHelper.addColumnIfMissing('ai_chats', 'sourceId',
        "ALTER TABLE ai_chats ADD COLUMN sourceId TEXT NOT NULL DEFAULT ''")
      await DBHelper.addColumnIfMissing('attachments', 'promotionDigest',
        "ALTER TABLE attachments ADD COLUMN promotionDigest TEXT NOT NULL DEFAULT ''")
      await DBHelper.migrateFeedColumns()
      await DBHelper.runTransaction<number>((): Promise<number> => DBHelper.repairSurvivingFeedsUnlocked())
      const columns = new Map<string, Set<string>>()
      await DBHelper.migrateLocalArticleColumns(columns)
      if (DBHelper.bibKeys) await DBHelper.migrateBibKeys(columns)
      await DBHelper.prepareMigrationCopies()
      await DBHelper.runVersionedMaintenance()
      await DBHelper.ensurePerformanceIndexes()
      await DBHelper.ensureBuiltinWebsites()
      await DBHelper.ensureVersionedFtsSearch()
      await DBHelper.verifyStartupAccess()
      // DB init complete — notify all observers to refresh data
      // (CollectionTree/Index may have loaded while store was still null)
      const wv: number = AppStorage.get<number>('websiteDataVersion') ?? 0
      AppStorage.setOrCreate<number>('websiteDataVersion', wv + 1)
      const lv: number = AppStorage.get<number>('localDataVersion') ?? 0
      AppStorage.setOrCreate<number>('localDataVersion', lv + 1)
      const fv: number = AppStorage.get<number>('feedDataVersion') ?? 0
      AppStorage.setOrCreate<number>('feedDataVersion', fv + 1)
    } catch (e) {
      const initMessage: string = (e as Error).message
      DBHelper.store = null
      DBHelper.ftsAvailable = false
      hilog.error(DOMAIN, TAG, `init failed; database was preserved: ${initMessage}`)
      throw new Error(`Database initialization failed: ${initMessage}`)
    }
  }

  /** Constant-time startup probe; complete integrity checks are explicit maintenance. */
  private static async verifyStartupAccess(): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id FROM local_articles LIMIT 1')
    try {
      DBHelper.safeGoToNextRow(resultSet)
    } finally {
      DBHelper.safeClose(resultSet)
    }
    await DBHelper.safeExecuteSql(
      'CREATE TABLE IF NOT EXISTS citeora_startup_probe (id INTEGER PRIMARY KEY, checkedAt INTEGER DEFAULT 0)')
    await DBHelper.safeExecuteSql(
      'INSERT OR REPLACE INTO citeora_startup_probe (id, checkedAt) VALUES (1, 0)')
    hilog.info(DOMAIN, TAG, 'Database lightweight read/write probe passed')
  }

  /** Explicit low-frequency integrity maintenance; never called by init(). */
  static async runFullIntegrityCheck(): Promise<boolean> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql('PRAGMA quick_check')
    let checkResult: string = ''
    try {
      if (DBHelper.safeGoToNextRow(resultSet)) {
        checkResult = DBHelper.safeGetStringByIndex(resultSet, 0)
      }
    } finally {
      DBHelper.safeClose(resultSet)
    }
    return checkResult.toLowerCase() === 'ok'
  }

  // Share schema reads only within a migration. Other stores and retries
  // must observe their own schema, including partially completed upgrades.
  private static async columnExists(table: string, column: string, columns?: Map<string, Set<string>>): Promise<boolean> {
    const known = columns?.get(table)
    if (known) return known.has(column)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(`PRAGMA table_info(${table})`)
    try {
      const names = new Set<string>()
      while (DBHelper.safeGoToNextRow(resultSet)) {
        names.add(DBHelper.safeGetString(resultSet, 'name'))
      }
      columns?.set(table, names)
      return names.has(column)
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  private static async addColumnIfMissing(table: string, column: string, sql: string,
    columns?: Map<string, Set<string>>, backfill: string = ''): Promise<boolean> {
    if (await DBHelper.columnExists(table, column, columns)) return false
    // The presence of the column gates a one-time backfill. Either commit
    // both or leave the column missing for a safe retry after interruption.
    if (backfill) await DBHelper.runSchemaBatch([sql, backfill])
    else await DBHelper.safeExecuteSql(sql)
    // Verify the actual column before any dependent backfill or index creation.
    columns?.delete(table)
    if (!await DBHelper.columnExists(table, column, columns)) {
      throw new Error(`Database migration did not create ${table}.${column}`)
    }
    return true
  }

  private static async migrateFeedColumns(): Promise<void> {
    if (!DBHelper.store) return
    const columns = new Map<string, Set<string>>()
    await DBHelper.addColumnIfMissing('rss_feeds', 'unreadRetentionDays', SQL_ALTER_FEEDS_ADD_UNREAD_RETENTION, columns)
    await DBHelper.addColumnIfMissing('rss_feeds', 'readRetentionDays', SQL_ALTER_FEEDS_ADD_READ_RETENTION, columns)
    await DBHelper.addColumnIfMissing('rss_feeds', 'refreshIntervalMinutes', SQL_ALTER_FEEDS_ADD_REFRESH_INTERVAL, columns)
    await DBHelper.addColumnIfMissing('rss_feeds', 'settingsAt',
      'ALTER TABLE rss_feeds ADD COLUMN settingsAt INTEGER NOT NULL DEFAULT 0', columns)
    // HTTP conditional-request validators for RSS fetches.
    await DBHelper.addColumnIfMissing('rss_feeds', 'etag',
      "ALTER TABLE rss_feeds ADD COLUMN etag TEXT DEFAULT ''", columns)
    await DBHelper.addColumnIfMissing('rss_feeds', 'lastModified',
      "ALTER TABLE rss_feeds ADD COLUMN lastModified TEXT DEFAULT ''", columns)
    // Persisted consecutive-304 counter for the stale-edge full-fetch
    // fallback in RssParser (idempotent: fresh installs already create the
    // column in SQL_CREATE_FEEDS_TABLE; addColumnIfMissing skips it then).
    await DBHelper.addColumnIfMissing('rss_feeds', 'notModifiedStreak',
      'ALTER TABLE rss_feeds ADD COLUMN notModifiedStreak INTEGER DEFAULT 0', columns)
    await DBHelper.addColumnIfMissing('rss_articles', 'dateAdded', SQL_ALTER_ARTICLES_ADD_DATE_ADDED, columns)
    await DBHelper.addColumnIfMissing('rss_articles', 'readDoiKey',
      "ALTER TABLE rss_articles ADD COLUMN readDoiKey TEXT NOT NULL DEFAULT ''", columns)
    // Only a formerly read key still present locally establishes an explicit unread.
    await DBHelper.addColumnIfMissing('rss_articles', 'readModifiedAt',
      'ALTER TABLE rss_articles ADD COLUMN readModifiedAt INTEGER NOT NULL DEFAULT 0', columns,
      'UPDATE rss_articles SET readModifiedAt = 1 WHERE isRead = 0 AND EXISTS (' +
      'SELECT 1 FROM read_state_snapshots s WHERE s.feedId = rss_articles.feedId AND ' +
      "s.articleKey <> '' AND s.articleKey = coalesce(nullif(rss_articles.guid,''),rss_articles.contentFingerprint))")
    await DBHelper.safeExecuteSql(SQL_CREATE_RSS_PENDING_TABLE)
    await DBHelper.safeExecuteSql(SQL_CREATE_RSS_DEFERRED_TABLE)
    await DBHelper.safeExecuteSql(SQL_CREATE_RSS_ALIASES_TABLE)
    await DBHelper.safeExecuteSql('CREATE INDEX IF NOT EXISTS rss_alias_owner ON rss_guid_aliases(articleId)')
    await DBHelper.safeExecuteSql('CREATE INDEX IF NOT EXISTS rss_feed_doi ON rss_articles(feedId,lower(trim(doi)))')
    await DBHelper.safeExecuteSql(SQL_DELETE_RSS_ALIASES)
    await DBHelper.safeExecuteSql(SQL_CREATE_RSS_RDF_KEYS)
    await DBHelper.addColumnIfMissing('rss_rdf_keys', 'readDoiKey',
      "ALTER TABLE rss_rdf_keys ADD COLUMN readDoiKey TEXT NOT NULL DEFAULT ''", columns)
    await DBHelper.safeExecuteSql('CREATE INDEX IF NOT EXISTS rss_rdf_owner ON rss_rdf_keys(feedId,articleId)')
    await DBHelper.safeExecuteSql('CREATE INDEX IF NOT EXISTS rss_rdf_doi ON rss_rdf_keys(feedId,doi)')
    await DBHelper.safeExecuteSql(SQL_RESET_RSS_RDF_KEYS)
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      // Older installations still have a trigger ordering raw REAL clocks.
      await DBHelper.executeSqlUnlocked('DROP TRIGGER IF EXISTS rss_apply_pending_read')
      await DBHelper.executeSqlUnlocked('DROP TRIGGER IF EXISTS rss_apply_pending_read_v2')
      await DBHelper.executeSqlUnlocked('DROP TRIGGER IF EXISTS rss_apply_promoted_guid')
      await DBHelper.executeSqlUnlocked(SQL_APPLY_RSS_PENDING)
      await DBHelper.executeSqlUnlocked(SQL_APPLY_RSS_PROMOTED)
    })
    // URL is the remote identity. Only the feed cache belongs to the old
    // source. Articles saved into the user's library are independent.
    await DBHelper.safeExecuteSql(SQL_RESET_RSS_PENDING)
    await DBHelper.safeExecuteSql('DROP TRIGGER IF EXISTS rss_reset_pending_read')
    // Cloud sync change detection for subscriptions and websites.
    await DBHelper.addColumnIfMissing('rss_feeds', 'dateModified',
      'ALTER TABLE rss_feeds ADD COLUMN dateModified INTEGER DEFAULT 0', columns)
    await DBHelper.addColumnIfMissing('websites', 'dateModified',
      'ALTER TABLE websites ADD COLUMN dateModified INTEGER DEFAULT 0', columns)
    await DBHelper.addColumnIfMissing('collections', 'dateModified',
      'ALTER TABLE collections ADD COLUMN dateModified INTEGER DEFAULT 0', columns)
  }

  private static async migrateLocalArticleColumns(columns: Map<string, Set<string>>): Promise<void> {
    if (!DBHelper.store) return
    await DBHelper.addColumnIfMissing('local_articles', 'itemType',
      'ALTER TABLE local_articles ADD COLUMN itemType TEXT DEFAULT \'journalArticle\'', columns)
    await DBHelper.addColumnIfMissing('local_articles', 'volume',
      'ALTER TABLE local_articles ADD COLUMN volume TEXT DEFAULT \'\'', columns)
    await DBHelper.addColumnIfMissing('local_articles', 'issue',
      'ALTER TABLE local_articles ADD COLUMN issue TEXT DEFAULT \'\'', columns)
    await DBHelper.addColumnIfMissing('local_articles', 'pages',
      'ALTER TABLE local_articles ADD COLUMN pages TEXT DEFAULT \'\'', columns)
    await DBHelper.addColumnIfMissing('local_articles', 'publisher',
      'ALTER TABLE local_articles ADD COLUMN publisher TEXT DEFAULT \'\'', columns)
    await DBHelper.addColumnIfMissing('local_articles', 'conference',
      'ALTER TABLE local_articles ADD COLUMN conference TEXT DEFAULT \'\'', columns)
    await DBHelper.addColumnIfMissing('local_articles', 'deletedAt',
      'ALTER TABLE local_articles ADD COLUMN deletedAt INTEGER DEFAULT 0', columns)
    await DBHelper.addColumnIfMissing('local_articles', 'hasPrimaryAttachment',
      'ALTER TABLE local_articles ADD COLUMN hasPrimaryAttachment INTEGER DEFAULT 0', columns, DBHelper.PRIMARY_FLAGS)
    await DBHelper.addColumnIfMissing('notes', 'type',
      "ALTER TABLE notes ADD COLUMN type TEXT DEFAULT 'item'", columns)
  }

  /**
   * ResultSet accessors distinguish SQL NULL from database/read failures.
   * Returning a default for a corrupt cursor silently truncated lists and
   * could make deduplication/maintenance decisions from incomplete data.
   */
  private static safeGetLong(resultSet: relationalStore.ResultSet, column: string, defaultValue: number = 0): number {
    const idx: number = DBHelper.safeGetColumnIndex(resultSet, column)
    try {
      if (resultSet.isColumnNull(idx)) return defaultValue
      return resultSet.getLong(idx)
    } catch (e) {
      throw new Error(`Database column read failed for ${column}: ${(e as Error).message}`)
    }
  }

  private static safeGetString(resultSet: relationalStore.ResultSet, column: string, defaultValue: string = ''): string {
    const idx: number = DBHelper.safeGetColumnIndex(resultSet, column)
    try {
      if (resultSet.isColumnNull(idx)) return defaultValue
      return resultSet.getString(idx)
    } catch (e) {
      throw new Error(`Database column read failed for ${column}: ${(e as Error).message}`)
    }
  }

  private static safeGetDouble(resultSet: relationalStore.ResultSet, column: string, defaultValue: number = 0.0): number {
    const idx: number = DBHelper.safeGetColumnIndex(resultSet, column)
    try {
      if (resultSet.isColumnNull(idx)) return defaultValue
      return resultSet.getDouble(idx)
    } catch (e) {
      throw new Error(`Database column read failed for ${column}: ${(e as Error).message}`)
    }
  }

  /** Read column by index — used for aggregate queries like COUNT(*) or simple single-column results. */
  private static safeGetLongByIndex(resultSet: relationalStore.ResultSet, idx: number, defaultValue: number = 0): number {
    try {
      if (resultSet.isColumnNull(idx)) return defaultValue
      return resultSet.getLong(idx)
    } catch (e) {
      throw new Error(`Database column read failed at index ${idx}: ${(e as Error).message}`)
    }
  }

  private static safeGetStringByIndex(
    resultSet: relationalStore.ResultSet,
    idx: number,
    defaultValue: string = ''
  ): string {
    try {
      if (resultSet.isColumnNull(idx)) return defaultValue
      return resultSet.getString(idx)
    } catch (e) {
      throw new Error(`Database column read failed at index ${idx}: ${(e as Error).message}`)
    }
  }

  private static safeGoToNextRow(resultSet: relationalStore.ResultSet): boolean {
    try {
      return resultSet.goToNextRow()
    } catch (err) {
      const e: BusinessError = err as BusinessError
      hilog.error(DOMAIN, TAG, `goToNextRow failed: ${e.message}`)
      throw new Error(`Database cursor advance failed: ${e.message}`)
    }
  }

  private static safeGoToFirstRow(resultSet: relationalStore.ResultSet): boolean {
    try {
      return resultSet.goToFirstRow()
    } catch (err) {
      const e: BusinessError = err as BusinessError
      hilog.error(DOMAIN, TAG, `goToFirstRow failed: ${e.message}`)
      throw new Error(`Database cursor positioning failed: ${e.message}`)
    }
  }

  private static safeClose(resultSet: relationalStore.ResultSet): void {
    try {
      resultSet.close()
    } catch (err) {
      const e: BusinessError = err as BusinessError
      hilog.error(DOMAIN, TAG, `resultSet.close failed: ${e.message}`)
    }
  }

  private static safeGetColumnIndex(resultSet: relationalStore.ResultSet, column: string): number {
    try {
      return resultSet.getColumnIndex(column)
    } catch (err) {
      const e: BusinessError = err as BusinessError
      hilog.error(DOMAIN, TAG, `getColumnIndex failed: ${e.message}`)
      throw new Error(`Database column lookup failed for ${column}: ${e.message}`)
    }
  }

  /** Safe RdbStore operation wrappers that suppress ArkTS "may throw" warnings. */
  private static async safeInsert(table: string, values: relationalStore.ValuesBucket): Promise<number> {
    return DBHelper.runSerializedWrite<number>((): Promise<number> => {
      return DBHelper.insertUnlocked(table, values, true)
    })
  }

  private static async insertUnlocked(
    table: string,
    values: relationalStore.ValuesBucket,
    replace: boolean
  ): Promise<number> {
    if (!DBHelper.store) {
      throw new Error('DBHelper.store is not initialized')
    }
    try {
      if (replace) {
        return await DBHelper.store.insert(
          table, values, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE)
      }
      return await DBHelper.store.insert(table, values)
    } catch (e) {
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `insertUnlocked failed: ${message}`)
      throw new Error(`Database insert failed for ${table}: ${message}`)
    }
  }

  private static async safeInsertNoConflict(table: string, values: relationalStore.ValuesBucket): Promise<number> {
    return DBHelper.runSerializedWrite<number>((): Promise<number> => {
      return DBHelper.insertUnlocked(table, values, false)
    })
  }

  private static async safeUpdate(values: relationalStore.ValuesBucket, predicates: relationalStore.RdbPredicates): Promise<number> {
    return DBHelper.runSerializedWrite<number>((): Promise<number> => {
      return DBHelper.updateUnlocked(values, predicates)
    })
  }

  private static async updateUnlocked(
    values: relationalStore.ValuesBucket,
    predicates: relationalStore.RdbPredicates
  ): Promise<number> {
    if (!DBHelper.store) {
      throw new Error('DBHelper.store is not initialized')
    }
    try {
      return await DBHelper.store.update(values, predicates)
    } catch (e) {
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `safeUpdate failed: ${message}`)
      throw new Error(`Database update failed: ${message}`)
    }
  }

  private static async safeDelete(predicates: relationalStore.RdbPredicates): Promise<number> {
    return DBHelper.runSerializedWrite<number>((): Promise<number> => {
      return DBHelper.deleteUnlocked(predicates)
    })
  }

  private static async deleteUnlocked(predicates: relationalStore.RdbPredicates): Promise<number> {
    if (!DBHelper.store) {
      throw new Error('DBHelper.store is not initialized')
    }
    try {
      return await DBHelper.store.delete(predicates)
    } catch (e) {
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `safeDelete failed: ${message}`)
      throw new Error(`Database delete failed: ${message}`)
    }
  }

  private static async safeQuery(predicates: relationalStore.RdbPredicates, columns?: Array<string>): Promise<relationalStore.ResultSet> {
    if (!DBHelper.store) {
      throw new Error('DBHelper.store is not initialized')
    }
    try {
      if (columns !== undefined) {
        return await DBHelper.store.query(predicates, columns)
      }
      return await DBHelper.store.query(predicates)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `safeQuery failed: ${(e as Error).message}`)
      throw new Error(`safeQuery failed: ${(e as Error).message}`)
    }
  }

  private static async safeQuerySql(sql: string, bindArgs?: Array<relationalStore.ValueType>): Promise<relationalStore.ResultSet> {
    if (!DBHelper.store) {
      throw new Error('DBHelper.store is not initialized')
    }
    try {
      return await DBHelper.store.querySql(sql, bindArgs)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `safeQuerySql failed: ${(e as Error).message}`)
      throw new Error(`safeQuerySql failed: ${(e as Error).message}`)
    }
  }

  private static async safeExecuteSql(
    sql: string,
    bindArgs?: Array<relationalStore.ValueType>
  ): Promise<void> {
    return DBHelper.runSerializedWrite<void>((): Promise<void> => {
      return DBHelper.executeSqlUnlocked(sql, bindArgs)
    })
  }

  private static async executeSqlUnlocked(
    sql: string,
    bindArgs?: Array<relationalStore.ValueType>
  ): Promise<void> {
    if (!DBHelper.store) {
      throw new Error('DBHelper.store is not initialized')
    }
    try {
      await DBHelper.store.executeSql(sql, bindArgs)
    } catch (e) {
      const message: string = (e as Error).message
      // Include the failing SQL (and bind count) so on-device failures can
      // be diagnosed from hilog alone; values are never logged.
      const sqlHead: string = sql.length > 300 ? sql.substring(0, 300) + '...' : sql
      hilog.error(DOMAIN, TAG, `executeSqlUnlocked failed: ${message} ` +
        `[binds=${bindArgs !== undefined ? bindArgs.length : 0}] sql=${sqlHead}`)
      throw new Error(`Database SQL execution failed: ${message} [sql=${sqlHead}]`)
    }
  }

  /** Validate and de-duplicate IDs before building a bounded placeholder list. */
  private static validateBatchItemIds(itemIds: Array<number>): Array<number> {
    if (itemIds.length > 500) {
      throw new Error('A batch database query accepts at most 500 itemIds')
    }
    const uniqueIds: Array<number> = []
    const seen: Set<number> = new Set<number>()
    for (let index: number = 0; index < itemIds.length; index++) {
      const itemId: number = itemIds[index]
      if (itemId <= 0 || itemId > Number.MAX_SAFE_INTEGER || itemId !== Math.floor(itemId)) {
        throw new Error('Every itemId in a batch database query must be a positive safe integer')
      }
      if (!seen.has(itemId)) {
        seen.add(itemId)
        uniqueIds.push(itemId)
      }
    }
    return uniqueIds
  }

  private static buildBoundPlaceholders(count: number): string {
    const placeholders: Array<string> = []
    for (let index: number = 0; index < count; index++) {
      placeholders.push('?')
    }
    return placeholders.join(',')
  }

  private static createItemIdBindArgs(itemIds: Array<number>): Array<relationalStore.ValueType> {
    const bindArgs: Array<relationalStore.ValueType> = []
    for (let index: number = 0; index < itemIds.length; index++) {
      bindArgs.push(itemIds[index])
    }
    return bindArgs
  }

  private static safeBeginTransaction(): void {
    if (!DBHelper.store) {
      throw new Error('DBHelper.store is not initialized')
    }
    try {
      DBHelper.store.beginTransaction()
      DBHelper.unconfirmedStore = null
    } catch (e) {
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `safeBeginTransaction failed: ${message}`)
      throw new Error(`Database transaction start failed: ${message}`)
    }
  }

  private static safeCommit(): void {
    if (!DBHelper.store) {
      throw new Error('DBHelper.store is not initialized')
    }
    try {
      DBHelper.store.commit()
    } catch (e) {
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `safeCommit failed: ${message}`)
      throw new Error(`Database transaction commit failed: ${message}`)
    }
  }

  private static safeRollBack(): void {
    if (!DBHelper.store) return
    try {
      DBHelper.store.rollBack()
    } catch (e) {
      DBHelper.unconfirmedStore = DBHelper.store
      hilog.error(DOMAIN, TAG, `safeRollBack failed: ${(e as Error).message}`)
    }
  }

  private static runTransaction<T>(operation: () => Promise<T>, recoverFiles?: () => Promise<void>,
    afterCommit?: (result: T) => void | Promise<void>): Promise<T> {
    return DBHelper.runSerializedWrite<T>(async (): Promise<T> => {
      DBHelper.safeBeginTransaction()
      let result: T
      try {
        result = await operation()
        DBHelper.safeCommit()
      } catch (e) {
        DBHelper.safeRollBack()
        // Compensate file changes before releasing the writer to the next import.
        if (recoverFiles) await recoverFiles()
        throw e as Error
      }
      // Publish import ownership only once the database has committed, while
      // still holding the writer queue so a later edit cannot be overwritten.
      if (afterCommit) await afterCommit(result)
      return result
    })
  }

  private static async ensurePerformanceIndexes(): Promise<void> {
    if (!DBHelper.store) return
    try {
      await DBHelper.runSchemaBatch([
        'CREATE INDEX IF NOT EXISTS idx_rss_articles_feed_read_date ON rss_articles(feedId, isRead, dateAdded)',
        'CREATE INDEX IF NOT EXISTS idx_rss_articles_feed_guid ON rss_articles(feedId, guid)',
        'CREATE INDEX IF NOT EXISTS idx_rss_articles_feed_fingerprint ON rss_articles(feedId, contentFingerprint)',
        'CREATE INDEX IF NOT EXISTS idx_local_articles_deleted_added ON local_articles(deletedAt, dateAdded)',
        'CREATE INDEX IF NOT EXISTS idx_local_articles_doi ON local_articles(doi)',
        'CREATE INDEX IF NOT EXISTS idx_local_articles_link ON local_articles(link)',
        'CREATE INDEX IF NOT EXISTS idx_local_articles_doi_key ON local_articles(' +
          DBHelper.doiColumn() + ')',
        'CREATE INDEX IF NOT EXISTS idx_local_articles_identity_year ON local_articles(year)',
        'CREATE INDEX IF NOT EXISTS idx_local_articles_identity ON ' +
          'local_articles(lower(trim(title)), year, lower(trim(author)))',
        'CREATE INDEX IF NOT EXISTS idx_attachments_item ON attachments(itemId, isPrimary)',
        'CREATE INDEX IF NOT EXISTS idx_collection_articles_article ON collection_articles(articleId)',
        'CREATE INDEX IF NOT EXISTS idx_notes_article ON notes(articleId)',
        'CREATE INDEX IF NOT EXISTS idx_ai_chats_article ON ai_chats(articleId, updatedAt)',
        'CREATE INDEX IF NOT EXISTS idx_ai_messages_chat ON ai_messages(chatId, id)',
        'CREATE INDEX IF NOT EXISTS idx_external_paths_root_type_item ON external_managed_paths(rootUri, pathType, itemId)',
        'CREATE INDEX IF NOT EXISTS idx_cloud_sync_events_status_created ON cloud_sync_events(status, createdAt)',
        'CREATE INDEX IF NOT EXISTS idx_cloud_sync_objects_remote ON cloud_sync_objects(remotePath)',
        'CREATE INDEX IF NOT EXISTS idx_cloud_sync_tombstones_deleted ON cloud_sync_tombstones(deletedAt)'
      ])
    } catch (e) {
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `ensurePerformanceIndexes failed: ${message}`)
      throw new Error(`Database index initialization failed: ${message}`)
    }
  }

  private static async readMetadataVersion(metadataKey: string): Promise<number> {
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey = ? LIMIT 1',
      [metadataKey])
    try {
      if (!DBHelper.safeGoToNextRow(resultSet)) return 0
      const value: number = Number(DBHelper.safeGetStringByIndex(resultSet, 0))
      if (isNaN(value) || value < 0 || value > Number.MAX_SAFE_INTEGER || value !== Math.floor(value)) return 0
      return value
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  private static async writeMetadataVersion(metadataKey: string, version: number): Promise<void> {
    await DBHelper.safeExecuteSql(
      'INSERT OR REPLACE INTO citeora_app_metadata (metadataKey, metadataValue) VALUES (?, ?)',
      [metadataKey, Math.max(0, Math.floor(version)).toString()])
  }

  // Store only offsets, never document bytes. Bind the history to the
  // verified content so a reused local id cannot inherit another PDF's state.
  static async pdfRevisionEnds(digest: string, ends?: string): Promise<string> {
    const key: string = 'pdfRevisions:' + digest
    if (ends !== undefined) {
      await DBHelper.safeExecuteSql(
        'INSERT OR REPLACE INTO citeora_app_metadata (metadataKey, metadataValue) VALUES (?, ?)', [key, ends])
      return ends
    }
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey = ?', [key])
    try {
      return DBHelper.safeGoToNextRow(rows) ? DBHelper.safeGetStringByIndex(rows, 0) : ''
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  private static async runVersionedMaintenance(): Promise<void> {
    const currentVersion: number = await DBHelper.readMetadataVersion(CITEORA_MAINTENANCE_KEY)
    // Both versions of the legacy wire format shipped with maintenance
    // version 21. Mark unowned edits just as a fresh import would, before
    // the first download can consume a reused GUID in its INSERT trigger.
    const guidVersion: string = 'rssLegacyGuidVersion'
    const guidMaintenance: number = await DBHelper.readMetadataVersion(guidVersion)
    // v1/v2 bulk reads could leave the marker on an obsolete clock.
    // Repeat the backfill only for choices which still lack an owner.
    if (guidMaintenance < 3) {
      await DBHelper.safeExecuteSql(
        'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
        "SELECT feedId,?||articleKey||char(31)||CASE WHEN migrated=1 THEN 'migrated' ELSE readModifiedAt||':'||isRead END,? FROM (" +
        'SELECT feedId,articleKey,readModifiedAt,isRead FROM rss_pending_reads UNION ALL ' +
        'SELECT feedId,articleKey,readModifiedAt,isRead FROM rss_deferred_reads) p CROSS JOIN ' +
        '(SELECT 0 AS migrated UNION ALL SELECT 1) ' +
        "WHERE articleKey<>'' AND substr(articleKey,1,1)<>char(31) AND NOT EXISTS (" +
        'SELECT 1 FROM rss_seen_articles s WHERE s.feedId=p.feedId AND s.identityKey=p.articleKey UNION ALL ' +
        'SELECT 1 FROM rss_rdf_keys k WHERE k.feedId=p.feedId AND k.articleKey=p.articleKey UNION ALL ' +
        'SELECT 1 FROM rss_articles a WHERE a.feedId=p.feedId AND a.guid=p.articleKey)',
        [DBHelper.RSS_LEGACY_GUID, Date.now()])
    }
    // Older relays could recognize one URL variant while leaving a
    // second scoped copy behind. Resolve it before the next bulk edit.
    if (guidMaintenance < 4) {
      await DBHelper.runTransaction<void>(async (): Promise<void> => {
        await DBHelper.repairPendingRssGuidsUnlocked()
      })
      await DBHelper.writeMetadataVersion(guidVersion, 4)
    }
    if (currentVersion >= DATABASE_MAINTENANCE_VERSION) return
    if (currentVersion >= 5) {
      // Do not repeat v5's unrelated cleanup on an existing library.
      await DBHelper.runTransaction<void>(async (): Promise<void> => {
        if (currentVersion < 18) await DBHelper.repairReusedRssGuidsUnlocked(currentVersion)
        if (currentVersion < 19) await DBHelper.repairRetiredRssProofsUnlocked()
        if (currentVersion < 20) await DBHelper.repairCachedRssProofsUnlocked()
        await DBHelper.repairRssRelayScopesUnlocked()
      })
      await DBHelper.writeMetadataVersion(CITEORA_MAINTENANCE_KEY, DATABASE_MAINTENANCE_VERSION)
      return
    }
    // Keep the marker update last. Any failure leaves the previous version so
    // the complete maintenance sequence retries safely on the next launch.
    await DBHelper.cleanupOrphanedLiteratureData()
    await DBHelper.migrateRssUniqueness()
    await DBHelper.purgeFrontMatterArticles()
    // Seen-memory backfill: existing articles become "seen" so the retention
    // cleanup never resurrects them as unread duplicates after this upgrade.
    // Best-effort: any failure here must not fail the whole DB init.
    try {
      await DBHelper.safeExecuteSql(
        'INSERT OR IGNORE INTO rss_seen_articles (feedId, identityKey, lastSeenAt) ' +
      "SELECT feedId, CASE WHEN trim(guid) != '' THEN trim(guid) ELSE trim(contentFingerprint) END, " +
      "CASE WHEN dateAdded > 0 THEN dateAdded ELSE strftime('%s','now') * 1000 END " +
        "FROM rss_articles WHERE trim(guid) != '' OR trim(contentFingerprint) != ''")
    } catch (backfillError) {
      hilog.warn(DOMAIN, TAG,
        `seen-memory backfill failed: ${(backfillError as Error).message}`)
    }
    await DBHelper.writeMetadataVersion(CITEORA_MAINTENANCE_KEY, DATABASE_MAINTENANCE_VERSION)
    hilog.info(DOMAIN, TAG,
      `Database maintenance upgraded ${currentVersion} -> ${DATABASE_MAINTENANCE_VERSION}`)
  }

  private static async ensureVersionedFtsSearch(): Promise<void> {
    const currentVersion: number = await DBHelper.readMetadataVersion(CITEORA_FTS_MAINTENANCE_KEY)
    const rebuild: boolean = currentVersion < FTS_MAINTENANCE_VERSION
    const initialized: boolean = await DBHelper.initFtsSearch(rebuild)
    if (!initialized) {
      hilog.warn(DOMAIN, TAG, 'FTS remains disabled; LIKE search fallback is active')
      return
    }
    if (rebuild) {
      await DBHelper.writeMetadataVersion(CITEORA_FTS_MAINTENANCE_KEY, FTS_MAINTENANCE_VERSION)
      hilog.info(DOMAIN, TAG,
        `FTS maintenance upgraded ${currentVersion} -> ${FTS_MAINTENANCE_VERSION}`)
    }
  }

  // A stale alias used to become available to another article as soon as
  // its seen marker expired. Preserve both rows and their local choices.
  // Only the older owner may receive or export reads under the shared GUID.
  private static readonly RSS_PRIVATE_KEY: string = '\u001frdfprivate:'
  private static readonly RSS_UNVERIFIED_PAIR: string = '\u001frdfprivate:unverified:'

  private static readonly RSS_LINKED_KEY: string = '\u001frssread:'
  private static readonly RSS_HASHED_KEY: string = '\u001frssread2:'
  private static readonly RSS_DOI_KEY: string = '\u001frssdoi:'
  private static readonly RSS_RAW_KEY: string = '\u001frssraw:'
  private static readonly RSS_OPAQUE_KEY: string = '\u001frssopaque:'
  private static readonly RSS_PROOF_KEY: string = '\u001frssproof:'
  private static readonly RSS_GUID_KEY: string = '\u001frssguid:'
  private static readonly RSS_NATIVE_KEY: string = '\u001frdfprivate:native:'
  private static readonly RSS_WEB_ALIAS: string = '\u001frdfprivate:web:'
  private static readonly RSS_LEGACY_GUID: string = '\u001frdfprivate:legacy-guid:'
  private static readonly RSS_PUBLISHED_KEY: string = '\u001frdfprivate:published:'
  private static readonly RSS_REPLACED_KEY: string = '\u001frdfprivate:replaced:'
  private static readonly RSS_HELD_GUID: string = '\u001frdfprivate:held:'
  private static readonly RSS_LEGACY_SCOPE: string = '\u001frdfprivate:scope:'
  private static readonly RSS_PUBLISHED_OWNER: string =
    'feedId=? AND identityKey>=? AND identityKey<? AND substr(identityKey,-length(?))=?'
  // A GUID added after download may still receive older link-based
  // updates. Require proof for this row, including its initial download.
  private static readonly RSS_PROMOTED_PAIR_SQL: string =
    "EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=a.feedId AND s.identityKey=" +
    "char(31)||'rssread:'||a.contentFingerprint||':'||trim(a.link) AND " +
    's.lastSeenAt>=(a.dateAdded/1000)*1000) OR EXISTS (SELECT 1 FROM rss_seen_articles f ' +
    "JOIN rss_seen_articles l ON l.feedId=f.feedId AND l.identityKey=char(31)||'link:'||trim(a.link) " +
    'WHERE f.feedId=a.feedId AND f.identityKey=a.contentFingerprint AND f.retainedAt=0 AND l.retainedAt=0 ' +
    'AND f.lastSeenAt>=a.dateAdded AND l.lastSeenAt>=a.dateAdded)'
  // A native GUID with a verified DOI may relay the original citation
  // proof. This does not grant ownership of unrelated link-only edits.
  private static readonly RSS_VERIFIED_OWNER_SQL: string =
    'EXISTS (SELECT 1 FROM rss_seen_articles v WHERE v.feedId=a.feedId AND ' +
    "v.identityKey=char(31)||'rdfprivate:verified:'||a.id)"
  private static readonly RSS_EXPORT_PROOF_SQL: string = DBHelper.RSS_PROMOTED_PAIR_SQL +
    ' OR ' + DBHelper.RSS_VERIFIED_OWNER_SQL
  // An ordinary native GUID has never been a link-only identity. Give
  // it a distinct digest so a publisher correction can be confirmed only
  // by a peer with that same GUID, link and complete citation.
  private static readonly RSS_WITNESS_SQL: string =
    "char(31)||'rssurl:'||" + rssLiveDoiKeySql('a.') + "||char(31)||CASE WHEN guid='' OR " +
    DBHelper.RSS_EXPORT_PROOF_SQL + " THEN '' ELSE char(31)||'native:'||guid||char(31) END||" +
    "trim(link)||char(31)||title||char(31)||author||char(31)||publishDate"
  private static readonly RSS_READ_KEY_SQL: string =
    "coalesce(nullif(guid,'')," + SQL_RSS_OPAQUE + ',' + rssLiveDoiKeySql('') +
    ",CASE WHEN guid='' AND (EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=rss_articles.feedId AND " +
    "s.identityKey=char(31)||'rssread:'||contentFingerprint||':'||trim(link)) OR " +
    // A provisional reset may hide the choice before the first download.
    // In that case the pending-read trigger never wrote a paired marker.
    "EXISTS (SELECT 1 FROM rss_deferred_reads d WHERE d.feedId=rss_articles.feedId AND " +
    "d.articleKey=char(31)||'rssread:'||contentFingerprint||':'||trim(link))) " +
    "THEN char(31)||'rssread:'||contentFingerprint||':'||trim(link) ELSE contentFingerprint END)"

  // Keep the established local key and support v9 archives. A URL may
  // contain a signed query, fragment or credentials. Send only a digest
  // for those links, preserving the distinction between different URLs.
  private static rssArchiveKey(key: string): string {
    if (key.startsWith('\u001frssurl:')) {
      const start: number = '\u001frssurl:'.length + DBHelper.RSS_DOI_KEY.length
      const split: number = key.indexOf('\u001f', start)
      if (split <= start || !key.substring('\u001frssurl:'.length).startsWith(DBHelper.RSS_DOI_KEY)) return ''
      return DBHelper.RSS_PROOF_KEY + Sha256Compat.hashSmallStringSync(key.substring(split + 1)) + ':' +
        key.substring(start, split)
    }
    if (key.startsWith(DBHelper.RSS_RAW_KEY)) {
      const split: number = key.indexOf(':', DBHelper.RSS_RAW_KEY.length)
      const fp: string = key.substring(DBHelper.RSS_RAW_KEY.length, split)
      if (split <= DBHelper.RSS_RAW_KEY.length || /[?#@]/.test(fp)) return ''
      return DBHelper.RSS_OPAQUE_KEY + fp + ':' + Sha256Compat.hashSmallStringSync(key)
    }
    if (!key.startsWith(DBHelper.RSS_LINKED_KEY)) return key
    const split: number = key.indexOf(':', DBHelper.RSS_LINKED_KEY.length)
    if (split <= DBHelper.RSS_LINKED_KEY.length || split === key.length - 1) return ''
    const fp: string = key.substring(DBHelper.RSS_LINKED_KEY.length, split)
    const link: string = key.substring(split + 1)
    if (/[?#@]/.test(fp)) return ''
    if (!/[?#@]/.test(link)) return key
    return DBHelper.RSS_HASHED_KEY + fp + ':' + Sha256Compat.hashSmallStringSync(link)
  }

  private static async localRssKeyUnlocked(feedId: number, key: string, stamp?: number, read: boolean = true,
    replaceInvalid: number = 0): Promise<string> {
    if (key.startsWith(DBHelper.RSS_GUID_KEY)) return DBHelper.localGuidReadUnlocked(feedId, key, stamp, read)
    if (key.startsWith(DBHelper.RSS_OPAQUE_KEY)) {
      const split: number = key.indexOf(':', DBHelper.RSS_OPAQUE_KEY.length)
      if (split <= DBHelper.RSS_OPAQUE_KEY.length || !/^[0-9a-f]{64}$/.test(key.substring(split + 1))) return ''
      const fp: string = key.substring(DBHelper.RSS_OPAQUE_KEY.length, split)
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        "SELECT char(31)||'rssraw:'||contentFingerprint||':'||trim(link)||char(31)||trim(doi) AS raw, " +
        rssDoiReadKeySql('') + " AS canonical FROM rss_articles WHERE feedId=? AND contentFingerprint=? AND guid='' AND trim(doi)<>''",
        [feedId, fp])
      try {
        if (DBHelper.safeGoToNextRow(rows)) {
          const raw: string = DBHelper.safeGetString(rows, 'raw')
          if (raw && DBHelper.rssArchiveKey(raw) === key) return DBHelper.safeGetString(rows, 'canonical') || raw
        }
      } finally {
        DBHelper.safeClose(rows)
      }
      // An expired article keeps its exact local spelling. Unify the
      // incoming digest with that key so edits share one clock and one
      // retention marker, even if a provisional removal hides the row.
      const prefix: string = DBHelper.RSS_RAW_KEY + fp
      const known: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT identityKey FROM rss_seen_articles WHERE feedId=? AND identityKey>=? AND identityKey<? UNION ' +
        'SELECT articleKey FROM rss_pending_reads WHERE feedId=? AND articleKey>=? AND articleKey<? UNION ' +
        'SELECT articleKey FROM rss_deferred_reads WHERE feedId=? AND articleKey>=? AND articleKey<?',
        [feedId, prefix + ':', prefix + ';', feedId, prefix + ':', prefix + ';', feedId, prefix + ':', prefix + ';'])
      try {
        while (DBHelper.safeGoToNextRow(known)) {
          const raw: string = DBHelper.safeGetStringByIndex(known, 0)
          if (DBHelper.rssArchiveKey(raw) === key) return raw
        }
      } finally {
        DBHelper.safeClose(known)
      }
      return key
    }
    if (key.startsWith(DBHelper.RSS_DOI_KEY)) {
      const split: number = key.indexOf(':', DBHelper.RSS_DOI_KEY.length)
      if (split <= DBHelper.RSS_DOI_KEY.length) return ''
      const fp: string = key.substring(DBHelper.RSS_DOI_KEY.length, split)
      const doi: string = key.substring(split + 1)
      if (!/^-?\d+$/.test(fp) || !/^10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(doi)) return ''
      if (stamp !== undefined) {
        await DBHelper.applyPublishedRssDoiUnlocked(feedId, fp, key, doi)
        await DBHelper.bindScopedRssGuidUnlocked(feedId, fp, key)
      }
      const live: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        "SELECT trim(link),char(31)||title||char(31)||author||char(31)||publishDate,readDoiKey,isRead,readModifiedAt," +
        "(typeof(readModifiedAt)='integer' AND readModifiedAt BETWEEN 0 AND ?) AS validClock FROM rss_articles " +
        "WHERE feedId=? AND contentFingerprint=? AND guid='' AND trim(doi)='' " +
        "AND trim(link)<>''", [DBHelper.MAX_RSS_CLOCK, feedId, fp])
      let link: string = ''
      let citation: string = ''
      let loses: boolean = false
      try {
        if (DBHelper.safeGoToNextRow(live)) {
          link = DBHelper.safeGetStringByIndex(live, 0)
          citation = DBHelper.safeGetStringByIndex(live, 1)
          if (stamp !== undefined && !DBHelper.safeGetString(live, 'readDoiKey')) {
            const current: number = DBHelper.safeGetLong(live, 'readModifiedAt')
            const valid: boolean = DBHelper.safeGetLong(live, 'validClock') === 1
            // Metadata follows the winning read, including the unread
            // tie-break. An older archive cannot claim a newer local edit.
            loses = stamp === 0 ? current !== 0 : (!valid ? replaceInvalid === 0 :
              current > stamp || (current === stamp && (read || DBHelper.safeGetLong(live, 'isRead') === 0)))
          }
        }
      } finally {
        DBHelper.safeClose(live)
      }
      if (link && await DBHelper.rssProofDoiUnlocked(feedId, fp, link + citation) === key) {
        if (loses) return ''
        if (stamp === undefined) {
          // v16 deferred this exact row under its link. The recovered
          // constraint must follow its choice through a later rollback.
          await DBHelper.rekeyRssReadsUnlocked(feedId, DBHelper.RSS_LINKED_KEY + fp + ':' + link, key)
        }
        await DBHelper.executeSqlUnlocked(
          "UPDATE rss_articles SET readDoiKey=?,guid=guid WHERE feedId=? AND contentFingerprint=? AND guid='' " +
          "AND trim(doi)='' AND readDoiKey IN ('',?)", [key, feedId, fp, key])
        return key
      }
      // Reuse a unique retired GUID so this alias cannot leave a third,
      // independent clock behind after rotation and eviction.
      const retired: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT min(k.articleKey) AS guid,min(k.articleId) AS owner,count(*) AS matches FROM rss_rdf_keys k WHERE k.feedId=? AND ' +
        '(k.fingerprint=? OR k.readDoiKey=?) AND ' + SQL_RETIRED_DOI_KEY + '=? ' +
        'AND substr(k.articleKey,1,1)<>char(31) AND NOT EXISTS (SELECT 1 FROM rss_articles a ' +
        'WHERE a.feedId=k.feedId AND (a.id=k.articleId OR a.guid=k.articleKey OR a.contentFingerprint=k.fingerprint)) ' +
        'HAVING count(DISTINCT k.articleId)=1', [feedId, fp, key, key])
      let guid: string = ''
      let owner: number = 0
      let aliases: boolean = false
      try {
        if (!DBHelper.safeGoToNextRow(retired)) return key
        guid = DBHelper.safeGetString(retired, 'guid')
        owner = DBHelper.safeGetLong(retired, 'owner')
        aliases = DBHelper.safeGetLong(retired, 'matches') > 1
      } finally {
        DBHelper.safeClose(retired)
      }
      // The DOI already names a unique retired article. Keep the sender's
      // scope on that owner even when this receiver has evicted its row.
      if (stamp !== undefined && owner > 0) {
        await DBHelper.retainRssGuidScopeUnlocked(feedId, owner, guid, key, aliases)
      }
      return guid || key
    }
    if (!key.startsWith(DBHelper.RSS_HASHED_KEY)) return key
    const split: number = key.indexOf(':', DBHelper.RSS_HASHED_KEY.length)
    if (split <= DBHelper.RSS_HASHED_KEY.length || !/^[0-9a-f]{64}$/.test(key.substring(split + 1))) return ''
    const fp: string = key.substring(DBHelper.RSS_HASHED_KEY.length, split)
    if (/[?#@]/.test(fp)) return ''
    const prefix: string = DBHelper.RSS_LINKED_KEY + fp
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT ?||trim(link) FROM rss_articles a WHERE feedId=? AND contentFingerprint=? AND (a.guid='' OR " +
      DBHelper.RSS_PROMOTED_PAIR_SQL + ') ' +
      'UNION ALL SELECT identityKey FROM rss_seen_articles WHERE feedId=? AND identityKey>=? AND identityKey<? ' +
      'UNION ALL SELECT articleKey FROM rss_pending_reads WHERE feedId=? AND articleKey>=? AND articleKey<? ' +
      "UNION ALL SELECT char(31)||'rssread:'||substr(identityKey,length(char(31)||'rdflink:')+1) " +
      "FROM rss_seen_articles WHERE feedId=? AND identityKey>=char(31)||'rdflink:'||?||':' " +
      "AND identityKey<char(31)||'rdflink:'||?||';' AND retainedAt>0",
      [prefix + ':', feedId, fp, feedId, prefix + ':', prefix + ';', feedId, prefix + ':', prefix + ';', feedId, fp, fp])
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const candidate: string = DBHelper.safeGetStringByIndex(rows, 0)
        if (DBHelper.rssArchiveKey(candidate) === key) return candidate
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    return key
  }

  private static async rekeyRssReadsUnlocked(feedId: number, wire: string, local: string): Promise<void> {
    await DBHelper.executeSqlUnlocked(
      'DELETE FROM rss_pending_reads WHERE feedId=? AND articleKey=? AND EXISTS (' +
      'SELECT 1 FROM rss_pending_reads p WHERE p.feedId=? AND p.articleKey=? AND ' +
      '(p.readModifiedAt>rss_pending_reads.readModifiedAt OR (p.readModifiedAt=rss_pending_reads.readModifiedAt ' +
      'AND p.isRead<=rss_pending_reads.isRead)))', [feedId, wire, feedId, local])
    await DBHelper.executeSqlUnlocked(
      'UPDATE OR REPLACE rss_pending_reads SET articleKey=? WHERE feedId=? AND articleKey=?', [local, feedId, wire])
    await DBHelper.executeSqlUnlocked(
      'UPDATE OR REPLACE rss_deferred_reads SET articleKey=? WHERE feedId=? AND articleKey=?', [local, feedId, wire])
  }

  // An older device may still hold a bare choice for an evicted paper.
  // Only fold it into a paired key with one exact, retained GUID-less
  // observation and no competing owner of the bare key.
  private static async pairRetiredReadUnlocked(feedId: number, key: string, stamp: number = 0): Promise<string> {
    const paired: boolean = key.startsWith(DBHelper.RSS_LINKED_KEY)
    if (!paired && !/^-?\d+$/.test(key)) return key
    const split: number = key.indexOf(':', DBHelper.RSS_LINKED_KEY.length)
    if (paired && (split <= DBHelper.RSS_LINKED_KEY.length || split === key.length - 1)) return key
    const fp: string = paired ? key.substring(DBHelper.RSS_LINKED_KEY.length, split) : key
    const prefix: string = '\u001frdflink:' + fp
    // Only a previously verified pairing can absorb a late legacy replay.
    // A numeric GUID must remain independent of diagnostics for a hash.
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT char(31)||'rssread:'||substr(m.identityKey,length(char(31)||'rdflink:')+1) AS pairedKey " +
      'FROM rss_seen_articles m JOIN rss_seen_articles s ON s.feedId=m.feedId AND s.identityKey=? ' +
      "JOIN rss_seen_articles l ON l.feedId=m.feedId AND l.identityKey=char(31)||'link:'||substr(m.identityKey,length(?)+2) " +
      'WHERE m.feedId=? AND m.identityKey>=? AND m.identityKey<? AND m.retainedAt>0 ' +
      'AND (s.retainedAt=m.retainedAt OR (s.retainedAt=0 AND s.lastSeenAt>=m.retainedAt)) ' +
      'AND (l.retainedAt=m.retainedAt OR (l.retainedAt=0 AND l.lastSeenAt>=m.retainedAt)) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_seen_articles n WHERE n.feedId=m.feedId AND n.identityKey>=? ' +
      'AND n.identityKey<? AND n.identityKey<>m.identityKey) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.feedId=m.feedId AND (a.guid=? OR a.contentFingerprint=?)) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_rdf_keys k WHERE k.feedId=m.feedId AND k.articleKey=?) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_guid_aliases x WHERE x.feedId=m.feedId AND x.articleKey=?) ' +
      // Only a stale replay can be absorbed without a URL. A later bare
      // edit may belong to another article with the same citation.
      'AND (?=1 OR EXISTS (SELECT 1 FROM rss_seen_articles v JOIN rss_pending_reads p ' +
      'ON p.feedId=v.feedId AND p.articleKey=v.identityKey WHERE v.feedId=m.feedId AND p.readModifiedAt>=? AND ' +
      "v.identityKey=char(31)||'rssread:'||substr(m.identityKey,length(char(31)||'rdflink:')+1)))",
      [fp, prefix, feedId, prefix + ':', prefix + ';', prefix + ':', prefix + ';', fp, fp, fp, fp, paired ? 1 : 0, stamp])
    let local: string = ''
    try {
      if (DBHelper.safeGoToNextRow(rows)) local = DBHelper.safeGetString(rows, 'pairedKey')
    } finally {
      DBHelper.safeClose(rows)
    }
    if (!local || (paired && local !== key)) return key
    // Once a distinct bare edit has survived alongside an established
    // pair, neither side may redirect subsequent edits to the other.
    const distinct: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      // During rollback one or both pending keys may still be deferred.
      'SELECT 1 FROM rss_seen_articles WHERE feedId=? AND identityKey=? UNION ALL ' +
      'SELECT 1 FROM rss_pending_reads p JOIN rss_pending_reads q ON q.feedId=p.feedId AND q.articleKey=? ' +
      'WHERE p.feedId=? AND p.articleKey=? AND p.readModifiedAt>q.readModifiedAt',
      [feedId, '\u001frdfdistinct:' + local, local, feedId, fp])
    let separate: boolean = false
    try {
      separate = DBHelper.safeGoToNextRow(distinct)
    } finally {
      DBHelper.safeClose(distinct)
    }
    if (separate) {
      await DBHelper.markRssArticleSeenUnlocked(feedId, '\u001frdfdistinct:' + local)
      return paired ? local : key
    }
    if (!paired) return local
    await DBHelper.markRssArticleSeenUnlocked(feedId, local)
    await DBHelper.rekeyRssReadsUnlocked(feedId, fp, local)
    return local
  }

  // A digest may have arrived before its local URL. Rebind the pending
  // choice before INSERT so the regular trigger handles clock ordering.
  private static async bindLinkedReadUnlocked(feedId: number, local: string): Promise<void> {
    const wire: string = DBHelper.rssArchiveKey(local)
    if (wire && wire !== local) await DBHelper.rekeyRssReadsUnlocked(feedId, wire, local)
  }

  // Both edits may be deferred before another update of the paired key
  // gets a chance to mark them distinct. Capture the evidence together,
  // before rollback partitions the choices into read and unread arrays.
  private static async rememberDeferredPairsUnlocked(url: string = ''): Promise<void> {
    await DBHelper.executeSqlUnlocked(
      'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
      "SELECT paired.feedId,char(31)||'rdfdistinct:'||paired.articleKey,? FROM rss_deferred_reads paired " +
      'JOIN rss_seen_articles marker ON marker.feedId=paired.feedId AND marker.identityKey=paired.articleKey ' +
      'JOIN rss_deferred_reads bare ON bare.feedId=paired.feedId AND bare.readModifiedAt>paired.readModifiedAt ' +
      "AND bare.articleKey=substr(paired.articleKey,length(char(31)||'rssread:')+1," +
      "instr(substr(paired.articleKey,length(char(31)||'rssread:')+1),':')-1) " +
      "WHERE paired.articleKey LIKE char(31)||'rssread:%' " +
      (url ? 'AND paired.feedId IN (SELECT id FROM rss_feeds WHERE url=?)' : ''), url ? [Date.now(), url] : [Date.now()])
  }

  // An article without a DOI may consume an earlier DOI choice only
  // when the sender also witnessed the same link and fingerprint.
  private static async rssProofDoiUnlocked(feedId: number, fp: string, description: string,
    publisherGuid: string = '', jointWitness: string = ''): Promise<string> {
    const proof: string = DBHelper.RSS_PROOF_KEY + Sha256Compat.hashSmallStringSync(description) + ':'
    // Exclude only the DOI the publisher explicitly replaced for this
    // same GUID. Its read and its proof remain available to other owners.
    let filter: string = '(identityKey>=? AND identityKey<?)'
    const args: Array<string | number> = [feedId, proof + fp + ':', proof + fp + ';']
    if (jointWitness) {
      const joint: string = DBHelper.RSS_PROOF_KEY + Sha256Compat.hashSmallStringSync(jointWitness) + ':' + fp
      filter = '(' + filter + ' OR (identityKey>=? AND identityKey<?))'
      args.push(joint + ':', joint + ';')
    }
    if (publisherGuid) {
      const suffix: string = '\u001f' + publisherGuid
      const native: string = DBHelper.RSS_PROOF_KEY +
        Sha256Compat.hashSmallStringSync('\u001fnative:' + publisherGuid + '\u001f' + description) + ':' + fp
      filter = '(' + filter + ' OR (identityKey>=? AND identityKey<?)) ' +
        'AND NOT EXISTS (SELECT 1 FROM rss_seen_articles v WHERE v.feedId=s.feedId ' +
        'AND v.identityKey=?||substr(s.identityKey,?)||?) '
      args.push(native + ':', native + ';', DBHelper.RSS_REPLACED_KEY + DBHelper.RSS_DOI_KEY, proof.length + 1, suffix)
      // v21 could lose the replacement history at 180 days while still
      // retaining the hold. Require a current publisher observation.
      filter += 'AND (NOT EXISTS (SELECT 1 FROM rss_seen_articles h WHERE h.feedId=s.feedId AND h.identityKey=?) ' +
        'OR EXISTS (SELECT 1 FROM rss_seen_articles p WHERE p.feedId=s.feedId ' +
        'AND p.identityKey=?||substr(s.identityKey,?)||?)) '
      args.push(DBHelper.RSS_HELD_GUID + publisherGuid, DBHelper.RSS_PUBLISHED_KEY + DBHelper.RSS_DOI_KEY,
        proof.length + 1, suffix)
    }
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT min(identityKey) AS proof FROM rss_seen_articles s WHERE feedId=? AND ' +
      filter + ' HAVING count(DISTINCT substr(identityKey,?))=1', [...args, proof.length + 1])
    try {
      return DBHelper.safeGoToNextRow(rows) ?
        DBHelper.RSS_DOI_KEY + DBHelper.safeGetString(rows, 'proof').substring(proof.length) : ''
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  private static async bindRssCitationUnlocked(feedId: number, fp: string, link: string, article: RssArticle): Promise<string> {
    const local: string = DBHelper.RSS_LINKED_KEY + fp + ':' + link
    if (link) await DBHelper.bindLinkedReadUnlocked(feedId, local)
    if (!article.doi.trim()) return link ? DBHelper.rssProofDoiUnlocked(feedId, fp, link + DBHelper.rdfRevision(article)) : ''
    const doi: string = DBHelper.importDoi(article.doi)
    const valid: boolean = /^10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(doi) && /^-?\d+$/.test(fp)
    // v16 classified double prefixes as opaque. An old digest must
    // still work when it arrived before the first local download.
    if (!valid || /^doi:\s*https?:\/\//i.test(article.doi.trim())) {
      const raw: string = DBHelper.RSS_RAW_KEY + fp + ':' + link + '\u001f' + article.doi.trim()
      await DBHelper.rekeyRssReadsUnlocked(feedId, DBHelper.rssArchiveKey(raw),
        valid ? DBHelper.RSS_DOI_KEY + fp + ':' + doi : raw)
    }
    return ''
  }

  // v11 could promote a GUID and evict its cached row while the choice
  // was still deferred. Require the exact retained fingerprint and URL,
  // evidence that the paper was previously GUID-less, and a single owner.
  private static async restoreRetiredPairUnlocked(feedId: number, local: string, fp: string, link: string): Promise<void> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT k.articleKey AS guid,k.articleId,k.fingerprint FROM rss_rdf_keys k WHERE k.feedId=? ' +
      "AND (k.fingerprint=? OR substr(k.fingerprint,1,1)=char(31)) " +
      "AND k.link=? AND substr(k.articleKey,1,1)<>char(31) " +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.feedId=k.feedId AND ' +
      '(a.id=k.articleId OR a.guid=k.articleKey OR a.contentFingerprint=?)) ' +
      'AND EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=k.feedId AND ' +
      "s.identityKey=char(31)||'rdflink:'||?||':'||k.link AND s.retainedAt>0) " +
      'AND (EXISTS (SELECT 1 FROM rss_seen_articles p WHERE p.feedId=k.feedId AND p.identityKey=?) OR ' +
      'EXISTS (SELECT 1 FROM rss_seen_articles f JOIN rss_seen_articles l ON l.feedId=f.feedId AND ' +
      "l.identityKey=char(31)||'link:'||k.link WHERE f.feedId=k.feedId AND f.identityKey=? " +
      'AND f.retainedAt=0 AND l.retainedAt=0))', [feedId, fp, link, fp, fp, local, fp])
    let guid: string = ''
    let owner: number = 0
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        // Eviction without a DOI stores the full citation, even when a
        // later refresh fills in the DOI. Verify its original hash.
        const saved: string = DBHelper.safeGetString(rows, 'fingerprint')
        if (saved !== fp && (!saved.startsWith('\u001f') || DBHelper.rdfCitationHash(saved) !== fp)) continue
        const id: number = DBHelper.safeGetLong(rows, 'articleId')
        if (owner > 0 && id !== owner) return
        guid = DBHelper.safeGetString(rows, 'guid')
        owner = id
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    if (!guid || owner <= 0) return
    await DBHelper.rekeyRssReadsUnlocked(feedId, local, guid)
    await DBHelper.reconcileRetiredKeysUnlocked(feedId, owner)
  }

  // Older receivers parked unfamiliar paired keys even if the matching
  // row was already in cache. Reuse the promotion trigger once on upgrade.
  private static async applyCachedLinkedReadsUnlocked(): Promise<void> {
    await DBHelper.recoverRssProofsUnlocked()
    // An older receiver may have parked the DOI alias before upgrading.
    // Reuse the normal trigger's timestamp comparison with the live row.
    await DBHelper.executeSqlUnlocked(
      "UPDATE rss_articles SET guid=guid WHERE doi<>'' AND contentFingerprint<>'' AND EXISTS (" +
      'SELECT 1 FROM rss_pending_reads p WHERE p.feedId=rss_articles.feedId AND p.articleKey=' +
      rssDoiReadKeySql('rss_articles.') + ')')
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT feedId,articleKey FROM rss_pending_reads WHERE articleKey LIKE char(31)||'rssread%:%' UNION " +
      "SELECT feedId,articleKey FROM rss_deferred_reads WHERE articleKey LIKE char(31)||'rssread%:%'")
    const feeds: number[] = []
    const keys: string[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        feeds.push(DBHelper.safeGetLong(rows, 'feedId'))
        keys.push(DBHelper.safeGetString(rows, 'articleKey'))
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    for (let i: number = 0; i < keys.length; i++) {
      const local: string = await DBHelper.localRssKeyUnlocked(feeds[i], keys[i])
      if (!local.startsWith(DBHelper.RSS_LINKED_KEY)) continue
      const split: number = local.indexOf(':', DBHelper.RSS_LINKED_KEY.length)
      if (split <= DBHelper.RSS_LINKED_KEY.length || split === local.length - 1) continue
      await DBHelper.bindLinkedReadUnlocked(feeds[i], local)
      await DBHelper.pairRetiredReadUnlocked(feeds[i], local)
      // v10/v11 may have promoted a GUID while reads were deferred.
      // Before first download only the two GUID-less markers exist.
      const owner: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        "SELECT a.guid FROM rss_articles a WHERE a.feedId=? AND a.contentFingerprint=? AND a.guid<>'' AND " +
        "?=char(31)||'rssread:'||a.contentFingerprint||':'||trim(a.link) AND (" +
        DBHelper.RSS_PROMOTED_PAIR_SQL + ')',
        [feeds[i], local.substring(DBHelper.RSS_LINKED_KEY.length, split), local])
      let guid: string = ''
      try {
        if (DBHelper.safeGoToNextRow(owner)) guid = DBHelper.safeGetString(owner, 'guid')
      } finally {
        DBHelper.safeClose(owner)
      }
      if (guid) {
        await DBHelper.rekeyRssReadsUnlocked(feeds[i], local, guid)
        await DBHelper.executeSqlUnlocked('UPDATE rss_articles SET guid=guid WHERE feedId=? AND guid=?', [feeds[i], guid])
      } else {
        await DBHelper.restoreRetiredPairUnlocked(feeds[i], local,
          local.substring(DBHelper.RSS_LINKED_KEY.length, split), local.substring(split + 1))
      }
    }
    await DBHelper.executeSqlUnlocked(
      "UPDATE rss_articles SET guid=guid WHERE guid='' AND contentFingerprint<>'' AND trim(link)<>'' AND EXISTS (" +
      'SELECT 1 FROM rss_pending_reads p WHERE p.feedId=rss_articles.feedId AND ' +
      "p.articleKey=char(31)||'rssread:'||rss_articles.contentFingerprint||':'||trim(rss_articles.link))")
    // v9 may have deferred a linked row under its bare hash just before
    // upgrading. Keep the link even if retention runs before correction.
    await DBHelper.executeSqlUnlocked(
      'WITH live AS (SELECT feedId,contentFingerprint,' + DBHelper.RSS_READ_KEY_SQL + ' AS paired ' +
      "FROM rss_articles WHERE guid='' AND trim(link)<>'' AND contentFingerprint<>'') " +
      'UPDATE OR REPLACE rss_deferred_reads SET articleKey=(SELECT paired FROM live ' +
      'WHERE feedId=rss_deferred_reads.feedId AND contentFingerprint=rss_deferred_reads.articleKey) ' +
      'WHERE (feedId,articleKey) IN (SELECT feedId,contentFingerprint FROM live WHERE paired<>contentFingerprint)')
  }

  // v15 parked proof records as edits. v16 consumed them, but a relay
  // forgot the DOI constraint after resolving a GUID-less cached row.
  // Register all witnesses before resolving any: two conflicting DOIs
  // must not be decided by the order in which the rows are returned.
  private static async recoverRssProofsUnlocked(): Promise<void> {
    const source: string = " WHERE articleKey LIKE char(31)||'rssproof:%' OR articleKey LIKE char(31)||'rssopaque:%'"
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT feedId,articleKey FROM rss_pending_reads' + source +
      ' UNION SELECT feedId,articleKey FROM rss_deferred_reads' + source +
      ' UNION SELECT s.feedId,s.identityKey FROM rss_seen_articles s ' +
      "WHERE s.identityKey LIKE char(31)||'rssproof:%' AND EXISTS (SELECT 1 FROM rss_articles a " +
      "WHERE a.feedId=s.feedId AND a.guid='' AND trim(a.doi)='' AND a.readDoiKey='' " +
      'AND (a.readModifiedAt>0 OR EXISTS (SELECT 1 FROM rss_deferred_reads d WHERE d.feedId=a.feedId ' +
      "AND d.articleKey=char(31)||'rssread:'||a.contentFingerprint||':'||trim(a.link))) " +
      'AND EXISTS (SELECT 1 FROM rss_seen_articles m WHERE m.feedId=a.feedId AND ' +
      "m.identityKey=char(31)||'rssread:'||a.contentFingerprint||':'||trim(a.link)) " +
      "AND instr(substr(s.identityKey,length(char(31)||'rssproof:')+66),a.contentFingerprint||':')=1)")
    const feeds: number[] = []
    const keys: string[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        feeds.push(DBHelper.safeGetLong(rows, 'feedId'))
        keys.push(DBHelper.safeGetString(rows, 'articleKey'))
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    for (let i: number = 0; i < keys.length; i++) {
      const key: string = keys[i]
      if (!key.startsWith(DBHelper.RSS_PROOF_KEY)) continue
      const proof: string = key.substring(DBHelper.RSS_PROOF_KEY.length)
      if (!/^[0-9a-f]{64}:-?\d+:10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(proof)) continue
      await DBHelper.markRssArticleSeenUnlocked(feeds[i], key)
      for (const table of ['rss_pending_reads', 'rss_deferred_reads']) {
        await DBHelper.executeSqlUnlocked('DELETE FROM ' + table + ' WHERE feedId=? AND articleKey=?', [feeds[i], key])
      }
      keys[i] = DBHelper.RSS_DOI_KEY + proof.substring(65)
    }
    for (let i: number = 0; i < keys.length; i++) {
      const key: string = keys[i]
      const local: string = await DBHelper.localRssKeyUnlocked(feeds[i], key)
      if (!local || local === key) continue
      await DBHelper.rekeyRssReadsUnlocked(feeds[i], key, local)
      const id: number = await DBHelper.queryArticleIdByKey(feeds[i], local, false)
      if (id > 0) await DBHelper.executeSqlUnlocked('UPDATE rss_articles SET guid=guid WHERE id=?', [id])
    }
    // v16 evicted malformed identifiers under a local raw key without
    // a matching retention marker. Give them one normal grace period.
    const now: number = Date.now()
    await DBHelper.executeSqlUnlocked(
      'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt,retainedAt) ' +
      "SELECT feedId,articleKey,?,? FROM rss_pending_reads WHERE articleKey LIKE char(31)||'rssraw:%'",
      [now, now])
    await DBHelper.recoverEvictedRssProofsUnlocked()
  }

  private static async repairPendingRssGuidsUnlocked(): Promise<void> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT feedId,articleKey FROM rss_pending_reads WHERE articleKey LIKE char(31)||'rssdoi:%' OR " +
      "articleKey LIKE char(31)||'rssguid:%' UNION " +
      "SELECT feedId,articleKey FROM rss_deferred_reads WHERE articleKey LIKE char(31)||'rssdoi:%' OR " +
      "articleKey LIKE char(31)||'rssguid:%'")
    const feeds: number[] = []
    const keys: string[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        feeds.push(DBHelper.safeGetLong(rows, 'feedId'))
        keys.push(DBHelper.safeGetString(rows, 'articleKey'))
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    for (let i: number = 0; i < keys.length; i++) {
      if (keys[i].startsWith(DBHelper.RSS_GUID_KEY)) {
        await DBHelper.localGuidReadUnlocked(feeds[i], keys[i])
        continue
      }
      const suffix: string = keys[i].substring(DBHelper.RSS_DOI_KEY.length)
      if (!/^-?\d+:10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(suffix)) continue
      await DBHelper.bindScopedRssGuidUnlocked(feeds[i], suffix.substring(0, suffix.indexOf(':')), keys[i])
    }
  }

  private static async repairRetiredRssProofsUnlocked(): Promise<void> {
    // A DOI read consumed before GUID promotion would share the GUID's
    // clock at eviction. A separate DOI choice means the proof may have
    // arrived later. Undo only the inferred binding, keeping both edits.
    // This also repairs databases on which v18 already inferred the key.
    await DBHelper.executeSqlUnlocked(
      "UPDATE rss_rdf_keys SET readDoiKey='' WHERE doi='' AND readDoiKey<>'' " +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=rss_rdf_keys.articleId) ' +
      'AND (EXISTS (SELECT 1 FROM rss_pending_reads p WHERE p.feedId=rss_rdf_keys.feedId ' +
      'AND p.articleKey=rss_rdf_keys.readDoiKey) OR EXISTS (SELECT 1 FROM rss_deferred_reads d ' +
      'WHERE d.feedId=rss_rdf_keys.feedId AND d.articleKey=rss_rdf_keys.readDoiKey))')
  }

  // v18 skipped native GUIDs. v19 could also cache a verified DOI when
  // the same GUID later arrived via rdf:about, leaving the choice private.
  private static async repairCachedRssProofsUnlocked(): Promise<void> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT a.id,a.feedId,a.contentFingerprint,a.link,a.doi,a.title,a.author,a.publishDate,a.guid ' +
      'FROM rss_articles a JOIN rss_seen_articles s ON s.feedId=a.feedId ' +
      "AND s.identityKey=?||a.contentFingerprint||':'||trim(a.link) WHERE trim(a.doi)<>'' AND a.guid<>''",
      [DBHelper.RSS_UNVERIFIED_PAIR + DBHelper.RSS_LINKED_KEY])
    const articles: RssArticle[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const article: RssArticle = new RssArticle()
        article.id = DBHelper.safeGetLong(rows, 'id')
        article.feedId = DBHelper.safeGetLong(rows, 'feedId')
        article.contentFingerprint = DBHelper.safeGetString(rows, 'contentFingerprint')
        article.guid = DBHelper.safeGetString(rows, 'guid')
        article.link = DBHelper.safeGetString(rows, 'link')
        article.doi = DBHelper.safeGetString(rows, 'doi')
        article.title = DBHelper.safeGetString(rows, 'title')
        article.author = DBHelper.safeGetString(rows, 'author')
        article.publishDate = DBHelper.safeGetString(rows, 'publishDate')
        articles.push(article)
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    for (const article of articles) {
      await DBHelper.restoreMatchedRssReadUnlocked(article.feedId, article.contentFingerprint, article, article.id)
    }
  }

  // v20 could cache a DOI edit and two legacy proofs (the sender's
  // GUID and URL) before learning that its own GUID had rotated. Preserve
  // the restriction on bare GUID export without assigning any new reads.
  private static async repairRssRelayScopesUnlocked(): Promise<void> {
    const now: number = Date.now()
    await DBHelper.executeSqlUnlocked(
      'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
      'SELECT feedId,?||substr(identityKey,?),max(lastSeenAt) FROM rss_seen_articles ' +
      "WHERE identityKey LIKE char(31)||'rssproof:%' GROUP BY feedId,substr(identityKey,?) HAVING count(*)>1",
      [DBHelper.RSS_LEGACY_SCOPE + DBHelper.RSS_DOI_KEY, DBHelper.RSS_PROOF_KEY.length + 66,
        DBHelper.RSS_PROOF_KEY.length + 66])
    await DBHelper.executeSqlUnlocked(
      'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
      "SELECT a.feedId,?||a.id,? FROM rss_articles a WHERE a.guid<>'' AND trim(a.doi)<>'' AND EXISTS (" +
      'SELECT 1 FROM rss_seen_articles s WHERE s.feedId=a.feedId AND s.identityKey=?||' + rssLiveDoiKeySql('a.') +
      ") UNION SELECT k.feedId,?||k.articleId,? FROM rss_rdf_keys k WHERE k.doi<>'' AND EXISTS (" +
      'SELECT 1 FROM rss_seen_articles s WHERE s.feedId=k.feedId AND s.identityKey=?||' + SQL_RETIRED_DOI_KEY + ')',
      [DBHelper.RSS_PRIVATE_KEY + 'verified:', now, DBHelper.RSS_LEGACY_SCOPE,
        DBHelper.RSS_PRIVATE_KEY + 'verified:', now, DBHelper.RSS_LEGACY_SCOPE])
    // Both an explicit replacement and a pre-fix pair of competing
    // candidates make a bare GUID ambiguous until a DOI is verified.
    await DBHelper.executeSqlUnlocked(
      'WITH candidates AS (SELECT feedId,substr(identityKey,?) AS tail,0 AS replaced FROM rss_seen_articles ' +
      "WHERE identityKey LIKE char(31)||'rdfprivate:published:%' UNION ALL " +
      'SELECT feedId,substr(identityKey,?),1 FROM rss_seen_articles ' +
      "WHERE identityKey LIKE char(31)||'rdfprivate:replaced:%'), " +
      'owners AS (SELECT feedId,substr(tail,instr(tail,char(31))+1) AS guid,replaced FROM candidates ' +
      'WHERE instr(tail,char(31))>0) INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
      "SELECT feedId,?||guid,? FROM owners WHERE guid<>'' GROUP BY feedId,guid HAVING count(*)>1 OR max(replaced)>0",
      [DBHelper.RSS_PUBLISHED_KEY.length + DBHelper.RSS_DOI_KEY.length + 1,
        DBHelper.RSS_REPLACED_KEY.length + DBHelper.RSS_DOI_KEY.length + 1, DBHelper.RSS_HELD_GUID, now])
  }

  private static async recoverEvictedRssProofsUnlocked(): Promise<void> {
    // A v17 GUID promotion could retain the whole citation but omit
    // the read-only DOI at eviction. The retained rdflink also exists
    // for native GUIDs, so require a prior GUID-less link and fingerprint.
    const retired: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT feedId,articleKey,link,fingerprint FROM rss_rdf_keys k ' +
      "WHERE doi='' AND readDoiKey='' AND link<>'' AND substr(fingerprint,1,1)=char(31) " +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=k.articleId) ' +
      'AND EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=k.feedId ' +
      "AND s.identityKey LIKE char(31)||'rssproof:%')")
    const feeds: number[] = []
    const guids: string[] = []
    const links: string[] = []
    const citations: string[] = []
    try {
      while (DBHelper.safeGoToNextRow(retired)) {
        feeds.push(DBHelper.safeGetLong(retired, 'feedId'))
        guids.push(DBHelper.safeGetString(retired, 'articleKey'))
        links.push(DBHelper.safeGetString(retired, 'link'))
        citations.push(DBHelper.safeGetString(retired, 'fingerprint'))
      }
    } finally {
      DBHelper.safeClose(retired)
    }
    for (let i: number = 0; i < guids.length; i++) {
      const fp: string = DBHelper.rdfCitationHash(citations[i])
      const key: string = await DBHelper.rssProofDoiUnlocked(feeds[i], fp, links[i] + citations[i])
      if (key) await DBHelper.executeSqlUnlocked(
        'UPDATE rss_rdf_keys SET readDoiKey=? WHERE feedId=? AND articleKey=? ' +
        'AND EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=rss_rdf_keys.feedId AND ' +
        "s.identityKey=char(31)||'rdflink:'||?||':'||rss_rdf_keys.link AND s.retainedAt>0) " +
        'AND EXISTS (SELECT 1 FROM rss_seen_articles f JOIN rss_seen_articles l ON l.feedId=f.feedId ' +
        'WHERE f.feedId=rss_rdf_keys.feedId AND f.identityKey=? ' +
        "AND l.identityKey=char(31)||'link:'||rss_rdf_keys.link)",
        [key, feeds[i], guids[i], fp, fp])
    }
    // A v16 GUID-less eviction retained the link but discarded the
    // citation used in the proof. A fingerprint alone cannot prove
    // ownership. Keep the edit private until a matching refresh.
    const uncertain: string =
      'WITH choices AS (SELECT feedId,articleKey FROM rss_pending_reads UNION SELECT feedId,articleKey FROM rss_deferred_reads),' +
      ' candidates AS (SELECT p.feedId,p.articleKey,s.lastSeenAt,s.retainedAt,' +
      "substr(p.articleKey,length(char(31)||'rssread:')+1,instr(substr(p.articleKey,length(char(31)||'rssread:')+1),':')-1) AS fp " +
      'FROM choices p JOIN rss_seen_articles s ON s.feedId=p.feedId AND s.identityKey=p.articleKey ' +
      "WHERE s.retainedAt>0 AND p.articleKey LIKE char(31)||'rssread:%'), " +
      'unverified AS (SELECT * FROM candidates c WHERE c.fp<>\'\' AND EXISTS (' +
      'SELECT 1 FROM rss_seen_articles v WHERE v.feedId=c.feedId AND ' +
      "v.identityKey LIKE char(31)||'rssproof:%' AND instr(substr(v.identityKey,length(char(31)||'rssproof:')+66),c.fp||':')=1) " +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.feedId=c.feedId AND a.contentFingerprint=c.fp) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_rdf_keys k WHERE k.feedId=c.feedId AND ' +
      "c.articleKey=char(31)||'rssread:'||c.fp||':'||k.link)) "
    await DBHelper.executeSqlUnlocked(uncertain +
      'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt,retainedAt) ' +
      'SELECT feedId,?||articleKey,lastSeenAt,retainedAt FROM unverified', [DBHelper.RSS_UNVERIFIED_PAIR])
    for (const table of ['rss_pending_reads', 'rss_deferred_reads']) {
      await DBHelper.executeSqlUnlocked(uncertain + 'UPDATE OR IGNORE ' + table +
        ' SET articleKey=?||articleKey WHERE (feedId,articleKey) IN (SELECT feedId,articleKey FROM unverified)',
        [DBHelper.RSS_UNVERIFIED_PAIR])
    }
  }

  // v6 detached colliding GUIDs before eviction. A real GUID-less article
  // can leave identical timestamps. Require the exact link and fingerprint
  // at the receiver instead of guessing ownership from the alias clock.
  private static async isolateDetachedRssReadsUnlocked(): Promise<void> {
    const prefix: string = DBHelper.RSS_PRIVATE_KEY + 'evicted:'
    for (const table of ['rss_pending_reads', 'rss_deferred_reads']) {
      const affected: string =
        'WITH raw AS (SELECT feedId,readModifiedAt,articleKey AS original,CASE WHEN substr(articleKey,1,length(?))=? ' +
        'THEN substr(articleKey,length(?)+1) ELSE articleKey END AS articleKey FROM ' + table + '), ' +
        'affected AS (SELECT p.feedId,p.original,s.lastSeenAt,s.retainedAt,CASE WHEN count(DISTINCT m.identityKey)=1 ' +
        "THEN char(31)||'rssread:'||substr(min(m.identityKey),length(char(31)||'rdflink:')+1) " +
        'ELSE ?||p.articleKey END AS resolved FROM raw p ' +
        'JOIN rss_seen_articles s ON s.feedId=p.feedId AND s.identityKey=p.articleKey ' +
        "JOIN rss_seen_articles m ON m.feedId=p.feedId AND m.identityKey>=char(31)||'rdflink:'||p.articleKey||':' " +
        "AND m.identityKey<char(31)||'rdflink:'||p.articleKey||';' " +
        "JOIN rss_seen_articles l ON l.feedId=m.feedId AND l.identityKey=char(31)||'link:'||" +
        "substr(m.identityKey,length(char(31)||'rdflink:'||p.articleKey||':')+1) " +
        // A later GUID-less refresh advances the standalone markers and
        // clears their retainedAt. The paired observation still survives.
        'JOIN rss_feeds f ON f.id=p.feedId WHERE m.retainedAt>0 AND ' +
        '(m.retainedAt=s.retainedAt OR (s.retainedAt=0 AND s.lastSeenAt>=m.retainedAt)) ' +
        'AND (m.retainedAt=l.retainedAt OR (l.retainedAt=0 AND l.lastSeenAt>=m.retainedAt)) ' +
        'AND NOT EXISTS (SELECT 1 FROM rss_seen_articles v WHERE v.feedId=m.feedId AND ' +
        "v.identityKey=char(31)||'rdfdistinct:'||char(31)||'rssread:'||substr(m.identityKey,length(char(31)||'rdflink:')+1)) " +
        'AND NOT EXISTS (SELECT 1 FROM rss_pending_reads q WHERE q.feedId=p.feedId AND q.readModifiedAt<p.readModifiedAt AND ' +
        "q.articleKey=char(31)||'rssread:'||substr(m.identityKey,length(char(31)||'rdflink:')+1)) " +
        'AND (p.original<>p.articleKey OR EXISTS (SELECT 1 FROM rss_seen_articles v WHERE v.feedId=p.feedId ' +
        "AND v.identityKey=char(31)||'rssread:'||substr(m.identityKey,length(char(31)||'rdflink:')+1)) OR (" +
        '(max(f.readRetentionDays,f.unreadRetentionDays)<=180 OR s.lastSeenAt>=m.retainedAt-180*86400000) ' +
        'AND (EXISTS (SELECT 1 FROM rss_guid_aliases x WHERE x.feedId=p.feedId) OR EXISTS (' +
        'SELECT 1 FROM rss_rdf_keys k WHERE k.feedId=p.feedId GROUP BY k.articleId HAVING count(*)>1)))) ' +
        'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.feedId=p.feedId ' +
        'AND p.articleKey IN (a.guid,a.contentFingerprint)) AND NOT EXISTS (' +
        'SELECT 1 FROM rss_rdf_keys k WHERE k.feedId=p.feedId AND k.articleKey=p.articleKey) ' +
        'GROUP BY p.feedId,p.original) '
      const args: string[] = [prefix, prefix, prefix, prefix]
      await DBHelper.executeSqlUnlocked(affected +
        'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt,retainedAt) ' +
        'SELECT feedId,resolved,lastSeenAt,retainedAt FROM affected', args)
      // Older peers may already have relayed the paired key. Collapse
      // the two spellings using the same clock and unread tie break.
      if (table === 'rss_pending_reads') {
        await DBHelper.executeSqlUnlocked(affected +
          'DELETE FROM rss_pending_reads WHERE rowid IN (SELECT p.rowid FROM affected a ' +
          'JOIN rss_pending_reads p ON p.feedId=a.feedId AND p.articleKey=a.original ' +
          'JOIN rss_pending_reads q ON q.feedId=a.feedId AND q.articleKey=a.resolved ' +
          'WHERE a.original<>a.resolved AND (q.readModifiedAt>p.readModifiedAt OR ' +
          '(q.readModifiedAt=p.readModifiedAt AND q.isRead<=p.isRead)))', args)
      }
      await DBHelper.executeSqlUnlocked(affected + 'UPDATE OR REPLACE ' + table + ' SET articleKey=(' +
        'SELECT resolved FROM affected WHERE feedId=' + table + '.feedId AND original=' + table + '.articleKey) ' +
        'WHERE (feedId,articleKey) IN (SELECT feedId,original FROM affected)', args)
    }
  }

  private static async repairRevisedRssDuplicatesUnlocked(): Promise<void> {
    // Older clients could keep a second, untouched HTTPS cache row after
    // the publisher restored the DOI on an already observed correction.
    // Require the exact DOI, GUID and URL. Only allow the newer citation
    // to fill previously empty author/date fields. Preserve any row
    // carrying a choice, its own aliases or a conflicting description.
    const duplicates: string =
      'WITH duplicates AS (SELECT d.id,d.feedId,d.guid,k.articleId,k.doi,d.contentFingerprint AS fingerprint,' +
      'trim(d.link) AS link,d.title,d.author,d.publishDate,k.fingerprint AS correction FROM rss_rdf_keys k ' +
      'JOIN rss_articles a ON a.id=k.articleId AND a.feedId=k.feedId AND lower(trim(a.doi))=k.doi ' +
      "JOIN rss_articles d ON d.feedId=k.feedId AND d.guid='https://'||substr(k.articleKey,8) " +
      "WHERE substr(k.articleKey,1,7)='http://' AND k.doi<>'' AND k.doi=lower(trim(d.doi)) AND d.id>a.id " +
      "AND k.fingerprint<>'' AND d.contentFingerprint<>'' AND substr(d.contentFingerprint,1,1)<>char(31) AND k.link<>'' " +
      'AND EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=k.feedId AND s.identityKey IN (' +
      "char(31)||'rdfrev:'||a.id||char(31)||d.title||char(31)||d.author||char(31)||d.publishDate," +
      "char(31)||'rdfrev:'||a.id||char(31)||d.title||char(31)||char(31)||d.publishDate," +
      "char(31)||'rdfrev:'||a.id||char(31)||d.title||char(31)||d.author||char(31)," +
      "char(31)||'rdfrev:'||a.id||char(31)||d.title||char(31)||char(31))) " +
      "AND (trim(d.link)=k.link OR (substr(k.link,1,7)='http://' AND trim(d.link)='https://'||substr(k.link,8))) " +
      'AND d.isRead=0 AND d.readModifiedAt=0 AND NOT EXISTS (SELECT 1 FROM rss_guid_aliases x ' +
      'WHERE x.articleId=d.id OR (x.feedId=d.feedId AND x.articleKey=d.guid AND x.articleId<>a.id)) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_rdf_keys r WHERE r.feedId=d.feedId AND r.articleKey=d.guid ' +
      'AND (r.articleId<>a.id OR r.doi<>k.doi OR r.fingerprint<>d.contentFingerprint OR r.link<>trim(d.link))) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_deferred_reads c WHERE c.feedId=d.feedId ' +
      'AND c.articleKey IN (d.guid,d.contentFingerprint)) AND NOT EXISTS (SELECT 1 FROM rss_pending_reads p ' +
      'WHERE p.feedId=d.feedId AND p.articleKey IN (d.guid,d.contentFingerprint))) '
    // An older blank-author revision cannot override the latest HTTP
    // description. Require that exact revision (including its hash) to
    // match before moving an alias or removing an untouched cache copy.
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(duplicates + 'SELECT * FROM duplicates')
    const ids: number[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const article: RssArticle = new RssArticle()
        article.title = DBHelper.safeGetString(rows, 'title')
        article.author = DBHelper.safeGetString(rows, 'author')
        article.publishDate = DBHelper.safeGetString(rows, 'publishDate')
        const current: string = DBHelper.safeGetString(rows, 'correction')
        const raw: string = DBHelper.rdfRevision(article)
        if (DBHelper.rdfCitationHash(raw) !== DBHelper.safeGetString(rows, 'fingerprint')) continue
        const variants: string[] = [raw, ...DBHelper.rdfPartialCitations(article).slice(0, 3)]
        const matches: string[] = variants.filter((variant: string): boolean => DBHelper.rdfCitationHash(variant) === current)
        if (matches.length === 0) continue
        const prefix: string = '\u001frdfrev:' + DBHelper.safeGetLong(rows, 'articleId')
        const feedId: number = DBHelper.safeGetLong(rows, 'feedId')
        if (await DBHelper.hasRssSeenArticle(feedId, prefix + matches[0])) ids.push(DBHelper.safeGetLong(rows, 'id'))
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    for (const id of ids) {
      await DBHelper.executeSqlUnlocked(duplicates +
        'INSERT OR IGNORE INTO rss_guid_aliases(feedId,articleKey,articleId) SELECT feedId,guid,articleId FROM duplicates WHERE id=?', [id])
      await DBHelper.executeSqlUnlocked(duplicates +
        'INSERT OR IGNORE INTO rss_rdf_keys(feedId,articleKey,articleId,doi,fingerprint,link) ' +
        'SELECT feedId,guid,articleId,doi,fingerprint,link FROM duplicates WHERE id=?', [id])
      await DBHelper.executeSqlUnlocked(duplicates +
        'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
        "SELECT feedId,char(31)||'rdfrev:'||articleId||char(31)||title||char(31)||author||char(31)||publishDate,? " +
        'FROM duplicates WHERE id=?', [Date.now(), id])
      await DBHelper.executeSqlUnlocked(duplicates + 'DELETE FROM rss_articles WHERE id=? AND id IN (SELECT id FROM duplicates)', [id])
    }
  }

  private static async repairReusedRssGuidsUnlocked(version: number = 0): Promise<void> {
    if (version >= 9) await DBHelper.rememberDeferredPairsUnlocked()
    if (version >= 7) await DBHelper.recoverRetiredDoiFingerprintsUnlocked()
    if (version >= 6) await DBHelper.isolateDetachedRssReadsUnlocked()
    // Through v9 the first rotation left the initial URL on the cached
    // row and its GUID in the alias table. Preserve that exact pair before
    // a later revision writes another URL for the original GUID.
    if (version >= 5) await DBHelper.executeSqlUnlocked(
      'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
      "SELECT a.feedId,char(31)||'rdfpair:'||a.id||char(31)||x.articleKey||char(31)||trim(a.link),? " +
      'FROM rss_articles a JOIN rss_guid_aliases x ON x.articleId=a.id AND x.feedId=a.feedId ' +
      // A GUID-only rotation leaves no correction row at all.
      "WHERE trim(a.link)<>'' AND trim(a.doi)<>'' AND NOT EXISTS (SELECT 1 FROM rss_rdf_keys k " +
      'WHERE k.feedId=a.feedId AND k.articleKey=a.guid AND (k.articleId<>a.id OR k.doi<>lower(trim(a.doi)))) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_rdf_keys r WHERE r.feedId=x.feedId AND r.articleKey=x.articleKey) ' +
      // Each unchanged-URL rotation can leave an alias without a
      // revision. Never infer a pair for a key claimed by another row.
      'AND NOT EXISTS (SELECT 1 FROM rss_articles b WHERE b.feedId=x.feedId AND b.guid=x.articleKey) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=x.feedId AND ' +
      "s.identityKey>=char(31)||'rdfpair:'||a.id||char(31)||x.articleKey||char(31) AND " +
      "s.identityKey<char(31)||'rdfpair:'||a.id||char(31)||x.articleKey||char(32))", [Date.now()])
    if (version >= 5) await DBHelper.repairRevisedRssDuplicatesUnlocked()
    // Older builds discarded a colliding hash, but retained the complete
    // citation under this DOI. Recover only a unique description.
    await DBHelper.executeSqlUnlocked(
      'UPDATE rss_rdf_keys SET fingerprint=coalesce((SELECT substr(min(s.identityKey),' +
      "length(char(31)||'rdfitem:'||rss_rdf_keys.doi)+1) FROM rss_seen_articles s " +
      "WHERE s.feedId=rss_rdf_keys.feedId AND s.identityKey>=char(31)||'rdfitem:'||rss_rdf_keys.doi||char(31) " +
      "AND s.identityKey<char(31)||'rdfitem:'||rss_rdf_keys.doi||char(32) HAVING count(*)=1),'') " +
      "WHERE fingerprint='' AND doi<>'' AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=rss_rdf_keys.articleId)")
    // A newer claimant may already have expired. Keep its choice locally
    // under a non-XML key, freeing the original alias for its older owner.
    const retired: string =
      'WITH collisions AS (SELECT k.feedId,k.articleKey FROM rss_rdf_keys k ' +
      'JOIN rss_guid_aliases x ON x.feedId=k.feedId AND x.articleKey=k.articleKey ' +
      'JOIN rss_articles a ON a.id=x.articleId AND a.feedId=x.feedId ' +
      'WHERE x.articleId<k.articleId AND NOT EXISTS (SELECT 1 FROM rss_articles r WHERE r.id=k.articleId)) '
    const retiredPrefix: string = DBHelper.RSS_PRIVATE_KEY + 'retired:'
    await DBHelper.executeSqlUnlocked(retired +
      'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt,retainedAt) ' +
      'SELECT feedId,?||articleKey,?,? FROM collisions', [retiredPrefix, Date.now(), Date.now()])
    for (const table of ['rss_pending_reads', 'rss_deferred_reads', 'rss_rdf_keys']) {
      await DBHelper.executeSqlUnlocked(retired + 'UPDATE ' + table +
        ' SET articleKey=?||articleKey WHERE (feedId,articleKey) IN (SELECT feedId,articleKey FROM collisions)',
        [retiredPrefix])
    }
    // Clearing just the GUID makes export fall back to an ambiguous hash.
    // Preserve the local hash for lookup but never use it as a wire key.
    // v6 already cleared the GUID. A normal GUID-less insert records its
    // own fingerprint/link markers, whereas a reused GUID recorded neither.
    // Missing markers cease to be evidence after their 180-day retention
    // period. A normal article can remain in the cache for a full year.
    const detached: string = version === 6 ?
      " OR (guid='' AND doi='' AND contentFingerprint NOT LIKE char(31)||'rdfprivate:%' " +
      "AND dateAdded>=? " +
      'AND EXISTS (SELECT 1 FROM rss_guid_aliases x JOIN rss_seen_articles s ' +
      'ON s.feedId=x.feedId AND s.identityKey=x.articleKey WHERE x.feedId=rss_articles.feedId ' +
      'AND x.articleId<rss_articles.id AND s.lastSeenAt>=rss_articles.dateAdded) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=rss_articles.feedId ' +
      "AND s.identityKey IN (rss_articles.contentFingerprint,char(31)||'link:'||rss_articles.link)))" : ''
    await DBHelper.executeSqlUnlocked(
      "UPDATE rss_articles SET guid='',contentFingerprint=?||CASE WHEN contentFingerprint='' " +
      "THEN 'id:'||id ELSE contentFingerprint END WHERE (guid<>'' AND (EXISTS (" +
      'SELECT 1 FROM rss_guid_aliases x JOIN rss_articles a ON a.id=x.articleId AND a.feedId=x.feedId ' +
      'WHERE x.feedId=rss_articles.feedId AND x.articleKey=rss_articles.guid AND x.articleId<rss_articles.id) ' +
      'OR EXISTS (SELECT 1 FROM rss_rdf_keys k WHERE k.feedId=rss_articles.feedId AND k.articleKey=rss_articles.guid ' +
      'AND k.articleId<rss_articles.id AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=k.articleId))))' +
      detached, version === 6 ? [DBHelper.RSS_PRIVATE_KEY, Date.now() - 180 * 86400000] : [DBHelper.RSS_PRIVATE_KEY])
    // v12 has no explicit owner marker. A local read touches the feed
    // and the row at the same clock tick. A remote read does not. Limit
    // recovery to that local evidence after the later row was inserted.
    if (version >= 12) await DBHelper.recoverLegacyRssOwnerUnlocked()
    // A provisional unsubscribe can predate the change of key. Move
    // the local choice with its cached owner before a later rollback.
    if (version >= 6) {
      for (const table of ['rss_pending_reads', 'rss_deferred_reads']) {
        // A remote timestamp can outlive the local insertion even if
        // maintenance runs much later. Require proof captured at reset
        // before assigning a disputed read to the newer GUID-less row.
        await DBHelper.executeSqlUnlocked('UPDATE OR REPLACE ' + table + ' SET articleKey=?||articleKey ' +
          'WHERE EXISTS (SELECT 1 FROM rss_articles a JOIN rss_articles r ' +
          "ON r.feedId=a.feedId AND r.id>a.id AND r.guid='' AND r.contentFingerprint=" + table + '.articleKey ' +
          "WHERE a.feedId=" + table + ".feedId AND a.guid='' AND a.contentFingerprint=?||" + table + '.articleKey ' +
          'AND r.dateAdded<=' + table + '.readModifiedAt AND NOT EXISTS (SELECT 1 FROM rss_seen_articles s ' +
          "WHERE s.feedId=r.feedId AND s.identityKey=char(31)||'rdfdeferred:'||r.id||':'||" + table + '.readModifiedAt) ' +
          'AND NOT EXISTS (SELECT 1 FROM rss_articles g WHERE g.feedId=a.feedId AND g.guid=' + table + '.articleKey))',
          [DBHelper.RSS_PRIVATE_KEY + 'ambiguous:', DBHelper.RSS_PRIVATE_KEY])
        await DBHelper.executeSqlUnlocked('UPDATE OR REPLACE ' + table + ' SET articleKey=?||articleKey ' +
          'WHERE EXISTS (SELECT 1 FROM rss_articles a WHERE a.feedId=' + table + '.feedId ' +
          "AND a.guid='' AND a.contentFingerprint=?||" + table + '.articleKey ' +
          // A later GUID owner would defer its own read under that GUID.
          // A remote read clock can run ahead of the local insert clock.
          'AND NOT EXISTS (SELECT 1 FROM rss_articles r WHERE r.feedId=' + table + '.feedId ' +
          'AND (r.guid=' + table + '.articleKey OR (r.contentFingerprint=' + table + '.articleKey ' +
          // A GUID-less claimant can own a deferred bare key only if
          // the article already existed when that choice was made.
          "AND (r.id<a.id OR (r.guid='' AND r.dateAdded<=" + table + '.readModifiedAt))))))',
          [DBHelper.RSS_PRIVATE_KEY, DBHelper.RSS_PRIVATE_KEY])
      }
    }
    await DBHelper.applyCachedLinkedReadsUnlocked()
  }

  private static async recoverLegacyRssOwnerUnlocked(): Promise<void> {
    const ambiguous: string = DBHelper.RSS_PRIVATE_KEY + 'ambiguous:'
    const now: number = Date.now()
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'WITH choices AS (SELECT feedId,articleKey,readModifiedAt FROM rss_deferred_reads UNION ' +
      'SELECT feedId,articleKey,readModifiedAt FROM rss_pending_reads) ' +
      'SELECT DISTINCT a.id,a.feedId,a.contentFingerprint,c.readModifiedAt FROM choices c ' +
      'JOIN rss_feeds f ON f.id=c.feedId ' +
      'JOIN rss_articles a ON a.feedId=f.id AND a.contentFingerprint=CASE WHEN substr(c.articleKey,1,length(?))=? ' +
      'THEN substr(c.articleKey,length(?)+1) ELSE c.articleKey END ' +
      'JOIN rss_articles old ON old.feedId=f.id AND old.id<a.id AND old.contentFingerprint=?||a.contentFingerprint ' +
      "WHERE a.guid='' AND old.guid='' AND a.dateAdded>0 AND c.readModifiedAt>a.dateAdded AND c.readModifiedAt<=? " +
      "AND trim(a.link)<>'' AND trim(old.link)<>trim(a.link) AND substr(a.contentFingerprint,1,1)<>char(31) " +
      // A second local edit replaces the feed clock. v12 deferred live
      // choices in one INSERT. A deferred GUID edit at that exact clock
      // can bound the reset from below. A later GUID also suffices if
      // exactly one provisional reset is recorded, and its insert order
      // matches the live articles. Never rely on row numbers alone.
      // Do not infer this from clocks alone, from an older deferred row,
      // or from pending reads after the reset evidence has disappeared.
      'AND (f.dateModified=c.readModifiedAt OR (f.dateModified>c.readModifiedAt AND f.dateModified<=? AND EXISTS (' +
      'SELECT 1 FROM rss_deferred_reads d JOIN rss_deferred_reads stamp ON stamp.feedId=d.feedId ' +
      'AND stamp.readModifiedAt=f.dateModified AND stamp.barrier=stamp.readModifiedAt ' +
      'JOIN rss_articles other ON other.feedId=d.feedId AND other.guid=stamp.articleKey ' +
      'JOIN feed_revisions reg ON reg.url=f.url AND reg.active=1 AND reg.resetAt>=stamp.barrier ' +
      'WHERE d.feedId=c.feedId AND d.articleKey=c.articleKey AND d.readModifiedAt=c.readModifiedAt ' +
      'AND ((other.id<a.id AND stamp.rowid<d.rowid) OR (other.id>a.id AND stamp.rowid>d.rowid AND EXISTS (' +
      "SELECT 1 FROM citeora_app_metadata h WHERE h.metadataKey='rssRepair:'||f.url " +
      "AND h.metadataValue='|'||CAST(substr(h.metadataValue,2) AS INTEGER)||','||reg.resetAt " +
      'AND CAST(substr(h.metadataValue,2) AS INTEGER)<d.barrier))) ' +
      "AND d.barrier=d.readModifiedAt AND other.guid<>'' AND other.readModifiedAt=0 AND a.readModifiedAt=0))) " +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles r WHERE r.feedId=a.feedId AND r.guid=a.contentFingerprint)',
      [ambiguous, ambiguous, ambiguous, DBHelper.RSS_PRIVATE_KEY, now, now])
    const owners: RssDeferredOwner[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        owners.push({ id: DBHelper.safeGetLong(rows, 'id'), feedId: DBHelper.safeGetLong(rows, 'feedId'),
          contentFingerprint: DBHelper.safeGetString(rows, 'contentFingerprint'),
          readModifiedAt: DBHelper.safeGetLong(rows, 'readModifiedAt') })
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    for (const owner of owners) {
      const stamp: number = owner.readModifiedAt
      const fp: string = owner.contentFingerprint
      await DBHelper.markRssArticleSeenUnlocked(owner.feedId, '\u001frdfdeferred:' + owner.id + ':' + stamp)
      // v13 may already have isolated the ambiguous choice. Never release
      // another timestamp or replace a competing pending edit.
      for (const table of ['rss_pending_reads', 'rss_deferred_reads']) {
        await DBHelper.executeSqlUnlocked('UPDATE OR IGNORE ' + table +
          ' SET articleKey=? WHERE feedId=? AND articleKey=? AND readModifiedAt=?', [fp, owner.feedId, ambiguous + fp, stamp])
      }
      await DBHelper.executeSqlUnlocked('UPDATE rss_articles SET guid=guid WHERE id=? AND EXISTS (' +
        'SELECT 1 FROM rss_pending_reads WHERE feedId=? AND articleKey=? AND readModifiedAt=?)',
        [owner.id, owner.feedId, fp, stamp])
    }
  }

  private static async migrateRssUniqueness(): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      await DBHelper.repairReusedRssGuidsUnlocked()
      // Keep the oldest stable row for each non-empty identity. Running the
      // GUID pass first also removes rows that would otherwise conflict in both groups.
      await DBHelper.executeSqlUnlocked(
        "DELETE FROM rss_articles WHERE trim(guid) != '' AND id NOT IN (" +
        "SELECT MIN(id) FROM rss_articles WHERE trim(guid) != '' GROUP BY feedId, guid)")
      await DBHelper.executeSqlUnlocked(
        "DELETE FROM rss_articles WHERE trim(contentFingerprint) != '' AND id NOT IN (" +
        "SELECT MIN(id) FROM rss_articles WHERE trim(contentFingerprint) != '' " +
        "GROUP BY feedId, contentFingerprint)")
      await DBHelper.executeSqlUnlocked(
        "CREATE UNIQUE INDEX IF NOT EXISTS uq_rss_articles_feed_guid_nonempty " +
        "ON rss_articles(feedId, guid) WHERE trim(guid) != ''")
      await DBHelper.executeSqlUnlocked(
        "CREATE UNIQUE INDEX IF NOT EXISTS uq_rss_articles_feed_fingerprint_nonempty " +
        "ON rss_articles(feedId, contentFingerprint) WHERE trim(contentFingerprint) != ''")
    })
  }

  /**
   * One-time v5 purge: TOC-alert front/back matter ("Table of Contents",
   * "... Publication Information", "Scanning the Issue", "Blank Page", ...)
   * that earlier builds inserted as regular articles. RssParser now skips
   * these at sync time; this removes the rows already on device. Pattern
   * matching mirrors RssParser.isFrontMatterArticle (prefix or suffix after
   * case folding; SQLite LIKE is ASCII case-insensitive already).
   */
  private static async purgeFrontMatterArticles(): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    await DBHelper.safeExecuteSql(
      "DELETE FROM rss_articles WHERE lower(trim(title)) LIKE 'table of contents%'" +
      " OR lower(trim(title)) LIKE '%publication information'" +
      " OR lower(trim(title)) LIKE 'scanning the issue%'" +
      " OR lower(trim(title)) LIKE 'blank page%'" +
      " OR lower(trim(title)) LIKE 'front cover%'" +
      " OR lower(trim(title)) LIKE 'back cover%'")
  }

  /**
   * Older builds could remove an item without clearing reader state or PDF
   * annotations. These rows can no longer be reached, so remove them once the
   * database is opened. Current permanent deletion also clears them directly.
   */
  private static async cleanupOrphanedLiteratureData(): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    await DBHelper.safeExecuteSql(
      'DELETE FROM pdf_annotations WHERE articleId NOT IN (SELECT id FROM local_articles)')
    await DBHelper.safeExecuteSql(
      'DELETE FROM notes WHERE articleId NOT IN (SELECT id FROM local_articles)')
    await DBHelper.safeExecuteSql(
      'DELETE FROM pdf_reading_states WHERE articleId NOT IN (SELECT id FROM local_articles)')
    await DBHelper.safeExecuteSql(
      'DELETE FROM ai_messages WHERE chatId NOT IN (SELECT id FROM ai_chats)')
    await DBHelper.safeExecuteSql(
      'DELETE FROM ai_chats WHERE articleId NOT IN (SELECT id FROM local_articles)')
    await DBHelper.safeExecuteSql(
      'DELETE FROM article_tags WHERE articleId NOT IN (SELECT id FROM local_articles)')
    await DBHelper.safeExecuteSql(
      'DELETE FROM collection_articles WHERE articleId NOT IN (SELECT id FROM local_articles)')
    await DBHelper.safeExecuteSql(
      'DELETE FROM attachments WHERE itemId NOT IN (SELECT id FROM local_articles)')
    await DBHelper.safeExecuteSql(
      'DELETE FROM tags WHERE id NOT IN (SELECT DISTINCT tagId FROM article_tags)')
  }

  // ---------- feeds ----------

  private static feedValues(feed: RssFeed): relationalStore.ValuesBucket {
    return {
      'url': feed.url,
      'title': feed.title,
      'description': feed.description,
      'link': feed.link,
      'lastSyncTime': feed.lastSyncTime,
      'autoRefreshInterval': feed.autoRefreshInterval,
      'unreadRetentionDays': feed.unreadRetentionDays,
      'readRetentionDays': feed.readRetentionDays,
      'refreshIntervalMinutes': feed.refreshIntervalMinutes,
      'etag': feed.etag,
      'lastModified': feed.lastModified,
      'notModifiedStreak': feed.notModifiedStreak,
      'dateModified': Date.now()
    }
  }

  static async queryRetiredFeeds(): Promise<ArchiveFeedRevision[]> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT r.url,r.changedAt,r.active,r.resetAt,coalesce(m.metadataValue,'') AS history " +
      "FROM feed_revisions AS r LEFT JOIN citeora_app_metadata AS m ON m.metadataKey='rssRepair:'||r.url ORDER BY r.url")
    const result: ArchiveFeedRevision[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const active: boolean = DBHelper.safeGetLong(rows, 'active') === 1
        const changed: number = DBHelper.safeGetLong(rows, 'changedAt')
        const reset: number = DBHelper.safeGetLong(rows, 'resetAt')
        // A pre-upgrade invalid clock has no ordering authority over a
        // valid peer. Keep the earliest representable event after its reset.
        const cutoff: number = DBHelper.validRemovalClock(reset) && reset > 0 ? reset : 0
        const valid: boolean = active ? DBHelper.validRssClock(changed) : DBHelper.validRemovalClock(changed)
        const stamp: number = changed > 0 && valid ? changed : Math.max(1, active ? cutoff + 1 : cutoff)
        const revision: ArchiveFeedRevision = { url: DBHelper.safeGetString(rows, 'url'), changedAt: stamp,
          active: active, resetAt: Math.min(cutoff, active ? stamp - 1 : stamp) }
        const history: string = DBHelper.safeGetString(rows, 'history')
        if (history) DBHelper.readRemovalHistory(revision, history)
        result.push(revision)
      }
      return result
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  private static expiredReadClockKey(feedId: number): string {
    return 'rssExpiredRead:' + feedId.toString()
  }

  // RSS clocks are UTC milliseconds. Reject values outside the Date range
  // before they can exhaust safe integer precision on a local increment.
  private static readonly MAX_RSS_CLOCK: number = 8640000000000000

  private static validRssClock(stamp: number): boolean {
    return Number.isSafeInteger(stamp) && stamp >= 0 && stamp <= DBHelper.MAX_RSS_CLOCK
  }

  // A re-registration uses stamp+1. It must still be editable, so that
  // registration itself cannot already be at the exhausted clock value.
  private static validRemovalClock(stamp: number): boolean {
    return DBHelper.validRssClock(stamp) && stamp + 1 < DBHelper.MAX_RSS_CLOCK
  }

  // Used only in UPDATEs of NOT NULL clocks. An exhausted valid clock
  // yields NULL, aborting the transaction even for bulk mark-as-read.
  // An impossible legacy value can instead be replaced by the local time.
  private static nextRssClockSql(column: string, related: string): string {
    const limit: string = DBHelper.MAX_RSS_CLOCK.toString()
    const increment = (field: string): string =>
      "CASE WHEN typeof(" + field + ") <> 'integer' OR " + field + ' > ' + limit + ' THEN 0 ELSE ' + field + ' + 1 END'
    return 'nullif(max(?, ' + increment(column) + ', coalesce((' + related + '),0)), ' + limit + ' + 1)'
  }

  private static async clearExpiredReadClockUnlocked(feedId: number): Promise<void> {
    await DBHelper.executeSqlUnlocked('DELETE FROM rss_deferred_reads WHERE feedId=?', [feedId])
    await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=? OR metadataKey GLOB ?',
      [DBHelper.expiredReadClockKey(feedId), 'rssUndated:' + feedId.toString() + ':*'])
  }

  private static async greatestFeedReadClockUnlocked(feedId: number): Promise<number> {
    const expired: number = await DBHelper.readMetadataVersion(DBHelper.expiredReadClockKey(feedId))
    let stamp: number = DBHelper.validRssClock(expired) ? expired : 0
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT max(stamp) AS latest FROM (' +
      'SELECT max(readModifiedAt) AS stamp FROM rss_articles WHERE feedId=? ' +
      "AND typeof(readModifiedAt)='integer' AND readModifiedAt BETWEEN 1 AND ? UNION ALL " +
      'SELECT max(readModifiedAt) AS stamp FROM rss_pending_reads WHERE feedId=? ' +
      "AND typeof(readModifiedAt)='integer' AND readModifiedAt BETWEEN 1 AND ? UNION ALL " +
      'SELECT max(readModifiedAt) AS stamp FROM rss_deferred_reads WHERE feedId=? ' +
      "AND typeof(readModifiedAt)='integer' AND readModifiedAt BETWEEN 1 AND ?)",
      [feedId, DBHelper.MAX_RSS_CLOCK, feedId, DBHelper.MAX_RSS_CLOCK, feedId, DBHelper.MAX_RSS_CLOCK])
    try {
      if (DBHelper.safeGoToNextRow(rows)) stamp = Math.max(stamp, DBHelper.safeGetLong(rows, 'latest'))
      return stamp
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  private static async retireFeedCopyUnlocked(url: string, id: number): Promise<void> {
    if (!await DBHelper.hasFeedUrlUnlocked(url, id)) {
      await DBHelper.stampFeedUnlocked(url, false, id)
      return
    }
    // Archive reads are keyed by URL. Retain the high water mark even
    // when the copy that saw the newest read leaves first.
    const stamp: number = await DBHelper.greatestFeedReadClockUnlocked(id)
    if (stamp <= 0) return
    await DBHelper.executeSqlUnlocked(
      "INSERT OR REPLACE INTO citeora_app_metadata (metadataKey, metadataValue) " +
      "SELECT 'rssExpiredRead:' || f.id, ? FROM rss_feeds AS f " +
      "LEFT JOIN citeora_app_metadata AS m ON m.metadataKey='rssExpiredRead:' || f.id " +
      "WHERE f.url=? AND f.id<>? AND (coalesce(CAST(m.metadataValue AS INTEGER),0)<? OR CAST(m.metadataValue AS INTEGER)>? " +
      "OR CAST(m.metadataValue AS REAL)<>CAST(m.metadataValue AS INTEGER))",
      [stamp.toString(), url, id, stamp, DBHelper.MAX_RSS_CLOCK])
  }

  // Subscription clocks only advance on explicit URL changes, never on
  // refreshes, read events or archive replay. A re-subscribe beats an old removal.
  private static async stampFeedUnlocked(url: string, active: boolean, retiringId: number = 0): Promise<void> {
    // Capture the last read clocks before deleting the rows (also done by
    // the URL-change trigger). They can exceed both the subscription clock
    // and wall time after multiple edits on a device with a slow clock.
    let stamp: number = Date.now()
    if (!active && retiringId > 0) {
      stamp = Math.max(stamp, await DBHelper.greatestFeedReadClockUnlocked(retiringId))
    }
    let resetAt: number = 0
    const prior: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT changedAt, active, resetAt FROM feed_revisions WHERE url=?', [url])
    try {
      if (DBHelper.safeGoToNextRow(prior)) {
        const changed: number = DBHelper.safeGetLong(prior, 'changedAt')
        const reset: number = DBHelper.safeGetLong(prior, 'resetAt')
        const priorActive: boolean = DBHelper.safeGetLong(prior, 'active') === 1
        if (DBHelper.validRemovalClock(reset)) resetAt = reset
        if (priorActive ? DBHelper.validRssClock(changed) : DBHelper.validRemovalClock(changed)) {
          stamp = Math.max(stamp, changed + 1)
          if (!priorActive) resetAt = changed
        }
        stamp = Math.max(stamp, resetAt + 1)
      }
    } finally {
      DBHelper.safeClose(prior)
    }
    if (!(active ? DBHelper.validRssClock(stamp) : DBHelper.validRemovalClock(stamp))) {
      throw new Error('RSS subscription clock exhausted')
    }
    await DBHelper.executeSqlUnlocked(
      'INSERT OR REPLACE INTO feed_revisions (url,changedAt,active,resetAt) VALUES (?,?,?,?)',
      [url, stamp, active ? 1 : 0, resetAt])
    await DBHelper.saveRemovalHistoryUnlocked(url, '')
  }

  private static repairTimes(revision?: ArchiveFeedRevision): number[] {
    const times: number[] = (revision?.repairedRemovals ?? []).slice()
    if (revision?.repairedRemovalAt) times.push(revision.repairedRemovalAt)
    return times
  }

  // The original single decimal timestamp remains readable. Multiple
  // clocks are stored in sorted order so replay cannot grow the record.
  private static removalHistory(revision?: ArchiveFeedRevision): string {
    const repairs: string = DBHelper.repairTimes(revision).join(',')
    if (!revision?.observedResets) return repairs
    return repairs + '|' + revision.observedResets.join(',')
  }

  private static readRemovalHistory(revision: ArchiveFeedRevision, history: string): void {
    const parts: string[] = history.split('|')
    const reset: number = revision.resetAt ?? 0
    if (parts.length === 2) {
      const observed: number[] = parts[1].split(',').map((s: string): number => Number(s))
      if (DBHelper.validObservedResets(observed, reset)) revision.observedResets = observed
    }
    const base: number = revision.observedResets?.[0] ?? reset
    const repairs: number[] = parts[0].split(',').map((s: string): number => Number(s))
      .filter((n: number): boolean => DBHelper.validRemovalClock(n) && n > base && n < revision.changedAt)
    DBHelper.setRepairTimes(revision, repairs)
  }

  private static setRepairTimes(revision: ArchiveFeedRevision, repairs: number[]): void {
    // Keep the original scalar field when possible for older peers.
    if (revision.active && repairs.length > 0 && repairs[repairs.length - 1] > (revision.resetAt ?? 0)) {
      revision.repairedRemovalAt = repairs.pop()
    }
    if (repairs.length > 0) revision.repairedRemovals = repairs
  }

  private static validObservedResets(values: number[], reset: number): boolean {
    if (!Array.isArray(values) || values.length < 2 || values[values.length - 1] !== reset) return false
    for (let i: number = 0; i < values.length; i++) {
      if (!DBHelper.validRemovalClock(values[i]) || (i > 0 && values[i] <= values[i - 1])) return false
    }
    return true
  }

  private static async saveRemovalHistoryUnlocked(url: string, history: string): Promise<void> {
    const key: string = 'rssRepair:' + url
    if (history) {
      await DBHelper.executeSqlUnlocked(
        'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)', [key, history])
    } else {
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', [key])
    }
  }

  private static async hasFeedUrlUnlocked(url: string, exceptId: number = 0): Promise<boolean> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT 1 FROM rss_feeds WHERE url=? AND id<>? LIMIT 1', [url, exceptId])
    try {
      return DBHelper.safeGoToNextRow(rows)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  // An older client published a removal even when a duplicate was still
  // subscribed. Repair only that impossible local combination, before
  // applying remote events. The next tick beats the erroneous removal
  // without outranking a genuine later unsubscribe.
  private static async repairSurvivingFeedsUnlocked(onlyUrl: string = ''): Promise<number> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT r.url, r.changedAt, r.resetAt, min(f.id) AS survivor FROM feed_revisions AS r ' +
      "JOIN rss_feeds AS f ON f.url=r.url WHERE r.active=0 AND (?='' OR r.url=?) GROUP BY r.url,r.changedAt,r.resetAt",
      [onlyUrl, onlyUrl])
    const repairs: ArchiveFeedRevision[] = []
    let survivor: number = 0
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const changed: number = DBHelper.safeGetLong(rows, 'changedAt')
        const prior: number = DBHelper.safeGetLong(rows, 'resetAt')
        const reset: number = DBHelper.validRemovalClock(prior) && prior !== changed ? prior : 0
        const repaired: number = DBHelper.validRemovalClock(changed) && changed > reset ? changed : 0
        repairs.push({ url: DBHelper.safeGetString(rows, 'url'), active: true, resetAt: reset,
          changedAt: Math.max(reset, repaired) + 1, repairedRemovalAt: repaired })
        survivor = DBHelper.safeGetLong(rows, 'survivor')
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    for (const revision of repairs) {
      // The surviving subscription never stopped. Keep both its true
      // reset and the original ordering of all live and pending reads.
      await DBHelper.executeSqlUnlocked(
        'UPDATE feed_revisions SET active=1, changedAt=?, resetAt=? WHERE url=?',
        [revision.changedAt, revision.resetAt ?? 0, revision.url])
      await DBHelper.saveRemovalHistoryUnlocked(revision.url, DBHelper.removalHistory(revision))
    }
    return survivor
  }

  static async insertFeed(feed: RssFeed, initialArticles: RssArticle[] = [],
    cancelled?: () => boolean): Promise<number> {
    const newId = await DBHelper.runTransaction<number>(() =>
      DBHelper.insertFeedUnlocked(feed, initialArticles, cancelled))
    if (newId > 0) DBHelper.notifyLibraryChangedForSync()
    return newId
  }

  private static async insertFeedUnlocked(feed: RssFeed, initialArticles: RssArticle[],
    cancelled?: () => boolean): Promise<number> {
    if (cancelled?.()) return -1
    // Check inside the writer queue so simultaneous dialogs cannot both
    // pass. Existing legacy duplicates are left untouched.
    const existing: boolean = await DBHelper.hasFeedUrlUnlocked(feed.url)
    const id: number = existing ? await DBHelper.repairSurvivingFeedsUnlocked(feed.url) :
      await DBHelper.insertUnlocked('rss_feeds', DBHelper.feedValues(feed), false)
    if (id <= 0) return -1
    if (!existing) {
      await DBHelper.stampFeedUnlocked(feed.url, true)
      // The title and retention selected on creation are explicit settings.
      await DBHelper.executeSqlUnlocked(
        'UPDATE rss_feeds SET settingsAt=(SELECT changedAt FROM feed_revisions WHERE url=?) WHERE id=?',
        [feed.url, id])
    }
    await DBHelper.insertInitialArticlesUnlocked(id, initialArticles, cancelled)
    return id
  }

  private static async insertInitialArticlesUnlocked(id: number, initialArticles: RssArticle[],
    cancelled?: () => boolean): Promise<void> {
    for (let i: number = 0; i < initialArticles.length; i++) {
      if (cancelled?.()) throw new Error('RSS addition cancelled')
      if (await DBHelper.insertArticleUnlocked(initialArticles[i], id) < 0) {
        throw new Error('Failed to store initial RSS article')
      }
    }
    if (cancelled?.()) throw new Error('RSS addition cancelled')
  }

  // Sidebar order is local presentation state. Sync, backup and refresh keep
  // their existing deterministic database order and never export these IDs.
  static async queryAllFeeds(sidebarOrder: boolean = false): Promise<Array<RssFeed>> {
    if (!DBHelper.store) return []
    if (sidebarOrder) return DBHelper.runSerializedWrite<RssFeed[]>(() => DBHelper.orderedFeedsUnlocked())
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT f.*, coalesce(r.resetAt,0) AS subscriptionResetAt FROM rss_feeds AS f ' +
      'LEFT JOIN feed_revisions AS r ON r.url = f.url ORDER BY f.id')
    try {
      const results: Array<RssFeed> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const feed: RssFeed = new RssFeed()
        feed.id = DBHelper.safeGetLong(resultSet, 'id')
        feed.url = DBHelper.safeGetString(resultSet, 'url')
        feed.title = DBHelper.safeGetString(resultSet, 'title')
        feed.description = DBHelper.safeGetString(resultSet, 'description')
        feed.link = DBHelper.safeGetString(resultSet, 'link')
        feed.lastSyncTime = DBHelper.safeGetLong(resultSet, 'lastSyncTime')
        feed.autoRefreshInterval = DBHelper.safeGetLong(resultSet, 'autoRefreshInterval')
        feed.unreadRetentionDays = DBHelper.safeGetLong(resultSet, 'unreadRetentionDays')
        feed.readRetentionDays = DBHelper.safeGetLong(resultSet, 'readRetentionDays')
        feed.refreshIntervalMinutes = DBHelper.safeGetLong(resultSet, 'refreshIntervalMinutes')
        feed.etag = DBHelper.safeGetString(resultSet, 'etag')
        feed.lastModified = DBHelper.safeGetString(resultSet, 'lastModified')
        feed.notModifiedStreak = DBHelper.safeGetLong(resultSet, 'notModifiedStreak')
        const edit: number = DBHelper.safeGetLong(resultSet, 'settingsAt')
        feed.settingsAt = DBHelper.validRssClock(edit) ? edit : 0
        feed.subscriptionResetAt = DBHelper.safeGetLong(resultSet, 'subscriptionResetAt')
        results.push(feed)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  private static readonly FEED_ORDER_KEY: string = 'layout:rssFeedOrder:v1'

  private static async orderedFeedsUnlocked(): Promise<RssFeed[]> {
    const feeds = await DBHelper.queryAllFeeds()
    if (feeds.length < 2) return feeds
    const result = await DBHelper.safeQuerySql(
      'SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey = ?', [DBHelper.FEED_ORDER_KEY])
    let stored: string = ''
    try {
      if (DBHelper.safeGoToNextRow(result)) stored = DBHelper.safeGetString(result, 'metadataValue')
    } finally {
      DBHelper.safeClose(result)
    }
    if (!stored) return feeds
    const remaining = new Map<string, RssFeed>()
    for (const feed of feeds) remaining.set(feed.id.toString(), feed)
    const ordered: RssFeed[] = []
    for (const key of stored.split(',')) {
      const feed = remaining.get(key)
      if (!feed) continue
      ordered.push(feed)
      remaining.delete(key)
    }
    // Ignore removed/invalid/duplicate IDs. New local and remote feeds append.
    remaining.forEach((feed: RssFeed) => { ordered.push(feed) })
    return ordered
  }

  /** Returns false for a URL already in use, without changing either subscription. */
  static async updateFeed(feed: RssFeed, expected?: RssFeed | null): Promise<boolean> {
    const updated = await DBHelper.runTransaction<boolean>(() => DBHelper.updateFeedUnlocked(feed, expected))
    if (updated) DBHelper.notifyLibraryChangedForSync()
    return updated
  }

  private static async requireFeedUnlocked(id: number, expected: RssFeed): Promise<void> {
    const baseline = await DBHelper.safeQuerySql(
      'SELECT f.settingsAt FROM rss_feeds f LEFT JOIN feed_revisions r ON r.url=f.url ' +
      'WHERE f.id=? AND f.url=? AND COALESCE(r.resetAt,0)=? AND f.title=? AND ' +
      'COALESCE(f.unreadRetentionDays,0)=? AND COALESCE(f.readRetentionDays,0)=? ' +
      'AND COALESCE(f.refreshIntervalMinutes,0)=?',
      [expected.id, expected.url, expected.subscriptionResetAt ?? 0, expected.title,
        expected.unreadRetentionDays, expected.readRetentionDays, expected.refreshIntervalMinutes])
    try {
      if (id !== expected.id || !DBHelper.safeGoToNextRow(baseline)) throw new Error('Feed changed')
      // A sync may change the settings at the same timestamp. Compare the
      // form fields above and normalize legacy clocks exactly as queryAllFeeds.
      const edit = DBHelper.safeGetLong(baseline, 'settingsAt')
      if ((DBHelper.validRssClock(edit) ? edit : 0) !== expected.settingsAt) throw new Error('Feed changed')
    } finally {
      DBHelper.safeClose(baseline)
    }
  }

  private static async updateFeedUnlocked(feed: RssFeed, expected?: RssFeed | null): Promise<boolean> {
    const oldUrl: string = await DBHelper.feedUrlUnlocked(feed.id)
    if (expected) await DBHelper.requireFeedUnlocked(feed.id, expected)
    if (oldUrl !== feed.url) {
      if (!feed.url.trim()) throw new Error('Missing feed address')
      if (await DBHelper.hasFeedUrlUnlocked(feed.url, feed.id)) return false
      if (oldUrl) await DBHelper.retireFeedCopyUnlocked(oldUrl, feed.id)
    }
    const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_feeds')
    where.equalTo('id', feed.id)
    // An in-flight refresh can update validators after the edit form was opened.
    // Only changing the URL should reset these fields.
    const values: relationalStore.ValuesBucket = expected && oldUrl === feed.url ? {
      'title': feed.title, 'unreadRetentionDays': feed.unreadRetentionDays,
      'readRetentionDays': feed.readRetentionDays, 'refreshIntervalMinutes': feed.refreshIntervalMinutes,
      'dateModified': Date.now()
    } : DBHelper.feedValues(feed)
    if (await DBHelper.updateUnlocked(values, where) !== 1) throw new Error('Missing feed')
    if (oldUrl !== feed.url) {
      await DBHelper.clearExpiredReadClockUnlocked(feed.id)
      await DBHelper.stampFeedUnlocked(feed.url, true)
    }
    // Advance the stored clock in the writer transaction, independent of
    // the dialog's snapshot. Editing a title cannot revive a deleted feed.
    await DBHelper.executeSqlUnlocked(
      'UPDATE rss_feeds SET settingsAt=' + DBHelper.nextRssClockSql('settingsAt',
        'SELECT changedAt + 1 FROM feed_revisions WHERE url=? AND changedAt<=?') + ' WHERE id=?',
      [Date.now(), feed.url, DBHelper.MAX_RSS_CLOCK, feed.id])
    // Publish the new policy and the matching cache in the same commit.
    // A URL replacement instead receives a fresh cache from its new source.
    if (expected && oldUrl === feed.url && (expected.readRetentionDays !== feed.readRetentionDays ||
      expected.unreadRetentionDays !== feed.unreadRetentionDays)) {
      await DBHelper.expireRssUnlocked(feed.id, feed.unreadRetentionDays, feed.readRetentionDays, 'read')
    }
    return true
  }

  private static async feedUrlUnlocked(id: number): Promise<string> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql('SELECT url FROM rss_feeds WHERE id=?', [id])
    try {
      return DBHelper.safeGoToNextRow(rows) ? DBHelper.safeGetString(rows, 'url') : ''
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  /** Do not apply a delayed response to a new registration of the same URL. */
  static async updateFeedRefreshState(feed: RssFeed, requestedUrl: string): Promise<void> {
    const args: Array<string | number> = [feed.lastSyncTime, feed.etag, feed.lastModified, feed.notModifiedStreak,
      feed.id, requestedUrl]
    if (feed.subscriptionResetAt !== undefined) args.push(feed.subscriptionResetAt)
    await DBHelper.safeExecuteSql(
      'UPDATE rss_feeds SET lastSyncTime=?, etag=?, lastModified=?, notModifiedStreak=? WHERE id=? AND url=?' +
      (feed.subscriptionResetAt === undefined ? '' : DBHelper.RSS_REGISTRATION_FILTER), args)
  }

  private static readonly RSS_REGISTRATION_FILTER: string =
    ' AND coalesce((SELECT resetAt FROM feed_revisions WHERE url=rss_feeds.url),0)=?'

  private static async deleteFeedUnlocked(id: number): Promise<void> {
    await DBHelper.clearExpiredReadClockUnlocked(id)
    await DBHelper.executeSqlUnlocked('DELETE FROM rss_articles WHERE feedId = ?', [id])
    await DBHelper.executeSqlUnlocked('DELETE FROM rss_pending_reads WHERE feedId = ?', [id])
    await DBHelper.executeSqlUnlocked('DELETE FROM rss_rdf_keys WHERE feedId = ?', [id])
    await DBHelper.executeSqlUnlocked('DELETE FROM rss_seen_articles WHERE feedId = ?', [id])
    await DBHelper.executeSqlUnlocked('DELETE FROM read_state_snapshots WHERE feedId = ?', [id])
    await DBHelper.executeSqlUnlocked('DELETE FROM rss_feeds WHERE id = ?', [id])
  }

  static async deleteFeed(id: number, expected?: RssFeed): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      if (expected) await DBHelper.requireFeedUnlocked(id, expected)
      const url: string = await DBHelper.feedUrlUnlocked(id)
      if (!url && !expected) return
      // Older versions permitted duplicate URLs. A removal on another
      // device applies by URL, so publish it only on the last local copy.
      if (url) await DBHelper.retireFeedCopyUnlocked(url, id)
      await DBHelper.deleteFeedUnlocked(id)
    })
    DBHelper.notifyLibraryChangedForSync()
  }

  // There is one writer for the complete form. No network waits, tab changes
  // or sync notifications are allowed between the first write and commit.
  static async saveManagedFeeds(plan: FeedManagementPlan, cancelled?: () => boolean): Promise<number> {
    const added = await DBHelper.runTransaction<number>(async (): Promise<number> => {
      const live = await DBHelper.orderedFeedsUnlocked()
      if (live.length !== plan.expected.length) throw new Error('Feed changed')
      const expected = new Map<number, RssFeed>()
      const remaining = new Set<number>()
      const addresses = new Set<string>()
      for (let i = 0; i < live.length; i++) {
        const row = plan.expected[i]
        const actual = live[i]
        if (actual.id !== row.id || actual.url !== row.url ||
          actual.subscriptionResetAt !== row.subscriptionResetAt) throw new Error('Feed changed')
        expected.set(row.id, row)
        remaining.add(row.id)
        addresses.add(row.url.trim())
      }
      // Omission is never an unsubscribe. Require an explicit removal for
      // every missing ID and an edit for every new temporary ID.
      for (const id of plan.removed) {
        if (!remaining.delete(id)) throw new Error('Invalid feed removal')
      }
      const edited = new Set<number>()
      for (const row of plan.edits) {
        if (!Number.isSafeInteger(row.id) || row.id === 0 || edited.has(row.id) ||
          (row.id > 0 && !remaining.has(row.id))) throw new Error('Invalid feed edit')
        edited.add(row.id)
        if (row.id < 0) remaining.add(row.id)
        if (expected.get(row.id)?.url !== row.url) {
          if (!row.url.trim() || addresses.has(row.url.trim())) throw new Error('Duplicate feed')
          if (!plan.articles.has(row.id)) throw new Error('Missing feed download')
          addresses.add(row.url.trim())
        }
      }
      for (const id of plan.order) {
        if (!remaining.delete(id)) throw new Error('Invalid feed order')
      }
      if (remaining.size) throw new Error('Invalid feed order')
      if (cancelled?.()) throw new Error('RSS edit cancelled')

      const inserted = new Map<number, number>()
      for (const row of plan.edits) {
        const original = expected.get(row.id)
        if (!original) {
          const created = await DBHelper.insertFeedUnlocked(row, plan.articles.get(row.id) ?? [], cancelled)
          if (created <= 0) throw new Error('Duplicate feed')
          inserted.set(row.id, created)
        } else {
          if (!await DBHelper.updateFeedUnlocked(row, original)) throw new Error('Duplicate feed')
          if (original.url !== row.url) {
            // The URL trigger has now cleared the previous registration. Only
            // publish validators once the new articles are safely inserted.
            await DBHelper.insertInitialArticlesUnlocked(row.id, plan.articles.get(row.id) ?? [], cancelled)
            await DBHelper.executeSqlUnlocked(
              'UPDATE rss_feeds SET etag=?,lastModified=?,lastSyncTime=? WHERE id=? AND url=?',
              [row.etag, row.lastModified, row.lastSyncTime, row.id, row.url])
          }
        }
      }
      for (const id of plan.removed) {
        const source = expected.get(id)
        if (!source) throw new Error('Feed changed')
        await DBHelper.requireFeedUnlocked(id, source)
        if (source.url) await DBHelper.retireFeedCopyUnlocked(source.url, id)
        await DBHelper.deleteFeedUnlocked(id)
      }
      const order = plan.order.map((id: number): number => inserted.get(id) ?? id)
      if (order.length !== live.length || order.some((id: number, index: number) => id !== live[index].id)) {
        await DBHelper.executeSqlUnlocked(
          'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey, metadataValue) VALUES (?, ?)',
          [DBHelper.FEED_ORDER_KEY, order.join(',')])
      }
      if (cancelled?.()) throw new Error('RSS edit cancelled')
      const firstNew = plan.order.find((id: number) => id < 0)
      return firstNew === undefined ? 0 : (inserted.get(firstNew) ?? 0)
    })
    if (plan.dataChanged) DBHelper.notifyLibraryChangedForSync()
    return added
  }

  // ---------- articles ----------

  // ---------- rss seen-memory ----------
  //
  // Retention cleanup deletes old article ROWS, but the RSS source still
  // lists those items — a plain refresh would re-insert them as brand-new
  // unread entries. The seen-memory table remembers every identity ever
  // fetched so a cleaned-up article is never resurrected, while genuinely
  // new content still lands as unread.

  /** Identity for the seen-memory: stable guid when present, else fingerprint. */
  private static rssSeenIdentity(guid: string, fingerprint: string): string {
    const g: string = guid.trim()
    return g.length > 0 ? g : fingerprint.trim()
  }

  // Match the link fallback used for live, GUID-less items. Use a prefix
  // outside XML text so this alias cannot mask an ordinary GUID or hash.
  private static rssSeenLink(guid: string, link: string): string {
    return !guid && link ? '\u001flink:' + link : ''
  }

  private static async rememberCachedRssUnlocked(filter: string, args: Array<string | number>,
    registeredAt: number = 0): Promise<void> {
    // The first export can happen after eviction. Save the same digest
    // as a live export, including for previously GUID-less promotions.
    const proofRows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT feedId,id,guid,trim(link) AS url,' + DBHelper.RSS_WITNESS_SQL + ' AS witness,' +
      'trim(link)||char(31)||title||char(31)||author||char(31)||publishDate AS description ' +
      'FROM (SELECT * FROM rss_articles' + filter + ") a WHERE (trim(doi)<>'' OR readDoiKey<>'') " +
      "AND (trim(link)<>'' OR (guid<>'' AND title<>''))", args)
    const ids: number[] = []
    const witnesses: string[] = []
    try {
      while (DBHelper.safeGoToNextRow(proofRows)) {
        const witness: string = DBHelper.safeGetString(proofRows, 'witness')
        const feedId: number = DBHelper.safeGetLong(proofRows, 'feedId')
        const guid: string = DBHelper.safeGetString(proofRows, 'guid')
        if (witness && DBHelper.safeGetString(proofRows, 'url')) {
          ids.push(feedId)
          witnesses.push(DBHelper.rssArchiveKey(witness))
        }
        // A verified relay exports a link-only proof, and a linkless
        // article exports none. Preserve the native match locally without
        // broadening the proofs sent to other devices.
        if (guid) {
          const description: string = DBHelper.safeGetString(proofRows, 'description')
          for (const digest of DBHelper.nativeGuidDigests(guid, description)) {
            ids.push(feedId)
            witnesses.push(DBHelper.RSS_NATIVE_KEY + digest + ':' + DBHelper.safeGetLong(proofRows, 'id'))
          }
        }
      }
    } finally {
      DBHelper.safeClose(proofRows)
    }
    for (let i: number = 0; i < ids.length; i++) {
      await DBHelper.markRssArticleSeenUnlocked(ids[i], witnesses[i])
    }
    // Keep the observation time for subscription resets. A separate
    // retention time protects a newly evicted article even when it
    // arrived more than 180 days ago.
    await DBHelper.executeSqlUnlocked(
      'INSERT OR REPLACE INTO rss_seen_articles (feedId, identityKey, lastSeenAt, retainedAt) ' +
      "WITH cached AS (SELECT id,feedId,nullif(trim(guid),'') AS guid,trim(contentFingerprint) AS fingerprint, " +
      'trim(link) AS link, lower(trim(doi)) AS doi, title,author,publishDate, ' +
      SQL_RSS_OPAQUE + ' AS rawKey,' + rssLiveDoiKeySql('') + ' AS doiKey,' +
      'coalesce(nullif(?,0),dateAdded,0) AS observed FROM rss_articles' + filter + ') ' +
      'SELECT c.feedId,c.identityKey,coalesce(s.lastSeenAt,c.observed),? FROM (' +
      'SELECT feedId,coalesce(guid,fingerprint) AS identityKey,observed FROM cached ' +
      "WHERE guid IS NOT NULL OR fingerprint!='' UNION ALL " +
      'SELECT x.feedId,x.articleKey,c.observed FROM cached c JOIN rss_guid_aliases x ' +
      'ON x.feedId=c.feedId AND x.articleId=c.id UNION ALL ' +
      // The per-GUID row may already describe a later correction.
      // Retain the exact original pair as well, including on v7 upgrades.
      "SELECT c.feedId,char(31)||'rdfpair:'||c.id||char(31)||c.guid||char(31)||c.link,c.observed " +
      "FROM cached c JOIN rss_rdf_keys k ON k.feedId=c.feedId AND k.articleKey=c.guid AND k.articleId=c.id " +
      "WHERE c.doi<>'' AND c.link<>'' AND c.link<>k.link UNION ALL " +
      "SELECT feedId,char(31)||'link:'||link,observed FROM cached WHERE guid IS NULL AND link!='' UNION ALL " +
      "SELECT c.feedId,s.identityKey,c.observed FROM cached c JOIN rss_seen_articles s ON s.feedId=c.feedId " +
      "AND s.identityKey=char(31)||'rssread:'||c.fingerprint||':'||c.link WHERE c.guid IS NULL UNION ALL " +
      "SELECT feedId,char(31)||'rdflink:'||fingerprint||':'||link,observed FROM cached " +
      "WHERE fingerprint!='' AND link!='' UNION ALL " +
      'SELECT feedId,rawKey,observed FROM cached WHERE rawKey IS NOT NULL UNION ALL ' +
      'SELECT feedId,doiKey,observed FROM cached WHERE guid IS NULL AND doiKey IS NOT NULL UNION ALL ' +
      "SELECT feedId,char(31)||'rdfdoi:'||fingerprint||':'||doi,observed FROM cached " +
      "WHERE fingerprint!='' AND doi!='' UNION ALL " +
      "SELECT feedId,char(31)||'rdfpaper:'||doi||char(31)||link,observed FROM cached " +
      "WHERE doi!='' AND link!='' UNION ALL " +
      "SELECT feedId,char(31)||'rdfitem:'||doi||char(31)||title||char(31)||author||char(31)||publishDate,observed " +
      "FROM cached WHERE fingerprint='' AND guid IS NOT NULL AND doi!='') AS c " +
      'LEFT JOIN rss_seen_articles AS s ON s.feedId=c.feedId AND s.identityKey=c.identityKey',
      [registeredAt, ...args, Date.now()])
  }

  static async markRssArticleSeen(feedId: number, identityKey: string): Promise<void> {
    if (!DBHelper.store || feedId <= 0 || identityKey.length === 0) return
    const valueBucket: relationalStore.ValuesBucket = {
      'feedId': feedId,
      'identityKey': identityKey,
      'lastSeenAt': Date.now()
    }
    await DBHelper.safeInsert('rss_seen_articles', valueBucket)
  }

  /** Already-holding-the-queue variant of markRssArticleSeen: writes the
   * seen marker WITHOUT re-entering the serialized write queue. Only valid
   * inside a runSerializedWrite closure (insertArticle /
   * insertArticleIfAbsent); queueing again from there would deadlock the
   * whole write pipeline. REPLACE semantics refresh lastSeenAt on conflict,
   * exactly like the queued version. */
  private static async markRssArticleSeenUnlocked(feedId: number, identityKey: string,
    linkKey: string = ''): Promise<void> {
    if (linkKey) await DBHelper.markRssArticleSeenUnlocked(feedId, linkKey)
    if (!DBHelper.store || feedId <= 0 || identityKey.length === 0) return
    const valueBucket: relationalStore.ValuesBucket = {
      'feedId': feedId,
      'identityKey': identityKey,
      'lastSeenAt': Date.now()
    }
    if (await DBHelper.insertUnlocked('rss_seen_articles', valueBucket, true) < 0) {
      throw new Error('Failed to store RSS article identity')
    }
  }

  static async hasRssSeenArticle(feedId: number, identityKey: string): Promise<boolean> {
    if (!DBHelper.store || feedId <= 0 || identityKey.length === 0) return false
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT 1 FROM rss_seen_articles WHERE feedId = ? AND identityKey = ? LIMIT 1',
      [feedId, identityKey])
    try {
      return DBHelper.safeGoToNextRow(resultSet)
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async insertArticle(article: RssArticle): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    return DBHelper.runTransaction<number>((): Promise<number> =>
      DBHelper.insertArticleUnlocked(article, article.feedId))
  }

  // The DOI evidence exchanged between devices expects a decimal key.
  // Keep collision keys outside the normal signed 32-bit fingerprint range.
  private static distinctRssFingerprint(fp: string, doi: string): string {
    const digest = Sha256Compat.hashSmallStringSync(fp + ':' + doi)
    return (1000000000000000 + parseInt(digest.substring(0, 12), 16)).toString()
  }

  private static async guidFingerprintUnlocked(feedId: number, article: RssArticle, fp: string): Promise<string> {
    const doi = DBHelper.importDoi(article.doi)
    if (!/^10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(doi)) return fp
    const other = DBHelper.distinctRssFingerprint(fp, doi)
    const rows = await DBHelper.safeQuerySql(
      'SELECT guid,doi,contentFingerprint FROM rss_articles WHERE feedId=? AND contentFingerprint IN (?,?) ' +
      'ORDER BY contentFingerprint=? DESC LIMIT 1', [feedId, fp, other, other])
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return fp
      // A previous collision remains identifiable after its sibling expires.
      if (DBHelper.safeGetString(rows, 'contentFingerprint') === other) return other
      const guid = DBHelper.safeGetString(rows, 'guid')
      const owner = DBHelper.importDoi(DBHelper.safeGetString(rows, 'doi'))
      return guid && guid !== article.guid && /^10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(owner) && owner !== doi ? other : fp
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  // A publisher can rotate the GUID of a paper after retention. Only reuse
  // an eviction when the citation, DOI and non-empty article URL all agree.
  private static async seenRotatedGuidUnlocked(article: RssArticle): Promise<boolean> {
    const fp = article.contentFingerprint.trim()
    const link = article.link.trim()
    if (article.guidFromRdf || !article.guid.trim() || !fp || !link) return false
    const doi = DBHelper.importDoi(article.doi)
    if (!/^10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(doi)) return false
    const rows = await DBHelper.safeQuerySql(
      'SELECT k.articleKey FROM rss_rdf_keys k JOIN rss_seen_articles s ' +
      'ON s.feedId=k.feedId AND s.identityKey=k.articleKey WHERE k.feedId=? AND k.doi IN (?,?) AND k.link=? ' +
      'AND k.fingerprint IN (?,?) AND NOT EXISTS (SELECT 1 FROM rss_articles WHERE id=k.articleId) LIMIT 1',
      [article.feedId, doi, article.doi.trim().toLowerCase(), link, fp, DBHelper.distinctRssFingerprint(fp, doi)])
    let original = ''
    try {
      if (DBHelper.safeGoToNextRow(rows)) original = DBHelper.safeGetString(rows, 'articleKey')
    } finally {
      DBHelper.safeClose(rows)
    }
    if (!original) return false
    await DBHelper.markRssArticleSeenUnlocked(article.feedId, original)
    return true
  }

  // An RDF identity can be stronger than a title/author/date hash. If
  // the hash belongs to another paper, store only the new GUID. This
  // keeps both the unique index and pending reads scoped to the right row.
  private static async rdfFingerprintUnlocked(feedId: number, article: RssArticle): Promise<string> {
    const fp: string = article.contentFingerprint.trim()
    if (!fp || !article.guid.trim()) return fp
    if (!article.guidFromRdf) return DBHelper.guidFingerprintUnlocked(feedId, article, fp)
    const link: string = article.link.trim()
    const doi: string = article.doi.trim().toLowerCase()
    const row: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT guid,link,doi,title,author,publishDate FROM rss_articles WHERE feedId=? AND contentFingerprint=? LIMIT 1',
      [feedId, fp])
    try {
      if (DBHelper.safeGoToNextRow(row)) {
        const guid: string = DBHelper.safeGetString(row, 'guid')
        if (guid === article.guid) return fp
        // Publishers sometimes rotate rdf:about (e.g. HTTP to HTTPS).
        // A matching DOI still identifies this paper, unlike a shared
        // issue link or a repeated title on its own.
        const previousDoi: string = DBHelper.safeGetString(row, 'doi').trim().toLowerCase()
        if (doi && previousDoi) return doi === previousDoi ? fp : ''
        const previousLink: string = DBHelper.safeGetString(row, 'link').trim()
        if (guid && (!doi || !link || link !== previousLink ||
          DBHelper.rdfProtocolPeer(article.guid) !== guid)) return ''
        if (previousLink && link && previousLink !== link) return ''
        return DBHelper.safeGetString(row, 'title') === article.title &&
          DBHelper.safeGetString(row, 'author') === article.author &&
          DBHelper.safeGetString(row, 'publishDate') === article.publishDate ? fp : ''
      }
    } finally {
      DBHelper.safeClose(row)
    }
    if (!await DBHelper.hasRssSeenArticle(feedId, fp)) return fp
    // New evictions keep paired evidence. Pre-upgrade libraries have
    // separate fingerprint/link markers, so require both when available.
    if (doi) {
      const byDoi: number = await DBHelper.rdfMarkerMatchUnlocked(feedId, 'rdfdoi', fp, doi)
      if (byDoi !== 0) return byDoi > 0 ? fp : ''
    }
    if (link) {
      const byLink: number = await DBHelper.rdfMarkerMatchUnlocked(feedId, 'rdflink', fp, link)
      if (byLink !== 0) return byLink > 0 ? fp : ''
      if (!await DBHelper.hasRssSeenArticle(feedId, DBHelper.rssSeenLink('', link))) return ''
    }
    return fp
  }

  // 0 means no paired evidence, 1 means a match, -1 means a conflict.
  private static async rdfMarkerMatchUnlocked(feedId: number, kind: string, fp: string, value: string): Promise<number> {
    const prefix: string = '\u001f' + kind + ':' + fp
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT identityKey FROM rss_seen_articles WHERE feedId=? AND identityKey>=? AND identityKey<?',
      [feedId, prefix + ':', prefix + ';'])
    let result: number = 0
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        if (DBHelper.safeGetString(rows, 'identityKey') === prefix + ':' + value) return 1
        result = -1
      }
      return result
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  private static rdfProtocolPeer(guid: string): string {
    if (guid.startsWith('http://')) return 'https://' + guid.substring(7)
    if (guid.startsWith('https://')) return 'http://' + guid.substring(8)
    return ''
  }

  // The caller must confirm the same GUID (or its HTTP predecessor)
  // and a compatible citation before accepting a link scheme upgrade.
  private static rdfBeforeUpgrade(guid: string, link: string): string {
    return guid && link.startsWith('https://') ? DBHelper.rdfProtocolPeer(link) : ''
  }

  // A GUID can carry several corrections before changing. Keep the
  // observed descriptions for that specific owner under normal seen
  // retention, without treating them as article keys on another device.
  private static rdfRevision(article: RssArticle): string {
    return '\u001f' + article.title + '\u001f' + article.author + '\u001f' + article.publishDate
  }

  private static rdfCitationHash(raw: string): string {
    const input: string = raw.substring(1).split('\u001f').join('|')
    let hash: number = 0
    for (let i: number = 0; i < input.length; i++) {
      hash = ((hash << 5) - hash + input.charCodeAt(i)) | 0
    }
    return hash.toString()
  }

  // DOI-less eviction retains the full citation. Only use its normal
  // numeric DOI alias when the same fingerprint was actually observed
  // with this URL and DOI. Never promote a suppressed/colliding hash.
  private static async recoverRetiredDoiFingerprintsUnlocked(feedId: number = 0, owner: number = 0): Promise<void> {
    const scoped: boolean = owner > 0
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT DISTINCT feedId,articleId,fingerprint FROM rss_rdf_keys k WHERE ' +
      (scoped ? 'feedId=? AND articleId=? AND ' : '') +
      "doi<>'' AND link<>'' AND substr(fingerprint,1,1)=char(31) AND " +
      'NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=k.articleId)', scoped ? [feedId, owner] : [])
    const feeds: number[] = []
    const ids: number[] = []
    const citations: string[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        feeds.push(DBHelper.safeGetLong(rows, 'feedId'))
        ids.push(DBHelper.safeGetLong(rows, 'articleId'))
        citations.push(DBHelper.safeGetString(rows, 'fingerprint'))
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    for (let i: number = 0; i < ids.length; i++) {
      const fp: string = DBHelper.rdfCitationHash(citations[i])
      const where: string = " WHERE feedId=? AND articleId=? AND fingerprint=? AND doi<>'' AND " +
        'EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=rss_rdf_keys.feedId AND ' +
        "s.identityKey=char(31)||'rdflink:'||?||':'||rss_rdf_keys.link AND s.retainedAt>0) AND " +
        'EXISTS (SELECT 1 FROM rss_seen_articles d WHERE d.feedId=rss_rdf_keys.feedId AND ' +
        "d.identityKey=char(31)||'rdfdoi:'||?||':'||rss_rdf_keys.doi)"
      const args: Array<string | number> = [feeds[i], ids[i], citations[i], fp, fp]
      await DBHelper.executeSqlUnlocked(
        'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
        "SELECT feedId,char(31)||'rdfrev:'||articleId||fingerprint,? FROM rss_rdf_keys" + where, [Date.now(), ...args])
      await DBHelper.executeSqlUnlocked('UPDATE rss_rdf_keys SET fingerprint=?' + where, [fp, ...args])
    }
    if (scoped && ids.length === 0) return
    // v16 retained the original citation under rdfrev after replacing
    // the raw fingerprint. Only rebuild a link witness if the entry was
    // seen without a GUID and the retained description matches its hash.
    const saved: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT k.feedId,k.link,k.fingerprint,' + rssDoiReadKeySql('k.', 'fingerprint') + ' AS alias,' +
      "substr(r.identityKey,length(char(31)||'rdfrev:'||k.articleId)+1) AS citation FROM rss_rdf_keys k " +
      "JOIN rss_seen_articles r ON r.feedId=k.feedId AND r.identityKey>=char(31)||'rdfrev:'||k.articleId||char(31) " +
      "AND r.identityKey<char(31)||'rdfrev:'||k.articleId||char(32) WHERE " +
      (scoped ? 'k.feedId=? AND k.articleId=? AND ' : '') +
      "k.doi<>'' AND k.link<>'' AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=k.articleId) " +
      'AND EXISTS (SELECT 1 FROM rss_seen_articles m WHERE m.feedId=k.feedId ' +
      "AND m.identityKey=char(31)||'rdflink:'||k.fingerprint||':'||k.link AND m.retainedAt>0) " +
      'AND EXISTS (SELECT 1 FROM rss_seen_articles f JOIN rss_seen_articles l ON l.feedId=f.feedId ' +
      "AND l.identityKey=char(31)||'link:'||k.link WHERE f.feedId=k.feedId AND f.identityKey=k.fingerprint)",
      scoped ? [feedId, owner] : [])
    const proofs: string[] = []
    feeds.length = 0
    try {
      while (DBHelper.safeGoToNextRow(saved)) {
        const alias: string = DBHelper.safeGetString(saved, 'alias')
        const raw: string = DBHelper.safeGetString(saved, 'citation')
        if (!alias || DBHelper.rdfCitationHash(raw) !== DBHelper.safeGetString(saved, 'fingerprint')) continue
        feeds.push(DBHelper.safeGetLong(saved, 'feedId'))
        proofs.push(DBHelper.rssArchiveKey('\u001frssurl:' + alias + '\u001f' + DBHelper.safeGetString(saved, 'link') + raw))
      }
    } finally {
      DBHelper.safeClose(saved)
    }
    for (let i: number = 0; i < proofs.length; i++) await DBHelper.markRssArticleSeenUnlocked(feeds[i], proofs[i])
  }

  // Legacy evictions stored RssParser.generateFingerprint instead of
  // the source fields. Only use these variants with both GUID and URL.
  private static rdfPartialCitations(article: RssArticle): string[] {
    const title: string = '\u001f' + article.title + '\u001f'
    const partial: string[] = [title + '\u001f' + article.publishDate, title + article.author + '\u001f', title + '\u001f']
    const hashes: string[] = partial.map((raw: string): string => DBHelper.rdfCitationHash(raw))
    return [...partial, ...hashes]
  }

  // A corrected title may already occupy the per-GUID row on eviction.
  // A confirmed earlier citation is also valid for this exact owner.
  private static readonly RDF_RETIRED_CITATION: string =
    "((k.fingerprint<>'' AND k.fingerprint IN (?,?,?,?,?,?,?,?)) OR (k.doi<>'' AND EXISTS (" +
    'SELECT 1 FROM rss_seen_articles s WHERE s.feedId=k.feedId AND s.identityKey IN (' +
    "char(31)||'rdfitem:'||k.doi||?,char(31)||'rdfitem:'||k.doi||?," +
    "char(31)||'rdfitem:'||k.doi||?,char(31)||'rdfitem:'||k.doi||?," +
    "char(31)||'rdfrev:'||k.articleId||?,char(31)||'rdfrev:'||k.articleId||?," +
    "char(31)||'rdfrev:'||k.articleId||?,char(31)||'rdfrev:'||k.articleId||?," +
    "char(31)||'rdfdoi:'||?||':'||k.doi,char(31)||'rdfdoi:'||?||':'||k.doi," +
    "char(31)||'rdfdoi:'||?||':'||k.doi,char(31)||'rdfdoi:'||?||':'||k.doi)))) "

  private static retiredCitationArgs(article: RssArticle): string[] {
    const raw: string = DBHelper.rdfRevision(article)
    const partial: string[] = DBHelper.rdfPartialCitations(article)
    const descriptions: string[] = [raw, ...partial.slice(0, 3)]
    return [article.contentFingerprint.trim(), raw, ...partial, ...descriptions, ...descriptions,
      article.contentFingerprint.trim(), ...partial.slice(3)]
  }

  // A correction can replace both the link and the citation in the
  // per-GUID row. Only accept URLs witnessed for this exact GUID/owner.
  private static readonly RDF_RETIRED_LINK: string =
    "((k.link<>'' AND k.link IN (?,?)) OR EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=k.feedId " +
    "AND s.identityKey IN (char(31)||'rdfpair:'||k.articleId||char(31)||k.articleKey||char(31)||?," +
    "char(31)||'rdfpair:'||k.articleId||char(31)||k.articleKey||char(31)||?))) "

  // Publishers may switch schemes one refresh before supplying the DOI.
  // Defer this duplicate without assigning the new key or transferring
  // pending reads until a DOI confirms the identity.
  private static async stagedRdfUpgrade(feedId: number, article: RssArticle): Promise<number> {
    const guid: string = article.guid.trim()
    const link: string = article.link.trim()
    if (!article.guidFromRdf || article.doi.trim() || !guid.startsWith('https://') ||
      !link || !article.title.trim()) return 0
    const peer: string = DBHelper.rdfProtocolPeer(guid)
    const before: string = DBHelper.rdfBeforeUpgrade(guid, link)
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT id FROM rss_articles WHERE feedId=? AND guid=? AND trim(link)<>'' AND trim(link) IN (?,?) " +
      "AND title=? AND (author='' OR author=?) AND (publishDate='' OR publishDate=?) UNION ALL " +
      // The visible row keeps the original title and URL. Its per-GUID
      // revision may be the one whose scheme is changing.
      'SELECT CASE WHEN a.id IS NULL THEN -k.articleId ELSE k.articleId END FROM rss_rdf_keys k ' +
      'LEFT JOIN rss_articles a ON a.id=k.articleId WHERE k.feedId=? AND k.articleKey=? AND ' +
      DBHelper.RDF_RETIRED_LINK + 'AND ' + DBHelper.RDF_RETIRED_CITATION +
      "AND (a.id IS NULL OR (a.feedId=k.feedId AND k.doi<>'' AND k.doi=lower(trim(a.doi)))) LIMIT 1",
      [feedId, peer, link, before, article.title, article.author, article.publishDate, feedId, peer, link, before,
        link, before, ...DBHelper.retiredCitationArgs(article)])
    let owner: number = 0
    try {
      if (DBHelper.safeGoToNextRow(rows)) owner = DBHelper.safeGetLongByIndex(rows, 0)
    } finally {
      DBHelper.safeClose(rows)
    }
    // Keep the corroborated predecessor alive while the publisher serves
    // the staged HTTPS entry. Do not claim the incoming GUID before DOI.
    if (owner !== 0) {
      await DBHelper.markRssArticleSeenUnlocked(feedId, peer,
        '\u001frdfrev:' + Math.abs(owner) + DBHelper.rdfRevision(article))
      // The per-GUID row can describe a later correction. Refresh only
      // previously observed pairs while this older URL remains active.
      const pair: string = '\u001frdfpair:' + Math.abs(owner) + '\u001f' + peer + '\u001f'
      await DBHelper.executeSqlUnlocked(
        'UPDATE rss_seen_articles SET lastSeenAt=? WHERE feedId=? AND identityKey IN (?,?)',
        [Date.now(), feedId, pair + link, pair + before])
    }
    return owner < 0 ? -1 : owner
  }

  // v6 could insert the HTTPS placeholder while the DOI was missing.
  // Only release an untouched cache duplicate when its DOI now confirms
  // a compatible older HTTP owner. The normal duplicate/retention path
  // then keeps the original row, aliases and read clock in this transaction.
  private static async releaseRdfPlaceholderUnlocked(article: RssArticle): Promise<void> {
    const guid: string = article.guid.trim()
    const link: string = article.link.trim()
    const doi: string = article.doi.trim().toLowerCase()
    if (!article.guidFromRdf || !doi || !guid.startsWith('https://') || !link || !article.title.trim()) return
    const feedId: number = article.feedId
    const peer: string = DBHelper.rdfProtocolPeer(guid)
    const before: string = DBHelper.rdfBeforeUpgrade(guid, link)
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT id FROM rss_articles a WHERE feedId=? AND guid=? AND doi='' AND isRead=0 AND readModifiedAt=0 " +
      "AND title=? AND trim(link)=? AND (author='' OR author=?) AND (publishDate='' OR publishDate=?) " +
      'AND NOT EXISTS (SELECT 1 FROM rss_guid_aliases x WHERE x.articleId=a.id) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_rdf_keys k WHERE k.feedId=a.feedId AND k.articleKey=a.guid) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_deferred_reads d WHERE d.feedId=a.feedId ' +
      'AND d.articleKey IN (a.guid,a.contentFingerprint)) LIMIT 1',
      [feedId, guid, article.title, link, article.author, article.publishDate])
    let placeholder: number = 0
    try {
      if (DBHelper.safeGoToNextRow(rows)) placeholder = DBHelper.safeGetLongByIndex(rows, 0)
    } finally {
      DBHelper.safeClose(rows)
    }
    if (placeholder <= 0) return
    const retired: number = await DBHelper.retiredRdfOwner(article)
    if (retired < 0) return
    await DBHelper.executeSqlUnlocked(
      'DELETE FROM rss_articles WHERE id=? AND (EXISTS (SELECT 1 FROM rss_articles a ' +
      "WHERE a.feedId=? AND a.guid=? AND a.id<? AND lower(trim(a.doi)) IN ('',?) AND trim(a.link)<>'' " +
      "AND trim(a.link) IN (?,?) AND a.title=? AND (a.author='' OR a.author=?) " +
      "AND (a.publishDate='' OR a.publishDate=?)) OR EXISTS (SELECT 1 FROM rss_rdf_keys k " +
      "WHERE k.feedId=? AND k.articleKey=? AND (k.articleId=? OR (k.doi=? AND EXISTS (" +
      'SELECT 1 FROM rss_articles a WHERE a.id=k.articleId AND a.feedId=k.feedId AND lower(trim(a.doi))=k.doi))) ' +
      'AND k.articleId<? AND ' +
      DBHelper.RDF_RETIRED_LINK + 'AND ' + DBHelper.RDF_RETIRED_CITATION + '))',
      [placeholder, feedId, peer, placeholder, doi, link, before, article.title, article.author, article.publishDate,
        feedId, peer, retired, doi, placeholder, link, before, link, before, ...DBHelper.retiredCitationArgs(article)])
  }

  // The pending table uses wire keys, but a choice belongs to the paper.
  // Resolve all its retired GUIDs together, including late arrivals from
  // old peers. Equal clocks follow normal import ordering (unread wins).
  private static async reconcileRetiredKeysUnlocked(feedId: number, owner: number = 0): Promise<void> {
    const subset: string = owner === 0 ? '' : 'AND articleId=? '
    const args: number[] = [feedId]
    if (owner > 0) args.push(owner)
    await DBHelper.executeSqlUnlocked(
      'WITH keys AS (SELECT articleKey,articleId FROM rss_rdf_keys k WHERE feedId=? ' + subset +
      "AND articleKey NOT LIKE char(31)||'rdfprivate:%' " +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=k.articleId)), ' +
      'choices AS (SELECT k.articleId,p.isRead,p.readModifiedAt,ROW_NUMBER() OVER ' +
      '(PARTITION BY k.articleId ORDER BY p.readModifiedAt DESC,p.isRead) AS priority FROM keys k ' +
      'JOIN rss_pending_reads p ON p.articleKey=k.articleKey AND p.feedId=?) ' +
      'INSERT OR REPLACE INTO rss_pending_reads(feedId,articleKey,isRead,readModifiedAt) ' +
      'SELECT ?,k.articleKey,c.isRead,c.readModifiedAt FROM keys k JOIN choices c ON k.articleId=c.articleId ' +
      'AND c.priority=1 LEFT JOIN rss_pending_reads p ON p.feedId=? AND p.articleKey=k.articleKey ' +
      'WHERE p.articleKey IS NULL OR p.isRead<>c.isRead OR p.readModifiedAt<>c.readModifiedAt',
      [...args, feedId, feedId, feedId])
  }

  // An old GUID alone cannot vouch for a different DOI. Return -1 for
  // conflicting evidence, 0 for no association, or one retired paper id.
  private static async retiredRdfOwner(article: RssArticle): Promise<number> {
    const guid: string = article.guid.trim()
    const doi: string = article.doi.trim().toLowerCase()
    const fp: string = article.contentFingerprint.trim()
    const link: string = article.link.trim()
    // Older builds stored a hash. New evictions keep the full input
    // for DOI-less entries so absent author/date can be filled safely.
    const raw: string = DBHelper.rdfRevision(article)
    const before: string = DBHelper.rdfBeforeUpgrade(guid, link)
    const partial: string[] = DBHelper.rdfPartialCitations(article)
    // Older corrections also have paired seen markers. Resolve them
    // to a read clock only if the DOI has a unique retired owner.
    const result: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT articleId,doi,(doi IS NULL) AS ambiguousOwner FROM (' +
      "SELECT articleId,CASE WHEN doi='' AND (fingerprint='' OR (fingerprint NOT IN (?,?) AND NOT " +
      "(link<>'' AND link IN (?,?) AND ?<>'' AND fingerprint IN (?,?,?,?,?,?))) OR " +
      "(link<>'' AND ?<>'' AND link NOT IN (?,?))) THEN NULL ELSE doi END AS doi FROM rss_rdf_keys " +
      'WHERE feedId=? AND articleKey=? UNION ' +
      "SELECT articleId,doi FROM rss_rdf_keys r WHERE feedId=? AND doi=? AND ((fingerprint<>'' AND fingerprint IN (?,?)) " +
      "OR EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=r.feedId AND s.identityKey IN " +
      "(char(31)||'rdfrev:'||r.articleId||?,char(31)||'rdfurl:'||r.articleId||char(31)||?)) " +
      "OR (link<>'' AND link=?) OR EXISTS (SELECT 1 FROM rss_seen_articles WHERE feedId=? " +
      "AND identityKey IN (?,?,?))) UNION SELECT articleId,doi FROM rss_rdf_keys k WHERE feedId=? AND " +
      "doi IN ('',?) AND articleKey=? AND " + DBHelper.RDF_RETIRED_CITATION +
      'AND ' + DBHelper.RDF_RETIRED_LINK + ') k ' +
      'WHERE NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=k.articleId) LIMIT 2',
      [fp, raw, link, before, article.title.trim(), ...partial, link, link, before, article.feedId, guid,
        article.feedId, doi, fp, raw, raw, link, link, article.feedId,
        '\u001frdfdoi:' + fp + ':' + doi, '\u001frdfpaper:' + doi + '\u001f' + link, '\u001frdfitem:' + doi + raw,
        article.feedId, doi, DBHelper.rdfProtocolPeer(guid), ...DBHelper.retiredCitationArgs(article),
        link, guid.startsWith('https://') ? before : '', link, guid.startsWith('https://') ? before : ''])
    try {
      if (!DBHelper.safeGoToNextRow(result)) return 0
      const owner: number = DBHelper.safeGetLong(result, 'articleId')
      if (DBHelper.safeGetLong(result, 'ambiguousOwner') !== 0) return -1
      const previous: string = DBHelper.safeGetString(result, 'doi')
      if ((previous && previous !== doi) || DBHelper.safeGoToNextRow(result)) return -1
      return owner
    } finally {
      DBHelper.safeClose(result)
    }
  }

  // A correction may temporarily lack a DOI. Keep only the description
  // against the established owner of this exact GUID and URL. It is not
  // a new identity and can only be used when the same DOI returns.
  private static async rememberRdfDescriptionUnlocked(feedId: number, article: RssArticle): Promise<void> {
    const link: string = article.link.trim()
    const guid: string = article.guid.trim()
    if (!link || !guid || !article.title.trim()) return
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id FROM rss_articles WHERE feedId=? AND guid=? AND trim(link)=? AND trim(doi)<>\'\' ' +
      'AND (title<>? OR author<>? OR publishDate<>?) UNION ' +
      // The cache keeps its original URL when a publisher rotates the
      // GUID. Accept that exact original pair through the live alias,
      // unless we have a different recorded URL for this specific key.
      'SELECT a.id FROM rss_guid_aliases x JOIN rss_articles a ON a.id=x.articleId AND a.feedId=x.feedId ' +
      "WHERE x.feedId=? AND x.articleKey=? AND trim(a.link)=? AND trim(a.doi)<>'' AND NOT EXISTS (" +
      'SELECT 1 FROM rss_rdf_keys k WHERE k.feedId=x.feedId AND k.articleKey=x.articleKey) UNION ' +
      "SELECT articleId FROM rss_rdf_keys k WHERE feedId=? AND articleKey=? AND doi<>'' AND " +
      '(link=? OR EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=k.feedId AND ' +
      "s.identityKey=char(31)||'rdfpair:'||k.articleId||char(31)||k.articleKey||char(31)||?)) LIMIT 2",
      [feedId, guid, link, article.title, article.author, article.publishDate, feedId, guid, link, feedId, guid, link, link])
    let id: number = 0
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return
      id = DBHelper.safeGetLongByIndex(rows, 0)
      if (DBHelper.safeGoToNextRow(rows)) return
    } finally {
      DBHelper.safeClose(rows)
    }
    await DBHelper.markRssArticleSeenUnlocked(feedId, '\u001frdfrev:' + id + DBHelper.rdfRevision(article))
  }

  // An incoming read can predate the publisher's first DOI. If the
  // publisher supplies another DOI, preserve the original choice only
  // under its verified key, and let the normal trigger apply the new one.
  private static async fillRetiredRssDoiUnlocked(feedId: number, id: number, doi: string): Promise<void> {
    const aliases: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT articleKey,readDoiKey FROM rss_rdf_keys WHERE feedId=? AND articleId=? AND doi='' AND readDoiKey<>''",
      [feedId, id])
    const old: Map<string, string> = new Map<string, string>()
    try {
      while (DBHelper.safeGoToNextRow(aliases)) {
        const key: string = DBHelper.safeGetString(aliases, 'readDoiKey')
        const split: number = key.indexOf(':', DBHelper.RSS_DOI_KEY.length)
        if (split > DBHelper.RSS_DOI_KEY.length && key.substring(split + 1) !== DBHelper.importDoi(doi)) {
          old.set(DBHelper.safeGetString(aliases, 'articleKey'), key)
        }
      }
    } finally {
      DBHelper.safeClose(aliases)
    }
    // A publisher may fill the DOI only after eviction. Detach the
    // previous read before publishing a conflicting DOI for this GUID.
    for (const guid of Array.from(old.keys())) {
      const key: string = old.get(guid) ?? ''
      await DBHelper.rekeyRssReadsUnlocked(feedId, guid, key)
      await DBHelper.markRssArticleSeenUnlocked(feedId, key)
    }
    await DBHelper.executeSqlUnlocked(
      "UPDATE rss_rdf_keys SET doi=?,readDoiKey='' WHERE feedId=? AND articleId=? AND doi=''", [doi, feedId, id])
  }

  private static async fillRssDoiUnlocked(feedId: number, id: number, doi: string, exact?: RssArticle): Promise<void> {
    const where: string = " WHERE id=? AND feedId=? AND trim(coalesce(doi,''))=''" +
      (exact ? " AND guid='' AND trim(link)=? AND contentFingerprint=? AND title=? AND author=? AND publishDate=?" : '')
    const args: Array<string | number> = [id, feedId]
    if (exact) args.push(exact.link.trim(), exact.contentFingerprint.trim(), exact.title, exact.author, exact.publishDate)
    const conflict: string = "readDoiKey<>'' AND readDoiKey<>char(31)||'rssdoi:'||contentFingerprint||':'||?"
    const canonical: string = DBHelper.importDoi(doi)
    await DBHelper.executeSqlUnlocked(
      'INSERT OR REPLACE INTO rss_pending_reads(feedId,articleKey,isRead,readModifiedAt) ' +
      'SELECT feedId,readDoiKey,isRead,readModifiedAt FROM rss_articles' + where + ' AND ' + conflict +
      ' AND (isRead=1 OR readModifiedAt>0) AND NOT EXISTS (SELECT 1 FROM rss_pending_reads p ' +
      'WHERE p.feedId=rss_articles.feedId AND p.articleKey=rss_articles.readDoiKey AND ' +
      '(p.readModifiedAt>rss_articles.readModifiedAt OR (p.readModifiedAt=rss_articles.readModifiedAt ' +
      'AND p.isRead<=rss_articles.isRead)))', [...args, canonical])
    await DBHelper.executeSqlUnlocked(
      'UPDATE rss_articles SET doi=?,guid=guid,isRead=CASE WHEN ' + conflict + ' THEN 0 ELSE isRead END,' +
      "readModifiedAt=CASE WHEN " + conflict + " THEN 0 ELSE readModifiedAt END,readDoiKey=''" + where,
      [doi, canonical, canonical, ...args])
  }

  private static async promoteRdfGuidUnlocked(feedId: number, article: RssArticle, row: relationalStore.ResultSet): Promise<void> {
    // A GUID-less refresh or rdf:about may replace a native GUID at
    // exactly the same time as the publisher first supplies a DOI.
    const id: number = DBHelper.safeGetLongByIndex(row, 0)
    if (article.doi.trim() && article.link.trim() && article.contentFingerprint.trim()) {
      await DBHelper.restoreMatchedRssReadUnlocked(feedId, article.contentFingerprint.trim(), article, id)
    }
    if (!article.guid.trim() && article.link.trim() && article.contentFingerprint.trim()) {
      // The GUID-less duplicate lookup matches either a link or a hash.
      // Require both and the full citation before filling in a late DOI.
      // The promotion trigger applies an earlier DOI read by clock order.
      const late: string = DBHelper.importDoi(article.doi)
      if (/^10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(late)) {
        await DBHelper.fillRssDoiUnlocked(feedId, id, late, article)
        // Keep the witness after eviction, when the URL is no longer
        // available to the export query.
        await DBHelper.executeSqlUnlocked(
          'INSERT OR REPLACE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
          "SELECT feedId,?||contentFingerprint||':'||doi,? FROM rss_articles WHERE id=? AND feedId=? AND guid='' " +
          "AND doi=? AND trim(link)=? AND contentFingerprint=? AND substr(contentFingerprint,1,1)<>char(31) " +
          'AND title=? AND author=? AND publishDate=?',
          [DBHelper.RSS_PROOF_KEY + Sha256Compat.hashSmallStringSync(article.link.trim() + DBHelper.rdfRevision(article)) + ':',
            Date.now(), id, feedId, late, article.link.trim(), article.contentFingerprint.trim(),
            article.title, article.author, article.publishDate])
      }
      return
    }
    if (!article.guidFromRdf || !article.guid) return
    const doi: string = article.doi.trim().toLowerCase()
    const guid: string = article.guid.trim()
    if (!doi) await DBHelper.rememberRdfDescriptionUnlocked(feedId, article)
    const sameGuid: boolean = !!doi && DBHelper.safeGetString(row, 'guid') === guid
    const previous: string = doi ? DBHelper.safeGetString(row, 'doi').trim().toLowerCase() : ''
    if (previous && previous !== doi) return
    const changed: boolean = !!doi && (DBHelper.safeGetString(row, 'title') !== article.title ||
      DBHelper.safeGetString(row, 'author') !== article.author ||
      DBHelper.safeGetString(row, 'publishDate') !== article.publishDate)
    const priorLink: string = doi ? DBHelper.safeGetString(row, 'link').trim() : ''
    const link: string = article.link.trim()
    if (doi && !previous && sameGuid) {
      const linked: boolean = !!priorLink && (priorLink === link || priorLink === DBHelper.rdfBeforeUpgrade(guid, link))
      if (link && priorLink && !linked) return
      if (changed) {
        const author: string = DBHelper.safeGetString(row, 'author')
        const date: string = DBHelper.safeGetString(row, 'publishDate')
        if (!linked || !article.title.trim() || article.title !== DBHelper.safeGetString(row, 'title') ||
          (author && author !== article.author) || (date && date !== article.publishDate)) return
      }
    }
    if (doi && !sameGuid) {
      // A stale publisher entry may reuse another article's old GUID.
      // The duplicate query checked live aliases. Also protect evicted keys.
      const conflict: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT 1 FROM rss_rdf_keys WHERE feedId=? AND articleKey=? AND articleId<>?', [feedId, guid, id])
      try {
        if (DBHelper.safeGoToNextRow(conflict)) return
      } finally {
        DBHelper.safeClose(conflict)
      }
    }
    // The match was resolved by ID, including when another paper already
    // owns this fingerprint. Do not lose a DOI supplied after first import.
    if (doi && !DBHelper.safeGetString(row, 'doi').trim()) {
      await DBHelper.fillRssDoiUnlocked(feedId, id, doi)
    }
    // Keep corroborated corrections even if the cached article still
    // carries the original title and link. Never steal another row's hash.
    // A replay of the cached wording adds no new evidence. Overwriting
    // the correction here would lose it before the publisher changes URL.
    if (doi && (!sameGuid || priorLink !== link) && priorLink) {
      // Remember the original pair before rotating to another GUID.
      // An intermediate GUID may belong to a different documented URL.
      const priorGuid: string = DBHelper.safeGetString(row, 'guid')
      if (priorGuid) await DBHelper.executeSqlUnlocked(
        'INSERT OR REPLACE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
        'SELECT ?,?,? WHERE NOT EXISTS (SELECT 1 FROM rss_rdf_keys WHERE feedId=? AND articleKey=? AND link<>?)',
        [feedId, '\u001frdfpair:' + id + '\u001f' + priorGuid + '\u001f' + priorLink, Date.now(),
          feedId, priorGuid, priorLink])
    }
    if (doi && (changed || priorLink !== link)) {
      if (link) await DBHelper.markRssArticleSeenUnlocked(feedId, '\u001frdfpair:' + id + '\u001f' + guid + '\u001f' + link)
      await DBHelper.markRssArticleSeenUnlocked(feedId, '\u001frdfrev:' + id + DBHelper.rdfRevision(article),
        link ? '\u001frdfurl:' + id + '\u001f' + link : '')
      await DBHelper.executeSqlUnlocked(
        'INSERT OR REPLACE INTO rss_rdf_keys(feedId,articleKey,articleId,doi,fingerprint,link) VALUES(?,?,?,?,?,?)',
        [feedId, guid, id, doi, article.contentFingerprint.trim(), article.link.trim()])
    }
    if (sameGuid) return
    // Rotate only with corroborating DOI evidence. The UPDATE trigger
    // applies any pending choice already received under the new key.
    const match: string = " WHERE id=? AND feedId=? AND coalesce(guid,'')<>? AND " +
      "(coalesce(guid,'')='' OR (?<>'' AND lower(trim(doi))=?))"
    const args: Array<string | number> = [id, feedId, guid, doi, doi]
    if (doi) {
      await DBHelper.executeSqlUnlocked(
        'INSERT OR REPLACE INTO rss_guid_aliases(feedId,articleKey,articleId) ' +
        "SELECT feedId,guid,id FROM rss_articles" + match + " AND coalesce(guid,'')<>''", args)
      await DBHelper.executeSqlUnlocked(
        'DELETE FROM rss_guid_aliases WHERE feedId=? AND articleKey=?', [feedId, guid])
    }
    // Preserve the choice even if the old row only had a paired link or
    // fingerprint. After promotion it will be restored under its GUID.
    await DBHelper.executeSqlUnlocked(
      'UPDATE OR REPLACE rss_deferred_reads SET articleKey=? WHERE feedId=? AND articleKey IN (' +
      'SELECT ' + DBHelper.RSS_READ_KEY_SQL + ' FROM rss_articles' + match +
      " UNION ALL SELECT contentFingerprint FROM rss_articles" + match + " AND guid='')", [guid, feedId, ...args, ...args])
    await DBHelper.executeSqlUnlocked(
      'UPDATE rss_articles SET guid=?' + match, [guid, ...args])
  }

  // An old GUID can outlive its seen marker. Reserve every live alias,
  // including when a later publisher entry doesn't provide a DOI.
  private static readonly GUID_DUPLICATE_SQL: string =
    'SELECT id FROM rss_articles WHERE feedId=? AND guid=? UNION ALL ' +
    'SELECT articleId FROM rss_guid_aliases WHERE feedId=? AND articleKey=? UNION ALL ' +
    "SELECT id FROM rss_articles WHERE feedId=? AND contentFingerprint=? AND contentFingerprint!=''"

  // When several papers share a fingerprint only the first can keep it.
  // Check the full input of the hash plus DOI for the remaining rows.
  private static readonly RDF_DUPLICATE_SQL: string =
    'SELECT id,guid,doi,title,author,publishDate,link FROM rss_articles WHERE id=(' +
    DBHelper.GUID_DUPLICATE_SQL + ' UNION ALL ' +
    "SELECT id FROM rss_articles WHERE feedId=? AND lower(trim(doi))=? AND " +
    "((trim(link)<>'' AND trim(link)=?) OR (contentFingerprint='' AND title=? AND author=? AND publishDate=?) OR " +
    'EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=rss_articles.feedId AND ' +
    "s.identityKey=char(31)||'rdfrev:'||rss_articles.id||?)) " +
    'UNION ALL SELECT a.id FROM rss_rdf_keys k ' +
    'JOIN rss_articles a ON a.id=k.articleId AND a.feedId=k.feedId ' +
    "WHERE k.feedId=? AND k.doi=? AND ((k.fingerprint<>'' AND k.fingerprint=?) OR (k.link<>'' AND k.link=?) " +
    "OR EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=k.feedId AND s.identityKey IN " +
    "(char(31)||'rdfrev:'||k.articleId||?,char(31)||'rdfurl:'||k.articleId||char(31)||?))) " +
    "UNION ALL SELECT id FROM rss_articles WHERE feedId=? AND guid=? AND guid<>'' " +
    "AND lower(trim(doi)) IN ('',?) AND trim(link)<>'' AND trim(link) IN (?,?) AND title=? AND (author='' OR author=?) " +
    "AND (publishDate='' OR publishDate=?) UNION ALL SELECT a.id FROM rss_rdf_keys k " +
    'JOIN rss_articles a ON a.id=k.articleId AND a.feedId=k.feedId AND lower(trim(a.doi))=k.doi ' +
    "WHERE k.feedId=? AND k.articleKey=? AND k.doi=? AND k.articleKey<>'' AND " +
    DBHelper.RDF_RETIRED_LINK + 'AND ' + DBHelper.RDF_RETIRED_CITATION + 'LIMIT 1)'

  private static rdfDuplicateArgs(feedId: number, article: RssArticle, fingerprint: string): Array<relationalStore.ValueType> {
    const guid: string = article.guid.trim()
    const doi: string = article.doi.trim().toLowerCase()
    const link: string = article.link.trim()
    const before: string = guid.startsWith('https://') ? DBHelper.rdfBeforeUpgrade(guid, link) : ''
    return [feedId, guid, feedId, guid, feedId, fingerprint, feedId, doi, link, article.title, article.author,
      article.publishDate, DBHelper.rdfRevision(article), feedId, doi, article.contentFingerprint.trim(), link,
      DBHelper.rdfRevision(article), link, feedId,
      DBHelper.rdfProtocolPeer(guid), doi, link, before, article.title, article.author, article.publishDate,
      feedId, guid.startsWith('https://') ? DBHelper.rdfProtocolPeer(guid) : '', doi, link, before, link, before,
      ...DBHelper.retiredCitationArgs(article)]
  }

  private static async insertArticleUnlocked(article: RssArticle, feedId: number): Promise<number> {
    const valueBucket: relationalStore.ValuesBucket = {
      'feedId': feedId,
      'title': article.title,
      'author': article.author,
      'publishDate': article.publishDate,
      'publication': article.publication,
      'summary': article.summary,
      'doi': article.doi,
      'keywords': article.keywords,
      'link': article.link,
      'pdfLink': article.pdfLink,
      'guid': article.guid,
      'contentFingerprint': article.contentFingerprint,
      'isRead': article.isRead ? 1 : 0,
      'dateAdded': Date.now()
    }
    const guid: string = article.guid.trim()
    const fingerprint: string = await DBHelper.rdfFingerprintUnlocked(feedId, article)
    valueBucket['contentFingerprint'] = fingerprint
    const link: string = article.link.trim()
    let duplicateSql: string = ''
    let duplicateArgs: Array<relationalStore.ValueType> = []
    if (article.guidFromRdf && guid && article.doi.trim()) {
      duplicateSql = DBHelper.RDF_DUPLICATE_SQL
      duplicateArgs = DBHelper.rdfDuplicateArgs(feedId, article, fingerprint)
    } else if (guid.length > 0) {
      duplicateSql = DBHelper.GUID_DUPLICATE_SQL + ' LIMIT 1'
      duplicateArgs = [feedId, guid, feedId, guid, feedId, fingerprint]
    } else if (link.length > 0 && fingerprint.length > 0) {
      // Guid-less feed: the item URL is a far more stable identity than the
      // title hash (Zotero falls back to link for the same reason). The
      // fingerprint stays in the OR-chain so pre-existing rows still match.
      duplicateSql = 'SELECT id FROM rss_articles WHERE feedId = ? AND (link = ? OR contentFingerprint = ?) LIMIT 1'
      duplicateArgs = [feedId, link, fingerprint]
    } else if (link.length > 0) {
      duplicateSql = 'SELECT id FROM rss_articles WHERE feedId = ? AND link = ? LIMIT 1'
      duplicateArgs = [feedId, link]
    } else if (fingerprint.length > 0) {
      duplicateSql = 'SELECT id FROM rss_articles WHERE feedId = ? AND contentFingerprint = ? LIMIT 1'
      duplicateArgs = [feedId, fingerprint]
    }
    const seenId: string = DBHelper.rssSeenIdentity(guid, fingerprint)
    const seenLink: string = DBHelper.rssSeenLink(guid, link)
    if (duplicateSql.length > 0) {
      const existing: relationalStore.ResultSet = await DBHelper.safeQuerySql(duplicateSql, duplicateArgs)
      try {
        if (DBHelper.safeGoToNextRow(existing)) {
          const id: number = DBHelper.safeGetLongByIndex(existing, 0)
          await DBHelper.promoteRdfGuidUnlocked(feedId, article, existing)
          await DBHelper.markRssArticleSeenUnlocked(feedId, seenId, seenLink)
          return id
        }
      } finally {
        DBHelper.safeClose(existing)
      }
    }
    const staged: number = await DBHelper.stagedRdfUpgrade(feedId, article)
    if (staged !== 0) return staged
    if (guid && article.doi.trim() && link && fingerprint) {
      await DBHelper.restoreMatchedRssReadUnlocked(feedId, fingerprint, article)
    }
    if (!guid && fingerprint) {
      valueBucket['readDoiKey'] = await DBHelper.bindRssCitationUnlocked(feedId, fingerprint, link, article)
    }
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    let rowId: number
    try {
      rowId = await DBHelper.store.insert(
        'rss_articles', valueBucket, relationalStore.ConflictResolution.ON_CONFLICT_IGNORE)
    } catch (e) {
      throw new Error('Failed to insert RSS article: ' + (e as Error).message)
    }
    if (rowId >= 0) {
      if (guid && fingerprint && (link || article.doi.trim())) await DBHelper.bindScopedRssGuidUnlocked(feedId, fingerprint)
      await DBHelper.markRssArticleSeenUnlocked(feedId, seenId, seenLink)
      return rowId
    }
    if (duplicateSql.length > 0) {
      const existing: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        duplicateSql, duplicateArgs)
      try {
        return DBHelper.safeGoToNextRow(existing) ? DBHelper.safeGetLongByIndex(existing, 0) : -1
      } finally {
        DBHelper.safeClose(existing)
      }
    }
    return -1
  }

  // Only the latest exact publisher observation for this GUID and
  // citation can remain a candidate. Preserve other GUIDs with the same
  // fingerprint, including names with SQL wildcard characters.
  private static async rememberPublishedRssDoiUnlocked(feedId: number, fp: string, guid: string,
    key: string): Promise<void> {
    const prefix: string = DBHelper.RSS_PUBLISHED_KEY + DBHelper.RSS_DOI_KEY + fp
    const suffix: string = '\u001f' + guid
    const identity: string = DBHelper.RSS_PUBLISHED_KEY + key + suffix
    if (await DBHelper.conflictsWithPublishedRssDoiUnlocked(feedId, fp, guid, key)) {
      await DBHelper.markRssArticleSeenUnlocked(feedId, DBHelper.RSS_HELD_GUID + guid)
    }
    await DBHelper.executeSqlUnlocked(
      'INSERT OR REPLACE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
      'SELECT feedId,?||substr(identityKey,?),? FROM rss_seen_articles WHERE ' +
      DBHelper.RSS_PUBLISHED_OWNER + ' AND identityKey<>?',
      [DBHelper.RSS_REPLACED_KEY, DBHelper.RSS_PUBLISHED_KEY.length + 1, Date.now(),
        feedId, prefix + ':', prefix + ';', suffix, suffix, identity])
    await DBHelper.executeSqlUnlocked('DELETE FROM rss_seen_articles WHERE ' + DBHelper.RSS_PUBLISHED_OWNER,
      [feedId, prefix + ':', prefix + ';', suffix, suffix])
    await DBHelper.executeSqlUnlocked('DELETE FROM rss_seen_articles WHERE feedId=? AND identityKey=?',
      [feedId, DBHelper.RSS_REPLACED_KEY + key + suffix])
    await DBHelper.markRssArticleSeenUnlocked(feedId, identity)
  }

  // Old databases can contain competing observations with identical
  // timestamps. Wait for another publisher refresh instead of guessing.
  private static async conflictsWithPublishedRssDoiUnlocked(feedId: number, fp: string, guid: string,
    key: string): Promise<boolean> {
    const prefix: string = DBHelper.RSS_PUBLISHED_KEY + DBHelper.RSS_DOI_KEY + fp
    const suffix: string = '\u001f' + guid
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT 1 FROM rss_seen_articles WHERE ' + DBHelper.RSS_PUBLISHED_OWNER + ' AND identityKey<>? LIMIT 1',
      [feedId, prefix + ':', prefix + ';', suffix, suffix, DBHelper.RSS_PUBLISHED_KEY + key + suffix])
    try {
      return DBHelper.safeGoToNextRow(rows)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  // An exact publisher refresh can precede the archive. Keep the candidate
  // local until a matching proof arrives. A GUID alone cannot claim a read.
  private static async applyPublishedRssDoiUnlocked(feedId: number, fp: string, key: string, doi: string): Promise<void> {
    const prefix: string = DBHelper.RSS_PUBLISHED_KEY + key
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT identityKey FROM rss_seen_articles WHERE feedId=? AND identityKey>=? AND identityKey<? LIMIT 2',
      [feedId, prefix + '\u001f', prefix + ' '])
    let guid: string = ''
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return
      guid = DBHelper.safeGetString(rows, 'identityKey').substring(prefix.length + 1)
      if (!guid || DBHelper.safeGoToNextRow(rows)) return
    } finally {
      DBHelper.safeClose(rows)
    }
    if (await DBHelper.conflictsWithPublishedRssDoiUnlocked(feedId, fp, guid, key)) return
    const match: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT id,trim(link) AS url,char(31)||title||char(31)||author||char(31)||publishDate AS citation,0 AS expired " +
      "FROM rss_articles WHERE feedId=? AND guid=? AND contentFingerprint=? AND trim(doi)='' AND readDoiKey IN ('',?) " +
      "UNION ALL SELECT articleId,link,fingerprint,1 FROM rss_rdf_keys k WHERE feedId=? AND articleKey=? AND doi='' " +
      "AND readDoiKey IN ('',?) AND substr(fingerprint,1,1)=char(31) AND EXISTS (SELECT 1 FROM rss_seen_articles s " +
      "WHERE s.feedId=k.feedId AND s.identityKey=char(31)||'rdflink:'||?||':'||k.link AND s.retainedAt>0) " +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles a ' +
      "WHERE a.feedId=k.feedId AND (a.id=k.articleId OR a.guid=k.articleKey OR a.contentFingerprint=?))",
      [feedId, guid, fp, key, feedId, guid, key, fp, fp])
    let id: number = 0
    let link: string = ''
    let citation: string = ''
    let expired: boolean = false
    try {
      if (!DBHelper.safeGoToNextRow(match)) return
      id = DBHelper.safeGetLong(match, 'id')
      link = DBHelper.safeGetString(match, 'url')
      citation = DBHelper.safeGetString(match, 'citation')
      expired = DBHelper.safeGetLong(match, 'expired') === 1
      if (DBHelper.safeGoToNextRow(match)) return
    } finally {
      DBHelper.safeClose(match)
    }
    if (!link || id <= 0 || DBHelper.rdfCitationHash(citation) !== fp ||
      await DBHelper.rssProofDoiUnlocked(feedId, fp, link + citation, guid) !== key) return
    if (expired) {
      await DBHelper.completeRetiredRssDoiUnlocked(feedId, id, guid, doi, fp, key)
    } else {
      await DBHelper.executeSqlUnlocked("UPDATE rss_articles SET doi=?,readDoiKey='',guid=guid WHERE id=? AND feedId=?",
        [doi, id, feedId])
    }
    await DBHelper.verifyRssOwnerUnlocked(feedId, id, guid, key)
  }

  private static rssGuidProof(guid: string, key: string): string {
    return DBHelper.RSS_PROOF_KEY + Sha256Compat.hashSmallStringSync('\u001fguid:' + guid) + ':' +
      key.substring(DBHelper.RSS_DOI_KEY.length)
  }

  // Only DOI-less GUID evidence tolerates changes in transport or
  // campaign tags. Retain the path, fragment and publication parameters.
  // The exact digest still accepts archives and pending reads from v21.
  private static nativeGuidDigests(guid: string, description: string): string[] {
    const prefix: string = '\u001fnative:' + guid + '\u001f'
    const split: number = description.indexOf('\u001f')
    const link: string = description.substring(0, split)
    const exact: string = Sha256Compat.hashSmallStringSync(prefix + description)
    if (!/^https?:\/\//i.test(link)) return [exact]
    const fragment: number = link.indexOf('#')
    let url: string = (fragment < 0 ? link : link.substring(0, fragment)).replace(/^http:\/\//i, 'https://')
    const query: number = url.indexOf('?')
    if (query >= 0) {
      const params: string[] = url.substring(query + 1).split('&').filter((param: string): boolean =>
        !/^utm_(source|medium|campaign|term|content|id|source_platform|creative_format|marketing_tactic)=/i.test(param))
      url = url.substring(0, query) + (params.length ? '?' + params.join('&') : '')
    }
    if (fragment >= 0) url += link.substring(fragment)
    return url === link ? [exact] :
      [Sha256Compat.hashSmallStringSync(prefix + url + description.substring(split)), exact]
  }

  // Keep the established GUID on the wire, but let current peers check
  // the exact article without revealing its link, title or author.
  private static async exportGuidEvidence(feedId: number, state: ArchiveReadState): Promise<void> {
    const raw: Set<string> = new Set<string>()
    for (const key of state.addedKeys.concat(state.removedKeys)) {
      if (!key.startsWith('\u001f')) raw.add(key)
    }
    if (raw.size === 0) return
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT guid,trim(link)||char(31)||title||char(31)||author||char(31)||publishDate AS witness ' +
      "FROM rss_articles WHERE feedId=? AND guid<>'' AND trim(doi)='' AND readDoiKey='' " +
      "AND (title<>'' OR trim(link)<>'') UNION ALL SELECT k.articleKey,k.link||k.fingerprint " +
      "FROM rss_rdf_keys k WHERE k.feedId=? AND k.doi='' AND k.readDoiKey='' AND substr(k.fingerprint,1,1)=char(31) " +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=k.articleId)', [feedId, feedId])
    const evidence: string[] = state.guidEvidence ?? []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const guid: string = DBHelper.safeGetString(rows, 'guid')
        if (!raw.has(guid)) continue
        const digests: string[] = DBHelper.nativeGuidDigests(guid, DBHelper.safeGetString(rows, 'witness'))
        // Keep the original exact digest readable by older clients.
        // A separate tag avoids reporting two conflicting owners to them.
        evidence.push(Sha256Compat.hashSmallStringSync('\u001fguid:' + guid) + ':' + digests[digests.length - 1])
        if (digests.length > 1) {
          evidence.push(Sha256Compat.hashSmallStringSync('\u001fguid-web:' + guid) + ':' + digests[0])
        }
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    if (evidence.length > 0) state.guidEvidence = evidence.sort()
  }

  // Store only one mutable clock per normalized GUID and citation. Old
  // clients still need each exact URL digest alongside that same clock.
  private static async retainWebGuidAliasUnlocked(feedId: number, key: string): Promise<string> {
    const split: number = key.indexOf('\u001f', 1)
    const start: number = DBHelper.RSS_GUID_KEY.length
    if (split < 0) {
      // An older device may replay the exact key after the normalized
      // one has already been queued. Reuse only a unique recorded pair.
      const prefix: string = DBHelper.RSS_WEB_ALIAS + key.substring(start, start + 64)
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT identityKey FROM rss_seen_articles WHERE feedId=? AND identityKey>=? AND identityKey<? LIMIT 2',
        [feedId, prefix + ':', prefix + ';'])
      try {
        if (!DBHelper.safeGoToNextRow(rows)) return key
        const paired: string = DBHelper.safeGetStringByIndex(rows, 0).substring(prefix.length + 1)
        return paired.substring(start + 64) === key.substring(start + 64) && !DBHelper.safeGoToNextRow(rows) ? paired : key
      } finally {
        DBHelper.safeClose(rows)
      }
    }
    if (!/^[0-9a-f]{64}$/.test(key.substring(split + 1))) return key
    const canonical: string = key.substring(0, split)
    const exact: string = DBHelper.RSS_GUID_KEY + key.substring(split + 1) + canonical.substring(start + 64)
    if (exact !== canonical && await DBHelper.hasRssReadChoiceUnlocked(feedId, exact)) {
      await DBHelper.rekeyRssReadsUnlocked(feedId, exact, canonical)
    }
    await DBHelper.markRssArticleSeenUnlocked(feedId, DBHelper.RSS_WEB_ALIAS + key.substring(split + 1) + ':' + canonical)
    return canonical
  }

  // An unmatched choice remains scoped while in transit. A bare GUID
  // must never claim it just because the other paper arrived first.
  private static async localGuidReadUnlocked(feedId: number, key: string, stamp?: number, read: boolean = true): Promise<string> {
    const tail: string = key.substring(DBHelper.RSS_GUID_KEY.length)
    if (!/^[0-9a-f]{64}:[^\u001f]+(?:\u001f[0-9a-f]{64})?$/.test(tail)) return ''
    const split: number = tail.indexOf('\u001f')
    const guid: string = split < 0 ? tail.substring(65) : tail.substring(65, split)
    const exact: string = split < 0 ? tail.substring(0, 64) : tail.substring(split + 1)
    const pending: string = await DBHelper.retainWebGuidAliasUnlocked(feedId, key)
    const digest: string = pending.substring(DBHelper.RSS_GUID_KEY.length, DBHelper.RSS_GUID_KEY.length + 64)
    if (pending !== key && await DBHelper.hasRssReadChoiceUnlocked(feedId, key)) {
      await DBHelper.rekeyRssReadsUnlocked(feedId, key, pending)
    }
    if (await DBHelper.hasRssSeenArticle(feedId, DBHelper.RSS_HELD_GUID + guid)) return pending
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT trim(link)||char(31)||title||char(31)||author||char(31)||publishDate AS witness,0 AS matched,id AS live ' +
      'FROM rss_articles WHERE feedId=? AND guid=? UNION ALL ' +
      "SELECT CASE WHEN substr(k.fingerprint,1,1)=char(31) THEN k.link||k.fingerprint ELSE '' END," +
      'EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=k.feedId AND s.identityKey IN ' +
      '(?||k.articleId,?||k.articleId,?||substr(' + SQL_RETIRED_DOI_KEY + ',?),?||substr(' +
      SQL_RETIRED_DOI_KEY + ',?))),0 FROM rss_rdf_keys k WHERE k.feedId=? AND k.articleKey=? ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=k.articleId) LIMIT 2',
      [feedId, guid, DBHelper.RSS_NATIVE_KEY + exact + ':', DBHelper.RSS_NATIVE_KEY + digest + ':',
        DBHelper.RSS_PROOF_KEY + exact + ':', DBHelper.RSS_DOI_KEY.length + 1,
        DBHelper.RSS_PROOF_KEY + digest + ':', DBHelper.RSS_DOI_KEY.length + 1, feedId, guid])
    let live: number = 0
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return pending
      live = DBHelper.safeGetLong(rows, 'live')
      const witness: string = DBHelper.safeGetString(rows, 'witness')
      const local: string[] = witness ? DBHelper.nativeGuidDigests(guid, witness) : []
      const match: boolean = DBHelper.safeGetLong(rows, 'matched') === 1 ||
        local.includes(exact) || local.includes(digest)
      if (!match || DBHelper.safeGoToNextRow(rows)) return pending
    } finally {
      DBHelper.safeClose(rows)
    }
    // An exact-only edit may already be queued when its web alias
    // arrives. Let the normal promotion trigger compare both clocks.
    if (await DBHelper.mergeProvenGuidReadUnlocked(feedId, pending, guid) && live > 0) {
      await DBHelper.executeSqlUnlocked('UPDATE rss_articles SET guid=guid WHERE id=? AND feedId=?', [live, feedId])
    }
    // Do not infer identity from a bare GUID. Retire its isolated copy
    // only once the same edit has been independently proven for this row.
    if (stamp !== undefined) {
      await DBHelper.executeSqlUnlocked(
        'DELETE FROM rss_pending_reads WHERE feedId=? AND articleKey=? AND readModifiedAt=? AND isRead=?',
        [feedId, DBHelper.RSS_LEGACY_GUID + guid, stamp, read ? 1 : 0])
    }
    return guid
  }

  private static async mergeProvenGuidReadUnlocked(feedId: number, wire: string, guid: string): Promise<boolean> {
    if (!await DBHelper.hasRssReadChoiceUnlocked(feedId, wire)) return false
    // The corroborating archive may precede the first download. Remove
    // a duplicate only if the proven choice carries the same edit.
    await DBHelper.executeSqlUnlocked(
      'DELETE FROM rss_pending_reads WHERE feedId=? AND articleKey=? AND EXISTS (' +
      'SELECT 1 FROM rss_pending_reads p WHERE p.feedId=rss_pending_reads.feedId AND p.articleKey=? ' +
      'AND p.readModifiedAt=rss_pending_reads.readModifiedAt AND p.isRead=rss_pending_reads.isRead)',
      [feedId, DBHelper.RSS_LEGACY_GUID + guid, wire])
    await DBHelper.rekeyRssReadsUnlocked(feedId, wire, guid)
    return true
  }

  // Accept both new normalized keys and older exact-only archives.
  private static async restoreNativeGuidReadsUnlocked(feedId: number, guid: string, witness: string): Promise<void> {
    for (const digest of DBHelper.nativeGuidDigests(guid, witness)) {
      const wire: string = DBHelper.RSS_GUID_KEY + digest + ':' + guid
      await DBHelper.mergeProvenGuidReadUnlocked(feedId, wire, guid)
    }
  }

  private static async retainRssGuidScopeUnlocked(feedId: number, owner: number, guid: string,
    key: string, aliases: boolean = false): Promise<void> {
    // The empty-GUID digest only carries the instruction to keep a
    // verified DOI scoped across a relay with a different native GUID.
    // It never authorizes matching a publication that lacks its own DOI.
    if (await DBHelper.hasRssSeenArticle(feedId, DBHelper.RSS_LEGACY_SCOPE + key) ||
      await DBHelper.hasRssSeenArticle(feedId, DBHelper.rssGuidProof('', key)) ||
      await DBHelper.hasRssSeenArticle(feedId, DBHelper.rssGuidProof(guid, key))) {
      await DBHelper.verifyRssOwnerUnlocked(feedId, owner, guid, key)
      return
    }
    if (!aliases) return
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT articleKey FROM rss_rdf_keys WHERE feedId=? AND articleId=? AND articleKey<>? AND substr(articleKey,1,1)<>char(31)",
      [feedId, owner, guid])
    const keys: string[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) keys.push(DBHelper.safeGetString(rows, 'articleKey'))
    } finally {
      DBHelper.safeClose(rows)
    }
    for (const alias of keys) {
      if (await DBHelper.hasRssSeenArticle(feedId, DBHelper.rssGuidProof(alias, key))) {
        await DBHelper.verifyRssOwnerUnlocked(feedId, owner, alias, key)
        return
      }
    }
  }

  private static async scopedRssDoiUnlocked(feedId: number, fp: string, guid: string, witness: string): Promise<string> {
    // Earlier archives supplied one digest covering GUID, exact URL
    // and citation together. Include it in the uniqueness check so two
    // competing DOI proofs still cannot identify an owner.
    const key: string = await DBHelper.rssProofDoiUnlocked(feedId, fp, '\u001fguid:' + guid, '',
      '\u001fnative:' + guid + '\u001f' + witness)
    if (!key || await DBHelper.rssProofDoiUnlocked(feedId, fp, witness, guid) !== key ||
      await DBHelper.hasRssSeenArticle(feedId, DBHelper.RSS_HELD_GUID + guid) ||
      await DBHelper.conflictsWithPublishedRssDoiUnlocked(feedId, fp, guid, key)) return ''
    return key
  }

  // The archive may arrive before the first local download. Check the
  // same GUID/DOI pair before the INSERT trigger chooses a pending clock.
  private static async restoreRevisedRssReadUnlocked(feedId: number, fp: string, guid: string, doi: string): Promise<void> {
    if (!/^-?\d+$/.test(fp) || !/^10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(doi)) return
    const prefix: string = DBHelper.RSS_PROOF_KEY + Sha256Compat.hashSmallStringSync('\u001fguid:' + guid)
    const local: string = DBHelper.RSS_DOI_KEY + fp + ':' + doi
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT identityKey FROM rss_seen_articles WHERE feedId=? AND identityKey>=? AND identityKey<?',
      [feedId, prefix + ':', prefix + ';'])
    const priors: string[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const tail: string = DBHelper.safeGetString(rows, 'identityKey').substring(prefix.length + 1)
        const prior: string = DBHelper.RSS_DOI_KEY + tail
        if (prior !== local && tail.substring(tail.indexOf(':') + 1) === doi) priors.push(prior)
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    for (const prior of priors) {
      if (!await DBHelper.hasRssReadChoiceUnlocked(feedId, prior)) continue
      await DBHelper.rekeyRssReadsUnlocked(feedId, prior, local)
      await DBHelper.markRssArticleSeenUnlocked(feedId, DBHelper.RSS_LEGACY_SCOPE + local)
    }
  }

  // The receiving feed may still be missing its DOI. Require both the
  // specific GUID and the whole witnessed citation before applying an
  // edit, whether the article or the archive was downloaded first.
  private static async bindScopedRssGuidUnlocked(feedId: number, fp: string, incoming: string = ''): Promise<void> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id,guid,doi,readDoiKey,trim(link)||char(31)||title||char(31)||author||char(31)||publishDate AS witness,0 AS expired ' +
      "FROM rss_articles WHERE feedId=? AND contentFingerprint=? AND guid<>'' AND (trim(link)<>'' OR trim(doi)<>'') " +
      'UNION ALL SELECT k.articleId,k.articleKey,k.doi,k.readDoiKey,k.link||k.fingerprint,1 FROM rss_rdf_keys k ' +
      "WHERE k.feedId=? AND ?<>'' AND k.doi='' AND k.readDoiKey='' AND k.link<>'' AND substr(k.fingerprint,1,1)=char(31) " +
      'AND substr(k.articleKey,1,1)<>char(31) AND EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=k.feedId ' +
      "AND s.retainedAt>0 AND s.identityKey=char(31)||'rdflink:'||?||':'||k.link) AND NOT EXISTS (" +
      'SELECT 1 FROM rss_articles a WHERE a.feedId=k.feedId AND (a.id=k.articleId OR a.guid=k.articleKey))',
      [feedId, fp, feedId, incoming, fp])
    let id: number = 0
    let guid: string = ''
    let doi: string = ''
    let bound: string = ''
    let key: string = ''
    let expired: boolean = false
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const candidate: string = DBHelper.safeGetString(rows, 'guid')
        const description: string = DBHelper.safeGetString(rows, 'witness')
        const retained: boolean = DBHelper.safeGetLong(rows, 'expired') === 1
        // A shared issue URL is only a shortlist. Check the original
        // GUID and complete citation before counting possible owners.
        if (retained && (DBHelper.rdfCitationHash(description.substring(description.indexOf('\u001f'))) !== fp ||
          await DBHelper.rssProofDoiUnlocked(feedId, fp, '\u001fnative:' + candidate + '\u001f' + description) !== incoming)) {
          continue
        }
        // A live hash collision must not hide a distinct retired owner.
        // Count only rows whose own evidence identifies this DOI.
        const published: string = DBHelper.safeGetString(rows, 'doi').trim()
        const assigned: string = DBHelper.safeGetString(rows, 'readDoiKey')
        const resolved: string = published ? DBHelper.RSS_DOI_KEY + fp + ':' + DBHelper.importDoi(published) :
          await DBHelper.scopedRssDoiUnlocked(feedId, fp, candidate, description)
        if (!resolved || (incoming && resolved !== incoming) || (assigned && assigned !== resolved)) continue
        if (id > 0) return
        id = DBHelper.safeGetLong(rows, 'id')
        guid = candidate
        doi = published
        bound = assigned
        key = resolved
        expired = retained
      }
      if (id <= 0) return
    } finally {
      DBHelper.safeClose(rows)
    }
    // A publisher-supplied DOI already permits this exact DOI/fingerprint
    // read. Preserve its GUID constraint even when a tracking URL differs.
    // The branch below still requires full evidence to infer a missing DOI.
    if (doi) {
      await DBHelper.retainRssGuidScopeUnlocked(feedId, id, guid, key)
      return
    }
    if (expired) {
      await DBHelper.executeSqlUnlocked('UPDATE rss_rdf_keys SET readDoiKey=? WHERE feedId=? AND articleKey=? AND articleId=?',
        [key, feedId, guid, id])
      await DBHelper.rekeyRssReadsUnlocked(feedId, key, guid)
    } else if (!bound) {
      await DBHelper.executeSqlUnlocked('UPDATE rss_articles SET readDoiKey=?,guid=guid WHERE id=? AND feedId=?',
        [key, id, feedId])
    }
    await DBHelper.verifyRssOwnerUnlocked(feedId, id, guid, key)
  }

  // A scoped companion uses the existing proof format. Old peers can
  // still use the DOI, but cannot apply a naked GUID to another paper.
  private static async verifyRssOwnerUnlocked(feedId: number, id: number, guid: string, key: string): Promise<void> {
    await DBHelper.markRssArticleSeenUnlocked(feedId, DBHelper.RSS_PRIVATE_KEY + 'verified:' + id)
    if (guid) {
      await DBHelper.markRssArticleSeenUnlocked(feedId, DBHelper.rssGuidProof(guid, key))
      await DBHelper.markRssArticleSeenUnlocked(feedId, DBHelper.rssGuidProof('', key))
      // The DOI can now travel normally. The bare GUID is still
      // ambiguous if an older device later replays the superseded paper.
      await DBHelper.executeSqlUnlocked('DELETE FROM rss_seen_articles WHERE feedId=? AND identityKey=?',
        [feedId, DBHelper.RSS_PUBLISHED_KEY + key + '\u001f' + guid])
    }
  }

  // An ordinary DOI edit received before download has no seen marker.
  // Include hidden edits so a corrected subscription uses the same owner.
  private static async hasRssReadChoiceUnlocked(feedId: number, key: string): Promise<boolean> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT 1 FROM rss_pending_reads WHERE feedId=? AND articleKey=? UNION ALL ' +
      'SELECT 1 FROM rss_deferred_reads WHERE feedId=? AND articleKey=? LIMIT 1', [feedId, key, feedId, key])
    try {
      return DBHelper.safeGoToNextRow(rows)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  // A GUID is not evidence for an isolated link. The exact description
  // and a unique proof must agree with any publisher-supplied DOI.
  private static async restoreMatchedRssReadUnlocked(feedId: number, fingerprint: string,
    article: RssArticle, cachedId: number = 0): Promise<boolean> {
    const link: string = article.link.trim()
    const isolated: string = DBHelper.RSS_UNVERIFIED_PAIR + DBHelper.RSS_LINKED_KEY + fingerprint + ':' + link
    const parked: boolean = await DBHelper.hasRssSeenArticle(feedId, isolated)
    const doi: string = article.doi.trim()
    const guid: string = article.guid.trim()
    if (!parked && (cachedId <= 0 || !guid || !doi || article.guidFromRdf)) return false
    const key: string = doi ? DBHelper.RSS_DOI_KEY + fingerprint + ':' + DBHelper.importDoi(doi) :
      await DBHelper.rssProofDoiUnlocked(feedId, fingerprint, link + DBHelper.rdfRevision(article))
    if (!key || (doi && !/^10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(DBHelper.importDoi(doi)))) return false
    let bound: string = ''
    let previous: string = ''
    if (cachedId > 0) {
      // The duplicate query can match a bare fingerprint or URL alone.
      // Confirm the cached row before moving either pending or hidden edits.
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT doi,readDoiKey FROM rss_articles WHERE id=? AND feedId=? AND trim(link)=? AND contentFingerprint=? ' +
        "AND title=? AND author=? AND publishDate=? AND (guid=? OR (?=1 AND (?='' OR guid='')))",
        [cachedId, feedId, link, fingerprint, article.title, article.author, article.publishDate, guid, parked ? 1 : 0, guid])
      try {
        if (!DBHelper.safeGoToNextRow(rows)) return false
        previous = DBHelper.importDoi(DBHelper.safeGetString(rows, 'doi'))
        if (previous && (parked ? previous !== DBHelper.importDoi(doi) : previous === DBHelper.importDoi(doi))) return false
        bound = DBHelper.safeGetString(rows, 'readDoiKey')
        if (parked && bound && bound !== key) return false
      } finally {
        DBHelper.safeClose(rows)
      }
    }
    if (!parked && previous) {
      if (!await DBHelper.canReviseNativeDoiUnlocked(feedId, cachedId, previous, guid)) return false
      // Reuse the inferred-DOI handoff so the prior clock is preserved
      // under the former DOI before a new one is published.
      bound = DBHelper.RSS_DOI_KEY + fingerprint + ':' + previous
      await DBHelper.executeSqlUnlocked("UPDATE rss_articles SET doi='',readDoiKey=? WHERE id=? AND feedId=?",
        [bound, cachedId, feedId])
    }
    if (!parked && bound) {
      // The inferred DOI already consumed its pending edit. The publisher
      // now confirms this exact native article or supplies a correction.
      // In the latter case keep its former clock on the former DOI only.
      await DBHelper.confirmNativeRssDoiUnlocked(feedId, guid, bound, key)
      await DBHelper.fillRssDoiUnlocked(feedId, cachedId, DBHelper.importDoi(doi))
      await DBHelper.verifyRssOwnerUnlocked(feedId, cachedId, guid, key)
      return true
    }
    if (!parked) await DBHelper.rememberPublishedRssDoiUnlocked(feedId, fingerprint, guid, key)
    if ((!parked && !await DBHelper.hasRssReadChoiceUnlocked(feedId, key)) ||
      (doi && await DBHelper.rssProofDoiUnlocked(feedId, fingerprint, link + DBHelper.rdfRevision(article), guid) !== key)) {
      return false
    }
    if (parked) await DBHelper.rekeyRssReadsUnlocked(feedId, isolated, key)
    if (cachedId > 0) {
      // Let the promotion trigger compare the received clock with newer
      // local edits even if the DOI was already filled in by v19.
      await DBHelper.executeSqlUnlocked(
        "UPDATE rss_articles SET doi=CASE WHEN trim(doi)='' THEN ? ELSE doi END,readDoiKey='',guid=guid " +
        'WHERE id=? AND feedId=?', [DBHelper.importDoi(doi), cachedId, feedId])
      await DBHelper.verifyRssOwnerUnlocked(feedId, cachedId, guid, key)
    }
    await DBHelper.markRssArticleSeenUnlocked(feedId, key)
    if (parked) {
      await DBHelper.executeSqlUnlocked('DELETE FROM rss_seen_articles WHERE feedId=? AND identityKey=?',
        [feedId, isolated])
    }
    return true
  }

  // The original local observation can stand in for peer verification.
  // Both callers separately require an exact native GUID, URL and full
  // citation. RDF rotations remain outside this correction path.
  private static async canReviseNativeDoiUnlocked(feedId: number, id: number, previous: string, guid: string): Promise<boolean> {
    if (!guid || !/^10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(previous)) return false
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT 1 FROM rss_seen_articles WHERE feedId=? AND identityKey IN (?,?) AND NOT EXISTS (' +
      'SELECT 1 FROM rss_guid_aliases WHERE feedId=? AND articleId=?) AND ' +
      '(SELECT count(*) FROM rss_rdf_keys WHERE feedId=? AND articleId=?)<=1',
      [feedId, DBHelper.RSS_PRIVATE_KEY + 'verified:' + id, guid, feedId, id, feedId, id])
    try {
      return DBHelper.safeGoToNextRow(rows)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  private static async confirmNativeRssDoiUnlocked(feedId: number, guid: string, bound: string, key: string): Promise<void> {
    if (bound === key) return
    await DBHelper.markRssArticleSeenUnlocked(feedId, DBHelper.RSS_HELD_GUID + guid)
    await DBHelper.executeSqlUnlocked('DELETE FROM rss_seen_articles WHERE feedId=? AND identityKey=?',
      [feedId, DBHelper.RSS_REPLACED_KEY + key + '\u001f' + guid])
    await DBHelper.markRssArticleSeenUnlocked(feedId, DBHelper.RSS_REPLACED_KEY + bound + '\u001f' + guid)
    await DBHelper.rekeyRssReadsUnlocked(feedId, guid, bound)
  }

  // Both ordinary DOI edits and v19 releases may predate the publisher
  // supplying a DOI for an expired GUID. Only reunite their clocks on
  // a publisher refresh with a unique, exact retained owner.
  private static async reconcileRetiredDoiReadUnlocked(article: RssArticle, fingerprint: string): Promise<void> {
    const feedId: number = article.feedId
    const link: string = article.link.trim()
    const doi: string = DBHelper.importDoi(article.doi)
    const key: string = DBHelper.RSS_DOI_KEY + fingerprint + ':' + doi
    if (!/^10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(doi)) return
    const citation: string = DBHelper.rdfRevision(article)
    const guid: string = article.guid.trim()
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT articleId,articleKey,doi,readDoiKey FROM rss_rdf_keys k WHERE feedId=? AND link=? ' +
      "AND (?='' OR articleKey=?) AND substr(articleKey,1,1)<>char(31) AND ((fingerprint=? AND EXISTS (" +
      'SELECT 1 FROM rss_seen_articles s WHERE s.feedId=k.feedId AND s.identityKey=? AND s.retainedAt>0)) OR ' +
      "(fingerprint=? AND doi<>'')) AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.feedId=k.feedId " +
      'AND (a.id=k.articleId OR a.guid=k.articleKey OR a.contentFingerprint=?)) LIMIT 2',
      [feedId, link, guid, guid, citation, '\u001frdflink:' + fingerprint + ':' + link, fingerprint, fingerprint])
    let owner: number = 0
    let target: string = ''
    let bound: string = ''
    let previous: string = ''
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return
      owner = DBHelper.safeGetLong(rows, 'articleId')
      target = DBHelper.safeGetString(rows, 'articleKey')
      previous = DBHelper.importDoi(DBHelper.safeGetString(rows, 'doi'))
      bound = DBHelper.safeGetString(rows, 'readDoiKey')
      if ((previous && previous !== doi && (!guid || article.guidFromRdf)) ||
        (bound && bound !== key && (!guid || article.guidFromRdf || previous)) ||
        DBHelper.safeGoToNextRow(rows)) return
    } finally {
      DBHelper.safeClose(rows)
    }
    if (owner <= 0 || !target) return
    if (guid && !article.guidFromRdf) {
      if (previous && previous !== doi) {
        const digest: string = Sha256Compat.hashSmallStringSync('\u001fnative:' + guid + '\u001f' + link + citation)
        if (!await DBHelper.canReviseNativeDoiUnlocked(feedId, owner, previous, guid) ||
          !await DBHelper.hasRssSeenArticle(feedId, DBHelper.RSS_NATIVE_KEY + digest + ':' + owner)) return
        bound = DBHelper.RSS_DOI_KEY + fingerprint + ':' + previous
        await DBHelper.executeSqlUnlocked("UPDATE rss_rdf_keys SET doi='',readDoiKey=? WHERE feedId=? AND articleId=?",
          [bound, feedId, owner])
      }
      if (bound) {
        await DBHelper.confirmNativeRssDoiUnlocked(feedId, guid, bound, key)
        await DBHelper.completeRetiredRssDoiUnlocked(feedId, owner, target, doi, fingerprint, key)
        await DBHelper.verifyRssOwnerUnlocked(feedId, owner, target, key)
        return
      }
      await DBHelper.rememberPublishedRssDoiUnlocked(feedId, fingerprint, guid, key)
    }
    if (!await DBHelper.hasRssReadChoiceUnlocked(feedId, key) ||
      await DBHelper.rssProofDoiUnlocked(feedId, fingerprint, link + citation, guid) !== key) {
      return
    }
    await DBHelper.completeRetiredRssDoiUnlocked(feedId, owner, target, doi, fingerprint, key)
    await DBHelper.verifyRssOwnerUnlocked(feedId, owner, target, key)
  }

  private static async completeRetiredRssDoiUnlocked(feedId: number, owner: number, target: string,
    doi: string, fingerprint: string, key: string): Promise<void> {
    await DBHelper.fillRetiredRssDoiUnlocked(feedId, owner, doi)
    await DBHelper.markRssArticleSeenUnlocked(feedId, '\u001frdfdoi:' + fingerprint + ':' + doi)
    await DBHelper.recoverRetiredDoiFingerprintsUnlocked(feedId, owner)
    await DBHelper.rekeyRssReadsUnlocked(feedId, key, target)
    await DBHelper.reconcileRetiredKeysUnlocked(feedId, owner)
  }

  static async insertArticleIfAbsent(article: RssArticle, requestedUrl: string, resetAt?: number): Promise<boolean> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const valueBucket: relationalStore.ValuesBucket = {
      'feedId': article.feedId,
      'title': article.title,
      'author': article.author,
      'publishDate': article.publishDate,
      'publication': article.publication,
      'summary': article.summary,
      'doi': article.doi,
      'keywords': article.keywords,
      'link': article.link,
      'pdfLink': article.pdfLink,
      'guid': article.guid,
      'contentFingerprint': article.contentFingerprint,
      'isRead': article.isRead ? 1 : 0,
      'dateAdded': Date.now()
    }
    // The pending-read trigger, article row and seen marker must either
    // all commit or all roll back, including a failed marker write.
    let rowId: number = -1
    const protectArrival = (): void => {
      if (rowId <= 0 || !DBHelper.rssReadBoundaries.size) return
      // rss_articles.id is AUTOINCREMENT across all subscriptions.
      DBHelper.rssReadBoundaries.forEach((scope: RssReadBoundary): void => {
        if (scope.firstArticle < 0) scope.firstArticle = rowId
      })
    }
    return DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      const ownerArgs: Array<string | number> = [article.feedId, requestedUrl]
      if (resetAt !== undefined) ownerArgs.push(resetAt)
      const owner: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT id FROM rss_feeds WHERE id = ? AND url = ?' +
        (resetAt === undefined ? '' : DBHelper.RSS_REGISTRATION_FILTER), ownerArgs)
      try {
        if (!DBHelper.safeGoToNextRow(owner)) return false
      } finally {
        DBHelper.safeClose(owner)
      }
      const guid: string = article.guid.trim()
      await DBHelper.releaseRdfPlaceholderUnlocked(article)
      const fingerprint: string = await DBHelper.rdfFingerprintUnlocked(article.feedId, article)
      valueBucket['contentFingerprint'] = fingerprint
      const link: string = article.link.trim()
      const seenLink: string = DBHelper.rssSeenLink(guid, link)
      let sql: string = ''
      let args: Array<relationalStore.ValueType> = []
      if (article.guidFromRdf && guid && article.doi.trim()) {
        sql = DBHelper.RDF_DUPLICATE_SQL
        args = DBHelper.rdfDuplicateArgs(article.feedId, article, fingerprint)
      } else if (guid.length > 0) {
        sql = DBHelper.GUID_DUPLICATE_SQL + ' LIMIT 1'
        args = [article.feedId, guid, article.feedId, guid, article.feedId, fingerprint]
      } else if (link.length > 0 && fingerprint.length > 0) {
        // Guid-less feed: item URL beats the title hash as identity (same
        // fallback Zotero uses); fingerprint kept for pre-existing rows.
        sql = 'SELECT id FROM rss_articles WHERE feedId = ? AND (link = ? OR contentFingerprint = ?) LIMIT 1'
        args = [article.feedId, link, fingerprint]
      } else if (link.length > 0) {
        sql = 'SELECT id FROM rss_articles WHERE feedId = ? AND link = ? LIMIT 1'
        args = [article.feedId, link]
      } else if (fingerprint.length > 0) {
        sql = 'SELECT id FROM rss_articles WHERE feedId = ? AND contentFingerprint = ? LIMIT 1'
        args = [article.feedId, fingerprint]
      }
      if (sql.length > 0) {
        const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql, args)
        try {
          if (DBHelper.safeGoToNextRow(rows)) {
            // Row still exists: refresh the seen timestamp while the feed
            // keeps serving the item, so pruning never drops live entries.
            await DBHelper.promoteRdfGuidUnlocked(article.feedId, article, rows)
            await DBHelper.markRssArticleSeenUnlocked(
              article.feedId, DBHelper.rssSeenIdentity(guid, fingerprint), seenLink)
            return false
          }
        } finally {
          DBHelper.safeClose(rows)
        }
      }
      // Row absent: if this identity was fetched before, the row was removed
      // by the retention cleanup — never resurrect it as unread. The hit also
      // refreshes lastSeenAt so a feed that serves the same items indefinitely
      // never loses the memory to the 180-day prune.
      if (await DBHelper.stagedRdfUpgrade(article.feedId, article) !== 0) return false
      const seenKey: string = DBHelper.rssSeenIdentity(guid, fingerprint)
      const retired: number = article.guidFromRdf && guid && article.doi.trim() ?
        await DBHelper.retiredRdfOwner(article) : 0
      if (retired < 0) return false
      if (guid && article.doi.trim() && link && fingerprint) {
        await DBHelper.restoreMatchedRssReadUnlocked(article.feedId, fingerprint, article)
      }
      const corroborated: boolean = retired > 0 || (article.guidFromRdf && article.doi.trim().length > 0 &&
          ((link.length > 0 && await DBHelper.hasRssSeenArticle(article.feedId,
            '\u001frdfpaper:' + article.doi.trim().toLowerCase() + '\u001f' + link)) ||
          await DBHelper.hasRssSeenArticle(article.feedId,
            '\u001frdfdoi:' + article.contentFingerprint.trim() + ':' + article.doi.trim().toLowerCase()) ||
          await DBHelper.hasRssSeenArticle(article.feedId, '\u001frdfitem:' + article.doi.trim().toLowerCase() +
            '\u001f' + article.title + '\u001f' + article.author + '\u001f' + article.publishDate)))
      if (corroborated || await DBHelper.hasRssSeenArticle(article.feedId, seenKey) ||
        await DBHelper.seenRotatedGuidUnlocked(article) ||
        (article.guidFromRdf && await DBHelper.hasRssSeenArticle(article.feedId, fingerprint)) ||
        (seenLink.length > 0 && await DBHelper.hasRssSeenArticle(article.feedId, seenLink))) {
        await DBHelper.markRssArticleSeenUnlocked(article.feedId, seenKey, seenLink)
        const released: boolean = !guid && !!link && !!fingerprint &&
          await DBHelper.restoreMatchedRssReadUnlocked(article.feedId, fingerprint, article)
        if (article.guidFromRdf && !article.doi.trim()) {
          await DBHelper.rememberRdfDescriptionUnlocked(article.feedId, article)
        }
        if (corroborated) {
          const doi: string = article.doi.trim().toLowerCase()
          if (retired > 0) {
            if (link) await DBHelper.markRssArticleSeenUnlocked(article.feedId,
              '\u001frdfpair:' + retired + '\u001f' + guid + '\u001f' + link)
            await DBHelper.fillRetiredRssDoiUnlocked(article.feedId, retired, doi)
            await DBHelper.executeSqlUnlocked(
              'INSERT OR IGNORE INTO rss_rdf_keys(feedId,articleKey,articleId,doi,fingerprint,link) VALUES(?,?,?,?,?,?)',
              [article.feedId, guid, retired, doi, article.contentFingerprint.trim(), link])
            await DBHelper.reconcileRetiredKeysUnlocked(article.feedId, retired)
          }
          // A continuously advertised paper is still being seen even if
          // the cached row expired months ago. Keep its paired evidence.
          if (link) await DBHelper.markRssArticleSeenUnlocked(article.feedId, '\u001frdfpaper:' + doi + '\u001f' + link)
          await DBHelper.markRssArticleSeenUnlocked(article.feedId,
            '\u001frdfdoi:' + article.contentFingerprint.trim() + ':' + doi)
          if (retired > 0) await DBHelper.recoverRetiredDoiFingerprintsUnlocked(article.feedId, retired)
        }
        // A bare DOI marker can also come from a different GUID-less
        // eviction. Without a GUID require this very refresh to have
        // recovered a private choice before touching a retired owner.
        if ((guid || released) && article.doi.trim() && link && fingerprint) {
          await DBHelper.reconcileRetiredDoiReadUnlocked(article, fingerprint)
        }
        return false
      }
      let scoped: string = ''
      if (!guid && fingerprint) {
        valueBucket['readDoiKey'] = await DBHelper.bindRssCitationUnlocked(article.feedId, fingerprint, link, article)
      } else if (guid && link && fingerprint && !article.doi.trim()) {
        scoped = await DBHelper.scopedRssDoiUnlocked(article.feedId, fingerprint, guid, link + DBHelper.rdfRevision(article))
        valueBucket['readDoiKey'] = scoped
      } else if (guid && fingerprint && article.doi.trim()) {
        await DBHelper.restoreRevisedRssReadUnlocked(article.feedId, fingerprint, guid, DBHelper.importDoi(article.doi))
      }
      // Re-registration can legitimately deliver a GUID-only edit for
      // a linkless item. Isolate only pre-upgrade unowned choices there.
      if (guid && (link || article.doi.trim() || (article.title && await DBHelper.hasRssSeenArticle(
        article.feedId, DBHelper.RSS_LEGACY_GUID + guid + '\u001fmigrated')))) {
        // An old, unaccompanied GUID received before this download
        // cannot establish ownership of a citation. Preserve the
        // choice privately rather than consuming it in the INSERT trigger.
        await DBHelper.executeSqlUnlocked(
          "UPDATE OR REPLACE rss_pending_reads SET articleKey=?||articleKey WHERE feedId=? AND articleKey=? " +
          'AND EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=rss_pending_reads.feedId ' +
          "AND s.identityKey=?||rss_pending_reads.articleKey||char(31)||rss_pending_reads.readModifiedAt||':'||rss_pending_reads.isRead)",
          [DBHelper.RSS_LEGACY_GUID, article.feedId, guid, DBHelper.RSS_LEGACY_GUID])
      }
      if (guid && (link || article.title)) {
        await DBHelper.restoreNativeGuidReadsUnlocked(article.feedId, guid, link + DBHelper.rdfRevision(article))
      }
      if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
      try {
        rowId = await DBHelper.store.insert(
          'rss_articles', valueBucket, relationalStore.ConflictResolution.ON_CONFLICT_IGNORE)
      } catch (e) {
        const error: BusinessError = e as BusinessError
        // The two RSS identity indexes are the only expected constraints for
        // this valid bucket. Treat a racing duplicate as an ordinary no-op.
        if (error.code === 14800032) return false
        throw new Error(`Database RSS insert failed: ${error.message}`)
      }
      if (rowId < 0) return false
      if (scoped) {
        await DBHelper.verifyRssOwnerUnlocked(article.feedId, rowId, guid, scoped)
      } else if (guid && fingerprint && article.doi.trim()) {
        await DBHelper.bindScopedRssGuidUnlocked(article.feedId, fingerprint)
      }
      await DBHelper.markRssArticleSeenUnlocked(article.feedId, seenKey, seenLink)
      return true
    }, async (): Promise<void> => {
      // A lost commit acknowledgement can also make rollback fail.
      if (DBHelper.unconfirmedStore) protectArrival()
    }, protectArrival)
  }

  static async queryArticlesByFeedId(feedId: number): Promise<Array<RssArticle>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_articles')
    predicates.equalTo('feedId', feedId)
    predicates.orderByDesc('dateAdded').orderByDesc('id')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'feedId', 'title', 'author', 'publishDate', 'publication', 'summary', 'doi', 'keywords', 'link', 'pdfLink', 'guid', 'contentFingerprint', 'isRead', 'dateAdded'])
    try {
      const results: Array<RssArticle> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const article: RssArticle = new RssArticle()
        article.id = DBHelper.safeGetLong(resultSet, 'id')
        article.feedId = DBHelper.safeGetLong(resultSet, 'feedId')
        article.title = DBHelper.safeGetString(resultSet, 'title')
        article.author = DBHelper.safeGetString(resultSet, 'author')
        article.publishDate = DBHelper.safeGetString(resultSet, 'publishDate')
        article.publication = DBHelper.safeGetString(resultSet, 'publication')
        article.summary = DBHelper.safeGetString(resultSet, 'summary')
        article.doi = DBHelper.safeGetString(resultSet, 'doi')
        article.keywords = DBHelper.safeGetString(resultSet, 'keywords')
        article.link = DBHelper.safeGetString(resultSet, 'link')
        article.pdfLink = DBHelper.safeGetString(resultSet, 'pdfLink')
        article.guid = DBHelper.safeGetString(resultSet, 'guid')
        article.contentFingerprint = DBHelper.safeGetString(resultSet, 'contentFingerprint')
        article.isRead = DBHelper.safeGetLong(resultSet, 'isRead') === 1
        article.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
        results.push(article)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryArticlesByFeedIdPage(
    feedId: number,
    beforeDateAdded: number,
    beforeId: number,
    limit: number,
    filter: number = 0
  ): Promise<Array<RssArticle>> {
    if (!DBHelper.store || feedId <= 0) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const safeBeforeDate: number = beforeId > 0 ? Math.floor(beforeDateAdded) : Number.MAX_SAFE_INTEGER
    const safeBeforeId: number = beforeId > 0 ? Math.floor(beforeId) : Number.MAX_SAFE_INTEGER
    const sql: string = 'SELECT id, feedId, title, author, publishDate, publication, summary, doi, ' +
      'keywords, link, pdfLink, guid, contentFingerprint, isRead, dateAdded, ' +
      DBHelper.rssDisplayColumns() + ' FROM rss_articles ' +
      'WHERE feedId = ? AND (dateAdded < ? OR (dateAdded = ? AND id < ?)) ' +
      (filter === 1 ? 'AND isRead=0 ' : filter === 2 ? 'AND isFavorite=1 ' : '') +
      'ORDER BY dateAdded DESC, id DESC LIMIT ?'
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      sql, [feedId, safeBeforeDate, safeBeforeDate, safeBeforeId, safeLimit])
    try {
      const results: Array<RssArticle> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const article: RssArticle = new RssArticle()
        article.id = DBHelper.safeGetLong(resultSet, 'id')
        article.feedId = DBHelper.safeGetLong(resultSet, 'feedId')
        article.title = DBHelper.safeGetString(resultSet, 'title')
        article.author = DBHelper.safeGetString(resultSet, 'author')
        article.publishDate = DBHelper.safeGetString(resultSet, 'publishDate')
        article.publication = DBHelper.safeGetString(resultSet, 'publication')
        article.summary = DBHelper.safeGetString(resultSet, 'summary')
        article.doi = DBHelper.safeGetString(resultSet, 'doi')
        article.keywords = DBHelper.safeGetString(resultSet, 'keywords')
        article.link = DBHelper.safeGetString(resultSet, 'link')
        article.pdfLink = DBHelper.safeGetString(resultSet, 'pdfLink')
        article.guid = DBHelper.safeGetString(resultSet, 'guid')
        article.contentFingerprint = DBHelper.safeGetString(resultSet, 'contentFingerprint')
        article.isFavorite = DBHelper.safeGetLong(resultSet, 'isFavorite') === 1
        article.inLibrary = DBHelper.safeGetLong(resultSet, 'inLibrary') === 1
        article.feedTitle = DBHelper.safeGetString(resultSet, 'feedTitle')
        article.isRead = DBHelper.safeGetLong(resultSet, 'isRead') === 1
        article.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
        results.push(article)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Aggregate view query: all feeds' articles in one globally ordered,
   *  keyset-paginated cursor (same columns/mapping/ordering as
   *  queryArticlesByFeedIdPage, without the feedId filter). */
  static async queryAllFeedsArticlesPage(
    beforeDateAdded: number,
    beforeId: number,
    limit: number,
    filter: number = 0
  ): Promise<Array<RssArticle>> {
    if (!DBHelper.store) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const safeBeforeDate: number = beforeId > 0 ? Math.floor(beforeDateAdded) : Number.MAX_SAFE_INTEGER
    const safeBeforeId: number = beforeId > 0 ? Math.floor(beforeId) : Number.MAX_SAFE_INTEGER
    const sql: string = 'SELECT id, feedId, title, author, publishDate, publication, summary, doi, ' +
      'keywords, link, pdfLink, guid, contentFingerprint, isRead, dateAdded, ' +
      DBHelper.rssDisplayColumns() + ' FROM rss_articles ' +
      'WHERE (dateAdded < ? OR (dateAdded = ? AND id < ?)) ' +
      (filter === 1 ? 'AND isRead=0 ' : filter === 2 ? 'AND isFavorite=1 ' : '') +
      'ORDER BY dateAdded DESC, id DESC LIMIT ?'
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      sql, [safeBeforeDate, safeBeforeDate, safeBeforeId, safeLimit])
    try {
      const results: Array<RssArticle> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const article: RssArticle = new RssArticle()
        article.id = DBHelper.safeGetLong(resultSet, 'id')
        article.feedId = DBHelper.safeGetLong(resultSet, 'feedId')
        article.title = DBHelper.safeGetString(resultSet, 'title')
        article.author = DBHelper.safeGetString(resultSet, 'author')
        article.publishDate = DBHelper.safeGetString(resultSet, 'publishDate')
        article.publication = DBHelper.safeGetString(resultSet, 'publication')
        article.summary = DBHelper.safeGetString(resultSet, 'summary')
        article.doi = DBHelper.safeGetString(resultSet, 'doi')
        article.keywords = DBHelper.safeGetString(resultSet, 'keywords')
        article.link = DBHelper.safeGetString(resultSet, 'link')
        article.pdfLink = DBHelper.safeGetString(resultSet, 'pdfLink')
        article.guid = DBHelper.safeGetString(resultSet, 'guid')
        article.contentFingerprint = DBHelper.safeGetString(resultSet, 'contentFingerprint')
        article.isFavorite = DBHelper.safeGetLong(resultSet, 'isFavorite') === 1
        article.inLibrary = DBHelper.safeGetLong(resultSet, 'inLibrary') === 1
        article.feedTitle = DBHelper.safeGetString(resultSet, 'feedTitle')
        article.isRead = DBHelper.safeGetLong(resultSet, 'isRead') === 1
        article.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
        results.push(article)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryArticleCountByFeedId(feedId: number): Promise<number> {
    if (!DBHelper.store || feedId <= 0) return 0
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT COUNT(*) AS cnt FROM rss_articles WHERE feedId = ?', [feedId])
    try {
      return DBHelper.safeGoToNextRow(resultSet) ? DBHelper.safeGetLong(resultSet, 'cnt') : 0
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  private static rssDisplayColumns(): string {
    return DBHelper.rssFavoriteSql() + ' AS isFavorite, ' +
      '(SELECT title FROM rss_feeds f WHERE f.id=rss_articles.feedId) AS feedTitle, ' +
      "CASE WHEN trim(rss_articles.doi)<>'' THEN EXISTS (SELECT 1 FROM local_articles WHERE deletedAt=0 AND " +
      DBHelper.doiColumn() + '=' + DBHelper.doiColumn('rss_articles.doi') + ') ELSE ' +
      DBHelper.rssLinkOwnerSql() + ' IS NOT NULL END AS inLibrary'
  }

  // Smart import can resolve a publisher or PDF address to a different canonical URL.
  // Match the actual imported owner first. Both records may have been replaced since.
  private static rssLinkOwnerSql(): string {
    return "coalesce((SELECT l.id FROM citeora_app_metadata m JOIN local_articles l " +
      "ON l.id=CAST(m.metadataValue AS INTEGER) WHERE m.metadataKey='rssImport:'||rss_articles.id " +
      "AND l.deletedAt=0 AND m.metadataValue=l.id||':'||l.dateAdded||':'||rss_articles.feedId||':'||rss_articles.dateAdded)," +
      "(SELECT id FROM local_articles WHERE deletedAt=0 AND link<>'' AND " +
      "link=coalesce(nullif(trim(rss_articles.link),''),trim(rss_articles.pdfLink)) LIMIT 1))"
  }

  static async rssLinkOwner(row: RssArticle): Promise<number> {
    const result = await DBHelper.safeQuerySql('SELECT ' + DBHelper.rssLinkOwnerSql() +
      " AS owner FROM rss_articles WHERE id=? AND feedId=? AND dateAdded=? AND trim(doi)=''",
      [row.id, row.feedId, row.dateAdded])
    try {
      return DBHelper.safeGoToNextRow(result) ? DBHelper.safeGetLong(result, 'owner') : 0
    } finally {
      DBHelper.safeClose(result)
    }
  }

  static async rememberRssImport(row: RssArticle, itemId: number): Promise<void> {
    if (itemId <= 0 || !row.id || row.doi.trim()) return
    await DBHelper.safeExecuteSql(
      "INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) " +
      "SELECT 'rssImport:'||a.id,l.id||':'||l.dateAdded||':'||a.feedId||':'||a.dateAdded " +
      "FROM rss_articles a JOIN local_articles l ON l.id=? AND l.deletedAt=0 " +
      "WHERE a.id=? AND a.feedId=? AND a.dateAdded=? AND trim(a.doi)='' " +
      "AND coalesce(nullif(trim(a.link),''),trim(a.pdfLink))=?",
      [itemId, row.id, row.feedId, row.dateAdded, row.link.trim() || row.pdfLink.trim()])
  }

  private static rssFavoriteSql(): string {
    return "EXISTS (SELECT 1 FROM citeora_app_metadata m WHERE m.metadataKey='rssFav:'||rss_articles.id " +
      "AND m.metadataValue=rss_articles.feedId||':'||rss_articles.dateAdded)"
  }

  static async favoriteRss(row: RssArticle, value: boolean): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const current = await DBHelper.queryArticleById(row.id)
      if (!current || current.feedId !== row.feedId || current.dateAdded !== row.dateAdded) throw new Error('rss_stale')
      const key = 'rssFav:' + row.id
      if (value) {
        await DBHelper.executeSqlUnlocked('INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
          [key, row.feedId + ':' + row.dateAdded])
      } else {
        await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', [key])
      }
    })
  }

  static async queryArticleById(id: number): Promise<RssArticle | null> {
    if (!DBHelper.store) return null
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT *, ' + DBHelper.rssDisplayColumns() + ' FROM rss_articles WHERE id=?', [id])
    try {
      let result: RssArticle | null = null
      if (DBHelper.safeGoToNextRow(resultSet)) {
        result = new RssArticle()
        result.isFavorite = DBHelper.safeGetLong(resultSet, 'isFavorite') === 1
        result.inLibrary = DBHelper.safeGetLong(resultSet, 'inLibrary') === 1
        result.feedTitle = DBHelper.safeGetString(resultSet, 'feedTitle')
        result.id = DBHelper.safeGetLong(resultSet, 'id')
        result.feedId = DBHelper.safeGetLong(resultSet, 'feedId')
        result.title = DBHelper.safeGetString(resultSet, 'title')
        result.author = DBHelper.safeGetString(resultSet, 'author')
        result.publishDate = DBHelper.safeGetString(resultSet, 'publishDate')
        result.publication = DBHelper.safeGetString(resultSet, 'publication')
        result.summary = DBHelper.safeGetString(resultSet, 'summary')
        result.doi = DBHelper.safeGetString(resultSet, 'doi')
        result.keywords = DBHelper.safeGetString(resultSet, 'keywords')
        result.link = DBHelper.safeGetString(resultSet, 'link')
        result.pdfLink = DBHelper.safeGetString(resultSet, 'pdfLink')
        result.guid = DBHelper.safeGetString(resultSet, 'guid')
        result.contentFingerprint = DBHelper.safeGetString(resultSet, 'contentFingerprint')
        result.isRead = DBHelper.safeGetLong(resultSet, 'isRead') === 1
        result.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
      }
      return result
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async rssCounts(feedId: number): Promise<number[]> {
    const rows = await DBHelper.safeQuerySql("SELECT count(*) AS total, sum(isRead=0) AS unread, " +
      "sum(" + DBHelper.rssFavoriteSql() + ") AS saved FROM rss_articles WHERE (?=0 OR feedId=?)", [feedId, feedId])
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return [0, 0, 0]
      return [DBHelper.safeGetLong(rows, 'total'), DBHelper.safeGetLong(rows, 'unread'),
        DBHelper.safeGetLong(rows, 'saved')]
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async rssReadStamps(read: boolean = false, ids?: number[]): Promise<RssReadStamp[]> {
    const rows = await DBHelper.safeQuerySql(
      'SELECT id,feedId,dateAdded,readModifiedAt,' + DBHelper.rssFavoriteSql() +
      ' AS saved FROM rss_articles WHERE isRead=?' + (ids ? ' AND id IN (' + ids.map(() => '?').join(',') + ')' : ''),
      [read ? 1 : 0, ...(ids ?? [])])
    const stamps: RssReadStamp[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        stamps.push({ id: DBHelper.safeGetLong(rows, 'id'), feedId: DBHelper.safeGetLong(rows, 'feedId'),
          added: DBHelper.safeGetLong(rows, 'dateAdded'), clock: DBHelper.safeGetLong(rows, 'readModifiedAt'),
          favorite: DBHelper.safeGetLong(rows, 'saved') === 1 })
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    return stamps
  }

  // Match the preview under the writer lock. The undo receipt contains only
  // the revisions this operation wrote, never an entire feed or a live filter.
  static async applyRssReadSelection(snapshots: RssReadStamp[], read: boolean,
    favoritesOnly: boolean = false): Promise<RssReadStamp[]> {
    const receipt: RssReadStamp[] = []
    if (!snapshots.length) return receipt
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      for (let start = 0; start < snapshots.length; start += 350) {
        const batch = snapshots.slice(start, start + 350)
        const pending = new Map<number, RssReadStamp>()
        batch.forEach((stamp: RssReadStamp): void => { pending.set(stamp.id, stamp) })
        const current = await DBHelper.rssReadStamps(!read, batch.map((stamp: RssReadStamp) => stamp.id))
        const ids: number[] = []
        for (const row of current) {
          const expected = pending.get(row.id)
          if (expected && row.added === expected.added && row.feedId === expected.feedId &&
            row.clock === expected.clock && (!favoritesOnly || row.favorite)) ids.push(row.id)
        }
        if (!ids.length) continue
        await DBHelper.writeRssReadUnlocked(0, 0, read, ids)
        const changed = await DBHelper.rssReadStamps(read, ids)
        for (const row of changed) receipt.push(row)
      }
    })
    if (receipt.length) DBHelper.notifyLibraryChangedForSync()
    return receipt
  }

  static async updateArticleReadStatus(id: number, isRead: boolean): Promise<void> {
    if (id > 0) await DBHelper.writeRssReadState(id, 0, isRead)
  }

  static async markAllReadByFeedId(feedId: number): Promise<void> {
    if (feedId > 0) await DBHelper.writeRssReadState(0, feedId, true)
  }

  static async markAllRssArticlesRead(): Promise<void> {
    await DBHelper.writeRssReadState(0, 0, true)
  }

  private static async writeRssReadState(articleId: number, feedId: number, read: boolean): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const boundary: RssReadBoundary = { firstArticle: -1, lastPending: -1, previouslyRead: new Set<number>() }
    if (articleId === 0) DBHelper.rssReadBoundaries.add(boundary)
    try {
      const changed = await DBHelper.runTransaction<boolean>(() =>
        DBHelper.writeRssReadUnlocked(articleId, feedId, read, undefined, boundary))
      if (changed) DBHelper.notifyLibraryChangedForSync()
    } finally {
      DBHelper.rssReadBoundaries.delete(boundary)
    }
  }

  private static async writeRssReadUnlocked(articleId: number, feedId: number, read: boolean,
    ids?: number[], boundary?: RssReadBoundary): Promise<boolean> {
    const now: number = Date.now()
    const where: string = articleId > 0 ? ' AND id = ?' : feedId > 0 ? ' AND feedId = ?' : ''
    const values: number[] = [read ? 1 : 0, now, DBHelper.MAX_RSS_CLOCK]
    const scope: number[] = [read ? 1 : 0]
    if (where.length > 0) scope.push(articleId > 0 ? articleId : feedId)
    // Include a temporarily hidden choice in the clock floor. A peer can
    // have a faster clock than this device, even after a subscription reset.
    const deferredMatch = (table: string): string =>
      'd.feedId=' + table + '.feedId AND d.articleKey ' + (table === 'rss_articles' ?
        'IN (rss_articles.guid,rss_articles.contentFingerprint,' + DBHelper.RSS_READ_KEY_SQL + ')' :
        '=rss_pending_reads.articleKey')
    const readClock = (table: string): string => {
      const reset: string = 'SELECT r.resetAt + 1 AS floor FROM rss_feeds AS f ' +
        'JOIN feed_revisions AS r ON r.url = f.url WHERE r.active = 1 AND r.resetAt<=? AND f.id = ' + table + '.feedId'
      if (table === 'rss_deferred_reads') return DBHelper.nextRssClockSql('readModifiedAt', reset)
      return DBHelper.nextRssClockSql('readModifiedAt', 'SELECT max(floor) FROM (' + reset +
        ' UNION ALL SELECT d.readModifiedAt+1 AS floor FROM rss_deferred_reads AS d WHERE ' + deferredMatch(table) + ')')
    }
    const needsChange = (table: string): string =>
      ' WHERE (isRead <> ? OR EXISTS (SELECT 1 FROM rss_deferred_reads AS d WHERE ' + deferredMatch(table) +
      ' AND d.isRead<>' + table + '.isRead AND d.readModifiedAt>=' + table + '.readModifiedAt))' + where
    const bulk: boolean = articleId === 0 && read && !ids
    const liveArgs: number[] = scope.slice()
    let liveWhere: string = needsChange('rss_articles')
    if (ids) {
      liveWhere += ' AND id IN (' + DBHelper.buildBoundPlaceholders(ids.length) + ')'
      liveArgs.push(...ids)
    } else if (boundary && boundary.firstArticle > 0) {
      liveWhere += ' AND id < ?'
      liveArgs.push(boundary.firstArticle)
    }
    if (bulk && boundary && boundary.previouslyRead.size) {
      // These local integer IDs were read when the user clicked. An
      // incoming unread in an overlapping merge must remain visible.
      const skip = Array.from(boundary.previouslyRead).filter((id: number): boolean => Number.isSafeInteger(id))
      if (skip.length) liveWhere += ' AND id NOT IN (' + skip.join(',') + ')'
    }
    const pendingArgs: number[] = scope.slice()
    let pendingWhere: string = needsChange('rss_pending_reads')
    if (boundary && boundary.lastPending >= 0) {
      pendingWhere += ' AND rowid <= ?'
      pendingArgs.push(boundary.lastPending)
    }
    const deferredWhere: string = ' WHERE isRead<>?' + where +
      ' AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.feedId=rss_deferred_reads.feedId ' +
      "AND rss_deferred_reads.articleKey IN (a.guid,a.contentFingerprint,CASE WHEN a.guid='' THEN " +
      "char(31)||'rssread:'||a.contentFingerprint||':'||trim(a.link) END))" +
      ' AND NOT EXISTS (SELECT 1 FROM rss_pending_reads p WHERE p.feedId=rss_deferred_reads.feedId ' +
      'AND p.articleKey=rss_deferred_reads.articleKey)'
    const feeds: number[] = []
    if (!ids) {
      // Use exactly the update predicates under the same writer lock. A
      // pooled reader cannot reliably report another connection's changes().
      const matches = 'SELECT feedId FROM rss_articles' + liveWhere + (bulk ?
        ' UNION ALL SELECT feedId FROM rss_pending_reads' + pendingWhere +
        ' UNION ALL SELECT feedId FROM rss_deferred_reads' + deferredWhere : '')
      const changed = await DBHelper.safeQuerySql(where ? matches + ' LIMIT 1' :
        'SELECT DISTINCT feedId FROM (' + matches + ')', bulk ? liveArgs.concat(pendingArgs, scope) : liveArgs)
      try {
        while (DBHelper.safeGoToNextRow(changed)) feeds.push(DBHelper.safeGetLong(changed, 'feedId'))
      } finally {
        DBHelper.safeClose(changed)
      }
      if (!feeds.length) return false
    }
    await DBHelper.executeSqlUnlocked(
      'UPDATE rss_articles SET isRead = ?, readModifiedAt = ' + readClock('rss_articles') + liveWhere,
      values.concat(liveArgs))
    if (bulk) {
      // Legacy ownership markers include the exact edit clock. Carry
      // them forward only for the choices this bulk edit supersedes.
      for (const table of ['rss_pending_reads', 'rss_deferred_reads']) {
        await DBHelper.executeSqlUnlocked(
          'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
          'SELECT feedId,?||articleKey||char(31)||cast(' + readClock(table) + " AS INTEGER)||':1',? FROM " + table +
          (table === 'rss_deferred_reads' ? deferredWhere : pendingWhere) +
          " AND substr(articleKey,1,1)<>char(31)" +
          ' AND EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=' + table + '.feedId ' +
          'AND s.identityKey=?||' + table + '.articleKey||char(31)||' + table +
          ".readModifiedAt||':'||" + table + '.isRead)',
          [DBHelper.RSS_LEGACY_GUID, now, DBHelper.MAX_RSS_CLOCK, now,
            ...(table === 'rss_deferred_reads' ? scope : pendingArgs), DBHelper.RSS_LEGACY_GUID])
      }
      await DBHelper.executeSqlUnlocked(
        'UPDATE rss_pending_reads SET isRead = ?, readModifiedAt = ' + readClock('rss_pending_reads') +
        pendingWhere, values.concat(pendingArgs))
      // A pending item without a visible row stays private until the
      // correction arrives. Equal read choices can collapse to one row.
      await DBHelper.executeSqlUnlocked(
        'UPDATE OR REPLACE rss_deferred_reads SET isRead=?, readModifiedAt=' + readClock('rss_deferred_reads') +
        deferredWhere, values.concat(scope))
    }
    if (ids) {
      await DBHelper.executeSqlUnlocked('UPDATE rss_feeds SET dateModified=? WHERE id IN (' +
        'SELECT DISTINCT feedId FROM rss_articles WHERE id IN (' + ids.map(() => '?').join(',') + '))', [now, ...ids])
    } else {
      for (let start = 0; start < feeds.length; start += 350) {
        const batch = feeds.slice(start, start + 350)
        await DBHelper.executeSqlUnlocked('UPDATE rss_feeds SET dateModified = ? WHERE id IN (' +
          DBHelper.buildBoundPlaceholders(batch.length) + ')', [now, ...batch])
      }
    }
    return true
  }

  /** A full archive distinguishes explicit unreads from articles this device never opened. */
  static async exportReadState(feedId: number, state: ArchiveReadState, sinceMs: number): Promise<void> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      // Local row numbers and delivery order differ across devices. Order
      // the union by the exact key serialized alongside each clock.
      // A URL edit may race an export that enumerated feeds earlier.
      // Older versions accepted clocks outside the Date range. Export
      // their choice with the first tick in this registration, never a
      // moving wall clock that could override newer explicit peer choices.
      "SELECT articleKey, isRead, CASE WHEN typeof(readModifiedAt)='integer' AND readModifiedAt BETWEEN 0 AND ? THEN readModifiedAt " +
      'ELSE coalesce((SELECT resetAt+1 FROM feed_revisions WHERE url=? AND active=1 AND resetAt>=0 AND resetAt<?),1) ' +
      'END AS readModifiedAt FROM (' +
      // New GUID-less reads carry their own link from the first export.
      // A relay cannot infer it from another paper's matching title.
      "SELECT coalesce(nullif(guid,'')," + SQL_RSS_OPAQUE + ',' + rssLiveDoiKeySql('') +
      ",CASE WHEN guid='' AND contentFingerprint<>'' AND substr(contentFingerprint,1,1)<>char(31) " +
      "AND trim(link)<>'' AND EXISTS (SELECT 1 FROM rss_seen_articles m WHERE m.feedId=a.feedId " +
      "AND m.identityKey=char(31)||'link:'||trim(link)) THEN char(31)||'rssread:'||contentFingerprint||':'||trim(link) " +
      'ELSE contentFingerprint END) AS articleKey, isRead, readModifiedAt ' +
      "FROM rss_articles a WHERE feedId = ? AND (isRead = 1 OR readModifiedAt > 0) AND NOT EXISTS (" +
      "SELECT 1 FROM rss_seen_articles h WHERE h.feedId=a.feedId AND h.identityKey=char(31)||'rdfprivate:held:'||a.guid) " +
      "AND (guid='' OR " +
      rssLiveDoiKeySql('a.') + ' IS NULL OR NOT ' + DBHelper.RSS_VERIFIED_OWNER_SQL + ') UNION ALL ' +
      // Retain the v14 DOI key for peers with a DOI. Its companion carries
      // the URL digest for receivers still waiting for that publisher edit.
      'SELECT ' + DBHelper.RSS_WITNESS_SQL + ',isRead,readModifiedAt ' +
      "FROM rss_articles a WHERE feedId=? AND (trim(doi)<>'' OR readDoiKey<>'') AND trim(link)<>'' " +
      "AND (isRead=1 OR readModifiedAt>0) UNION ALL " +
      // Rebuild this proof from a live owner even after the 180-day
      // housekeeping pass drops the originally received proof.
      "SELECT char(31)||'rssurl:'||" + rssLiveDoiKeySql('a.') + "||char(31)||char(31)||'guid:'||" +
      "CASE WHEN scoped=1 THEN '' ELSE guid END,isRead,readModifiedAt FROM rss_articles a " +
      "CROSS JOIN (SELECT 0 AS scoped UNION ALL SELECT 1) WHERE feedId=? AND guid<>'' AND " +
      '(isRead=1 OR readModifiedAt>0) AND (scoped=0 OR ' + DBHelper.RSS_VERIFIED_OWNER_SQL + ') UNION ALL ' +
      "SELECT s.identityKey,p.isRead,p.readModifiedAt FROM rss_seen_articles s JOIN (" +
      "SELECT feedId,articleKey,isRead,readModifiedAt FROM rss_pending_reads WHERE feedId=? UNION " +
      // Consuming a pending choice must not discard the other links
      // witnessed for the same DOI (for example different tracking URLs).
      'SELECT feedId,' + rssLiveDoiKeySql('a.') + ',isRead,readModifiedAt FROM rss_articles a ' +
      "WHERE feedId=? AND (isRead=1 OR readModifiedAt>0) AND (guid='' OR " + DBHelper.RSS_VERIFIED_OWNER_SQL + ') UNION ' +
      'SELECT k.feedId,' + SQL_RETIRED_DOI_KEY + ',p.isRead,p.readModifiedAt ' +
      'FROM rss_rdf_keys k JOIN rss_pending_reads p ON p.feedId=k.feedId AND p.articleKey=k.articleKey ' +
      "WHERE k.feedId=? AND (k.doi<>'' OR k.readDoiKey<>'') AND substr(k.articleKey,1,1)<>char(31) " +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=k.articleId)) p ' +
      "ON p.feedId=s.feedId AND p.articleKey=char(31)||'rssdoi:'||substr(s.identityKey,length(char(31)||'rssproof:')+66) " +
      "WHERE s.feedId=? AND s.identityKey LIKE char(31)||'rssproof:%' UNION ALL " +
      'SELECT ' + rssLiveDoiKeySql('') + ' AS articleKey,isRead,readModifiedAt FROM rss_articles ' +
      "WHERE feedId=? AND guid<>'' AND (doi<>'' OR readDoiKey<>'') AND (isRead=1 OR readModifiedAt>0) UNION ALL " +
      // The publisher may continue advertising an expired GUID longer
      // than its original proof survives. Rebuild both scope digests from
      // the retained owner, just as for a live verified article.
      'SELECT DISTINCT CASE WHEN variant=0 THEN ' + SQL_RETIRED_DOI_KEY +
      " ELSE char(31)||'rssurl:'||" + SQL_RETIRED_DOI_KEY +
      "||char(31)||char(31)||'guid:'||CASE WHEN variant=1 THEN k.articleKey ELSE '' END END AS articleKey," +
      'p.isRead,p.readModifiedAt ' +
      'FROM rss_rdf_keys k JOIN rss_pending_reads p ON p.feedId=k.feedId AND p.articleKey=k.articleKey ' +
      'CROSS JOIN (SELECT 0 AS variant UNION ALL SELECT 1 UNION ALL SELECT 2) ' +
      "WHERE k.feedId=? AND (k.doi<>'' OR k.readDoiKey<>'') AND substr(k.articleKey,1,1)<>char(31) " +
      'AND (variant<>2 OR EXISTS (SELECT 1 FROM rss_seen_articles v WHERE v.feedId=k.feedId ' +
      "AND v.identityKey=char(31)||'rdfprivate:verified:'||k.articleId)) " +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=k.articleId) UNION ALL ' +
      'SELECT x.articleKey,a.isRead,a.readModifiedAt FROM rss_guid_aliases x JOIN rss_articles a ' +
      'ON a.id=x.articleId AND a.feedId=x.feedId WHERE x.feedId=? AND (a.isRead=1 OR a.readModifiedAt>0) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_seen_articles h WHERE h.feedId=x.feedId AND h.identityKey IN ' +
      "(char(31)||'rdfprivate:held:'||x.articleKey,char(31)||'rdfprivate:held:'||a.guid)) " +
      'AND (' + rssLiveDoiKeySql('a.') + ' IS NULL OR NOT ' + DBHelper.RSS_VERIFIED_OWNER_SQL + ') ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles r WHERE r.feedId=x.feedId AND r.guid=x.articleKey) UNION ALL ' +
      // Emit exact aliases as well as the normalized scoped key. A
      // mixed-version relay may understand just one of these forms.
      "SELECT p.articleKey||char(31)||substr(s.identityKey,length(char(31)||'rdfprivate:web:')+1,64)," +
      'p.isRead,p.readModifiedAt FROM rss_seen_articles s JOIN rss_pending_reads p ON p.feedId=s.feedId ' +
      "AND p.articleKey=substr(s.identityKey,length(char(31)||'rdfprivate:web:')+66) " +
      "WHERE s.feedId=? AND s.identityKey LIKE char(31)||'rdfprivate:web:%' UNION ALL " +
      // Retention also precedes a first sync. Reconstruct the one
      // witnessed URL only for a choice already present at eviction.
      'SELECT coalesce((SELECT ' +
      "char(31)||'rssread:'||substr(min(m.identityKey),length(char(31)||'rdflink:')+1) " +
      'FROM rss_seen_articles m JOIN rss_seen_articles f ON f.feedId=m.feedId AND f.identityKey=p.articleKey ' +
      "JOIN rss_seen_articles l ON l.feedId=m.feedId AND l.identityKey=char(31)||'link:'||" +
      "substr(m.identityKey,length(char(31)||'rdflink:'||p.articleKey||':')+1) " +
      "WHERE m.feedId=p.feedId AND substr(p.articleKey,1,1)<>char(31) AND m.identityKey>=char(31)||'rdflink:'||p.articleKey||':' " +
      "AND m.identityKey<char(31)||'rdflink:'||p.articleKey||';' AND m.retainedAt>0 " +
      'AND f.retainedAt=m.retainedAt AND l.retainedAt=m.retainedAt AND m.retainedAt>=p.readModifiedAt ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_rdf_keys k WHERE k.feedId=p.feedId AND k.articleKey=p.articleKey) ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_pending_reads q WHERE q.feedId=p.feedId AND ' +
      "q.articleKey=char(31)||'rssread:'||substr(m.identityKey,length(char(31)||'rdflink:')+1)) HAVING count(*)=1), " +
      'p.articleKey) AS articleKey,p.isRead,p.readModifiedAt FROM rss_pending_reads p WHERE p.feedId = ? ' +
      'AND NOT EXISTS (SELECT 1 FROM rss_seen_articles h WHERE h.feedId=p.feedId AND ' +
      "h.identityKey=char(31)||'rdfprivate:held:'||p.articleKey) " +
      'AND NOT EXISTS (SELECT 1 FROM rss_rdf_keys k JOIN rss_seen_articles v ON v.feedId=k.feedId AND ' +
      "v.identityKey=char(31)||'rdfprivate:verified:'||k.articleId WHERE k.feedId=p.feedId " +
      'AND k.articleKey=p.articleKey AND ' + SQL_RETIRED_DOI_KEY + ' IS NOT NULL)) ' +
      'WHERE EXISTS (SELECT 1 FROM rss_feeds WHERE id = ? AND url = ?) ' +
      'ORDER BY articleKey, readModifiedAt, isRead', [DBHelper.MAX_RSS_CLOCK, state.feedUrl, DBHelper.MAX_RSS_CLOCK,
        feedId, feedId, feedId, feedId, feedId, feedId, feedId, feedId, feedId, feedId, feedId, feedId, feedId, state.feedUrl])
    const addedAt: number[] = []
    const removedAt: number[] = []
    const relayEvidence: string[] = []
    const proofs: Set<string> = new Set<string>()
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        let key: string = DBHelper.rssArchiveKey(DBHelper.safeGetString(rows, 'articleKey'))
        const stamp: number = DBHelper.safeGetLong(rows, 'readModifiedAt')
        if (!key || key.startsWith(DBHelper.RSS_PRIVATE_KEY) || (sinceMs > 0 && stamp > 0 && stamp <= sinceMs)) continue
        if (key.startsWith(DBHelper.RSS_GUID_KEY)) {
          // A legacy receiver recognizes the exact scoped key only.
          // Send the web digest separately for newer unloaded relays.
          const split: number = key.indexOf('\u001f', 1)
          if (split > 0) {
            const start: number = DBHelper.RSS_GUID_KEY.length
            const web: string = key.substring(start, start + 64)
            key = DBHelper.RSS_GUID_KEY + key.substring(split + 1) + key.substring(start + 64, split)
            relayEvidence.push(Sha256Compat.hashSmallStringSync('\u001fguid-web:' + key) + ':' + web)
          }
        }
        if (key.startsWith(DBHelper.RSS_PROOF_KEY)) {
          const identity: string = key + '\u001f' + stamp + ':' + DBHelper.safeGetLong(rows, 'isRead')
          if (proofs.has(identity)) continue
          proofs.add(identity)
        }
        if (DBHelper.safeGetLong(rows, 'isRead') === 1) {
          state.addedKeys.push(key)
          addedAt.push(stamp)
        } else {
          state.removedKeys.push(key)
          removedAt.push(stamp)
        }
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    // Live witnesses are hashed after the SQL sort, retained ones before
    // it. Keep archive order and each clock stable across that boundary.
    DBHelper.orderRssProofs(state.addedKeys, addedAt)
    DBHelper.orderRssProofs(state.removedKeys, removedAt)
    state.addedAt = addedAt
    state.removedAt = removedAt
    if (relayEvidence.length > 0) state.guidEvidence = relayEvidence.sort()
    await DBHelper.exportGuidEvidence(feedId, state)
  }

  private static orderRssProofs(keys: string[], clocks: number[]): void {
    const positions: number[] = []
    for (let i: number = 0; i < keys.length; i++) {
      if (keys[i].startsWith(DBHelper.RSS_PROOF_KEY)) positions.push(i)
    }
    if (positions.length < 2) return
    const order: number[] = positions.slice().sort((a: number, b: number): number =>
      keys[a] === keys[b] ? clocks[a] - clocks[b] : (keys[a] < keys[b] ? -1 : 1))
    const sorted: string[] = order.map((i: number): string => keys[i])
    const stamps: number[] = order.map((i: number): number => clocks[i])
    for (let i: number = 0; i < positions.length; i++) {
      keys[positions[i]] = sorted[i]
      clocks[positions[i]] = stamps[i]
    }
  }

  // The original low-level eviction API expires cache entries by arrival.
  // Interactive retention uses the last read transition, including a
  // timestamp received from another device before the first local download.
  static async cleanupExpiredArticles(feedId: number, unreadRetentionDays: number, readRetentionDays: number,
    basis: 'arrival' | 'read' = 'arrival'): Promise<boolean> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    return DBHelper.runTransaction<boolean>(() =>
      DBHelper.expireRssUnlocked(feedId, unreadRetentionDays, readRetentionDays, basis))
  }

  private static async expireRssUnlocked(feedId: number, unreadRetentionDays: number, readRetentionDays: number,
    basis: 'arrival' | 'read'): Promise<boolean> {
    const nowMs = Date.now()
    // Invalid legacy settings must not turn a retention pass into a purge.
    const cutoff = (days: number): number =>
      Number.isSafeInteger(days) && days >= 1 && days <= 365 ? nowMs - days * 86400000 : 0
    const unreadCutoff = cutoff(unreadRetentionDays)
    const readCutoff = cutoff(readRetentionDays)
    if (!unreadCutoff && !readCutoff) return false
    // Untimed legacy rows and logical clocks advanced by a fast peer need a
    // local start. Scope it to this exact read so another article (or the
    // next read after an explicit unread) gets its own full period.
    const localKey = "'rssUndated:'||rss_articles.feedId||':'||rss_articles.id||':'||"
    if (basis === 'read' && readCutoff > 0) {
      await DBHelper.executeSqlUnlocked(
        'INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) SELECT ' + localKey + 'readModifiedAt,? ' +
        'FROM rss_articles WHERE feedId=? AND isRead=1 AND ((coalesce(dateAdded,0)<=0 AND ' +
        'readModifiedAt<1000000000000) OR readModifiedAt>?) AND ' +
        'EXISTS (SELECT 1 FROM rss_feeds WHERE id=? AND readRetentionDays=? AND unreadRetentionDays=?)',
        [nowMs.toString(), feedId, nowMs + 60000, feedId, readRetentionDays, unreadRetentionDays])
    }
    // Very old snapshots used sequence numbers (including 1) instead of a
    // UTC millisecond timestamp. Fall back to delivery for those rows.
    const readTime = (prefix: string): string => {
      if (basis === 'arrival') return 'dateAdded'
      const clock = prefix + 'readModifiedAt'
      return 'coalesce((SELECT CAST(metadataValue AS INTEGER) FROM citeora_app_metadata WHERE metadataKey=' +
        localKey + clock + "), CASE WHEN typeof(" + clock + ")='integer' AND " + clock +
        '>=1000000000000 THEN ' + clock + ' ELSE dateAdded END)'
    }
    // A provisional reset makes a read row look unread. Keep it until
    // both policies expire or the user makes a new explicit choice.
    const filter: string = ' WHERE feedId = ? AND ((isRead=0 AND dateAdded BETWEEN 1 AND ?) OR ' +
      '(isRead=1 AND ' + readTime('') + ' BETWEEN 1 AND ?)) AND NOT ' + DBHelper.rssFavoriteSql() +
      ' AND (isRead<>0 OR readModifiedAt<>0 OR NOT EXISTS (SELECT 1 FROM rss_deferred_reads d ' +
      'WHERE d.feedId=rss_articles.feedId AND d.isRead=1 AND ' + readTime('d.') + '>? ' +
      'AND d.articleKey IN (rss_articles.guid,rss_articles.contentFingerprint,' + DBHelper.RSS_READ_KEY_SQL + '))) ' +
      'AND EXISTS (SELECT 1 FROM rss_feeds WHERE id = ? AND unreadRetentionDays = ? AND readRetentionDays = ?)'
    const args: number[] = [feedId, unreadCutoff, readCutoff, readCutoff, feedId, unreadRetentionDays, readRetentionDays]
    // Most passes have nothing to evict. Avoid rebuilding identity and
    // synchronization evidence for an empty set.
    const due = await DBHelper.safeQuerySql('SELECT 1 FROM rss_articles' + filter + ' LIMIT 1', args)
    try {
      if (!DBHelper.safeGoToNextRow(due)) return false
    } finally {
      DBHelper.safeClose(due)
    }
    const key: string = DBHelper.expiredReadClockKey(feedId)
    // Older versions could lose the seen marker during a reset or a
    // partial insert. This is the last chance to recover the identity.
    await DBHelper.rememberCachedRssUnlocked(filter, args)
    // Remember the original key even if the publisher has not yet
    // changed protocols. A first rotation can arrive after eviction.
    await DBHelper.executeSqlUnlocked(
      'WITH expired AS (SELECT id,feedId,trim(guid) AS guid,lower(trim(doi)) AS doi,readDoiKey,' +
      "CASE WHEN trim(doi)='' OR trim(contentFingerprint)='' THEN char(31)||title||char(31)||author||char(31)||publishDate " +
      "ELSE trim(contentFingerprint) END AS fp,trim(link) AS link FROM rss_articles" + filter + ') ' +
      'INSERT OR IGNORE INTO rss_rdf_keys(feedId,articleKey,articleId,doi,fingerprint,link,readDoiKey) ' +
      "SELECT feedId,guid,id,doi,fp,link,readDoiKey FROM expired WHERE guid<>'' UNION ALL " +
      'SELECT e.feedId,x.articleKey,e.id,e.doi,e.fp,e.link,e.readDoiKey FROM expired e ' +
      'JOIN rss_guid_aliases x ON x.articleId=e.id AND x.feedId=e.feedId', args)
    // An edit after a provisional reset may outlive the cached row.
    // Keep that choice behind its original barrier so a correction
    // cannot republish the previous value, and a real reset discards it.
    // Start with the expiring rows and look up only their matching
    // deferred keys, even when a whole subscription is provisional.
    const edits: string = 'SELECT id,guid,contentFingerprint,isRead,readModifiedAt,feedId,' +
      DBHelper.RSS_READ_KEY_SQL + ' AS wireKey FROM rss_articles' + filter +
      " AND typeof(readModifiedAt)='integer' AND readModifiedAt BETWEEN 1 AND ?"
    await DBHelper.executeSqlUnlocked(
      'WITH edits AS (' + edits + ') UPDATE OR REPLACE rss_deferred_reads SET (isRead,readModifiedAt)=' +
      '(SELECT isRead,readModifiedAt FROM edits WHERE rss_deferred_reads.articleKey IN (guid,contentFingerprint,wireKey) ' +
      'ORDER BY readModifiedAt DESC,isRead ASC LIMIT 1) WHERE rowid IN (' +
      'SELECT d.rowid FROM edits e CROSS JOIN rss_deferred_reads d WHERE d.feedId=e.feedId ' +
      'AND d.articleKey IN (e.guid,e.contentFingerprint,e.wireKey) AND (e.readModifiedAt>d.readModifiedAt OR ' +
      '(e.readModifiedAt=d.readModifiedAt AND e.isRead<d.isRead)))',
      [...args, DBHelper.MAX_RSS_CLOCK])
    // A first read, or one newer than the suspected removal, has no
    // deferred predecessor. Keep the explicit edit available for export
    // when retention runs before the next sync. Never expose a deferred
    // choice until the registration has been corrected.
    await DBHelper.executeSqlUnlocked(
      'WITH edits AS (' + edits + '), visible AS (SELECT * FROM edits e WHERE NOT EXISTS (' +
      'SELECT 1 FROM rss_deferred_reads d WHERE d.feedId=e.feedId AND d.articleKey IN (e.guid,e.contentFingerprint,e.wireKey))' +
      '), choices AS (SELECT feedId,wireKey AS articleKey,isRead,readModifiedAt ' +
      'FROM visible UNION ALL SELECT e.feedId,x.articleKey,e.isRead,e.readModifiedAt FROM visible e ' +
      'JOIN rss_guid_aliases x ON x.articleId=e.id AND x.feedId=e.feedId WHERE NOT EXISTS (' +
      'SELECT 1 FROM rss_articles a WHERE a.feedId=x.feedId AND a.guid=x.articleKey)) ' +
      'INSERT OR REPLACE INTO rss_pending_reads(feedId,articleKey,isRead,readModifiedAt) ' +
      "SELECT * FROM choices c WHERE articleKey<>'' AND NOT EXISTS (SELECT 1 FROM rss_pending_reads p " +
      'WHERE p.feedId=c.feedId AND p.articleKey=c.articleKey AND (p.readModifiedAt>c.readModifiedAt OR ' +
      '(p.readModifiedAt=c.readModifiedAt AND p.isRead<=c.isRead)))', [...args, DBHelper.MAX_RSS_CLOCK])
    // SQLite allows fractional REAL values in INTEGER columns. Only
    // integer UTC milliseconds can supersede an earlier valid clock.
    const prior: number = await DBHelper.readMetadataVersion(key)
    await DBHelper.executeSqlUnlocked(
      'INSERT OR REPLACE INTO citeora_app_metadata (metadataKey, metadataValue) ' +
      'SELECT ?, CAST(max(readModifiedAt) AS TEXT) FROM rss_articles' + filter +
      " AND typeof(readModifiedAt)='integer' AND readModifiedAt BETWEEN 1 AND ? HAVING max(readModifiedAt)>?",
      [key, ...args, DBHelper.MAX_RSS_CLOCK, DBHelper.validRssClock(prior) ? prior : 0])
    await DBHelper.executeSqlUnlocked('DELETE FROM rss_articles' + filter, args)
    await DBHelper.reconcileRetiredKeysUnlocked(feedId)
    return true
  }

  static async cleanupAllExpiredArticles(basis: 'arrival' | 'read' = 'arrival',
    onFailure?: (id: number, error: Error) => void): Promise<boolean> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
    let changed = false
    for (const feed of feeds) {
      try {
        if (await DBHelper.cleanupExpiredArticles(feed.id, feed.unreadRetentionDays, feed.readRetentionDays, basis)) {
          changed = true
        }
      } catch (e) {
        if (!onFailure) throw e as Error
        onFailure(feed.id, e as Error)
      }
    }
    // Seen-memory housekeeping: identities the feeds stopped serving long
    // ago can never resurrect and only bloat the table; deleted feeds leave
    // orphans behind.
    const cutoff: number = Date.now() - 180 * 86400000
    try {
      await DBHelper.safeExecuteSql(
        "DELETE FROM citeora_app_metadata WHERE metadataKey GLOB 'rssUndated:*' AND metadataKey NOT IN (" +
        "SELECT 'rssUndated:'||feedId||':'||id||':'||readModifiedAt FROM rss_articles WHERE isRead=1)")
      // Discard old exported choices only alongside their expired seen
      // identities. Reads awaiting the very first download have no marker.
      await DBHelper.safeExecuteSql(
        'DELETE FROM rss_pending_reads WHERE readModifiedAt<? AND EXISTS (SELECT 1 FROM rss_seen_articles s ' +
        'WHERE s.feedId=rss_pending_reads.feedId AND s.identityKey=rss_pending_reads.articleKey ' +
        'AND s.lastSeenAt>0 AND s.lastSeenAt<? AND s.retainedAt<?)', [cutoff, cutoff, cutoff])
      // An article may still be awaiting its first download after the
      // ordinary retention window. Keep the scope and original proofs
      // with the pending DOI edit, including relays before that download.
      const proofOwner: string = "CASE WHEN rss_seen_articles.identityKey LIKE char(31)||'rssproof:%' " +
        "THEN char(31)||'rssdoi:'||substr(rss_seen_articles.identityKey,length(char(31)||'rssproof:')+66) " +
        "WHEN rss_seen_articles.identityKey LIKE char(31)||'rdfprivate:web:%' THEN " +
        "substr(rss_seen_articles.identityKey,length(char(31)||'rdfprivate:web:')+66) " +
        "WHEN rss_seen_articles.identityKey LIKE char(31)||'rdfprivate:scope:%' THEN " +
        "substr(rss_seen_articles.identityKey,length(char(31)||'rdfprivate:scope:')+1) END"
      // Keep publisher evidence on the same retention schedule as its
      // GUID. Otherwise a surviving old proof can outlive the observation
      // that superseded it and either block or reverse the correction.
      const observation: string = 'substr(rss_seen_articles.identityKey,CASE WHEN ' +
        "rss_seen_articles.identityKey LIKE char(31)||'rdfprivate:published:%' THEN " +
        "length(char(31)||'rdfprivate:published:'||char(31))+1 ELSE " +
        "length(char(31)||'rdfprivate:replaced:'||char(31))+1 END)"
      const ownerGuid: string = "CASE WHEN rss_seen_articles.identityKey LIKE char(31)||'rdfprivate:held:%' THEN " +
        "substr(rss_seen_articles.identityKey,length(char(31)||'rdfprivate:held:')+1) ELSE substr(" +
        observation + ',instr(' + observation + ',char(31))+1) END'
      const legacyTail: string = "substr(rss_seen_articles.identityKey,length(char(31)||'rdfprivate:legacy-guid:')+1)"
      await DBHelper.safeExecuteSql(
        'DELETE FROM rss_seen_articles WHERE lastSeenAt > 0 AND lastSeenAt < ? AND retainedAt < ? ' +
        "AND (identityKey NOT LIKE char(31)||'rdfprivate:legacy-guid:%' OR NOT EXISTS (" +
        'SELECT 1 FROM rss_pending_reads p WHERE p.feedId=rss_seen_articles.feedId AND p.articleKey=substr(' +
        legacyTail + ',1,instr(' + legacyTail + ',char(31))-1))) ' +
        'AND NOT EXISTS (SELECT 1 FROM rss_pending_reads p WHERE p.feedId=rss_seen_articles.feedId AND p.articleKey=' +
        proofOwner + ' UNION ALL SELECT 1 FROM rss_deferred_reads d WHERE d.feedId=rss_seen_articles.feedId ' +
        'AND d.articleKey=' + proofOwner + ') ' +
        // An expired native article queues its read under the GUID. Keep
        // its original citation digest as long as that edit survives.
        'AND (' + proofOwner + ' IS NULL OR (feedId,' + proofOwner + ') NOT IN (' +
        'SELECT k.feedId,' + SQL_RETIRED_DOI_KEY + ' FROM rss_rdf_keys k WHERE ' + SQL_RETIRED_DOI_KEY + ' IS NOT NULL ' +
        'AND (EXISTS (SELECT 1 FROM rss_pending_reads p WHERE p.feedId=k.feedId AND p.articleKey=k.articleKey) ' +
        'OR EXISTS (SELECT 1 FROM rss_deferred_reads d WHERE d.feedId=k.feedId AND d.articleKey=k.articleKey)))) ' +
        // A feed can retain a live article for 365 days. Its verified
        // DOI still needs the citation proof after ordinary marker expiry.
        "AND ((identityKey NOT LIKE char(31)||'rdfprivate:held:%' AND identityKey NOT LIKE char(31)||'rdfprivate:published:%' " +
        "AND identityKey NOT LIKE char(31)||'rdfprivate:replaced:%') OR NOT EXISTS (SELECT 1 FROM rss_articles a " +
        'WHERE a.feedId=rss_seen_articles.feedId AND a.guid=' + ownerGuid + ' ' +
        'UNION ALL SELECT 1 FROM rss_rdf_keys k WHERE k.feedId=rss_seen_articles.feedId ' +
        'AND k.articleKey=' + ownerGuid + ')) ' +
        "AND (identityKey NOT LIKE char(31)||'rdfprivate:native:%' OR NOT EXISTS (SELECT 1 FROM rss_rdf_keys k " +
        'WHERE k.feedId=rss_seen_articles.feedId AND k.articleId=substr(rss_seen_articles.identityKey,' +
        "length(char(31)||'rdfprivate:native:')+66))) " +
        "AND (identityKey NOT LIKE char(31)||'rdfprivate:verified:%' OR NOT EXISTS (SELECT 1 FROM rss_articles a " +
        'WHERE a.feedId=rss_seen_articles.feedId AND a.id=substr(rss_seen_articles.identityKey,' +
        "length(char(31)||'rdfprivate:verified:')+1) UNION ALL SELECT 1 FROM rss_rdf_keys k " +
        'WHERE k.feedId=rss_seen_articles.feedId AND k.articleId=substr(rss_seen_articles.identityKey,' +
        "length(char(31)||'rdfprivate:verified:')+1))) " +
        "AND (identityKey NOT LIKE char(31)||'rssread:%' OR NOT EXISTS (SELECT 1 FROM rss_articles a " +
        "WHERE a.feedId=rss_seen_articles.feedId AND a.guid='' AND rss_seen_articles.identityKey=" +
        "char(31)||'rssread:'||a.contentFingerprint||':'||trim(a.link)))", [cutoff, cutoff])
      await DBHelper.safeExecuteSql(
        'DELETE FROM rss_seen_articles WHERE feedId NOT IN (SELECT id FROM rss_feeds)')
      await DBHelper.safeExecuteSql(
        'DELETE FROM rss_rdf_keys WHERE NOT EXISTS (SELECT 1 FROM rss_seen_articles s ' +
        'WHERE s.feedId=rss_rdf_keys.feedId AND s.identityKey=rss_rdf_keys.articleKey) ' +
        'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=rss_rdf_keys.articleId)')
    } catch (pruneError) {
      hilog.warn(DOMAIN, TAG, `seen-memory prune failed: ${(pruneError as Error).message}`)
    }
    return changed
  }

  /** Advance every feed's read snapshot to the current actual read set.
   * Called after a successful sync so later deltas contain only real changes. */
  static async promoteAllReadSnapshots(): Promise<void> {
    const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
    for (let i: number = 0; i < feeds.length; i++) {
      const keys: Array<string> = await DBHelper.queryReadArticleKeysByFeedId(feeds[i].id)
      await DBHelper.replaceReadSnapshot(feeds[i].id, keys)
    }
  }

  /** Read-state sync: guid/fingerprint keys of read articles in a feed. */
  static async queryReadArticleKeysByFeedId(feedId: number): Promise<Array<string>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates =
      new relationalStore.RdbPredicates('rss_articles')
    predicates.equalTo('feedId', feedId).and().equalTo('isRead', 1)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['guid', 'contentFingerprint'])
    try {
      const keys: Array<string> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const guid: string = DBHelper.safeGetString(resultSet, 'guid')
        const fp: string = DBHelper.safeGetString(resultSet, 'contentFingerprint')
        const key: string = guid.length > 0 ? guid : fp
        if (key && !key.startsWith(DBHelper.RSS_PRIVATE_KEY)) keys.push(key)
      }
      return keys
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  private static rssMatchedId(rows: relationalStore.ResultSet, previouslyRead?: Set<number>,
    unique: boolean = false): number {
    if (!DBHelper.safeGoToNextRow(rows)) return 0
    const id = DBHelper.safeGetLongByIndex(rows, 0)
    const read: boolean = previouslyRead !== undefined && DBHelper.safeGetLongByIndex(rows, 1) === 1
    if (unique && DBHelper.safeGoToNextRow(rows)) return 0
    if (read && previouslyRead) previouslyRead.add(id)
    return id
  }

  /** Resolve a local article id by guid or fingerprint within one feed. */
  static async queryArticleIdByKey(feedId: number, key: string, includeLocal: boolean = true,
    previouslyRead?: Set<number>): Promise<number> {
    if (!DBHelper.store) return 0
    // Piggyback the old status only on the merge's existing unread lookups.
    const columns: string = previouslyRead ? 'id,isRead' : 'id'
    if (key.startsWith(DBHelper.RSS_RAW_KEY)) {
      const match: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT ' + columns + ' FROM rss_articles WHERE feedId=? AND contentFingerprint=? AND ' + SQL_RSS_OPAQUE + '=?',
        [feedId, key.substring(DBHelper.RSS_RAW_KEY.length, key.indexOf(':', DBHelper.RSS_RAW_KEY.length)), key])
      try {
        return DBHelper.rssMatchedId(match, previouslyRead)
      } finally {
        DBHelper.safeClose(match)
      }
    }
    if (key.startsWith(DBHelper.RSS_DOI_KEY)) {
      const split: number = key.indexOf(':', DBHelper.RSS_DOI_KEY.length)
      if (split <= DBHelper.RSS_DOI_KEY.length) return 0
      const match: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT ' + columns + ' FROM rss_articles WHERE feedId=? AND contentFingerprint=? AND ' + rssLiveDoiKeySql('') + '=? LIMIT 2',
        [feedId, key.substring(DBHelper.RSS_DOI_KEY.length, split), key])
      try {
        return DBHelper.rssMatchedId(match, previouslyRead, true)
      } finally {
        DBHelper.safeClose(match)
      }
    }
    if (key.startsWith(DBHelper.RSS_LINKED_KEY)) {
      const split: number = key.indexOf(':', DBHelper.RSS_LINKED_KEY.length)
      if (split <= DBHelper.RSS_LINKED_KEY.length || split === key.length - 1) return 0
      const paired: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT ' + columns + " FROM rss_articles a WHERE feedId=? AND contentFingerprint=? AND trim(link)=? AND (a.guid='' OR " +
        DBHelper.RSS_PROMOTED_PAIR_SQL + ') LIMIT 1',
        [feedId, key.substring(DBHelper.RSS_LINKED_KEY.length, split), key.substring(split + 1)])
      try {
        return DBHelper.rssMatchedId(paired, previouslyRead)
      } finally {
        DBHelper.safeClose(paired)
      }
    }
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT ' + columns + ' FROM rss_articles WHERE feedId=? AND (guid=? OR contentFingerprint=?) UNION ALL ' +
      'SELECT ' + (previouslyRead ? 'a.id,a.isRead' : 'a.id') +
      ' FROM rss_guid_aliases x JOIN rss_articles a ON a.id=x.articleId AND a.feedId=x.feedId ' +
      'WHERE x.feedId=? AND x.articleKey=? UNION ALL ' +
      'SELECT ' + columns + ' FROM rss_articles WHERE feedId=? AND contentFingerprint=? AND ?=1 LIMIT 1',
      [feedId, key, key, feedId, key, feedId, DBHelper.RSS_PRIVATE_KEY + key, includeLocal ? 1 : 0])
    try {
      return DBHelper.rssMatchedId(resultSet, previouslyRead)
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async articleExistsByGuidOrFingerprint(feedId: number, guid: string, fingerprint: string): Promise<boolean> {
    if (!DBHelper.store) return false
    if (guid !== '') {
      const guidPredicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_articles')
      guidPredicates.equalTo('feedId', feedId).and().equalTo('guid', guid)
      const guidResult: relationalStore.ResultSet = await DBHelper.safeQuery(guidPredicates, ['id'])
      let guidExists: boolean = false
      try {
        guidExists = DBHelper.safeGoToNextRow(guidResult)
      } finally {
        DBHelper.safeClose(guidResult)
      }
      if (guidExists) return true
    }
    if (fingerprint !== '') {
      const fpPredicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_articles')
      fpPredicates.equalTo('feedId', feedId).and().equalTo('contentFingerprint', fingerprint)
      const fpResult: relationalStore.ResultSet = await DBHelper.safeQuery(fpPredicates, ['id'])
      let fpExists: boolean = false
      try {
        fpExists = DBHelper.safeGoToNextRow(fpResult)
      } finally {
        DBHelper.safeClose(fpResult)
      }
      if (fpExists) return true
    }
    return false
  }

  static async queryUnreadCountByFeedId(feedId: number): Promise<number> {
    if (!DBHelper.store) return 0
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_articles')
    predicates.equalTo('feedId', feedId).and().equalTo('isRead', 0)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, ['id'])
    try {
      let count: number = 0
      while (DBHelper.safeGoToNextRow(resultSet)) {
        count++
      }
      return count
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Batch-query unread counts for all feeds in a single SQL query.
   *  Returns a Record mapping "feed_<id>" to the unread count. */
  static async queryAllUnreadCounts(): Promise<Record<string, number>> {
    const counts: Record<string, number> = {}
    if (!DBHelper.store) return counts
    const sql: string = 'SELECT feedId, COUNT(*) as cnt FROM rss_articles WHERE isRead = 0 GROUP BY feedId'
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const feedId: number = DBHelper.safeGetLongByIndex(resultSet, 0)
        const cnt: number = DBHelper.safeGetLongByIndex(resultSet, 1)
        counts['feed_' + feedId.toString()] = cnt
      }
    } finally {
      DBHelper.safeClose(resultSet)
    }
    return counts
  }

  // ---------- local_articles / literature_items ----------

  // Column list used in all queries (includes new V2 fields)
  private static readonly ITEM_COLUMNS: string[] = [
    'id', 'title', 'author', 'year', 'publication', 'doi', 'keywords', 'summary',
    'filePath', 'fileType', 'link', 'readStatus', 'isStarred', 'dateAdded', 'dateModified',
    'itemType', 'volume', 'issue', 'pages', 'publisher', 'conference', 'deletedAt', 'hasPrimaryAttachment'
  ]

  // Standalone readers of an older database can keep the original projection.
  private static bibKeys: BibKeyRules | null = null

  static configureBibKeys(generate: (item: LiteratureItem, legacy: boolean) => string,
    suffix: (base: string, index: number) => string, isValid: (key: string) => boolean,
    alternative?: (base: string, item: LiteratureItem) => string): void {
    DBHelper.bibKeys = { generate: generate, suffix: suffix, isValid: isValid, alternative: alternative }
  }

  private static async migrateBibKeys(columns?: Map<string, Set<string>>): Promise<void> {
    await DBHelper.addColumnIfMissing('local_articles', 'bibKey',
      "ALTER TABLE local_articles ADD COLUMN bibKey TEXT NOT NULL DEFAULT ''", columns)
    await DBHelper.addColumnIfMissing('local_articles', 'bibKeyLocked',
      'ALTER TABLE local_articles ADD COLUMN bibKeyLocked INTEGER NOT NULL DEFAULT 0', columns)
    await DBHelper.safeExecuteSql("CREATE UNIQUE INDEX IF NOT EXISTS idx_bib_key ON local_articles(bibKey COLLATE NOCASE) WHERE bibKey<>''")
    // Keep subsequent startups cheap and resume an interrupted backfill.
    await DBHelper.safeExecuteSql("CREATE INDEX IF NOT EXISTS idx_missing_bib_key ON local_articles(id) WHERE bibKey=''")
    if (!DBHelper.ITEM_COLUMNS.includes('bibKey')) DBHelper.ITEM_COLUMNS.push('bibKey', 'bibKeyLocked')
    for (const name of ['place', 'edition', 'accessDate']) {
      await DBHelper.addColumnIfMissing('local_articles', name,
        'ALTER TABLE local_articles ADD COLUMN ' + name + " TEXT NOT NULL DEFAULT ''", columns)
      if (!DBHelper.ITEM_COLUMNS.includes(name)) DBHelper.ITEM_COLUMNS.push(name)
    }
    await DBHelper.runTransaction<number>((): Promise<number> => DBHelper.assignBibKeysUnlocked(true))
  }

  // Re-read the approved identities after delayed edits have committed. Order
  // matters for numbered citations. Never silently substitute a recycled ID.
  static async citationSnapshot(items: LiteratureItem[], collection: number): Promise<LiteratureItem[]> {
    if (!DBHelper.store || !items.length) throw new Error('metadata_missing')
    return DBHelper.readCommittedImport<LiteratureItem[]>(async (): Promise<LiteratureItem[]> => {
      const ids = new Set<number>(items.map((row: LiteratureItem) => row.id))
      if (ids.size !== items.length) throw new Error('metadata_missing')
      if (collection >= 0) {
        const membership = collection === 0 ? '' :
          ' AND id IN (SELECT articleId FROM collection_articles WHERE collectionId=?)'
        const count = await DBHelper.safeQuerySql('SELECT COUNT(*) AS cnt FROM local_articles WHERE deletedAt=0' +
          membership, collection === 0 ? [] : [collection])
        try {
          if (!DBHelper.safeGoToNextRow(count) || DBHelper.safeGetLong(count, 'cnt') !== ids.size) {
            throw new Error('metadata_missing')
          }
        } finally {
          DBHelper.safeClose(count)
        }
      }
      const result: LiteratureItem[] = []
      for (let start = 0; start < items.length; start += 250) {
        const page = items.slice(start, start + 250)
        const args: number[] = page.map((article: LiteratureItem) => article.id)
        const marks = args.map((_id: number) => '?').join(',')
        let where = ' FROM local_articles WHERE deletedAt=0 AND id IN (' + marks + ')'
        if (collection > 0) {
          where += ' AND id IN (SELECT articleId FROM collection_articles WHERE collectionId=?)'
          args.push(collection)
        }
        const latest = await DBHelper.queryLiteratureItemsFromSql(
          'SELECT ' + DBHelper.ITEM_COLUMNS.join(',') + where, args)
        const byId = new Map<number, LiteratureItem>()
        for (const item of latest) byId.set(item.id, item)
        for (const expected of page) {
          const row = byId.get(expected.id)
          if (!row || row.dateAdded !== expected.dateAdded) throw new Error('metadata_missing')
          result.push(row)
        }
      }
      return result
    })
  }

  static async queryBibKeys(ids: number[]): Promise<Map<number, string>> {
    const result: Map<number, string> = new Map<number, string>()
    if (!DBHelper.store || !DBHelper.bibKeys || ids.length === 0) return result
    return DBHelper.readCommittedImport<Map<number, string>>(async (): Promise<Map<number, string>> => {
      for (let i: number = 0; i < ids.length; i += 500) {
        const page: number[] = ids.slice(i, i + 500)
        const placeholders: string = page.map((_id: number): string => '?').join(',')
        const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
          'SELECT id,bibKey FROM local_articles WHERE id IN (' + placeholders + ')', page)
        try {
          while (DBHelper.safeGoToNextRow(rows)) {
            result.set(DBHelper.safeGetLong(rows, 'id'), DBHelper.safeGetString(rows, 'bibKey'))
          }
        } finally {
          DBHelper.safeClose(rows)
        }
      }
      return result
    })
  }

  private static async reservedBibKeys(where: string, args: relationalStore.ValueType[]): Promise<Set<string>> {
    const reserved: Set<string> = new Set<string>()
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT bibKey FROM local_articles WHERE bibKey<>'' AND " + where, args)
    try {
      while (DBHelper.safeGoToNextRow(rows)) reserved.add(DBHelper.safeGetString(rows, 'bibKey').toLowerCase())
    } finally {
      DBHelper.safeClose(rows)
    }
    return reserved
  }

  private static allocateBibKey(base: string, reserved: Set<string>, offsets: Map<string, number>,
    item?: LiteratureItem): string {
    const rules: BibKeyRules | null = DBHelper.bibKeys
    if (!rules) throw new Error('BibTeX keys unavailable')
    if (item && rules.alternative && reserved.has(base.toLowerCase())) base = rules.alternative(base, item)
    const normalized: string = base.toLowerCase()
    // Truncation at 128 characters can make a suffix reproduce the base.
    for (let i: number = offsets.get(normalized) ?? 0; i <= 2 * reserved.size + 2; i++) {
      const key: string = rules.suffix(base, i)
      if (!rules.isValid(key)) throw new Error('Invalid BibTeX key')
      if (reserved.has(key.toLowerCase())) continue
      offsets.set(normalized, i + 1)
      reserved.add(key.toLowerCase())
      return key
    }
    throw new Error('Cannot allocate a unique BibTeX key')
  }

  private static async availableBibKey(id: number, base: string, item?: LiteratureItem): Promise<string> {
    if (!DBHelper.bibKeys || !DBHelper.bibKeys.isValid(base)) throw new Error('Invalid BibTeX key')
    const match: Set<string> = await DBHelper.reservedBibKeys('bibKey=? COLLATE NOCASE AND id<>?', [base, id])
    if (match.size === 0) return base
    // Limit duplicate checks to the indexed prefix. Allow 32 characters for
    // the suffix when a long base must be truncated. '~' sorts above every
    // character accepted by validBibKey under ASCII NOCASE.
    const prefix: string = base.slice(0, 96)
    const reserved: Set<string> = await DBHelper.reservedBibKeys(
      'bibKey COLLATE NOCASE BETWEEN ? AND ? AND id<>?', [prefix, prefix + '~', id])
    return DBHelper.allocateBibKey(base, reserved, new Map<string, number>(), item)
  }

  private static async writeBibKeyUnlocked(id: number, key: string, locked: boolean, stamp: number): Promise<void> {
    const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    where.equalTo('id', id)
    const values: relationalStore.ValuesBucket = { 'bibKey': key, 'bibKeyLocked': locked ? 1 : 0 }
    if (stamp > 0) values['dateModified'] = stamp
    if (await DBHelper.updateUnlocked(values, where) !== 1) throw new Error('Missing article during key update')
    if (stamp > 0) await DBHelper.insertCloudEventUnlocked(id, '', 'update', Date.now(), stamp)
  }

  static async saveBibKey(id: number, key: string, expected: string): Promise<LiteratureItem> {
    let changed: boolean = false
    const result: LiteratureItem = await DBHelper.runTransaction<LiteratureItem>(async (): Promise<LiteratureItem> => {
      const rules: BibKeyRules | null = DBHelper.bibKeys
      if (!rules) throw new Error('BibTeX keys unavailable')
      const item: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(id)
      if (!item || item.bibKey !== expected) throw new Error('stale')
      const locked: boolean = key !== ''
      const next: string = await DBHelper.availableBibKey(id, locked ? key : rules.generate(item, false), item)
      if (locked && next !== key) throw new Error('duplicate:' + next)
      if (item.bibKey === next && item.bibKeyLocked === locked) return item
      item.bibKey = next
      item.bibKeyLocked = locked
      item.dateModified = Math.max(Date.now(), item.dateModified + 1)
      await DBHelper.writeBibKeyUnlocked(id, next, locked, item.dateModified)
      changed = true
      return item
    })
    if (changed) DBHelper.notifyCommittedImport()
    return result
  }

  // Reserve locked and trashed keys first, then allocate by stable
  // row ID. Retain only the key and clock of changed rows, never whole papers.
  private static async assignBibKeysUnlocked(legacy: boolean): Promise<number> {
    const rules: BibKeyRules | null = DBHelper.bibKeys
    if (!rules) throw new Error('BibTeX keys unavailable')
    const eligible: string = legacy ? "bibKey=''" : 'bibKeyLocked=0 AND deletedAt=0'
    const sql: string = 'SELECT ' + DBHelper.ITEM_COLUMNS.join(',') + ' FROM local_articles WHERE ' +
      eligible + ' AND id>? ORDER BY id LIMIT 128'
    let page: LiteratureItem[] = await DBHelper.queryLiteratureItemsFromSql(sql, [0])
    if (page.length === 0) return 0
    const reserved: Set<string> = await DBHelper.reservedBibKeys(
      legacy ? '1' : '(bibKeyLocked<>0 OR deletedAt IS NOT 0)', [])
    const offsets: Map<string, number> = new Map<string, number>()
    const changes: Map<number, string> = new Map<number, string>()
    const stamps: Map<number, number> = new Map<number, number>()
    const now: number = Date.now()
    while (page.length > 0) {
      for (const item of page) {
        // The old exporter did not cap the length of author or title tokens.
        const base: string = rules.generate(item, legacy).slice(0, 128)
        const key: string = DBHelper.allocateBibKey(base, reserved, offsets, legacy ? undefined : item)
        if (key === item.bibKey) continue
        changes.set(item.id, key)
        stamps.set(item.id, legacy ? 0 : Math.max(now, item.dateModified + 1))
      }
      if (page.length < 128) break
      page = await DBHelper.queryLiteratureItemsFromSql(sql, [page[page.length - 1].id])
    }
    const ids: number[] = Array.from(changes.keys())
    // A template change can swap two keys. Free only the changed slots inside
    // the transaction before writing their unique replacements.
    if (!legacy) {
      for (let i: number = 0; i < ids.length; i += 500) {
        const batch: number[] = ids.slice(i, i + 500)
        const placeholders: string = batch.map((_id: number): string => '?').join(',')
        await DBHelper.executeSqlUnlocked("UPDATE local_articles SET bibKey='' WHERE id IN (" + placeholders + ')', batch)
      }
    }
    for (const id of ids) {
      await DBHelper.writeBibKeyUnlocked(id, changes.get(id)!, false, stamps.get(id)!)
    }
    return ids.length
  }

  static async regenerateBibKeys(): Promise<number> {
    const changed: number = await DBHelper.runTransaction<number>((): Promise<number> =>
      DBHelper.assignBibKeysUnlocked(false))
    if (changed > 0) DBHelper.notifyCommittedImport()
    return changed
  }

  private static addTypeValues(values: relationalStore.ValuesBucket, item: LiteratureItem): void {
    if (!DBHelper.ITEM_COLUMNS.includes('place')) return
    values['place'] = item.place ?? ''
    values['edition'] = item.edition ?? ''
    values['accessDate'] = item.accessDate ?? ''
  }

  private static literatureItemValues(item: LiteratureItem): relationalStore.ValuesBucket {
    const values: relationalStore.ValuesBucket = {
      'title': item.title,
      'author': item.author,
      'year': item.year,
      'publication': item.publication,
      'doi': item.doi,
      'keywords': item.keywords,
      'summary': item.summary,
      'filePath': item.filePath,
      'fileType': item.fileType,
      'link': item.link,
      'readStatus': item.readStatus,
      'isStarred': item.isStarred ? 1 : 0,
      'dateAdded': item.dateAdded,
      'dateModified': item.dateModified,
      'itemType': item.itemType,
      'volume': item.volume,
      'issue': item.issue,
      'pages': item.pages,
      'publisher': item.publisher,
      'conference': item.conference,
      'hasPrimaryAttachment': item.hasPrimaryAttachment ? 1 : 0
    }
    DBHelper.addTypeValues(values, item)
    return values
  }

  // Only the creating batch may roll back an unpublished BibTeX row. A
  // successful preview can share it even without changing a single field.
  private static provisionalBibtex: Set<number> = new Set<number>()

  // A confirmation may only undo its own link. A remove/re-add can reuse
  // both the composite key and SQLite rowid during directory publication.
  private static pendingLinks: Map<string, BibtexSaveResult> = new Map<string, BibtexSaveResult>()

  static finishImportLink(link: BibtexSaveResult, collectionId: number): void {
    const key: string = link.id + ':' + collectionId
    if (DBHelper.pendingLinks.get(key) === link) DBHelper.pendingLinks.delete(key)
  }

  static finishBibtexInsert(id: number): void {
    DBHelper.provisionalBibtex.delete(id)
  }

  private static async insertLiteratureUnlocked(item: LiteratureItem): Promise<number> {
    const now: number = Date.now()
    const values: relationalStore.ValuesBucket = DBHelper.literatureItemValues(item)
    values['dateAdded'] = item.dateAdded > 0 ? item.dateAdded : now
    values['dateModified'] = item.dateModified > 0 ? item.dateModified : now
    const id: number = await DBHelper.insertUnlocked('local_articles', values, false)
    if (id <= 0) throw new Error('Failed to insert literature item')
    const rules: BibKeyRules | null = DBHelper.bibKeys
    if (rules) {
      const article: LiteratureItem = item.clone()
      article.id = id
      const imported: boolean = rules.isValid(article.bibKey)
      const base: string = imported ? article.bibKey : rules.generate(article, false)
      const key: string = await DBHelper.availableBibKey(id, base, article)
      const locked: boolean = imported && article.bibKeyLocked
      await DBHelper.writeBibKeyUnlocked(id, key, locked, 0)
      item.bibKey = key
      item.bibKeyLocked = locked
    }
    await DBHelper.insertCloudEventUnlocked(id, '', 'create', now)
    return id
  }

  // Resolve identity, create if needed, and link while holding a single
  // writer transaction. A stale lookup can never classify a different DOI.
  static async saveBibtexItem(item: LiteratureItem, collectionId: number,
    expectedMatch?: number, separate: boolean = false,
    preview?: LiteratureItem | null): Promise<BibtexSaveResult> {
    const saved: BibtexSaveResult = { id: 0, created: false, linked: false }
    const staged: LiteratureItem | undefined = DBHelper.bibKeys ? item.clone() : undefined
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      // A BibTeX match only links a row, it never fills in a missing DOI.
      // Weak matching here would collapse distinct DOIs into the same row.
      if (separate && (item.doi.trim() || expectedMatch === undefined || (expectedMatch > 0 && !preview))) {
        throw new Error('bibtex-match-changed')
      }
      if (preview && preview.id > 0) {
        const current = await DBHelper.queryActiveLiteratureItemById(preview.id)
        if (expectedMatch !== preview.id || !current ||
          JSON.stringify(DBHelper.literatureItemValues(current)) !== JSON.stringify(DBHelper.literatureItemValues(preview))) {
          throw new Error('bibtex-match-changed')
        }
      }
      // Explicitly retaining a DOI-less sibling must keep working when two
      // earlier records now share the same weak citation in this transaction.
      saved.id = separate && preview && preview.id > 0 ? preview.id :
        DBHelper.importDoi(item.doi) ? (await DBHelper.queryLiteratureItemByDoi(item.doi))?.id ?? 0 :
          await DBHelper.findLiteratureItemIdByIdentity(item, true, true)
      // A preview of a new item authorizes creation only. A selected duplicate
      // authorizes linking only that exact row, never a replacement or insert.
      if (expectedMatch !== undefined && Math.max(0, saved.id) !== expectedMatch) {
        throw new Error('bibtex-match-changed')
      }
      if (saved.id <= 0 || separate) {
        saved.id = await DBHelper.insertLiteratureUnlocked(staged ?? item)
        saved.created = true
      }
      saved.linked = await DBHelper.addRelationUnlocked('collection_articles', 'collectionId', saved.id, collectionId)
      if (!saved.created && saved.linked) await DBHelper.touchMembershipUnlocked(saved.id)
    }, undefined, (): void => {
      if (saved.created && staged) {
        item.bibKey = staged.bibKey
        item.bibKeyLocked = staged.bibKeyLocked
      }
      if (saved.created) DBHelper.provisionalBibtex.add(saved.id)
      if (saved.linked) DBHelper.pendingLinks.set(saved.id + ':' + collectionId, saved)
    })
    if (saved.created || saved.linked) DBHelper.notifyCommittedImport()
    return saved
  }

  // Only interactive DOI imports opt in. Archive restores and conflict copies
  // must still be able to insert a distinct row with shared metadata.
  static async insertLiteratureItem(item: LiteratureItem, onDoiMatch?: (match: LiteratureItem) => void,
    restoreRow: string = ''): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    // The importer can only track a new row after this method returns its id.
    // A failed event write must therefore roll back the insert as well.
    let reused: boolean = false
    const staged: LiteratureItem | undefined = DBHelper.bibKeys ? item.clone() : undefined
    const newId: number = await DBHelper.runTransaction<number>(async (): Promise<number> => {
      if (onDoiMatch !== undefined && item.doi.trim()) {
        const existing: LiteratureItem | null = await DBHelper.queryLiteratureItemByDoi(item.doi)
        if (existing !== null) {
          reused = true
          onDoiMatch(existing)
          DBHelper.finishBibtexInsert(existing.id)
          return existing.id
        }
      }
      const created = await DBHelper.insertLiteratureUnlocked(staged ?? item)
      // Commit the exact package/record owner with its row. A crash between
      // the row and attachment writes must not turn a retry into a duplicate.
      if (restoreRow) {
        if (!/^backupRow:[0-9a-f]{64}:\d+$/.test(restoreRow)) throw new Error('无效的恢复任务')
        await DBHelper.executeSqlUnlocked(
          'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
          [restoreRow, String(created)])
      }
      return created
    })
    // Publish the rollback snapshot only after commit. A failed import may
    // retry with a different database ID and must regenerate its key then.
    if (!reused && staged) {
      item.bibKey = staged.bibKey
      item.bibKeyLocked = staged.bibKeyLocked
    }
    if (!reused) DBHelper.notifyLibraryChangedForSync()
    return newId
  }

  /** Only remove an unchanged note owned by a failed import, even if
   * a later edit has the same millisecond timestamp. */
  static async deleteUnchangedImportedNote(note: Note): Promise<boolean> {
    const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('notes')
    where.equalTo('id', note.id).and().equalTo('articleId', note.articleId)
      .and().equalTo('type', note.type).and().equalTo('content', note.content)
      .and().equalTo('dateAdded', note.dateAdded).and().equalTo('dateModified', note.dateModified)
    return await DBHelper.safeDelete(where) === 1
  }

  /** A rollback is an optimistic write just like an import. Compare the actual
   * row, including same-millisecond edits, while holding the write queue. */
  private static async guardedImportUpdate(expected: LiteratureItem,
    values: relationalStore.ValuesBucket, createdEvents?: number[], undoEventId: number = 0,
    remoteDeletion: number = 0, imported?: LiteratureItem): Promise<LiteratureItem> {
    return DBHelper.runTransaction<LiteratureItem>(async (): Promise<LiteratureItem> => {
      const current: LiteratureItem | null = await DBHelper.queryLiteratureItemById(expected.id)
      if (current === null || JSON.stringify(current) !== JSON.stringify(expected)) {
        throw new Error('Article changed during import: ' + expected.id.toString())
      }
      if (imported && DBHelper.bibKeys && DBHelper.bibKeys.isValid(imported.bibKey)) {
        values['bibKey'] = await DBHelper.availableBibKey(expected.id, imported.bibKey, imported)
        values['bibKeyLocked'] = imported.bibKeyLocked ? 1 : 0
      }
      // The annotation clock no longer advances the parent. Read it under
      // this same lock so a save racing with a tombstone is also protected.
      if (remoteDeletion > 0) {
        const annotation: PdfAnnotationSnapshot | null = await DBHelper.queryPdfAnnotationSnapshot(expected.id)
        if (annotation !== null && annotation.modifiedTime >= remoteDeletion) return current
      }
      const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
      where.equalTo('id', expected.id)
      if (await DBHelper.updateUnlocked(values, where) !== 1) throw new Error('Missing article during import')
      const after: LiteratureItem | null = await DBHelper.queryLiteratureItemById(expected.id)
      if (after === null) throw new Error('Missing article after import')
      if (createdEvents !== undefined) {
        const now: number = Date.now()
        const event: relationalStore.ValuesBucket = {
          'itemId': expected.id, 'operation': 'update', 'revision': now, 'createdAt': now, 'status': 'pending'
        }
        const eventId: number = await DBHelper.insertUnlocked('cloud_sync_events', event, false)
        if (eventId <= 0) throw new Error('Failed to record import update')
        createdEvents.push(eventId)
      }
      if (undoEventId > 0) {
        await DBHelper.executeSqlUnlocked(
          "DELETE FROM cloud_sync_events WHERE id = ? AND itemId = ? AND operation = 'update' AND status = 'pending'",
          [undoEventId, expected.id])
      }
      return after
    })
  }

  static async restoreLiteratureItemSnapshot(item: LiteratureItem, expected: LiteratureItem,
    undoEventId: number = 0): Promise<void> {
    const values: relationalStore.ValuesBucket = DBHelper.literatureItemValues(item)
    values['deletedAt'] = item.deletedAt
    if (DBHelper.bibKeys && DBHelper.bibKeys.isValid(item.bibKey)) {
      // Restore exactly or fail if another row has since claimed the old key.
      values['bibKey'] = item.bibKey
      values['bibKeyLocked'] = item.bibKeyLocked ? 1 : 0
    }
    await DBHelper.guardedImportUpdate(expected, values, undefined, undoEventId)
  }

  /** Opening an item can download a new PDF. Never write a stale item snapshot back. */
  static async updateLiteratureReadStatus(id: number, status: ReadStatus, onlyIfUnread: boolean = false): Promise<void> {
    const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    where.equalTo('id', id).and().equalTo('deletedAt', 0)
    if (onlyIfUnread) where.and().equalTo('readStatus', ReadStatus.Unread)
    const previous: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(id)
    if (previous === null || previous.readStatus === status) return
    const values: relationalStore.ValuesBucket = {
      'readStatus': status, 'dateModified': Math.max(Date.now(), previous.dateModified + 1)
    }
    if (await DBHelper.safeUpdate(values, where) > 0) {
      await DBHelper.recordCloudSyncEvent(id, '', 'update')
    }
  }

  // Backward compatible alias
  /**
   * Nudge the UI auto-sync watcher after a local add/remove of literature.
   * The Index page watches 'cloudSyncDataVersion' and schedules a cloud sync
   * a few seconds later, coalescing bursts into one push.
   */
  static notifyLibraryChangedForSync(): void {
    try {
      const version: number = AppStorage.get<number>('cloudSyncDataVersion') ?? 0
      AppStorage.setOrCreate<number>('cloudSyncDataVersion', version + 1)
    } catch (_e) {
    }
  }

  static async insertLocalArticle(article: LiteratureItem, fromRss: boolean = false, source?: RssArticle): Promise<number> {
    if (!fromRss) return DBHelper.insertLiteratureItem(article)
    let created = false
    const id = await DBHelper.runTransaction<number>(async (): Promise<number> => {
      if (source && !article.doi.trim()) {
        const linked = await DBHelper.rssLinkOwner(source)
        if (linked > 0) return linked
      }
      const match = DBHelper.importDoi(article.doi) ? await DBHelper.queryLiteratureItemByDoi(article.doi) :
        await DBHelper.queryLiteratureItemByLink(article.link.trim())
      if (match) return match.id
      created = true
      return DBHelper.insertLiteratureUnlocked(article)
    })
    if (created) DBHelper.notifyLibraryChangedForSync()
    return id
  }

  static async queryLiteratureItemById(id: number, requireStore: boolean = false): Promise<LiteratureItem | null> {
    if (requireStore) DBHelper.requireOwnershipStore()
    if (!DBHelper.store) return null
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', id)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, DBHelper.ITEM_COLUMNS)
    let result: LiteratureItem | null = null
    try {
      if (DBHelper.safeGoToNextRow(resultSet)) {
        result = DBHelper.readLiteratureItemFromRow(resultSet)
      }
      return result
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // Backward compatible alias
  static async queryLocalArticleById(id: number): Promise<LiteratureItem | null> {
    return DBHelper.queryLiteratureItemById(id)
  }

  /** Restore only existing, non-trashed documents. Do not hydrate full article rows per tab. */
  static async queryActiveLiteratureIds(itemIds: number[]): Promise<Set<number>> {
    const present: Set<number> = new Set<number>()
    const ids = DBHelper.validateBatchItemIds(itemIds)
    if (!ids.length) return present
    const rows = await DBHelper.safeQuerySql(
      'SELECT id FROM local_articles WHERE deletedAt=0 AND id IN (' + DBHelper.buildBoundPlaceholders(ids.length) + ')',
      DBHelper.createItemIdBindArgs(ids))
    try {
      while (DBHelper.safeGoToNextRow(rows)) present.add(DBHelper.safeGetLong(rows, 'id'))
    } finally {
      DBHelper.safeClose(rows)
    }
    return present
  }

  static async queryActiveLiteratureItemById(id: number): Promise<LiteratureItem | null> {
    if (!DBHelper.store) return null
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', id).and().equalTo('deletedAt', 0)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, DBHelper.ITEM_COLUMNS)
    try {
      let result: LiteratureItem | null = null
      if (DBHelper.safeGoToNextRow(resultSet)) result = DBHelper.readLiteratureItemFromRow(resultSet)
      return result
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryLiteratureItemByLink(link: string): Promise<LiteratureItem | null> {
    if (!DBHelper.store || link.length === 0) return null
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('link', link).and().equalTo('deletedAt', 0)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, DBHelper.ITEM_COLUMNS)
    try {
      let result: LiteratureItem | null = null
      if (DBHelper.safeGoToNextRow(resultSet)) {
        result = DBHelper.readLiteratureItemFromRow(resultSet)
      }
      return result
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // Only an exact replay of a previously merged weak revision can follow
  // a DOI across URLs. Preserve omitted fields in the original signature.
  static archiveReplayKey(item: LiteratureItem, legacy: boolean = false): string {
    if (item.doi || !item.link.trim() ||
      (!item.title.trim() && (!item.author.trim() || !item.year || !item.dateModified))) return ''
    const identity: string[] = [item.link.trim(), DBHelper.identityText(item.title),
      DBHelper.identityText(item.author), String(item.year), String(item.dateModified)]
    // A publisher may reuse a URL and title for multiple issues. Do not
    // follow a retired link when the incoming citation identifies another issue.
    const issue: string[] = DBHelper.citationFields(item)
    if (!legacy && issue.some((field: string): boolean => !!field)) identity.push(...issue)
    if (!legacy && !item.author.trim() && !item.year) {
      // A retired URL plus title is not enough to assign a different
      // document's children. Only replay this exact sparse description.
      identity.push(item.itemType ?? '', DBHelper.identityText(item.summary ?? ''))
    }
    return 'archiveReplay:' + JSON.stringify(identity)
  }

  private static citationFields(item: LiteratureItem): string[] {
    return [item.publication, item.volume, item.issue, item.pages, item.publisher, item.conference]
      .map((field: string): string => DBHelper.identityText(field ?? ''))
  }

  private static compatibleCitation(item: LiteratureItem, existing: string[], requireEvidence: boolean = false): boolean {
    return DBHelper.citationFields(item).every((field: string, i: number): boolean =>
      !field || (!requireEvidence && !existing[i]) || field === existing[i])
  }

  private static sparseConflict(item: LiteratureItem, type: string, summary: string, sparseOwner: boolean): boolean {
    if (item.doi || item.year || item.author.trim()) return false
    const text: string = DBHelper.identityText(item.summary ?? '')
    return ((sparseOwner || (!!text && !!summary?.trim())) && text !== DBHelper.identityText(summary ?? '')) ||
      (!!type && !!item.itemType && item.itemType !== type)
  }

  private static async replayOwner(key: string, item: LiteratureItem, archiveKeys: Set<string>,
    legacy: boolean = false, legacyOwner?: (id: number, check: string) => Promise<boolean>): Promise<number> {
    const result: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey=?', [key])
    let value: string = ''
    try {
      if (DBHelper.safeGoToNextRow(result)) value = DBHelper.safeGetStringByIndex(result, 0)
    } finally {
      DBHelper.safeClose(result)
    }
    const cut: number = value.indexOf('\n')
    if (cut < 1) {
      const oldKey: string = DBHelper.archiveReplayKey(item, true)
      if (!item.author.trim() && !item.year) return 0
      return !legacy && key !== oldKey ? DBHelper.replayOwner(oldKey, item, archiveKeys, true) : 0
    }
    // The key describes the original weak record, including omitted fields.
    // The current parent may have acquired better metadata since that import.
    const doi: string = DBHelper.importDoi(value.substring(cut + 1))
    if (!doi || archiveKeys.has('doi:' + doi)) return 0
    const owner: LiteratureItem | null = await DBHelper.findNormalizedDoi(doi, true)
    if (!owner || owner.id !== Number(value.substring(0, cut)) || owner.dateModified < item.dateModified) return 0
    // At a still-current URL a weak binding is valid only for the exact
    // legacy input previously accepted on this DOI. A claimed URL is excluded.
    if (owner.link.trim() === item.link.trim() && (!DBHelper.compatibleCitation(item, DBHelper.citationFields(owner)) ||
      (!await DBHelper.boundArchiveLink(owner, 'confirmed:') &&
        (!legacyOwner || !await DBHelper.boundArchiveLink(owner) || !await legacyOwner(owner.id, 'doi'))))) return 0
    // Older keys omitted issue information. Only reuse them when the
    // current owner corroborates every supplied issue field.
    if (legacy && !DBHelper.compatibleCitation(item, DBHelper.citationFields(owner), true)) return 0
    return owner.id
  }

  private static async boundArchiveLink(row: LiteratureItem, prefix: string = ''): Promise<boolean> {
    const result: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey = ?', ['archiveLink:' + row.id])
    try {
      return DBHelper.safeGoToNextRow(result) &&
        DBHelper.safeGetStringByIndex(result, 0) === prefix + row.doi + '\n' + row.link.trim()
    } finally {
      DBHelper.safeClose(result)
    }
  }

  private static identityText(text: string): string {
    return text.trim().replace(/\s+/g, ' ').normalize('NFC').toLowerCase().normalize('NFC')
  }

  private static archiveDoiLink(link: string, doi: string): boolean {
    if (DBHelper.importDoi(link) === doi) return true
    // Query parameters on a resolver URL identify the request, not the work.
    return /^https?:\/\/(?:dx\.)?doi\.org\//i.test(link.trim()) &&
      DBHelper.importDoi(link.split(/[?#]/)[0]) === doi
  }

  // Narrow the candidate set in SQLite. The caller still compares the
  // complete, Unicode-normalized citation, including issue and page range.
  // A native archive can contain several independent rows for one citation.
  // Only the restore path needs all of them. Ordinary DOI lookup stays unique.
  static async getRestoreCandidates(item: LiteratureItem): Promise<LiteratureItem[]> {
    const doi = DBHelper.importDoi(item.doi ?? '')
    if (!doi) return DBHelper.citationPeers(item)
    // Some archive stores expose only paged readers. Never retry a failed
    // SQL query as an empty result: the indexed path below must fail closed.
    if (DBHelper.store && !DBHelper.store.querySql) {
      const same = (row: LiteratureItem): boolean => DBHelper.importDoi(row.doi ?? '') === doi
      const matches: LiteratureItem[] = []
      let date = 0
      let id = 0
      while (true) {
        const page = await DBHelper.queryLiteratureItemsKeysetPage(date, id, 500)
        for (const row of page) {
          if (same(row)) matches.push(row)
        }
        if (page.length < 500) break
        const last = page[page.length - 1]
        if (last.id <= 0 || last.id === id) throw new Error('Invalid DOI candidate cursor')
        date = last.dateAdded
        id = last.id
      }
      return matches.concat((await DBHelper.queryTrashedLiteratureItems()).filter(same))
    }
    const select = 'SELECT ' + DBHelper.ITEM_COLUMNS.join(', ') + ' FROM local_articles WHERE '
    if (/[^ -~]/.test(doi)) {
      const rows = await DBHelper.queryLiteratureItemsFromSql(select + "doi GLOB '*[^ -~]*' ORDER BY deletedAt, id", [])
      return rows.filter((row: LiteratureItem): boolean => DBHelper.importDoi(row.doi) === doi)
    }
    return DBHelper.queryLiteratureItemsFromSql(select + DBHelper.doiColumn() + ' = ? ORDER BY deletedAt, id', [doi])
  }

  static async citationPeers(item: LiteratureItem, chatOnly: boolean = false,
    disputedRelay: boolean = false, explicitDispute: boolean = false, undated: boolean = false): Promise<LiteratureItem[]> {
    if (chatOnly && DBHelper.store) {
      // The incoming archive can omit any of these fields. A richer chat
      // owner still competes with a weaker URL or unlinked match.
      const link: string = (item.link ?? '').trim()
      return DBHelper.queryLiteratureItemsFromSql(
        'SELECT ' + DBHelper.ITEM_COLUMNS.join(', ') + ' FROM local_articles ' +
        'WHERE id IN (SELECT articleId FROM ai_chats) AND (?=0 OR year IN (0,?)) ' +
        "AND (?='' OR trim(coalesce(link,'')) IN ('',?)) ORDER BY id",
        [item.year ?? 0, item.year ?? 0, link, link])
    }
    if (!DBHelper.store || item.doi?.trim() || !item.title?.trim()) return []
    if (disputedRelay) {
      // A corrected peer may have acquired a DOI or an earlier creation
      // date. Include candidates on either side of the restore clock.
      return DBHelper.queryLiteratureItemsFromSql(
        'SELECT ' + DBHelper.ITEM_COLUMNS.join(', ') + ' FROM local_articles WHERE ' +
        '(dateModified<=0 OR dateModified>=?) AND (?=1 OR dateAdded BETWEEN 1 AND ? OR year=? OR trim(coalesce(link,\'\'))=? ' +
        "OR lower(trim(title))=? OR instr(title,'  ')>0 OR title GLOB '*[^ -~]*' " +
        "OR lower(trim(author))=? OR instr(author,'  ')>0 OR author GLOB '*[^ -~]*' " +
        "OR (?<>'' AND trim(coalesce(keywords,''))<>''))",
        [item.dateModified, explicitDispute ? 1 : 0, undated ? item.dateModified : 0,
          item.year ?? 0, (item.link ?? '').trim(), DBHelper.identityText(item.title),
          DBHelper.identityText(item.author ?? ''), (item.keywords ?? '').trim()])
    }
    return DBHelper.queryLiteratureItemsFromSql(
      'SELECT ' + DBHelper.ITEM_COLUMNS.join(', ') + ' FROM local_articles WHERE year=? ' +
      "AND trim(coalesce(doi,''))='' AND trim(coalesce(link,''))=? " +
      "AND (lower(trim(title))=? OR instr(title,'  ')>0 OR title GLOB '*[^ -~]*') " +
      'ORDER BY id',
      [item.year ?? 0, (item.link ?? '').trim(), DBHelper.identityText(item.title)])
  }

  // A journal URL and title can be shared by different publication types.
  // Missing legacy fields alone are not evidence of a conflicting work.
  private static legacyDescriptionConflict(item: LiteratureItem, kind: string, keywords: string, summary: string,
    created: number, requireTypeEvidence: boolean = false): boolean {
    if (!kind || !item.itemType || kind === item.itemType) return false
    return requireTypeEvidence || (created > 0 && item.dateAdded > 0 && created !== item.dateAdded) ||
      DBHelper.identityText(keywords ?? '') !== DBHelper.identityText(item.keywords ?? '') ||
      (!!summary?.trim() && !!item.summary?.trim() && DBHelper.identityText(summary) !== DBHelper.identityText(item.summary))
  }

  /** Database-backed import identity lookup: DOI, link, then normalized title/year/author. */
  static async findLiteratureItemIdByIdentity(item: LiteratureItem, rejectAmbiguous: boolean = false,
    activeOnly: boolean = false, exactArchiveLink: boolean = false, exactArchiveDoi: boolean = false,
    archiveKeys?: Set<string>, separate?: (row: LiteratureItem) => Promise<void>,
    onProtectedLegacy?: () => void,
    matchesLegacy?: (id: number, marker: string, modified: number, allowRevision: boolean, allowChildren: boolean,
      sameType: boolean) => Promise<boolean>,
    legacySource: string = '',
    legacyOwner?: (id: number, check: string) => Promise<boolean>, pendingLegacy?: Set<number>): Promise<number> {
    if (!DBHelper.store) return 0
    const doi: string = DBHelper.importDoi(item.doi)
    const link: string = item.link.trim()
    const title: string = DBHelper.identityText(item.title)
    const author: string = DBHelper.identityText(item.author)
    const active: string = activeOnly ? 'deletedAt = 0 AND ' : ''
    const select: string = 'SELECT ' + DBHelper.ITEM_COLUMNS.join(', ') + ' FROM local_articles WHERE ' + active
    if (doi.length > 0) {
      const exact: LiteratureItem | null = await DBHelper.findNormalizedDoi(doi, activeOnly)
      if (exact && separate && archiveKeys && !exact.deletedAt && link && exact.link.trim() &&
        exact.link.trim() !== link && !DBHelper.archiveDoiLink(link, doi) &&
        !DBHelper.archiveDoiLink(exact.link, doi) && await DBHelper.boundArchiveLink(exact)) {
        // A previous batch already attached a DOI-less work to this URL.
        // Its notes must stay on that row when the DOI owner arrives later.
        await separate(exact)
        return 0
      }
      if (exact !== null) return exact.id
      if (exactArchiveDoi) return 0
    }
    // A weaker match may fill an absent identifier, never replace a different one.
    // Shared journal URLs are not sufficient to resolve different articles.
    // A matching URL can identify a local work with a richer DOI even in
    // a one-item archive, unless another URL has already claimed that DOI.
    const weakArchive: boolean = archiveKeys !== undefined && !doi
    // A number in only one backup is not a shared identity. In particular,
    // neither the common URL nor a locally added DOI resolves a type change.
    const disputedType = async (id: number, kind: string): Promise<boolean> =>
      weakArchive && !!legacyOwner && !!kind && !!item.itemType && kind !== item.itemType &&
      !await legacyOwner(id, 'type')
    let compatibleDoi: string = doi.length > 0 || exactArchiveDoi || (exactArchiveLink && !link) ?
      " AND trim(coalesce(doi,'')) = ''" : ''
    if (weakArchive && !exactArchiveDoi) {
      compatibleDoi = " AND trim(coalesce(doi,'')) = ''"
      if (link) compatibleDoi = " AND (trim(coalesce(doi,'')) = '' OR NOT EXISTS (" +
        "SELECT 1 FROM citeora_app_metadata WHERE metadataKey = 'archiveLink:' || local_articles.id " +
        "AND metadataValue = 'claimed:' || local_articles.doi || char(10) || trim(local_articles.link)))"
    }
    let protectedMatch: boolean = false
    let chatDescription: boolean = false
    let replay: number = 0
    if (weakArchive) {
      // Excluding a chat must not turn a weaker candidate into a unique
      // URL hit. A separate exact copy can still receive later replays.
      const protectedPeers: LiteratureItem[] = (await DBHelper.citationPeers(item, true)).filter((peer: LiteratureItem): boolean =>
        (!title || !peer.title.trim() || DBHelper.identityText(peer.title) === title) &&
        (!author || !peer.author.trim() || DBHelper.identityText(peer.author) === author) &&
        DBHelper.compatibleCitation(item, DBHelper.citationFields(peer)) &&
        // A different chat summary must not disable the replay marker of
        // a sibling. The chat itself is excluded from all candidates.
        (!!onProtectedLegacy || !DBHelper.sparseConflict(item, peer.itemType, peer.summary, !peer.year && !peer.author.trim())))
      protectedMatch = protectedPeers.length > 0
      chatDescription = protectedPeers.some((peer: LiteratureItem): boolean =>
        peer.itemType === item.itemType && DBHelper.identityText(peer.summary ?? '') === DBHelper.identityText(item.summary ?? ''))
      if (protectedMatch && onProtectedLegacy) onProtectedLegacy()
      if (link && !protectedMatch && archiveKeys && !exactArchiveLink && !exactArchiveDoi) {
        const key: string = DBHelper.archiveReplayKey(item)
        if (key) replay = await DBHelper.replayOwner(key, item, archiveKeys, false, legacyOwner)
        // A confirmed DOI and an exact child receipt outrank an ordinary
        // sibling sharing only the citation, URL and revision clock.
        if (replay > 0 && legacyOwner && await legacyOwner(replay, 'doi')) return replay
      }
      // The import receipt outlives the unrelated chat that first required
      // a separate copy. Verify the owner before any weaker URL match.
      if (onProtectedLegacy && legacySource && (title || link)) {
        // Before numbered replay hints, all source rows shared one key.
        // Even that historical shortcut must honor an existing row binding.
        let owner: number = Number(await DBHelper.archiveHint(legacySource))
        let ambiguous: boolean = false
        if (!owner && legacyOwner && legacySource.indexOf(':') !== legacySource.lastIndexOf(':')) {
          owner = Number(await DBHelper.archiveHint(legacySource.substring(0, legacySource.lastIndexOf(':'))))
        } else if (legacyOwner && /^legacySource:[a-f0-9]+$/.test(legacySource)) {
          // A bare receipt can predate the discovery of distinct numbered
          // owners. Check pending and committed owners before following it.
          const owners: Set<number> = new Set<number>()
          if (owner > 0) owners.add(owner)
          if (pendingLegacy) pendingLegacy.forEach((id: number): void => { owners.add(id) })
          const candidates: relationalStore.ResultSet = await DBHelper.safeQuerySql(
            'SELECT DISTINCT metadataValue FROM citeora_app_metadata WHERE metadataKey GLOB ?',
            [legacySource + ':*'])
          try {
            while (DBHelper.safeGoToNextRow(candidates)) {
              const candidate: number = Number(DBHelper.safeGetStringByIndex(candidates, 0))
              if (Number.isSafeInteger(candidate) && candidate > 0) owners.add(candidate)
            }
          } finally {
            DBHelper.safeClose(candidates)
          }
          const ids: number[] = Array.from(owners)
          owner = ids[0] ?? 0
          if (ids.length > 1) {
            ambiguous = true
            // A richer URL or matching clocks cannot resolve a collision.
            // Use an exact replay, or unique independently verified children
            // for archives from before those receipts were written.
            owner = 0
            for (const check of ['proof', 'children']) {
              for (const id of ids) {
                if (!await legacyOwner(id, check)) continue
                if (owner) return 0
                owner = id
              }
              if (owner) break
            }
            if (!owner) return 0
          }
        }
        if (Number.isSafeInteger(owner) && owner > 0 && (!legacyOwner || await legacyOwner(owner, 'same'))) {
          const row: LiteratureItem | null = await DBHelper.queryLiteratureItemById(owner)
          if (row && (!activeOnly || !row.deletedAt) && !await DBHelper.hasArticleChat(owner) &&
            (DBHelper.identityText(row.title) === title || (!title && !!link && !row.doi &&
              (!author || DBHelper.identityText(row.author) === author) && (!item.year || row.year === item.year) &&
              DBHelper.compatibleCitation(item, DBHelper.citationFields(row)))) &&
            (row.link.trim() === link || (!link && !row.doi && !!legacyOwner &&
              (!item.dateAdded || row.dateAdded === item.dateAdded) && await legacyOwner(owner, 'replay'))) &&
            (!row.doi || !archiveKeys?.has('doi:' + DBHelper.importDoi(row.doi)))) return owner
        }
        if (ambiguous) return 0
      }
      // UUID matching runs before this weak lookup. Exclude independent
      // conversations before counting candidates, including on legacy replays.
      compatibleDoi += ' AND NOT EXISTS (SELECT 1 FROM ai_chats WHERE articleId=local_articles.id)'
    }
    if (link.length > 0 && !protectedMatch) {
      // A verified revision belongs to its historical DOI owner even
      // when a publisher has since reassigned the URL to another paper.
      if (replay > 0) {
        if (!legacyOwner) return replay
        const prior: LiteratureItem | null = await DBHelper.queryLiteratureItemById(replay)
        if (prior && !await disputedType(replay, prior.itemType)) return replay
      }
      const linked: Array<LiteratureItem> = await DBHelper.queryLiteratureItemsFromSql(
        select + 'trim(link) = ?' + compatibleDoi +
        (weakArchive ? " ORDER BY (trim(coalesce(doi,'')) <> ''), deletedAt, id LIMIT 2" :
          ' ORDER BY deletedAt, id LIMIT 2'), [link])
      if (weakArchive && linked.length === 2 && !linked[0].doi && linked[1].doi) linked.pop()
      if (rejectAmbiguous && !title && linked.length > 1) {
        throw new Error(ServiceMsg.format('lt_ambiguous_item', [link]))
      }
      if (linked.length === 1) {
        const row: LiteratureItem = linked[0]
        if (!(archiveKeys && !doi && row.doi && archiveKeys.has('doi:' + DBHelper.importDoi(row.doi)) &&
          !await DBHelper.boundArchiveLink(row)) &&
          (!title || !row.title.trim() || DBHelper.identityText(row.title) === title) &&
          (!author || !row.author.trim() || DBHelper.identityText(row.author) === author) &&
          (!item.year || !row.year || row.year === item.year) &&
          !await disputedType(row.id, row.itemType) &&
          (!legacySource || !!row.doi ||
            !DBHelper.legacyDescriptionConflict(item, row.itemType, row.keywords, row.summary, row.dateAdded)) &&
          (!archiveKeys || (!DBHelper.sparseConflict(item, row.itemType, row.summary,
            !row.author.trim() && !row.year && !row.doi) &&
            DBHelper.compatibleCitation(item, DBHelper.citationFields(row)))) &&
          (!legacyOwner || !!row.doi || await legacyOwner(row.id, 'same'))) return row.id
      }
    }
    // A title-less archive can still replay its exact, linked copy.
    // Never let an empty title select another work at the same URL.
    if (!title && !(link && protectedMatch && onProtectedLegacy)) return 0
    // Either side may contain combining marks, tabs or non-breaking spaces.
    // Filter identifiers in SQLite, then compare both text fields before
    // applying the ambiguity limit. SQLite lower/trim only cover ASCII.
    const citation: string[] = ['publication', 'volume', 'issue', 'pages', 'publisher', 'conference']
    const legacyReplay: boolean = protectedMatch && !!onProtectedLegacy
    const allowLinkEnrichment: boolean = !!legacyOwner && weakArchive && (!exactArchiveLink || !!link) && !exactArchiveDoi &&
      !!title && (!!author || item.year > 0 || DBHelper.citationFields(item).some((part: string): boolean => !!part))
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id, title, author, link, doi, itemType, summary, keywords, dateAdded, dateModified, ' + citation.join(', ') +
      (legacyReplay ? ", (SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey='legacyCopy:' || local_articles.id) AS legacyCopy" : '') +
      ' FROM local_articles WHERE ' + active + 'year = ?' + compatibleDoi +
      // Skip unrelated printable ASCII titles in SQLite. All other rows
      // still need Unicode normalization or whitespace folding.
      " AND (lower(trim(title)) = ? OR instr(title,'  ') > 0 OR title GLOB '*[^ -~]*')" +
      " AND (? = '' OR trim(coalesce(link,'')) IN ('', ?))" +
      // Only a live row can supply a missing URL. A trash clock belongs
      // to the exact link (including an explicitly unlinked work).
      " AND ((deletedAt = 0 AND ? = 0) OR trim(coalesce(link,'')) = ?)",
        [item.year, title, link, link, !allowLinkEnrichment && (weakArchive || exactArchiveLink || exactArchiveDoi) ? 1 : 0, link])
    // Archive metadata can address an unlinked sibling in its own right.
    // Loose lookups (including legacy ZIP identity checks) still require
    // uniqueness across *all* compatible rows.
    const preferUnlinked: boolean = rejectAmbiguous && !activeOnly && !link && !doi
    let match: number = 0
    let matches: number = 0
    let unlinked: number = 0
    let unlinkedCount: number = 0
    let enriched: number = 0
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        if (DBHelper.identityText(DBHelper.safeGetString(rows, 'title')) !== title ||
          DBHelper.identityText(DBHelper.safeGetString(rows, 'author')) !== author) continue
        if (archiveKeys && !doi &&
          archiveKeys.has('doi:' + DBHelper.importDoi(DBHelper.safeGetString(rows, 'doi')))) continue
        if (legacyOwner && !DBHelper.safeGetString(rows, 'doi').trim()) {
          const id: number = DBHelper.safeGetLong(rows, 'id')
          if (allowLinkEnrichment && DBHelper.safeGetString(rows, 'link').trim() !== link) {
            // A missing URL may be filled by a later backup of the same
            // work. Never use a weaker match ahead of an exact address.
            if ((!item.dateAdded || DBHelper.safeGetLong(rows, 'dateAdded') === item.dateAdded) &&
              DBHelper.safeGetString(rows, 'itemType') === item.itemType &&
              citation.every((column: string, index: number): boolean =>
                DBHelper.identityText(DBHelper.safeGetString(rows, column)) === DBHelper.citationFields(item)[index]) &&
              await legacyOwner(id, exactArchiveLink ? 'numbered' : 'enrich')) enriched = enriched === 0 ? id : -1
            continue
          }
          if (!await legacyOwner(id, 'same')) continue
        }
        // A sparse summary is editable. In the protected branch below a
        // changed description still needs independent replay evidence.
        if (archiveKeys && !legacyReplay && DBHelper.sparseConflict(item, DBHelper.safeGetString(rows, 'itemType'),
          DBHelper.safeGetString(rows, 'summary'), !DBHelper.safeGetString(rows, 'doi'))) continue
        if (protectedMatch && (DBHelper.safeGetString(rows, 'doi').trim() ||
          DBHelper.safeGetString(rows, 'link').trim() !== link ||
          DBHelper.citationFields(item).some((value: string, index: number): boolean =>
            value !== DBHelper.identityText(DBHelper.safeGetString(rows, citation[index]))))) continue
        const anonymousType: boolean = !protectedMatch && await disputedType(DBHelper.safeGetLong(rows, 'id'),
          DBHelper.safeGetString(rows, 'itemType'))
        if (anonymousType && DBHelper.safeGetString(rows, 'doi').trim()) continue
        if (legacySource && !protectedMatch && !DBHelper.safeGetString(rows, 'doi').trim() &&
          DBHelper.legacyDescriptionConflict(item, DBHelper.safeGetString(rows, 'itemType'),
            DBHelper.safeGetString(rows, 'keywords'), DBHelper.safeGetString(rows, 'summary'),
            DBHelper.safeGetLong(rows, 'dateAdded'), anonymousType)) {
          // Ordinary copies imported by older versions have no receipt.
          // Only an exact, earlier citation with independently confirmed
          // children can explain the type change as a local edit.
          const modified: number = DBHelper.safeGetLong(rows, 'dateModified')
          const canReview: boolean = anonymousType && (!!item.year || !!author) &&
            DBHelper.identityText(DBHelper.safeGetString(rows, 'keywords')) === DBHelper.identityText(item.keywords ?? '')
          if (!matchesLegacy || !(item.dateAdded > 0 && item.dateModified > 0 && (canReview || item.dateModified < modified)) ||
            DBHelper.safeGetLong(rows, 'dateAdded') !== item.dateAdded ||
            DBHelper.safeGetString(rows, 'link').trim() !== link ||
            DBHelper.citationFields(item).some((value: string, index: number): boolean =>
              value !== DBHelper.identityText(DBHelper.safeGetString(rows, citation[index]))) ||
            !await matchesLegacy(DBHelper.safeGetLong(rows, 'id'), '', modified, canReview, true, false)) continue
        }
        if (protectedMatch) {
          const sameType: boolean = DBHelper.safeGetString(rows, 'itemType') === item.itemType
          const sameKeywords: boolean = DBHelper.identityText(DBHelper.safeGetString(rows, 'keywords')) ===
            DBHelper.identityText(item.keywords ?? '')
          const marker: string = legacyReplay ? DBHelper.safeGetString(rows, 'legacyCopy') : ''
          if (marker && marker.split('\n')[0] !== String(item.dateAdded ?? 0)) continue
          const created: number = DBHelper.safeGetLong(rows, 'dateAdded')
          if (legacyReplay && !marker && created > 0 && item.dateAdded > 0 && created !== item.dateAdded) continue
          const sameDescription: boolean = sameKeywords && sameType &&
            DBHelper.identityText(DBHelper.safeGetString(rows, 'summary')) === DBHelper.identityText(item.summary ?? '')
          if (!sameDescription && (!legacyReplay || !matchesLegacy ||
            !await matchesLegacy(DBHelper.safeGetLong(rows, 'id'), marker, DBHelper.safeGetLong(rows, 'dateModified'),
              !!item.year || !!author, sameKeywords && !chatDescription, sameType))) continue
        }
        if (archiveKeys && !DBHelper.compatibleCitation(item, citation.map((column: string): string =>
          DBHelper.identityText(DBHelper.safeGetString(rows, column))))) continue
        match = DBHelper.safeGetLong(rows, 'id')
        matches++
        if (preferUnlinked && !DBHelper.safeGetString(rows, 'link').trim()) {
          unlinkedCount++
          if (!DBHelper.safeGetString(rows, 'doi').trim()) unlinked = match
        }
        if (matches > 1 && (!preferUnlinked || unlinkedCount > 1)) break
      }
      if (!matches && enriched > 0) return enriched
      if (matches <= 1) return match
      if (unlinkedCount === 1 && unlinked > 0) return unlinked
      if (rejectAmbiguous) throw new Error(ServiceMsg.format('lt_ambiguous_item', [item.title]))
      return 0
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async queryAllLiteratureItems(): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('deletedAt', 0)
    predicates.orderByDesc('dateAdded')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, DBHelper.ITEM_COLUMNS)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Lightweight identity projection for large import de-duplication. */
  static async queryLiteratureIdentityItems(): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('deletedAt', 0)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(
      predicates, ['id', 'title', 'author', 'year', 'doi'])
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const item: LiteratureItem = new LiteratureItem()
        item.id = DBHelper.safeGetLong(resultSet, 'id')
        item.title = DBHelper.safeGetString(resultSet, 'title')
        item.author = DBHelper.safeGetString(resultSet, 'author')
        item.year = DBHelper.safeGetLong(resultSet, 'year')
        item.doi = DBHelper.safeGetString(resultSet, 'doi')
        results.push(item)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryAllLiteratureItemIds(storedPaths?: Set<string>): Promise<Array<number>> {
    if (!DBHelper.store) return []
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      storedPaths ? 'SELECT id, filePath FROM local_articles ORDER BY id' : 'SELECT id FROM local_articles ORDER BY id')
    try {
      const ids: Array<number> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        ids.push(DBHelper.safeGetLongByIndex(resultSet, 0))
        if (storedPaths) {
          const path: string = DBHelper.safeGetString(resultSet, 'filePath')
          if (path) storedPaths.add(path)
        }
      }
      return ids
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Query one UI page without materializing the complete library in memory. */
  static async queryLiteratureItemsPage(offset: number, limit: number): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const safeOffset: number = Math.max(0, Math.floor(offset))
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('deletedAt', 0).orderByDesc('dateAdded').orderByDesc('id').limitAs(safeLimit)
    if (safeOffset > 0) predicates.offsetAs(safeOffset)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, DBHelper.ITEM_COLUMNS)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryLiteratureItemsKeysetPage(
    beforeDateAdded: number,
    beforeId: number,
    limit: number
  ): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const firstPage: boolean = beforeId <= 0
    const sql: string = firstPage ?
      `SELECT ${DBHelper.ITEM_COLUMNS.join(', ')} FROM local_articles ` +
        'WHERE deletedAt = 0 ORDER BY dateAdded DESC, id DESC LIMIT ?' :
      `SELECT ${DBHelper.ITEM_COLUMNS.join(', ')} FROM local_articles ` +
        'WHERE deletedAt = 0 AND (dateAdded < ? OR (dateAdded = ? AND id < ?)) ' +
        'ORDER BY dateAdded DESC, id DESC LIMIT ?'
    const args: Array<relationalStore.ValueType> = firstPage ? [safeLimit] :
      [beforeDateAdded, beforeDateAdded, beforeId, safeLimit]
    return DBHelper.queryLiteratureItemsFromSql(sql, args)
  }

  /**
   * Trash a local row because a cloud tombstone (another device's deletion)
   * supersedes it. Only deletedAt is stamped — every other field stays
   * untouched, so a later restore brings the item back exactly as it was.
   */
  static async trashLiteratureItemPreservingModified(expected: LiteratureItem,
    deletedAt: number): Promise<LiteratureItem> {
    const values: relationalStore.ValuesBucket = { 'deletedAt': deletedAt }
    return DBHelper.guardedImportUpdate(expected, values, undefined, 0, deletedAt)
  }

  // Backward compatible alias
  static async queryAllLocalArticles(): Promise<Array<LiteratureItem>> {
    return DBHelper.queryAllLiteratureItems()
  }

  static async queryLiteratureItemsByCollectionId(collectionId: number): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const cols: string = DBHelper.ITEM_COLUMNS.map((c: string): string => 'la.' + c).join(', ')
    const sql: string = `SELECT ${cols} FROM local_articles la INNER JOIN collection_articles ca ON la.id = ca.articleId WHERE ca.collectionId = ${collectionId} AND la.deletedAt = 0 ORDER BY la.dateAdded DESC`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryLiteratureItemsByCollectionIdPage(
    collectionId: number,
    offset: number,
    limit: number
  ): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store || collectionId <= 0) return []
    const safeOffset: number = Math.max(0, Math.floor(offset))
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const cols: string = DBHelper.ITEM_COLUMNS.map((c: string): string => 'la.' + c).join(', ')
    const sql: string = `SELECT ${cols} FROM local_articles la INNER JOIN collection_articles ca ` +
      'ON la.id = ca.articleId WHERE ca.collectionId = ? AND la.deletedAt = 0 ' +
      'ORDER BY la.dateAdded DESC LIMIT ? OFFSET ?'
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      sql, [collectionId, safeLimit, safeOffset])
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryLiteratureItemsByCollectionIdKeysetPage(
    collectionId: number,
    beforeDateAdded: number,
    beforeId: number,
    limit: number
  ): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store || collectionId <= 0) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const cols: string = DBHelper.ITEM_COLUMNS.map((column: string): string => 'la.' + column).join(', ')
    const firstPage: boolean = beforeId <= 0
    const sql: string = firstPage ?
      `SELECT ${cols} FROM local_articles la INNER JOIN collection_articles ca ` +
        'ON la.id = ca.articleId WHERE ca.collectionId = ? AND la.deletedAt = 0 ' +
        'ORDER BY la.dateAdded DESC, la.id DESC LIMIT ?' :
      `SELECT ${cols} FROM local_articles la INNER JOIN collection_articles ca ` +
        'ON la.id = ca.articleId WHERE ca.collectionId = ? AND la.deletedAt = 0 ' +
        'AND (la.dateAdded < ? OR (la.dateAdded = ? AND la.id < ?)) ' +
        'ORDER BY la.dateAdded DESC, la.id DESC LIMIT ?'
    const args: Array<relationalStore.ValueType> = firstPage ? [collectionId, safeLimit] :
      [collectionId, beforeDateAdded, beforeDateAdded, beforeId, safeLimit]
    return DBHelper.queryLiteratureItemsFromSql(sql, args)
  }

  // Backward compatible alias
  static async queryLocalArticlesByCollectionId(collectionId: number): Promise<Array<LiteratureItem>> {
    return DBHelper.queryLiteratureItemsByCollectionId(collectionId)
  }

  static async queryUnfiledLiteratureItems(): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const cols: string = DBHelper.ITEM_COLUMNS.map((c: string): string => 'la.' + c).join(', ')
    const sql: string = `SELECT ${cols} FROM local_articles la WHERE la.deletedAt = 0 AND la.id NOT IN (SELECT articleId FROM collection_articles) ORDER BY la.dateAdded DESC`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryUnfiledLiteratureItemsPage(
    offset: number,
    limit: number
  ): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const safeOffset: number = Math.max(0, Math.floor(offset))
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const cols: string = DBHelper.ITEM_COLUMNS.map((c: string): string => 'la.' + c).join(', ')
    const sql: string = `SELECT ${cols} FROM local_articles la WHERE la.deletedAt = 0 ` +
      'AND la.id NOT IN (SELECT articleId FROM collection_articles) ' +
      'ORDER BY la.dateAdded DESC LIMIT ? OFFSET ?'
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      sql, [safeLimit, safeOffset])
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryUnfiledLiteratureItemsKeysetPage(
    beforeDateAdded: number,
    beforeId: number,
    limit: number
  ): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const cols: string = DBHelper.ITEM_COLUMNS.map((column: string): string => 'la.' + column).join(', ')
    const firstPage: boolean = beforeId <= 0
    const sql: string = firstPage ?
      `SELECT ${cols} FROM local_articles la WHERE la.deletedAt = 0 ` +
        'AND NOT EXISTS (SELECT 1 FROM collection_articles ca WHERE ca.articleId = la.id) ' +
        'ORDER BY la.dateAdded DESC, la.id DESC LIMIT ?' :
      `SELECT ${cols} FROM local_articles la WHERE la.deletedAt = 0 ` +
        'AND NOT EXISTS (SELECT 1 FROM collection_articles ca WHERE ca.articleId = la.id) ' +
        'AND (la.dateAdded < ? OR (la.dateAdded = ? AND la.id < ?)) ' +
        'ORDER BY la.dateAdded DESC, la.id DESC LIMIT ?'
    const args: Array<relationalStore.ValueType> = firstPage ? [safeLimit] :
      [beforeDateAdded, beforeDateAdded, beforeId, safeLimit]
    return DBHelper.queryLiteratureItemsFromSql(sql, args)
  }

  private static async queryLiteratureItemsFromSql(
    sql: string,
    args: Array<relationalStore.ValueType>
  ): Promise<Array<LiteratureItem>> {
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql, args)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // Backward compatible alias
  static async queryUnfiledLocalArticles(): Promise<Array<LiteratureItem>> {
    return DBHelper.queryUnfiledLiteratureItems()
  }

  static async queryRecentLiteratureItems(limit: number): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const daysAgo: number = Date.now() - 30 * 24 * 60 * 60 * 1000
    const cols: string = DBHelper.ITEM_COLUMNS.join(', ')
    const sql: string = `SELECT ${cols} FROM local_articles WHERE deletedAt = 0 AND dateAdded >= ${daysAgo} ORDER BY dateAdded DESC LIMIT ${limit}`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // Backward compatible alias
  static async queryRecentLocalArticles(limit: number): Promise<Array<LiteratureItem>> {
    return DBHelper.queryRecentLiteratureItems(limit)
  }

  static async queryStarredLiteratureItems(): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('isStarred', 1).and().equalTo('deletedAt', 0).orderByDesc('dateAdded')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, DBHelper.ITEM_COLUMNS)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // Backward compatible alias
  static async queryStarredLocalArticles(): Promise<Array<LiteratureItem>> {
    return DBHelper.queryStarredLiteratureItems()
  }

  static importDoi(value: string): string {
    return value.trim().toLowerCase().replace(/^doi:\s*/, '').replace(/^https?:\/\/(dx\.)?doi\.org\/\s*/, '').trim()
  }

  // Match importDoi on stored identifiers without rewriting historical rows.
  // Use the very same expression for archive lookup, interactive lookup and the index.
  private static doiColumn(column: string = 'doi'): string {
    const spaces: string = 'char(9,10,11,12,13,32,160,5760,8192,8193,8194,8195,8196,8197,8198,' +
      '8199,8200,8201,8202,8232,8233,8239,8287,12288,65279)'
    const raw: string = 'lower(trim(' + column + ',' + spaces + '))'
    const named: string = "(CASE WHEN substr(" + raw + ",1,4)='doi:' THEN ltrim(substr(" +
      raw + ',5),' + spaces + ') ELSE ' + raw + ' END)'
    let expression: string = 'CASE '
    const prefixes: string[] = ['https://doi.org/', 'http://doi.org/', 'https://dx.doi.org/', 'http://dx.doi.org/']
    for (let i: number = 0; i < prefixes.length; i++) {
      const prefix: string = prefixes[i]
      expression += "WHEN substr(" + named + ",1," + prefix.length + ")='" + prefix +
        "' THEN ltrim(substr(" + named + ',' + (prefix.length + 1) + '),' + spaces + ') '
    }
    return '(' + expression + 'ELSE ' + named + ' END)'
  }

  // Network metadata may return after another import published a PDF or the
  // user changed their reading state. Only enrichment owns these fields.
  static async updateSmartImportMetadata(item: LiteratureItem, missingPath: string = '',
    expectedDoi?: string): Promise<LiteratureItem> {
    const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    where.equalTo('id', item.id).and().equalTo('deletedAt', 0)
    let changed: boolean = false
    const result: LiteratureItem = await DBHelper.runTransaction<LiteratureItem>(async (): Promise<LiteratureItem> => {
      // Compare against the latest committed row. A failed lookup can return
      // only a DOI/URL, and a real title may have been entered during lookup.
      const current: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(item.id)
      if (current === null) throw new Error('Import target is unavailable')
      const doi: string = DBHelper.importDoi(current.doi)
      const incomingDoi: string = DBHelper.importDoi(item.doi)
      if ((expectedDoi !== undefined && doi !== DBHelper.importDoi(expectedDoi)) ||
        (doi.length > 0 && incomingDoi.length > 0 && doi !== incomingDoi)) {
        throw new Error('Import target DOI changed')
      }
      if (!doi && incomingDoi) {
        // A lookup performed before fetching metadata cannot reserve a DOI.
        // Keep the explicit target untouched rather than moving its download.
        const owner: LiteratureItem | null = await DBHelper.queryLiteratureItemByDoi(incomingDoi)
        if (owner !== null && owner.id !== item.id) throw new Error('该 DOI 已属于其他文献')
      }
      const before: relationalStore.ValuesBucket = DBHelper.literatureItemValues(current)
      const incoming: relationalStore.ValuesBucket = DBHelper.literatureItemValues(item)
      const fields: string[] = ['author', 'publication', 'doi', 'keywords', 'summary', 'link',
        'itemType', 'volume', 'issue', 'pages', 'publisher', 'conference']
      const values: relationalStore.ValuesBucket = {}
      for (let i: number = 0; i < fields.length; i++) {
        const key: string = fields[i]
        if (!(before[key] as string).trim() && (incoming[key] as string).trim()) values[key] = incoming[key]
      }
      const title: string = current.title.trim()
      const candidate: string = item.title.trim()
      if (candidate && (!title || ((title === current.doi || title === current.link) &&
        candidate !== item.doi && candidate !== item.link))) values['title'] = candidate
      if (current.year <= 0 && item.year > 0) values['year'] = item.year
      if (missingPath && current.filePath === missingPath && await DBHelper.queryPrimaryAttachment(item.id) === null) {
        values['filePath'] = ''
        values['hasPrimaryAttachment'] = 0
      }
      if (Object.keys(values).length === 0) {
        DBHelper.finishBibtexInsert(item.id)
        return current
      }
      const now: number = Date.now()
      values['dateModified'] = Math.max(now, current.dateModified + 1)
      if (await DBHelper.updateUnlocked(values, where) !== 1) throw new Error('Import target is unavailable')
      await DBHelper.insertCloudEventUnlocked(item.id, '', 'update', now)
      const merged: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(item.id)
      if (merged === null) throw new Error('Import target is unavailable')
      DBHelper.finishBibtexInsert(item.id)
      changed = true
      return merged
    })
    if (changed) DBHelper.notifyCommittedImport()
    return result
  }

  // Never turn a committed import into a failed file handoff because the
  // observing page disappeared during the write.
  private static notifyCommittedImport(): void {
    try {
      DBHelper.notifyCloudChange()
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Import change notification failed: ' + (e as Error).message)
    }
  }

  /** Only apply metadata fields the user changed. Read, compare, write and enqueue
   * the sync event under the same writer lock, including the old citation address. */
  static async saveArticleMetadata(expected: LiteratureItem, edited: LiteratureItem,
    requireUnchangedDoi: boolean = false): Promise<LiteratureItem> {
    const id = expected.id
    if (id <= 0 || edited.id !== id || expected.deletedAt !== 0) throw new Error('metadata_missing')
    const before = DBHelper.literatureItemValues(expected)
    const incoming = DBHelper.literatureItemValues(edited)
    let changed = false
    const result = await DBHelper.runTransaction<LiteratureItem>(async (): Promise<LiteratureItem> => {
      const current = await DBHelper.queryActiveLiteratureItemById(id)
      if (!current || current.dateAdded !== expected.dateAdded) throw new Error('metadata_missing')
      if (requireUnchangedDoi && current.doi !== expected.doi) throw new Error('metadata_conflict')
      const stored = DBHelper.literatureItemValues(current)
      const patch: relationalStore.ValuesBucket = {}
      const editable: string[] = ['title', 'author', 'year', 'publication', 'doi', 'keywords', 'summary', 'link',
        'itemType', 'volume', 'issue', 'pages', 'publisher', 'conference', 'isStarred', 'place', 'edition', 'accessDate']
      for (const key of editable) {
        if (before[key] === incoming[key] || stored[key] === incoming[key]) continue
        if (stored[key] !== before[key]) throw new Error('metadata_conflict')
        patch[key] = incoming[key]
      }
      if (Object.keys(patch).length === 0) return current
      if (patch['title'] !== undefined && !edited.title.trim()) throw new Error('metadata_title')
      if (patch['year'] !== undefined && (!Number.isInteger(edited.year) || edited.year < 0 || edited.year > 9999)) {
        throw new Error('metadata_year')
      }
      const now = Date.now()
      const revision = Math.max(now, current.dateModified + 1)
      patch['dateModified'] = revision
      const where = new relationalStore.RdbPredicates('local_articles')
      where.equalTo('id', id).and().equalTo('deletedAt', 0)
      if (await DBHelper.updateUnlocked(patch, where) !== 1) throw new Error('metadata_missing')
      const updated = await DBHelper.queryActiveLiteratureItemById(id)
      if (!updated) throw new Error('metadata_missing')
      if (!current.doi.trim() && current.title.trim() && (current.year || current.author.trim()) &&
        (updated.doi.trim() || DBHelper.artifactCitationHash(current) !== DBHelper.artifactCitationHash(updated))) {
        const hash = DBHelper.artifactCitationHash(current)
        await DBHelper.executeSqlUnlocked('INSERT OR IGNORE INTO item_sync_keys (itemId, syncKey) VALUES (?, ?)',
          [id, util.generateRandomUUID(true)])
        await DBHelper.executeSqlUnlocked(
          'INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) ' +
          'SELECT ?, syncKey FROM item_sync_keys WHERE itemId=?', ['artifactOwner:' + hash, id])
      }
      await DBHelper.insertCloudEventUnlocked(id, '', 'update', now, revision)
      changed = true
      return updated
    })
    if (changed) DBHelper.notifyLibraryChangedForSync()
    return result
  }

  static async updateLiteratureItem(item: LiteratureItem): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', item.id)
    // Clock-skew defense: the stamp never regresses below the stored value
    // (a device with a wrong clock would otherwise make its edits invisible
    // to the sync watermark forever).
    const now: number = Date.now()
    let stamp: number = now
    let prev: LiteratureItem | null = null
    try {
      prev = await DBHelper.queryLiteratureItemById(item.id)
      if (prev !== null && prev.dateModified > now) stamp = prev.dateModified + 1
    } catch (_skewCheckError) {
    }
    if (prev && !prev.doi?.trim() && prev.title?.trim() && (prev.year || prev.author?.trim())) {
      // Remember the address before a local edit can free it for another
      // work, even if this client has never published an archive.
      const previous: string = DBHelper.artifactCitationHash(prev)
      if (item.doi?.trim() || previous !== DBHelper.artifactCitationHash(item)) {
        await DBHelper.artifactAddressConflict(item.id, previous, await DBHelper.ensureItemSyncKey(item.id))
      }
    }
    const valueBucket: relationalStore.ValuesBucket = {
      'title': item.title,
      'author': item.author,
      'year': item.year,
      'publication': item.publication,
      'doi': item.doi,
      'keywords': item.keywords,
      'summary': item.summary,
      'filePath': item.filePath,
      'fileType': item.fileType,
      'link': item.link,
      'readStatus': item.readStatus,
      'isStarred': item.isStarred ? 1 : 0,
      'dateModified': stamp,
      'itemType': item.itemType,
      'volume': item.volume,
      'issue': item.issue,
      'pages': item.pages,
      'publisher': item.publisher,
      'conference': item.conference,
      'hasPrimaryAttachment': item.hasPrimaryAttachment ? 1 : 0
    }
    DBHelper.addTypeValues(valueBucket, item)
    await DBHelper.safeUpdate(valueBucket, predicates)
    await DBHelper.recordCloudSyncEvent(item.id, '', 'update')
  }

  /**
   * Merge only the empty fields of an existing article with imported data.
   * Uses targeted UPDATE SET clauses to avoid overwriting existing data.
   */
  static async mergeEmptyFields(
    expected: LiteratureItem,
    fields: Array<string>,
    values: Array<string | number>,
    createdEvents: number[] = []
  ): Promise<LiteratureItem> {
    const changes: relationalStore.ValuesBucket = { 'dateModified': Date.now() }
    for (let i: number = 0; i < fields.length; i++) {
      if (fields[i] !== 'bibKey' && fields[i] !== 'bibKeyLocked') changes[fields[i]] = values[i]
    }
    const after: LiteratureItem = await DBHelper.guardedImportUpdate(expected, changes, createdEvents)
    DBHelper.notifyLibraryChangedForSync()
    return after
  }

  // Backward compatible alias
  static async updateLocalArticle(article: LiteratureItem): Promise<void> {
    return DBHelper.updateLiteratureItem(article)
  }

  static async updateLocalArticleFilePath(id: number, filePath: string, primaryId: string): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', id)
    const valueBucket: relationalStore.ValuesBucket = {
      'filePath': filePath,
      'fileType': 'pdf',
      'dateModified': Date.now()
    }
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      if ((await DBHelper.queryPrimaryAttachment(id))?.id !== primaryId) {
        throw new Error('Primary attachment changed during the storage switch')
      }
      await DBHelper.updateUnlocked(valueBucket, predicates)
    })
    await DBHelper.recordCloudSyncEvent(id, '', 'update')
  }

  static async queryAllLiteratureItemsWithFiles(): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.notEqualTo('filePath', '').and().equalTo('deletedAt', 0)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, DBHelper.ITEM_COLUMNS)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async hasLegacyLiteratureFiles(): Promise<boolean> {
    if (!DBHelper.store) return false
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT 1 AS found FROM local_articles WHERE deletedAt = 0 AND filePath != '' LIMIT 1")
    try {
      return DBHelper.safeGoToNextRow(resultSet)
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Keyset page used by migration because each processed row clears filePath. */
  static async queryLiteratureItemsWithFilesAfterId(
    afterId: number,
    limit: number
  ): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const safeAfterId: number = Math.max(0, Math.floor(afterId))
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const sql: string = `SELECT ${DBHelper.ITEM_COLUMNS.join(', ')} FROM local_articles ` +
      `WHERE deletedAt = 0 AND filePath != '' AND id > ${safeAfterId} ORDER BY id ASC LIMIT ${safeLimit}`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryArticlesMissingAuthor(): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const sql: string = `SELECT ${DBHelper.ITEM_COLUMNS.join(', ')} FROM local_articles WHERE deletedAt = 0 AND (author IS NULL OR author = '') AND doi IS NOT NULL AND doi != ''`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryArticlesMissingAuthorPage(
    afterId: number,
    limit: number
  ): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const safeAfterId: number = Math.max(0, Math.floor(afterId))
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const sql: string = `SELECT ${DBHelper.ITEM_COLUMNS.join(', ')} FROM local_articles ` +
      'WHERE deletedAt = 0 AND id > ? AND (author IS NULL OR author = \'\') ' +
      'AND doi IS NOT NULL AND doi != \'\' ORDER BY id ASC LIMIT ?'
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      sql, [safeAfterId, safeLimit])
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // Backward compatible alias
  static async queryAllLocalArticlesWithFiles(): Promise<Array<LiteratureItem>> {
    return DBHelper.queryAllLiteratureItemsWithFiles()
  }

  /** Only a new, unmodified, unpublished BibTeX row can be undone by the
   * category dialog. Never delete a file or a relation added by another task. */
  static async rollbackBibtexInsert(item: LiteratureItem, collectionId: number,
    link: BibtexSaveResult): Promise<boolean> {
    return DBHelper.rollbackOwnedImport(item, collectionId, link)
  }

  // The picker and BibTeX dialog must both protect intervening user edits,
  // including changes to dependent rows which do not touch the parent clock.
  static async rollbackOwnedImport(item: LiteratureItem, collectionId: number, link: BibtexSaveResult,
    attachment: Attachment | null = null, cleanup?: () => Promise<boolean>,
    recoverFiles?: () => Promise<void>): Promise<boolean> {
    return DBHelper.permanentlyDeleteLiteratureItem(item.id, undefined, item, async (): Promise<boolean> => {
      if (!cleanup && !DBHelper.provisionalBibtex.has(item.id)) return false
      if (collectionId > 0 && DBHelper.pendingLinks.get(item.id + ':' + collectionId) !== link) return false
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        "SELECT 1 FROM cloud_sync_events WHERE itemId=? AND operation='create' AND status='pending' " +
        'AND NOT EXISTS (SELECT 1 FROM collection_articles WHERE articleId=? AND collectionId<>?) ' +
        'AND NOT EXISTS (SELECT 1 FROM notes WHERE articleId=?) ' +
        'AND NOT EXISTS (SELECT 1 FROM note_revisions WHERE articleId=?) ' +
        'AND NOT EXISTS (SELECT 1 FROM article_tags WHERE articleId=?) ' +
        'AND NOT EXISTS (SELECT 1 FROM pdf_annotations WHERE articleId=?) ' +
        'AND NOT EXISTS (SELECT 1 FROM pdf_reading_states WHERE articleId=?) ' +
        'AND NOT EXISTS (SELECT 1 FROM ai_chats WHERE articleId=?) LIMIT 1',
        [item.id, item.id, collectionId, item.id, item.id, item.id, item.id, item.id, item.id])
      try {
        if (!DBHelper.safeGoToNextRow(rows)) return false
      } finally {
        DBHelper.safeClose(rows)
      }
      const files: Attachment[] = await DBHelper.queryAttachmentsByItemId(item.id)
      if (attachment === null) {
        if (files.length > 0) return false
      } else if (files.length !== 1 || files[0].id !== attachment.id ||
        files[0].fileName !== attachment.fileName || files[0].relativePath !== attachment.relativePath ||
        files[0].fileSize !== attachment.fileSize || files[0].isPrimary !== attachment.isPrimary ||
        files[0].createdTime !== attachment.createdTime) return false
      if (cleanup && !await cleanup()) {
        if (recoverFiles) await recoverFiles()
        return false
      }
      return true
    }, recoverFiles)
  }

  /** Mark a confirmed damaged legacy copy without changing a concurrent repair. */
  static async markRecoveryFragment(item: LiteratureItem): Promise<boolean> {
    return DBHelper.setRecoveryType(item, 'pdf-fragment', (): boolean => true)
  }

  static async clearRecoveryFragment(item: LiteratureItem, validate: () => boolean): Promise<boolean> {
    if (item.fileType !== 'pdf-fragment') return false
    return DBHelper.setRecoveryType(item, 'pdf', validate)
  }

  private static async setRecoveryType(item: LiteratureItem, fileType: string,
    validate: () => boolean): Promise<boolean> {
    return DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      if (!item.filePath || await DBHelper.queryPrimaryAttachment(item.id) || !validate()) return false
      const owner: relationalStore.RdbPredicates = DBHelper.legacyOwner(item)
      if (await DBHelper.updateUnlocked({ 'fileType': fileType }, owner) !== 1) return false
      if (!validate()) throw new Error('Legacy file changed during recovery')
      return true
    })
  }

  /** Keep an unremovable new copy discoverable even if attachment registration failed.
   * Never overwrite a concurrently added primary, a reused hex ID or an edited path. */
  static async retainFailedImportFile(attachment: Attachment, exists: () => boolean,
    bindAttachment: boolean = true, expectedDoi?: string, separate: boolean = false,
    reuseCopy?: (saved: Attachment) => Promise<boolean>): Promise<number> {
    const retainedId: number = await DBHelper.runTransaction<number>(async (): Promise<number> => {
      if (await DBHelper.queryAttachmentById(attachment.id)) throw new Error('Attachment ID reused')
      const current: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(attachment.itemId)
      const files: Attachment[] = await DBHelper.queryAttachmentsByItemId(attachment.itemId)
      if (!exists()) return 0
      if (separate && bindAttachment && reuseCopy) {
        // Two failed repairs can arrive together. Look up the committed
        // candidates under the same writer lock as the recovery insert.
        const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
          "SELECT a.* FROM attachments a JOIN local_articles i ON i.id=a.itemId " +
          "WHERE i.deletedAt=0 AND i.title LIKE '待恢复 - %' AND a.isPrimary=1 AND a.fileName=? AND a.fileSize=?",
          [attachment.fileName, attachment.fileSize])
        const candidates: Attachment[] = []
        try {
          while (DBHelper.safeGoToNextRow(rows)) candidates.push(DBHelper.readAttachmentFromRow(rows))
        } finally {
          DBHelper.safeClose(rows)
        }
        for (let i: number = 0; i < candidates.length; i++) {
          if (await reuseCopy(candidates[i])) return candidates[i].itemId
        }
        if (!exists()) return 0
      }
      let ownerId: number = attachment.itemId
      if (!separate && current && !files.length && !current.filePath &&
        (expectedDoi === undefined || DBHelper.importDoi(current.doi) === DBHelper.importDoi(expectedDoi))) {
        const owner: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
        owner.equalTo('id', attachment.itemId).and().equalTo('deletedAt', 0).and().equalTo('filePath', '')
        if (await DBHelper.updateUnlocked({ 'filePath': attachment.relativePath, 'fileType': 'pdf' }, owner) !== 1) {
          throw new Error('Recovery owner changed')
        }
      } else {
        // A replacement may have the same filename as the original. Never
        // publish both in one item's directory.
        const recovery: LiteratureItem = new LiteratureItem()
        // The title is part of the sync identity for a DOI-free recovery.
        recovery.title = '待恢复 - ' + attachment.fileName + ' [' + attachment.id + ']'
        recovery.itemType = 'journalArticle'
        recovery.fileType = !bindAttachment && attachment.fileSize <= 100 ? 'pdf-fragment-known' : 'pdf'
        recovery.filePath = attachment.relativePath
        ownerId = await DBHelper.insertLiteratureUnlocked(recovery)
      }
      if (bindAttachment) {
        // Backups enumerate attachment rows. Commit the owner, flag, and
        // attachment together so even a failed replacement can be exported.
        const now: number = Date.now()
        await DBHelper.insertUnlocked('attachments', {
          'id': attachment.id, 'itemId': ownerId, 'fileName': attachment.fileName,
          'relativePath': attachment.relativePath, 'fileSize': attachment.fileSize,
          'mimeType': attachment.mimeType, 'isPrimary': 1,
          'createdTime': attachment.createdTime > 0 ? attachment.createdTime : now
        }, false)
        const linked: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
        linked.equalTo('id', ownerId)
        if (await DBHelper.updateUnlocked({ 'hasPrimaryAttachment': 1 }, linked) !== 1) {
          throw new Error('Missing recovery item')
        }
        await DBHelper.insertCloudEventUnlocked(ownerId, attachment.id, 'create', now)
        if (!exists()) throw new Error('Recovery file no longer available')
      }
      return ownerId
    })
    if (retainedId > 0) DBHelper.notifyCommittedImport()
    return retainedId
  }

  static async permanentlyDeleteLiteratureItem(id: number, expectedDeletedAt?: number,
    expectedItem?: LiteratureItem, cleanupOwnedFiles?: () => Promise<boolean>,
    recoverFiles?: () => Promise<void>, expectedAttachments?: Attachment[],
    purgePlans?: Map<string, string>): Promise<boolean> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    let readyToCommit: boolean = false
    let confirmed: boolean = false
    // Run before releasing the writer queue. A fresh transaction also
    // prevents a failed rollback from exposing an uncommitted deletion.
    const reconcile: () => Promise<void> = async (): Promise<void> => {
      if (readyToCommit && expectedDeletedAt !== undefined) {
        DBHelper.safeBeginTransaction()
        try {
          // A transient read error after COMMIT is not evidence of rollback.
          // Keep the same clean snapshot and the writer queue for the retry.
          for (let attempt: number = 0; attempt < 2; attempt++) {
            try {
              confirmed = await DBHelper.queryLiteratureItemById(id, true) === null
              break
            } catch (error) {
              if (attempt === 0) continue
              // The full item cursor may still be unavailable. Query just
              // the committed row count, without decoding any article fields.
              const result: relationalStore.ResultSet = await DBHelper.safeQuerySql(
                'SELECT COUNT(*) AS remaining FROM local_articles WHERE id=?', [id])
              try {
                const count: number = DBHelper.safeGoToNextRow(result) ?
                  DBHelper.safeGetLong(result, 'remaining', -1) : -1
                if (count < 0) throw error as Error
                confirmed = count === 0
              } finally {
                DBHelper.safeClose(result)
              }
            }
          }
        } finally {
          DBHelper.safeRollBack()
        }
      }
      if (!confirmed && recoverFiles) await recoverFiles()
    }
    const removed: boolean = await DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      if (expectedItem !== undefined) {
        const current: LiteratureItem | null = await DBHelper.queryLiteratureItemById(id)
        if (current === null || JSON.stringify(current) !== JSON.stringify(expectedItem)) return false
        if (await DBHelper.hasPendingCloudSyncEventForItem(id, 'annotation')) return false
        // Hold the same write queue through ownership checks and file cleanup.
        // The cleanup callback must never enqueue a database write.
        if (cleanupOwnedFiles !== undefined && !await cleanupOwnedFiles()) return false
      }
      // Claim the exact trash entry before touching its dependents. Import rollbacks
      // explicitly remove newly-created rows and have no trash timestamp.
      const artPred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
      artPred.equalTo('id', id)
      let purged: LiteratureItem | null = null
      if (expectedDeletedAt !== undefined) {
        if (!(expectedDeletedAt > 0)) return false
        // A newly registered file has no pre-delete snapshot or reservation.
        // Check the full attachment set under the same lock as the row delete.
        if (expectedAttachments) {
          const current: Attachment[] = await DBHelper.queryAttachmentsByItemId(id, true)
          if (current.length !== expectedAttachments.length) return false
          const expected: Map<string, string> = new Map<string, string>()
          for (const file of expectedAttachments) expected.set(file.id, JSON.stringify(file))
          for (const file of current) {
            if (expected.get(file.id) !== JSON.stringify(file)) return false
          }
        }
        purged = await DBHelper.queryLiteratureItemById(id)
        artPred.and().equalTo('deletedAt', expectedDeletedAt)
      }
      if (await DBHelper.deleteUnlocked(artPred) !== 1) {
        if (recoverFiles) await recoverFiles()
        return false
      }
      if (purged !== null) await DBHelper.retainDeletionUnlocked(purged)
      await DBHelper.executeSqlUnlocked('DELETE FROM item_sync_keys WHERE itemId=?', [id])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', ['sparseAddress:' + id])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', ['legacyCopy:' + id])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', ['legacyRow:' + id])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?',
        [DBHelper.ARTICLE_VISIT_PREFIX + id])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', ['undatedOrigin:' + id])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', ['syntheticRevision:' + id])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', ['restoreBase:' + id])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey GLOB ?', ['legacyAttachment:' + id + ':*'])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey GLOB ?', ['legacySeen:' + id + ':*'])
      await DBHelper.executeSqlUnlocked(
        "DELETE FROM citeora_app_metadata WHERE metadataKey GLOB 'legacySource:*' AND metadataValue=?", [String(id)])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', ['deleteBases:' + id])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey GLOB ?', ['pdfRestore:' + id + ':*'])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey GLOB ?', ['pdfVersion:' + id + ':*'])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey GLOB ?', ['unlinkedPdf:' + id + ':*'])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey GLOB ?', ['bound:unlinkedPdf:' + id + ':*'])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey GLOB ?', ['trDraft:' + id + ':*'])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey GLOB ?', ['pdfFallback:' + id + ':*'])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', ['artifactScope:' + id])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', ['priorPublic:' + id])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', ['artifactCollision:' + id])
      await DBHelper.executeSqlUnlocked(
        "DELETE FROM citeora_app_metadata WHERE metadataKey GLOB 'archiveOrigin:*' AND metadataValue=?", [id.toString()])
      if (DBHelper.migrationStore === DBHelper.store) await DBHelper.archiveMigrationCopyUnlocked(id)
      if (expectedItem !== undefined) {
        // Only an import rollback owns these events. Trash cleanup must keep
        // its pending deletion so other devices still see the change.
        await DBHelper.executeSqlUnlocked(
          "DELETE FROM cloud_sync_events WHERE itemId = ? AND status = 'pending'", [id])
      }
      const attachPred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
      attachPred.equalTo('itemId', id)
      await DBHelper.deleteUnlocked(attachPred)
      const notePred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('notes')
      notePred.equalTo('articleId', id)
      await DBHelper.deleteUnlocked(notePred)
      await DBHelper.executeSqlUnlocked('DELETE FROM note_revisions WHERE articleId=?', [id])
      const annotationPred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('pdf_annotations')
      annotationPred.equalTo('articleId', id)
      await DBHelper.deleteUnlocked(annotationPred)
      await DBHelper.executeSqlUnlocked(
        'DELETE FROM ai_messages WHERE chatId IN (SELECT id FROM ai_chats WHERE articleId = ?)', [id])
      const aiChatPred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('ai_chats')
      aiChatPred.equalTo('articleId', id)
      await DBHelper.deleteUnlocked(aiChatPred)
      const readingPred: relationalStore.RdbPredicates =
        new relationalStore.RdbPredicates('pdf_reading_states')
      readingPred.equalTo('articleId', id)
      await DBHelper.deleteUnlocked(readingPred)
      const atPred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('article_tags')
      atPred.equalTo('articleId', id)
      await DBHelper.deleteUnlocked(atPred)
      const caPred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collection_articles')
      caPred.equalTo('articleId', id)
      await DBHelper.deleteUnlocked(caPred)
      await DBHelper.executeSqlUnlocked('DELETE FROM tags WHERE id NOT IN (SELECT DISTINCT tagId FROM article_tags)')
      if (expectedDeletedAt !== undefined && purgePlans) {
        for (const attachmentId of purgePlans.keys()) {
          await DBHelper.executeSqlUnlocked(
            'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
            ['pdfCleanup:' + attachmentId + ':' + id + ':' + expectedDeletedAt, purgePlans.get(attachmentId) ?? ''])
        }
      }
      readyToCommit = true
      return true
    }, reconcile).catch((error: Error): boolean => {
      if (confirmed) return true
      throw error
    })
    if (removed) DBHelper.notifyLibraryChangedForSync()
    return removed
  }

  static async moveLiteratureItemToTrash(id: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    if (id <= 0) return
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', id).and().equalTo('deletedAt', 0)
    // A failed event write must leave the row active. Replaying the same
    // gesture on an already removed item cannot advance its deletion clock.
    const moved = await DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      const now = Date.now()
      const values: relationalStore.ValuesBucket = { 'deletedAt': now, 'dateModified': now }
      if (await DBHelper.updateUnlocked(values, predicates) !== 1) return false
      await DBHelper.recordCloudSyncEvent(id, '', 'delete', now)
      return true
    })
    if (moved) DBHelper.notifyCommittedImport()
  }

  static async moveLiteratureItemToTrashFromCloud(id: number, deletedAt: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    if (id <= 0 || deletedAt <= 0) return
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', id).and().equalTo('deletedAt', 0)
    const values: relationalStore.ValuesBucket = {
      'deletedAt': deletedAt,
      'dateModified': deletedAt
    }
    await DBHelper.safeUpdate(values, predicates)
  }

  // Only another verified projection can refresh the alternate for this trip.
  // Once the real trash file has appeared a zero read must never demote it.
  static async recordTrashFallback(row: Attachment, path: string = '', digest: string = '',
    projected: boolean = false): Promise<void> {
    const key: string = 'pdfFallback:' + row.itemId + ':' + row.id
    const evidence: string = digest ? digest + '\n' + path : 'primary'
    const prefix: string = "l.deletedAt||':'||a.createdTime||':'||a.fileName||char(10)"
    await DBHelper.safeExecuteSql(
      'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) SELECT ?,' + prefix + '||? FROM attachments a ' +
      'JOIN local_articles l ON l.id=a.itemId WHERE a.itemId=? AND a.id=? AND a.fileName=? AND a.createdTime=? AND l.deletedAt>0 ' +
      'AND NOT EXISTS (SELECT 1 FROM citeora_app_metadata WHERE metadataKey=? AND (metadataValue=' + prefix + '||? OR ' +
      "(?<>'' AND ((instr(metadataValue," + prefix + ")=1 AND (?=0 OR metadataValue=" + prefix + "||'primary')) " +
      "OR (?=0 AND substr(metadataValue,1,1)=char(10))))))",
      [key, evidence, row.itemId, row.id, row.fileName, row.createdTime, key, evidence, digest,
        projected ? 1 : 0, projected ? 1 : 0])
  }

  static async updatePdfRestoreIntent(row: Attachment, intent: string, replacement: string): Promise<void> {
    await DBHelper.safeExecuteSql('UPDATE citeora_app_metadata SET metadataValue=? WHERE metadataKey=? AND metadataValue=?',
      [replacement, 'pdfRestore:' + row.itemId + ':' + row.id, intent])
  }

  static async restoreLiteratureItemFromTrash(id: number, root: string = ''): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    if (id <= 0) throw new Error('Invalid trash entry')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', id).and().greaterThan('deletedAt', 0)
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const stamp = Date.now()
      const values: relationalStore.ValuesBucket = { 'deletedAt': 0, 'dateModified': stamp }
      // The next projection can run after a restart. Bind the user's
      // restore to the exact attachment generation and storage location.
      if (root) {
        // A pre-upgrade receipt contains no generation. If the primary is
        // missing or reads as empty, leave the item in the trash for retry
        // after a fresh projection, even if an old alternate is still readable.
        const stale: relationalStore.ResultSet = await DBHelper.safeQuerySql(
          "SELECT 1 FROM attachments a JOIN citeora_app_metadata m ON m.metadataKey='pdfFallback:'||a.itemId||':'||a.id " +
          'WHERE a.itemId=? AND substr(m.metadataValue,1,1)=char(10) LIMIT 1', [id])
        try {
          if (DBHelper.safeGoToNextRow(stale)) throw new Error('Refresh unscoped PDF fallback before restore')
        } finally {
          DBHelper.safeClose(stale)
        }
        const prefix: string = "l.deletedAt||':'||a.createdTime||':'||a.fileName||char(10)"
        await DBHelper.executeSqlUnlocked(
          "INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) " +
          "SELECT 'pdfRestore:'||a.itemId||':'||a.id,a.createdTime||':'||a.fileName||'/'||?||coalesce((" +
          'SELECT CASE WHEN instr(metadataValue,' + prefix + ')=1 THEN substr(metadataValue,length(' + prefix + ')) ' +
          'END FROM citeora_app_metadata ' +
          "WHERE metadataKey='pdfFallback:'||a.itemId||':'||a.id),'') " +
          "FROM attachments a JOIN local_articles l ON l.id=a.itemId WHERE a.itemId=? AND l.deletedAt>0",
          [root, id])
      }
      if (await DBHelper.updateUnlocked(values, predicates) !== 1) {
        throw new Error('Trash entry is no longer available')
      }
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey GLOB ?', ['pdfFallback:' + id + ':*'])
      await DBHelper.recordCloudSyncEvent(id, '', 'restore', stamp)
    })
    DBHelper.notifyCommittedImport()
  }

  // Historical receipts include the literal order and spelling of fields.
  // Load just this owner's hashes once rather than issuing a query for each
  // admissible representation of the same archive input.
  static async legacyReceiptValues(prefix: string): Promise<Map<string, string>> {
    const receipts: Map<string, string> = new Map<string, string>()
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT metadataKey, metadataValue FROM citeora_app_metadata WHERE metadataKey GLOB ?', [prefix + '*'])
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        receipts.set(DBHelper.safeGetStringByIndex(rows, 0).slice(prefix.length), DBHelper.safeGetStringByIndex(rows, 1))
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    return receipts
  }

  // The trash row used to carry this clock. Retain the minimum identity
  // needed for archive matching even after automatic or manual purging.
  static async archiveHint(key: string): Promise<string> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey=?', [key])
    try {
      return DBHelper.safeGoToNextRow(rows) ? DBHelper.safeGetStringByIndex(rows, 0) : ''
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async beginBackupRestore(digest: string, task: string): Promise<void> {
    if (!/^[a-f0-9]{64}$/.test(digest)) throw new Error('备份摘要无效')
    await DBHelper.safeExecuteSql(
      'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
      ['backupTask:' + digest, task])
  }

  private static async clearBackupRestoreUnlocked(digest: string): Promise<void> {
    if (!/^[a-f0-9]{64}$/.test(digest)) throw new Error('备份摘要无效')
    await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', ['backupTask:' + digest])
    await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey GLOB ?',
      ['backupRow:' + digest + ':*'])
  }

  static async forgetBackupRestore(digest: string): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      await DBHelper.clearBackupRestoreUnlocked(digest)
    })
  }

  static async finishPdfIntent(key: string, value: string): Promise<void> {
    await DBHelper.safeExecuteSql('DELETE FROM citeora_app_metadata WHERE metadataKey=? AND metadataValue=?',
      [key, value])
  }

  // A provider can remain read-only after the last open PDF was edited.
  // Commit the bytes and their receipt together in the private database.
  // The isolation name is unique to one committed deletion attempt.
  static async savePurgeRecovery(isolation: string, receipt: string, bytes: Uint8Array,
    prior: string = ''): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const previous: string = await DBHelper.archiveHint('pdfEdit:' + isolation)
      if (previous) {
        if (previous === receipt) return
        if (previous !== prior) throw new Error('A different PDF edit is pending')
        await DBHelper.executeSqlUnlocked('UPDATE citeora_app_metadata SET metadataValue=? WHERE metadataKey=?',
          [receipt, 'pdfEdit:' + isolation])
        return
      }
      if (prior || !bytes.length) throw new Error('The PDF recovery receipt has changed')
      await DBHelper.executeSqlUnlocked('INSERT INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
        ['pdfEditBytes:' + isolation, bytes])
      await DBHelper.executeSqlUnlocked('INSERT INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
        ['pdfEdit:' + isolation, receipt])
    })
  }

  static async readPurgeRecovery(isolation: string, size: number): Promise<Uint8Array> {
    const bytes: Uint8Array = new Uint8Array(size)
    // Keep each result row below the storage provider's cursor limit.
    for (let offset: number = 0; offset < size; offset += 256 * 1024) {
      const count: number = Math.min(size - offset, 256 * 1024)
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT substr(metadataValue,?,?) FROM citeora_app_metadata WHERE metadataKey=? AND length(metadataValue)=?',
        [offset + 1, count, 'pdfEditBytes:' + isolation, size])
      try {
        if (!DBHelper.safeGoToNextRow(rows)) throw new Error('Missing PDF recovery bytes')
        const block: Uint8Array = rows.getBlob(0)
        if (block.length !== count) throw new Error('Incomplete PDF recovery block')
        bytes.set(block, offset)
      } catch (error) {
        throw new Error('Cannot read PDF recovery block: ' + (error as Error).message)
      } finally {
        DBHelper.safeClose(rows)
      }
    }
    return bytes
  }

  // Only needed if an edit grows past the bounded snapshot while its
  // original descriptor is being detached. Keep chunks and the receipt
  // atomic, without constructing one unbounded SQLite value.
  static async savePurgeStream(isolation: string,
    collect: (append: (block: Uint8Array) => Promise<void>) => Promise<string>): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      if (await DBHelper.archiveHint('pdfEdit:' + isolation)) throw new Error('A PDF edit is already pending')
      let offset: number = 0
      // A provider may return only a handful of bytes per read.
      const chunk: Uint8Array = new Uint8Array(256 * 1024)
      let used: number = 0
      const flush = async (): Promise<void> => {
        await DBHelper.executeSqlUnlocked('INSERT INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
          ['pdfEditPart:' + isolation + ':' + offset, chunk.slice(0, used)])
        offset += used
        used = 0
      }
      const receipt: string = await collect(async (block: Uint8Array): Promise<void> => {
        let index: number = 0
        while (index < block.length) {
          const count: number = Math.min(chunk.length - used, block.length - index)
          chunk.set(block.subarray(index, index + count), used)
          used += count
          index += count
          if (used === chunk.length) await flush()
        }
      })
      if (!receipt) throw new Error('Incomplete recovery stream')
      if (used) await flush()
      if (!offset) throw new Error('Empty recovery stream')
      await DBHelper.executeSqlUnlocked('INSERT INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
        ['pdfEdit:' + isolation, receipt])
    })
  }

  static async purgeStreamBlock(isolation: string, offset: number): Promise<Uint8Array> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey=?',
      ['pdfEditPart:' + isolation + ':' + offset])
    try {
      if (!DBHelper.safeGoToNextRow(rows)) throw new Error('Missing PDF stream block')
      const block: Uint8Array = rows.getBlob(0)
      if (!block.length || block.length > 256 * 1024) throw new Error('Invalid PDF stream block')
      return block
    } catch (error) {
      throw new Error('Cannot load PDF stream: ' + (error as Error).message)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async finishPurgeRecovery(isolation: string, receipt: string): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      if (await DBHelper.archiveHint('pdfEdit:' + isolation) !== receipt) return
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey IN (?,?)',
        ['pdfEdit:' + isolation, 'pdfEditBytes:' + isolation])
      const prefix: string = 'pdfEditPart:' + isolation + ':'
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE substr(metadataKey,1,length(?))=?',
        [prefix, prefix])
    })
  }

  static async guardPrivatePurge(id: string, owner: string): Promise<string> {
    // Two attempts on the same trash generation must not release one
    // another's protection on rollback.
    const key: string = 'pdfPurge:' + id + ':' + util.generateRandomUUID(true)
    await DBHelper.safeExecuteSql('INSERT INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
      [key, owner])
    return key
  }

  // A commit error does not prove a rollback. Release this attempt only if
  // the article is still present, under the same write lock as the check.
  static async cancelPrivatePurge(key: string, owner: string, itemId: number): Promise<void> {
    await DBHelper.safeExecuteSql(
      'DELETE FROM citeora_app_metadata WHERE metadataKey=? AND metadataValue=? ' +
      'AND EXISTS (SELECT 1 FROM local_articles WHERE id=?)', [key, owner, itemId])
  }

  // Discover outstanding work from the original reservations as well as
  // retry records. Files may already be gone when the last write failed.
  static async pendingPrivatePurges(): Promise<Map<string, string>> {
    const pending: Map<string, string> = new Map<string, string>()
    const receipts: Map<string, string> = new Map<string, string>()
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT metadataKey,metadataValue FROM citeora_app_metadata WHERE " +
      "(metadataKey GLOB 'pdfPurge:*' OR metadataKey GLOB 'pdfVacated:*') " +
      "AND NOT EXISTS (SELECT 1 FROM local_articles WHERE id=CAST(metadataValue AS INTEGER))")
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const key: string = DBHelper.safeGetString(rows, 'metadataKey')
        const id: string = key.split(':')[1]
        const owner: string = DBHelper.safeGetString(rows, 'metadataValue')
        if (!/^[0-9a-fA-F]{8}$/.test(id) || !/^[1-9]\d*:[1-9]\d*$/.test(owner) ||
          DBHelper.releasingPurges.has(id)) continue
        // A completed purge can predate reuse of this directory. Its
        // receipt is only a fallback, never a competing active generation.
        if (key.startsWith('pdfVacated:')) {
          receipts.set(id, owner)
          continue
        }
        if (!pending.has(id) || pending.get(id) === owner) pending.set(id, owner)
        else pending.set(id, '')
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    receipts.forEach((value: string, id: string): void => {
      if (!pending.has(id)) pending.set(id, value)
    })
    return pending
  }

  // Only verified PDF removal may schedule a retry of the remaining metadata.
  static async deferPrivateMetadata(id: string, owner: string): Promise<void> {
    const prefix: string = 'pdfPurge:' + id + ':'
    await DBHelper.safeExecuteSql(
      'INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) SELECT ?,? WHERE EXISTS (' +
      'SELECT 1 FROM citeora_app_metadata WHERE substr(metadataKey,1,length(?))=? AND metadataValue=?)',
      [prefix + 'metadata', owner, prefix, prefix, owner])
  }

  // Hand off to a durable guard before releasing the individual attempts.
  // A commit can succeed even when its acknowledgement never reaches us.
  static async finishPrivatePurge(id: string, owner: string, clear: () => boolean): Promise<boolean> {
    const prefix: string = 'pdfPurge:' + id
    return DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      if (!clear()) return false
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataValue=? AND ' +
        '(metadataKey=? OR substr(metadataKey,1,length(?))=?)', [owner, prefix, prefix + ':', prefix + ':'])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?',
        ['pdfCleanup:' + id + ':' + owner])
      await DBHelper.executeSqlUnlocked('INSERT INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
        [prefix + ':check:' + owner, owner])
      // This separate receipt outlives the final guard deletion and process
      // termination. A later sweep may retire it only for an absent directory.
      await DBHelper.executeSqlUnlocked(
        'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
        ['pdfVacated:' + id, owner])
      return clear()
    })
  }

  // An orphan sweep in the same process can run between the last SQLite
  // commit and its continuation. Keep it away until the directory is checked.
  private static readonly releasingPurges: Set<string> = new Set<string>()

  static async releasePrivatePurge(id: string, owner: string, clear: () => boolean): Promise<boolean> {
    if (DBHelper.releasingPurges.has(id)) return false
    DBHelper.releasingPurges.add(id)
    try {
      if (!await DBHelper.finishPrivatePurge(id, owner, clear)) return false
      const key: string = 'pdfPurge:' + id + ':check:' + owner
      if (!clear()) {
        // Keep the checkpoint even if registering the new arrival fails.
        await DBHelper.guardPrivatePurge(id, owner)
        await DBHelper.finishPdfIntent(key, owner)
        return false
      }
      let clean: boolean = false
      try {
        await DBHelper.finishPdfIntent(key, owner)
      } finally {
        // A lost acknowledgement must not cause another release attempt
        // in place of re-establishing protection for an arriving file.
        clean = clear()
        if (!clean) {
          try {
            await DBHelper.guardPrivatePurge(id, owner)
          } catch (_offline) {
            await DBHelper.guardPrivatePurge(id, owner)
          }
        }
      }
      return clean
    } finally {
      DBHelper.releasingPurges.delete(id)
    }
  }

  static async hasPrivatePurge(id: string): Promise<boolean> {
    if (DBHelper.releasingPurges.has(id)) return true
    const prefix: string = 'pdfPurge:' + id
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT 1 FROM citeora_app_metadata WHERE metadataKey=? OR metadataKey GLOB ? LIMIT 1', [prefix, prefix + ':*'])
    try {
      return DBHelper.releasingPurges.has(id) || DBHelper.safeGoToNextRow(rows)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  // Evidence belongs to one trip to the trash. A restore followed by
  // another deletion must not reuse the previous deletion's aliases.
  static async retainedDeletionBases(item: LiteratureItem): Promise<string[] | undefined> {
    const saved: string = await DBHelper.archiveHint('deleteBases:' + item.id)
    if (!saved) return undefined
    const fields: string[] = saved.split('\n')
    if (fields.shift() !== String(item.deletedAt)) return undefined
    return fields.filter((hash: string): boolean => /^[0-9a-f]{64}$/.test(hash)).slice(0, 64)
  }

  private static async retainDeletionUnlocked(item: LiteratureItem): Promise<void> {
    const doi: string = DBHelper.importDoi(item.doi ?? '')
    const title: string = doi ? '' : DBHelper.identityText(item.title ?? '')
    const author: string = doi ? '' : DBHelper.identityText(item.author ?? '')
    const year: number = doi ? 0 : (item.year ?? 0)
    const link: string = doi ? '' : (item.link ?? '').trim()
    if (!doi && !title) return
    const fields: string[] = DBHelper.citationFields(item)
    const citation: string = !doi && fields.some((field: string): boolean => !!field) ? JSON.stringify(fields) : ''
    const identity: string = doi ? 'doi:' + doi : 'full:' + JSON.stringify([title, year.toString(), author, link]) + citation
    const entry: Record<string, string | number | string[] | boolean> = {
      'key': doi ? identity : 'meta:' + title + '|' + year.toString() + '|' + author.split(',')[0],
      'doi': doi, 'title': title, 'author': author, 'year': year, 'link': link, 'deletedAt': item.deletedAt,
      'citation': citation
    }
    const changes: Map<string, string> = new Map<string, string>()
    if (!doi) {
      const current: string = await DBHelper.itemSyncOrigin(item.id)
      entry['origin'] = DBHelper.validItemOrigin(current) ? current : util.generateRandomUUID(true)
      const aliases: string[] | undefined = (await DBHelper.itemSyncAliases(item.id)).get(item.id)
      if (aliases?.length) entry['aliases'] = aliases
      const bases: string[] | undefined = await DBHelper.retainedDeletionBases(item)
      if (bases) {
        entry['originOnly'] = true
        if (bases.length) entry['priorBases'] = bases
      }
    }
    // A scoped DOI sibling owns only its own deletion clock. Retiring its
    // trash row must not turn that clock into a library-wide DOI deletion.
    let doiOwner = doi ? await DBHelper.archiveHint('org.doi.' + item.id) : ''
    // Purge can precede the very first cloud export. Without a previous
    // binding no remote owner can be proven, so never broadcast a public
    // deletion that could remove a surviving local DOI sibling.
    if (doi && !doiOwner && (await DBHelper.getRestoreCandidates(item)).some(
      (other: LiteratureItem): boolean => other.id !== item.id)) doiOwner = util.generateRandomUUID(true)
    if (doiOwner) entry['origin'] = doiOwner
    const address = doiOwner ? 'doi2:' + JSON.stringify([identity, doiOwner]) : identity
    changes.set(doi ? address : 'origin:' + entry['origin'], JSON.stringify(entry))
    await DBHelper.rememberRemoteDeletesUnlocked(changes)
  }

  static async queryRemoteDeletes(storedKeys?: string[]): Promise<string[]> {
    const records: string[] = []
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT identityKey,payload FROM archive_remote_deletes ORDER BY identityKey')
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        records.push(DBHelper.safeGetString(rows, 'payload'))
        if (storedKeys) storedKeys.push(DBHelper.safeGetString(rows, 'identityKey'))
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    return records
  }

  private static async rememberRemoteDeletesUnlocked(changes: Map<string, string>): Promise<void> {
    const keys: string[] = Array.from(changes.keys())
    for (let i: number = 0; i < keys.length; i++) {
      const key: string = keys[i]
      const payload: string = changes.get(key) ?? ''
      const clock: number = (JSON.parse(payload) as Record<string, number>)['deletedAt']
      if (!Number.isSafeInteger(clock) || clock === 0) throw new Error('Invalid archive deletion clock')
      if (clock < 0) {
        // A real row now owns this revision. Never discard a newer marker.
        await DBHelper.executeSqlUnlocked(
          'DELETE FROM archive_remote_deletes WHERE identityKey = ? AND deletedAt <= ?', [key, -clock])
      } else {
        await DBHelper.executeSqlUnlocked(
          'INSERT OR REPLACE INTO archive_remote_deletes (identityKey, deletedAt, payload) ' +
          'SELECT ?, ?, ? WHERE NOT EXISTS (SELECT 1 FROM archive_remote_deletes WHERE identityKey = ? AND deletedAt > ?)',
          [key, clock, payload, key, clock])
      }
    }
  }

  static async queryTrashedLiteratureItems(): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.greaterThan('deletedAt', 0).orderByDesc('deletedAt')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, DBHelper.ITEM_COLUMNS)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryTrashedLiteratureItemsPage(offset: number, limit: number): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const safeOffset: number = Math.max(0, Math.floor(offset))
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.greaterThan('deletedAt', 0).orderByDesc('deletedAt').orderByDesc('id').limitAs(safeLimit)
    if (safeOffset > 0) predicates.offsetAs(safeOffset)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, DBHelper.ITEM_COLUMNS)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryTrashedLiteratureItemsKeysetPage(
    beforeDeletedAt: number,
    beforeId: number,
    limit: number,
    expireBefore: number = Number.MAX_SAFE_INTEGER
  ): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const safeBeforeDeletedAt: number = beforeDeletedAt > 0 && beforeDeletedAt <= Number.MAX_SAFE_INTEGER ?
      Math.floor(beforeDeletedAt) : 0
    const safeBeforeId: number = beforeId > 0 && beforeId <= Number.MAX_SAFE_INTEGER ? Math.floor(beforeId) : 0
    const firstPage: boolean = safeBeforeDeletedAt <= 0 || safeBeforeId <= 0
    const columns: string = DBHelper.ITEM_COLUMNS.join(', ')
    const sql: string = `SELECT ${columns} FROM local_articles WHERE deletedAt > 0 AND deletedAt <= ? ` +
      (firstPage ? '' : 'AND (deletedAt < ? OR (deletedAt = ? AND id < ?)) ') +
      'ORDER BY deletedAt DESC, id DESC LIMIT ?'
    const args: Array<relationalStore.ValueType> = firstPage ? [expireBefore, safeLimit] :
      [expireBefore, safeBeforeDeletedAt, safeBeforeDeletedAt, safeBeforeId, safeLimit]
    return DBHelper.queryLiteratureItemsFromSql(sql, args)
  }

  static async queryExpiredTrashItemIds(expireBefore: number): Promise<Array<number>> {
    if (!DBHelper.store) return []
    const sql: string = `SELECT id FROM local_articles WHERE deletedAt > 0 AND deletedAt <= ${expireBefore} ORDER BY deletedAt ASC`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      const ids: Array<number> = []
      while (DBHelper.safeGoToNextRow(resultSet)) ids.push(DBHelper.safeGetLong(resultSet, 'id'))
      return ids
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryExpiredTrashItemIdsPage(
    expireBefore: number,
    afterDeletedAt: number,
    afterId: number,
    limit: number
  ): Promise<Array<number>> {
    if (!DBHelper.store) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id FROM local_articles WHERE deletedAt > 0 AND deletedAt <= ? ' +
      'AND (deletedAt > ? OR (deletedAt = ? AND id > ?)) ORDER BY deletedAt ASC, id ASC LIMIT ?',
      [expireBefore, afterDeletedAt, afterDeletedAt, afterId, safeLimit])
    try {
      const ids: Array<number> = []
      while (DBHelper.safeGoToNextRow(resultSet)) ids.push(DBHelper.safeGetLongByIndex(resultSet, 0))
      return ids
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryTrashCount(): Promise<number> {
    if (!DBHelper.store) return 0
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT COUNT(*) AS cnt FROM local_articles WHERE deletedAt > 0')
    try {
      return DBHelper.safeGoToNextRow(resultSet) ? DBHelper.safeGetLong(resultSet, 'cnt') : 0
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static matchesLibrarySearch(item: LiteratureItem, needle: string): boolean {
    return (item.title ?? '').toLowerCase().includes(needle) ||
      (item.author ?? '').toLowerCase().includes(needle) ||
      (item.keywords ?? '').toLowerCase().includes(needle) ||
      (item.summary ?? '').toLowerCase().includes(needle) ||
      (item.doi ?? '').toLowerCase().includes(needle) ||
      (item.publication ?? '').toLowerCase().includes(needle)
  }

  /**
   * Filter before pagination. A negative collection id denotes the unfiled view.
   * Sort codes: ±1 year, ±2 title, 3 oldest first. Zero keeps the legacy
   * newest-first search and its empty-query behavior.
   */
  static async searchLibraryPage(
    query: string, collectionId: number, trash: boolean, before: LiteratureItem | null, limit: number,
    yearOrder: number = 0
  ): Promise<Array<LiteratureItem>> {
    const byYear: boolean = yearOrder === 1 || yearOrder === -1
    const byTitle: boolean = Math.abs(yearOrder) === 2
    const ascending: boolean = yearOrder === 2 || yearOrder === 3
    const needle: string = query.trim().toLowerCase()
    if (!DBHelper.store || (!byYear && !byTitle && !ascending && needle.length === 0)) return []
    const args: Array<relationalStore.ValueType> = []
    // Collapse missing and nonpositive years into a single trailing group.
    // ID descending breaks ties identically in both directions.
    const key: string = byTitle ? "IFNULL(title, '') COLLATE NOCASE" :
      byYear ? 'MAX(0, IFNULL(CAST(year AS INTEGER), 0))' :
      (trash ? 'deletedAt' : 'dateAdded')
    const order: string = yearOrder === 1 ? `${key} = 0, ${key} ASC` : key + (ascending ? ' ASC' : ' DESC')
    const direction: string = ascending ? '>' : '<'
    let sql: string = `SELECT ${DBHelper.ITEM_COLUMNS.join(', ')} FROM local_articles la WHERE ` +
      (trash ? 'deletedAt > 0' : 'deletedAt = 0')
    if (collectionId < 0) {
      sql += ' AND NOT EXISTS (SELECT 1 FROM collection_articles ca WHERE ca.articleId = la.id)'
    } else if (collectionId > 0) {
      sql += ' AND EXISTS (SELECT 1 FROM collection_articles ca WHERE ca.articleId = la.id AND ca.collectionId = ?)'
      args.push(collectionId)
    }
    const fields: string[] = ['title', 'author', 'keywords', 'summary', 'doi', 'publication']
    // SQLite lower() can be ASCII-only. Preserve ArkTS casing for accented
    // names and other cased scripts, scanning bounded pages in that case.
    const nonAscii: string = query.replace(/[\x00-\x7F]/g, '')
    const unicodeCase: boolean = nonAscii.toUpperCase() !== nonAscii.toLowerCase()
    if (!unicodeCase && needle.length > 0) {
      const matches: string[] = []
      for (let i: number = 0; i < fields.length; i++) {
        matches.push(`instr(lower(${fields[i]}), ?) > 0`)
        args.push(needle)
      }
      sql += ` AND (${matches.join(' OR ')})`
    }
    const results: LiteratureItem[] = []
    const size: number = Math.max(1, Math.min(limit, 500))
    let last: LiteratureItem | null = before
    while (results.length < size) {
      let pageSql: string = sql
      const bindings: Array<relationalStore.ValueType> = args.slice()
      if (last !== null) {
        const cursor: number = byYear ? (last.year > 0 ? Math.floor(last.year) : 0) :
          (trash ? last.deletedAt : last.dateAdded)
        if (byTitle || ascending) {
          pageSql += ` AND (${key} ${direction} ? OR (${key} = ? AND id ${direction} ?))`
          const value: relationalStore.ValueType = byTitle ? last.title ?? '' : cursor
          bindings.push(value, value, last.id)
        } else if (yearOrder === 1 && cursor === 0) {
          pageSql += ` AND ${key} = 0 AND id < ?`
          bindings.push(last.id)
        } else {
          const after: string = yearOrder === 1 ? `${key} = 0 OR ${key} > ?` : `${key} < ?`
          pageSql += ` AND (${after} OR (${key} = ? AND id < ?))`
          bindings.push(cursor, cursor, last.id)
        }
      }
      bindings.push(size)
      const page = await DBHelper.queryLiteratureItemsFromSql(
        pageSql + ` ORDER BY ${order}, id ` + (ascending ? 'ASC' : 'DESC') + ' LIMIT ?', bindings)
      if (!unicodeCase) return page
      for (let i: number = 0; i < page.length && results.length < size; i++) {
        if (DBHelper.matchesLibrarySearch(page[i], needle)) results.push(page[i])
      }
      if (page.length < size) break
      last = page[page.length - 1]
    }
    return results
  }

  // Apply facets before ranking and paging. Never filter the first 500 hits
  // from the older quick-search API: later matches must remain reachable.
  static async searchWorkspace(query: string, field: number, period: number, collectionId: number,
    order: number, offset: number): Promise<WorkspaceSearchPage> {
    const empty: WorkspaceSearchPage = { rows: [], total: 0 }
    const needle = query.trim()
    if (!DBHelper.store || (!needle && !period && !collectionId)) return empty
    const fields: string[] = field === 1 ? ['title'] : field === 2 ? ['summary'] :
      ['title', 'author', 'keywords', 'summary', 'doi', 'publication']
    const conditions: string[] = ['la.deletedAt = 0']
    const args: relationalStore.ValueType[] = []
    if (period === 1) conditions.push('la.year >= 2020')
    if (period === 2) conditions.push('la.year BETWEEN 1 AND 2019')
    if (collectionId > 0) {
      conditions.push('EXISTS (SELECT 1 FROM collection_articles ca WHERE ca.articleId=la.id AND ca.collectionId=?)')
      args.push(collectionId)
    } else if (collectionId < 0) {
      conditions.push('NOT EXISTS (SELECT 1 FROM collection_articles ca WHERE ca.articleId=la.id)')
    }
    // unicode61 treats a run of Han characters as one token. Match those terms
    // anywhere in a field, including when other rows have exact FTS prefixes.
    // Keep FTS prefix matching for the remaining terms in a mixed query.
    // The unicode61 tokenizer drops the distinguishing symbols in C++, C#,
    // pH-5 and dotted identifiers. Match these literals before count/paging.
    const parts = needle.split(/\s+/).filter((word: string) => word.length > 0)
    // Tokenizers can silently discard punctuation even when MATCH returns hits.
    // Use bound substrings for technical identifiers, percentages and formulae.
    const symbolic = /[+#./%_<>~=!@^&|:*$?\\[\]{}≤≥±≠×÷µ‰-]/
    const literalTerms = parts.filter((word: string) => symbolic.test(word))
    const words = parts.filter((word: string) => !symbolic.test(word))
      .join(' ').replace(/["'*()]/g, ' ').split(/\s+/).filter((word: string) => word.length > 0)
    const han = /[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]|[\ud840-\ud87f][\udc00-\udfff]/
    const containsHan = han.test(needle)
    const prefixes = words.filter((word: string) => !han.test(word))
    const text = fields.map((name: string) => "IFNULL(la." + name + ",'')").join(' || char(10) || ')
    for (const term of literalTerms) {
      conditions.push('instr(lower(' + text + '), lower(?)) > 0')
      args.push(term)
    }
    if (containsHan) {
      for (const word of words) {
        if (!han.test(word)) continue
        conditions.push('instr(lower(' + text + '), lower(?)) > 0')
        args.push(word)
      }
    }
    const where = ' WHERE ' + conditions.join(' AND ')
    const cols = DBHelper.ITEM_COLUMNS.map((c: string) => 'la.' + c).join(', ')
    const sort = order === 1 ? 'IFNULL(la.year,0)<=0, la.year DESC' :
      order === 2 ? 'IFNULL(la.year,0)<=0, la.year ASC' :
      order === 3 ? "IFNULL(la.title,'') COLLATE NOCASE ASC" : ''
    const readPage = async (clause: string, bindings: relationalStore.ValueType[],
      relevance: string): Promise<WorkspaceSearchPage> => {
      const rows = await DBHelper.safeQuerySql('SELECT COUNT(*) AS cnt ' + clause, bindings)
      let total: number = 0
      try {
        if (DBHelper.safeGoToNextRow(rows)) total = DBHelper.safeGetLong(rows, 'cnt')
      } finally {
        DBHelper.safeClose(rows)
      }
      if (!total) return empty
      const page = await DBHelper.queryLiteratureItemsFromSql('SELECT ' + cols + ' ' + clause +
        ' ORDER BY ' + (sort || relevance) + ', la.id DESC LIMIT 80 OFFSET ?', bindings.concat([offset]))
      return { rows: page, total: total }
    }
    if (needle && DBHelper.ftsAvailable) {
      const terms = prefixes.map((word: string) => '"' + word + '"*').join(' ')
      if (terms) {
        const ftsQuery = fields.length === 1 ? fields[0] + ' : (' + terms + ')' : terms
        try {
          const hits = await readPage('FROM local_articles la JOIN local_articles_fts ON la.id=local_articles_fts.rowid' +
            where + ' AND local_articles_fts MATCH ?', args.concat([ftsQuery]), 'rank')
          if (hits.total) return hits
        } catch (_) {
          // Older databases may not have a usable FTS index.
        }
      }
    }
    let literal = 'FROM local_articles la' + where
    if (containsHan || words.length > 1 || literalTerms.length > 0) {
      // Preserve AND across fields if the FTS index is unavailable.
      for (const word of prefixes) {
        literal += ' AND instr(lower(' + text + '), lower(?)) > 0'
        args.push(word)
      }
    } else if (needle) {
      const matches: string[] = []
      for (const name of fields) {
        matches.push('instr(lower(la.' + name + '), lower(?)) > 0')
        args.push(needle)
      }
      literal += ' AND (' + matches.join(' OR ') + ')'
    }
    return readPage(literal, args, 'la.dateModified DESC')
  }

  static async searchLiteratureItems(query: string): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    try {
      const likePattern: string = '%' + query.trim().replace(/[%_\\]/g, '\\$&') + '%'
      const sql: string = `SELECT ${DBHelper.ITEM_COLUMNS.join(', ')} FROM local_articles WHERE deletedAt = 0 AND (title LIKE ? ESCAPE '\\' OR author LIKE ? ESCAPE '\\' OR keywords LIKE ? ESCAPE '\\' OR summary LIKE ? ESCAPE '\\' OR doi LIKE ? ESCAPE '\\' OR publication LIKE ? ESCAPE '\\') ORDER BY dateModified DESC LIMIT 500`
      const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql, [
        likePattern, likePattern, likePattern, likePattern, likePattern, likePattern
      ])
      try {
        const results: Array<LiteratureItem> = []
        while (DBHelper.safeGoToNextRow(resultSet)) {
          results.push(DBHelper.readLiteratureItemFromRow(resultSet))
        }
        return results
      } finally {
        DBHelper.safeClose(resultSet)
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `searchLiteratureItems failed: ${(e as Error).message}`)
      return []
    }
  }

  static async queryLiteratureItemsModifiedSince(
    sinceMs: number,
    limit: number = 5000
  ): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const safeLimit: number = Math.max(1, Math.min(5000, Math.floor(limit)))
    const sql: string = `SELECT ${DBHelper.ITEM_COLUMNS.join(', ')} FROM local_articles ` +
      'WHERE deletedAt = 0 AND (dateModified > ? OR id IN ' +
      '(SELECT articleId FROM pdf_annotations WHERE modifiedTime > ?) OR id IN ' +
      "(SELECT itemId FROM cloud_sync_events WHERE attachmentId <> '' AND createdAt > ?)) " +
      'ORDER BY dateModified ASC LIMIT ?'
    const args: Array<relationalStore.ValueType> = [sinceMs, sinceMs, sinceMs, safeLimit]
    return DBHelper.queryLiteratureItemsFromSql(sql, args)
  }

  /**
   * Items with NO local attachment whose cloud-PDF absence was not probed
   * recently. Powers the background sweep that pulls content-addressed PDFs
   * uploaded by other devices; items already holding a local PDF are excluded
   * so they are never re-downloaded, and items probed within probeCutoffMs
   * without finding a cloud copy are skipped until the marker expires.
   */
  static async queryLiteratureItemsWithoutPdf(
    limit: number,
    probeCutoffMs: number,
    absentPrefix: string,
    identityFor: (item: LiteratureItem) => string,
    prioritizePreserved?: boolean
  ): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    // A negative probe belongs to a cloud address, not a local row number.
    // Resolve the current key with the exact same rules as the uploader,
    // including changes with an unchanged or backdated metadata timestamp.
    // The main library explicitly names a preservation object. A miss for
    // the old ZIP does not apply and an older mirror must not occupy its
    // empty slot. Index bounds restrict each check to this owner's pending
    // versions. Full identity and proof verification happens at download.
    const queued = "EXISTS (SELECT 1 FROM citeora_app_metadata WHERE " +
      "metadataKey >= 'pdfVersion:' || local_articles.id || ':pending:' AND " +
      "metadataKey < 'pdfVersion:' || local_articles.id || ':pending;' AND " +
      "instr(metadataValue, '\"preservedPdfProof\":\"') > 0)"
    const priority = prioritizePreserved ? "CASE WHEN " + queued + " THEN '1' ELSE '' END" : "''"
    const sql: string = `SELECT ${DBHelper.ITEM_COLUMNS.join(', ')}, ` +
      priority + ' AS preservedPriority, ' +
      '(SELECT itemKey FROM cloud_sync_objects WHERE objectKey = ? || local_articles.id ' +
      "AND syncState = 'absent' AND modifiedAt > ?) AS absentKey FROM local_articles " +
      'WHERE deletedAt = 0 AND id NOT IN (SELECT DISTINCT itemId FROM attachments) ' +
      (prioritizePreserved === false ? 'AND NOT ' + queued + ' ' : '') +
      'ORDER BY preservedPriority DESC, dateModified DESC, id DESC'
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql, [absentPrefix, probeCutoffMs])
    const result: Array<LiteratureItem> = []
    try {
      while (result.length < safeLimit && DBHelper.safeGoToNextRow(rows)) {
        const item: LiteratureItem = DBHelper.readLiteratureItemFromRow(rows)
        const absent: string = DBHelper.safeGetString(rows, 'absentKey')
        if (!absent || absent !== identityFor(item) || DBHelper.safeGetString(rows, 'preservedPriority')) {
          result.push(item)
        }
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    return result
  }

  /**
   * Full-field update that keeps the item's own dateModified instead of
   * stamping now() — used by cloud sync merge (last-writer-wins) so restored
   * remote changes do not look like fresh local edits on the next delta pass.
   */
  static async updateLiteratureItemPreservingModified(
    expected: LiteratureItem,
    item: LiteratureItem
  ): Promise<LiteratureItem> {
    const valueBucket: relationalStore.ValuesBucket = {
      'title': item.title,
      'author': item.author,
      'year': item.year,
      'publication': item.publication,
      'doi': item.doi,
      'keywords': item.keywords,
      'summary': item.summary,
      'filePath': expected.filePath,
      'fileType': expected.filePath ? expected.fileType : item.fileType,
      'link': item.link,
      'readStatus': item.readStatus,
      'isStarred': item.isStarred ? 1 : 0,
      'dateModified': item.dateModified > 0 ? item.dateModified : Date.now(),
      'itemType': item.itemType,
      'volume': item.volume,
      'issue': item.issue,
      'pages': item.pages,
      'publisher': item.publisher,
      'conference': item.conference,
      'deletedAt': 0
    }
    DBHelper.addTypeValues(valueBucket, item)
    const updated: LiteratureItem = await DBHelper.guardedImportUpdate(expected, valueBucket, undefined, 0, 0, item)
    if (DBHelper.bibKeys) {
      item.bibKey = updated.bibKey
      item.bibKeyLocked = updated.bibKeyLocked
    }
    return updated
  }

  // Backward compatible alias
  static async searchLocalArticles(query: string): Promise<Array<LiteratureItem>> {
    return DBHelper.ftsSearchLiteratureItems(query)
  }

  static async searchTrashedLiteratureItems(query: string): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    try {
      const likePattern: string = '%' + query.trim().replace(/[%_\\]/g, '\\$&') + '%'
      const sql: string = `SELECT ${DBHelper.ITEM_COLUMNS.join(', ')} FROM local_articles WHERE deletedAt > 0 AND (title LIKE ? ESCAPE '\\' OR author LIKE ? ESCAPE '\\' OR keywords LIKE ? ESCAPE '\\' OR summary LIKE ? ESCAPE '\\' OR doi LIKE ? ESCAPE '\\' OR publication LIKE ? ESCAPE '\\') ORDER BY dateModified DESC LIMIT 500`
      const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql, [
        likePattern, likePattern, likePattern, likePattern, likePattern, likePattern
      ])
      try {
        const results: Array<LiteratureItem> = []
        while (DBHelper.safeGoToNextRow(resultSet)) {
          results.push(DBHelper.readLiteratureItemFromRow(resultSet))
        }
        return results
      } finally {
        DBHelper.safeClose(resultSet)
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `searchTrashedLiteratureItems failed: ${(e as Error).message}`)
      return []
    }
  }

  static async queryLiteratureItemByFilePath(filePath: string): Promise<LiteratureItem | null> {
    if (!DBHelper.store) return null
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('filePath', filePath).and().equalTo('deletedAt', 0)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, DBHelper.ITEM_COLUMNS)
    try {
      let result: LiteratureItem | null = null
      if (DBHelper.safeGoToNextRow(resultSet)) {
        result = DBHelper.readLiteratureItemFromRow(resultSet)
      }
      return result
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // Backward compatible alias
  static async queryLocalArticleByFilePath(filePath: string): Promise<LiteratureItem | null> {
    return DBHelper.queryLiteratureItemByFilePath(filePath)
  }

  static async queryLiteratureItemByDoi(doi: string): Promise<LiteratureItem | null> {
    if (!DBHelper.store) return null
    const normalized: string = DBHelper.importDoi(doi)
    if (!normalized) return null
    return DBHelper.findNormalizedDoi(normalized, true)
  }

  // Check the owner and primary in one committed snapshot after asynchronous
  // directory publication. A concurrent replacement invalidates the receipt.
  static async isCurrentDownload(itemId: number, hexId: string, expectedDoi: string, legacyPath: string = ''): Promise<boolean> {
    return DBHelper.runSerializedWrite<boolean>(async (): Promise<boolean> => {
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT doi FROM local_articles WHERE id=? AND deletedAt=0 AND ' +
        "(?='' OR EXISTS (SELECT 1 FROM attachments WHERE itemId=? AND isPrimary=1 AND id=?)) AND " +
        "(?='' OR (filePath=? AND NOT EXISTS (SELECT 1 FROM attachments WHERE itemId=? AND isPrimary=1)))",
        [itemId, hexId, itemId, hexId, legacyPath, legacyPath, itemId])
      try {
        return DBHelper.safeGoToNextRow(rows) &&
          DBHelper.importDoi(DBHelper.safeGetString(rows, 'doi')) === DBHelper.importDoi(expectedDoi)
      } finally {
        DBHelper.safeClose(rows)
      }
    })
  }

  private static async findNormalizedDoi(normalized: string, activeOnly: boolean): Promise<LiteratureItem | null> {
    const select: string = 'SELECT ' + DBHelper.ITEM_COLUMNS.join(', ') + ' FROM local_articles WHERE ' +
      (activeOnly ? 'deletedAt = 0 AND ' : '')
    // SQLite lower() only folds ASCII on some systems. Keep the indexed
    // comparison for ordinary identifiers and fold international suffixes
    // with the same routine as the importer.
    if (/[^ -~]/.test(normalized)) {
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        select + "doi GLOB '*[^ -~]*' ORDER BY deletedAt, id")
      try {
        while (DBHelper.safeGoToNextRow(rows)) {
          if (DBHelper.importDoi(DBHelper.safeGetString(rows, 'doi')) === normalized) {
            return DBHelper.readLiteratureItemFromRow(rows)
          }
        }
        return null
      } finally {
        DBHelper.safeClose(rows)
      }
    }
    const exact: Array<LiteratureItem> = await DBHelper.queryLiteratureItemsFromSql(
      select + DBHelper.doiColumn() + ' = ? ORDER BY deletedAt, id LIMIT 1', [normalized])
    return exact.length > 0 ? exact[0] : null
  }

  // Backward compatible alias
  static async queryLocalArticleByDoi(doi: string): Promise<LiteratureItem | null> {
    return DBHelper.queryLiteratureItemByDoi(doi)
  }

  static async insertLocalArticleByDoi(doi: string, title: string, author: string,
    year: number, publication: string, link: string): Promise<number> {
    const item: LiteratureItem = new LiteratureItem()
    item.doi = doi
    item.title = title
    item.author = author
    item.year = year
    item.publication = publication
    item.link = link
    item.fileType = ''
    return DBHelper.insertLiteratureItem(item)
  }

  // The directory pass visits all active attachments, including those that
  // predate the import. Category links do not multiply physical files.
  static async queryMirrorAttachmentCount(trashed: boolean = false): Promise<number> {
    if (!DBHelper.store) return -1
    const result = await DBHelper.safeQuerySql(
      'SELECT COUNT(*) AS cnt FROM attachments a JOIN local_articles i ON i.id=a.itemId WHERE i.deletedAt ' +
        (trashed ? '> 0' : '= 0'))
    try {
      return DBHelper.safeGoToNextRow(result) ? DBHelper.safeGetLong(result, 'cnt') : -1
    } finally {
      DBHelper.safeClose(result)
    }
  }

  static async queryLocalArticleCount(): Promise<number> {
    if (!DBHelper.store) return 0
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT COUNT(*) AS cnt FROM local_articles WHERE deletedAt = 0')
    try {
      return DBHelper.safeGoToNextRow(resultSet) ? DBHelper.safeGetLong(resultSet, 'cnt') : 0
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryLocalUnreadCount(): Promise<number> {
    if (!DBHelper.store) return 0
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      `SELECT COUNT(*) AS cnt FROM local_articles WHERE readStatus = ${ReadStatus.Unread} AND deletedAt = 0`)
    try {
      return DBHelper.safeGoToNextRow(resultSet) ? DBHelper.safeGetLong(resultSet, 'cnt') : 0
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  private static readLiteratureItemFromRow(resultSet: relationalStore.ResultSet): LiteratureItem {
    const item: LiteratureItem = new LiteratureItem()
    item.id = DBHelper.safeGetLong(resultSet, 'id')
    item.title = DBHelper.safeGetString(resultSet, 'title')
    item.author = DBHelper.safeGetString(resultSet, 'author')
    item.year = DBHelper.safeGetLong(resultSet, 'year')
    item.publication = DBHelper.safeGetString(resultSet, 'publication')
    item.doi = DBHelper.safeGetString(resultSet, 'doi')
    if (DBHelper.bibKeys) {
      item.bibKey = DBHelper.safeGetString(resultSet, 'bibKey')
      item.bibKeyLocked = DBHelper.safeGetLong(resultSet, 'bibKeyLocked') === 1
    }
    item.keywords = DBHelper.safeGetString(resultSet, 'keywords')
    item.summary = DBHelper.safeGetString(resultSet, 'summary')
    item.filePath = DBHelper.safeGetString(resultSet, 'filePath')
    item.fileType = DBHelper.safeGetString(resultSet, 'fileType')
    item.link = DBHelper.safeGetString(resultSet, 'link')
    item.readStatus = DBHelper.safeGetLong(resultSet, 'readStatus') as ReadStatus
    item.isStarred = DBHelper.safeGetLong(resultSet, 'isStarred') === 1
    item.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
    item.dateModified = DBHelper.safeGetLong(resultSet, 'dateModified')
    // V2 fields — safeGetXxx returns default when column doesn't exist
    item.itemType = DBHelper.safeGetString(resultSet, 'itemType')
    item.volume = DBHelper.safeGetString(resultSet, 'volume')
    item.issue = DBHelper.safeGetString(resultSet, 'issue')
    item.pages = DBHelper.safeGetString(resultSet, 'pages')
    item.publisher = DBHelper.safeGetString(resultSet, 'publisher')
    item.conference = DBHelper.safeGetString(resultSet, 'conference')
    if (DBHelper.ITEM_COLUMNS.includes('place')) {
      item.place = DBHelper.safeGetString(resultSet, 'place')
      item.edition = DBHelper.safeGetString(resultSet, 'edition')
      item.accessDate = DBHelper.safeGetString(resultSet, 'accessDate')
    }
    item.deletedAt = DBHelper.safeGetLong(resultSet, 'deletedAt')
    item.hasPrimaryAttachment = DBHelper.safeGetLong(resultSet, 'hasPrimaryAttachment') === 1
    return item
  }

  // Backward compatible alias
  private static readLocalArticleFromRow(resultSet: relationalStore.ResultSet): LiteratureItem {
    return DBHelper.readLiteratureItemFromRow(resultSet)
  }

  // ---------- collections ----------

  // Organization receipts live in the existing private metadata table.
  // Local ids are monotonic AUTOINCREMENT keys, never exposed as cloud ids.
  static async organizationHistory(): Promise<Map<string, string>> {
    const result = new Map<string, string>()
    const rows = await DBHelper.safeQuerySql(
      "SELECT metadataKey,metadataValue FROM citeora_app_metadata WHERE metadataKey GLOB 'org.*'")
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        result.set(DBHelper.safeGetStringByIndex(rows, 0), DBHelper.safeGetStringByIndex(rows, 1))
      }
      return result
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async reconcileOrganizationLabels(plan: CloudOrganization): Promise<void> {
    if (!plan.renamed.size) return
    const affected = plan.renamedItems()
    // Newly added local papers might not appear in the incoming archive.
    // Match only a known label origin, never an independently reused name.
    for (const key of plan.prior.keys()) {
      if (!key.startsWith('org.tag.')) continue
      const name = plan.renamed.get(plan.prior.get(key) ?? '')
      if (!name) continue
      const id = Number(key.substring(8))
      const rows = await DBHelper.safeQuerySql(
        'SELECT CAST(r.articleId AS TEXT) FROM article_tags r JOIN tags t ON t.id=r.tagId WHERE r.tagId=? AND t.name<>?',
        [id, name])
      try {
        while (DBHelper.safeGoToNextRow(rows)) {
          const article = Number(DBHelper.safeGetStringByIndex(rows, 0))
          if (!plan.hasTagProjection(article)) affected.add(article)
          plan.replacedLabels.add(id)
        }
      } finally {
        DBHelper.safeClose(rows)
      }
    }
    const changed = new Map<number, OrganizationLinkChange>()
    for (const link of plan.links) changed.set(link.item, link)
    for (const id of affected) {
      if (!await DBHelper.queryActiveLiteratureItemById(id)) continue
      plan.projectTagNames(id, await DBHelper.queryTagsByArticleId(id),
        await DBHelper.queryCollectionIdsByArticleId(id), changed.get(id))
    }
  }

  static async rememberOrganization(plan: CloudOrganization): Promise<void> {
    if (!plan.updates.size) return
    await DBHelper.runTransaction<void>(() => DBHelper.applyOrganizationUnlocked(plan))
  }

  private static async applyOrganizationUnlocked(plan: CloudOrganization): Promise<void> {
    if (!plan.updates.size && !plan.links.length && !plan.moved.size && !plan.deleted.size) return
    if ((plan.prior.get('org.serial') ?? '') !== await DBHelper.archiveHint('org.serial')) {
      throw new Error('同步记录已变化，请重试')
    }
    const folders = await DBHelper.queryAllCollections()
    if (folders.length !== plan.before.size || folders.some((folder: Collection): boolean =>
      CloudOrganization.stamp(folder) !== plan.before.get(folder.id))) {
      throw new Error('分类已在同步时修改，请重试')
    }
    for (const root of plan.impacts.keys()) {
      if ((await DBHelper.collectionDeletionPreview(root)).stamp !== plan.impacts.get(root)) {
        throw new Error('分类关联已变化，请重新核对删除范围')
      }
    }
    for (const change of plan.links) {
      const article = await DBHelper.queryActiveLiteratureItemById(change.item)
      const groups = await DBHelper.queryCollectionIdsByArticleId(change.item)
      const tags = await DBHelper.queryTagsByArticleId(change.item)
      const names = tags.map((row: Tag): string => row.name)
      if (!article || change.baseline !== CloudOrganization.relationStamp(groups, names)) {
        throw new Error('文献分类或标签已在同步时修改，请重试')
      }
      for (const group of groups) {
        if (!change.groups.includes(group)) {
          await DBHelper.executeSqlUnlocked('DELETE FROM collection_articles WHERE articleId=? AND collectionId=?',
            [change.item, group])
        }
      }
      for (const group of change.groups) {
        if (!groups.includes(group)) {
          await DBHelper.executeSqlUnlocked('INSERT INTO collection_articles(articleId,collectionId) VALUES (?,?)',
            [change.item, group])
        }
      }
      for (const tag of tags) {
        if (!change.tags.includes(tag.name)) {
          await DBHelper.executeSqlUnlocked('DELETE FROM article_tags WHERE articleId=? AND tagId=?', [change.item, tag.id])
        }
      }
      for (const name of change.tags) {
        if (names.includes(name)) continue
        await DBHelper.executeSqlUnlocked('INSERT OR IGNORE INTO tags(name) VALUES (?)', [name])
        await DBHelper.executeSqlUnlocked(
          'INSERT INTO article_tags(articleId,tagId) SELECT ?,id FROM tags WHERE name=?', [change.item, name])
      }
      plan.bindLocalTags(change.item, await DBHelper.queryTagsByArticleId(change.item))
    }
    for (const id of plan.replacedLabels) {
      const binding = 'org.tag.' + id
      const origin = plan.prior.get(binding) ?? ''
      // A new local link inserted between projection and commit was not in
      // the mirror snapshot. Reject that projection, unless the old name
      // now belongs to a genuinely new tag identity.
      const target = plan.renamed.get(origin)
      if (target && (plan.updates.get(binding) ?? origin) === origin) {
        const residual: number[] = []
        const rows = await DBHelper.safeQuerySql(
          'SELECT CAST(r.articleId AS TEXT) FROM article_tags r JOIN tags t ON t.id=r.tagId WHERE r.tagId=? AND t.name<>?',
          [id, target])
        try {
          while (DBHelper.safeGoToNextRow(rows)) residual.push(Number(DBHelper.safeGetStringByIndex(rows, 0)))
        } finally {
          DBHelper.safeClose(rows)
        }
        for (const article of residual) {
          if (await DBHelper.queryActiveLiteratureItemById(article)) throw new Error('标签关联已变化，请重新同步')
        }
        // Trashed items retain their relationship after restoration.
        if (residual.length) {
          await DBHelper.executeSqlUnlocked('INSERT OR IGNORE INTO tags(name) VALUES (?)', [target])
          await DBHelper.executeSqlUnlocked('INSERT OR IGNORE INTO article_tags(articleId,tagId) ' +
            'SELECT r.articleId,t.id FROM article_tags r JOIN tags t ON t.name=? WHERE r.tagId=?', [target, id])
          await DBHelper.executeSqlUnlocked('DELETE FROM article_tags WHERE tagId=?', [id])
        }
      }
      await DBHelper.executeSqlUnlocked(
        'DELETE FROM tags WHERE id=? AND NOT EXISTS (SELECT 1 FROM article_tags WHERE tagId=?)', [id, id])
      if (!plan.updates.has(binding)) {
        await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=? ' +
          'AND NOT EXISTS (SELECT 1 FROM tags WHERE id=?)', [binding, id])
      }
    }
    for (const id of plan.deleted) {
      await DBHelper.executeSqlUnlocked('DELETE FROM collection_articles WHERE collectionId=?', [id])
      await DBHelper.executeSqlUnlocked('DELETE FROM collections WHERE id=?', [id])
    }
    for (const row of plan.moved.values()) {
      await DBHelper.executeSqlUnlocked('UPDATE collections SET parentId=?,name=?,sortOrder=?,dateModified=? WHERE id=?',
        [row.parentId, row.name, row.sortOrder, Date.now(), row.id])
    }
    for (const key of plan.updates.keys()) {
      const value = plan.updates.get(key) ?? ''
      if (value) {
        await DBHelper.executeSqlUnlocked(
          'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)', [key, value])
      } else {
        await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', [key])
      }
    }
    await DBHelper.executeSqlUnlocked(
      "INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES ('org.serial',?)",
      [util.generateRandomUUID(true)])
  }

  static async insertCollection(
    name: string,
    parentId: number,
    sortOrder: number = 0,
    dateAdded: number = 0
  ): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const valueBucket: relationalStore.ValuesBucket = {
      'name': name,
      'parentId': parentId,
      'sortOrder': sortOrder,
      'dateAdded': dateAdded > 0 ? dateAdded : Date.now(),
      'dateModified': Date.now()
    }
    return DBHelper.runTransaction<number>(async (): Promise<number> => {
      if (parentId !== 0) await DBHelper.requireCollectionUnlocked(parentId)
      return DBHelper.insertUnlocked('collections', valueBucket, false)
    })
  }

  static async queryAllCollections(): Promise<Array<Collection>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collections')
    predicates.orderByAsc('sortOrder').orderByAsc('name')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'name', 'parentId', 'sortOrder', 'dateAdded'])
    try {
      const results: Array<Collection> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const col: Collection = new Collection()
        col.id = DBHelper.safeGetLong(resultSet, 'id')
        col.name = DBHelper.safeGetString(resultSet, 'name')
        col.parentId = DBHelper.safeGetLong(resultSet, 'parentId')
        col.sortOrder = DBHelper.safeGetLong(resultSet, 'sortOrder')
        col.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
        results.push(col)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryCollectionById(id: number): Promise<Collection | null> {
    if (!DBHelper.store) return null
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collections')
    predicates.equalTo('id', id)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'name', 'parentId', 'sortOrder', 'dateAdded'])
    try {
      let result: Collection | null = null
      if (DBHelper.safeGoToNextRow(resultSet)) {
        result = new Collection()
        result.id = DBHelper.safeGetLong(resultSet, 'id')
        result.name = DBHelper.safeGetString(resultSet, 'name')
        result.parentId = DBHelper.safeGetLong(resultSet, 'parentId')
        result.sortOrder = DBHelper.safeGetLong(resultSet, 'sortOrder')
        result.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
      }
      return result
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryCollectionsByParentId(parentId: number): Promise<Array<Collection>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collections')
    predicates.equalTo('parentId', parentId).orderByAsc('sortOrder').orderByAsc('name')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'name', 'parentId', 'sortOrder', 'dateAdded'])
    try {
      const results: Array<Collection> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const col: Collection = new Collection()
        col.id = DBHelper.safeGetLong(resultSet, 'id')
        col.name = DBHelper.safeGetString(resultSet, 'name')
        col.parentId = DBHelper.safeGetLong(resultSet, 'parentId')
        col.sortOrder = DBHelper.safeGetLong(resultSet, 'sortOrder')
        col.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
        results.push(col)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // An inline rename may complete after a reorder or a remote move. Never
  // write a stale parent or position back along with the edited label.
  static async renameCollection(id: number, expected: string, name: string): Promise<void> {
    if (!name.trim()) throw new Error('Missing collection name')
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const where = new relationalStore.RdbPredicates('collections')
      where.equalTo('id', id).and().equalTo('name', expected)
      if (await DBHelper.updateUnlocked({ 'name': name.trim(), 'dateModified': Date.now() }, where) !== 1) {
        throw new Error('Collection name has changed')
      }
      const tree = await DBHelper.queryCollectionTreeIds(id)
      await DBHelper.touchCollectionMembersUnlocked(await DBHelper.queryArticleIdsForCollections(tree))
    })
    DBHelper.notifyLibraryChangedForSync()
  }

  // Only the empty, unmodified draft just created by this edit can be
  // discarded. A concurrently populated draft becomes a real collection.
  static async discardCollectionDraft(id: number, parent: number, added: number): Promise<boolean> {
    return DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      const row = await DBHelper.queryCollectionById(id)
      if (!row || row.dateAdded !== added || row.parentId !== parent || row.name !== 'New Category' ||
        (await DBHelper.queryCollectionTreeIds(id)).length !== 1 ||
        (await DBHelper.queryArticleIdsForCollections([id])).length !== 0) return false
      const where = new relationalStore.RdbPredicates('collections')
      where.equalTo('id', id)
      return await DBHelper.deleteUnlocked(where) === 1
    })
  }

  static async updateCollection(collection: Collection): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    let affectedArticleIds: number[] = []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collections')
    predicates.equalTo('id', collection.id)
    const valueBucket: relationalStore.ValuesBucket = {
      'name': collection.name,
      'parentId': collection.parentId,
      'sortOrder': collection.sortOrder,
      'dateModified': Date.now()
    }
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const collectionIds: number[] = await DBHelper.queryCollectionTreeIds(collection.id)
      if (collection.parentId !== 0) {
        await DBHelper.requireCollectionUnlocked(collection.parentId)
        if (collectionIds.includes(collection.parentId)) throw new Error('Invalid collection parent')
      }
      affectedArticleIds = await DBHelper.queryArticleIdsForCollections(collectionIds)
      if (await DBHelper.updateUnlocked(valueBucket, predicates) !== 1) throw new Error('Missing collection')
      await DBHelper.touchCollectionMembersUnlocked(affectedArticleIds)
    })
    // Empty folders also have a cloud identity and a position.
    DBHelper.notifyLibraryChangedForSync()
  }

  private static async writeCollectionPositionUnlocked(
    id: number, order: number, modified: number, parentId?: number
  ): Promise<void> {
    const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collections')
    where.equalTo('id', id)
    const values: relationalStore.ValuesBucket = { 'sortOrder': order, 'dateModified': modified }
    if (parentId !== undefined) values['parentId'] = parentId
    if (await DBHelper.updateUnlocked(values, where) !== 1) throw new Error('Missing collection')
  }

  /** Compatibility for callers that already computed a complete set of sort changes. */
  static async updateCollectionSortOrders(updates: Array<CollectionSortUpdate>): Promise<void> {
    if (updates.length === 0) return
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const now: number = Date.now()
      for (const update of updates) {
        await DBHelper.writeCollectionPositionUnlocked(update.id, update.sortOrder, now)
      }
    })
    DBHelper.notifyLibraryChangedForSync()
  }

  private static async persistSiblingOrderUnlocked(
    siblings: Collection[], parentId: number, modified: number
  ): Promise<void> {
    for (let i: number = 0; i < siblings.length; i++) {
      const item: Collection = siblings[i]
      if (item.sortOrder === i && item.parentId === parentId) continue
      await DBHelper.writeCollectionPositionUnlocked(item.id, i, modified, parentId)
    }
  }

  /** Move one collection to its final zero-based sibling position (-1 appends).
   * The same operation undoes a move with the returned snapshot and former position. */
  static async moveCollection(
    id: number, parentId: number, position: number, expected: Collection[]
  ): Promise<Collection[]> {
    if (!Number.isSafeInteger(id) || id <= 0 || !Number.isSafeInteger(parentId) || parentId < 0 ||
      !Number.isSafeInteger(position) || position < -1) throw new Error('Invalid collection move')
    // Capture the caller's view before entering the writer queue. Ordinals are
    // meaningful only while both sibling groups still have the same ID order.
    const source: Collection | undefined = expected.find((item: Collection) => item.id === id)
    if (!source) throw new Error('Missing collection')
    const from: number = source.parentId
    const parents: Map<number, number> = new Map<number, number>()
    const oldOrder: number[] = []
    const newOrder: number[] = []
    for (const item of expected) {
      parents.set(item.id, item.parentId)
      if (item.parentId === from) oldOrder.push(item.id)
      if (item.parentId === parentId) newOrder.push(item.id)
    }
    let notify: boolean = false
    const saved: Collection[] = await DBHelper.runTransaction<Collection[]>(async (): Promise<Collection[]> => {
      const current: Collection[] = await DBHelper.queryAllCollections()
      const byId: Map<number, Collection> = new Map<number, Collection>()
      const origin: Collection[] = []
      const destination: Collection[] = []
      for (const item of current) {
        byId.set(item.id, item)
        if (item.parentId === from) origin.push(item)
        if (item.parentId === parentId) destination.push(item)
      }
      const moved: Collection | undefined = byId.get(id)
      if (!moved || moved.parentId !== from || oldOrder.length !== origin.length ||
        newOrder.length !== destination.length ||
        origin.some((item: Collection, i: number) => oldOrder[i] !== item.id) ||
        destination.some((item: Collection, i: number) => newOrder[i] !== item.id)) {
        throw new Error('Collection order changed')
      }
      // Reject self/descendant drops and an invalid or concurrently moved parent path.
      const seen: Set<number> = new Set<number>([id])
      let ancestor: number = parentId
      while (ancestor !== 0) {
        const target: Collection | undefined = byId.get(ancestor)
        if (!target || seen.has(ancestor) || parents.get(ancestor) !== target.parentId) {
          throw new Error('Invalid collection parent')
        }
        seen.add(ancestor)
        ancestor = target.parentId
      }
      const start: number = oldOrder.indexOf(id)
      origin.splice(start, 1)
      const siblings: Collection[] = parentId === from ? origin : destination
      const end: number = position === -1 ? siblings.length : position
      if (end > siblings.length) throw new Error('Invalid collection position')
      if (from === parentId && start === end) return current
      notify = true
      siblings.splice(end, 0, moved)
      const now: number = Date.now()
      if (from !== parentId) await DBHelper.persistSiblingOrderUnlocked(origin, from, now)
      await DBHelper.persistSiblingOrderUnlocked(siblings, parentId, now)
      // Only a change of path affects the cloud representation of member articles.
      if (from !== parentId) {
        const subtree: number[] = await DBHelper.queryCollectionTreeIds(id)
        const members: number[] = await DBHelper.queryArticleIdsForCollections(subtree)
        await DBHelper.touchCollectionMembersUnlocked(members)
      }
      return DBHelper.queryAllCollections()
    })
    if (notify) DBHelper.notifyLibraryChangedForSync()
    return saved
  }

  /** Collections created/renamed/moved after the sync watermark. */
  static async queryCollectionsModifiedSince(sinceMs: number): Promise<Array<Collection>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates =
      new relationalStore.RdbPredicates('collections')
    predicates.greaterThan('dateModified', sinceMs)
    predicates.orderByAsc('sortOrder')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'name', 'parentId', 'sortOrder', 'dateAdded', 'dateModified'])
    try {
      const results: Array<Collection> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const col: Collection = new Collection()
        col.id = DBHelper.safeGetLong(resultSet, 'id')
        col.name = DBHelper.safeGetString(resultSet, 'name')
        col.parentId = DBHelper.safeGetLong(resultSet, 'parentId')
        col.sortOrder = DBHelper.safeGetLong(resultSet, 'sortOrder')
        col.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
        results.push(col)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async collectionDeletionPreview(id: number): Promise<CollectionDeletionPreview> {
    const tree = await DBHelper.queryCollectionTreeIds(id)
    const ids = new Set<number>(tree)
    const rows = await DBHelper.queryAllCollections()
    const affected = rows.filter((row: Collection) => ids.has(row.id)).sort((a: Collection, b: Collection) => a.id - b.id)
    if (tree.length !== affected.length) throw new Error('Collection changed')
    const articles = (await DBHelper.queryArticleIdsForCollections(tree)).sort((a: number, b: number) => a - b)
    const folders = affected.map((row: Collection) => [row.id.toString(), row.parentId.toString(),
      row.dateAdded.toString(), row.name])
    return { ids: tree, articleCount: articles.length, stamp: JSON.stringify(folders) + '/' + JSON.stringify(articles) }
  }

  /**
   * Delete a collection tree while retaining every literature item.
   *
   * "Unfiled" is a virtual Zotero-style collection: an item belongs to it when
   * it has no rows in collection_articles. The returned number is therefore the
   * number of affected items that became unfiled after removing this tree. Items
   * also linked to another collection keep that link and are not counted.
   */
  static async deleteCollection(id: number, expected?: string): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    let affectedArticleIds: number[] = []
    const count: number = await DBHelper.runTransaction<number>(async (): Promise<number> => {
      // Take the tree, membership and unfiled count under one writer lock.
      if (expected !== undefined && (await DBHelper.collectionDeletionPreview(id)).stamp !== expected) {
        throw new Error('Collection changed after preview')
      }
      const collectionIds: number[] = await DBHelper.queryCollectionTreeIds(id)
      if (expected !== undefined) {
        const actor = await DBHelper.archiveHint('org.actor')
        if (actor) {
          for (const folderId of collectionIds) {
            const history = await DBHelper.archiveHint('org.c.' + folderId)
            if (!history) continue
            const receipt = CloudOrganization.deletionReceipt(history, actor)
            await DBHelper.executeSqlUnlocked(
              'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
              ['org.d.' + receipt.key, JSON.stringify(receipt)])
          }
        }
      }
      affectedArticleIds = await DBHelper.queryArticleIdsForCollections(collectionIds)
      const sqlBatchSize: number = 200
      for (let offset: number = 0; offset < collectionIds.length; offset += sqlBatchSize) {
        const idList: string = collectionIds.slice(offset,
          Math.min(offset + sqlBatchSize, collectionIds.length)).join(',')
        await DBHelper.executeSqlUnlocked(`DELETE FROM collection_articles WHERE collectionId IN (${idList})`)
        await DBHelper.executeSqlUnlocked(`DELETE FROM collections WHERE id IN (${idList})`)
      }
      await DBHelper.touchCollectionMembersUnlocked(affectedArticleIds)
      return DBHelper.countUnfiledUnlocked(affectedArticleIds)
    })

    if (affectedArticleIds.length > 0) DBHelper.notifyCommittedImport()
    else if (expected !== undefined) DBHelper.notifyLibraryChangedForSync()
    return count
  }

  private static async countUnfiledUnlocked(affectedArticleIds: number[]): Promise<number> {
    const sqlBatchSize: number = 200
    let unfiledCount: number = 0
    for (let offset: number = 0; offset < affectedArticleIds.length; offset += sqlBatchSize) {
      const idList: string = affectedArticleIds.slice(offset,
        Math.min(offset + sqlBatchSize, affectedArticleIds.length)).join(',')
      const countRows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        `SELECT COUNT(*) AS cnt FROM local_articles la WHERE la.id IN (${idList}) ` +
          'AND NOT EXISTS (SELECT 1 FROM collection_articles ca WHERE ca.articleId = la.id)')
      try {
        if (DBHelper.safeGoToNextRow(countRows)) {
          unfiledCount += DBHelper.safeGetLong(countRows, 'cnt')
        }
      } finally {
        DBHelper.safeClose(countRows)
      }
    }
    return unfiledCount
  }

  private static async queryArticleIdsForCollections(
    collectionIds: Array<number>
  ): Promise<Array<number>> {
    const articleIdSet: Set<number> = new Set<number>()
    const sqlBatchSize: number = 200
    for (let offset: number = 0; offset < collectionIds.length; offset += sqlBatchSize) {
      const idList: string = collectionIds.slice(offset,
        Math.min(offset + sqlBatchSize, collectionIds.length)).join(',')
      if (idList.length === 0) continue
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        `SELECT DISTINCT articleId FROM collection_articles WHERE collectionId IN (${idList})`)
      try {
        while (DBHelper.safeGoToNextRow(rows)) {
          articleIdSet.add(DBHelper.safeGetLong(rows, 'articleId'))
        }
      } finally {
        DBHelper.safeClose(rows)
      }
    }
    return Array.from(articleIdSet)
  }

  private static async queryCollectionTreeIds(id: number): Promise<Array<number>> {
    if (!DBHelper.store) return []
    const childrenByParent: Map<number, Array<number>> = new Map<number, Array<number>>()
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id, parentId FROM collections')
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const collectionId: number = DBHelper.safeGetLong(rows, 'id')
        const parentId: number = DBHelper.safeGetLong(rows, 'parentId')
        let children: Array<number> | undefined = childrenByParent.get(parentId)
        if (children === undefined) {
          children = []
          childrenByParent.set(parentId, children)
        }
        children.push(collectionId)
      }
    } finally {
      DBHelper.safeClose(rows)
    }

    const ids: Array<number> = []
    const pending: Array<number> = [id]
    const visited: Set<number> = new Set<number>()
    let pendingIndex: number = 0
    while (pendingIndex < pending.length) {
      const currentId: number = pending[pendingIndex++]
      if (visited.has(currentId)) continue
      visited.add(currentId)
      ids.push(currentId)
      const childIds: Array<number> | undefined = childrenByParent.get(currentId)
      if (childIds !== undefined) {
        for (let childIndex: number = 0; childIndex < childIds.length; childIndex++) {
          if (!visited.has(childIds[childIndex])) pending.push(childIds[childIndex])
        }
      }
    }
    return ids
  }

  private static async requireCollectionUnlocked(id: number): Promise<void> {
    const target: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id FROM collections WHERE id = ?', [id])
    try {
      if (!DBHelper.safeGoToNextRow(target)) throw new Error('Missing collection')
    } finally {
      DBHelper.safeClose(target)
    }
  }

  /** Serialize check/insert so a concurrent user action cannot be recorded
   * as an association created by the import and then undone on rollback. */
  private static async addRelationUnlocked(table: string, field: string,
    articleId: number, targetId: number): Promise<boolean> {
    if (table === 'collection_articles') {
      // The collection can disappear while a file is being copied or hashed.
      await DBHelper.requireCollectionUnlocked(targetId)
    }
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      `SELECT articleId FROM ${table} WHERE articleId = ? AND ${field} = ? LIMIT 1`, [articleId, targetId])
    try {
      if (DBHelper.safeGoToNextRow(rows)) return false
    } finally {
      DBHelper.safeClose(rows)
    }
    await DBHelper.executeSqlUnlocked(
      `INSERT INTO ${table} (articleId, ${field}) VALUES (?, ?)`, [articleId, targetId])
    return true
  }

  private static async touchCollectionMembersUnlocked(ids: number[]): Promise<void> {
    for (let i: number = 0; i < ids.length; i++) {
      const current: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(ids[i])
      if (current) await DBHelper.touchMembershipUnlocked(ids[i], current)
    }
  }

  private static async touchMembershipUnlocked(articleId: number, previous?: LiteratureItem): Promise<number> {
    const current: LiteratureItem | null = previous ?? await DBHelper.queryActiveLiteratureItemById(articleId)
    if (!current) throw new Error('Missing article')
    const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    where.equalTo('id', articleId).and().equalTo('deletedAt', 0)
    const now: number = Date.now()
    const revision: number = Math.max(now, current.dateModified + 1)
    if (!Number.isSafeInteger(revision)) throw new Error('Invalid membership timestamp')
    if (await DBHelper.updateUnlocked({ 'dateModified': revision }, where) !== 1) throw new Error('Missing article')
    await DBHelper.insertCloudEventUnlocked(articleId, '', 'move', now, revision)
    return revision
  }

  static async addArticleToCollection(articleId: number, collectionId: number, touch: boolean = true,
    expectedDoi?: string, link?: BibtexSaveResult): Promise<boolean> {
    let createdRevision: number = 0
    const added: boolean = await DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      const current: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(articleId)
      if (!current || (expectedDoi !== undefined && DBHelper.importDoi(expectedDoi) !== DBHelper.importDoi(current.doi))) {
        throw new Error('Import target is missing or its DOI changed')
      }
      if (!await DBHelper.addRelationUnlocked('collection_articles', 'collectionId', articleId, collectionId)) return false
      if (touch) {
        const revision: number = await DBHelper.touchMembershipUnlocked(articleId, current)
        if (link?.createdItem && JSON.stringify(current) === JSON.stringify(link.createdItem)) {
          createdRevision = revision
        }
      }
      return true
    }, undefined, (committed: boolean): void => {
      if (!committed) return
      const key: string = articleId + ':' + collectionId
      if (link) {
        if (link.createdItem && createdRevision > 0) link.createdItem.dateModified = createdRevision
        link.linked = true
        DBHelper.pendingLinks.set(key, link)
      } else {
        DBHelper.pendingLinks.delete(key)
      }
    })
    if (added && touch) DBHelper.notifyCommittedImport()
    return added
  }

  /** One user confirmation is one membership revision, regardless of how many
   * destinations were checked. Keep existing links and import ownership intact. */
  static async addArticleToCollections(articleId: number, collectionIds: number[]): Promise<number[]> {
    const targets: number[] = Array.from(new Set<number>(collectionIds))
    if (targets.length === 0) return []
    if (!Number.isSafeInteger(articleId) || articleId <= 0) throw new Error('Invalid article ID')
    const added: number[] = await DBHelper.runTransaction<number[]>(async (): Promise<number[]> => {
      const current: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(articleId)
      if (!current) throw new Error('Missing article')
      const inserted: number[] = []
      for (const id of targets) {
        if (!Number.isSafeInteger(id) || id <= 0) throw new Error('Invalid collection ID')
        if (await DBHelper.addRelationUnlocked('collection_articles', 'collectionId', articleId, id)) {
          inserted.push(id)
        }
      }
      if (inserted.length > 0) await DBHelper.touchMembershipUnlocked(articleId, current)
      return inserted
    }, undefined, (committed: number[]): void => {
      for (const id of committed) DBHelper.pendingLinks.delete(articleId + ':' + id)
    })
    if (added.length > 0) DBHelper.notifyCommittedImport()
    return added
  }

  static async isArticleInCollection(articleId: number, collectionId: number): Promise<boolean> {
    if (!DBHelper.store || articleId <= 0 || collectionId <= 0) return false
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collection_articles')
    predicates.equalTo('collectionId', collectionId).and().equalTo('articleId', articleId).limitAs(1)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, ['articleId'])
    try {
      return DBHelper.safeGoToNextRow(resultSet)
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async removeArticleFromCollection(articleId: number, collectionId: number, touch: boolean = true,
    link?: BibtexSaveResult): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collection_articles')
    predicates.equalTo('collectionId', collectionId).and().equalTo('articleId', articleId)
    const removed: boolean = await DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      const key: string = articleId + ':' + collectionId
      if (link && DBHelper.pendingLinks.get(key) !== link) return false
      if (await DBHelper.deleteUnlocked(predicates) <= 0) return false
      if (touch) {
        const current: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(articleId)
        if (current) await DBHelper.touchMembershipUnlocked(articleId, current)
      }
      return true
    }, undefined, (committed: boolean): void => {
      if (!committed) return
      DBHelper.pendingLinks.delete(articleId + ':' + collectionId)
      if (link) link.linked = false
    })
    if (removed && touch) DBHelper.notifyCommittedImport()
  }

  static async removeArticleFromAllCollections(articleId: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collection_articles')
    predicates.equalTo('articleId', articleId)
    await DBHelper.safeDelete(predicates)
  }

  static async queryCollectionCountByArticleId(articleId: number): Promise<number> {
    if (!DBHelper.store) return 0
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collection_articles')
    predicates.equalTo('articleId', articleId)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, ['collectionId'])
    try {
      let count: number = 0
      while (DBHelper.safeGoToNextRow(resultSet)) {
        count++
      }
      return count
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryFirstCollectionIdForArticle(articleId: number): Promise<number> {
    if (!DBHelper.store) return 0
    const sql: string = `SELECT collectionId FROM collection_articles WHERE articleId = ${articleId} LIMIT 1`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      let collectionId: number = 0
      if (DBHelper.safeGoToNextRow(resultSet)) {
        collectionId = DBHelper.safeGetLongByIndex(resultSet, 0)
      }
      return collectionId
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryCollectionIdsByArticleId(articleId: number): Promise<Array<number>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collection_articles')
    predicates.equalTo('articleId', articleId).orderByAsc('collectionId')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, ['collectionId'])
    try {
      const collectionIds: Array<number> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        collectionIds.push(DBHelper.safeGetLong(resultSet, 'collectionId'))
      }
      return collectionIds
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryCollectionIdsByArticleIds(
    itemIds: Array<number>
  ): Promise<Map<number, Array<number>>> {
    const collectionIdsByItem: Map<number, Array<number>> = new Map<number, Array<number>>()
    if (itemIds.length === 0) return collectionIdsByItem
    const validIds: Array<number> = DBHelper.validateBatchItemIds(itemIds)
    for (let index: number = 0; index < validIds.length; index++) {
      collectionIdsByItem.set(validIds[index], [])
    }
    if (!DBHelper.store || validIds.length === 0) return collectionIdsByItem
    const placeholders: string = DBHelper.buildBoundPlaceholders(validIds.length)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      `SELECT articleId, collectionId FROM collection_articles WHERE articleId IN (${placeholders}) ` +
      'ORDER BY articleId ASC, collectionId ASC', DBHelper.createItemIdBindArgs(validIds))
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const itemId: number = DBHelper.safeGetLong(resultSet, 'articleId')
        const collectionIds: Array<number> | undefined = collectionIdsByItem.get(itemId)
        if (collectionIds !== undefined) {
          collectionIds.push(DBHelper.safeGetLong(resultSet, 'collectionId'))
        }
      }
      return collectionIdsByItem
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // ---------- tags ----------

  static async tagChoices(): Promise<Tag[]> {
    if (!DBHelper.store) throw new Error('Tag store unavailable')
    const rows = await DBHelper.safeQuerySql(
      'SELECT t.id,t.name,COUNT(a.id) AS n FROM tags t LEFT JOIN article_tags r ON r.tagId=t.id ' +
      'LEFT JOIN local_articles a ON a.id=r.articleId AND a.deletedAt=0 GROUP BY t.id,t.name ORDER BY t.name COLLATE NOCASE')
    const result: Tag[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const tag = new Tag()
        tag.id = DBHelper.safeGetLong(rows, 'id')
        tag.name = DBHelper.safeGetString(rows, 'name')
        tag.count = DBHelper.safeGetLong(rows, 'n')
        result.push(tag)
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    return result
  }

  // Apply only the user's membership delta. Unrelated concurrent additions survive.
  // A stale rename must never overwrite a label edited on another device.
  static async saveArticleTagSelection(articleId: number, added: number, original: Tag[], changed: Tag[],
    before: number[], selected: number[]): Promise<Map<number, number>> {
    const mapped = new Map<number, number>()
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const owner = await DBHelper.queryActiveLiteratureItemById(articleId)
      if (!owner || owner.dateAdded !== added) throw new Error('tag_owner')
      const current = await DBHelper.queryAllTags()
      const touched = new Set<number>()
      for (const tag of changed) {
        const old = original.find((row: Tag) => row.id === tag.id)
        const active = current.find((row: Tag) => row.id === tag.id)
        const name = tag.name.trim()
        if (old && old.name === tag.name && selected.includes(tag.id) === before.includes(tag.id)) continue
        if (tag.id > 0 && (!old || !active || active.name !== old.name)) throw new Error('tag_conflict')
        let id = tag.id
        if (!old || old.name !== tag.name) {
          if (!name || current.some((row: Tag) => row.id !== tag.id && row.name.trim().toLowerCase() === name.toLowerCase())) {
            throw new Error('tag_conflict')
          }
          if (!old) {
            id = await DBHelper.insertUnlocked('tags', { 'name': name }, false)
            if (id <= 0) throw new Error('tag_insert')
            mapped.set(tag.id, id)
            const inserted = tag.clone()
            inserted.id = id
            current.push(inserted)
          } else if (active) {
            const where = new relationalStore.RdbPredicates('tags')
            where.equalTo('id', id).and().equalTo('name', old.name)
            if (await DBHelper.updateUnlocked({ 'name': name }, where) !== 1) throw new Error('tag_conflict')
            // Pin the former name while upgrading legacy name-only sync
            // receipts. Later renames of the same row keep this first origin.
            if (await DBHelper.archiveHint('org.actor')) {
              await DBHelper.executeSqlUnlocked(
                'INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
                ['org.tag.' + id, 'g:legacy:' + old.name])
            }
            active.name = name
            const links = await DBHelper.safeQuerySql('SELECT articleId FROM article_tags WHERE tagId=?', [id])
            try {
              while (DBHelper.safeGoToNextRow(links)) touched.add(DBHelper.safeGetLong(links, 'articleId'))
            } finally {
              DBHelper.safeClose(links)
            }
          }
        }
        if (before.includes(tag.id) === selected.includes(tag.id)) continue
        if (selected.includes(tag.id)) {
          if (await DBHelper.addRelationUnlocked('article_tags', 'tagId', articleId, id)) touched.add(articleId)
        } else {
          const relation = new relationalStore.RdbPredicates('article_tags')
          relation.equalTo('articleId', articleId).and().equalTo('tagId', id)
          if (await DBHelper.deleteUnlocked(relation)) touched.add(articleId)
        }
      }
      await DBHelper.touchCollectionMembersUnlocked(Array.from(touched))
    })
    DBHelper.notifyLibraryChangedForSync()
    return mapped
  }

  static async insertTag(name: string): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const valueBucket: relationalStore.ValuesBucket = { 'name': name }
    const newId: number = await DBHelper.safeInsertNoConflict('tags', valueBucket)
    return newId
  }

  static async queryAllTags(): Promise<Array<Tag>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('tags')
    predicates.orderByAsc('name')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, ['id', 'name'])
    try {
      const results: Array<Tag> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const tag: Tag = new Tag()
        tag.id = DBHelper.safeGetLong(resultSet, 'id')
        tag.name = DBHelper.safeGetString(resultSet, 'name')
        results.push(tag)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryTagByName(name: string): Promise<Tag | null> {
    if (!DBHelper.store) return null
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('tags')
    predicates.equalTo('name', name)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, ['id', 'name'])
    try {
      let result: Tag | null = null
      if (DBHelper.safeGoToNextRow(resultSet)) {
        result = new Tag()
        result.id = DBHelper.safeGetLong(resultSet, 'id')
        result.name = DBHelper.safeGetString(resultSet, 'name')
      }
      return result
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async addArticleTag(articleId: number, tagId: number, touch: boolean = true): Promise<boolean> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    // Existence check instead of INSERT OR IGNORE + unconditional touch:
    // re-importing unchanged tags during a sync pull must NOT bump
    // dateModified, or every device re-pushes the item forever (sync churn).
    const added: boolean = await DBHelper.runTransaction<boolean>((): Promise<boolean> =>
      DBHelper.addRelationUnlocked('article_tags', 'tagId', articleId, tagId))
    if (!added) return false
    if (touch) await DBHelper.touchLiteratureItemForSync(articleId, '', 'metadata')
    return true
  }

  static async removeArticleTag(articleId: number, tagId: number, touch: boolean = true): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('article_tags')
    predicates.equalTo('articleId', articleId).and().equalTo('tagId', tagId)
    await DBHelper.safeDelete(predicates)
    if (touch) await DBHelper.touchLiteratureItemForSync(articleId, '', 'metadata')
  }

  static async queryTagsByArticleId(articleId: number): Promise<Array<Tag>> {
    if (!DBHelper.store) return []
    const sql: string = `SELECT t.id, t.name FROM tags t INNER JOIN article_tags at ON t.id = at.tagId
      WHERE at.articleId = ${articleId} ORDER BY t.name`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      const results: Array<Tag> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const tag: Tag = new Tag()
        tag.id = DBHelper.safeGetLong(resultSet, 'id')
        tag.name = DBHelper.safeGetString(resultSet, 'name')
        results.push(tag)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryTagsByArticleIds(itemIds: Array<number>): Promise<Map<number, Array<Tag>>> {
    const tagsByItem: Map<number, Array<Tag>> = new Map<number, Array<Tag>>()
    if (itemIds.length === 0) return tagsByItem
    const validIds: Array<number> = DBHelper.validateBatchItemIds(itemIds)
    for (let index: number = 0; index < validIds.length; index++) {
      tagsByItem.set(validIds[index], [])
    }
    if (!DBHelper.store || validIds.length === 0) return tagsByItem
    const placeholders: string = DBHelper.buildBoundPlaceholders(validIds.length)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT at.articleId AS ownerArticleId, t.id AS tagId, t.name AS tagName FROM tags t ' +
      `INNER JOIN article_tags at ON t.id = at.tagId WHERE at.articleId IN (${placeholders}) ` +
      'ORDER BY at.articleId ASC, t.name ASC, t.id ASC', DBHelper.createItemIdBindArgs(validIds))
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const itemId: number = DBHelper.safeGetLong(resultSet, 'ownerArticleId')
        const tags: Array<Tag> | undefined = tagsByItem.get(itemId)
        if (tags !== undefined) {
          const tag: Tag = new Tag()
          tag.id = DBHelper.safeGetLong(resultSet, 'tagId')
          tag.name = DBHelper.safeGetString(resultSet, 'tagName')
          tags.push(tag)
        }
      }
      return tagsByItem
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryArticlesByTagId(tagId: number): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const cols: string = DBHelper.ITEM_COLUMNS.map((c: string): string => 'la.' + c).join(', ')
    const sql: string = `SELECT ${cols} FROM local_articles la INNER JOIN article_tags at ON la.id = at.articleId WHERE at.tagId = ${tagId} AND la.deletedAt = 0 ORDER BY la.dateAdded DESC`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // ---------- notes ----------

  // Retire only a known version of a complete note. A later independent edit
  // with the same text survives. Do not retain deleted note text in the log.
  private static noteDigest(content: string): string {
    return Sha256Compat.hashSmallStringSync(content.trim().replace(/\r\n/g, '\n'))
  }

  static isRetiredNote(content: string, modified: number, revisions: ArchiveNoteRevision[]): boolean {
    const digest: string = DBHelper.noteDigest(content)
    return revisions.some((entry: ArchiveNoteRevision): boolean =>
      entry.digest === digest && entry.through >= modified)
  }

  static async queryNoteRevisions(articleId: number): Promise<ArchiveNoteRevision[]> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT digest, through FROM note_revisions WHERE articleId=? ORDER BY digest', [articleId])
    const revisions: ArchiveNoteRevision[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        revisions.push({ digest: DBHelper.safeGetString(rows, 'digest'), through: DBHelper.safeGetLong(rows, 'through') })
      }
      return revisions
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  private static async storeNoteRevisionUnlocked(articleId: number, digest: string, through: number): Promise<void> {
    await DBHelper.executeSqlUnlocked(
      'INSERT OR REPLACE INTO note_revisions (articleId,digest,through) SELECT ?,?,? WHERE NOT EXISTS ' +
      '(SELECT 1 FROM note_revisions WHERE articleId=? AND digest=? AND through>=?)',
      [articleId, digest, through, articleId, digest, through])
  }

  private static async retireNoteUnlocked(articleId: number, id: number, replacement?: string): Promise<void> {
    if (articleId <= 0) return
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT content, dateModified FROM notes WHERE id=? AND articleId=?', [id, articleId])
    let content: string = ''
    let modified: number = 0
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return
      content = DBHelper.safeGetString(rows, 'content')
      modified = DBHelper.safeGetLong(rows, 'dateModified')
    } finally {
      DBHelper.safeClose(rows)
    }
    if (!content.trim() || (replacement !== undefined && content.trim() === replacement.trim())) return
    await DBHelper.storeNoteRevisionUnlocked(articleId, DBHelper.noteDigest(content), modified)
  }

  private static async requireActiveNoteOwnerUnlocked(articleId: number): Promise<void> {
    const owner: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT 1 FROM local_articles WHERE id=? AND deletedAt=0', [articleId])
    try {
      if (!DBHelper.safeGoToNextRow(owner)) throw new Error('Missing parent for note')
    } finally {
      DBHelper.safeClose(owner)
    }
  }

  static noteSetDigest(rows: Note[]): string {
    const contents: string[] = rows.map((row: Note): string =>
      JSON.stringify([row.id.toString(), row.content, row.dateAdded.toString(), row.dateModified.toString()]))
    return Sha256Compat.hashSmallStringSync(JSON.stringify(contents.sort()))
  }

  private static async advanceNoteClocksUnlocked(updates: Map<number, ArchiveNoteUpdate>): Promise<void> {
    const notes: ArchiveNoteUpdate[] = Array.from(updates.values())
    for (let i: number = 0; i < notes.length; i++) {
      const note: Note = notes[i].original
      await DBHelper.requireActiveNoteOwnerUnlocked(note.articleId)
      // The projected mirror is valid only for the exact note we read. A
      // concurrent delete/edit must abort the commit and rebuild the mirror.
      const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('notes')
      where.equalTo('id', note.id).and().equalTo('articleId', note.articleId)
        .and().equalTo('content', note.content).and().equalTo('dateAdded', note.dateAdded)
        .and().equalTo('dateModified', note.dateModified)
      if (await DBHelper.updateUnlocked({ 'dateModified': notes[i].updated.dateModified }, where) !== 1) {
        throw new Error('Note changed during import')
      }
    }
  }

  private static async applyNoteRevisionsUnlocked(articleId: number, revisions: ArchiveNoteRevision[]): Promise<void> {
    await DBHelper.requireActiveNoteOwnerUnlocked(articleId)
    for (let i: number = 0; i < revisions.length; i++) {
      const entry: ArchiveNoteRevision = revisions[i]
      if (!entry || typeof entry.digest !== 'string' || !/^[a-f0-9]{64}$/.test(entry.digest) ||
        !Number.isSafeInteger(entry.through) || entry.through < 0) throw new Error('Invalid note revision')
      await DBHelper.storeNoteRevisionUnlocked(articleId, entry.digest, entry.through)
    }
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id,content,dateModified FROM notes WHERE articleId=?', [articleId])
    const remove: number[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        if (DBHelper.isRetiredNote(DBHelper.safeGetString(rows, 'content'),
          DBHelper.safeGetLong(rows, 'dateModified'), revisions)) remove.push(DBHelper.safeGetLong(rows, 'id'))
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    for (let i: number = 0; i < remove.length; i++) {
      await DBHelper.executeSqlUnlocked('DELETE FROM notes WHERE id=? AND articleId=?', [remove[i], articleId])
    }
  }

  static async insertNote(
    articleId: number,
    content: string,
    dateAdded: number = 0,
    dateModified: number = 0,
    noteType: string = 'item',
    touch: boolean = true,
    expectedSource?: string
  ): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const now: number = Date.now()
    const valueBucket: relationalStore.ValuesBucket = {
      'articleId': articleId,
      'type': noteType === 'standalone' ? 'standalone' : 'item',
      'content': content,
      'dateAdded': dateAdded > 0 ? dateAdded : now,
      'dateModified': dateModified > 0 ? dateModified : now
    }
    if (articleId <= 0) return DBHelper.safeInsertNoConflict('notes', valueBucket)
    if (!touch) {
      // Import suppresses notifications, but it still shares the writer
      // queue and the active-parent invariant with sidebar and AI saves.
      return DBHelper.runTransaction<number>(async (): Promise<number> => {
        await DBHelper.requireActiveNoteOwnerUnlocked(articleId)
        return DBHelper.insertUnlocked('notes', valueBucket, false)
      })
    }
    // A retry must never insert a second note because the sync event failed.
    const newId: number = await DBHelper.runTransaction<number>(async (): Promise<number> => {
      if (expectedSource && expectedSource !== await DBHelper.aiSourceId(articleId)) {
        throw new Error('PDF 版本已变化，未保存过期总结')
      }
      const id: number = await DBHelper.insertUnlocked('notes', valueBucket, false)
      if (id <= 0) throw new Error('Note insert failed')
      await DBHelper.recordNoteChangeUnlocked(articleId)
      return id
    })
    DBHelper.notifyLibraryChangedForSync()
    return newId
  }

  /** Read and append under one writer lock so a delayed AI response cannot
   * replace text already committed by the editor or another response. */
  static async appendToItemNote(articleId: number, block: string, expectedSource?: string): Promise<void> {
    if (!DBHelper.store || articleId <= 0) throw new Error('Missing note target')
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      // Generated blocks may only extend another AI note, even if the user
      // edited a different note while the answer was streaming.
      if (expectedSource && expectedSource !== await DBHelper.aiSourceId(articleId)) {
        throw new Error('PDF 版本已变化，未追加过期内容')
      }
      const target: string = block.startsWith('<!--AI-META:{') ?
        " AND type = 'item' AND instr(content, '<!--AI-META:{') = 1" : ''
      const prefix: string = '<!--AI-META:{"sourceId":' + JSON.stringify(expectedSource ?? '') + ','
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT id, content FROM notes WHERE articleId = ?' + target +
          (expectedSource ? ' AND instr(content, ?) = 1' : '') + ' ORDER BY dateModified DESC, id DESC LIMIT 1',
        expectedSource ? [articleId, prefix] : [articleId])
      let id: number = 0
      let content: string = ''
      try {
        if (DBHelper.safeGoToNextRow(rows)) {
          id = DBHelper.safeGetLong(rows, 'id')
          content = DBHelper.safeGetString(rows, 'content')
        }
      } finally {
        DBHelper.safeClose(rows)
      }
      const now: number = Date.now()
      if (id > 0) {
        const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('notes')
        where.equalTo('id', id).and().equalTo('articleId', articleId)
        const patch: relationalStore.ValuesBucket = {
          'content': content ? content + '\n\n' + block : block, 'dateModified': now
        }
        await DBHelper.retireNoteUnlocked(articleId, id)
        if (await DBHelper.updateUnlocked(patch, where) !== 1) throw new Error('Note changed during append')
      } else {
        const values: relationalStore.ValuesBucket = {
          'articleId': articleId, 'type': 'item', 'content': block, 'dateAdded': now, 'dateModified': now
        }
        if (await DBHelper.insertUnlocked('notes', values, false) <= 0) throw new Error('Note insert failed')
      }
      await DBHelper.recordNoteChangeUnlocked(articleId)
    })
    DBHelper.notifyLibraryChangedForSync()
  }

  private static async recordNoteChangeUnlocked(articleId: number): Promise<void> {
    const now: number = Date.now()
    const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    where.equalTo('id', articleId).and().equalTo('deletedAt', 0)
    const values: relationalStore.ValuesBucket = { 'dateModified': now }
    if (await DBHelper.updateUnlocked(values, where) !== 1) throw new Error('Missing parent for note')
    await DBHelper.insertCloudEventUnlocked(articleId, '', 'details', now)
  }

  /** All notes (item + standalone), newest modification first. */
  static async queryAllNotes(): Promise<Array<Note>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('notes')
    predicates.orderByDesc('dateModified')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'articleId', 'type', 'content', 'dateAdded', 'dateModified'])
    try {
      const results: Array<Note> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const note: Note = new Note()
        note.id = DBHelper.safeGetLong(resultSet, 'id')
        note.articleId = DBHelper.safeGetLong(resultSet, 'articleId')
        const noteType: string = DBHelper.safeGetString(resultSet, 'type')
        note.type = noteType === 'standalone' ? 'standalone' : 'item'
        note.content = DBHelper.safeGetString(resultSet, 'content')
        note.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
        note.dateModified = DBHelper.safeGetLong(resultSet, 'dateModified')
        results.push(note)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryNotesByArticleId(articleId: number): Promise<Array<Note>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('notes')
    predicates.equalTo('articleId', articleId).orderByDesc('dateModified')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'articleId', 'type', 'content', 'dateAdded', 'dateModified'])
    try {
      const results: Array<Note> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const note: Note = new Note()
        note.id = DBHelper.safeGetLong(resultSet, 'id')
        note.articleId = DBHelper.safeGetLong(resultSet, 'articleId')
        const noteType: string = DBHelper.safeGetString(resultSet, 'type')
        note.type = noteType === 'standalone' ? 'standalone' : 'item'
        note.content = DBHelper.safeGetString(resultSet, 'content')
        note.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
        note.dateModified = DBHelper.safeGetLong(resultSet, 'dateModified')
        results.push(note)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryNotesByArticleIds(itemIds: Array<number>): Promise<Map<number, Array<Note>>> {
    const notesByItem: Map<number, Array<Note>> = new Map<number, Array<Note>>()
    if (itemIds.length === 0) return notesByItem
    const validIds: Array<number> = DBHelper.validateBatchItemIds(itemIds)
    for (let index: number = 0; index < validIds.length; index++) {
      notesByItem.set(validIds[index], [])
    }
    if (!DBHelper.store || validIds.length === 0) return notesByItem
    const placeholders: string = DBHelper.buildBoundPlaceholders(validIds.length)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id, articleId, content, dateAdded, dateModified FROM notes ' +
      `WHERE articleId IN (${placeholders}) ORDER BY articleId ASC, dateModified DESC, id DESC`,
      DBHelper.createItemIdBindArgs(validIds))
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const itemId: number = DBHelper.safeGetLong(resultSet, 'articleId')
        const notes: Array<Note> | undefined = notesByItem.get(itemId)
        if (notes !== undefined) {
          const note: Note = new Note()
          note.id = DBHelper.safeGetLong(resultSet, 'id')
          note.articleId = itemId
          note.content = DBHelper.safeGetString(resultSet, 'content')
          note.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
          note.dateModified = DBHelper.safeGetLong(resultSet, 'dateModified')
          notes.push(note)
        }
      }
      return notesByItem
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Merge only the exact fragments observed by the caller. A stale target,
   * changed fragment or failed event must leave the entire document intact. */
  static async updateNote(note: Note, fragments: Note[] = [], expectedContent?: string,
    expectedSource?: string): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    if (fragments.length > 0 && fragments[0].id !== note.id) throw new Error('Invalid note target')
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      if (expectedSource && expectedSource !== await DBHelper.aiSourceId(note.articleId)) {
        throw new Error('PDF 版本已变化，未覆盖当前笔记')
      }
      const values: relationalStore.ValuesBucket = {
        'type': note.type === 'standalone' ? 'standalone' : 'item',
        'content': note.content,
        'dateModified': Date.now()
      }
      for (let i: number = 0; i < Math.max(1, fragments.length); i++) {
        const source: Note = fragments.length === 0 ? note : fragments[i]
        if (source.articleId !== note.articleId) throw new Error('Note ownership changed')
        const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('notes')
        where.equalTo('id', source.id).and().equalTo('articleId', note.articleId)
        if (fragments.length > 0) {
          where.and().equalTo('dateModified', source.dateModified).and().equalTo('content', source.content)
        } else if (expectedContent !== undefined) {
          // A sidebar save may be retried long after recovery displayed it.
          // Compare under the writer lock, including edits made in the meantime.
          where.and().equalTo('content', expectedContent)
        }
        await DBHelper.retireNoteUnlocked(note.articleId, source.id, i === 0 ? note.content : undefined)
        const count: number = i === 0 ? await DBHelper.updateUnlocked(values, where) :
          await DBHelper.deleteUnlocked(where)
        if (count !== 1) throw new Error('Note changed during save')
      }
      if (note.articleId > 0) await DBHelper.recordNoteChangeUnlocked(note.articleId)
    })
    if (note.articleId > 0) DBHelper.notifyLibraryChangedForSync()
  }

  static async deleteNote(id: number, touch: boolean = true, expectedArticleId: number = 0,
    expectedContent?: string): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const changed: boolean = await DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      let articleId: number = 0
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT articleId FROM notes WHERE id = ? LIMIT 1', [id])
      try {
        if (!DBHelper.safeGoToNextRow(rows)) return false
        articleId = DBHelper.safeGetLong(rows, 'articleId')
      } finally {
        DBHelper.safeClose(rows)
      }
      if (expectedArticleId > 0 && articleId !== expectedArticleId) return false
      const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('notes')
      where.equalTo('id', id).and().equalTo('articleId', articleId)
      if (expectedContent !== undefined) where.and().equalTo('content', expectedContent)
      if (touch) await DBHelper.retireNoteUnlocked(articleId, id)
      if (await DBHelper.deleteUnlocked(where) !== 1) throw new Error('Note changed before deletion')
      if (!touch || articleId <= 0) return false
      await DBHelper.recordNoteChangeUnlocked(articleId)
      return true
    })
    if (changed) DBHelper.notifyLibraryChangedForSync()
  }

  static async queryTranslationDrafts(articleId: number): Promise<Map<string, string>> {
    const prefix = 'trDraft:' + articleId + ':'
    const rows = await DBHelper.safeQuerySql(
      'SELECT metadataKey,metadataValue FROM citeora_app_metadata WHERE metadataKey GLOB ?', [prefix + '*'])
    const drafts = new Map<string, string>()
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        drafts.set(DBHelper.safeGetStringByIndex(rows, 0).slice(prefix.length), DBHelper.safeGetStringByIndex(rows, 1))
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    return drafts
  }

  static async saveTranslationDraft(articleId: number, key: string, payload: string): Promise<void> {
    if (articleId <= 0 || !key) return
    const metadataKey = 'trDraft:' + articleId + ':' + key
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      if (!payload) {
        await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', [metadataKey])
      } else {
        await DBHelper.executeSqlUnlocked('INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) ' +
          'SELECT ?,? FROM local_articles WHERE id=?', [metadataKey, payload, articleId])
      }
    })
  }

  static async queryPdfAnnotationSnapshot(articleId: number): Promise<PdfAnnotationSnapshot | null> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('pdf_annotations')
    predicates.equalTo('articleId', articleId)
    const rows: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, ['annotationsJson', 'modifiedTime'])
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return null
      const snapshot: PdfAnnotationSnapshot = new PdfAnnotationSnapshot()
      snapshot.annotationsJson = DBHelper.safeGetString(rows, 'annotationsJson')
      snapshot.modifiedTime = DBHelper.safeGetLong(rows, 'modifiedTime')
      return snapshot
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async queryPdfAnnotationsJson(articleId: number): Promise<string> {
    const snapshot: PdfAnnotationSnapshot | null = await DBHelper.queryPdfAnnotationSnapshot(articleId)
    return snapshot === null ? '[]' : snapshot.annotationsJson
  }

  /** Preserve the original annotation revision on merge/undo. In particular,
   * an empty array can be a real edit, distinct from a never-written row. */
  static async replacePdfAnnotationSnapshot(articleId: number, expected: PdfAnnotationSnapshot | null,
    next: PdfAnnotationSnapshot | null, primaryId?: string): Promise<boolean> {
    return DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      if (primaryId !== undefined && ((await DBHelper.queryAttachmentsByItemId(articleId))
        .find((row: Attachment): boolean => row.isPrimary)?.id ?? '') !== primaryId) return false
      const current: PdfAnnotationSnapshot | null = await DBHelper.queryPdfAnnotationSnapshot(articleId)
      if (current?.modifiedTime !== expected?.modifiedTime ||
        current?.annotationsJson !== expected?.annotationsJson) return false
      if (next === null) {
        const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('pdf_annotations')
        where.equalTo('articleId', articleId)
        await DBHelper.deleteUnlocked(where)
      } else {
        const values: relationalStore.ValuesBucket = {
          'articleId': articleId, 'annotationsJson': next.annotationsJson, 'modifiedTime': next.modifiedTime
        }
        await DBHelper.insertUnlocked('pdf_annotations', values, true)
      }
      return true
    })
  }

  /** A reader must still own its baseline on every write, including retries.
   * Commit the edit and its sync event together without changing the
   * independent revision used to merge the parent bibliography. */
  static async savePdfAnnotationsJson(articleId: number, annotationsJson: string,
    expected: PdfAnnotationSnapshot | null, receipt?: PdfAnnotationSnapshot,
    attachmentId?: string): Promise<PdfAnnotationSnapshot | null> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    if (articleId <= 0) return null
    const next: PdfAnnotationSnapshot = new PdfAnnotationSnapshot()
    next.annotationsJson = annotationsJson
    const saved: boolean = await DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      const previous: PdfAnnotationSnapshot | null = await DBHelper.queryPdfAnnotationSnapshot(articleId)
      if (attachmentId !== undefined &&
        ((await DBHelper.queryPrimaryAttachment(articleId))?.id ?? '') !== attachmentId) return false
      if (previous?.modifiedTime !== expected?.modifiedTime ||
        previous?.annotationsJson !== expected?.annotationsJson) return false
      const now: number = Date.now()
      next.modifiedTime = Math.max(now, (previous?.modifiedTime ?? 0) + 1)
      // The reader may still be open after a remote deletion. Reject the
      // stale save so its draft remains available to the reader.
      const parent: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT id FROM local_articles WHERE id = ? AND deletedAt = 0', [articleId])
      try {
        if (!DBHelper.safeGoToNextRow(parent)) return false
      } finally {
        DBHelper.safeClose(parent)
      }
      const values: relationalStore.ValuesBucket = {
        'articleId': articleId, 'annotationsJson': annotationsJson, 'modifiedTime': next.modifiedTime
      }
      await DBHelper.insertUnlocked('pdf_annotations', values, true)
      await DBHelper.insertCloudEventUnlocked(articleId, '', 'annotation', now)
      return true
    })
    if (!saved) return null
    // A lost response can be reconciled only with the actual committed revision.
    if (receipt !== undefined) {
      receipt.annotationsJson = next.annotationsJson
      receipt.modifiedTime = next.modifiedTime
    }
    // The annotation and its pending event have already committed. A UI
    // notification failure must not turn this revision into an uncertain write.
    try {
      DBHelper.notifyCloudChange()
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Annotation change notification failed: ' + (e as Error).message)
    }
    return next
  }

  // ---------- pdf_reading_states ----------

  static async queryPdfReadingState(articleId: number): Promise<PdfReadingState | null> {
    if (!DBHelper.store) return null
    const predicates: relationalStore.RdbPredicates =
      new relationalStore.RdbPredicates('pdf_reading_states')
    predicates.equalTo('articleId', articleId)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'articleId', 'currentPage', 'totalPages', 'lastReadTime', 'zoomScale', 'viewMode', 'fitMode'])
    try {
      let result: PdfReadingState | null = null
      if (DBHelper.safeGoToNextRow(resultSet)) {
        result = new PdfReadingState()
        result.id = DBHelper.safeGetLong(resultSet, 'id')
        result.articleId = DBHelper.safeGetLong(resultSet, 'articleId')
        result.currentPage = DBHelper.safeGetLong(resultSet, 'currentPage')
        result.totalPages = DBHelper.safeGetLong(resultSet, 'totalPages')
        result.lastReadTime = DBHelper.safeGetLong(resultSet, 'lastReadTime')
        result.zoomScale = DBHelper.safeGetDouble(resultSet, 'zoomScale')
        result.viewMode = DBHelper.safeGetString(resultSet, 'viewMode')
        result.fitMode = DBHelper.safeGetString(resultSet, 'fitMode')
      }
      return result
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async replaceImportedReadingState(articleId: number, expected: PdfReadingState | null,
    next: PdfReadingState | null, primaryId?: string,
    onUnconfirmed?: (written: PdfReadingState) => void): Promise<PdfReadingState | null> {
    let saved: PdfReadingState | null = null
    let written: relationalStore.ValuesBucket = {}
    await DBHelper.runTransaction<number>(async (): Promise<number> => {
      if (primaryId !== undefined && ((await DBHelper.queryAttachmentsByItemId(articleId))
        .find((row: Attachment): boolean => row.isPrimary)?.id ?? '') !== primaryId) {
        throw new Error('PDF 版本已变化，请重新同步')
      }
      const current: PdfReadingState | null = await DBHelper.queryPdfReadingState(articleId)
      if (JSON.stringify(current) !== JSON.stringify(expected)) return 0
      if (next === null) {
        const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('pdf_reading_states')
        where.equalTo('articleId', articleId)
        await DBHelper.deleteUnlocked(where)
        return 0
      }
      if (next.articleId !== articleId) throw new Error('阅读进度与文献不匹配')
      written = DBHelper.readingStateValues(next)
      const id = await DBHelper.insertUnlocked('pdf_reading_states', written, true)
      if (id <= 0) throw new Error('写入阅读进度失败')
      return id
    }, undefined, async (id: number): Promise<void> => {
      // A read connection can still see the old row before commit. Read the
      // committed revision while the write queue still excludes other edits.
      if (id <= 0) return
      try {
        const state = await DBHelper.queryPdfReadingState(articleId)
        if (!state || (state.id > 0 && state.id !== id)) throw new Error('无法确认已保存的阅读进度')
        saved = state
      } catch (e) {
        // The insert already committed. Supply its exact post-image for the
        // importer's conditional undo, never a newer edit seen by the reader.
        if (onUnconfirmed) {
          const receipt = new PdfReadingState()
          receipt.id = id
          receipt.articleId = articleId
          receipt.currentPage = written['currentPage'] as number
          receipt.totalPages = written['totalPages'] as number
          receipt.lastReadTime = written['lastReadTime'] as number
          receipt.zoomScale = written['zoomScale'] as number
          receipt.viewMode = written['viewMode'] as string
          receipt.fitMode = written['fitMode'] as string
          onUnconfirmed(receipt)
        }
        throw e as Error
      }
    })
    return saved
  }

  private static readingStateValues(state: PdfReadingState): relationalStore.ValuesBucket {
    return {
      'articleId': state.articleId,
      'currentPage': state.currentPage,
      'totalPages': state.totalPages,
      'lastReadTime': state.lastReadTime > 0 ? state.lastReadTime : Date.now(),
      'zoomScale': state.zoomScale > 0 ? state.zoomScale : 1.0,
      'viewMode': state.viewMode || 'continuous',
      'fitMode': state.fitMode || 'width'
    }
  }

  private static readonly ARTICLE_VISIT_PREFIX: string = 'articleVisit:'

  private static notifyRecentReadingChanged(): void {
    try {
      const version = AppStorage.get<number>('recentReadingVersion') ?? 0
      AppStorage.setOrCreate<number>('recentReadingVersion', version + 1)
    } catch (e) {
      // The write has committed even if the observing page is gone.
      hilog.warn(DOMAIN, TAG, 'Recent reading notification failed: ' + (e as Error).message)
    }
  }

  /** Detail and web visits are local. Never create or replace a PDF position for them. */
  static async recordArticleVisit(articleId: number, refresh: boolean = true): Promise<void> {
    if (!DBHelper.store || articleId <= 0) return
    await DBHelper.safeExecuteSql(
      'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey, metadataValue) ' +
      'SELECT ?, ? FROM local_articles WHERE id=? AND deletedAt=0',
      [DBHelper.ARTICLE_VISIT_PREFIX + articleId, String(Date.now()), articleId])
    if (refresh) DBHelper.notifyRecentReadingChanged()
  }

  static async savePdfReadingState(state: PdfReadingState, attachmentId?: string,
    closing: boolean = false): Promise<boolean> {
    if (!DBHelper.store || state.articleId <= 0) return false
    let written: number
    if (attachmentId !== undefined || closing) {
      written = await DBHelper.runTransaction<number>(async (): Promise<number> => {
        if (attachmentId !== undefined &&
          ((await DBHelper.queryPrimaryAttachment(state.articleId))?.id ?? '') !== attachmentId) return 0
        if (!await DBHelper.queryActiveLiteratureItemById(state.articleId)) return 0
        // The closing WebView reply may arrive after a newer local or
        // imported position. Check under the writer lock only on close.
        if (closing && state.lastReadTime > 0) {
          const current = await DBHelper.queryPdfReadingState(state.articleId)
          if (current && current.lastReadTime > state.lastReadTime) return 0
        }
        return DBHelper.insertUnlocked('pdf_reading_states', DBHelper.readingStateValues(state), true)
      })
    } else {
      written = await DBHelper.safeInsert('pdf_reading_states', DBHelper.readingStateValues(state))
    }
    if (written < 0) throw new Error('写入阅读进度失败')
    if (written === 0) return false
    DBHelper.notifyRecentReadingChanged()
    return true
  }

  /** Items read within the window (default 30 days), most recent first. */
  static async queryRecentlyReadArticles(limit: number,
    windowMs: number = 30 * 24 * 60 * 60 * 1000): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const cutoff: number = Date.now() - windowMs
    const cols: string = DBHelper.ITEM_COLUMNS.join(', ')
    // Merge real PDF progress (including older and synced records) and local
    // visits by article, before applying the limit. A metadata edit is not a read.
    const prefix = DBHelper.ARTICLE_VISIT_PREFIX
    const sql: string = `SELECT ${cols} FROM local_articles JOIN (` +
      'SELECT articleId, MAX(lastReadTime) AS readAt FROM (' +
      'SELECT articleId, lastReadTime FROM pdf_reading_states UNION ALL ' +
      'SELECT CAST(substr(metadataKey, ?) AS INTEGER), CAST(metadataValue AS INTEGER) ' +
      'FROM citeora_app_metadata WHERE metadataKey GLOB ?) ' +
      'WHERE lastReadTime > ? GROUP BY articleId) recent ON recent.articleId = local_articles.id ' +
      'WHERE deletedAt = 0 ORDER BY recent.readAt DESC, id DESC ' +
      `LIMIT ${Math.max(1, Math.min(500, Math.floor(limit)))}`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql, [prefix.length + 1, prefix + '*', cutoff])
    try {
      const results: Array<LiteratureItem> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readLiteratureItemFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // ---------- AI chats ----------

  static async aiSourceId(articleId: number): Promise<string> {
    if (!DBHelper.store) throw new Error('文献库尚未就绪')
    const attachment = await DBHelper.queryPrimaryAttachment(articleId)
    if (attachment) return 'pdf:' + attachment.id
    const article = await DBHelper.queryActiveLiteratureItemById(articleId)
    if (!article) throw new Error('文献已不存在')
    return 'item:' + Sha256Compat.hashSmallStringSync(JSON.stringify([article.dateAdded,
      article.filePath, article.title, article.summary]))
  }

  /** The caller can bind automatic restoration to one PDF version. */
  static async queryLatestAiChatByArticle(articleId: number, sourceId?: string): Promise<AiChat | null> {
    if (!DBHelper.store) return null
    const chats = await DBHelper.articleChatPage(articleId, 0, sourceId)
    return chats.length > 0 ? chats[0] : null
  }

  static async insertAiChat(articleId: number, title: string, model: string, sourceId?: string): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const now: number = Date.now()
    const valueBucket: relationalStore.ValuesBucket = {
      'articleId': articleId,
      'title': title,
      'model': model,
      'sourceId': sourceId ?? await DBHelper.aiSourceId(articleId),
      'createdAt': now,
      'updatedAt': now
    }
    return await DBHelper.safeInsertNoConflict('ai_chats', valueBucket)
  }

  static async appendAiMessage(chatId: number, role: string, kind: string, content: string,
    promptTokens: number = 0, completionTokens: number = 0, question?: string): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const now: number = Date.now()
    const valueBucket: relationalStore.ValuesBucket = {
      'chatId': chatId,
      'role': role,
      'kind': kind,
      'content': content,
      'promptTokens': promptTokens,
      'completionTokens': completionTokens,
      'createdAt': now
    }
    return DBHelper.runTransaction<number>(async (): Promise<number> => {
      // The history may have been cleared while generation was in flight.
      const chatPred = new relationalStore.RdbPredicates('ai_chats')
      chatPred.equalTo('id', chatId)
      if (await DBHelper.updateUnlocked({ 'updatedAt': now }, chatPred) !== 1) throw new Error('会话已删除')
      // Keep the question and its response together even if the reader closes
      // during the write, or SQLite rejects the second insert.
      if (question !== undefined) {
        const prompt: relationalStore.ValuesBucket = {
          'chatId': chatId, 'role': 'user', 'kind': 'followup', 'content': question,
          'promptTokens': 0, 'completionTokens': 0, 'createdAt': now
        }
        if (await DBHelper.insertUnlocked('ai_messages', prompt, false) <= 0) throw new Error('追问未保存')
      }
      const id = await DBHelper.insertUnlocked('ai_messages', valueBucket, false)
      if (id <= 0) throw new Error('会话未保存')
      return id
    })
  }

  /** All messages of a chat in chronological order. */
  /** Legacy AI notes have no closing delimiter. Only remove a generated
   * body if a saved summary for this exact article identifies its end. */
  static async previousAiSummaries(articleId: number): Promise<string[]> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT m.content FROM ai_messages m JOIN ai_chats c ON c.id=m.chatId WHERE c.articleId=? " +
      "AND m.role='assistant' AND m.kind='summary' AND m.content<>'' ORDER BY length(m.content) DESC", [articleId])
    const summaries: string[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) summaries.push(DBHelper.safeGetString(rows, 'content'))
    } finally {
      DBHelper.safeClose(rows)
    }
    return summaries
  }

  static async queryAiMessages(chatId: number): Promise<Array<AiMessage>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('ai_messages')
    predicates.equalTo('chatId', chatId).orderByAsc('id')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'chatId', 'role', 'kind', 'content', 'promptTokens', 'completionTokens', 'createdAt'])
    try {
      const results: Array<AiMessage> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const msg: AiMessage = new AiMessage()
        msg.id = DBHelper.safeGetLong(resultSet, 'id')
        msg.chatId = DBHelper.safeGetLong(resultSet, 'chatId')
        msg.role = DBHelper.safeGetString(resultSet, 'role')
        msg.kind = DBHelper.safeGetString(resultSet, 'kind')
        msg.content = DBHelper.safeGetString(resultSet, 'content')
        msg.promptTokens = DBHelper.safeGetLong(resultSet, 'promptTokens')
        msg.completionTokens = DBHelper.safeGetLong(resultSet, 'completionTokens')
        msg.createdAt = DBHelper.safeGetLong(resultSet, 'createdAt')
        results.push(msg)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async articleChatPage(articleId: number, offset: number, sourceId?: string): Promise<AiChat[]> {
    const resultSet = await DBHelper.safeQuerySql(
      'SELECT c.id,c.articleId,c.title,c.model,c.sourceId,c.createdAt,c.updatedAt FROM ai_chats c ' +
      'WHERE c.articleId=? AND EXISTS(SELECT 1 FROM ai_messages m WHERE m.chatId=c.id) ' +
      (sourceId !== undefined ? 'AND c.sourceId=? ' : '') +
      'ORDER BY c.updatedAt DESC,c.id DESC LIMIT 51 OFFSET ?',
      sourceId !== undefined ? [articleId, sourceId, offset] : [articleId, offset])
    const chats: AiChat[] = []
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const chat = new AiChat()
        chat.id = DBHelper.safeGetLong(resultSet, 'id')
        chat.articleId = articleId
        chat.title = DBHelper.safeGetString(resultSet, 'title')
        chat.model = DBHelper.safeGetString(resultSet, 'model')
        chat.sourceId = DBHelper.safeGetString(resultSet, 'sourceId')
        chat.createdAt = DBHelper.safeGetLong(resultSet, 'createdAt')
        chat.updatedAt = DBHelper.safeGetLong(resultSet, 'updatedAt')
        chats.push(chat)
      }
    } finally {
      DBHelper.safeClose(resultSet)
    }
    return chats
  }

  /** Recent chats across all articles, newest activity first. */
  static async queryAiChats(limit: number = 50): Promise<Array<AiChat>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('ai_chats')
    predicates.orderByDesc('updatedAt').limitAs(limit > 0 ? limit : 50)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'articleId', 'title', 'model', 'sourceId', 'createdAt', 'updatedAt'])
    try {
      const results: Array<AiChat> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const chat: AiChat = new AiChat()
        chat.id = DBHelper.safeGetLong(resultSet, 'id')
        chat.articleId = DBHelper.safeGetLong(resultSet, 'articleId')
        chat.title = DBHelper.safeGetString(resultSet, 'title')
        chat.model = DBHelper.safeGetString(resultSet, 'model')
        chat.sourceId = DBHelper.safeGetString(resultSet, 'sourceId')
        chat.createdAt = DBHelper.safeGetLong(resultSet, 'createdAt')
        chat.updatedAt = DBHelper.safeGetLong(resultSet, 'updatedAt')
        results.push(chat)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Message count per chat id, for history list badges. */
  static async queryAiMessageCounts(): Promise<Map<number, number>> {
    const counts: Map<number, number> = new Map<number, number>()
    if (!DBHelper.store) return counts
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT chatId, COUNT(*) AS cnt FROM ai_messages WHERE kind IS NOT 'plan' GROUP BY chatId")
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        counts.set(DBHelper.safeGetLong(resultSet, 'chatId'), DBHelper.safeGetLong(resultSet, 'cnt'))
      }
      return counts
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async deleteAiChat(id: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      await DBHelper.executeSqlUnlocked('DELETE FROM ai_messages WHERE chatId=?', [id])
      await DBHelper.executeSqlUnlocked('DELETE FROM ai_chats WHERE id=?', [id])
    })
  }

  static async clearAiChats(): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      await DBHelper.executeSqlUnlocked('DELETE FROM ai_messages')
      await DBHelper.executeSqlUnlocked('DELETE FROM ai_chats')
    })
  }

  // ---------- websites ----------

  static async ensureBuiltinWebsites(): Promise<void> {
    if (!DBHelper.store) return
    // Remove legacy IEEE Xplore builtin website if present
    const delPredicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('websites')
    delPredicates.equalTo('isBuiltin', 1)
    await DBHelper.safeDelete(delPredicates)
    // No builtin websites — left empty intentionally
  }

  // ---- FTS5 full-text search ----

  private static async ftsTableExists(): Promise<boolean> {
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'local_articles_fts' LIMIT 1")
    try {
      return DBHelper.safeGoToNextRow(resultSet)
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /**
   * Initialize FTS5 virtual table, triggers, and populate if empty.
   * FTS5 may not be available in all SQLite builds; failures are caught
   * and logged so the app continues to work with LIKE-based search.
   */
  static async initFtsSearch(rebuild: boolean = false): Promise<boolean> {
    DBHelper.ftsAvailable = false
    if (!DBHelper.store) return false
    try {
      const tableExisted: boolean = await DBHelper.ftsTableExists()
      const refreshSchema: boolean = rebuild || !tableExisted
      // If the index vanished despite a current version marker, record that
      // it is incomplete before CREATE. A crash must force the next rebuild.
      const recovering: boolean = !tableExisted && !rebuild
      if (recovering) await DBHelper.writeMetadataVersion(CITEORA_FTS_MAINTENANCE_KEY, 0)
      await DBHelper.safeExecuteSql(SQL_CREATE_FTS_TABLE)
      // A version change (or a missing/recreated table) is the only time old
      // trigger definitions are replaced. Normal launches only verify them via
      // CREATE IF NOT EXISTS and therefore avoid unnecessary schema writes.
      if (refreshSchema) {
        await DBHelper.safeExecuteSql('DROP TRIGGER IF EXISTS local_articles_ai')
        await DBHelper.safeExecuteSql('DROP TRIGGER IF EXISTS local_articles_ad')
        await DBHelper.safeExecuteSql('DROP TRIGGER IF EXISTS local_articles_au')
      }
      // Create sync triggers
      await DBHelper.safeExecuteSql(SQL_FTS_INSERT_TRIGGER)
      await DBHelper.safeExecuteSql(SQL_FTS_DELETE_TRIGGER)
      await DBHelper.safeExecuteSql(SQL_FTS_UPDATE_TRIGGER)
      if (refreshSchema) {
        const rebuilt: boolean = await DBHelper.rebuildFtsIndex()
        if (!rebuilt) return false
        if (recovering) await DBHelper.writeMetadataVersion(CITEORA_FTS_MAINTENANCE_KEY, FTS_MAINTENANCE_VERSION)
      }
      DBHelper.ftsAvailable = true
      return true
    } catch (e) {
      // FTS5 may not be available in all SQLite builds; fall back to LIKE search.
      hilog.warn(DOMAIN, TAG, `FTS initialization unavailable: ${(e as Error).message}`)
      return false
    }
  }

  /**
   * Rebuild the FTS5 index from scratch.
   */
  static async rebuildFtsIndex(): Promise<boolean> {
    if (!DBHelper.store) return false
    try {
      await DBHelper.safeExecuteSql("INSERT INTO local_articles_fts(local_articles_fts) VALUES('rebuild')")
      return true
    } catch (e) {
      // Keep the application usable through LIKE search, but never hide index
      // corruption or an unavailable FTS implementation from diagnostics.
      hilog.warn(DOMAIN, TAG, `FTS index rebuild failed; using LIKE fallback: ${(e as Error).message}`)
      return false
    }
  }

  /**
   * Search literature items using FTS5 full-text search.
   * Falls back to LIKE search if FTS5 is unavailable.
   * An empty query returns an empty result instead of the full library.
   */
  static async ftsSearchLiteratureItems(query: string): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    if (query.trim().length === 0) {
      return []
    }
    const sanitized: string = query.trim().replace(/['"]/g, '').replace(/[+*()-]/g, ' ')
    const ftsQuery: string = sanitized.split(/\s+/).filter((s: string): boolean => s.length > 0)
      .map((s: string): string => s + '*').join(' ')
    if (ftsQuery.length === 0) {
      return DBHelper.searchLiteratureItems(query)
    }
    if (!DBHelper.ftsAvailable) {
      return DBHelper.searchLiteratureItems(query)
    }
    try {
      const cols: string = DBHelper.ITEM_COLUMNS.map((c: string): string => 'la.' + c).join(', ')
      const sql: string = `SELECT ${cols} FROM local_articles la INNER JOIN local_articles_fts fts ON la.id = fts.rowid WHERE la.deletedAt = 0 AND local_articles_fts MATCH ? ORDER BY rank LIMIT 500`
      const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql, [ftsQuery])
      try {
        const results: Array<LiteratureItem> = []
        while (DBHelper.safeGoToNextRow(resultSet)) {
          results.push(DBHelper.readLiteratureItemFromRow(resultSet))
        }
        if (results.length > 0) {
          return results
        }
        return DBHelper.searchLiteratureItems(query)
      } finally {
        DBHelper.safeClose(resultSet)
      }
    } catch (e) {
      return DBHelper.searchLiteratureItems(query)
    }
  }

  /**
   * Search trashed literature items using FTS5 with fallback.
   * An empty query returns an empty result instead of the whole trash.
   */
  static async ftsSearchTrashedLiteratureItems(query: string): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    if (query.trim().length === 0) {
      return []
    }
    const sanitized: string = query.trim().replace(/['"]/g, '').replace(/[+*()-]/g, ' ')
    const ftsQuery: string = sanitized.split(/\s+/).filter((s: string): boolean => s.length > 0)
      .map((s: string): string => s + '*').join(' ')
    if (ftsQuery.length === 0) {
      return DBHelper.searchTrashedLiteratureItems(query)
    }
    if (!DBHelper.ftsAvailable) {
      return DBHelper.searchTrashedLiteratureItems(query)
    }
    try {
      const cols: string = DBHelper.ITEM_COLUMNS.map((c: string): string => 'la.' + c).join(', ')
      const sql: string = `SELECT ${cols} FROM local_articles la INNER JOIN local_articles_fts fts ON la.id = fts.rowid WHERE la.deletedAt > 0 AND local_articles_fts MATCH ? ORDER BY rank LIMIT 500`
      const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql, [ftsQuery])
      try {
        const results: Array<LiteratureItem> = []
        while (DBHelper.safeGoToNextRow(resultSet)) {
          results.push(DBHelper.readLiteratureItemFromRow(resultSet))
        }
        if (results.length > 0) {
          return results
        }
        return DBHelper.searchTrashedLiteratureItems(query)
      } finally {
        DBHelper.safeClose(resultSet)
      }
    } catch (e) {
      return DBHelper.searchTrashedLiteratureItems(query)
    }
  }

  static async queryAllWebsites(): Promise<Website[]> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('websites')
    predicates.orderByAsc('sortOrder')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates)
    try {
      const result: Website[] = []
      if (resultSet.rowCount > 0) {
        DBHelper.safeGoToFirstRow(resultSet)
        do {
          const site: Website = new Website()
          site.id = DBHelper.safeGetLong(resultSet, 'id')
          site.name = DBHelper.safeGetString(resultSet, 'name')
          site.url = DBHelper.safeGetString(resultSet, 'url')
          site.iconUrl = DBHelper.safeGetString(resultSet, 'iconUrl')
          site.sortOrder = DBHelper.safeGetLong(resultSet, 'sortOrder')
          site.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
          site.isBuiltin = DBHelper.safeGetLong(resultSet, 'isBuiltin') === 1
          result.push(site)
        } while (DBHelper.safeGoToNextRow(resultSet))
      }
      return result
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async insertWebsite(site: Website): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const valueBucket: relationalStore.ValuesBucket = {
      'name': site.name,
      'url': site.url,
      'iconUrl': site.iconUrl,
      'sortOrder': site.sortOrder,
      'dateAdded': Date.now(),
      'isBuiltin': site.isBuiltin ? 1 : 0,
      'dateModified': Date.now()
    }
    const newId: number = await DBHelper.safeInsertNoConflict('websites', valueBucket)
    const version: number = AppStorage.get<number>('websiteDataVersion') ?? 0
    AppStorage.setOrCreate<number>('websiteDataVersion', version + 1)
    const syncVersion: number = AppStorage.get<number>('cloudSyncDataVersion') ?? 0
    AppStorage.setOrCreate<number>('cloudSyncDataVersion', syncVersion + 1)
    return newId
  }

  /** Apply the final import step atomically. Only unlocked writes may be
   * used inside runTransaction, which already owns the write queue. */
  static async commitArchiveSubscriptions(feeds: Array<RssFeed>, sites: Array<Website>,
    states: Array<ArchiveReadState>, noteRevisions: Map<number, ArchiveNoteRevision[]> = new Map<number, ArchiveNoteRevision[]>(),
    feedRevisions: ArchiveFeedRevision[] = [], remoteDeletes: Map<string, string> = new Map<string, string>(),
    revivedEvents: Map<number, number> = new Map<number, number>(),
    noteUpdates: Map<number, ArchiveNoteUpdate> = new Map<number, ArchiveNoteUpdate>(),
    noteBaselines: Map<number, string> = new Map<number, string>(),
    matchedPrimaries: Map<Attachment, string> = new Map<Attachment, string>(),
    archiveLinks: Map<number, string> = new Map<number, string>(),
    archiveReplays: Map<string, string> = new Map<string, string>(),
    origins: Map<number, string> = new Map<number, string>(),
    aliases: Map<number, string[]> = new Map<number, string[]>(),
    organization?: CloudOrganization, pdfBaselines?: Map<string, string>, preserveLocal: boolean = false,
    restoreDigest: string = ''): Promise<void> {
    const incoming: RssIncomingReads = { lastPending: -1, previouslyRead: new Set<number>() }
    const protectUnreads = (): void => {
      if (!DBHelper.rssReadBoundaries.size) return
      DBHelper.rssReadBoundaries.forEach((scope: RssReadBoundary): void => {
        if (incoming.lastPending >= 0 && (scope.lastPending < 0 || scope.lastPending > incoming.lastPending)) {
          scope.lastPending = incoming.lastPending
        }
        incoming.previouslyRead.forEach((id: number): void => { scope.previouslyRead.add(id) })
      })
    }
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      // Clear the retry markers only if every deferred change also commits.
      if (restoreDigest) await DBHelper.clearBackupRestoreUnlocked(restoreDigest)
      // A concurrent reader may have restored this version while the ZIP was
      // unpacking. Never publish a stale history row after the switch.
      if (pdfBaselines) {
        for (const key of pdfBaselines.keys()) {
          if (await DBHelper.archiveHint(key) !== pdfBaselines.get(key)) {
            throw new Error('PDF 历史版本已变化，请重新同步')
          }
          const parts: string[] = key.split(':')
          if (parts.length === 3) {
            const file: Attachment | null = await DBHelper.queryAttachmentById(parts[2])
            if (!file || file.itemId !== Number(parts[1]) || file.isPrimary) {
              throw new Error('PDF 附件已变化，请重新同步')
            }
          }
        }
      }
      if (organization) await DBHelper.applyOrganizationUnlocked(organization)
      // A separate RDB reader sees only committed bindings. Keep reservations
      // private to this transaction until origins, aliases and receipts commit.
      const reserved: Map<string, number> = new Map<string, number>()
      const resolveOrigin = async (key: string): Promise<number> => {
        return reserved.get(key) ?? await DBHelper.itemBySyncOrigin(key)
      }
      for (const id of origins.keys()) {
        const origin: string = origins.get(id) ?? ''
        if (!DBHelper.validItemOrigin(origin)) continue
        // Independent first exports can assign different keys to the same
        // work. Adopt the peer's key for replies and retain the old binding
        // for delayed archives. Never transfer an origin to another row.
        const bound: number = await resolveOrigin(origin)
        if (bound > 0) continue
        const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(id, true)
        if (!item || (item.doi ?? '').trim()) continue
        const previous: string = await DBHelper.itemSyncOrigin(id)
        if (DBHelper.validItemOrigin(previous)) {
          await DBHelper.executeSqlUnlocked(
            'INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
            ['archiveOrigin:' + previous, id.toString()])
        }
        await DBHelper.executeSqlUnlocked('INSERT OR REPLACE INTO item_sync_keys(itemId,syncKey) ' +
          "SELECT id,? FROM local_articles WHERE id=? AND trim(coalesce(doi,''))=''", [origin, id])
        reserved.set(origin, id)
      }
      // Bind historical peer IDs only after every primary is reserved.
      for (const id of aliases.keys()) {
        const primary: string = origins.get(id) ?? ''
        if (!primary || await resolveOrigin(primary) !== id) continue
        const keys: string[] = aliases.get(id) ?? []
        for (const key of keys) {
          if (!DBHelper.validItemOrigin(key) || await resolveOrigin(key)) continue
          await DBHelper.executeSqlUnlocked(
            'INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
            ['archiveOrigin:' + key, id.toString()])
          reserved.set(key, id)
        }
      }
      // Process owners before their proofs regardless of archive order.
      const registeredOwners: Map<string, string> = new Map<string, string>()
      for (const key of archiveReplays.keys()) {
        if (!key.startsWith('artifactOwner:')) continue
        const owner: string = archiveReplays.get(key) ?? ''
        if (!DBHelper.validItemOrigin(owner) || await resolveOrigin(owner) <= 0) continue
        const registered: string = await DBHelper.archiveHint(key)
        if (!registered) {
          await DBHelper.executeSqlUnlocked(
            'INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)', [key, owner])
        }
        registeredOwners.set(key, registered || owner)
      }
      for (const key of Array.from(archiveReplays.keys())) {
        const value: string = archiveReplays.get(key) ?? ''
        if (key.startsWith('artifactOwner:')) continue
        if (key.startsWith('unlinkedPdf:')) {
          const owner = Number(key.split(':')[1])
          if (!await DBHelper.queryActiveLiteratureItemById(owner)) throw new Error('待关联文献已变化，请重新恢复')
          // A replay must not resurrect a record the user already associated.
          if (!await DBHelper.archiveHint('bound:' + key)) {
            await DBHelper.executeSqlUnlocked(
              'INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)', [key, value])
          }
          continue
        }
        if (key.startsWith('pdfVersion:') && value === '') {
          await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', [key])
          continue
        }
        if (key.startsWith('artifactInitial:')) {
          // A relay may confirm the original citation, never redefine it.
          const owner: string = key.substring('artifactInitial:'.length)
          if (DBHelper.validItemOrigin(owner) && archiveReplays.get('artifactOwner:' + value) === owner &&
            await resolveOrigin(owner) > 0) {
            await DBHelper.executeSqlUnlocked(
              'INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)', [key, value])
          }
          continue
        }
        if (key.startsWith('artifactFirst:')) {
          const owner: string = archiveReplays.get('artifactOwner:' + key.substring('artifactFirst:'.length)) ?? ''
          const registered: string = registeredOwners.get('artifactOwner:' + key.substring('artifactFirst:'.length)) ?? ''
          const id: number = owner ? await resolveOrigin(owner) : 0
          if (id > 0 && registered && (registered === owner || await resolveOrigin(registered) === id)) {
            // A dispute beats an inference, but only a verified first
            // publication can resolve that dispute. Never downgrade proof.
            const existing: string = await DBHelper.archiveHint(key)
            if (!existing || (existing === 'unverified' && value !== 'unverified') ||
              (value === 'blocked' && !existing.startsWith('verified:')) ||
              (value === 'contested' && (/^[a-f0-9]{64}$/.test(existing) || existing.startsWith('earlier:'))) ||
              (value === 'earlier:' + existing && /^[a-f0-9]{64}$/.test(existing)) ||
              (value.startsWith('verified:') && !existing.startsWith('verified:'))) {
              await DBHelper.executeSqlUnlocked(
                'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)', [key, value])
            }
          }
          continue
        }
        if (key.startsWith('legacyCopy:')) {
          // Keep the latest revision for forward comparisons. Index only
          // the digest of each retired marker so an arbitrarily old replay
          // can be recognized without loading the complete history.
          const previous: string = await DBHelper.archiveHint(key)
          if (previous !== value && previous.split('\n').length === 3) {
            const id: string = key.substring('legacyCopy:'.length)
            await DBHelper.executeSqlUnlocked(
              "INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,'1')",
              ['legacySeen:' + id + ':' + Sha256Compat.hashSmallStringSync(previous)])
          }
        }
        await DBHelper.executeSqlUnlocked(
          'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
          [key, value])
      }
      for (const id of Array.from(archiveLinks.keys())) {
        const key: string = 'archiveLink:' + id.toString()
        const value: string = archiveLinks.get(id) ?? ''
        if (value) {
          // A replay of an old publisher URL must not turn a positively
          // matched current DOI + URL into a disputed link.
          const protectedLink: string = value.startsWith('claimed:') ? value.substring(8) : value
          await DBHelper.executeSqlUnlocked(
            'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) SELECT ?,? ' +
            'WHERE NOT EXISTS (SELECT 1 FROM citeora_app_metadata WHERE metadataKey=? AND metadataValue=?)',
            [key, value, key, 'confirmed:' + protectedLink])
        } else {
          await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', [key])
        }
      }
      const seen: Set<string> = new Set<string>()
      for (const row of Array.from(matchedPrimaries.keys())) {
        if (seen.has(row.id)) continue
        await DBHelper.updateVerifiedDigestUnlocked(row, matchedPrimaries.get(row) ?? '', '')
        seen.add(row.id)
      }
      // Validate every sibling in the projected item, including insertions
      // and removals unrelated to the particular note being promoted.
      const projected: number[] = Array.from(noteBaselines.keys())
      for (let i: number = 0; i < projected.length; i++) {
        const id: number = projected[i]
        if (DBHelper.noteSetDigest(await DBHelper.queryNotesByArticleId(id)) !== noteBaselines.get(id)) {
          throw new Error('Note changed during import')
        }
      }
      if (remoteDeletes.size > 0) await DBHelper.rememberRemoteDeletesUnlocked(remoteDeletes)
      // Retire only the events that preceded this restore. Their snapshots
      // were superseded by the archive. Keep later edits and file transfers.
      const revived: number[] = Array.from(revivedEvents.keys())
      for (let i: number = 0; i < revived.length; i++) {
        await DBHelper.executeSqlUnlocked(
          "UPDATE cloud_sync_events SET status='completed' WHERE itemId=? AND id<=? AND status='pending' " +
          "AND COALESCE(attachmentId,'')=''", [revived[i], revivedEvents.get(revived[i]) ?? 0])
      }
      if (noteUpdates.size > 0) await DBHelper.advanceNoteClocksUnlocked(noteUpdates)
      const noteOwners: number[] = Array.from(noteRevisions.keys())
      for (let i: number = 0; i < noteOwners.length; i++) {
        await DBHelper.applyNoteRevisionsUnlocked(noteOwners[i], noteRevisions.get(noteOwners[i]) ?? [])
      }
      const resets: Map<string, number> = new Map<string, number>()
      const localRegistrations: Map<string, number> = new Map<string, number>()
      const incomingRegistrations: Map<string, number> = new Map<string, number>()
      // A local add/fill restore must not replay cloud settings, read events or
      // removals over existing subscriptions. New feeds can bring their read state.
      const retained = new Set<string>()
      if (preserveLocal && (feeds.length || states.length)) {
        for (const local of await DBHelper.queryAllFeeds()) retained.add(local.url)
      }
      const resetValidators = new Set<string>()
      const blocked: Set<string> = feeds.length > 0 || states.length > 0 || feedRevisions.length > 0 ?
        await DBHelper.mergeFeedRevisionsUnlocked(feedRevisions, resets, localRegistrations, incomingRegistrations,
          resetValidators) :
        new Set<string>()
      // A separate reader will not see newly inserted subscriptions until
      // commit. Track their destination IDs here so read events stay atomic.
      const byUrl = new Map<string, RssFeed[]>()
      if (feeds.length || states.length) {
        for (const local of await DBHelper.queryAllFeeds()) {
          // The old subscription's validators may still be visible through
          // this connection. Never write them back over a reset in this batch.
          if (resetValidators.has(local.url)) {
            local.etag = ''
            local.lastModified = ''
            local.lastSyncTime = 0
            local.notModifiedStreak = 0
            local.settingsAt = 0
          }
          const copies: RssFeed[] = byUrl.get(local.url) ?? []
          copies.push(local)
          byUrl.set(local.url, copies)
        }
      }
      for (const feed of feeds) {
        if (blocked.has(feed.url) || retained.has(feed.url)) continue
        const copies: RssFeed[] = byUrl.get(feed.url) ?? []
        await DBHelper.upsertFeedForSyncUnlocked(feed, copies, localRegistrations.get(feed.url) ?? 0,
          incomingRegistrations.get(feed.url) ?? 0)
        byUrl.set(feed.url, copies)
      }
      for (let i: number = 0; i < sites.length; i++) {
        await DBHelper.upsertWebsiteForSyncUnlocked(sites[i], preserveLocal)
      }
      if (states.length === 0) return
      // Read events target the URL. Old libraries can have several
      // physical copies, each with its own cached and pending articles.
      for (const change of states) {
        if (blocked.has(change.feedUrl) || retained.has(change.feedUrl)) continue
        const copies: RssFeed[] = byUrl.get(change.feedUrl) ?? []
        for (const copy of copies) {
          if (copy.id > 0) {
            await DBHelper.applyFeedReadsUnlocked(copy.id, change, resets.get(change.feedUrl) ?? 0, false, incoming)
          }
        }
      }
    }, async (): Promise<void> => {
      if (DBHelper.unconfirmedStore) protectUnreads()
    }, protectUnreads)
  }

  // An incoming bare GUID cannot identify a scoped paper, even if the
  // sender has reused one of its aliases. A valid DOI companion is still
  // processed independently and can carry a newer choice in either direction.
  private static async blocksBareRssGuidUnlocked(feedId: number, key: string): Promise<boolean> {
    // For an RDF rotation keep the new GUID pending only if it does
    // not already name a different article.
    const owners: string =
      "SELECT 1 FROM rss_articles WHERE feedId=? AND guid=? AND (trim(link)<>'' OR trim(doi)<>'' OR readDoiKey<>'') UNION ALL " +
      "SELECT 1 FROM rss_rdf_keys WHERE feedId=? AND articleKey=? AND (link<>'' OR doi<>'' OR readDoiKey<>'') UNION ALL " +
      'SELECT 1 FROM rss_guid_aliases WHERE feedId=? AND articleKey=? UNION ALL '
    const args: Array<string | number> = [feedId, key, feedId, key, feedId, key]
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      owners + 'SELECT 1 FROM rss_seen_articles h WHERE h.feedId=? AND h.identityKey=? UNION ALL ' +
      "SELECT 1 FROM rss_seen_articles v WHERE v.feedId=? AND v.identityKey IN (" +
      "SELECT char(31)||'rdfprivate:verified:'||id FROM rss_articles WHERE feedId=? AND guid=? UNION ALL " +
      "SELECT char(31)||'rdfprivate:verified:'||articleId FROM rss_guid_aliases WHERE feedId=? AND articleKey=? UNION ALL " +
      "SELECT char(31)||'rdfprivate:verified:'||articleId FROM rss_rdf_keys WHERE feedId=? AND articleKey=?) LIMIT 1",
      [...args, feedId, DBHelper.RSS_HELD_GUID + key, feedId, feedId, key, feedId, key, feedId, key])
    try {
      return DBHelper.safeGoToNextRow(rows)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  // A title, author or date correction changes the fingerprint. Accept a
  // different fingerprint only if the peer supplies a matching GUID digest
  // for this exact DOI and there is a single local owner. Never guess from
  // a DOI or from two edits with the same timestamp.
  private static async revisedRssReadKeysUnlocked(feedId: number, proofs: Set<string>): Promise<Map<string, string>> {
    const revisions: Map<string, string> = new Map<string, string>()
    if (proofs.size === 0) return revisions
    // Use the canonical export expression for all spellings, including
    // DOI evidence attached to a read before the feed acquired a DOI.
    const incoming: Map<string, string[]> = new Map<string, string[]>()
    proofs.forEach((value: string): void => {
      const proof: string = value.substring(DBHelper.RSS_PROOF_KEY.length)
      const address: string = proof.substring(0, 64) + proof.substring(proof.indexOf(':', 65))
      const keys: string[] = incoming.get(address) ?? []
      keys.push(DBHelper.RSS_DOI_KEY + proof.substring(65))
      incoming.set(address, keys)
    })
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'WITH live AS (SELECT id,guid,' + rssLiveDoiKeySql('a.') + ' AS localKey FROM rss_articles a ' +
      "WHERE feedId=? AND (trim(doi)<>'' OR readDoiKey<>'')) SELECT guid,localKey FROM live UNION ALL " +
      'SELECT x.articleKey,a.localKey FROM rss_guid_aliases x JOIN live a ON a.id=x.articleId WHERE x.feedId=? ' +
      'UNION ALL SELECT k.articleKey,' + SQL_RETIRED_DOI_KEY + ' FROM rss_rdf_keys k WHERE k.feedId=? ' +
      "AND (k.doi<>'' OR k.readDoiKey<>'') AND substr(k.articleKey,1,1)<>char(31) " +
      'AND NOT EXISTS (SELECT 1 FROM rss_articles a WHERE a.id=k.articleId)', [feedId, feedId, feedId])
    const exact: Set<string> = new Set<string>()
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const local: string = DBHelper.safeGetString(rows, 'localKey')
        if (!local) continue
        exact.add(local)
        const guid: string = DBHelper.safeGetString(rows, 'guid')
        if (!guid) continue
        const address: string = Sha256Compat.hashSmallStringSync('\u001fguid:' + guid) +
          local.substring(local.indexOf(':', DBHelper.RSS_DOI_KEY.length))
        const matches: string[] | undefined = incoming.get(address)
        if (!matches) continue
        for (const key of matches) {
          const prior: string | undefined = revisions.get(key)
          revisions.set(key, prior === undefined || prior === local ? local : '')
        }
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    exact.forEach((key: string): void => { revisions.delete(key) })
    return revisions
  }

  private static async applyFeedReadsUnlocked(id: number, change: ArchiveReadState, resetAt: number,
    localRecovery: boolean = false, incoming?: RssIncomingReads): Promise<void> {
    let pending: boolean = false
    const keys: Array<string> = change.addedKeys.concat(change.removedKeys)
    const firstProof: Map<string, string> = new Map<string, string>()
    const proofs: Set<string> = new Set<string>()
    const aliases: Set<string> = new Set<string>()
    const rawGuids: Set<string> = new Set<string>()
    const paired: Set<string> = new Set<string>()
    const native: Map<string, string> = new Map<string, string>()
    if (!localRecovery && change.guidEvidence !== undefined) {
      if (!Array.isArray(change.guidEvidence)) throw new Error('Invalid RSS GUID evidence')
      for (const pair of change.guidEvidence) {
        if (typeof pair !== 'string' || !/^[0-9a-f]{64}:[0-9a-f]{64}$/.test(pair)) {
          throw new Error('Invalid RSS GUID evidence')
        }
        const guid: string = pair.substring(0, 64)
        const digest: string = pair.substring(65)
        const prior: string | undefined = native.get(guid)
        native.set(guid, prior === undefined || prior === digest ? digest : '')
      }
    }
    const scopeDigest: string = Sha256Compat.hashSmallStringSync('\u001fguid:')
    const normalizedCopies: Set<string> = new Set<string>()
    const scopedGuids: Map<string, string> = new Map<string, string>()
    for (let j: number = 0; j < keys.length; j++) {
      const read: boolean = j < change.addedKeys.length
      const stamp: number = (read ? change.addedAt?.[j] : change.removedAt?.[j - change.addedKeys.length]) ?? 0
      const clock: string = (read ? '1:' : '0:') + stamp + ':'
      if (!keys[j].startsWith('\u001f')) {
        rawGuids.add(clock + Sha256Compat.hashSmallStringSync('\u001fguid:' + keys[j]))
      } else if (keys[j].startsWith(DBHelper.RSS_GUID_KEY) && native.size > 0) {
        const web: string | undefined = native.get(Sha256Compat.hashSmallStringSync('\u001fguid-web:' + keys[j]))
        const tail: string = keys[j].substring(DBHelper.RSS_GUID_KEY.length)
        if (web && /^[0-9a-f]{64}:[^\u001f]+$/.test(tail) && web !== tail.substring(0, 64)) {
          normalizedCopies.add(clock + DBHelper.RSS_GUID_KEY + web + tail.substring(64))
        }
      } else if (keys[j].startsWith(DBHelper.RSS_DOI_KEY) &&
        /^-?\d+:10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(keys[j].substring(DBHelper.RSS_DOI_KEY.length))) {
        aliases.add(clock + keys[j])
      }
    }
    // Process companion evidence before the actual read, regardless of
    // archive ordering. It never advances an article's choice on its own.
    for (let j: number = 0; j < keys.length; j++) {
      if (!keys[j].startsWith(DBHelper.RSS_PROOF_KEY)) continue
      const proof: string = keys[j].substring(DBHelper.RSS_PROOF_KEY.length)
      const stamp: number = (j < change.addedKeys.length ? change.addedAt?.[j] :
        change.removedAt?.[j - change.addedKeys.length]) ?? 0
      if (DBHelper.validRssClock(stamp) && (resetAt === 0 || stamp > resetAt) &&
        /^[0-9a-f]{64}:-?\d+:10\.\d{4,9}\/[^\s?#@\u001f]+$/.test(proof)) {
        await DBHelper.markRssArticleSeenUnlocked(id, keys[j])
        // Old archives did not distinguish GUID digests from link
        // digests. Two different witnesses for one DOI may include an
        // earlier GUID. Restrict its relay, never infer a missing DOI.
        const alias: string = DBHelper.RSS_DOI_KEY + proof.substring(65)
        const clock: string = (j < change.addedKeys.length ? '1:' : '0:') + stamp + ':'
        if (aliases.has(clock + alias)) {
          proofs.add(keys[j])
          const digest: string = proof.substring(0, 64)
          if (rawGuids.has(clock + digest) || digest === scopeDigest) {
            paired.add(clock + alias)
            const prior: string | undefined = scopedGuids.get(clock + digest)
            scopedGuids.set(clock + digest, prior === undefined || prior === alias ? alias : '')
          }
        }
        const first: string | undefined = firstProof.get(alias)
        if (first === undefined) firstProof.set(alias, keys[j])
        else if (first && first !== keys[j]) {
          await DBHelper.markRssArticleSeenUnlocked(id, DBHelper.RSS_LEGACY_SCOPE + alias)
          firstProof.set(alias, '')
        }
      }
      keys[j] = ''
    }
    // A bulk read may include another paper with a bare GUID and the
    // same clock. A fully identified DOI cannot belong to that other key.
    const legacyClocks: Set<string> = new Set<string>()
    aliases.forEach((value: string): void => {
      if (!paired.has(value)) legacyClocks.add(value.substring(0, value.indexOf(DBHelper.RSS_DOI_KEY)))
    })
    const revisions: Map<string, string> = localRecovery ? new Map<string, string>() :
      await DBHelper.revisedRssReadKeysUnlocked(id, proofs)
    for (let j: number = 0; j < keys.length; j++) {
      if (!keys[j]) continue
      const read: boolean = j < change.addedKeys.length
      const stamp: number = (read ? change.addedAt?.[j] : change.removedAt?.[j - change.addedKeys.length]) ?? 0
      if (!DBHelper.validRssClock(stamp)) throw new Error('Invalid RSS read timestamp')
      if (resetAt > 0 && stamp <= resetAt) continue
      let legacyBare: boolean = false
      if (!localRecovery && keys[j].startsWith(DBHelper.RSS_GUID_KEY)) {
        // The exact alias already carries both witnesses. Its companion
        // is for legacy peers and must not create another local edit.
        if (normalizedCopies.has((read ? '1:' : '0:') + stamp + ':' + keys[j])) continue
        const web: string | undefined = native.get(Sha256Compat.hashSmallStringSync('\u001fguid-web:' + keys[j]))
        const tail: string = keys[j].substring(DBHelper.RSS_GUID_KEY.length)
        if (!/^[0-9a-f]{64}:[^\u001f]+$/.test(tail)) continue
        if (web) keys[j] = DBHelper.RSS_GUID_KEY + web + tail.substring(64) + '\u001f' + tail.substring(0, 64)
      }
      if (!localRecovery && !keys[j].startsWith('\u001f')) {
        const clock: string = (read ? '1:' : '0:') + stamp + ':'
        const digest: string = Sha256Compat.hashSmallStringSync('\u001fguid:' + keys[j])
        const pairedKey: string | undefined = scopedGuids.get(clock + digest)
        const witness: string | undefined = native.get(digest)
        if (pairedKey !== undefined) {
          // Keep the new RDF GUID queued while its previous generation
          // still owns this DOI. A known raw owner must never take it.
          if (!pairedKey || await DBHelper.queryArticleIdByKey(id, pairedKey, false) <= 0 ||
            await DBHelper.queryArticleIdByKey(id, keys[j], false) > 0) continue
        } else if (witness !== undefined) {
          if (!witness) continue
          const web: string | undefined = native.get(Sha256Compat.hashSmallStringSync('\u001fguid-web:' + keys[j]))
          keys[j] = DBHelper.RSS_GUID_KEY + (web || witness) + ':' + keys[j] + (web ? '\u001f' + witness : '')
        } else if (legacyClocks.has(clock)) {
          // A legacy archive may pair any of several raw GUIDs with its
          // DOI edits. Keep the canonical choices and never assign a raw
          // one by clock alone, even before the first local download.
          continue
        }
        if (witness === undefined && await DBHelper.blocksBareRssGuidUnlocked(id, keys[j])) continue
        legacyBare = pairedKey === undefined && witness === undefined
      }
      const revised: string | undefined = revisions.get(keys[j])
      if (revised) {
        keys[j] = revised
        await DBHelper.markRssArticleSeenUnlocked(id, DBHelper.RSS_LEGACY_SCOPE + revised)
      }
      // Reject stale generations before resolving aliases: resolution
      // may attach DOI evidence to a previously unbound live article.
      const replaceInvalid: number = stamp > resetAt + 1 || (stamp === resetAt + 1 && !read) ? 1 : 0
      keys[j] = await DBHelper.localRssKeyUnlocked(id, keys[j], stamp, read, replaceInvalid)
      if (!keys[j] || (!localRecovery && keys[j].startsWith(DBHelper.RSS_PRIVATE_KEY))) continue
      const articleId: number = await DBHelper.queryArticleIdByKey(id, keys[j], false, read ? undefined : incoming?.previouslyRead)
      if (articleId <= 0) {
        if (keys[j].startsWith(DBHelper.RSS_LINKED_KEY)) await DBHelper.bindLinkedReadUnlocked(id, keys[j])
        keys[j] = await DBHelper.pairRetiredReadUnlocked(id, keys[j], stamp)
      }
      if (articleId > 0 && keys[j].startsWith(DBHelper.RSS_LINKED_KEY)) {
        await DBHelper.markRssArticleSeenUnlocked(id, keys[j])
      }
      // exportReadState maps impossible legacy clocks to resetAt+1.
      // Match that ordering here too, including the unread tie-break.
      if (articleId <= 0) {
        pending = true
        if (legacyBare && !keys[j].startsWith('\u001f')) {
          await DBHelper.markRssArticleSeenUnlocked(id, DBHelper.RSS_LEGACY_GUID + keys[j] +
            '\u001f' + stamp + ':' + (read ? '1' : '0'))
        }
        // Only an unmatched, explicit unread needs a pending boundary.
        // Take it once in this transaction before inserting the first one.
        if (incoming && !read && incoming.lastPending < 0) {
          const rows = await DBHelper.safeQuerySql('SELECT coalesce(max(rowid),0) AS lastId FROM rss_pending_reads')
          try {
            if (!DBHelper.safeGoToNextRow(rows)) throw new Error('Cannot read pending subscription boundary')
            incoming.lastPending = DBHelper.safeGetLong(rows, 'lastId')
          } finally {
            DBHelper.safeClose(rows)
          }
        }
        // Pending rows have a composite primary key. If pairing deleted
        // the highest rowid, SQLite could otherwise reuse a pre-import ID.
        const pendingFloor = incoming?.lastPending ?? -1
        const reserve: boolean = !read && pendingFloor > 0
        const first: string = reserve ? 'max(?,coalesce((SELECT max(rowid) FROM rss_pending_reads),0))+1' : 'NULL'
        const args: Array<string | number> = [id, keys[j], read ? 1 : 0, stamp, id, keys[j], replaceInvalid,
          DBHelper.MAX_RSS_CLOCK, stamp, stamp, read ? 1 : 0]
        if (reserve) args.unshift(pendingFloor)
        await DBHelper.executeSqlUnlocked(
          'INSERT OR REPLACE INTO rss_pending_reads (rowid, feedId, articleKey, isRead, readModifiedAt) ' +
          'SELECT ' + first + ', ?, ?, ?, ? WHERE NOT EXISTS (SELECT 1 FROM rss_pending_reads WHERE feedId = ? ' +
          "AND articleKey = ? AND (? = 0 OR (typeof(readModifiedAt)='integer' AND readModifiedAt <= ?)) AND (readModifiedAt > ? OR " +
          '(readModifiedAt = ? AND readModifiedAt > 0 AND isRead <= ?)))',
          args)
        if (keys[j].startsWith(DBHelper.RSS_LINKED_KEY)) {
          const split: number = keys[j].indexOf(':', DBHelper.RSS_LINKED_KEY.length)
          if (split > DBHelper.RSS_LINKED_KEY.length && split < keys[j].length - 1) {
            await DBHelper.restoreRetiredPairUnlocked(id, keys[j],
              keys[j].substring(DBHelper.RSS_LINKED_KEY.length, split), keys[j].substring(split + 1))
          }
        }
      } else if (stamp === 0) {
        // Old archives cannot override an explicit, versioned local choice.
        await DBHelper.executeSqlUnlocked(
          'UPDATE rss_articles SET isRead = ? WHERE id = ? AND readModifiedAt = 0', [read ? 1 : 0, articleId])
      } else {
        // Equal timestamps converge on the explicit unread.
        await DBHelper.executeSqlUnlocked(
          'UPDATE rss_articles SET isRead = ?, readModifiedAt = ? WHERE id = ? AND ' +
          "((? = 1 AND (typeof(readModifiedAt)<>'integer' OR readModifiedAt > ?)) OR readModifiedAt < ? OR (readModifiedAt = ? AND isRead > ?))",
          [read ? 1 : 0, stamp, articleId, replaceInvalid, DBHelper.MAX_RSS_CLOCK, stamp, stamp, read ? 1 : 0])
      }
    }
    if (pending) await DBHelper.reconcileRetiredKeysUnlocked(id)
  }

  private static async deferRssReadsUnlocked(url: string, previous: number, cutoff: number,
    retiredAt: number, confirmed: number): Promise<void> {
    // Hide only the choices about to be reset. A retired registration
    // also hides its late offline reads, until that registration itself
    // is cleared of the suspected removal.
    const upper: number = retiredAt > 0 ? retiredAt : cutoff
    await DBHelper.executeSqlUnlocked(
      'INSERT OR IGNORE INTO rss_deferred_reads(feedId,articleKey,isRead,readModifiedAt,barrier) ' +
      'SELECT feedId,articleKey,isRead,stamp,max(1,min(?,stamp)) FROM (' +
      "SELECT feedId,articleKey,isRead,CASE WHEN typeof(readModifiedAt)='integer' AND readModifiedAt BETWEEN 0 AND ? " +
      'THEN readModifiedAt ELSE ? END AS stamp FROM (' +
      'SELECT feedId,' + DBHelper.RSS_READ_KEY_SQL + ' AS articleKey,isRead,readModifiedAt ' +
      'FROM rss_articles WHERE (isRead=1 OR readModifiedAt>0) AND feedId IN (SELECT id FROM rss_feeds WHERE url=?) ' +
      'UNION ALL SELECT feedId,articleKey,isRead,readModifiedAt FROM rss_pending_reads ' +
      'WHERE feedId IN (SELECT id FROM rss_feeds WHERE url=?)) WHERE (? > 0 OR readModifiedAt<=?)) ' +
      "WHERE articleKey<>'' AND max(1,min(?,stamp))>?",
      [upper, DBHelper.MAX_RSS_CLOCK, previous + 1, url, url, retiredAt, cutoff, upper, confirmed])
    // Record a local choice before clearing the row. This distinguishes a
    // later GUID-less claimant from an older detached owner on upgrade.
    const now: number = Date.now()
    await DBHelper.executeSqlUnlocked(
      'INSERT OR IGNORE INTO rss_seen_articles(feedId,identityKey,lastSeenAt) ' +
      "SELECT a.feedId,char(31)||'rdfdeferred:'||a.id||':'||a.readModifiedAt,? FROM rss_articles a " +
      'JOIN rss_deferred_reads d ON d.feedId=a.feedId AND d.articleKey=a.contentFingerprint ' +
      'AND d.readModifiedAt=a.readModifiedAt AND d.isRead=a.isRead JOIN rss_articles older ON older.feedId=a.feedId ' +
      "AND older.id<a.id AND older.guid='' AND older.contentFingerprint=?||a.contentFingerprint " +
      "WHERE a.feedId IN (SELECT id FROM rss_feeds WHERE url=?) AND a.guid='' AND a.readModifiedAt BETWEEN a.dateAdded AND ?",
      [now, DBHelper.RSS_PRIVATE_KEY, url, now])
  }

  private static async reconcileDeferredRssReadsUnlocked(url: string, cutoff: number,
    confirmed: number, restore: boolean): Promise<void> {
    const scope: string = ' WHERE feedId IN (SELECT id FROM rss_feeds WHERE url=?)'
    if (restore) {
      await DBHelper.rememberDeferredPairsUnlocked(url)
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT feedId,articleKey,isRead,readModifiedAt FROM rss_deferred_reads' + scope +
        ' AND barrier>? ORDER BY readModifiedAt,isRead DESC', [url, cutoff])
      const recovered: Map<number, ArchiveReadState> = new Map<number, ArchiveReadState>()
      try {
        while (DBHelper.safeGoToNextRow(rows)) {
          const feedId: number = DBHelper.safeGetLong(rows, 'feedId')
          const state: ArchiveReadState = recovered.get(feedId) ??
            { feedUrl: url, addedKeys: [], removedKeys: [], addedAt: [], removedAt: [] }
          const read: boolean = DBHelper.safeGetLong(rows, 'isRead') === 1
          const keys: string[] = read ? state.addedKeys : state.removedKeys
          const stamps: number[] | undefined = read ? state.addedAt : state.removedAt
          keys.push(DBHelper.safeGetString(rows, 'articleKey'))
          stamps?.push(DBHelper.safeGetLong(rows, 'readModifiedAt'))
          recovered.set(feedId, state)
        }
      } finally {
        DBHelper.safeClose(rows)
      }
      // Reuse normal conflict resolution. A later edit, or an article
      // downloaded while the correction was pending, takes precedence.
      for (const id of Array.from(recovered.keys())) {
        const state: ArchiveReadState | undefined = recovered.get(id)
        if (state) await DBHelper.applyFeedReadsUnlocked(id, state, cutoff, true)
      }
    }
    await DBHelper.executeSqlUnlocked(
      'DELETE FROM rss_deferred_reads' + scope + ' AND (barrier<=? OR barrier>?)', [url, confirmed, cutoff])
  }

  private static async mergeFeedRevisionsUnlocked(incoming: ArchiveFeedRevision[],
    resets: Map<string, number>, localRegistrations: Map<string, number>,
    activeInArchive: Map<string, number>, resetValidators: Set<string>): Promise<Set<string>> {
    let stored: ArchiveFeedRevision[] = await DBHelper.queryRetiredFeeds()
    if (stored.some((row: ArchiveFeedRevision): boolean => !row.active) &&
      await DBHelper.repairSurvivingFeedsUnlocked() > 0) {
      stored = await DBHelper.queryRetiredFeeds()
    }
    const versions: Map<string, ArchiveFeedRevision> = new Map<string, ArchiveFeedRevision>()
    for (let i: number = 0; i < stored.length; i++) {
      versions.set(stored[i].url, stored[i])
      if (stored[i].active) localRegistrations.set(stored[i].url, stored[i].changedAt)
    }
    for (let i: number = 0; i < incoming.length; i++) {
      const entry: ArchiveFeedRevision = incoming[i]
      if (!entry || typeof entry.url !== 'string' || !entry.url || !DBHelper.validRssClock(entry.changedAt) ||
        entry.changedAt <= 0 || typeof entry.active !== 'boolean' ||
        (!entry.active && !DBHelper.validRemovalClock(entry.changedAt))) throw new Error('Invalid subscription revision')
      if (entry.active && entry.changedAt > (activeInArchive.get(entry.url) ?? 0)) {
        activeInArchive.set(entry.url, entry.changedAt)
      }
      const old: ArchiveFeedRevision | undefined = versions.get(entry.url)
      const previous: number = old?.resetAt ?? 0
      const resetAt: number = entry.resetAt ?? 0
      const incomingRepair: number = entry.repairedRemovalAt ?? 0
      if (incomingRepair !== 0 && (!entry.active || !DBHelper.validRemovalClock(incomingRepair) ||
        incomingRepair <= resetAt || incomingRepair >= entry.changedAt)) {
        throw new Error('Invalid repaired RSS removal')
      }
      if (!DBHelper.validRemovalClock(resetAt) || resetAt > entry.changedAt ||
        (entry.active && resetAt === entry.changedAt)) {
        throw new Error('Invalid subscription removal time')
      }
      if (entry.observedResets !== undefined && !DBHelper.validObservedResets(entry.observedResets, resetAt)) {
        throw new Error('Invalid observed RSS resets')
      }
      if (entry.repairedRemovals !== undefined) {
        if (!Array.isArray(entry.repairedRemovals)) throw new Error('Invalid repaired RSS removals')
        const base: number = entry.observedResets?.[0] ?? resetAt
        for (const stamp of entry.repairedRemovals) {
          if (!DBHelper.validRemovalClock(stamp) || stamp <= base || stamp >= entry.changedAt ||
            entry.observedResets?.includes(stamp)) throw new Error('Invalid repaired RSS removal')
        }
      }
      // A peer with an earlier registration can still supply a missing
      // unsubscribe time. Retain both the newest registration and the cutoff.
      let winner: ArchiveFeedRevision = entry
      if (old && (old.changedAt > entry.changedAt || (old.changedAt === entry.changedAt && !old.active))) {
        winner = old
      }
      const accepted: ArchiveFeedRevision = DBHelper.mergeRemovalHistory(old, entry, winner)
      const cutoff: number = accepted.resetAt ?? 0
      const history: string = DBHelper.removalHistory(accepted)
      const oldHistory: string = DBHelper.removalHistory(old)
      if (winner === old && cutoff === previous && history === oldHistory) continue
      const confirmed: number = accepted.observedResets?.[0] ?? cutoff
      // An explicit unread still belongs to the same DOI. Only a
      // confirmed removal can discard a relay's old identity evidence.
      // Clear it before remembering cached rows for the new registration.
      if (winner.active && confirmed > (old?.observedResets?.[0] ?? previous)) {
        const whole: boolean = old !== undefined && old.changedAt <= confirmed
        const scope: string = " WHERE readDoiKey<>'' AND feedId IN (SELECT id FROM rss_feeds WHERE url=?)" +
          (whole ? '' : ' AND readModifiedAt<=?')
        const values: Array<string | number> = [entry.url]
        if (!whole) values.push(confirmed)
        await DBHelper.executeSqlUnlocked(
          "DELETE FROM rss_seen_articles WHERE identityKey LIKE char(31)||'rssproof:%' AND " +
          "(feedId,char(31)||'rssdoi:'||substr(identityKey,length(char(31)||'rssproof:')+66)) " +
          'IN (SELECT feedId,readDoiKey FROM rss_articles' + scope + ')', values)
        await DBHelper.executeSqlUnlocked("UPDATE rss_articles SET readDoiKey=''" + scope, values)
      }
      if (winner.active && cutoff > previous) {
        // A known registration before this unsubscribe belongs wholly to
        // the old subscription, even if its offline read clocks advanced
        // past the reset. Legacy rows with no registration use the cutoff.
        const retiredGeneration: boolean = old !== undefined && old.changedAt <= cutoff
        if (accepted.observedResets) {
          await DBHelper.deferRssReadsUnlocked(entry.url, previous, cutoff,
            retiredGeneration ? old?.changedAt ?? 0 : 0, confirmed)
        }
        if (!old || retiredGeneration) {
          // A peer may miss the removal entirely. Keep cached articles,
          // but forget expiry and network state owned by the retired feed.
          // On older devices without a registration, preserve expiry
          // markers that we can date to after the removal.
          const expiryArgs: Array<string | number> = [entry.url]
          if (!old) expiryArgs.push(cutoff)
          await DBHelper.executeSqlUnlocked(
            'DELETE FROM rss_seen_articles WHERE feedId IN (SELECT id FROM rss_feeds WHERE url=?)' +
            (!old ? ' AND coalesce(lastSeenAt,0)<=?' : ''), expiryArgs)
          await DBHelper.executeSqlUnlocked(
            'DELETE FROM rss_rdf_keys WHERE feedId IN (SELECT id FROM rss_feeds WHERE url=?) ' +
            'AND NOT EXISTS (SELECT 1 FROM rss_seen_articles s WHERE s.feedId=rss_rdf_keys.feedId ' +
            'AND s.identityKey=rss_rdf_keys.articleKey)', [entry.url])
          // A cached row can receive the incoming read before retention
          // removes it. Keep its identity so it cannot return as unread.
          await DBHelper.rememberCachedRssUnlocked(
            ' WHERE feedId IN (SELECT id FROM rss_feeds WHERE url=?)', [entry.url], Date.now())
          await DBHelper.executeSqlUnlocked(
            "DELETE FROM citeora_app_metadata WHERE metadataKey IN (SELECT 'rssExpiredRead:' || id FROM rss_feeds WHERE url=?)" +
            (!old ? ' AND CAST(metadataValue AS INTEGER)<=?' : ''), expiryArgs)
          await DBHelper.executeSqlUnlocked(
            "UPDATE rss_feeds SET etag='', lastModified='', lastSyncTime=0, notModifiedStreak=0, settingsAt=0 WHERE url=?",
            [entry.url])
          resetValidators.add(entry.url)
        }
        const clockFilter: string = retiredGeneration ? '' : ' AND readModifiedAt<=?'
        const args: Array<string | number> = [entry.url]
        if (!retiredGeneration) args.push(cutoff)
        await DBHelper.executeSqlUnlocked(
          'UPDATE rss_articles SET isRead=0, readModifiedAt=0 WHERE feedId IN ' +
          '(SELECT id FROM rss_feeds WHERE url=?)' + clockFilter, args)
        await DBHelper.executeSqlUnlocked(
          'DELETE FROM rss_pending_reads WHERE feedId IN (SELECT id FROM rss_feeds WHERE url=?)' + clockFilter, args)
        await DBHelper.executeSqlUnlocked(
          'DELETE FROM read_state_snapshots WHERE feedId IN (SELECT id FROM rss_feeds WHERE url=?)', [entry.url])
      }
      if (winner.active && old?.observedResets) {
        await DBHelper.reconcileDeferredRssReadsUnlocked(entry.url, cutoff, confirmed, cutoff < previous)
      }
      if (history !== oldHistory) await DBHelper.saveRemovalHistoryUnlocked(entry.url, history)
      versions.set(entry.url, accepted)
      await DBHelper.executeSqlUnlocked(
        'INSERT OR REPLACE INTO feed_revisions (url,changedAt,active,resetAt) VALUES (?,?,?,?)',
        [entry.url, winner.changedAt, winner.active ? 1 : 0, cutoff])
    }
    const retired: Set<string> = new Set<string>()
    versions.forEach((entry: ArchiveFeedRevision): void => {
      if (!entry.active) retired.add(entry.url)
    })
    if (retired.size > 0) {
      const local: RssFeed[] = await DBHelper.queryAllFeeds()
      for (let i: number = 0; i < local.length; i++) {
        if (retired.has(local[i].url)) await DBHelper.deleteFeedUnlocked(local[i].id)
      }
    }
    // Independent subscriptions can exchange reads. Only an unsubscribe
    // invalidates a generation, even when it contains a late read.
    const blocked: Set<string> = new Set<string>()
    versions.forEach((entry: ArchiveFeedRevision): void => {
      const incomingTime: number = activeInArchive.get(entry.url) ?? 0
      const cutoff: number = entry.resetAt ?? 0
      if (cutoff > 0) resets.set(entry.url, cutoff)
      if (!entry.active || (cutoff > 0 && incomingTime <= cutoff)) blocked.add(entry.url)
    })
    return blocked
  }

  private static mergeRemovalHistory(old: ArchiveFeedRevision | undefined, entry: ArchiveFeedRevision,
    winner: ArchiveFeedRevision): ArchiveFeedRevision {
    const accepted: ArchiveFeedRevision = { url: entry.url, changedAt: winner.changedAt, active: winner.active }
    // A reset explicitly on a registration is authoritative. When an
    // independent subscription sees a delayed removal, its inferred cutoff
    // is reversible only with evidence for exactly that removal.
    const repairs: Set<number> = new Set<number>(DBHelper.repairTimes(old).concat(DBHelper.repairTimes(entry)))
    const observed: Set<number> = new Set<number>()
    let confirmed: number = 0
    const include = (row: ArchiveFeedRevision): void => {
      // The winning removal already occupies changedAt. Keep the older
      // evidence while inactive in case an offline correction follows it.
      if (!row.active && row.changedAt < winner.changedAt) observed.add(row.changedAt)
      const reset: number = row.resetAt ?? 0
      if (row.observedResets) {
        confirmed = Math.max(confirmed, row.observedResets[0])
        for (let i: number = 1; i < row.observedResets.length; i++) observed.add(row.observedResets[i])
      } else if (row.active || !repairs.has(reset)) {
        confirmed = Math.max(confirmed, reset)
      }
    }
    if (old) include(old)
    include(entry)
    const retained: number[] = Array.from(observed).filter((stamp: number): boolean =>
      stamp > confirmed && !repairs.has(stamp)).sort((a: number, b: number): number => a - b)
    accepted.resetAt = retained.length > 0 ? retained[retained.length - 1] : confirmed
    if (retained.length > 0) accepted.observedResets = [confirmed, ...retained]
    DBHelper.setRepairTimes(accepted, Array.from(repairs).filter((stamp: number): boolean =>
      stamp > confirmed).sort((a: number, b: number): number => a - b))
    return accepted
  }

  private static async upsertFeedForSyncUnlocked(feed: RssFeed, copies: RssFeed[], localRegistration: number = 0,
    incomingRegistration: number = 0): Promise<void> {
    const edit: number = feed.settingsAt ?? 0
    if (!DBHelper.validRssClock(edit)) {
      throw new Error('Invalid RSS settings timestamp')
    }
    // Older clients have no settingsAt. Use each side's own registration
    // before comparing, not the merged revision (which might be newer).
    const settingsAt: number = Math.max(edit, incomingRegistration)
    for (const matched of copies) {
      const localSettingsAt: number = Math.max(matched.settingsAt ?? 0, localRegistration)
      if (localSettingsAt > settingsAt ||
        (incomingRegistration < localRegistration && localSettingsAt === settingsAt)) continue
      // Apply the shared settings to each matching copy while keeping
      // that copy's network validators and refresh history.
      const updated: relationalStore.ValuesBucket = DBHelper.feedValues(feed)
      updated['settingsAt'] = settingsAt
      updated['lastSyncTime'] = matched.lastSyncTime
      updated['etag'] = matched.etag
      updated['lastModified'] = matched.lastModified
      updated['notModifiedStreak'] = matched.notModifiedStreak
      if (feed.refreshIntervalMinutes <= 0) {
        updated['refreshIntervalMinutes'] = matched.refreshIntervalMinutes > 0 ? matched.refreshIntervalMinutes : 60
      }
      const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_feeds')
      where.equalTo('id', matched.id)
      await DBHelper.updateUnlocked(updated, where)
      matched.settingsAt = settingsAt
      matched.refreshIntervalMinutes = updated['refreshIntervalMinutes'] as number
    }
    if (!copies.length) {
      feed.lastSyncTime = 0
      // Another device's validators can yield 304 on an empty library.
      feed.etag = ''
      feed.lastModified = ''
      feed.notModifiedStreak = 0
      const values: relationalStore.ValuesBucket = DBHelper.feedValues(feed)
      values['settingsAt'] = settingsAt
      const id = await DBHelper.insertUnlocked('rss_feeds', values, false)
      if (id <= 0) throw new Error('无法恢复 RSS 订阅')
      feed.id = id
      feed.settingsAt = settingsAt
      copies.push(feed)
    }
  }

  /** Cloud-sync upsert: match by URL, keep local ordering. */
  private static async upsertWebsiteForSyncUnlocked(site: Website, preserveLocal: boolean = false): Promise<void> {
    const all: Array<Website> = await DBHelper.queryAllWebsites()
    let matched: Website | null = null
    for (let i: number = 0; i < all.length; i++) {
      if (all[i].url === site.url) {
        if (preserveLocal) return
        matched = all[i]
        break
      }
    }
    const values: relationalStore.ValuesBucket = {
      'name': site.name, 'url': site.url, 'iconUrl': site.iconUrl, 'dateModified': Date.now()
    }
    if (matched === null) {
      values['sortOrder'] = site.sortOrder
      values['dateAdded'] = Date.now()
      values['isBuiltin'] = site.isBuiltin ? 1 : 0
      await DBHelper.insertUnlocked('websites', values, false)
      return
    }
    const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('websites')
    where.equalTo('id', matched.id)
    await DBHelper.updateUnlocked(values, where)
  }

  /** Read keys as of the last successful sync for one feed. */
  static async getReadSnapshotKeys(feedId: number): Promise<Array<string>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates =
      new relationalStore.RdbPredicates('read_state_snapshots')
    predicates.equalTo('feedId', feedId)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, ['articleKey'])
    try {
      const keys: Array<string> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        keys.push(DBHelper.safeGetString(resultSet, 'articleKey'))
      }
      return keys
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Replace the whole snapshot for one feed (after a successful push). */
  static async replaceReadSnapshot(feedId: number, keys: Array<string>): Promise<void> {
    if (!DBHelper.store) return
    await DBHelper.safeExecuteSql(
      'DELETE FROM read_state_snapshots WHERE feedId = ' + feedId.toString())
    for (let i: number = 0; i < keys.length; i++) {
      const key: string = keys[i].replace(/'/g, "''")
      await DBHelper.safeExecuteSql(
        `INSERT OR IGNORE INTO read_state_snapshots (feedId, articleKey) VALUES (${feedId.toString()}, '${key}')`)
    }
  }

  /** Items whose feed metadata changed after the sync watermark. */
  static async queryFeedsModifiedSince(sinceMs: number): Promise<Array<RssFeed>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates =
      new relationalStore.RdbPredicates('rss_feeds')
    predicates.greaterThan('dateModified', sinceMs)
    const resultSet: relationalStore.ResultSet =
      await DBHelper.safeQuery(predicates, ['id', 'url', 'title', 'description', 'link',
        'lastSyncTime', 'autoRefreshInterval', 'unreadRetentionDays', 'readRetentionDays',
        'refreshIntervalMinutes', 'settingsAt', 'etag', 'lastModified'])
    try {
      const results: Array<RssFeed> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const feed: RssFeed = new RssFeed()
        feed.id = DBHelper.safeGetLong(resultSet, 'id')
        feed.url = DBHelper.safeGetString(resultSet, 'url')
        feed.title = DBHelper.safeGetString(resultSet, 'title')
        feed.description = DBHelper.safeGetString(resultSet, 'description')
        feed.link = DBHelper.safeGetString(resultSet, 'link')
        feed.lastSyncTime = DBHelper.safeGetLong(resultSet, 'lastSyncTime')
        feed.autoRefreshInterval = DBHelper.safeGetLong(resultSet, 'autoRefreshInterval')
        feed.unreadRetentionDays = DBHelper.safeGetLong(resultSet, 'unreadRetentionDays')
        feed.readRetentionDays = DBHelper.safeGetLong(resultSet, 'readRetentionDays')
        feed.refreshIntervalMinutes = DBHelper.safeGetLong(resultSet, 'refreshIntervalMinutes')
        feed.settingsAt = DBHelper.safeGetLong(resultSet, 'settingsAt')
        feed.etag = DBHelper.safeGetString(resultSet, 'etag')
        feed.lastModified = DBHelper.safeGetString(resultSet, 'lastModified')
        results.push(feed)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Websites whose metadata changed after the sync watermark. */
  static async queryWebsitesModifiedSince(sinceMs: number): Promise<Array<Website>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates =
      new relationalStore.RdbPredicates('websites')
    predicates.greaterThan('dateModified', sinceMs)
    const resultSet: relationalStore.ResultSet =
      await DBHelper.safeQuery(predicates, ['id', 'name', 'url', 'iconUrl', 'sortOrder',
        'dateAdded', 'isBuiltin', 'dateModified'])
    try {
      const results: Array<Website> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const site: Website = new Website()
        site.id = DBHelper.safeGetLong(resultSet, 'id')
        site.name = DBHelper.safeGetString(resultSet, 'name')
        site.url = DBHelper.safeGetString(resultSet, 'url')
        site.iconUrl = DBHelper.safeGetString(resultSet, 'iconUrl')
        site.sortOrder = DBHelper.safeGetLong(resultSet, 'sortOrder')
        site.dateAdded = DBHelper.safeGetLong(resultSet, 'dateAdded')
        site.isBuiltin = DBHelper.safeGetLong(resultSet, 'isBuiltin') === 1
        results.push(site)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async deleteWebsite(id: number): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('websites')
    predicates.equalTo('id', id)
    const count: number = await DBHelper.safeDelete(predicates)
    const version: number = AppStorage.get<number>('websiteDataVersion') ?? 0
    AppStorage.setOrCreate<number>('websiteDataVersion', version + 1)
    return count
  }

  static async updateWebsite(site: Website): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('websites')
    predicates.equalTo('id', site.id)
    const valueBucket: relationalStore.ValuesBucket = {
      'name': site.name,
      'url': site.url,
      'iconUrl': site.iconUrl,
      'sortOrder': site.sortOrder
    }
    return await DBHelper.safeUpdate(valueBucket, predicates)
  }

  // ---------- external managed paths ----------

  // A new destination is not an authoritative source until the full index
  // commits. Remember it for verified cleanup if publication is interrupted.
  static async trackExternalPublication(root: string, relative: string, itemId: number): Promise<void> {
    await DBHelper.safeExecuteSql(
      "INSERT OR IGNORE INTO external_managed_paths(rootUri,pathType,relativePath,itemId) VALUES(?,'retired',?,?)",
      [root, relative, itemId])
  }

  /**
   * Atomically replace the external directory index. Unlike Preferences,
   * relational storage is not limited to an 8192-character string value.
   */
  static async replaceExternalManagedPaths(
    rootUri: string,
    collectionDirs: Array<string>,
    itemDirs: Array<string>,
    itemIdsByDir: Map<string, number>,
    retired: Map<string, number> = new Map<string, number>()
  ): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const store: relationalStore.RdbStore = DBHelper.store
    try {
      await DBHelper.runTransaction<void>(async (): Promise<void> => {
        const predicates: relationalStore.RdbPredicates =
          new relationalStore.RdbPredicates('external_managed_paths')
        predicates.equalTo('rootUri', rootUri)
        await DBHelper.deleteUnlocked(predicates)
        let buckets: Array<relationalStore.ValuesBucket> = []
        const batchSize: number = 200
        for (let i: number = 0; i < collectionDirs.length; i++) {
          buckets.push({
            'rootUri': rootUri,
            'pathType': 'collection',
            'relativePath': collectionDirs[i],
            'itemId': 0
          })
          if (buckets.length >= batchSize) {
            await store.batchInsert('external_managed_paths', buckets)
            buckets = []
          }
        }
        for (let i: number = 0; i < itemDirs.length; i++) {
          const itemId: number | undefined = itemIdsByDir.get(itemDirs[i])
          buckets.push({
            'rootUri': rootUri,
            'pathType': 'item',
            'relativePath': itemDirs[i],
            'itemId': itemId === undefined ? 0 : itemId
          })
          if (buckets.length >= batchSize) {
            await store.batchInsert('external_managed_paths', buckets)
            buckets = []
          }
        }
        // Record pending cleanup in the same commit as the replacement index.
        const stale: string[] = Array.from(retired.keys())
        for (let i: number = 0; i < stale.length; i++) {
          buckets.push({
            'rootUri': rootUri,
            'pathType': 'retired',
            'relativePath': stale[i],
            'itemId': retired.get(stale[i]) ?? 0
          })
          if (buckets.length >= batchSize) {
            await store.batchInsert('external_managed_paths', buckets)
            buckets = []
          }
        }
        if (buckets.length > 0) await store.batchInsert('external_managed_paths', buckets)
      })
    } catch (e) {
      throw new Error(`External path index update failed: ${(e as Error).message}`)
    }
  }

  static queryExternalManagedPathsSync(
    rootUri: string,
    pathType: string,
    itemId: number = -1,
    strict: boolean = false,
    owners?: Map<string, number>
  ): Array<string> {
    const paths: Array<string> = []
    if (!DBHelper.store || rootUri.length === 0) return paths
    const sql: string = itemId >= 0 ?
      'SELECT relativePath, itemId FROM external_managed_paths WHERE rootUri = ? AND pathType = ? AND itemId = ? ORDER BY relativePath' :
      'SELECT relativePath, itemId FROM external_managed_paths WHERE rootUri = ? AND pathType = ? ORDER BY relativePath'
    const bindArgs: Array<relationalStore.ValueType> = itemId >= 0 ?
      [rootUri, pathType, itemId] : [rootUri, pathType]
    let resultSet: relationalStore.ResultSet | null = null
    try {
      resultSet = DBHelper.store.querySqlSync(sql, bindArgs)
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const path: string = DBHelper.safeGetString(resultSet, 'relativePath')
        paths.push(path)
        if (owners) owners.set(path, DBHelper.safeGetLong(resultSet, 'itemId'))
      }
    } catch (e) {
      if (strict) throw e as Error
      hilog.error(DOMAIN, TAG, `queryExternalManagedPathsSync failed: ${(e as Error).message}`)
    } finally {
      if (resultSet !== null) DBHelper.safeClose(resultSet)
    }
    return paths
  }

  static async clearExternalManagedPaths(rootUri: string): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    if (rootUri.length === 0) return
    const predicates: relationalStore.RdbPredicates =
      new relationalStore.RdbPredicates('external_managed_paths')
    predicates.equalTo('rootUri', rootUri)
    await DBHelper.safeDelete(predicates)
  }

  // ---------- attachments ----------

  // Download and picker callers pass the observed primary id ('' if absent)
  // to publish the local PDF path in the same transaction. Cloud and backup
  // inserts leave the legacy path alone and may never replace a primary.
  static async bindUnlinkedPdf(owner: number, key: string, raw: string, title: string, doi: string,
    reviewed: Attachment, digest: string, verify: () => Promise<boolean>, keepProgress: boolean = false): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const item = await DBHelper.queryActiveLiteratureItemById(owner)
      const file = await DBHelper.queryPrimaryAttachment(owner)
      if (!item || item.title !== title || item.doi !== doi || !file || file.itemId !== owner ||
        reviewed.itemId !== owner || file.id !== reviewed.id || file.createdTime !== reviewed.createdTime ||
        file.fileName !== reviewed.fileName || file.relativePath !== reviewed.relativePath ||
        !/^[a-f0-9]{64}$/.test(digest) || (file.promotionDigest && file.promotionDigest !== digest) ||
        !key.startsWith('unlinkedPdf:' + owner + ':') || !raw || await DBHelper.archiveHint(key) !== raw) {
        throw new Error('文献、主 PDF 或待关联记录已变化，请重新核对')
      }
      const data = JSON.parse(raw) as PdfVersionData
      const now = Date.now()
      if (data.digest || (!data.marks && !data.reading)) throw new Error('待关联数据无效')
      const localReading = data.reading ? await DBHelper.queryPdfReadingState(owner) : null
      // Opening the PDF to identify it may itself create a first-page state.
      // Only an explicit, reviewed annotations-only action can retain it.
      if (keepProgress && (!localReading || !data.marks)) throw new Error('本机阅读进度已变化，请重新核对')
      if ((data.marks && await DBHelper.queryPdfAnnotationSnapshot(owner)) || (localReading && !keepProgress)) {
        throw new Error('本机已有相应批注或阅读进度，未覆盖。待关联记录已保留')
      }
      if (data.marks) {
        if (!PdfAnnotationSnapshot.validPayload(JSON.parse(data.marks.annotationsJson) as Object)) {
          throw new Error('待关联批注格式无效')
        }
        await DBHelper.insertUnlocked('pdf_annotations', { 'articleId': owner,
          'annotationsJson': data.marks.annotationsJson, 'modifiedTime': Math.max(now, data.marks.modifiedTime) }, false)
      }
      if (data.reading && !keepProgress) {
        data.reading.articleId = owner
        await DBHelper.insertUnlocked('pdf_reading_states', DBHelper.readingStateValues(data.reading), false)
      }
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', [key])
      await DBHelper.executeSqlUnlocked('INSERT INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
        ['bound:' + key, digest])
      await DBHelper.insertCloudEventUnlocked(owner, '', 'annotation', now, Math.max(now, data.marks?.modifiedTime ?? 0))
      if (!await verify()) throw new Error('PDF 文件已变化，未关联')
    })
    DBHelper.notifyCommittedImport()
  }

  static async pendingPdfVersions(ownerId: number): Promise<PdfVersionData[]> {
    const data: Map<string, string> = await DBHelper.legacyReceiptValues('pdfVersion:' + ownerId + ':pending:')
    const pending: PdfVersionData[] = []
    for (const raw of data.values()) {
      const version = JSON.parse(raw) as PdfVersionData
      if (version.removedSupplement && !version.cloud && !version.marks && !version.reading) continue
      pending.push(version)
    }
    return pending
  }

  static async acknowledgePdfVersion(ownerId: number, key: string): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const file: Attachment | null = await DBHelper.queryAttachmentById(key)
      const info: PdfVersionData | null = await DBHelper.pdfVersionData(ownerId, key)
      if (!file || file.isPrimary || file.itemId !== ownerId || !info) throw new Error('PDF 附件已变化')
      if (!info.cloud) return
      info.cloud = false
      await DBHelper.executeSqlUnlocked('UPDATE citeora_app_metadata SET metadataValue=? WHERE metadataKey=?',
        [JSON.stringify(info), 'pdfVersion:' + ownerId + ':' + key])
    })
    DBHelper.notifyCommittedImport()
  }

  static async pdfVersionData(ownerId: number, key: string): Promise<PdfVersionData | null> {
    const rows = await DBHelper.safeQuerySql(
      'SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey=?', ['pdfVersion:' + ownerId + ':' + key])
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return null
      return JSON.parse(DBHelper.safeGetStringByIndex(rows, 0)) as PdfVersionData
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async pdfVersionLabels(ownerId: number): Promise<string[]> {
    const prefix = 'pdfVersion:' + ownerId + ':'
    const rows = await DBHelper.safeQuerySql('SELECT metadataKey,substr(metadataValue,1,38) FROM citeora_app_metadata ' +
      'WHERE metadataKey GLOB ?', ['pdfVersion:' + ownerId + ':*'])
    const ids: string[] = []
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const id = DBHelper.safeGetStringByIndex(rows, 0).slice(prefix.length)
        if (id.startsWith('pending:')) continue
        ids.push(id)
        const header = DBHelper.safeGetStringByIndex(rows, 1)
        if (header.startsWith('{"archive":true,')) ids.push('archived:' + id)
        if (header.includes('"cloud":true,')) ids.push('cloud:' + id)
      }
      return ids
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  /** Within the same writer transaction as the primary flag and path. Keep
   * the old bytes as a secondary and advance the active annotation clock
   * even when the new version starts empty, fencing delayed reader writes. */
  private static async switchPdfStateUnlocked(previous: Attachment, incoming: Attachment,
    plan: PdfVersionSwitch, restore: boolean): Promise<void> {
    const ownerId = previous.itemId
    const marks = await DBHelper.queryPdfAnnotationSnapshot(ownerId)
    if (marks?.modifiedTime !== plan.baseline?.modifiedTime || marks?.annotationsJson !== plan.baseline?.annotationsJson) {
      throw new Error('批注已变化，请重新查看版本')
    }
    // Keep the archive flag first so the file list needn't read each annotation payload.
    // Capture the outgoing copy before its local handle becomes historical.
    // A later file with the same id, name and length is not proof of identity.
    const previousDigest = plan.previousDigest || previous.promotionDigest || undefined
    if (previousDigest && !/^[a-f0-9]{64}$/.test(previousDigest)) throw new Error('原 PDF 版本标识无效')
    const saved: PdfVersionData = { archive: plan.archive, marks: marks, digest: previousDigest,
      reading: await DBHelper.queryPdfReadingState(ownerId) }
    const key = 'pdfVersion:' + ownerId + ':'
    const next = restore ? await DBHelper.pdfVersionData(ownerId, incoming.id) : null
    if (restore && !next) throw new Error('找不到旧版本记录')
    const targetDigest = next?.digest || incoming.promotionDigest
    if (restore && plan.reviewedDigest && targetDigest && targetDigest !== plan.reviewedDigest) {
      throw new Error('历史版本文件已变化，请重新预览')
    }
    if ((plan.mergeHistory || (restore && plan.reviewedDigest)) &&
      (!next || next.marks?.modifiedTime !== plan.historyBaseline?.modifiedTime ||
      next.marks?.annotationsJson !== plan.historyBaseline?.annotationsJson)) {
      throw new Error('历史版本批注已变化，请重新预览')
    }
    const json = plan.mergeHistory ? plan.migrated : (next?.marks?.annotationsJson ?? plan.migrated)
    if ((!restore || plan.mergeHistory) && !PdfAnnotationSnapshot.validPayload(JSON.parse(json) as Object)) {
      throw new Error('无法验证新版本批注')
    }
    await DBHelper.executeSqlUnlocked('INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
      [key + previous.id, JSON.stringify(saved)])
    await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', [key + incoming.id])
    const stamp = Math.max(Date.now(), (marks?.modifiedTime ?? 0) + 1, (next?.marks?.modifiedTime ?? 0) + 1)
    await DBHelper.insertUnlocked('pdf_annotations',
      { 'articleId': ownerId, 'annotationsJson': json, 'modifiedTime': stamp }, true)
    await DBHelper.executeSqlUnlocked('DELETE FROM pdf_reading_states WHERE articleId=?', [ownerId])
    if (next && next.reading) {
      next.reading.articleId = ownerId
      await DBHelper.insertUnlocked('pdf_reading_states', DBHelper.readingStateValues(next.reading), true)
    }
    await DBHelper.insertCloudEventUnlocked(ownerId, '', 'annotation', stamp)
    plan.invalidate()
  }

  static async restorePdfVersion(previous: Attachment, incoming: Attachment, plan: PdfVersionSwitch,
    validate: () => boolean): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const id = previous.itemId
      const file = await DBHelper.queryAttachmentById(incoming.id)
      const current = await DBHelper.queryPrimaryAttachment(id)
      if (!file || file.itemId !== id || file.isPrimary || incoming.relativePath !== file.relativePath ||
        file.fileSize !== incoming.fileSize || !current || current.id !== previous.id ||
        !await DBHelper.queryActiveLiteratureItemById(id)) throw new Error('附件已变化，请重试')
      await DBHelper.switchPdfStateUnlocked(current, file, plan, true)
      await DBHelper.executeSqlUnlocked('UPDATE attachments SET isPrimary = 0 WHERE itemId=? AND id=?', [id, previous.id])
      await DBHelper.executeSqlUnlocked('UPDATE attachments SET isPrimary = 1 WHERE itemId=? AND id=?', [id, file.id])
      await DBHelper.executeSqlUnlocked("UPDATE local_articles SET filePath=?, fileType='pdf', hasPrimaryAttachment=1 " +
        "WHERE id=? AND deletedAt=0", [file.relativePath, id])
      await DBHelper.insertCloudEventUnlocked(id, file.id, 'create', Date.now())
      if (!validate()) throw new Error('历史版本文件不可用')
    })
    DBHelper.notifyCommittedImport()
  }

  /** Mirror downloads bypass the archive merger. Only a verified local SHA
   * can attach the corresponding pending reader state to a new primary. */
  private static async activateDownloadedVersionUnlocked(owner: number, digest: string): Promise<void> {
    const key = 'pdfVersion:' + owner + ':pending:' + digest
    const raw = await DBHelper.archiveHint(key)
    if (!raw || await DBHelper.pdfReaderProtected(owner)) return
    const data = JSON.parse(raw) as PdfVersionData
    if (data.digest !== digest) throw new Error('PDF 版本不匹配')
    if (data.marks) {
      await DBHelper.insertUnlocked('pdf_annotations', { 'articleId': owner,
        'annotationsJson': data.marks.annotationsJson, 'modifiedTime': data.marks.modifiedTime }, true)
    }
    if (data.reading) {
      data.reading.articleId = owner
      await DBHelper.insertUnlocked('pdf_reading_states', DBHelper.readingStateValues(data.reading), true)
    }
    await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', [key])
  }

  static async pdfReaderProtected(owner: number): Promise<boolean> {
    const rows = await DBHelper.safeQuerySql('SELECT 1 FROM pdf_annotations WHERE articleId=? ' +
      'UNION ALL SELECT 1 FROM pdf_reading_states WHERE articleId=? LIMIT 1', [owner, owner])
    try {
      return DBHelper.safeGoToNextRow(rows)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async insertAttachment(attachment: Attachment, _touch: boolean = true,
    expectedPrimaryId?: string, expectedDoi?: string,
    retireMissing?: (previous: Attachment, requiredDigest?: string) => Promise<boolean>, requireEmptyPath: boolean = false,
    validateIncoming?: () => boolean | Promise<boolean>, newDownload?: LiteratureItem,
    pdfSwitch?: PdfVersionSwitch, downloadedDigest: string = ''): Promise<string> {
    if (!DBHelper.store) {
      throw new Error('DBHelper.store is not initialized')
    }
    const valueBucket: relationalStore.ValuesBucket = {
      'id': attachment.id,
      'itemId': attachment.itemId,
      'fileName': attachment.fileName,
      'relativePath': attachment.relativePath,
      'fileSize': attachment.fileSize,
      'mimeType': attachment.mimeType,
      'isPrimary': attachment.isPrimary ? 1 : 0,
      'createdTime': attachment.createdTime > 0 ? attachment.createdTime : Date.now()
    }
    if (attachment.isPrimary && attachment.promotionDigest) {
      if (!/^[a-f0-9]{64}$/.test(attachment.promotionDigest)) throw new Error('Invalid attachment digest')
      valueBucket['promotionDigest'] = attachment.promotionDigest
    }
    // Attachment IDs are local storage handles. Replacing on an ID collision
    // could silently re-parent an existing PDF to a different item, so fail
    // instead. Cross-device attachment identity is the PDF SHA-256 stored in
    // synchronization metadata.
    let ownerId: number = attachment.itemId
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      // An ambiguous filename has no usable metadata of its own. Commit its
      // new, DOI-free owner only if the verified PDF can also be committed.
      if (newDownload) {
        if (ownerId !== 0 || newDownload.id > 0 || newDownload.doi || !attachment.isPrimary ||
          expectedPrimaryId !== '' || !validateIncoming) throw new Error('Invalid download owner')
        ownerId = await DBHelper.insertLiteratureUnlocked(newDownload)
        valueBucket['itemId'] = ownerId
      }
      if (attachment.isPrimary) {
        if (expectedDoi !== undefined) {
          const parent: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(ownerId)
          if (parent === null || DBHelper.importDoi(parent.doi) !== DBHelper.importDoi(expectedDoi)) {
            throw new Error('Import target DOI changed')
          }
        }
        const previous: Attachment | null = await DBHelper.queryPrimaryAttachment(ownerId)
        if ((previous?.id ?? '') !== (expectedPrimaryId ?? '')) {
          throw new Error('Primary attachment changed during import')
        }
        if (previous !== null && retireMissing !== undefined) {
          // The new primary, old missing row and both change events must
          // commit together. A picker replacement still keeps the old PDF.
          const stale: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
          stale.equalTo('id', previous.id).and().equalTo('itemId', ownerId).and().equalTo('isPrimary', 1)
          let proof = previous.promotionDigest ?? ''
          if (!proof && await DBHelper.pdfReaderProtected(ownerId)) {
            // Older unpinned files may have a confirmed single-revision hash
            // from a successful backup. Size, path and DOI alone prove nothing.
            const history = await DBHelper.pdfRevisionEnds('row:' + ownerId + ':' + previous.id + ':' +
              (previous.createdTime ?? 0))
            proof = history.match(/^[0-9]+:([a-f0-9]{64})$/)?.[1] ?? ''
            if (!proof) throw new Error('PDF_VERSION_UNCONFIRMED')
          }
          if (!await retireMissing(previous, proof) || (proof && attachment.promotionDigest !== proof) ||
            await DBHelper.deleteUnlocked(stale) !== 1) {
            throw new Error('Previous PDF is present or storage is unavailable')
          }
          if (proof) valueBucket['promotionDigest'] = proof
          const removedAt: number = Date.now()
          await DBHelper.insertCloudTombstonesUnlocked(ownerId, previous.id, removedAt)
          await DBHelper.insertCloudEventUnlocked(ownerId, previous.id, 'delete', removedAt)
        } else if (previous !== null) {
          if (pdfSwitch) {
            await DBHelper.switchPdfStateUnlocked(previous, attachment, pdfSwitch, false)
          } else if (await DBHelper.queryPdfAnnotationSnapshot(ownerId) || await DBHelper.queryPdfReadingState(ownerId)) {
            // Legacy callers may still replace a pristine file. A versioned
            // reader record requires an explicit decision, including a clear.
            throw new Error('请先确认原有批注和阅读进度的处理方式')
          }
          // A picker replacement retains the old bytes until the new row,
          // path and sync event have committed successfully.
          await DBHelper.executeSqlUnlocked(
            'UPDATE attachments SET isPrimary = 0 WHERE itemId = ? AND isPrimary = 1', [ownerId])
        }
      }
      if (downloadedDigest && attachment.isPrimary && !expectedPrimaryId) {
        if (downloadedDigest !== attachment.promotionDigest) throw new Error('云端 PDF 内容未确认')
        await DBHelper.activateDownloadedVersionUnlocked(ownerId, downloadedDigest)
      }
      await DBHelper.insertUnlocked('attachments', valueBucket, false)
      const now: number = Date.now()
      if (attachment.isPrimary) {
        const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
        predicates.equalTo('id', ownerId)
        const flagValues: relationalStore.ValuesBucket = { 'hasPrimaryAttachment': 1 }
        if (expectedPrimaryId !== undefined) {
          predicates.and().equalTo('deletedAt', 0)
          if (requireEmptyPath) predicates.and().equalTo('filePath', '')
          flagValues['filePath'] = attachment.relativePath
          flagValues['fileType'] = 'pdf'
        }
        if (await DBHelper.updateUnlocked(flagValues, predicates) !== 1) {
          throw new Error('Attachment target is no longer available')
        }
      }
      await DBHelper.insertCloudEventUnlocked(ownerId, attachment.id, 'create', now)
      // Initial imports and retries can also spend time in the writer queue.
      // Roll back the row, flags and events together if staging has changed.
      if (validateIncoming && !(await validateIncoming())) throw new Error('Staged PDF changed before commit')
    })
    if (newDownload) attachment.itemId = ownerId
    DBHelper.notifyCommittedImport()
    return attachment.id
  }

  // safeGetString maps nullable legacy fields to the empty string. Preserve
  // the type check for both representations without matching a repaired row.
  private static legacyOwner(item: LiteratureItem): relationalStore.RdbPredicates {
    const owner: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    owner.equalTo('id', item.id).and().equalTo('deletedAt', 0).and().equalTo('filePath', item.filePath)
    if (item.fileType) {
      owner.and().equalTo('fileType', item.fileType)
    } else {
      owner.and().beginWrap().equalTo('fileType', '').or().isNull('fileType').endWrap()
    }
    return owner
  }

  // Keep failed copies discoverable across restarts. A provider can accept a
  // write but temporarily refuse the very first read of its new file.
  private static migrationStore: relationalStore.RdbStore | null = null

  static async prepareMigrationCopies(): Promise<void> {
    if (DBHelper.store && DBHelper.migrationStore === DBHelper.store) return
    const columns = new Map<string, Set<string>>()
    await DBHelper.safeExecuteSql("CREATE TABLE IF NOT EXISTS storage_switch_pending (" +
      "id INTEGER PRIMARY KEY, oldMode TEXT NOT NULL, oldUri TEXT NOT NULL)")
    await DBHelper.safeExecuteSql("CREATE TABLE IF NOT EXISTS migration_pending_copies (" +
      "itemId INTEGER PRIMARY KEY, sourcePath TEXT NOT NULL, id TEXT NOT NULL, " +
      "fileName TEXT NOT NULL, relativePath TEXT NOT NULL, fileSize INTEGER NOT NULL, copyPath TEXT NOT NULL DEFAULT '')")
    await DBHelper.addColumnIfMissing('migration_pending_copies', 'copyPath',
      "ALTER TABLE migration_pending_copies ADD COLUMN copyPath TEXT NOT NULL DEFAULT ''", columns)
    await DBHelper.addColumnIfMissing('migration_pending_copies', 'lastMissingPath',
      "ALTER TABLE migration_pending_copies ADD COLUMN lastMissingPath TEXT NOT NULL DEFAULT ''", columns)
    await DBHelper.safeExecuteSql("CREATE INDEX IF NOT EXISTS migration_legacy_paths " +
      "ON local_articles(filePath) WHERE filePath!=''")
    await DBHelper.safeExecuteSql("CREATE INDEX IF NOT EXISTS migration_pending_hex ON migration_pending_copies(id COLLATE NOCASE)")
    await DBHelper.safeExecuteSql("CREATE TABLE IF NOT EXISTS migration_retained_files (" +
      "path TEXT PRIMARY KEY, id TEXT NOT NULL, itemId INTEGER NOT NULL)")
    // Keep an unverified fallback reserved, but only allow a duplicate
    // with an independent, pre-move digest to participate in recovery.
    await DBHelper.addColumnIfMissing('migration_retained_files', 'duplicateOwner',
      'ALTER TABLE migration_retained_files ADD COLUMN duplicateOwner INTEGER NOT NULL DEFAULT 0', columns)
    await DBHelper.addColumnIfMissing('migration_retained_files', 'duplicateDigest',
      "ALTER TABLE migration_retained_files ADD COLUMN duplicateDigest TEXT NOT NULL DEFAULT ''", columns)
    await DBHelper.safeExecuteSql("CREATE INDEX IF NOT EXISTS migration_retained_hex ON migration_retained_files(id COLLATE NOCASE)")
    await DBHelper.safeExecuteSql("CREATE TRIGGER IF NOT EXISTS migration_release_removed " +
      "AFTER DELETE ON migration_retained_files BEGIN DELETE FROM citeora_app_metadata " +
      "WHERE metadataKey='pdfRemoved:'||OLD.path; END")
    // A provider can report ENOENT on several consecutive launches. Remember
    // exactly which automatic recovery we issued so that a later return of
    // the original never requires inferring ownership from a title or a path.
    await DBHelper.safeExecuteSql("CREATE TABLE IF NOT EXISTS migration_recoveries (" +
      "itemId INTEGER PRIMARY KEY, recoveryId INTEGER UNIQUE, sourcePath TEXT NOT NULL, " +
      "id TEXT NOT NULL, fileName TEXT NOT NULL, relativePath TEXT NOT NULL, fileSize INTEGER NOT NULL, copyPath TEXT NOT NULL)")
    await DBHelper.safeExecuteSql("CREATE TRIGGER IF NOT EXISTS migration_recovery_changed AFTER UPDATE ON local_articles " +
      "BEGIN DELETE FROM migration_recoveries WHERE recoveryId=OLD.id; " +
      "DELETE FROM migration_recoveries WHERE itemId=OLD.id AND sourcePath<>NEW.filePath; END")
    await DBHelper.safeExecuteSql("CREATE TRIGGER IF NOT EXISTS migration_recovery_deleted AFTER DELETE ON local_articles " +
      "BEGIN DELETE FROM migration_recoveries WHERE recoveryId=OLD.id OR itemId=OLD.id; END")
    // Older versions could purge an owner or clear its legacy path with a
    // retry still outstanding. Preserve the file identity, not a dead job.
    const detached: string = " WHERE NOT EXISTS (SELECT 1 FROM local_articles i " +
      "WHERE i.id=migration_pending_copies.itemId AND COALESCE(i.filePath,'')!='')"
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      await DBHelper.executeSqlUnlocked("INSERT OR IGNORE INTO migration_retained_files(path,id,itemId) " +
        "SELECT COALESCE(NULLIF(copyPath,''),relativePath),id,itemId FROM migration_pending_copies" + detached)
      await DBHelper.executeSqlUnlocked("DELETE FROM migration_pending_copies" + detached)
      // Older versions indexed the innermost Storage component even when
      // the orphan sweep can remove a generated ancestor recursively.
      const nested: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        "SELECT id,path FROM migration_retained_files WHERE '/'||replace(path,char(92),'/') LIKE '%/Storage/%/Storage/%' " +
        "OR (itemId=0 AND path LIKE '%.citeora-recovery-%')")
      const fixes: Map<string, string> = new Map<string, string>()
      try {
        while (DBHelper.safeGoToNextRow(nested)) {
          const path: string = DBHelper.safeGetString(nested, 'path')
          const id: string = DBHelper.migrationStorageOwner(path)
          if (id && id !== DBHelper.safeGetString(nested, 'id')) fixes.set(path, id)
        }
      } finally {
        DBHelper.safeClose(nested)
      }
      for (const path of fixes.keys()) {
        await DBHelper.executeSqlUnlocked("UPDATE migration_retained_files SET id=? WHERE path=?", [fixes.get(path) ?? '', path])
      }
    })
    await DBHelper.safeExecuteSql("CREATE TRIGGER IF NOT EXISTS migration_source_cleared " +
      "AFTER UPDATE OF filePath ON local_articles WHEN COALESCE(NEW.filePath,'')='' " +
      "AND EXISTS (SELECT 1 FROM migration_pending_copies WHERE itemId=NEW.id) BEGIN " +
      "INSERT OR IGNORE INTO migration_retained_files(path,id,itemId) " +
      "SELECT COALESCE(NULLIF(copyPath,''),relativePath),id,itemId FROM migration_pending_copies WHERE itemId=NEW.id; " +
      "DELETE FROM migration_pending_copies WHERE itemId=NEW.id; END")
    DBHelper.migrationStore = DBHelper.store
  }

  // A legacy path can be the sole owner before a retry is ever created,
  // including when the item was already in the trash at upgrade time.
  static async migrationIdReserved(id: string): Promise<boolean> {
    return (await DBHelper.migrationReservedPaths(id)).size > 0
  }

  // Preserve the physical path. Matching only by basename would prevent
  // deletion of a different owner's attachment in another storage root.
  static async migrationReservedPaths(id: string, deletingOwner: number = 0,
    includeAttachment: boolean = false, primaryAlias: string = '', includeAncestors: boolean = false): Promise<Set<string>> {
    const paths: Set<string> = new Set<string>()
    if (!DBHelper.store) return paths
    const prepared: boolean = DBHelper.migrationStore === DBHelper.store
    // On a switch back to external storage the sandbox alias written for
    // this primary is redundant only while the same attachment still owns it.
    const ownerFilter: string = primaryAlias ?
      "(id<>? OR filePath<>? OR NOT EXISTS (SELECT 1 FROM attachments a WHERE a.itemId=local_articles.id " +
      "AND a.isPrimary=1 AND a.id=? AND a.relativePath=local_articles.filePath))" : "id<>?"
    const args: Array<string | number> = [deletingOwner]
    if (primaryAlias) args.push(primaryAlias, id)
    args.push(id)
    if (prepared) args.push(id, id)
    if (prepared && (includeAttachment || includeAncestors)) args.push(id)
    if (includeAttachment) args.push(id)
    // The logical owner of a recovery file can be a nested wrapper. An
    // orphan sweep also needs every physical ancestor it would remove.
    // Match the directory segment even if an old record has extra slashes
    // or dot components. StorageService then checks the normalized path.
    const ancestor: string = includeAttachment || includeAncestors ?
      " OR instr('/'||lower(replace(path,char(92),'/')),'/'||lower(?)||'/')>0 " +
      "OR (path LIKE 'file://%' AND instr(path,'%')>0)" : ""
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT filePath AS path FROM local_articles WHERE filePath!='' AND " + ownerFilter + " " +
      "AND (instr('/'||lower(replace(filePath,char(92),'/')),'/'||lower(?)||'/')>0 " +
      "OR (filePath LIKE 'file://%' AND instr(filePath,'%')>0)) " +
      (prepared ? "UNION ALL SELECT coalesce(nullif(copyPath,''),relativePath) AS path " +
      "FROM migration_pending_copies WHERE id=? COLLATE NOCASE UNION ALL " +
      "SELECT path FROM migration_retained_files WHERE id=? COLLATE NOCASE" + ancestor : "") +
      (includeAttachment ? " UNION ALL SELECT relativePath FROM attachments WHERE id=? COLLATE NOCASE" : ""), args)
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const path: string = DBHelper.safeGetString(rows, 'path')
        // URI-encoded directory names must be recognized before the storage
        // layer resolves the URI. Do not decode ordinary filenames twice.
        if (path.toLowerCase().startsWith('file://') && path.includes('%')) {
          let decoded: string = path
          try {
            decoded = decodeURIComponent(path)
          } catch (_invalid) {
            // A stray percent sign in a filename must not reserve every
            // possible HEXID. These directory names are ASCII.
            decoded = path.replace(/%[0-9a-f]{2}/gi, (escaped: string): string =>
              String.fromCharCode(parseInt(escaped.substring(1), 16)))
          }
          if (!decoded.replace(/\\/g, '/').toLowerCase().split('/').includes(id.toLowerCase())) continue
        }
        paths.add(path)
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    return paths
  }

  // An editor can temporarily rename a file while replacing it. Require
  // two consecutive missing observations of the same original, across runs.
  static async confirmMissingSource(source: LiteratureItem, row: Attachment, missing: boolean): Promise<boolean> {
    return DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      if (missing) {
        const found: relationalStore.ResultSet = await DBHelper.safeQuerySql(
          "SELECT 1 FROM migration_pending_copies WHERE itemId=? AND id=? AND lastMissingPath=?",
          [source.id, row.id, source.filePath])
        try {
          if (DBHelper.safeGoToNextRow(found)) return true
        } finally {
          DBHelper.safeClose(found)
        }
      }
      await DBHelper.executeSqlUnlocked("UPDATE migration_pending_copies SET lastMissingPath=? WHERE itemId=? AND id=?",
        [missing ? source.filePath : '', source.id, row.id])
      return false
    })
  }

  // Includes trash: an old relative path cannot be interpreted against the
  // next library root, even if the article is restored much later.
  static async legacyStoragePaths(): Promise<Map<number, string>> {
    const paths: Map<number, string> = new Map<number, string>()
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT i.id,i.filePath FROM local_articles i WHERE i.filePath!='' AND NOT EXISTS " +
      "(SELECT 1 FROM attachments a WHERE a.itemId=i.id AND a.isPrimary=1)")
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        paths.set(DBHelper.safeGetLong(rows, 'id'), DBHelper.safeGetString(rows, 'filePath'))
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    return paths
  }

  // Preferences and SQLite have separate durability boundaries. Until the
  // path transaction commits, the previous root owns every relative path.
  static async interruptedStorageSwitch(): Promise<string[]> {
    await DBHelper.prepareMigrationCopies()
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT oldMode,oldUri FROM storage_switch_pending WHERE id=1')
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return []
      return [DBHelper.safeGetString(rows, 'oldMode'), DBHelper.safeGetString(rows, 'oldUri')]
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async finishStorageRecovery(): Promise<void> {
    await DBHelper.safeExecuteSql('DELETE FROM storage_switch_pending WHERE id=1')
  }

  static async retainMigrationFallback(path: string, owner?: Attachment, digest: string = ''): Promise<void> {
    await DBHelper.prepareMigrationCopies()
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      // Reusing a physical name supersedes *all* of its completed unlink
      // receipts. Leave untouched every registration without such proof.
      const physical: string = DBHelper.migrationPhysicalPath(path)
      const retired: string[] = []
      const keys: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        "SELECT path FROM migration_retained_files WHERE id=? COLLATE NOCASE AND itemId=0 AND EXISTS " +
        "(SELECT 1 FROM citeora_app_metadata WHERE metadataKey='pdfRemoved:'||migration_retained_files.path)",
        [DBHelper.migrationStorageOwner(path)])
      try {
        while (DBHelper.safeGoToNextRow(keys)) {
          const key: string = DBHelper.safeGetString(keys, 'path')
          if (physical && DBHelper.migrationPhysicalPath(key) === physical) retired.push(key)
        }
      } finally {
        DBHelper.safeClose(keys)
      }
      for (const key of retired) {
        await DBHelper.executeSqlUnlocked('DELETE FROM migration_retained_files WHERE path=? AND itemId=0', [key])
      }
      if (!owner || owner.itemId <= 0 || !/^[a-f0-9]{64}$/.test(digest) ||
        DBHelper.migrationStorageOwner(path) !== owner.id) {
        await DBHelper.retainSourceUnlocked(path, 0)
        return
      }
      await DBHelper.executeSqlUnlocked(
        'INSERT OR IGNORE INTO migration_retained_files(path,id,itemId,duplicateOwner,duplicateDigest) VALUES(?,?,0,?,?)',
        [path, owner.id, owner.itemId, digest])
    })
  }

  private static readonly recoveryOwnerSql: string =
    'SELECT 1 FROM attachments WHERE id=? AND itemId=? AND fileName=? AND relativePath=? ' +
    'AND fileSize=? AND createdTime=? AND isPrimary=? AND promotionDigest=?'

  private static recoveryOwnerArgs(owner: Attachment): Array<string | number> {
    return [owner.id, owner.itemId, owner.fileName, owner.relativePath, owner.fileSize, owner.createdTime,
      owner.isPrimary ? 1 : 0, owner.promotionDigest ?? '']
  }

  private static removedDuplicateProof(owner: Attachment, digest: string): string {
    return JSON.stringify(DBHelper.recoveryOwnerArgs(owner).concat([digest]))
  }

  // Persist the completed filesystem action separately from the transaction
  // which releases the journal. Missing files alone do not prove an unlink.
  static async recordRemovedDuplicate(owner: Attachment, digest: string, paths: string[],
    absent: () => boolean): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const current: Map<string, string> = await DBHelper.retainedDuplicates(owner)
      const proof: string = DBHelper.removedDuplicateProof(owner, digest)
      for (const path of paths) {
        if (!digest || current.get(path) !== digest) throw new Error('Recovery ownership changed')
        await DBHelper.executeSqlUnlocked(
          'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
          ['pdfRemoved:' + path, proof])
      }
      if (!absent()) throw new Error('Recovery file reappeared')
    })
  }

  static async retainedDuplicates(owner: Attachment, ownedKeys?: Set<string>,
    removedKeys?: Set<string>): Promise<Map<string, string>> {
    const records: Map<string, string> = new Map<string, string>()
    if (owner.itemId <= 0 || DBHelper.migrationStore !== DBHelper.store || !DBHelper.store) return records
    // A changed owner invalidates the digest, but must not hide a conflict
    // and make an existing staging file look like a new, ordinary import.
    // Keep foreign/unowned aliases visible as conflicts. Only the exact
    // owner can contribute a digest to a group of equivalent paths.
    const identity: Array<string | number> = [owner.id, owner.itemId]
    const args: Array<string | number> = identity.concat(DBHelper.recoveryOwnerArgs(owner))
    args.push(owner.id)
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT path,id,itemId,duplicateOwner,(SELECT metadataValue FROM citeora_app_metadata " +
      "WHERE metadataKey='pdfRemoved:'||migration_retained_files.path) AS removedProof," +
      'CASE WHEN id=? AND itemId=0 AND duplicateOwner=? AND EXISTS (' +
      DBHelper.recoveryOwnerSql + ") THEN duplicateDigest ELSE '' END AS duplicateDigest " +
      'FROM migration_retained_files WHERE id=? COLLATE NOCASE', args)
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const path: string = DBHelper.safeGetString(rows, 'path')
        const digest: string = DBHelper.safeGetString(rows, 'duplicateDigest')
        records.set(path, digest)
        if (removedKeys && digest &&
          DBHelper.safeGetString(rows, 'removedProof') === DBHelper.removedDuplicateProof(owner, digest)) {
          removedKeys.add(path)
        }
        if (ownedKeys && DBHelper.safeGetString(rows, 'id') === owner.id &&
          DBHelper.safeGetLong(rows, 'itemId', -1) === 0 &&
          DBHelper.safeGetLong(rows, 'duplicateOwner') === owner.itemId) ownedKeys.add(path)
      }
      return records
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async retainedMigrationPath(path: string, fallbackOnly: boolean = false): Promise<boolean> {
    await DBHelper.prepareMigrationCopies()
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT 1 FROM migration_retained_files WHERE path=? COLLATE NOCASE' +
      (fallbackOnly ? ' AND itemId=0' : '') + ' LIMIT 1', [path])
    try {
      return DBHelper.safeGoToNextRow(rows)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async releaseMigrationFallback(path: string, owner?: Attachment,
    digest: string = '', aliases: string[] = [], validate?: () => boolean,
    requireRemoval: boolean = false): Promise<void> {
    if (!owner) {
      await DBHelper.safeExecuteSql('DELETE FROM migration_retained_files WHERE path=? AND itemId=0', [path])
      return
    }
    const row: Attachment = owner
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const removed: Set<string> = new Set<string>()
      const current: Map<string, string> = await DBHelper.retainedDuplicates(row, undefined, removed)
      const paths: string[] = [path, ...aliases]
      for (const key of paths) {
        if (!digest || current.get(key) !== digest || (requireRemoval && !removed.has(key))) {
          throw new Error('Recovery ownership changed')
        }
      }
      for (const key of paths) {
        await DBHelper.executeSqlUnlocked('DELETE FROM migration_retained_files WHERE path=? AND itemId=0 ' +
          'AND id=? AND duplicateOwner=? AND duplicateDigest=?', [key, row.id, row.itemId, digest])
      }
      if (validate && !validate()) throw new Error('Recovery path changed during release')
    })
  }

  // The final digest can yield for a large PDF. Detect any intervening
  // writer without holding up imports or reads for the duration of the hash.
  static async migrationWriteGuard(): Promise<() => boolean> {
    const pending: Promise<void> = DBHelper.writeQueue
    // A write already queued could still commit without changing the
    // queue identity. Only accept a tail that is already settled, without
    // awaiting a writer which might itself be waiting for publication.
    let settled: boolean = false
    pending.then((): void => { settled = true })
    await Promise.resolve()
    const idle: boolean = settled
    return (): boolean => idle && DBHelper.writeQueue === pending
  }

  // Keep the writer from admitting another import between the final
  // snapshot check and the preference flush. A failed flush must roll back
  // the new legacy paths along with their corresponding retry pointers.
  static async commitStorageSwitch(previous: Map<number, string>, next: Map<number, string>,
    retained: Map<number, string>, oldMode: string, oldUri: string, commit: () => Promise<void>,
    stagedLegacy: string[] = []): Promise<void> {
    await DBHelper.prepareMigrationCopies()
    // Autocommit before either setting can change. Clearing this row is
    // atomic with the article updates, even after a process interruption.
    await DBHelper.safeExecuteSql('INSERT INTO storage_switch_pending(id,oldMode,oldUri) VALUES(1,?,?)',
      [oldMode, oldUri])
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const current: Map<number, string> = await DBHelper.legacyStoragePaths()
      if (current.size !== previous.size) throw new Error('Legacy attachment list changed')
      for (const id of current.keys()) {
        const path: string = current.get(id) ?? ''
        if (previous.get(id) !== path) throw new Error('Legacy attachment changed')
        const target: string | undefined = next.get(id)
        if (target === undefined) continue
        await DBHelper.retainSourceUnlocked(retained.get(id) ?? '', id)
        await DBHelper.executeSqlUnlocked("UPDATE migration_pending_copies SET sourcePath=?,lastMissingPath='' " +
          "WHERE itemId=? AND sourcePath=?", [target, id, path])
        await DBHelper.executeSqlUnlocked("UPDATE migration_recoveries SET sourcePath=? WHERE itemId=? AND sourcePath=?",
          [target, id, path])
        await DBHelper.executeSqlUnlocked("UPDATE local_articles SET filePath=? WHERE id=? AND filePath=?",
          [target, id, path])
      }
      await commit()
      // A committed article now owns these files. If the process stops
      // earlier, the pre-copy reservations survive the transaction rollback.
      for (const path of stagedLegacy) {
        await DBHelper.executeSqlUnlocked('DELETE FROM migration_retained_files WHERE path=? AND itemId=0', [path])
      }
      await DBHelper.executeSqlUnlocked('DELETE FROM storage_switch_pending WHERE id=1')
    })
  }

  static async hasPendingMigration(): Promise<boolean> {
    await DBHelper.prepareMigrationCopies()
    // A row already in trash during the initial run has no retry journal.
    // Once restored it is a candidate until it has a primary attachment.
    // Do not repeatedly migrate pointers reserved for manual recovery.
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT 1 FROM (SELECT itemId FROM migration_pending_copies UNION ALL SELECT itemId FROM migration_recoveries) p " +
      "JOIN local_articles i ON p.itemId=i.id " +
      "WHERE i.deletedAt=0 AND i.filePath!='' AND COALESCE(i.fileType,'')!='pdf-fragment-known' " +
      "UNION ALL SELECT 1 FROM local_articles i WHERE i.deletedAt=0 AND i.filePath!='' " +
      "AND COALESCE(i.fileType,'') NOT IN ('pdf-fragment','pdf-fragment-known') AND NOT EXISTS " +
      "(SELECT 1 FROM attachments a WHERE a.itemId=i.id AND a.isPrimary=1) LIMIT 1")
    try {
      return DBHelper.safeGoToNextRow(rows)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  // Keep the original root identity even if a different library has the
  // same relative name. Pre-upgrade records have no trusted absolute path.
  private static async archiveMigrationCopyUnlocked(itemId: number): Promise<void> {
    await DBHelper.executeSqlUnlocked("INSERT OR IGNORE INTO migration_retained_files(path,id,itemId) " +
      "SELECT COALESCE(NULLIF(copyPath,''),relativePath),id,itemId FROM migration_pending_copies WHERE itemId=?", [itemId])
    await DBHelper.executeSqlUnlocked("DELETE FROM migration_pending_copies WHERE itemId=?", [itemId])
  }

  static async archiveMigrationCopy(itemId: number): Promise<void> {
    await DBHelper.runTransaction<void>((): Promise<void> => DBHelper.archiveMigrationCopyUnlocked(itemId))
  }

  static async migrationCopyPath(row: Attachment): Promise<string> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT copyPath FROM migration_pending_copies WHERE itemId=? AND id=? UNION ALL " +
      "SELECT copyPath FROM migration_recoveries WHERE itemId=? AND id=?", [row.itemId, row.id, row.itemId, row.id])
    try {
      if (!DBHelper.safeGoToNextRow(rows)) throw new Error('Pending migration changed')
      return DBHelper.safeGetString(rows, 'copyPath')
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async protectedMigrationPaths(): Promise<string[]> {
    const paths: string[] = []
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT filePath AS path FROM local_articles WHERE filePath!=''" +
      (DBHelper.migrationStore === DBHelper.store ? " UNION ALL SELECT path FROM migration_retained_files" : ""))
    try {
      while (DBHelper.safeGoToNextRow(rows)) paths.push(DBHelper.safeGetString(rows, 'path'))
      return paths
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  // Only an untouched, unpublished automatic recovery can be reabsorbed.
  // Independent edits or child rows make it a separate user-owned article.
  private static readonly RETURNING_COPY: string =
    "SELECT r.itemId,r.id,r.fileName,r.relativePath,r.fileSize,r.recoveryId,r.copyPath " +
    "FROM migration_recoveries r JOIN local_articles a ON a.id=r.recoveryId " +
    "WHERE r.itemId=? AND r.sourcePath=? AND a.filePath=r.relativePath AND a.fileType='pdf-fragment-known' AND a.deletedAt=0 " +
    "AND NOT EXISTS (SELECT 1 FROM attachments WHERE itemId=a.id OR id=r.id COLLATE NOCASE) " +
    "AND NOT EXISTS (SELECT 1 FROM notes WHERE articleId=a.id) " +
    "AND NOT EXISTS (SELECT 1 FROM pdf_annotations WHERE articleId=a.id) " +
    "AND NOT EXISTS (SELECT 1 FROM pdf_reading_states WHERE articleId=a.id) " +
    "AND NOT EXISTS (SELECT 1 FROM ai_chats WHERE articleId=a.id) " +
    "AND NOT EXISTS (SELECT 1 FROM article_tags WHERE articleId=a.id) " +
    "AND NOT EXISTS (SELECT 1 FROM collection_articles WHERE articleId=a.id) " +
    "AND NOT EXISTS (SELECT 1 FROM external_managed_paths WHERE itemId=a.id) " +
    "AND NOT EXISTS (SELECT 1 FROM item_sync_keys WHERE itemId=a.id) " +
    "AND NOT EXISTS (SELECT 1 FROM cloud_sync_objects WHERE itemId=a.id) " +
    "AND (SELECT count(*) FROM cloud_sync_events WHERE itemId=a.id)=1 " +
    "AND EXISTS (SELECT 1 FROM cloud_sync_events WHERE itemId=a.id AND operation='create' AND status='pending')"

  static async pendingMigrationCopy(source: LiteratureItem, returning: boolean = false): Promise<Attachment | null> {
    const rows: relationalStore.ResultSet = returning ?
      await DBHelper.safeQuerySql(DBHelper.RETURNING_COPY, [source.id, source.filePath]) :
      await DBHelper.safeQuerySql("SELECT itemId,id,fileName,relativePath,fileSize FROM migration_pending_copies " +
        "WHERE itemId=?", [source.id])
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return null
      const saved: Attachment = new Attachment()
      saved.id = DBHelper.safeGetString(rows, 'id')
      saved.itemId = DBHelper.safeGetLong(rows, 'itemId')
      saved.fileName = DBHelper.safeGetString(rows, 'fileName')
      saved.relativePath = DBHelper.safeGetString(rows, 'relativePath')
      saved.fileSize = DBHelper.safeGetLong(rows, 'fileSize')
      saved.mimeType = 'application/pdf'
      saved.isPrimary = true
      return saved
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async rememberMigrationCopy(source: LiteratureItem, row: Attachment, path: string): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      await DBHelper.archiveMigrationCopyUnlocked(source.id)
      await DBHelper.executeSqlUnlocked(
        "INSERT INTO migration_pending_copies(itemId,sourcePath,id,fileName,relativePath,fileSize,copyPath) " +
        "VALUES(?,?,?,?,?,?,?)", [source.id, source.filePath, row.id, row.fileName, row.relativePath, row.fileSize, path])
      const owner: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        "SELECT 1 FROM local_articles WHERE id=? AND filePath!=''", [source.id])
      let exists: boolean = false
      try {
        exists = DBHelper.safeGoToNextRow(owner)
      } finally {
        DBHelper.safeClose(owner)
      }
      if (!exists) await DBHelper.archiveMigrationCopyUnlocked(source.id)
    })
  }

  // A retry can find a different source or an edited copy. Keep the latter
  // visible for manual recovery and release the retry slot atomically.
  static async releaseMigrationCopy(row: Attachment, preserve: boolean, missingSource: string = ''): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const path: string = missingSource ? await DBHelper.migrationCopyPath(row) : ''
      if (preserve) {
        await DBHelper.executeSqlUnlocked("INSERT OR IGNORE INTO migration_retained_files(path,id,itemId) " +
          "SELECT copyPath,id,itemId FROM migration_pending_copies WHERE itemId=? AND id=? AND copyPath!=''",
          [row.itemId, row.id])
      }
      const owner: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('migration_pending_copies')
      owner.equalTo('itemId', row.itemId).and().equalTo('id', row.id).and().equalTo('relativePath', row.relativePath)
      if (await DBHelper.deleteUnlocked(owner) !== 1) throw new Error('Pending migration changed')
      if (!preserve || await DBHelper.queryAttachmentById(row.id)) return
      const recovery: LiteratureItem = new LiteratureItem()
      recovery.title = '待恢复 - ' + row.fileName + ' [' + row.id + ']'
      recovery.fileType = 'pdf-fragment-known'
      recovery.filePath = row.relativePath
      const recoveryId: number = await DBHelper.insertLiteratureUnlocked(recovery)
      if (missingSource && path) {
        await DBHelper.executeSqlUnlocked("INSERT OR REPLACE INTO migration_recoveries " +
          "(itemId,recoveryId,sourcePath,id,fileName,relativePath,fileSize,copyPath) VALUES(?,?,?,?,?,?,?,?)",
          [row.itemId, recoveryId, missingSource, row.id, row.fileName, row.relativePath, row.fileSize, path])
      }
    })
  }

  private static migrationPhysicalPath(path: string): string {
    // Keep the journal key verbatim, but identify the same physical
    // directory when a provider returns repeated or relative segments.
    let physicalPath: string = path
    if (path.startsWith('file://')) {
      try {
        // Use the same provider-specific mapping as StorageService.uriToPath.
        // In particular file://docs/... can denote the same file as /...
        physicalPath = new fileUri.FileUri(path).path
      } catch (_invalidUri) {
        // A malformed URI cannot establish ownership.
        return ''
      }
    }
    physicalPath = physicalPath.replace(/\\/g, '/')
    const parts: string[] = []
    for (const part of physicalPath.split('/')) {
      if (part === '..') parts.pop()
      else if (part && part !== '.') parts.push(part)
    }
    return (physicalPath.startsWith('/') ? '/' : '') + parts.join('/')
  }

  private static migrationStorageOwner(path: string): string {
    const physical: string = DBHelper.migrationPhysicalPath(path)
    // The chosen external root can itself be nested under Storage/<hex>.
    // Only the exact recovery suffix identifies a staging or trash wrapper.
    const staged: RegExpMatchArray | null = physical
      .match(/(?:^|\/)\.citeora-(?:incoming|trash)\/([a-f0-9]{8})\/[^/]+\.citeora-recovery-\d+-\d+$/i)
    if (staged) return staged[1]
    // HarmonyOS sandbox paths can already contain /data/storage/el2/
    // before the app's own Storage directory.
    const owner: RegExpMatchArray | null = physical
      .match(/(?:^|\/)Storage\/([a-f0-9]{8}|temp_[^/]*|item-\d{8})\/.+$/i)
    return owner ? owner[1] : ''
  }

  private static async retainSourceUnlocked(path: string, itemId: number): Promise<void> {
    if (!path) return
    await DBHelper.executeSqlUnlocked(
      "INSERT OR IGNORE INTO migration_retained_files(path,id,itemId) VALUES(?,?,?)",
      [path, DBHelper.migrationStorageOwner(path), itemId])
  }

  // A separately installed primary proves nothing about the old mirror's
  // bytes. Retain the source before clearing its last live reference.
  static async finishReplacedMigration(source: LiteratureItem, primaryId: string, retainedPath: string): Promise<void> {
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const current: Attachment | null = await DBHelper.queryPrimaryAttachment(source.id)
      if (!current || current.id !== primaryId) throw new Error('Migration primary changed')
      await DBHelper.retainSourceUnlocked(retainedPath, source.id)
      if (await DBHelper.updateUnlocked({ 'filePath': '', 'fileType': 'pdf', 'dateModified': Date.now() },
        DBHelper.legacyOwner(source)) !== 1) throw new Error('Legacy PDF changed during migration')
    })
    await DBHelper.recordCloudSyncEvent(source.id, '', 'update')
  }

  /** Atomic V2 migration commit: attachment ownership, cached flag, and legacy path cleanup. */
  static async commitMigratedAttachment(attachment: Attachment, source: LiteratureItem,
    validate: (finalCheck: boolean) => boolean, retainedPath: string = '', returningPath: string = ''): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const attachmentValues: relationalStore.ValuesBucket = {
      'id': attachment.id,
      'itemId': attachment.itemId,
      'fileName': attachment.fileName,
      'relativePath': attachment.relativePath,
      'fileSize': attachment.fileSize,
      'mimeType': attachment.mimeType,
      'isPrimary': attachment.isPrimary ? 1 : 0,
      'createdTime': attachment.createdTime > 0 ? attachment.createdTime : Date.now()
    }
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      if (source.id !== attachment.itemId || !source.filePath || !attachment.isPrimary ||
        await DBHelper.queryPrimaryAttachment(attachment.itemId) !== null || !validate(false)) {
        throw new Error('Primary attachment changed during migration')
      }
      if (returningPath) {
        const match: relationalStore.ResultSet = await DBHelper.safeQuerySql(
          DBHelper.RETURNING_COPY + ' AND r.id=? AND r.copyPath=?', [source.id, source.filePath, attachment.id, returningPath])
        let recoveryId: number = 0
        try {
          if (DBHelper.safeGoToNextRow(match)) recoveryId = DBHelper.safeGetLong(match, 'recoveryId')
        } finally {
          DBHelper.safeClose(match)
        }
        if (!recoveryId) throw new Error('Migration recovery changed')
        const automatic: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
        automatic.equalTo('id', recoveryId).and().equalTo('fileType', 'pdf-fragment-known')
          .and().equalTo('filePath', attachment.relativePath)
        if (await DBHelper.deleteUnlocked(automatic) !== 1) throw new Error('Migration recovery changed')
        await DBHelper.executeSqlUnlocked('DELETE FROM cloud_sync_events WHERE itemId=?', [recoveryId])
        await DBHelper.executeSqlUnlocked('DELETE FROM migration_retained_files WHERE path=? AND itemId=? AND id=?',
          [returningPath, source.id, attachment.id])
      }
      await DBHelper.insertUnlocked('attachments', attachmentValues, false)
      const articlePredicates: relationalStore.RdbPredicates = DBHelper.legacyOwner(source)
      const articleValues: relationalStore.ValuesBucket = {
        'filePath': '',
        'fileType': 'pdf',
        'dateModified': Date.now(),
        'hasPrimaryAttachment': attachment.isPrimary ? 1 : 0
      }
      await DBHelper.executeSqlUnlocked("DELETE FROM migration_pending_copies WHERE itemId=? AND id=?",
        [source.id, attachment.id])
      await DBHelper.retainSourceUnlocked(retainedPath, source.id)
      if (await DBHelper.updateUnlocked(articleValues, articlePredicates) !== 1 || !validate(true)) {
        throw new Error('Legacy PDF changed during migration')
      }
    })
  }

  // One snapshot for the whole run, including trash, failed copies and
  // secondary attachments. Keep the writer queue until cleanup completes.
  static async cleanupMigrationSources(normalize: (path: string) => string,
    cleanup: (references: Set<string>, primaries: Map<number, string>,
      forget: (path: string) => Promise<void>) => Promise<void>): Promise<void> {
    await DBHelper.runSerializedWrite<void>(async (): Promise<void> => {
      const references: Set<string> = new Set<string>()
      const primaries: Map<number, string> = new Map<number, string>()
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        "SELECT filePath AS path, id AS itemId, '' AS attachmentId, 0 AS isPrimary FROM local_articles " +
        "WHERE filePath != '' UNION ALL SELECT relativePath,itemId,id,isPrimary FROM attachments " +
        "UNION ALL SELECT relativePath,itemId,id,0 FROM migration_pending_copies")
      try {
        while (DBHelper.safeGoToNextRow(rows)) {
          const path: string = DBHelper.safeGetString(rows, 'path')
          const key: string = normalize(path)
          if (!key) return
          references.add(key)
          if (DBHelper.safeGetLong(rows, 'isPrimary') === 1) {
            const itemId: number = DBHelper.safeGetLong(rows, 'itemId')
            primaries.set(itemId, DBHelper.safeGetString(rows, 'attachmentId') + '/' + path)
          }
        }
      } finally {
        DBHelper.safeClose(rows)
      }
      // The first owner reserves a shared path. Its final verified unlink
      // can be performed by a different owner in a later migration.
      await cleanup(references, primaries, async (path: string): Promise<void> => {
        await DBHelper.executeSqlUnlocked('DELETE FROM migration_retained_files WHERE path=?', [path])
      })
    })
  }

  // Promote a verified duplicate (or undo that promotion) without replacing
  // a primary another writer selected after the archive was read.
  static async setImportedPrimary(row: Attachment, promote: boolean, digest: string,
    undoEventId: number = 0): Promise<number> {
    let eventId: number = 0
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const primary: Attachment | null = await DBHelper.queryPrimaryAttachment(row.itemId)
      if (promote ? primary !== null : primary?.id !== row.id) {
        throw new Error('Primary attachment changed during import')
      }
      const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
      where.equalTo('id', row.id).and().equalTo('itemId', row.itemId).and().equalTo('fileName', row.fileName)
        .and().equalTo('createdTime', row.createdTime).and().equalTo('isPrimary', promote ? 0 : 1)
      if (promote) where.and().equalTo('relativePath', row.relativePath)
      else where.and().equalTo('promotionDigest', digest)
      const owner: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
      owner.equalTo('id', row.itemId).and().equalTo('deletedAt', 0)
      const value: number = promote ? 1 : 0
      if (!/^[a-f0-9]{64}$/.test(digest) ||
        await DBHelper.updateUnlocked({ 'isPrimary': value, 'promotionDigest': promote ? digest : '' }, where) !== 1 ||
        await DBHelper.updateUnlocked({ 'hasPrimaryAttachment': value }, owner) !== 1) {
        throw new Error('Attachment changed during import')
      }
      if (promote) {
        const now: number = Date.now()
        eventId = await DBHelper.insertUnlocked('cloud_sync_events', {
          'itemId': row.itemId, 'attachmentId': row.id, 'operation': 'update',
          'revision': now, 'createdAt': now, 'status': 'pending'
        }, false)
        if (eventId <= 0) throw new Error('Failed to record attachment promotion')
      } else {
        await DBHelper.executeSqlUnlocked(
          "DELETE FROM cloud_sync_events WHERE id=? AND itemId=? AND attachmentId=? AND operation='update' AND status='pending'",
          [undoEventId, row.itemId, row.id])
      }
    })
    if (promote) DBHelper.notifyCommittedImport()
    return eventId
  }

  // Only a verified copy of the current local primary can advance its pin.
  // A concurrent replacement or demotion must invalidate the backup attempt.
  static async refreshBackupDigests(pins: Map<Attachment, string>,
    sizes: Map<Attachment, number> = new Map<Attachment, number>()): Promise<void> {
    if (pins.size === 0 && sizes.size === 0) return
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      for (const row of Array.from(pins.keys())) {
        if (!row.promotionDigest) {
          // Unpinned originals carry a revision history, never a new pin.
          const change: string[] = (pins.get(row) ?? '').split('\n')
          const history: string = change[1] ?? ''
          const identity: string = 'row:' + row.itemId + ':' + row.id + ':' + (row.createdTime ?? 0)
          const current: string = await DBHelper.pdfRevisionEnds(identity)
          // A -> B -> A has the same digest but a different confirmation.
          // Keep the counter separate so older versions can read the proof.
          const generation: string = await DBHelper.pdfRevisionEnds('generation:' + identity)
          if (current !== history && (current !== change[0] || generation !== change[2])) {
            throw new Error('PDF history changed during backup')
          }
          const nextGeneration: number = Number(generation) + 1
          if (!row.isPrimary || change.length !== 3 || !Number.isSafeInteger(nextGeneration) ||
            !history || !history.split(',').every((part: string): boolean =>
            /^[0-9]+(:[a-f0-9]{64})?$/.test(part)) ||
            await DBHelper.updateUnlocked({ 'fileSize': row.fileSize }, DBHelper.verifiedAttachmentPredicate(row, '')) !== 1) {
            throw new Error('Attachment changed during backup')
          }
          const key: string = 'pdfRevisions:' + identity
          await DBHelper.executeSqlUnlocked(
            'INSERT OR REPLACE INTO citeora_app_metadata (metadataKey, metadataValue) VALUES (?, ?), (?, ?)',
            [key, history, 'pdfRevisions:generation:' + identity, nextGeneration.toString()])
          continue
        }
        const receipt: string[] = (pins.get(row) ?? '').split('\n')
        if (receipt.length === 1) {
          await DBHelper.updateVerifiedDigestUnlocked(row, receipt[0], row.promotionDigest)
          continue
        }
        const key: string = 'generation:row:' + row.itemId + ':' + row.id + ':' + (row.createdTime ?? 0)
        const generation: string = await DBHelper.pdfRevisionEnds(key)
        const next: number = Number(generation) + 1
        if (receipt.length !== 3 || receipt[0] !== row.promotionDigest || !Number.isSafeInteger(next) ||
          (generation !== receipt[2] && receipt[0] !== receipt[1])) {
          throw new Error('PDF history changed during backup')
        }
        await DBHelper.updateVerifiedDigestUnlocked(row, receipt[1], receipt[0])
        await DBHelper.executeSqlUnlocked(
          'INSERT OR REPLACE INTO citeora_app_metadata (metadataKey, metadataValue) VALUES (?, ?)',
          ['pdfRevisions:' + key, next.toString()])
      }
      // Reconcile edited sizes only after a verified backup commits. A later
      // restore can then require the exact size without accepting stale data.
      for (const row of Array.from(sizes.keys())) {
        const size: number = sizes.get(row) ?? 0
        const receipt: string[] = (pins.get(row) ?? row.promotionDigest ?? '').split('\n')
        const where: relationalStore.RdbPredicates = DBHelper.verifiedAttachmentPredicate(row,
          row.promotionDigest ? (receipt[1] ?? receipt[0]) : '')
        if (!Number.isSafeInteger(size) || size <= 100 || size === row.fileSize ||
          await DBHelper.updateUnlocked({ 'fileSize': size }, where) !== 1) {
          throw new Error('Attachment changed during backup')
        }
      }
    })
  }

  private static verifiedAttachmentPredicate(row: Attachment, previous: string): relationalStore.RdbPredicates {
    const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
    where.equalTo('id', row.id).and().equalTo('itemId', row.itemId).and().equalTo('fileName', row.fileName)
      .and().equalTo('isPrimary', row.isPrimary ? 1 : 0).and().equalTo('fileSize', row.fileSize)
      .and().equalTo('relativePath', row.relativePath).and().equalTo('createdTime', row.createdTime)
      .and().equalTo('promotionDigest', previous)
    return where
  }

  private static async updateVerifiedDigestUnlocked(row: Attachment, digest: string, previous: string): Promise<void> {
    if (!row.isPrimary || !/^[a-f0-9]{64}$/.test(digest)) throw new Error('Invalid primary attachment digest')
    const where: relationalStore.RdbPredicates = DBHelper.verifiedAttachmentPredicate(row, previous)
    if (await DBHelper.updateUnlocked({ 'promotionDigest': digest }, where) !== 1) {
      throw new Error('Attachment changed during backup or import')
    }
  }

  static async correctRepairedSize(row: Attachment, expected: number, size: number): Promise<void> {
    const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
    where.equalTo('id', row.id).and().equalTo('itemId', row.itemId).and().equalTo('fileName', row.fileName)
      .and().equalTo('isPrimary', row.isPrimary ? 1 : 0).and().equalTo('fileSize', expected)
    if (await DBHelper.safeUpdate({ 'fileSize': size }, where) !== 1) throw new Error('Attachment changed during repair')
  }

  static async queryAttachmentsByItemId(itemId: number, requireStore: boolean = false): Promise<Array<Attachment>> {
    if (requireStore) DBHelper.requireOwnershipStore()
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
    predicates.equalTo('itemId', itemId)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'itemId', 'fileName', 'relativePath', 'fileSize', 'mimeType', 'isPrimary', 'createdTime', 'promotionDigest'])
    try {
      const results: Array<Attachment> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readAttachmentFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryAttachmentsByItemIds(
    itemIds: Array<number>
  ): Promise<Map<number, Array<Attachment>>> {
    const attachmentsByItem: Map<number, Array<Attachment>> = new Map<number, Array<Attachment>>()
    if (itemIds.length === 0) return attachmentsByItem
    const validIds: Array<number> = DBHelper.validateBatchItemIds(itemIds)
    for (let index: number = 0; index < validIds.length; index++) {
      attachmentsByItem.set(validIds[index], [])
    }
    if (!DBHelper.store || validIds.length === 0) return attachmentsByItem
    const placeholders: string = DBHelper.buildBoundPlaceholders(validIds.length)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id, itemId, fileName, relativePath, fileSize, mimeType, isPrimary, createdTime, promotionDigest ' +
      `FROM attachments WHERE itemId IN (${placeholders}) ` +
      'ORDER BY itemId ASC, isPrimary DESC, createdTime ASC, id ASC',
      DBHelper.createItemIdBindArgs(validIds))
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const itemId: number = DBHelper.safeGetLong(resultSet, 'itemId')
        const attachments: Array<Attachment> | undefined = attachmentsByItem.get(itemId)
        if (attachments !== undefined) {
          attachments.push(DBHelper.readAttachmentFromRow(resultSet))
        }
      }
      return attachmentsByItem
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Diagnostic pages include every live row, independently of cloud probe
   * limits, prior misses and non-primary attachments. Close the RDB cursor
   * before looking up any local files. */
  static async queryLocalPdfStatusPage(afterId: number): Promise<Map<number, Attachment | null>> {
    const page: Map<number, Attachment | null> = new Map<number, Attachment | null>()
    if (!DBHelper.store) return page
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT l.id AS articleId,a.id,a.itemId,a.fileName,a.relativePath,a.fileSize,a.mimeType,' +
      'a.isPrimary,a.createdTime,a.promotionDigest FROM local_articles l LEFT JOIN attachments a ON a.id = ' +
      '(SELECT id FROM attachments WHERE itemId = l.id AND isPrimary = 1 LIMIT 1) ' +
      'WHERE l.deletedAt = 0 AND l.id > ? ORDER BY l.id LIMIT 256', [afterId])
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const id: number = DBHelper.safeGetLong(rows, 'articleId')
        page.set(id, DBHelper.safeGetString(rows, 'id') ? DBHelper.readAttachmentFromRow(rows) : null)
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    return page
  }

  static async queryPrimaryAttachment(itemId: number): Promise<Attachment | null> {
    if (!DBHelper.store) return null
    const sql: string = `SELECT id, itemId, fileName, relativePath, fileSize, mimeType, isPrimary, createdTime, promotionDigest FROM attachments WHERE itemId = ${itemId} AND isPrimary = 1 LIMIT 1`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      let result: Attachment | null = null
      if (DBHelper.safeGoToNextRow(resultSet)) {
        result = DBHelper.readAttachmentFromRow(resultSet)
      }
      return result
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Batch-query item IDs that have at least one primary attachment.
   *  Returns a Set of itemId values. Much faster than N individual queries. */
  static async queryItemIdsWithPrimaryAttachment(): Promise<Set<number>> {
    const result: Set<number> = new Set<number>()
    if (!DBHelper.store) return result
    const sql: string = 'SELECT DISTINCT itemId FROM attachments WHERE isPrimary = 1'
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        result.add(DBHelper.safeGetLongByIndex(resultSet, 0))
      }
    } finally {
      DBHelper.safeClose(resultSet)
    }
    return result
  }

  /** Refresh hasPrimaryAttachment for ALL local_articles from the attachments table.
   *  Call this on explicit user refresh to re-sync the cached flag with actual attachment data. */
  static async refreshAllHasPrimaryAttachment(): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    await DBHelper.safeExecuteSql(DBHelper.PRIMARY_FLAGS)
  }

  /** Minimal id+title pairs for note source badges. */
  static async queryLiteratureTitlesByIds(ids: Array<number>): Promise<Array<Record<string, Object>>> {
    const out: Array<Record<string, Object>> = []
    if (!DBHelper.store || ids.length === 0) return out
    const placeholders: string = ids.map((v: number): string => String(v)).join(',')
    const sql: string = `SELECT id, title FROM local_articles WHERE id IN (${placeholders})`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql)
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const row: Record<string, Object> = {}
        row['id'] = DBHelper.safeGetLong(resultSet, 'id')
        row['title'] = DBHelper.safeGetString(resultSet, 'title')
        out.push(row)
      }
    } finally {
      DBHelper.safeClose(resultSet)
    }
    return out
  }

  /** Set hasPrimaryAttachment for a single article. */
  static async updateHasPrimaryAttachment(itemId: number, hasAttachment: boolean): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', itemId)
    const valueBucket: relationalStore.ValuesBucket = {
      'hasPrimaryAttachment': hasAttachment ? 1 : 0
    }
    await DBHelper.safeUpdate(valueBucket, predicates)
  }

  static async queryAttachmentById(hexId: string, requireStore: boolean = false): Promise<Attachment | null> {
    if (requireStore) DBHelper.requireOwnershipStore()
    if (!DBHelper.store) return null
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
    predicates.equalTo('id', hexId)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'itemId', 'fileName', 'relativePath', 'fileSize', 'mimeType', 'isPrimary', 'createdTime', 'promotionDigest'])
    try {
      let result: Attachment | null = null
      if (DBHelper.safeGoToNextRow(resultSet)) {
        result = DBHelper.readAttachmentFromRow(resultSet)
      }
      return result
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // Per-item ZIP receipts have no attachmentId. Retain an explicit local
  // removal by content, without hiding the owner's other PDF versions.
  private static async rememberRemovedSupplementUnlocked(file: Attachment): Promise<void> {
    const stored = await DBHelper.pdfVersionData(file.itemId, file.id)
    const digest = stored?.digest || file.promotionDigest || ''
    if (!/^[a-f0-9]{64}$/.test(digest) || (file.promotionDigest && file.promotionDigest !== digest)) return
    const prefix = 'pdfVersion:' + file.itemId + ':'
    const key = prefix + 'pending:' + digest
    const raw = await DBHelper.archiveHint(key)
    const pending = raw ? JSON.parse(raw) as PendingCloudPdf : undefined
    // A promised original or a distinct primary offer has its own protection.
    if (pending && (pending.digest !== digest || pending.preservedPdfProof ||
      (pending.cloud && !pending.supplement))) return
    const marks = stored?.marks
    const reading = stored?.reading
    const history: PdfVersionData = {
      archive: stored?.archive ?? pending?.archive ?? false, digest: digest, cloud: false, removedSupplement: true,
      marks: pending?.marks && (!marks || pending.marks.modifiedTime > marks.modifiedTime) ? pending.marks : marks ?? null,
      reading: pending?.reading && (!reading || pending.reading.lastReadTime > reading.lastReadTime) ?
        pending.reading : reading ?? null
    }
    await DBHelper.executeSqlUnlocked('INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
      [key, JSON.stringify(history)])
    if (stored) await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', [prefix + file.id])
  }

  static async deleteAttachment(hexId: string, touch: boolean = true, expected?: Attachment): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const changed: boolean = await DBHelper.runTransaction<boolean>(async (): Promise<boolean> => {
      const attachment: Attachment | null = await DBHelper.queryAttachmentById(hexId, true)
      if (attachment === null) return false
      // Import rollback must not remove a replacement that reused the ID.
      if (expected && (attachment.itemId !== expected.itemId || attachment.createdTime !== expected.createdTime ||
        attachment.relativePath !== expected.relativePath || attachment.fileName !== expected.fileName ||
        attachment.fileSize !== expected.fileSize || attachment.isPrimary !== expected.isPrimary ||
        attachment.promotionDigest !== expected.promotionDigest)) throw new Error('Attachment changed during rollback')
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
      predicates.equalTo('id', hexId)
      if (await DBHelper.deleteUnlocked(predicates) !== 1) {
        if (expected) throw new Error('Attachment removal not confirmed')
        return false
      }
      const itemId: number = attachment.itemId
      const now: number = Date.now()
      const where: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
      where.equalTo('id', itemId)
      const remaining: Attachment | null = await DBHelper.queryPrimaryAttachment(itemId)
      const values: relationalStore.ValuesBucket = { 'hasPrimaryAttachment': remaining !== null ? 1 : 0 }
      await DBHelper.updateUnlocked(values, where)
      if (touch) {
        if (!attachment.isPrimary) await DBHelper.rememberRemovedSupplementUnlocked(attachment)
        await DBHelper.insertCloudTombstonesUnlocked(itemId, hexId, now)
        await DBHelper.insertCloudEventUnlocked(itemId, hexId, 'delete', now)
      } else {
        // Rollback of an imported attachment must leave earlier article edits pending.
        await DBHelper.executeSqlUnlocked(
          "DELETE FROM cloud_sync_events WHERE itemId = ? AND attachmentId = ? AND operation = 'create' AND status = 'pending'",
          [itemId, hexId])
      }
      return touch
    })
    if (changed) DBHelper.notifyCommittedImport()
  }

  static async updateAttachmentFileSize(hexId: string, fileSize: number): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
    predicates.equalTo('id', hexId)
    const valueBucket: relationalStore.ValuesBucket = {
      'fileSize': fileSize
    }
    return await DBHelper.safeUpdate(valueBucket, predicates)
  }

  static async updateAttachmentRelativePath(hexId: string, relativePath: string): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
    predicates.equalTo('id', hexId)
    const valueBucket: relationalStore.ValuesBucket = {
      'relativePath': relativePath
    }
    return await DBHelper.safeUpdate(valueBucket, predicates)
  }

  static async deleteAttachmentsByItemId(itemId: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
    predicates.equalTo('itemId', itemId)
    await DBHelper.safeDelete(predicates)
    // No attachments left for this item
    await DBHelper.updateHasPrimaryAttachment(itemId, false)
    await DBHelper.touchLiteratureItemForSync(itemId, '', 'delete')
  }

  static async queryAllAttachments(): Promise<Array<Attachment>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'itemId', 'fileName', 'relativePath', 'fileSize', 'mimeType', 'isPrimary', 'createdTime', 'promotionDigest'])
    try {
      const results: Array<Attachment> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readAttachmentFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryAllAttachmentsPage(offset: number, limit: number): Promise<Array<Attachment>> {
    if (!DBHelper.store) return []
    const safeOffset: number = Math.max(0, Math.floor(offset))
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
    predicates.orderByAsc('id').limitAs(safeLimit)
    if (safeOffset > 0) predicates.offsetAs(safeOffset)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'itemId', 'fileName', 'relativePath', 'fileSize', 'mimeType', 'isPrimary', 'createdTime', 'promotionDigest'])
    try {
      const results: Array<Attachment> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readAttachmentFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryAllAttachmentsAfterId(afterId: string, limit: number): Promise<Array<Attachment>> {
    if (!DBHelper.store) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id, itemId, fileName, relativePath, fileSize, mimeType, isPrimary, createdTime, promotionDigest ' +
      'FROM attachments WHERE id > ? ORDER BY id ASC LIMIT ?', [afterId, safeLimit])
    try {
      const results: Array<Attachment> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        results.push(DBHelper.readAttachmentFromRow(resultSet))
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Lightweight owner lookup used by storage migration; value is deletedAt. */
  static async queryLiteratureItemDeletionStates(): Promise<Map<number, number>> {
    const states: Map<number, number> = new Map<number, number>()
    if (!DBHelper.store) return states
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id, deletedAt FROM local_articles')
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        states.set(DBHelper.safeGetLong(resultSet, 'id'), DBHelper.safeGetLong(resultSet, 'deletedAt'))
      }
      return states
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  // ---------- cloud synchronization bookkeeping ----------

  static async queryCloudSyncObjectPaths(): Promise<Array<string>> {
    const paths: Array<string> = []
    if (!DBHelper.store) return paths
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      // Rebuild must retire staged mirror files too. They may outlive a
      // timeout even though the compatibility index was never published.
      "SELECT remotePath FROM cloud_sync_objects WHERE syncState = 'synced' OR " +
      "(syncState IN ('staged','pending') AND attachmentId <> '') ORDER BY remotePath ASC", [])
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const remotePath: string = DBHelper.safeGetString(resultSet, 'remotePath')
        if (remotePath.length > 0) paths.push(remotePath)
      }
      return paths
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryCloudSyncObjects(): Promise<Array<CloudSyncObjectRecord>> {
    const records: Array<CloudSyncObjectRecord> = []
    if (!DBHelper.store) return records
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT itemId, remotePath FROM cloud_sync_objects ' +
      'WHERE syncState = ? AND itemId > 0 ORDER BY itemId ASC, remotePath ASC', ['synced'])
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const record: CloudSyncObjectRecord = new CloudSyncObjectRecord()
        record.itemId = DBHelper.safeGetLong(resultSet, 'itemId')
        record.remotePath = DBHelper.safeGetString(resultSet, 'remotePath')
        if (record.remotePath.length > 0) records.push(record)
      }
      return records
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** The mirror-tree PDF location recorded for this item (on-demand fetch). */
  static async queryCloudSyncPdfPathByItem(itemId: number, targetPrefix: string, primaryId: string = ''): Promise<string> {
    if (!DBHelper.store || itemId <= 0) return ''
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      // An item may have several independently valid PDFs, including
      // supplements. Never infer the primary from lexicographic path order.
      "SELECT MIN(remotePath) AS remotePath FROM cloud_sync_objects WHERE itemId = ? AND syncState = 'synced' " +
      'AND remotePath LIKE ? AND NOT EXISTS (SELECT 1 FROM cloud_sync_tombstones t ' +
      "WHERE t.objectKey=cloud_sync_objects.objectKey AND (coalesce(t.attachmentId,'')='' " +
      "OR coalesce(cloud_sync_objects.attachmentId,'')='' OR t.attachmentId=cloud_sync_objects.attachmentId)) " +
      'AND NOT EXISTS (SELECT 1 FROM attachments a WHERE a.id=cloud_sync_objects.attachmentId AND a.isPrimary=0) ' +
      (primaryId ? 'AND attachmentId = ? ' : '') +
      'GROUP BY itemId HAVING COUNT(*) = 1', primaryId ? [itemId, targetPrefix + '%.pdf', primaryId] : [itemId, targetPrefix + '%.pdf'])
    try {
      if (!DBHelper.safeGoToNextRow(resultSet)) return ''
      return DBHelper.safeGetString(resultSet, 'remotePath')
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /**
   * The per-item cloud meta artifact location, '' when never uploaded.
   * Backfill uses this to skip the HEAD probe for items already uploaded.
   */
  static async queryCloudSyncMetaPathByItem(itemId: number, targetPrefix: string): Promise<string> {
    if (!DBHelper.store || itemId <= 0) return ''
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT remotePath FROM cloud_sync_objects WHERE itemId = ? AND syncState = 'synced' " +
      'AND remotePath LIKE ? LIMIT 1', [itemId, targetPrefix + '%objects/meta/%'])
    try {
      if (!DBHelper.safeGoToNextRow(resultSet)) return ''
      return DBHelper.safeGetString(resultSet, 'remotePath')
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** A legacy mirror may predate per-item descriptors. Only use the digest
   * bound to this exact destination, local owner and bibliographic identity. */
  static async queryMirrorDigest(itemId: number, itemKey: string, remotePath: string, primaryId: string = ''): Promise<string> {
    if (!DBHelper.store || itemId <= 0 || !itemKey || !remotePath) return ''
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT sha256 FROM cloud_sync_objects WHERE objectKey = ? AND remotePath = ? ' +
      'AND itemId = ? AND itemKey = ? AND syncState = ? ' +
      'AND NOT EXISTS (SELECT 1 FROM cloud_sync_tombstones t WHERE t.objectKey=cloud_sync_objects.objectKey ' +
      "AND (coalesce(t.attachmentId,'')='' OR coalesce(cloud_sync_objects.attachmentId,'')='' " +
      'OR t.attachmentId=cloud_sync_objects.attachmentId)) ' +
      'AND NOT EXISTS (SELECT 1 FROM attachments a WHERE a.id=cloud_sync_objects.attachmentId AND a.isPrimary=0) ' +
      (primaryId ? 'AND attachmentId = ?' : ''),
      primaryId ? [remotePath, remotePath, itemId, itemKey, 'synced', primaryId] :
        [remotePath, remotePath, itemId, itemKey, 'synced'])
    try {
      return DBHelper.safeGoToNextRow(rows) ? DBHelper.safeGetString(rows, 'sha256') : ''
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  // Keep the merge receipt in this library's database, not in account
  // preferences. A restored or replaced database must first pull its own copy.
  static async rememberCloudMerge(scope: string, receipt: string): Promise<void> {
    await DBHelper.safeExecuteSql(
      'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
      ['cloudMerged.v1.' + scope, receipt])
  }

  static async saveCloudAutoHints(scope: string, hints: string): Promise<void> {
    if (!scope) throw new Error('Missing cloud target')
    await DBHelper.safeExecuteSql(
      'INSERT OR REPLACE INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
      ['cloudAuto.v1.' + scope, hints])
  }

  static async cloudEventBoundary(): Promise<number> {
    return DBHelper.readCommittedImport<number>(async (): Promise<number> => {
      DBHelper.requireOwnershipStore()
      const rows = await DBHelper.safeQuerySql("SELECT MAX(id) AS boundary FROM cloud_sync_events WHERE status='pending'")
      try {
        if (!DBHelper.safeGoToNextRow(rows)) throw new Error('Missing cloud event boundary')
        return DBHelper.safeGetLong(rows, 'boundary')
      } finally {
        DBHelper.safeClose(rows)
      }
    })
  }

  /**
   * Keep all reads behind the same write-queue barrier. A later edit must
   * receive a new event ID even if the clock goes back during publication.
   */
  static async cloudAutoWork(scope: string): Promise<CloudAutoWork> {
    return DBHelper.readCommittedImport<CloudAutoWork>(async (): Promise<CloudAutoWork> => {
      DBHelper.requireOwnershipStore()
      if (!scope) throw new Error('Missing cloud target')
      const work = new CloudAutoWork()
      const events = await DBHelper.safeQuerySql(`
        SELECT MAX(e.id) AS boundary,
          COUNT(DISTINCT CASE WHEN e.operation='delete' AND COALESCE(e.attachmentId,'')=''
            AND e.itemId>0 AND (l.id IS NULL OR l.deletedAt>0) THEN e.itemId END) AS removed
        FROM cloud_sync_events e LEFT JOIN local_articles l ON l.id=e.itemId
        WHERE e.status='pending'`)
      try {
        if (!DBHelper.safeGoToNextRow(events)) throw new Error('Missing cloud event boundary')
        work.eventId = DBHelper.safeGetLong(events, 'boundary')
        work.hasChanges = work.eventId > 0
        work.deleted = DBHelper.safeGetLong(events, 'removed')
      } finally {
        DBHelper.safeClose(events)
      }
      await DBHelper.collectLocalCloudWork(scope, work)
      await DBHelper.collectRemoteCloudWork(scope, work)
      return work
    })
  }

  // Selection and partial acknowledgment must agree about what a file upload covers.
  private static readonly CLOUD_FILE_EVENT_SQL: string =
    "(operation='restore' OR (COALESCE(attachmentId,'')<>'' AND operation IN ('create','delete','update')))"

  private static async collectLocalCloudWork(scope: string, work: CloudAutoWork): Promise<void> {
    const prefix = scope + 'attachments/'
    // The mount validator alone cannot prove a Huawei upload. Older rows
    // without a whole-ZIP digest must go through the normal merge again.
    const proof = scope.startsWith('huawei|') ?
      "length(sha256)=129 AND substr(sha256,65,1)=':' AND substr(sha256,66) NOT GLOB '*[^a-f0-9]*'" :
      'length(sha256)=64'
    const rows = await DBHelper.safeQuerySql(`
      WITH changes AS (
        SELECT itemId,
          MAX(${DBHelper.CLOUD_FILE_EVENT_SQL}) AS files,
          MAX(COALESCE(attachmentId,'')='' AND operation IN ('create','update')) AS identityChanged
        FROM cloud_sync_events WHERE status='pending' AND id<=? GROUP BY itemId
      ), packages AS (
        SELECT itemId, itemKey, syncState, sha256, etag, substr(remotePath,length(?)+1) AS name
        FROM cloud_sync_objects WHERE remotePath>=? AND remotePath<? AND objectKey=remotePath
          AND COALESCE(attachmentId,'')='' AND itemId>0
      ), receipts AS (
        SELECT itemId, MAX(syncState IN ('staged','pending')) AS unfinished,
          MAX(syncState='synced' AND length(itemKey)>0 AND length(etag)>2 AND etag GLOB '"*"'
            AND instr(etag,char(0))=0
            AND substr(etag,2,length(etag)-2) NOT GLOB ('*["' || char(1) || '-' || char(32) || char(127) || ']*')
            AND substr(sha256,1,64) NOT GLOB '*[^a-f0-9]*' AND ` + proof + `) AS confirmed
        FROM packages WHERE substr(name,-4)='.zip' AND (
          (length(name)=20 AND substr(name,1,16) NOT GLOB '*[^a-f0-9]*') OR
          (length(name)=78 AND substr(name,1,10)='preserved-' AND substr(name,11,64) NOT GLOB '*[^a-f0-9]*'))
        GROUP BY itemId
      )
      SELECT a.itemId, COALESCE(r.confirmed,0)=0 OR r.unfinished OR c.files AS needsUpload
      FROM (SELECT DISTINCT itemId FROM attachments) a
      JOIN local_articles l ON l.id=a.itemId AND l.deletedAt=0
      LEFT JOIN receipts r ON r.itemId=a.itemId LEFT JOIN changes c ON c.itemId=a.itemId
      WHERE COALESCE(r.confirmed,0)=0 OR r.unfinished OR c.files OR c.identityChanged
      ORDER BY a.itemId`, [work.eventId, prefix, prefix, scope + 'attachments0'])
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const id = DBHelper.safeGetLong(rows, 'itemId')
        if (DBHelper.safeGetLong(rows, 'needsUpload')) work.uploadIds.push(id)
        else work.identityIds.push(id)
      }
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  private static async collectRemoteCloudWork(scope: string, work: CloudAutoWork): Promise<void> {
    // A PDF version can carry old annotations without promising any file.
    // Only a cloud version or an original-copy proof bound to this digest
    // can request a download. Never interpret nested annotation text as a flag.
    const rows = await DBHelper.safeQuerySql(`
      SELECT l.id, m.metadataKey, m.metadataValue,
        EXISTS (SELECT 1 FROM attachments a WHERE a.itemId=l.id) AS localFile
      FROM citeora_app_metadata m JOIN local_articles l ON l.id=CAST(substr(m.metadataKey,12) AS INTEGER)
      WHERE m.metadataKey GLOB 'pdfVersion:*:pending:*' AND l.deletedAt=0
        AND (instr(m.metadataValue,'"cloud"') OR instr(m.metadataValue,'"preservedPdfProof"'))`)
    const missing = new Set<number>()
    const existing = new Set<number>()
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const id = DBHelper.safeGetLong(rows, 'id')
        const key = DBHelper.safeGetString(rows, 'metadataKey')
        const digest = key.slice(-64)
        if (!/^[a-f0-9]{64}$/.test(digest) || key !== 'pdfVersion:' + id + ':pending:' + digest) continue
        const data = JSON.parse(DBHelper.safeGetString(rows, 'metadataValue')) as PendingCloudPdf
        if (!data || data.digest !== digest || (data.cloudTarget && data.cloudTarget !== scope)) continue
        const proof = data.preservedPdfProof ?? ''
        if (data.cloud !== true && !(typeof proof === 'string' && proof.startsWith(digest + ':') &&
          /^[a-f0-9]{64}:[a-f0-9]{64}$/.test(proof))) continue
        if (DBHelper.safeGetLong(rows, 'localFile')) existing.add(id)
        else missing.add(id)
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    // Sort only the IDs. An SQL sort would also spool potentially large annotation payloads.
    work.remoteIds = Array.from(existing).sort((a: number, b: number): number => a - b)
    await DBHelper.excludeDeletedCloudDownloads(missing)
    work.downloadIds = Array.from(missing).sort((a: number, b: number): number => a - b)
  }

  private static async excludeDeletedCloudDownloads(missing: Set<number>): Promise<void> {
    if (!missing.size) return
    // A deletion of the last file has no remaining attachment row and
    // per-item ZIP receipts carry no attachmentId. Keep the local deletion
    // effective beyond event acknowledgment until a later creation or restore.
    // Limit ordinary retries to their own IDs. A large initial queue should
    // still scan the event history once, not once for every batch of 500.
    const candidates: number[] = missing.size <= 500 ? Array.from(missing) : []
    const filter = candidates.length ? 'itemId IN (' + DBHelper.buildBoundPlaceholders(candidates.length) + ') AND ' : ''
    const removed = await DBHelper.safeQuerySql(`
      SELECT itemId FROM cloud_sync_events
      WHERE ${filter}(operation IN ('delete','restore') OR (operation='create' AND COALESCE(attachmentId,'')<>''))
      GROUP BY itemId HAVING MAX(CASE WHEN operation='delete' THEN id ELSE 0 END) >
        MAX(CASE WHEN operation<>'delete' THEN id ELSE 0 END)`, DBHelper.createItemIdBindArgs(candidates))
    try {
      while (DBHelper.safeGoToNextRow(removed)) missing.delete(DBHelper.safeGetLong(removed, 'itemId'))
    } finally {
      DBHelper.safeClose(removed)
    }
  }

  private static cloudCandidateIds(ids: number[]): number[] {
    const valid = new Set<number>()
    for (const id of ids) {
      if (Number.isSafeInteger(id) && id > 0) valid.add(id)
    }
    return Array.from(valid)
  }

  /** Revalidate saved legacy IDs in queue order before probing any cloud files. */
  static async filterLegacyCloudDownloads(ids: number[]): Promise<number[]> {
    const valid = DBHelper.cloudCandidateIds(ids)
    if (!valid.length) return []
    return DBHelper.readCommittedImport<number[]>(async (): Promise<number[]> => {
      DBHelper.requireOwnershipStore()
      const missing = new Set<number>()
      for (let i: number = 0; i < valid.length; i += 500) {
        const batch = valid.slice(i, i + 500)
        const rows = await DBHelper.safeQuerySql(
          'SELECT l.id FROM local_articles l WHERE l.deletedAt=0 AND l.id IN (' +
          DBHelper.buildBoundPlaceholders(batch.length) +
          ') AND NOT EXISTS (SELECT 1 FROM attachments a WHERE a.itemId=l.id)',
          DBHelper.createItemIdBindArgs(batch))
        try {
          while (DBHelper.safeGoToNextRow(rows)) missing.add(DBHelper.safeGetLong(rows, 'id'))
        } finally {
          DBHelper.safeClose(rows)
        }
      }
      await DBHelper.excludeDeletedCloudDownloads(missing)
      return valid.filter((id: number): boolean => missing.has(id))
    })
  }

  static async confirmedZipItems(scope: string): Promise<Set<number>> {
    const confirmed = new Set<number>()
    if (!DBHelper.store) return confirmed
    const prefix = scope + 'attachments/'
    const rows = await DBHelper.safeQuerySql(
      "SELECT DISTINCT z.itemId FROM cloud_sync_objects z WHERE z.syncState='synced' AND z.itemId > 0 " +
      "AND substr(z.remotePath,1,length(?))=? AND z.remotePath LIKE '%.zip' " +
      "AND NOT EXISTS (SELECT 1 FROM cloud_sync_events e WHERE e.status='pending' AND e.itemId=z.itemId) " +
      "AND NOT EXISTS (SELECT 1 FROM cloud_sync_objects p WHERE p.itemId=z.itemId AND " +
      "p.syncState IN ('pending','staged') AND substr(p.remotePath,1,length(?))=?)", [prefix, prefix, prefix, prefix])
    try {
      while (DBHelper.safeGoToNextRow(rows)) confirmed.add(DBHelper.safeGetLong(rows, 'itemId'))
    } finally {
      DBHelper.safeClose(rows)
    }
    return confirmed
  }

  static async queryZipReceipt(objectKey: string, unconfirmed: boolean = false): Promise<CloudSyncObjectRecord | null> {
    if (!DBHelper.store || objectKey.length === 0) return null
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT itemId, itemKey, attachmentId, sha256, etag FROM cloud_sync_objects WHERE objectKey = ? AND ' +
      (unconfirmed ? "syncState IN ('staged','pending')" : "syncState = 'synced'"), [objectKey])
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return null
      const result: CloudSyncObjectRecord = new CloudSyncObjectRecord()
      result.itemId = DBHelper.safeGetLong(rows, 'itemId')
      result.itemKey = DBHelper.safeGetString(rows, 'itemKey')
      result.attachmentId = DBHelper.safeGetString(rows, 'attachmentId')
      result.sha256 = DBHelper.safeGetString(rows, 'sha256')
      result.etag = DBHelper.safeGetString(rows, 'etag')
      return result
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async isCloudSyncObjectCurrent(
    remotePath: string,
    sha256: string,
    revision: number,
    syncState: string = 'synced'
  ): Promise<boolean> {
    if (!DBHelper.store || remotePath.length === 0) return false
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT sha256, revision FROM cloud_sync_objects ' +
      'WHERE remotePath = ? AND syncState = ? LIMIT 1', [remotePath, syncState])
    try {
      if (!DBHelper.safeGoToNextRow(resultSet)) return false
      return DBHelper.safeGetString(resultSet, 'sha256') === sha256 &&
        DBHelper.safeGetLong(resultSet, 'revision') === revision
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async upsertCloudSyncObject(
    objectKey: string,
    itemId: number,
    itemKey: string,
    attachmentId: string,
    localPath: string,
    remotePath: string,
    sha256: string,
    revision: number,
    syncState: string,
    etag: string = ''
  ): Promise<void> {
    if (!DBHelper.store || objectKey.length === 0 || remotePath.length === 0) return
    await DBHelper.safeExecuteSql(
      'INSERT OR REPLACE INTO cloud_sync_objects ' +
      '(objectKey, itemId, itemKey, attachmentId, localPath, remotePath, sha256, etag, revision, syncState, modifiedAt) ' +
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [objectKey, itemId, itemKey, attachmentId, localPath, remotePath, sha256, etag,
        revision, syncState, Date.now()])
  }

  static async deleteCloudSyncObjectByRemotePath(remotePath: string): Promise<void> {
    if (!DBHelper.store || remotePath.length === 0) return
    await DBHelper.safeExecuteSql('DELETE FROM cloud_sync_objects WHERE remotePath = ?', [remotePath])
  }

  /** Mark one cloud object as uploaded-but-unconfirmed (retry next pass). */
  static async markCloudSyncObjectPending(objectKey: string): Promise<void> {
    if (!DBHelper.store || objectKey.length === 0) return
    await DBHelper.safeExecuteSql(
      "UPDATE cloud_sync_objects SET syncState = 'pending', modifiedAt = ? WHERE objectKey = ?",
      [Date.now(), objectKey])
  }

  /** Maintenance affects only the remote destination being reset. */
  static async deleteCloudSyncObjectsForTarget(targetPrefix: string): Promise<void> {
    if (!DBHelper.store || targetPrefix.length === 0) return
    const remove = 'DELETE FROM cloud_sync_objects WHERE substr(remotePath,1,length(?))=?'
    // A legacy database may contain the object index without application metadata.
    const schema = await DBHelper.safeQuerySql(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='citeora_app_metadata'", [])
    let hasMetadata = false
    try {
      hasMetadata = DBHelper.safeGoToNextRow(schema)
    } finally {
      DBHelper.safeClose(schema)
    }
    if (!hasMetadata) {
      await DBHelper.safeExecuteSql(remove, [targetPrefix, targetPrefix])
      return
    }
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      await DBHelper.executeSqlUnlocked(remove, [targetPrefix, targetPrefix])
      await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?',
        ['cloudAuto.v1.' + targetPrefix])
    })
  }

  static validItemOrigin(value: string): boolean {
    return typeof value === 'string' && /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(value)
  }

  // Mirror ownership probes must also recognize differently spelled UUIDs.
  // A case-insensitive lookup returns -1 if two local owners claim the key.
  static async itemBySyncOrigin(origin: string, ignoreCase: boolean = false): Promise<number> {
    if (!DBHelper.store || !DBHelper.validItemOrigin(origin)) return 0
    const collation: string = ignoreCase ? ' COLLATE NOCASE' : ''
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT itemId FROM item_sync_keys WHERE syncKey=?' + collation + ' UNION ' +
      'SELECT CAST(metadataValue AS INTEGER) FROM citeora_app_metadata WHERE metadataKey=?' + collation + ' LIMIT 2',
      [origin, 'archiveOrigin:' + origin])
    try {
      if (!DBHelper.safeGoToNextRow(rows)) return 0
      const id: number = DBHelper.safeGetLong(rows, 'itemId')
      return DBHelper.safeGoToNextRow(rows) ? (ignoreCase ? -1 : 0) : id
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  // Capture aliases in one scan for the whole archive, or just one purge.
  static async itemSyncAliases(itemId: number = 0): Promise<Map<number, string[]>> {
    const result: Map<number, string[]> = new Map<number, string[]>()
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT metadataKey,metadataValue FROM citeora_app_metadata WHERE metadataKey GLOB 'archiveOrigin:*'" +
      (itemId > 0 ? ' AND metadataValue=?' : '') + ' ORDER BY metadataKey', itemId > 0 ? [itemId.toString()] : [])
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        const id: number = Number(DBHelper.safeGetString(rows, 'metadataValue'))
        const key: string = DBHelper.safeGetString(rows, 'metadataKey').substring('archiveOrigin:'.length)
        if (!Number.isSafeInteger(id) || id <= 0 || !DBHelper.validItemOrigin(key)) continue
        const keys: string[] = result.get(id) ?? []
        if (keys.length < 64) keys.push(key)
        result.set(id, keys)
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    return result
  }

  // An apparently empty duplicate may still own a conversation, a
  // previous device binding or a cloud receipt. Never recycle that row.
  static async hasArticleChat(itemId: number): Promise<boolean> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT 1 FROM ai_chats WHERE articleId=? LIMIT 1', [itemId])
    try {
      return DBHelper.safeGoToNextRow(rows)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async hasLocalItemHistory(itemId: number): Promise<boolean> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT 1 WHERE EXISTS (SELECT 1 FROM ai_chats WHERE articleId=?) ' +
      'OR EXISTS (SELECT 1 FROM item_sync_keys WHERE itemId=?) ' +
      'OR EXISTS (SELECT 1 FROM cloud_sync_objects WHERE itemId=?) ' +
      "OR EXISTS (SELECT 1 FROM citeora_app_metadata WHERE metadataKey GLOB 'archiveOrigin:*' AND metadataValue=?)",
      [itemId, itemId, itemId, String(itemId)])
    try {
      return DBHelper.safeGoToNextRow(rows)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  private static artifactCitationHash(item: LiteratureItem): string {
    const fields: string[] = [DBHelper.identityText(item.title ?? ''), String(item.year ?? 0),
      DBHelper.identityText(item.author ?? ''), (item.link ?? '').trim()]
    const citation: string[] = DBHelper.citationFields(item)
    if (citation.some((field: string): boolean => !!field)) fields.push(...citation)
    return Sha256Compat.hashSmallStringSync('meta2:' + JSON.stringify(fields))
  }

  // A UUID-less package may survive the relocation or purge of its owner.
  // Store only the hash of the public citation and the first publishing UUID.
  static async artifactAddressConflict(itemId: number, addressHash: string, origin: string = '',
    revision: string = ''): Promise<boolean> {
    const key: string = 'artifactOwner:' + addressHash
    if (origin && DBHelper.validItemOrigin(origin)) {
      await DBHelper.safeExecuteSql('INSERT OR IGNORE INTO citeora_app_metadata (metadataKey, metadataValue) ' +
        'SELECT ?, ? FROM item_sync_keys WHERE itemId=? AND syncKey=?', [key, origin, itemId, origin])
    }
    const first: string = await DBHelper.archiveHint(key)
    if (first && first !== origin && await DBHelper.itemBySyncOrigin(first) !== itemId) return true
    if (revision && first && origin) {
      if (revision === 'blocked' || revision.startsWith('earlier:')) {
        await DBHelper.safeExecuteSql('UPDATE citeora_app_metadata SET metadataValue=? ' +
          "WHERE metadataKey=? AND metadataValue NOT LIKE 'verified:%' AND " +
          "(?='blocked' OR 'earlier:'||metadataValue=?) AND EXISTS " +
          '(SELECT 1 FROM item_sync_keys WHERE itemId=? AND syncKey=?)',
          [revision, 'artifactFirst:' + addressHash, revision, revision, itemId, origin])
      }
      await DBHelper.safeExecuteSql('INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) ' +
        'SELECT ?, ? FROM item_sync_keys WHERE itemId=? AND syncKey=?',
        ['artifactFirst:' + addressHash, revision, itemId, origin])
    }
    return false
  }

  // A shared public address is unsafe for anonymous legacy packages even
  // after one of its owners disappears. This does not force scoped uploads.
  static async rememberArtifactCollision(itemId: number, peerId: number, newPeer: boolean = false): Promise<void> {
    if (peerId !== itemId) {
      await DBHelper.freezePublicHistory(itemId)
      if (!newPeer) await DBHelper.freezePublicHistory(peerId)
    }
    await DBHelper.safeExecuteSql('INSERT OR IGNORE INTO citeora_app_metadata (metadataKey, metadataValue) ' +
      "SELECT 'artifactCollision:' || id, '1' FROM local_articles WHERE id IN (?,?)", [itemId, peerId])
  }

  static async artifactCollisions(itemId: number = 0): Promise<Set<number>> {
    const ids: Set<number> = new Set<number>()
    const prefix: string = 'artifactCollision:'
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT metadataKey FROM citeora_app_metadata WHERE metadataValue='1' AND " +
      (itemId ? 'metadataKey=?' : 'metadataKey GLOB ?'), [prefix + (itemId ? String(itemId) : '*')])
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        ids.add(Number(DBHelper.safeGetString(rows, 'metadataKey').substring(prefix.length)))
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    return ids
  }

  private static async freezePublicHistory(itemId: number): Promise<void> {
    // Freeze the public history at the transition. A later backup can
    // regenerate scoped variants but cannot infer where old ZIPs were.
    const history: string[] = (await DBHelper.archiveHint('sparseAddress:' + itemId)).split('\n')
      .filter((key: string): boolean => key.startsWith('meta2:') || key.startsWith('sha256:'))
    // A lone key shared by several UUIDs may already represent their
    // scoped copies. Preserve their scoped priority in that ambiguous case.
    if (history.length > 1 || (history.length === 1 && !(await DBHelper.itemSyncAliases(itemId)).has(itemId))) {
      const hashes: string[] = history.map((key: string): string => key.startsWith('sha256:') ?
        key.substring(7) : Sha256Compat.hashSmallStringSync(key))
      await DBHelper.safeExecuteSql("INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) " +
        "SELECT ?,? FROM local_articles WHERE id=? AND NOT EXISTS " +
        "(SELECT 1 FROM citeora_app_metadata WHERE metadataKey IN (?,?))",
        ['priorPublic:' + itemId, hashes.join('\n'), itemId, 'artifactScope:' + itemId, 'artifactCollision:' + itemId])
    }
  }

  static async reserveArtifactScope(itemId: number): Promise<void> {
    await DBHelper.freezePublicHistory(itemId)
    await DBHelper.safeExecuteSql("INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) " +
      "SELECT ?, '1' FROM local_articles WHERE id=?", ['artifactScope:' + itemId, itemId])
  }

  static async hasArtifactScope(itemId: number): Promise<boolean> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT 1 FROM citeora_app_metadata WHERE metadataKey=? AND metadataValue='1'", ['artifactScope:' + itemId])
    try {
      return DBHelper.safeGoToNextRow(rows)
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async rememberSparseStart(itemId: number, address: string): Promise<boolean> {
    return DBHelper.runSerializedWrite<boolean>(async (): Promise<boolean> => {
      const key: string = 'sparseAddress:' + itemId
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey=?', [key])
      let before: string = ''
      try {
        if (DBHelper.safeGoToNextRow(rows)) before = DBHelper.safeGetStringByIndex(rows, 0)
      } finally {
        DBHelper.safeClose(rows)
      }
      const prior: string[] = before ? before.split('\n') : []
      const digest: string = before.includes('sha256:') ? 'sha256:' + Sha256Compat.hashSmallStringSync(address) : ''
      const observed: string[] = prior.filter((hint: string): boolean =>
        !hint.startsWith('alias256:') && hint !== digest && hint !== address)
      if (prior[0] === address || prior[0] === digest) observed.unshift(address)
      else observed.push(address)
      // Keep the first publication, the current one and 31 recent revisions.
      if (observed.length > 33) observed.splice(1, observed.length - 33)
      const history: string = observed.concat(prior.filter((hint: string): boolean => hint.startsWith('alias256:'))).join('\n')
      if (history === before) return false
      await DBHelper.executeSqlUnlocked('INSERT OR REPLACE INTO citeora_app_metadata (metadataKey, metadataValue) ' +
        'SELECT ?, ? FROM local_articles WHERE id=?', [key, history, itemId])
      return !before
    })
  }

  // These are search hints only. Downloads still have to prove ownership.
  static async priorSparseAddresses(itemId: number): Promise<string[]> {
    const addresses: string[] = []
    const receipts: string[] = []
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT metadataValue AS address, 0 AS receipt FROM citeora_app_metadata WHERE metadataKey=? UNION ALL ' +
      'SELECT itemKey AS address, 1 AS receipt FROM (SELECT itemKey FROM (SELECT itemKey, MAX(modifiedAt) AS latest ' +
      "FROM cloud_sync_objects WHERE itemId=? AND itemKey LIKE 'meta2:%' GROUP BY itemKey " +
      'ORDER BY latest DESC, itemKey DESC LIMIT 33) ORDER BY latest, itemKey)',
      ['sparseAddress:' + itemId, itemId])
    try {
      while (DBHelper.safeGoToNextRow(rows)) {
        // JSON keys escape line breaks, so the former single address is
        // also a valid one-line history.
        const values: string[] = DBHelper.safeGetString(rows, 'address').split('\n')
        const bucket: string[] = DBHelper.safeGetLong(rows, 'receipt') ? receipts : addresses
        for (const value of values) {
          if ((value.startsWith('meta2:') || /^(sha256|alias256):[a-f0-9]{64}$/.test(value)) &&
            !bucket.includes(value)) bucket.push(value)
        }
      }
    } finally {
      DBHelper.safeClose(rows)
    }
    // Receipts fill gaps left by older clients. Keep the original address
    // and recent publications ahead of stale receipts when bounding history.
    const extra: string[] = receipts.filter((value: string): boolean => !addresses.includes(value) &&
      (!addresses.some((hint: string): boolean => hint.startsWith('sha256:')) ||
        !addresses.includes('sha256:' + Sha256Compat.hashSmallStringSync(value))))
    addresses.splice(1, 0, ...extra)
    return addresses
  }

  static async itemSyncOrigin(itemId: number): Promise<string> {
    if (!DBHelper.store || itemId <= 0) return ''
    const existing: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT syncKey FROM item_sync_keys WHERE itemId = ? LIMIT 1', [itemId])
    try {
      if (DBHelper.safeGoToNextRow(existing)) {
        return DBHelper.safeGetString(existing, 'syncKey')
      }
    } finally {
      DBHelper.safeClose(existing)
    }
    return ''
  }

  // Only metadata archives carry this stable lineage. File addresses
  // must still work for independently created records on other devices.
  static async ensureItemSyncKey(itemId: number, initialAddress: string = ''): Promise<string> {
    if (!DBHelper.store || itemId <= 0) return ''
    const current: string = await DBHelper.itemSyncOrigin(itemId)
    if (current) return current
    const generated: string = util.generateRandomUUID(true)
    try {
      await DBHelper.safeExecuteSql(
        'INSERT OR IGNORE INTO item_sync_keys (itemId, syncKey) SELECT id,? FROM local_articles WHERE id=?',
        [generated, itemId])
      // Only a freshly allocated UUID establishes an initial address.
      // Existing and imported UUIDs may already have changed citations.
      if (initialAddress) {
        await DBHelper.safeExecuteSql(
          'INSERT OR IGNORE INTO citeora_app_metadata(metadataKey,metadataValue) ' +
          'SELECT ?,? FROM item_sync_keys WHERE itemId=? AND syncKey=?',
          ['artifactInitial:' + generated, initialAddress, itemId, generated])
      }
    } catch (insertError) {
      hilog.warn(DOMAIN, TAG, `ensureItemSyncKey insert failed: ${(insertError as Error).message}`)
    }
    // Re-read: a concurrent writer may have won the INSERT OR IGNORE.
    return DBHelper.itemSyncOrigin(itemId)
  }

  private static async insertCloudTombstonesUnlocked(itemId: number, attachmentId: string, now: number): Promise<void> {
    await DBHelper.executeSqlUnlocked(
      'INSERT OR REPLACE INTO cloud_sync_tombstones ' +
      '(objectKey, itemKey, attachmentId, remotePath, deletedAt, revision, deviceId, acknowledgedAt) ' +
      'SELECT objectKey, itemKey, attachmentId, remotePath, ?, ?, ?, ? FROM cloud_sync_objects ' +
      'WHERE itemId = ? AND (? = ? OR attachmentId = ?)',
      [now, now, '', 0, itemId, attachmentId, '', attachmentId])
  }

  static async recordCloudSyncEvent(
    itemId: number,
    attachmentId: string,
    operation: string,
    transactionClock?: number
  ): Promise<void> {
    if (!DBHelper.store || itemId <= 0) return
    // Transaction callers publish exactly once after their own commit.
    const write = async (): Promise<void> => {
      const now = transactionClock ?? Date.now()
      if (operation === 'delete') {
        await DBHelper.insertCloudTombstonesUnlocked(itemId, attachmentId, now)
      } else if (operation === 'restore') {
        await DBHelper.executeSqlUnlocked(
          'DELETE FROM cloud_sync_tombstones WHERE objectKey IN ' +
          '(SELECT objectKey FROM cloud_sync_objects WHERE itemId = ?)', [itemId])
        const prefix = 'pdfVersion:' + itemId + ':pending:'
        const versions = await DBHelper.legacyReceiptValues(prefix)
        for (const digest of versions.keys()) {
          const raw = versions.get(digest) ?? ''
          if (!raw.includes('"removedSupplement":true')) continue
          const prior = JSON.parse(raw) as PdfVersionData
          if (!prior.removedSupplement || prior.digest !== digest) continue
          if (!prior.cloud && !prior.marks && !prior.reading) {
            await DBHelper.executeSqlUnlocked('DELETE FROM citeora_app_metadata WHERE metadataKey=?', [prefix + digest])
            continue
          }
          prior.removedSupplement = undefined
          await DBHelper.executeSqlUnlocked('UPDATE citeora_app_metadata SET metadataValue=? WHERE metadataKey=?',
            [JSON.stringify(prior), prefix + digest])
        }
      }
      await DBHelper.insertCloudEventUnlocked(itemId, attachmentId, operation, now)
    }
    if (transactionClock !== undefined) {
      await write()
      return
    }
    await DBHelper.runTransaction<void>(write)
    DBHelper.notifyCommittedImport()
  }

  private static async insertCloudEventUnlocked(itemId: number, attachmentId: string,
    operation: string, now: number, revision: number = now): Promise<void> {
    await DBHelper.executeSqlUnlocked(
      'INSERT INTO cloud_sync_events ' +
      '(itemId, itemKey, attachmentId, operation, revision, createdAt, deviceId, status, retryCount) ' +
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [itemId, '', attachmentId, operation, revision, now, '', 'pending', 0])
  }

  private static notifyCloudChange(): void {
    const version: number = AppStorage.get<number>('cloudSyncDataVersion') ?? 0
    AppStorage.setOrCreate<number>('cloudSyncDataVersion', version + 1)
  }

  /** Parent conflicts exclude separate annotation and attachment uploads.
   * Legacy metadata events can include either fields or annotations. */
  static async pendingRestoreBoundary(itemId: number): Promise<number> {
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT MAX(id) AS lastEvent FROM cloud_sync_events WHERE itemId=? AND status='pending' " +
      "AND COALESCE(attachmentId,'')=''", [itemId])
    try {
      return DBHelper.safeGoToNextRow(rows) ? DBHelper.safeGetLong(rows, 'lastEvent') : 0
    } finally {
      DBHelper.safeClose(rows)
    }
  }

  static async hasPendingCloudSyncEventForItem(itemId: number, operation: string = '',
    parentOnly: boolean = false, afterId: number = 0): Promise<boolean> {
    if (!DBHelper.store) return false
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id FROM cloud_sync_events WHERE itemId = ? AND status = ? AND id > ?' +
      (parentOnly ? " AND COALESCE(attachmentId, '') = '' AND operation <> 'annotation'" : '') +
      (operation.length > 0 ? ' AND operation = ?' : '') + ' LIMIT 1',
      operation.length > 0 ? [itemId, 'pending', afterId, operation] : [itemId, 'pending', afterId])
    try {
      return DBHelper.safeGoToNextRow(resultSet)
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async hasPendingCloudSyncEvents(): Promise<boolean> {
    if (!DBHelper.store) return false
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id FROM cloud_sync_events WHERE status = ? LIMIT 1', ['pending'])
    try {
      return DBHelper.safeGoToNextRow(resultSet)
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /**
   * True when uploads of the active provider were written locally but the
   * system/cloud transport never confirmed them ('pending' state). A manual
   * sync must then proceed to the mirror rebuild even when the metadata
   * archive is unchanged, so those files are rewritten and re-confirmed.
   */
  static async hasPendingCloudSyncObjects(huaweiProvider: boolean): Promise<boolean> {
    if (!DBHelper.store) return false
    const pathFilter: string = huaweiProvider ?
      "AND remotePath LIKE 'huawei|%'" : "AND remotePath NOT LIKE 'huawei|%'"
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT objectKey FROM cloud_sync_objects WHERE syncState = 'pending' " +
      pathFilter + ' LIMIT 1')
    try {
      return DBHelper.safeGoToNextRow(resultSet)
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async queryCloudSyncTombstones(): Promise<Array<CloudSyncTombstoneRecord>> {
    const records: Array<CloudSyncTombstoneRecord> = []
    if (!DBHelper.store) return records
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT itemKey, MAX(deletedAt) AS deletedAt FROM cloud_sync_tombstones ' +
      'WHERE itemKey <> ? GROUP BY itemKey ORDER BY deletedAt ASC', [''])
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const record: CloudSyncTombstoneRecord = new CloudSyncTombstoneRecord()
        record.itemKey = DBHelper.safeGetString(resultSet, 'itemKey')
        record.deletedAt = DBHelper.safeGetLong(resultSet, 'deletedAt')
        records.push(record)
      }
      return records
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** The metadata archive can be published even if the later PDF uploads
   * fail. Acknowledge only the revisions present in that exact export. */
  static async completePublishedAnnotations(revisions: Map<number, number>, createdAt: number): Promise<void> {
    if (!DBHelper.store || createdAt <= 0 || revisions.size === 0) return
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const ids: number[] = []
      const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT e.id AS eventId, e.itemId AS itemId, a.modifiedTime AS modifiedTime ' +
        'FROM cloud_sync_events e JOIN pdf_annotations a ON a.articleId = e.itemId ' +
        // An annotation saved after sync started but before export is in
        // this archive too. Only the legacy mixed event needs a time gate.
        "WHERE e.status = 'pending' AND (e.operation = 'annotation' OR " +
        "(e.operation = 'metadata' AND e.createdAt <= ?))", [createdAt])
      try {
        while (DBHelper.safeGoToNextRow(rows)) {
          const id: number = DBHelper.safeGetLong(rows, 'itemId')
          if (revisions.get(id) === DBHelper.safeGetLong(rows, 'modifiedTime')) {
            ids.push(DBHelper.safeGetLong(rows, 'eventId'))
          }
        }
      } finally {
        DBHelper.safeClose(rows)
      }
      for (let i: number = 0; i < ids.length; i += 500) {
        const batch: number[] = ids.slice(i, i + 500)
        await DBHelper.executeSqlUnlocked(
          "UPDATE cloud_sync_events SET status = 'completed' WHERE id IN (" +
          DBHelper.buildBoundPlaceholders(batch.length) + ')', DBHelper.createItemIdBindArgs(batch))
      }
    })
  }

  /** The catalog and these packages were confirmed, while other packages still need a retry. */
  static async completePublishedAttachments(ids: number[], createdAt: number, throughId: number): Promise<void> {
    if (!Number.isSafeInteger(createdAt) || createdAt <= 0 || !Number.isSafeInteger(throughId) || throughId <= 0) return
    const valid = DBHelper.cloudCandidateIds(ids)
    if (!valid.length) return
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      for (let i: number = 0; i < valid.length; i += 500) {
        const batch = valid.slice(i, i + 500)
        const args = DBHelper.createItemIdBindArgs(batch)
        args.push(createdAt, throughId)
        await DBHelper.executeSqlUnlocked(
          "UPDATE cloud_sync_events SET status='completed' WHERE status='pending' AND itemId IN (" +
          DBHelper.buildBoundPlaceholders(batch.length) + ') AND createdAt<=? AND id<=? AND ' +
          DBHelper.CLOUD_FILE_EVENT_SQL, args)
      }
    })
  }

  static async completeCloudSyncEventsCreatedBefore(createdAt: number, throughId?: number): Promise<void> {
    if (!DBHelper.store || createdAt <= 0) return
    if (throughId !== undefined && (!Number.isSafeInteger(throughId) || throughId <= 0)) return
    await DBHelper.safeExecuteSql(
      'UPDATE cloud_sync_events SET status = ? WHERE status = ? AND createdAt <= ? ' +
      (throughId === undefined ? '' : 'AND id <= ? ') +
      "AND (operation <> 'annotation' OR NOT EXISTS (SELECT 1 FROM local_articles " +
      'WHERE id = cloud_sync_events.itemId AND deletedAt = 0))',
      throughId === undefined ? ['completed', 'pending', createdAt] : ['completed', 'pending', createdAt, throughId])
  }

  static async touchLiteratureItemForSync(
    itemId: number,
    attachmentId: string = '',
    operation: string = 'update'
  ): Promise<void> {
    if (!DBHelper.store || itemId <= 0) return
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', itemId)
    const values: relationalStore.ValuesBucket = { 'dateModified': Date.now() }
    await DBHelper.safeUpdate(values, predicates)
    // Only pre-upgrade 'metadata' events may represent an annotation edit.
    await DBHelper.recordCloudSyncEvent(itemId, attachmentId, operation === 'metadata' ? 'details' : operation)
  }

  private static readAttachmentFromRow(resultSet: relationalStore.ResultSet): Attachment {
    const attachment: Attachment = new Attachment()
    attachment.id = DBHelper.safeGetString(resultSet, 'id')
    attachment.itemId = DBHelper.safeGetLong(resultSet, 'itemId')
    attachment.fileName = DBHelper.safeGetString(resultSet, 'fileName')
    attachment.relativePath = DBHelper.safeGetString(resultSet, 'relativePath')
    attachment.fileSize = DBHelper.safeGetLong(resultSet, 'fileSize')
    attachment.mimeType = DBHelper.safeGetString(resultSet, 'mimeType')
    attachment.isPrimary = DBHelper.safeGetLong(resultSet, 'isPrimary') === 1
    attachment.createdTime = DBHelper.safeGetLong(resultSet, 'createdTime')
    const digest: string = DBHelper.safeGetString(resultSet, 'promotionDigest')
    if (digest) attachment.promotionDigest = digest
    return attachment
  }
}
