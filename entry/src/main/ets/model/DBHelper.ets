import relationalStore from '@ohos.data.relationalStore'
import common from '@ohos.app.ability.common'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { util } from '@kit.ArkTS'
import { RssFeed } from './RssFeed'
import { RssArticle } from './RssArticle'
import { LiteratureItem } from './LiteratureItem'
import { Attachment } from './Attachment'
import { ReadStatus } from './ReadStatus'
import { Collection } from './Collection'
import { Tag } from './Tag'
import { Note } from './Note'
import { Website } from './Website'
import { AiChat, AiMessage } from './AiChat'
import { PdfReadingState } from './PdfReadingState'

const DOMAIN: number = 0xA000
const TAG: string = 'DBHelper'
// Bump only when a one-time, potentially full-table maintenance operation changes.
// 4: seen-memory backfill (rss_seen_articles) — devices that already ran v3
// (AI-chat orphan cleanup, intermediate 2.4.17 builds) must still backfill.
// 5: purge TOC-alert front-matter rows ("Table of Contents", "... Publication
// Information", "Scanning the Issue", ...) that older builds inserted.
const DATABASE_MAINTENANCE_VERSION: number = 5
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
    dateAdded INTEGER DEFAULT 0
  )
`

const SQL_CREATE_RSS_SEEN_ARTICLES_TABLE: string = `
  CREATE TABLE IF NOT EXISTS rss_seen_articles (
    feedId INTEGER NOT NULL,
    identityKey TEXT NOT NULL,
    lastSeenAt INTEGER DEFAULT 0,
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
    createdTime INTEGER DEFAULT 0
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
  remotePath: string = ''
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

  private static runSerializedWrite<T>(operation: () => Promise<T>): Promise<T> {
    const result: Promise<T> = DBHelper.writeQueue.then(operation)
    DBHelper.writeQueue = result.then((): void => {}, (): void => {})
    return result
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
      await DBHelper.safeExecuteSql(SQL_CREATE_FEEDS_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_ARTICLES_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_RSS_SEEN_ARTICLES_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_LOCAL_ARTICLES_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_COLLECTIONS_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_COLLECTION_ARTICLES_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_TAGS_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_ARTICLE_TAGS_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_NOTES_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_PDF_ANNOTATIONS_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_PDF_READING_STATES_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_AI_CHATS_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_AI_MESSAGES_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_WEBSITES_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_ATTACHMENTS_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_EXTERNAL_MANAGED_PATHS_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_CLOUD_SYNC_EVENTS_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_READ_SNAPSHOTS_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_CLOUD_SYNC_OBJECTS_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_ITEM_SYNC_KEYS_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_CLOUD_SYNC_DEVICES_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_CLOUD_SYNC_TOMBSTONES_TABLE)
      await DBHelper.safeExecuteSql(SQL_CREATE_APP_METADATA_TABLE)
      await DBHelper.migrateFeedColumns()
      await DBHelper.migrateLocalArticleColumns()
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

  private static async columnExists(table: string, column: string): Promise<boolean> {
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(`PRAGMA table_info(${table})`)
    try {
      while (DBHelper.safeGoToNextRow(resultSet)) {
        if (DBHelper.safeGetString(resultSet, 'name') === column) return true
      }
      return false
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  private static async addColumnIfMissing(table: string, column: string, sql: string): Promise<boolean> {
    if (await DBHelper.columnExists(table, column)) return false
    await DBHelper.safeExecuteSql(sql)
    if (!await DBHelper.columnExists(table, column)) {
      throw new Error(`Database migration did not create ${table}.${column}`)
    }
    return true
  }

  private static async migrateFeedColumns(): Promise<void> {
    if (!DBHelper.store) return
    await DBHelper.addColumnIfMissing('rss_feeds', 'unreadRetentionDays', SQL_ALTER_FEEDS_ADD_UNREAD_RETENTION)
    await DBHelper.addColumnIfMissing('rss_feeds', 'readRetentionDays', SQL_ALTER_FEEDS_ADD_READ_RETENTION)
    await DBHelper.addColumnIfMissing('rss_feeds', 'refreshIntervalMinutes', SQL_ALTER_FEEDS_ADD_REFRESH_INTERVAL)
    // HTTP conditional-request validators for RSS fetches.
    await DBHelper.addColumnIfMissing('rss_feeds', 'etag',
      "ALTER TABLE rss_feeds ADD COLUMN etag TEXT DEFAULT ''")
    await DBHelper.addColumnIfMissing('rss_feeds', 'lastModified',
      "ALTER TABLE rss_feeds ADD COLUMN lastModified TEXT DEFAULT ''")
    // Persisted consecutive-304 counter for the stale-edge full-fetch
    // fallback in RssParser (idempotent: fresh installs already create the
    // column in SQL_CREATE_FEEDS_TABLE; addColumnIfMissing skips it then).
    await DBHelper.addColumnIfMissing('rss_feeds', 'notModifiedStreak',
      'ALTER TABLE rss_feeds ADD COLUMN notModifiedStreak INTEGER DEFAULT 0')
    await DBHelper.addColumnIfMissing('rss_articles', 'dateAdded', SQL_ALTER_ARTICLES_ADD_DATE_ADDED)
    // Cloud sync change detection for subscriptions and websites.
    await DBHelper.addColumnIfMissing('rss_feeds', 'dateModified',
      'ALTER TABLE rss_feeds ADD COLUMN dateModified INTEGER DEFAULT 0')
    await DBHelper.addColumnIfMissing('websites', 'dateModified',
      'ALTER TABLE websites ADD COLUMN dateModified INTEGER DEFAULT 0')
    await DBHelper.addColumnIfMissing('collections', 'dateModified',
      'ALTER TABLE collections ADD COLUMN dateModified INTEGER DEFAULT 0')
  }

  private static async migrateLocalArticleColumns(): Promise<void> {
    if (!DBHelper.store) return
    await DBHelper.addColumnIfMissing('local_articles', 'itemType',
      'ALTER TABLE local_articles ADD COLUMN itemType TEXT DEFAULT \'journalArticle\'')
    await DBHelper.addColumnIfMissing('local_articles', 'volume',
      'ALTER TABLE local_articles ADD COLUMN volume TEXT DEFAULT \'\'')
    await DBHelper.addColumnIfMissing('local_articles', 'issue',
      'ALTER TABLE local_articles ADD COLUMN issue TEXT DEFAULT \'\'')
    await DBHelper.addColumnIfMissing('local_articles', 'pages',
      'ALTER TABLE local_articles ADD COLUMN pages TEXT DEFAULT \'\'')
    await DBHelper.addColumnIfMissing('local_articles', 'publisher',
      'ALTER TABLE local_articles ADD COLUMN publisher TEXT DEFAULT \'\'')
    await DBHelper.addColumnIfMissing('local_articles', 'conference',
      'ALTER TABLE local_articles ADD COLUMN conference TEXT DEFAULT \'\'')
    await DBHelper.addColumnIfMissing('local_articles', 'deletedAt',
      'ALTER TABLE local_articles ADD COLUMN deletedAt INTEGER DEFAULT 0')
    const attachmentFlagAdded: boolean = await DBHelper.addColumnIfMissing(
      'local_articles', 'hasPrimaryAttachment',
      'ALTER TABLE local_articles ADD COLUMN hasPrimaryAttachment INTEGER DEFAULT 0')
    if (attachmentFlagAdded) await DBHelper.refreshAllHasPrimaryAttachment()
    await DBHelper.addColumnIfMissing('notes', 'type',
      "ALTER TABLE notes ADD COLUMN type TEXT DEFAULT 'item'")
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
      hilog.error(DOMAIN, TAG, `safeRollBack failed: ${(e as Error).message}`)
    }
  }

  private static runTransaction<T>(operation: () => Promise<T>): Promise<T> {
    return DBHelper.runSerializedWrite<T>(async (): Promise<T> => {
      DBHelper.safeBeginTransaction()
      try {
        const result: T = await operation()
        DBHelper.safeCommit()
        return result
      } catch (e) {
        DBHelper.safeRollBack()
        throw e as Error
      }
    })
  }

  private static async ensurePerformanceIndexes(): Promise<void> {
    if (!DBHelper.store) return
    try {
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_rss_articles_feed_read_date ON rss_articles(feedId, isRead, dateAdded)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_rss_articles_feed_guid ON rss_articles(feedId, guid)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_rss_articles_feed_fingerprint ON rss_articles(feedId, contentFingerprint)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_local_articles_deleted_added ON local_articles(deletedAt, dateAdded)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_local_articles_doi ON local_articles(doi)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_local_articles_link ON local_articles(link)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_local_articles_doi_normalized ON local_articles(lower(trim(doi)))')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_local_articles_identity ON ' +
        'local_articles(lower(trim(title)), year, lower(trim(author)))')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_attachments_item ON attachments(itemId, isPrimary)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_collection_articles_article ON collection_articles(articleId)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_notes_article ON notes(articleId)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_ai_chats_article ON ai_chats(articleId, updatedAt)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_ai_messages_chat ON ai_messages(chatId, id)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_external_paths_root_type_item ON external_managed_paths(rootUri, pathType, itemId)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_cloud_sync_events_status_created ON cloud_sync_events(status, createdAt)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_cloud_sync_objects_remote ON cloud_sync_objects(remotePath)')
      await DBHelper.safeExecuteSql(
        'CREATE INDEX IF NOT EXISTS idx_cloud_sync_tombstones_deleted ON cloud_sync_tombstones(deletedAt)')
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

  private static async runVersionedMaintenance(): Promise<void> {
    const currentVersion: number = await DBHelper.readMetadataVersion(CITEORA_MAINTENANCE_KEY)
    if (currentVersion >= DATABASE_MAINTENANCE_VERSION) return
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

  private static async migrateRssUniqueness(): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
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

  static async insertFeed(feed: RssFeed): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const valueBucket: relationalStore.ValuesBucket = {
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
    const newId: number = await DBHelper.safeInsertNoConflict('rss_feeds', valueBucket)
    const syncVersion: number = AppStorage.get<number>('cloudSyncDataVersion') ?? 0
    AppStorage.setOrCreate<number>('cloudSyncDataVersion', syncVersion + 1)
    return newId
  }

  static async queryAllFeeds(): Promise<Array<RssFeed>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_feeds')
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'url', 'title', 'description', 'link', 'lastSyncTime', 'autoRefreshInterval',
       'unreadRetentionDays', 'readRetentionDays', 'refreshIntervalMinutes', 'etag', 'lastModified',
       'notModifiedStreak'])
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
        results.push(feed)
      }
      return results
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async updateFeed(feed: RssFeed): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_feeds')
    predicates.equalTo('id', feed.id)
    const valueBucket: relationalStore.ValuesBucket = {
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
    await DBHelper.safeUpdate(valueBucket, predicates)
  }

  static async deleteFeed(id: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const articlePredicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_articles')
      articlePredicates.equalTo('feedId', id)
      await DBHelper.deleteUnlocked(articlePredicates)
      const feedPredicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_feeds')
      feedPredicates.equalTo('id', id)
      await DBHelper.deleteUnlocked(feedPredicates)
    })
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
  private static async markRssArticleSeenUnlocked(feedId: number, identityKey: string): Promise<void> {
    if (!DBHelper.store || feedId <= 0 || identityKey.length === 0) return
    const valueBucket: relationalStore.ValuesBucket = {
      'feedId': feedId,
      'identityKey': identityKey,
      'lastSeenAt': Date.now()
    }
    await DBHelper.insertUnlocked('rss_seen_articles', valueBucket, true)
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
    return DBHelper.runSerializedWrite<number>(async (): Promise<number> => {
      const guid: string = article.guid.trim()
      const fingerprint: string = article.contentFingerprint.trim()
      const link: string = article.link.trim()
      let duplicateSql: string = ''
      let duplicateArgs: Array<relationalStore.ValueType> = []
      if (guid.length > 0 && fingerprint.length > 0) {
        duplicateSql = 'SELECT id FROM rss_articles WHERE feedId = ? AND (guid = ? OR contentFingerprint = ?) LIMIT 1'
        duplicateArgs = [article.feedId, guid, fingerprint]
      } else if (guid.length > 0) {
        duplicateSql = 'SELECT id FROM rss_articles WHERE feedId = ? AND guid = ? LIMIT 1'
        duplicateArgs = [article.feedId, guid]
      } else if (link.length > 0 && fingerprint.length > 0) {
        // Guid-less feed: the item URL is a far more stable identity than the
        // title hash (Zotero falls back to link for the same reason). The
        // fingerprint stays in the OR-chain so pre-existing rows still match.
        duplicateSql = 'SELECT id FROM rss_articles WHERE feedId = ? AND (link = ? OR contentFingerprint = ?) LIMIT 1'
        duplicateArgs = [article.feedId, link, fingerprint]
      } else if (link.length > 0) {
        duplicateSql = 'SELECT id FROM rss_articles WHERE feedId = ? AND link = ? LIMIT 1'
        duplicateArgs = [article.feedId, link]
      } else if (fingerprint.length > 0) {
        duplicateSql = 'SELECT id FROM rss_articles WHERE feedId = ? AND contentFingerprint = ? LIMIT 1'
        duplicateArgs = [article.feedId, fingerprint]
      }
      const seenId: string = DBHelper.rssSeenIdentity(guid, fingerprint)
      if (duplicateSql.length > 0) {
        const existing: relationalStore.ResultSet = await DBHelper.safeQuerySql(duplicateSql, duplicateArgs)
        try {
          if (DBHelper.safeGoToNextRow(existing)) {
            await DBHelper.markRssArticleSeenUnlocked(article.feedId, seenId)
            return DBHelper.safeGetLongByIndex(existing, 0)
          }
        } finally {
          DBHelper.safeClose(existing)
        }
      }
      if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
      const rowId: number = await DBHelper.store.insert(
        'rss_articles', valueBucket, relationalStore.ConflictResolution.ON_CONFLICT_IGNORE)
      if (rowId >= 0) {
        await DBHelper.markRssArticleSeenUnlocked(article.feedId, seenId)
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
    })
  }

  static async insertArticleIfAbsent(article: RssArticle): Promise<boolean> {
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
    return DBHelper.runSerializedWrite<boolean>(async (): Promise<boolean> => {
      const guid: string = article.guid.trim()
      const fingerprint: string = article.contentFingerprint.trim()
      const link: string = article.link.trim()
      let sql: string = ''
      let args: Array<relationalStore.ValueType> = []
      if (guid.length > 0 && fingerprint.length > 0) {
        sql = 'SELECT id FROM rss_articles WHERE feedId = ? AND (guid = ? OR contentFingerprint = ?) LIMIT 1'
        args = [article.feedId, guid, fingerprint]
      } else if (guid.length > 0) {
        sql = 'SELECT id FROM rss_articles WHERE feedId = ? AND guid = ? LIMIT 1'
        args = [article.feedId, guid]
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
            await DBHelper.markRssArticleSeenUnlocked(
              article.feedId, DBHelper.rssSeenIdentity(guid, fingerprint))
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
      const seenKey: string = DBHelper.rssSeenIdentity(guid, fingerprint)
      if (await DBHelper.hasRssSeenArticle(article.feedId, seenKey)) {
        await DBHelper.markRssArticleSeenUnlocked(article.feedId, seenKey)
        return false
      }
      if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
      try {
        const rowId: number = await DBHelper.store.insert(
          'rss_articles', valueBucket, relationalStore.ConflictResolution.ON_CONFLICT_IGNORE)
        if (rowId >= 0) {
          await DBHelper.markRssArticleSeenUnlocked(article.feedId, seenKey)
          return true
        }
        return false
      } catch (e) {
        const error: BusinessError = e as BusinessError
        // The two RSS identity indexes are the only expected constraints for
        // this valid bucket. Treat a racing duplicate as an ordinary no-op.
        if (error.code === 14800032) return false
        throw new Error(`Database RSS insert failed: ${error.message}`)
      }
    })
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
    limit: number
  ): Promise<Array<RssArticle>> {
    if (!DBHelper.store || feedId <= 0) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const safeBeforeDate: number = beforeDateAdded > 0 ? Math.floor(beforeDateAdded) : Number.MAX_SAFE_INTEGER
    const safeBeforeId: number = beforeId > 0 ? Math.floor(beforeId) : Number.MAX_SAFE_INTEGER
    const sql: string = 'SELECT id, feedId, title, author, publishDate, publication, summary, doi, ' +
      'keywords, link, pdfLink, guid, contentFingerprint, isRead, dateAdded FROM rss_articles ' +
      'WHERE feedId = ? AND (dateAdded < ? OR (dateAdded = ? AND id < ?)) ' +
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
    limit: number
  ): Promise<Array<RssArticle>> {
    if (!DBHelper.store) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const safeBeforeDate: number = beforeDateAdded > 0 ? Math.floor(beforeDateAdded) : Number.MAX_SAFE_INTEGER
    const safeBeforeId: number = beforeId > 0 ? Math.floor(beforeId) : Number.MAX_SAFE_INTEGER
    const sql: string = 'SELECT id, feedId, title, author, publishDate, publication, summary, doi, ' +
      'keywords, link, pdfLink, guid, contentFingerprint, isRead, dateAdded FROM rss_articles ' +
      'WHERE (dateAdded < ? OR (dateAdded = ? AND id < ?)) ' +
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

  static async queryArticleById(id: number): Promise<RssArticle | null> {
    if (!DBHelper.store) return null
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_articles')
    predicates.equalTo('id', id)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'feedId', 'title', 'author', 'publishDate', 'publication', 'summary', 'doi', 'keywords', 'link', 'pdfLink', 'guid', 'contentFingerprint', 'isRead', 'dateAdded'])
    try {
      let result: RssArticle | null = null
      if (DBHelper.safeGoToNextRow(resultSet)) {
        result = new RssArticle()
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

  static async updateArticleReadStatus(id: number, isRead: boolean): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_articles')
    predicates.equalTo('id', id)
    const valueBucket: relationalStore.ValuesBucket = { 'isRead': isRead ? 1 : 0 }
    await DBHelper.safeUpdate(valueBucket, predicates)
    // Read/unread is a synced change: touch the parent feed so the delta
    // gate picks it up, and signal the auto-sync scheduler.
    await DBHelper.safeExecuteSql(
      `UPDATE rss_feeds SET dateModified = ${Date.now()} WHERE id = ` +
      `(SELECT feedId FROM rss_articles WHERE id = ${id})`)
    const syncVersion: number = AppStorage.get<number>('cloudSyncDataVersion') ?? 0
    AppStorage.setOrCreate<number>('cloudSyncDataVersion', syncVersion + 1)
  }

  static async markAllReadByFeedId(feedId: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('rss_articles')
    predicates.equalTo('feedId', feedId)
    const valueBucket: relationalStore.ValuesBucket = { 'isRead': 1 }
    await DBHelper.safeUpdate(valueBucket, predicates)
    await DBHelper.safeExecuteSql(
      `UPDATE rss_feeds SET dateModified = ${Date.now()} WHERE id = ${feedId}`)
    const syncVersion: number = AppStorage.get<number>('cloudSyncDataVersion') ?? 0
    AppStorage.setOrCreate<number>('cloudSyncDataVersion', syncVersion + 1)
  }

  static async markAllRssArticlesRead(): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const valueBucket: relationalStore.ValuesBucket = { 'isRead': 1 }
    await DBHelper.safeUpdate(valueBucket, new relationalStore.RdbPredicates('rss_articles'))
  }

  static async cleanupExpiredArticles(feedId: number, unreadRetentionDays: number, readRetentionDays: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const nowMs: number = Date.now()
    const unreadCutoff: number = nowMs - unreadRetentionDays * 86400000
    const readCutoff: number = nowMs - readRetentionDays * 86400000
    const sql: string = `DELETE FROM rss_articles WHERE feedId = ${feedId} AND ((isRead = 0 AND dateAdded > 0 AND dateAdded < ${unreadCutoff}) OR (isRead = 1 AND dateAdded > 0 AND dateAdded < ${readCutoff}))`
    await DBHelper.safeExecuteSql(sql)
  }

  static async cleanupAllExpiredArticles(): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
    for (let i = 0; i < feeds.length; i++) {
      await DBHelper.cleanupExpiredArticles(feeds[i].id, feeds[i].unreadRetentionDays, feeds[i].readRetentionDays)
    }
    // Seen-memory housekeeping: identities the feeds stopped serving long
    // ago can never resurrect and only bloat the table; deleted feeds leave
    // orphans behind.
    const nowMs: number = Date.now()
    try {
      await DBHelper.safeExecuteSql(
        `DELETE FROM rss_seen_articles WHERE lastSeenAt > 0 AND lastSeenAt < ${nowMs - 180 * 86400000}`)
      await DBHelper.safeExecuteSql(
        'DELETE FROM rss_seen_articles WHERE feedId NOT IN (SELECT id FROM rss_feeds)')
    } catch (pruneError) {
      hilog.warn(DOMAIN, TAG, `seen-memory prune failed: ${(pruneError as Error).message}`)
    }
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
        keys.push(guid.length > 0 ? guid : fp)
      }
      return keys
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  /** Resolve a local article id by guid or fingerprint within one feed. */
  static async queryArticleIdByKey(feedId: number, key: string): Promise<number> {
    if (!DBHelper.store) return 0
    const predicates: relationalStore.RdbPredicates =
      new relationalStore.RdbPredicates('rss_articles')
    predicates.equalTo('feedId', feedId)
    predicates.beginWrap().equalTo('guid', key).or().equalTo('contentFingerprint', key).endWrap()
    predicates.limitAs(1)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, ['id'])
    try {
      return DBHelper.safeGoToNextRow(resultSet) ? DBHelper.safeGetLong(resultSet, 'id') : 0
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

  static async insertLiteratureItem(item: LiteratureItem): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const now: number = Date.now()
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
      'dateAdded': item.dateAdded > 0 ? item.dateAdded : now,
      'dateModified': item.dateModified > 0 ? item.dateModified : now,
      'itemType': item.itemType,
      'volume': item.volume,
      'issue': item.issue,
      'pages': item.pages,
      'publisher': item.publisher,
      'conference': item.conference,
      'hasPrimaryAttachment': item.hasPrimaryAttachment ? 1 : 0
    }
    const newId: number = await DBHelper.safeInsertNoConflict('local_articles', valueBucket)
    await DBHelper.recordCloudSyncEvent(newId, '', 'create')
    return newId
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

  static async insertLocalArticle(article: LiteratureItem): Promise<number> {
    const id: number = await DBHelper.insertLiteratureItem(article)
    if (id > 0) DBHelper.notifyLibraryChangedForSync()
    return id
  }

  static async queryLiteratureItemById(id: number): Promise<LiteratureItem | null> {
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

  /** Database-backed import identity lookup: DOI, link, then normalized title/year/author. */
  static async findLiteratureItemIdByIdentity(item: LiteratureItem): Promise<number> {
    if (!DBHelper.store) return 0
    const doi: string = item.doi.trim().toLowerCase()
    if (doi.length > 0) {
      const doiRows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT id FROM local_articles WHERE lower(trim(doi)) = ? ORDER BY deletedAt ASC LIMIT 1', [doi])
      try {
        if (DBHelper.safeGoToNextRow(doiRows)) return DBHelper.safeGetLongByIndex(doiRows, 0)
      } finally {
        DBHelper.safeClose(doiRows)
      }
    }
    const link: string = item.link.trim()
    if (link.length > 0) {
      const linkRows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        'SELECT id FROM local_articles WHERE trim(link) = ? ORDER BY deletedAt ASC LIMIT 1', [link])
      try {
        if (DBHelper.safeGoToNextRow(linkRows)) return DBHelper.safeGetLongByIndex(linkRows, 0)
      } finally {
        DBHelper.safeClose(linkRows)
      }
    }
    const title: string = item.title.trim().toLowerCase()
    const author: string = item.author.trim().toLowerCase()
    if (title.length === 0) return 0
    const rows: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id FROM local_articles WHERE lower(trim(title)) = ? ' +
      'AND year = ? AND lower(trim(author)) = ? ORDER BY deletedAt ASC LIMIT 1', [title, item.year, author])
    try {
      return DBHelper.safeGoToNextRow(rows) ? DBHelper.safeGetLongByIndex(rows, 0) : 0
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

  static async queryAllLiteratureItemIds(): Promise<Array<number>> {
    if (!DBHelper.store) return []
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id FROM local_articles ORDER BY id')
    try {
      const ids: Array<number> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        ids.push(DBHelper.safeGetLongByIndex(resultSet, 0))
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
    const firstPage: boolean = beforeDateAdded <= 0 || beforeId <= 0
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
  static async trashLiteratureItemPreservingModified(id: number, deletedAt: number): Promise<void> {
    if (!DBHelper.store || id <= 0) return
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', id)
    const valueBucket: relationalStore.ValuesBucket = { 'deletedAt': deletedAt }
    try {
      await DBHelper.store.update(valueBucket, predicates)
    } catch (e) {
      throw e as Error
    }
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
    const firstPage: boolean = beforeDateAdded <= 0 || beforeId <= 0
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
    const firstPage: boolean = beforeDateAdded <= 0 || beforeId <= 0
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

  static async updateLiteratureItem(item: LiteratureItem): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', item.id)
    // Clock-skew defense: the stamp never regresses below the stored value
    // (a device with a wrong clock would otherwise make its edits invisible
    // to the sync watermark forever).
    const now: number = Date.now()
    let stamp: number = now
    try {
      const prev: LiteratureItem | null = await DBHelper.queryLiteratureItemById(item.id)
      if (prev !== null && prev.dateModified > now) stamp = prev.dateModified + 1
    } catch (_skewCheckError) {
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
    await DBHelper.safeUpdate(valueBucket, predicates)
    await DBHelper.recordCloudSyncEvent(item.id, '', 'update')
  }

  /**
   * Merge only the empty fields of an existing article with imported data.
   * Uses targeted UPDATE SET clauses to avoid overwriting existing data.
   */
  static async mergeEmptyFields(
    articleId: number,
    fields: Array<string>,
    values: Array<string | number>
  ): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    if (fields.length === 0) return
    const setClauses: Array<string> = []
    const bindValues: Array<relationalStore.ValueType> = []
    for (let i: number = 0; i < fields.length; i++) {
      // Bound parameters keep arbitrary field values (quotes, newlines,
      // legacy control bytes) from ever breaking the statement; field names
      // come from the fixed whitelist of merge candidates.
      setClauses.push(`${fields[i]} = ?`)
      bindValues.push(values[i] as relationalStore.ValueType)
    }
    setClauses.push(`dateModified = ${Date.now()}`)
    const sql: string = `UPDATE local_articles SET ${setClauses.join(', ')} WHERE id = ${articleId}`
    await DBHelper.safeExecuteSql(sql, bindValues)
    await DBHelper.recordCloudSyncEvent(articleId, '', 'update')
  }

  // Backward compatible alias
  static async updateLocalArticle(article: LiteratureItem): Promise<void> {
    return DBHelper.updateLiteratureItem(article)
  }

  static async updateLocalArticleFilePath(id: number, filePath: string): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', id)
    const valueBucket: relationalStore.ValuesBucket = {
      'filePath': filePath,
      'fileType': 'pdf',
      'dateModified': Date.now()
    }
    await DBHelper.safeUpdate(valueBucket, predicates)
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

  static async permanentlyDeleteLiteratureItem(id: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      const attachPred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
      attachPred.equalTo('itemId', id)
      await DBHelper.deleteUnlocked(attachPred)
      const notePred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('notes')
      notePred.equalTo('articleId', id)
      await DBHelper.deleteUnlocked(notePred)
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
      const artPred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
      artPred.equalTo('id', id)
      await DBHelper.deleteUnlocked(artPred)
      await DBHelper.executeSqlUnlocked('DELETE FROM tags WHERE id NOT IN (SELECT DISTINCT tagId FROM article_tags)')
    })
    DBHelper.notifyLibraryChangedForSync()
  }

  static async moveLiteratureItemToTrash(id: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    if (id <= 0) return
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', id).and().equalTo('deletedAt', 0)
    const values: relationalStore.ValuesBucket = {
      'deletedAt': Date.now(),
      'dateModified': Date.now()
    }
    await DBHelper.safeUpdate(values, predicates)
    await DBHelper.recordCloudSyncEvent(id, '', 'delete')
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

  static async restoreLiteratureItemFromTrash(id: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    if (id <= 0) return
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', id).and().greaterThan('deletedAt', 0)
    const values: relationalStore.ValuesBucket = {
      'deletedAt': 0,
      'dateModified': Date.now()
    }
    await DBHelper.safeUpdate(values, predicates)
    await DBHelper.recordCloudSyncEvent(id, '', 'restore')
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
    limit: number
  ): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const safeBeforeDeletedAt: number = beforeDeletedAt > 0 && beforeDeletedAt <= Number.MAX_SAFE_INTEGER ?
      Math.floor(beforeDeletedAt) : 0
    const safeBeforeId: number = beforeId > 0 && beforeId <= Number.MAX_SAFE_INTEGER ? Math.floor(beforeId) : 0
    const firstPage: boolean = safeBeforeDeletedAt <= 0 || safeBeforeId <= 0
    const columns: string = DBHelper.ITEM_COLUMNS.join(', ')
    const sql: string = firstPage ?
      `SELECT ${columns} FROM local_articles WHERE deletedAt > 0 ` +
        'ORDER BY deletedAt DESC, id DESC LIMIT ?' :
      `SELECT ${columns} FROM local_articles WHERE deletedAt > 0 ` +
        'AND (deletedAt < ? OR (deletedAt = ? AND id < ?)) ' +
        'ORDER BY deletedAt DESC, id DESC LIMIT ?'
    const args: Array<relationalStore.ValueType> = firstPage ? [safeLimit] :
      [safeBeforeDeletedAt, safeBeforeDeletedAt, safeBeforeId, safeLimit]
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
      'WHERE deletedAt = 0 AND dateModified > ? ORDER BY dateModified ASC LIMIT ?'
    const args: Array<relationalStore.ValueType> = [sinceMs, safeLimit]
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
    probeCutoffMs: number
  ): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const safeLimit: number = Math.max(1, Math.min(500, Math.floor(limit)))
    const sql: string = `SELECT ${DBHelper.ITEM_COLUMNS.join(', ')} FROM local_articles ` +
      'WHERE deletedAt = 0 ' +
      'AND id NOT IN (SELECT DISTINCT itemId FROM attachments) ' +
      'AND id NOT IN (SELECT itemId FROM cloud_sync_objects ' +
      "WHERE syncState = 'absent' AND modifiedAt > ?) " +
      'ORDER BY dateModified DESC LIMIT ?'
    const args: Array<relationalStore.ValueType> = [probeCutoffMs, safeLimit]
    return DBHelper.queryLiteratureItemsFromSql(sql, args)
  }

  /**
   * Full-field update that keeps the item's own dateModified instead of
   * stamping now() — used by cloud sync merge (last-writer-wins) so restored
   * remote changes do not look like fresh local edits on the next delta pass.
   */
  static async updateLiteratureItemPreservingModified(
    id: number,
    item: LiteratureItem
  ): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('id', id)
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
      'dateModified': item.dateModified > 0 ? item.dateModified : Date.now(),
      'itemType': item.itemType,
      'volume': item.volume,
      'issue': item.issue,
      'pages': item.pages,
      'publisher': item.publisher,
      'conference': item.conference,
      'deletedAt': 0
    }
    try {
      await DBHelper.store.update(valueBucket, predicates)
    } catch (e) {
      throw e as Error
    }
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
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
    predicates.equalTo('doi', doi).and().equalTo('deletedAt', 0)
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
  static async queryLocalArticleByDoi(doi: string): Promise<LiteratureItem | null> {
    return DBHelper.queryLiteratureItemByDoi(doi)
  }

  static async insertLocalArticleByDoi(doi: string, title: string, author: string,
    year: number, publication: string, link: string): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const now: number = Date.now()
    const valueBucket: relationalStore.ValuesBucket = {
      'title': title,
      'author': author,
      'year': year,
      'publication': publication,
      'doi': doi,
      'keywords': '',
      'summary': '',
      'filePath': '',
      'fileType': '',
      'link': link,
      'readStatus': ReadStatus.Unread,
      'isStarred': 0,
      'dateAdded': now,
      'dateModified': now,
      'itemType': 'journalArticle',
      'volume': '',
      'issue': '',
      'pages': '',
      'publisher': '',
      'conference': ''
    }
    const newId: number = await DBHelper.safeInsertNoConflict('local_articles', valueBucket)
    return newId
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
    item.deletedAt = DBHelper.safeGetLong(resultSet, 'deletedAt')
    item.hasPrimaryAttachment = DBHelper.safeGetLong(resultSet, 'hasPrimaryAttachment') === 1
    return item
  }

  // Backward compatible alias
  private static readLocalArticleFromRow(resultSet: relationalStore.ResultSet): LiteratureItem {
    return DBHelper.readLiteratureItemFromRow(resultSet)
  }

  // ---------- collections ----------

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
    const newId: number = await DBHelper.safeInsertNoConflict('collections', valueBucket)
    return newId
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

  static async updateCollection(collection: Collection): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const collectionIds: Array<number> = await DBHelper.queryCollectionTreeIds(collection.id)
    const affectedArticleIds: Array<number> = await DBHelper.queryArticleIdsForCollections(collectionIds)
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collections')
    predicates.equalTo('id', collection.id)
    const valueBucket: relationalStore.ValuesBucket = {
      'name': collection.name,
      'parentId': collection.parentId,
      'sortOrder': collection.sortOrder,
      'dateModified': Date.now()
    }
    await DBHelper.safeUpdate(valueBucket, predicates)
    for (let i: number = 0; i < affectedArticleIds.length; i++) {
      await DBHelper.touchLiteratureItemForSync(affectedArticleIds[i], '', 'move')
    }
  }

  /**
   * Batch-persist sibling sort orders after a drag-sort operation.
   *
   * Updates only `sortOrder` and `dateModified` for the given collection rows.
   * This deliberately does NOT go through updateCollection: that method touches
   * every literature item inside the collection tree for sync, which would turn
   * a simple reorder into a sync storm (see FR-006). A single-row failure is
   * logged and does not abort the remaining batch.
   */
  static async updateCollectionSortOrders(updates: Array<CollectionSortUpdate>): Promise<void> {
    if (updates.length === 0) {
      return
    }
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    for (let i: number = 0; i < updates.length; i++) {
      const update: CollectionSortUpdate = updates[i]
      try {
        const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collections')
        predicates.equalTo('id', update.id)
        const valueBucket: relationalStore.ValuesBucket = {
          'sortOrder': update.sortOrder,
          'dateModified': Date.now()
        }
        const changedRows: number = await DBHelper.safeUpdate(valueBucket, predicates)
        if (changedRows <= 0) {
          hilog.warn(DOMAIN, TAG, `updateCollectionSortOrders: no row updated for id=${update.id}`)
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG,
          `updateCollectionSortOrders: failed for id=${update.id}: ${(e as Error).message}`)
      }
    }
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

  /**
   * Delete a collection tree while retaining every literature item.
   *
   * "Unfiled" is a virtual Zotero-style collection: an item belongs to it when
   * it has no rows in collection_articles. The returned number is therefore the
   * number of affected items that became unfiled after removing this tree. Items
   * also linked to another collection keep that link and are not counted.
   */
  static async deleteCollection(id: number): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const collectionIds: Array<number> = await DBHelper.queryCollectionTreeIds(id)
    const affectedArticleIdSet: Set<number> = new Set<number>()
    const sqlBatchSize: number = 200
    for (let offset: number = 0; offset < collectionIds.length; offset += sqlBatchSize) {
      const idList: string = collectionIds.slice(offset,
        Math.min(offset + sqlBatchSize, collectionIds.length)).join(',')
      const articles: relationalStore.ResultSet = await DBHelper.safeQuerySql(
        `SELECT DISTINCT articleId FROM collection_articles WHERE collectionId IN (${idList})`)
      try {
        while (DBHelper.safeGoToNextRow(articles)) {
          affectedArticleIdSet.add(DBHelper.safeGetLong(articles, 'articleId'))
        }
      } finally {
        DBHelper.safeClose(articles)
      }
    }

    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      for (let offset: number = 0; offset < collectionIds.length; offset += sqlBatchSize) {
        const idList: string = collectionIds.slice(offset,
          Math.min(offset + sqlBatchSize, collectionIds.length)).join(',')
        await DBHelper.executeSqlUnlocked(`DELETE FROM collection_articles WHERE collectionId IN (${idList})`)
        await DBHelper.executeSqlUnlocked(`DELETE FROM collections WHERE id IN (${idList})`)
      }
    })

    const affectedArticleIds: Array<number> = Array.from(affectedArticleIdSet)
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
    for (let i: number = 0; i < affectedArticleIds.length; i++) {
      await DBHelper.touchLiteratureItemForSync(affectedArticleIds[i], '', 'move')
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

  static async addArticleToCollection(articleId: number, collectionId: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    // Same churn guard as addArticleTag: an unchanged membership re-imported
    // from the cloud must not bump dateModified or record a sync event.
    const dup: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT articleId FROM collection_articles WHERE collectionId = ? AND articleId = ? LIMIT 1',
      [collectionId, articleId])
    const exists: boolean = DBHelper.safeGoToNextRow(dup)
    DBHelper.safeClose(dup)
    if (exists) return
    const sql: string = `INSERT OR IGNORE INTO collection_articles (collectionId, articleId) VALUES (${collectionId}, ${articleId})`
    await DBHelper.safeExecuteSql(sql)
    await DBHelper.touchLiteratureItemForSync(articleId, '', 'move')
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

  static async removeArticleFromCollection(articleId: number, collectionId: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('collection_articles')
    predicates.equalTo('collectionId', collectionId).and().equalTo('articleId', articleId)
    await DBHelper.safeDelete(predicates)
    await DBHelper.touchLiteratureItemForSync(articleId, '', 'move')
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

  static async addArticleTag(articleId: number, tagId: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    // Existence check instead of INSERT OR IGNORE + unconditional touch:
    // re-importing unchanged tags during a sync pull must NOT bump
    // dateModified, or every device re-pushes the item forever (sync churn).
    const dup: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT tagId FROM article_tags WHERE articleId = ? AND tagId = ? LIMIT 1',
      [articleId, tagId])
    const exists: boolean = DBHelper.safeGoToNextRow(dup)
    DBHelper.safeClose(dup)
    if (exists) return
    const sql: string = `INSERT OR IGNORE INTO article_tags (articleId, tagId) VALUES (${articleId}, ${tagId})`
    await DBHelper.safeExecuteSql(sql)
    await DBHelper.touchLiteratureItemForSync(articleId, '', 'metadata')
  }

  static async removeArticleTag(articleId: number, tagId: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('article_tags')
    predicates.equalTo('articleId', articleId).and().equalTo('tagId', tagId)
    await DBHelper.safeDelete(predicates)
    await DBHelper.touchLiteratureItemForSync(articleId, '', 'metadata')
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

  static async insertNote(
    articleId: number,
    content: string,
    dateAdded: number = 0,
    dateModified: number = 0,
    noteType: string = 'item'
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
    const newId: number = await DBHelper.safeInsertNoConflict('notes', valueBucket)
    await DBHelper.touchLiteratureItemForSync(articleId, '', 'metadata')
    return newId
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

  static async updateNote(note: Note): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('notes')
    predicates.equalTo('id', note.id)
    const valueBucket: relationalStore.ValuesBucket = {
      'articleId': note.articleId,
      'type': note.type === 'standalone' ? 'standalone' : 'item',
      'content': note.content,
      'dateModified': Date.now()
    }
    await DBHelper.safeUpdate(valueBucket, predicates)
    await DBHelper.touchLiteratureItemForSync(note.articleId, '', 'metadata')
  }

  static async deleteNote(id: number): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    let articleId: number = 0
    const noteResult: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT articleId FROM notes WHERE id = ? LIMIT 1', [id])
    try {
      if (DBHelper.safeGoToNextRow(noteResult)) {
        articleId = DBHelper.safeGetLong(noteResult, 'articleId')
      }
    } finally {
      DBHelper.safeClose(noteResult)
    }
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('notes')
    predicates.equalTo('id', id)
    await DBHelper.safeDelete(predicates)
    if (articleId > 0) await DBHelper.touchLiteratureItemForSync(articleId, '', 'metadata')
  }

  static async queryPdfAnnotationsJson(articleId: number): Promise<string> {
    if (!DBHelper.store) return '[]'
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('pdf_annotations')
    predicates.equalTo('articleId', articleId)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates, ['annotationsJson'])
    try {
      let value: string = '[]'
      if (DBHelper.safeGoToNextRow(resultSet)) {
        value = DBHelper.safeGetString(resultSet, 'annotationsJson')
      }
      return value.length > 0 ? value : '[]'
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async savePdfAnnotationsJson(articleId: number, annotationsJson: string): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    if (articleId <= 0) return
    const values: relationalStore.ValuesBucket = {
      'articleId': articleId,
      'annotationsJson': annotationsJson,
      'modifiedTime': Date.now()
    }
    await DBHelper.safeInsert('pdf_annotations', values)
    await DBHelper.touchLiteratureItemForSync(articleId, '', 'metadata')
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

  static async savePdfReadingState(state: PdfReadingState): Promise<void> {
    if (!DBHelper.store || state.articleId <= 0) return
    const valueBucket: relationalStore.ValuesBucket = {
      'articleId': state.articleId,
      'currentPage': state.currentPage,
      'totalPages': state.totalPages,
      'lastReadTime': state.lastReadTime > 0 ? state.lastReadTime : Date.now(),
      'zoomScale': state.zoomScale > 0 ? state.zoomScale : 1.0,
      'viewMode': state.viewMode.length > 0 ? state.viewMode : 'continuous',
      'fitMode': state.fitMode.length > 0 ? state.fitMode : 'width'
    }
    // articleId carries a UNIQUE constraint — REPLACE keeps one row per item.
    await DBHelper.safeInsert('pdf_reading_states', valueBucket)
  }

  /** Items read within the window (default 30 days), most recent first. */
  static async queryRecentlyReadArticles(limit: number,
    windowMs: number = 30 * 24 * 60 * 60 * 1000): Promise<Array<LiteratureItem>> {
    if (!DBHelper.store) return []
    const cutoff: number = Date.now() - windowMs
    const cols: string = DBHelper.ITEM_COLUMNS.join(', ')
    const sql: string = `SELECT ${cols} FROM local_articles ` +
      'WHERE deletedAt = 0 AND id IN ' +
      '(SELECT articleId FROM pdf_reading_states WHERE lastReadTime > ?) ' +
      'ORDER BY (SELECT lastReadTime FROM pdf_reading_states ' +
      'WHERE articleId = local_articles.id) DESC ' +
      `LIMIT ${Math.max(1, Math.min(500, Math.floor(limit)))}`
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(sql, [cutoff])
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

  /** Newest chat of an article, or null when none exists yet. */
  static async queryLatestAiChatByArticle(articleId: number): Promise<AiChat | null> {
    if (!DBHelper.store) return null
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('ai_chats')
    predicates.equalTo('articleId', articleId).orderByDesc('updatedAt').limitAs(1)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'articleId', 'title', 'model', 'createdAt', 'updatedAt'])
    try {
      if (!DBHelper.safeGoToNextRow(resultSet)) return null
      const chat: AiChat = new AiChat()
      chat.id = DBHelper.safeGetLong(resultSet, 'id')
      chat.articleId = DBHelper.safeGetLong(resultSet, 'articleId')
      chat.title = DBHelper.safeGetString(resultSet, 'title')
      chat.model = DBHelper.safeGetString(resultSet, 'model')
      chat.createdAt = DBHelper.safeGetLong(resultSet, 'createdAt')
      chat.updatedAt = DBHelper.safeGetLong(resultSet, 'updatedAt')
      return chat
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async insertAiChat(articleId: number, title: string, model: string): Promise<number> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    const now: number = Date.now()
    const valueBucket: relationalStore.ValuesBucket = {
      'articleId': articleId,
      'title': title,
      'model': model,
      'createdAt': now,
      'updatedAt': now
    }
    return await DBHelper.safeInsertNoConflict('ai_chats', valueBucket)
  }

  static async appendAiMessage(chatId: number, role: string, kind: string, content: string,
    promptTokens: number = 0, completionTokens: number = 0): Promise<number> {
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
    const newId: number = await DBHelper.safeInsertNoConflict('ai_messages', valueBucket)
    const chatPred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('ai_chats')
    chatPred.equalTo('id', chatId)
    const touchBucket: relationalStore.ValuesBucket = { 'updatedAt': now }
    await DBHelper.safeUpdate(touchBucket, chatPred)
    return newId
  }

  /** All messages of a chat in chronological order. */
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

  /** Recent chats across all articles, newest activity first. */
  static async queryAiChats(limit: number = 50): Promise<Array<AiChat>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('ai_chats')
    predicates.orderByDesc('updatedAt').limitAs(limit > 0 ? limit : 50)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'articleId', 'title', 'model', 'createdAt', 'updatedAt'])
    try {
      const results: Array<AiChat> = []
      while (DBHelper.safeGoToNextRow(resultSet)) {
        const chat: AiChat = new AiChat()
        chat.id = DBHelper.safeGetLong(resultSet, 'id')
        chat.articleId = DBHelper.safeGetLong(resultSet, 'articleId')
        chat.title = DBHelper.safeGetString(resultSet, 'title')
        chat.model = DBHelper.safeGetString(resultSet, 'model')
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
      'SELECT chatId, COUNT(*) AS cnt FROM ai_messages GROUP BY chatId')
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
    const msgPred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('ai_messages')
    msgPred.equalTo('chatId', id)
    await DBHelper.safeDelete(msgPred)
    const chatPred: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('ai_chats')
    chatPred.equalTo('id', id)
    await DBHelper.safeDelete(chatPred)
  }

  static async clearAiChats(): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    await DBHelper.safeExecuteSql('DELETE FROM ai_messages')
    await DBHelper.safeExecuteSql('DELETE FROM ai_chats')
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
      // Create virtual table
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

  /** Cloud-sync upsert: match by URL, refresh metadata when present. */
  static async upsertFeedForSync(feed: RssFeed): Promise<boolean> {
    const all: Array<RssFeed> = await DBHelper.queryAllFeeds()
    let matched: RssFeed | null = null
    for (let i: number = 0; i < all.length; i++) {
      if (all[i].url === feed.url) {
        matched = all[i]
        break
      }
    }
    if (matched === null) {
      feed.lastSyncTime = 0
      feed.id = await DBHelper.insertFeed(feed)
      return true
    }
    feed.id = matched.id
    // Keep the local refresh bookkeeping; only subscription metadata travels.
    feed.lastSyncTime = matched.lastSyncTime
    // Validators describe THIS device's dialogue with its CDN edge — another
    // device's etag/lastModified is meaningless here and would re-arm a bad
    // 304 window. Keep the local pair whenever it is present; adopt the
    // archive's values only when the local side is empty (fresh install).
    if (matched.etag.length > 0) {
      if (feed.etag !== matched.etag) {
        hilog.info(DOMAIN, TAG, `cloud archive kept local validators for feed ${matched.id} (etag)`)
      }
      feed.etag = matched.etag
    }
    if (matched.lastModified.length > 0) {
      if (feed.lastModified !== matched.lastModified) {
        hilog.info(DOMAIN, TAG, `cloud archive kept local validators for feed ${matched.id} (lastModified)`)
      }
      feed.lastModified = matched.lastModified
    }
    // A non-positive interval would silence auto-refresh on this device
    // entirely — normalize to the archived value only when that is sane,
    // otherwise to the 60-minute default.
    if (feed.refreshIntervalMinutes <= 0) {
      feed.refreshIntervalMinutes = matched.refreshIntervalMinutes > 0 ? matched.refreshIntervalMinutes : 60
      hilog.info(DOMAIN, TAG,
        `cloud archive normalized feed ${matched.id} refresh interval to ${feed.refreshIntervalMinutes}`)
    }
    // The consecutive-304 streak is local network state and never travels
    // via the archive — keep the local counter (imported records carry 0).
    feed.notModifiedStreak = matched.notModifiedStreak
    await DBHelper.updateFeed(feed)
    return false
  }

  /** Cloud-sync upsert: match by URL, keep local ordering. */
  static async upsertWebsiteForSync(site: Website): Promise<boolean> {
    const all: Array<Website> = await DBHelper.queryAllWebsites()
    let matched: Website | null = null
    for (let i: number = 0; i < all.length; i++) {
      if (all[i].url === site.url) {
        matched = all[i]
        break
      }
    }
    if (matched === null) {
      site.id = await DBHelper.insertWebsite(site)
      return true
    }
    site.id = matched.id
    site.sortOrder = matched.sortOrder
    site.dateAdded = matched.dateAdded
    await DBHelper.updateWebsite(site)
    return false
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
        'refreshIntervalMinutes'])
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

  /**
   * Atomically replace the external directory index. Unlike Preferences,
   * relational storage is not limited to an 8192-character string value.
   */
  static async replaceExternalManagedPaths(
    rootUri: string,
    collectionDirs: Array<string>,
    itemDirs: Array<string>,
    itemIdsByDir: Map<string, number>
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
        if (buckets.length > 0) await store.batchInsert('external_managed_paths', buckets)
      })
    } catch (e) {
      throw new Error(`External path index update failed: ${(e as Error).message}`)
    }
  }

  static queryExternalManagedPathsSync(
    rootUri: string,
    pathType: string,
    itemId: number = -1
  ): Array<string> {
    const paths: Array<string> = []
    if (!DBHelper.store || rootUri.length === 0) return paths
    const sql: string = itemId >= 0 ?
      'SELECT relativePath FROM external_managed_paths WHERE rootUri = ? AND pathType = ? AND itemId = ? ORDER BY relativePath' :
      'SELECT relativePath FROM external_managed_paths WHERE rootUri = ? AND pathType = ? ORDER BY relativePath'
    const bindArgs: Array<relationalStore.ValueType> = itemId >= 0 ?
      [rootUri, pathType, itemId] : [rootUri, pathType]
    let resultSet: relationalStore.ResultSet | null = null
    try {
      resultSet = DBHelper.store.querySqlSync(sql, bindArgs)
      while (DBHelper.safeGoToNextRow(resultSet)) {
        paths.push(DBHelper.safeGetString(resultSet, 'relativePath'))
      }
    } catch (e) {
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

  static async insertAttachment(attachment: Attachment): Promise<string> {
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
    // Attachment IDs are local storage handles. Replacing on an ID collision
    // could silently re-parent an existing PDF to a different item, so fail
    // instead. Cross-device attachment identity is the PDF SHA-256 stored in
    // synchronization metadata.
    await DBHelper.runTransaction<void>(async (): Promise<void> => {
      await DBHelper.insertUnlocked('attachments', valueBucket, false)
      if (attachment.isPrimary) {
        const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
        predicates.equalTo('id', attachment.itemId)
        const flagValues: relationalStore.ValuesBucket = {
          'hasPrimaryAttachment': 1,
          'dateModified': Date.now()
        }
        await DBHelper.updateUnlocked(flagValues, predicates)
      }
    })
    await DBHelper.recordCloudSyncEvent(attachment.itemId, attachment.id, 'create')
    return attachment.id
  }

  /** Atomic V2 migration commit: attachment ownership, cached flag, and legacy path cleanup. */
  static async commitMigratedAttachment(attachment: Attachment): Promise<void> {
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
      await DBHelper.insertUnlocked('attachments', attachmentValues, false)
      const articlePredicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('local_articles')
      articlePredicates.equalTo('id', attachment.itemId)
      const articleValues: relationalStore.ValuesBucket = {
        'filePath': '',
        'fileType': 'pdf',
        'dateModified': Date.now(),
        'hasPrimaryAttachment': attachment.isPrimary ? 1 : 0
      }
      await DBHelper.updateUnlocked(articleValues, articlePredicates)
    })
  }

  static async queryAttachmentsByItemId(itemId: number): Promise<Array<Attachment>> {
    if (!DBHelper.store) return []
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
    predicates.equalTo('itemId', itemId)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'itemId', 'fileName', 'relativePath', 'fileSize', 'mimeType', 'isPrimary', 'createdTime'])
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
      'SELECT id, itemId, fileName, relativePath, fileSize, mimeType, isPrimary, createdTime ' +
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

  static async queryPrimaryAttachment(itemId: number): Promise<Attachment | null> {
    if (!DBHelper.store) return null
    const sql: string = `SELECT id, itemId, fileName, relativePath, fileSize, mimeType, isPrimary, createdTime FROM attachments WHERE itemId = ${itemId} AND isPrimary = 1 LIMIT 1`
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
    const sql: string = `UPDATE local_articles SET hasPrimaryAttachment = ` +
      `CASE WHEN EXISTS (SELECT 1 FROM attachments a WHERE a.itemId = local_articles.id ` +
      `AND a.isPrimary = 1) THEN 1 ELSE 0 END WHERE hasPrimaryAttachment != ` +
      `CASE WHEN EXISTS (SELECT 1 FROM attachments a WHERE a.itemId = local_articles.id ` +
      `AND a.isPrimary = 1) THEN 1 ELSE 0 END`
    await DBHelper.safeExecuteSql(sql)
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

  static async queryAttachmentById(hexId: string): Promise<Attachment | null> {
    if (!DBHelper.store) return null
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
    predicates.equalTo('id', hexId)
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuery(predicates,
      ['id', 'itemId', 'fileName', 'relativePath', 'fileSize', 'mimeType', 'isPrimary', 'createdTime'])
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

  static async deleteAttachment(hexId: string): Promise<void> {
    if (!DBHelper.store) throw new Error('DBHelper.store is not initialized')
    // Look up the itemId before deleting so we can update the hasPrimaryAttachment flag
    const attachment: Attachment | null = await DBHelper.queryAttachmentById(hexId)
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('attachments')
    predicates.equalTo('id', hexId)
    await DBHelper.safeDelete(predicates)
    // Re-check if the article still has any primary attachment
    if (attachment !== null) {
      const remaining: Attachment | null = await DBHelper.queryPrimaryAttachment(attachment.itemId)
      await DBHelper.updateHasPrimaryAttachment(attachment.itemId, remaining !== null)
      await DBHelper.touchLiteratureItemForSync(attachment.itemId, attachment.id, 'delete')
    }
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
      ['id', 'itemId', 'fileName', 'relativePath', 'fileSize', 'mimeType', 'isPrimary', 'createdTime'])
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
      ['id', 'itemId', 'fileName', 'relativePath', 'fileSize', 'mimeType', 'isPrimary', 'createdTime'])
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
      'SELECT id, itemId, fileName, relativePath, fileSize, mimeType, isPrimary, createdTime ' +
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
      'SELECT remotePath FROM cloud_sync_objects WHERE syncState = ? ORDER BY remotePath ASC',
      ['synced'])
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
  static async queryCloudSyncPdfPathByItem(itemId: number): Promise<string> {
    if (!DBHelper.store || itemId <= 0) return ''
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT remotePath FROM cloud_sync_objects WHERE itemId = ? AND syncState = 'synced' " +
      'AND remotePath LIKE ? ORDER BY remotePath DESC LIMIT 1', [itemId, '%.pdf'])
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
  static async queryCloudSyncMetaPathByItem(itemId: number): Promise<string> {
    if (!DBHelper.store || itemId <= 0) return ''
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      "SELECT remotePath FROM cloud_sync_objects WHERE itemId = ? AND syncState = 'synced' " +
      'AND remotePath LIKE ? LIMIT 1', [itemId, '%objects/meta/%'])
    try {
      if (!DBHelper.safeGoToNextRow(resultSet)) return ''
      return DBHelper.safeGetString(resultSet, 'remotePath')
    } finally {
      DBHelper.safeClose(resultSet)
    }
  }

  static async isCloudSyncObjectCurrent(
    remotePath: string,
    sha256: string,
    revision: number
  ): Promise<boolean> {
    if (!DBHelper.store || remotePath.length === 0) return false
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT sha256, revision FROM cloud_sync_objects ' +
      'WHERE remotePath = ? AND syncState = ? LIMIT 1', [remotePath, 'synced'])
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
    syncState: string
  ): Promise<void> {
    if (!DBHelper.store || objectKey.length === 0 || remotePath.length === 0) return
    await DBHelper.safeExecuteSql(
      'INSERT OR REPLACE INTO cloud_sync_objects ' +
      '(objectKey, itemId, itemKey, attachmentId, localPath, remotePath, sha256, etag, revision, syncState, modifiedAt) ' +
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [objectKey, itemId, itemKey, attachmentId, localPath, remotePath, sha256, '',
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

  /** Maintenance: forget every tracked cloud object (cloud data reset). */
  static async deleteAllCloudSyncObjects(): Promise<void> {
    if (!DBHelper.store) return
    await DBHelper.safeExecuteSql('DELETE FROM cloud_sync_objects', [])
  }

  /** Return this item's stable sync key, generating one on first use. The
   * key is the cross-device identity for the item's cloud artifacts —
   * Zotero-style: client-generated, immutable for the item's lifetime. */
  static async ensureItemSyncKey(itemId: number): Promise<string> {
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
    const generated: string = util.generateRandomUUID(true)
    try {
      await DBHelper.safeExecuteSql(
        'INSERT OR IGNORE INTO item_sync_keys (itemId, syncKey) VALUES (?, ?)',
        [itemId, generated])
    } catch (insertError) {
      hilog.warn(DOMAIN, TAG, `ensureItemSyncKey insert failed: ${(insertError as Error).message}`)
    }
    // Re-read: a concurrent writer may have won the INSERT OR IGNORE.
    const reread: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT syncKey FROM item_sync_keys WHERE itemId = ? LIMIT 1', [itemId])
    try {
      if (DBHelper.safeGoToNextRow(reread)) {
        return DBHelper.safeGetString(reread, 'syncKey')
      }
    } finally {
      DBHelper.safeClose(reread)
    }
    return generated
  }

  static async recordCloudSyncEvent(
    itemId: number,
    attachmentId: string,
    operation: string
  ): Promise<void> {
    if (!DBHelper.store || itemId <= 0) return
    const now: number = Date.now()
    if (operation === 'delete') {
      await DBHelper.safeExecuteSql(
        'INSERT OR REPLACE INTO cloud_sync_tombstones ' +
        '(objectKey, itemKey, attachmentId, remotePath, deletedAt, revision, deviceId, acknowledgedAt) ' +
        'SELECT objectKey, itemKey, attachmentId, remotePath, ?, ?, ?, ? FROM cloud_sync_objects ' +
        'WHERE itemId = ? AND (? = ? OR attachmentId = ?)',
        [now, now, '', 0, itemId, attachmentId, '', attachmentId])
    } else if (operation === 'restore') {
      await DBHelper.safeExecuteSql(
        'DELETE FROM cloud_sync_tombstones WHERE objectKey IN ' +
        '(SELECT objectKey FROM cloud_sync_objects WHERE itemId = ?)', [itemId])
    }
    await DBHelper.safeExecuteSql(
      'INSERT INTO cloud_sync_events ' +
      '(itemId, itemKey, attachmentId, operation, revision, createdAt, deviceId, status, retryCount) ' +
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [itemId, '', attachmentId, operation, now, now, '', 'pending', 0])
    const version: number = AppStorage.get<number>('cloudSyncDataVersion') ?? 0
    AppStorage.setOrCreate<number>('cloudSyncDataVersion', version + 1)
  }

  /** Whether THIS item still has local edits that were never pushed. */
  static async hasPendingCloudSyncEventForItem(itemId: number): Promise<boolean> {
    if (!DBHelper.store) return false
    const resultSet: relationalStore.ResultSet = await DBHelper.safeQuerySql(
      'SELECT id FROM cloud_sync_events WHERE itemId = ? AND status = ? LIMIT 1',
      [itemId, 'pending'])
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

  static async completeCloudSyncEventsCreatedBefore(createdAt: number): Promise<void> {
    if (!DBHelper.store || createdAt <= 0) return
    await DBHelper.safeExecuteSql(
      'UPDATE cloud_sync_events SET status = ? WHERE status = ? AND createdAt <= ?',
      ['completed', 'pending', createdAt])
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
    await DBHelper.recordCloudSyncEvent(itemId, attachmentId, operation)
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
    return attachment
  }
}
