// Run with Node 22.13+ using `node --test tools/regression/cloud.cjs`. All I/O is in memory.
'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { createHash } = require('node:crypto')
const { readFileSync } = require('node:fs')
const { stripTypeScriptTypes } = require('node:module')
const { DatabaseSync } = require('node:sqlite')
const path = require('node:path')

function load(name, env, exports = name) {
  const file = path.join(__dirname, '../../entry/src/main/ets/services', name + '.ets')
  const source = readFileSync(file, 'utf8')
    .replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm, '').replace(/^export /gm, '')
  return Function(...Object.keys(env), stripTypeScriptTypes(source) + '\nreturn ' + exports)(...Object.values(env))
}

const noop = () => {}
const bytes = text => new TextEncoder().encode(text).buffer
const text = data => new TextDecoder().decode(data)
const http = { RequestMethod: { GET: 'GET', PUT: 'PUT', DELETE: 'DELETE', HEAD: 'HEAD' }, HttpDataType: {} }
const Sha256Compat = load('../utils/Sha256Compat', {
  canIUse: () => false,
  util: { TextEncoder: class { encodeInto(value) { return new TextEncoder().encode(value) } } }
}, 'Sha256Compat')
const { WebDavClient, WebDavResponse } = load('WebDavClient', { http }, '{WebDavClient, WebDavResponse}')
const reply = (status, etag, value = '') => Object.assign(new WebDavResponse(), {
  status, ok: status >= 200 && status < 300, body: bytes(value), headers: { etag }
})

test('a missing second PDF cannot publish an incomplete item zip over the cloud copy', async () => {
  let compressed = 0
  const attachments = [{ id: 'a', path: 'a.pdf' }, { id: 'b', path: '' }]
  const sync = load('CloudSyncService', {
    DBHelper: { queryAttachmentsByItemId: () => attachments },
    LibraryTransferService: { buildSingleItemArchiveJson: (_id,_ctx,_arg,_pins,hashes) => {
      for (const a of attachments) hashes.set(a.id,'digest')
      return 'metadata'
    }, safeSegment: value => value },
    StorageService: { resolveAttachmentPath: a => a.path, sha256File: () => 'digest' },
    fs: { OpenMode: {}, open: () => ({fd: 1}), close: noop, write: noop, copyFile: noop },
    zlib: { CompressLevel: {}, compressFile: () => { compressed++ } }
  })
  sync.ensureDirectory = sync.removeTreeSafe = noop
  await assert.rejects(sync.buildItemZip(1, { cacheDir: 'mock' }), /Missing PDF for attachment b/)
  assert.equal(compressed, 0)
  attachments[1].path = 'b.pdf'
  assert.match(await sync.buildItemZip(1, { cacheDir: 'mock' }), /item\.zip$/)
  assert.equal(compressed, 1)
})

function fixture(HuaweiCloudClient = class {}) {
  const files = new Map()
  const fs = {
    statSync: () => ({ size: 410, mtime: state.mtime ?? 1, ctime: 1 }),
    unlink: file => files.delete(file),
    rename: (from,to) => { if(!files.has(from))throw Error('ENOENT');files.set(to,files.get(from));files.delete(from) },
    OpenMode: { READ_ONLY: 0, READ_WRITE: 1, CREATE: 2, TRUNC: 4, APPEND: 8 },
    open(file, flags) {
      if (flags & 4) files.set(file, new ArrayBuffer(0))
      return { fd: file }
    },
    write(fd, data) {
      if(state.shortWrite){files.set(fd,data.slice(0,1));return 1}
      files.set(fd, bytes(text(files.get(fd)) + text(data)))
      return data.byteLength
    },
    close:()=>{if(state.failClose)throw Error('close failed')},
    stat: file => ({ size: files.get(file).byteLength }),
    read(fd, target) { new Uint8Array(target).set(new Uint8Array(files.get(fd))) }
  }
  const state = {
    etag: '"old"', sha: 'previous', forced: 0, imports: [], writes: [], pdfPasses: 0,
    remote: reply(200, '"A"', 'A'), failImport: false, localSha: 'current'
  }
  const client = new WebDavClient('', '', '')
  client.listCollection = () => ({ ok: true, entries: [] })
  client.getText = async () => null
  client.head = client.getBuffer = async () => state.remote
  client.requestWithExtraHeader = async (method, path, type, body, timeout, headers) => {
    state.writes.push({ method, headers, value: text(body) })
    if (state.remote ? headers['If-Match'] !== state.remote.headers.etag : headers['If-None-Match'] !== '*') {
      return reply(412)
    }
    state.remote = reply(200, '"uploaded"', text(body))
    return reply(201, '"uploaded"')
  }
  const PreferencesUtil = {
    getCloudProvider: () => 'webdav', getCloudRemoteDir: () => '', getCloudPushBlockedUntil: () => 0,
    cloudTargetPrefix: () => 'webdav|test|', addCloudPdfPulledTotal: n => { state.pulled = n },
    getCloudRemoteEtag: () => state.etag, setCloudRemoteEtag: value => { state.etag = value },
    getCloudPushedSha: () => state.sha, setCloudPushedSha: value => { state.sha = value },
    getCloudLastForcedPullAt: () => state.forced, setCloudLastForcedPullAt: value => { state.forced = value },
    getCloudLastSuccessAt: () => 0, isCloudSyncConfigured: () => false,
    setCloudLastSuccess: () => { state.successMarked = true }, setCloudLastPushAt: noop, setCloudLastSync: noop
  }
  const LibraryTransferService = {
    importLibraryFile(file, context, computeContentSha) {
      const value = text(files.get(file))
      state.imports.push(value)
      return { success: !state.failImport, merged: 1, message: 'failed import',
        contentSha: computeContentSha ? state.remoteContentSha : '' }
    },
    exportLibraryFile(file) {
      files.set(file, bytes(state.localSha + '/' + state.imports.join(',')))
      return { success: true, contentSha: state.localSha, annotationRevisions: new Map([[1, state.imports.length]]) }
    }
  }
  const db = { promoteAllReadSnapshots: noop, completeCloudSyncEventsCreatedBefore: () => { state.completed = true },
    completePublishedAnnotations: revisions => { state.published = revisions.get(1) } }
  const sync = load('CloudSyncService', {
    fs, WebDavClient, WebDavResponse, PreferencesUtil, LibraryTransferService, Sha256Compat,
    StorageService: { resolveAttachmentPath: a => a.missing ? '' : 'paper.pdf',
      hasPdfEnvelope:()=>!!state.compacted,sha256File:path=>{
        if(path==='mounted.zip')return Sha256Compat.hashString(state.mountedZip??'file')
        return files.has(path)?createHash('sha256').update(new Uint8Array(files.get(path))).digest('hex'):'new'
      } }, LiteratureItem: class {},
    HuaweiCloudClient, hilog: { info: noop, warn: noop, error: noop },
    DBHelper: db, AppStorage: { get: () => state.pdfVersion, setOrCreate: (_, n) => { state.pdfVersion = n } },
    $r: key => ({ id: key }), I18nUtil: { getString: (_, id) => id }
  })
  const { uploadItemZips, downloadItemZips, ensureRemoteFolder } = sync
  Object.assign(sync, {
    clientFromConfig: () => client, syncProviderTransport: noop, ensureRemoteFolder: noop,
    ensureDirectory: noop, removeTreeSafe: noop, removeItemZipStagingDirs: noop,
    clearCloudConflictFlags: noop, bumpFeedAndWebsiteVersions: noop,
    uploadItemZips: () => { state.pdfPasses++; return 0 }, downloadItemZips: () => 0
  })
  return { sync, client, state, db, files, fs, LibraryTransferService, uploadItemZips, downloadItemZips, PreferencesUtil, ensureRemoteFolder,
    run: () => sync.uploadArchive({ cacheDir: 'cache' }, noop, false) }
}

function zipReceipts(db, client, prefix = () => 'webdav|test|') {
  const receipts = new Map()
  db.queryZipReceipt = key => receipts.get(key) ?? null
  db.upsertCloudSyncObject = (path, itemId, key, aid, src, remote, sha256, rev, status, etag) =>
    receipts.set(path, { itemId, sha256, etag })
  const head = client.head.bind(client)
  client.head = path => {
    if (!path.endsWith('.zip')) return head(path)
    const record = receipts.get(prefix() + path.split('/').slice(-2).join('/'))
    return record ? reply(200, record.etag) : null
  }
  return receipts
}

test('old pre-import ETags are ignored on upgrade and new ETags remain provider-specific', () => {
  const prefs = load('../utils/PreferencesUtil', { Sha256Compat }, 'PreferencesUtil')
  const data = new Map([['cloudRemoteEtag', '"stale"'], ['huaweiCloudRemoteEtag', '"stale"']])
  prefs.prefs = {
    getSync: (key, fallback) => data.get(key) ?? fallback,
    putSync: (key, value) => data.set(key, value),
    flush: async () => {}
  }
  for (const provider of ['webdav', 'huawei']) {
    prefs.getCloudProvider = () => provider
    assert.equal(prefs.getCloudRemoteEtag(), '')
    prefs.setCloudRemoteEtag(provider)
    assert.equal(prefs.getCloudRemoteEtag(), provider)
  }
})

test('failed import does not acknowledge the ETag or restart the forced pull timer', async () => {
  for (const old of ['"old"', '"A"']) {
    const { state, run } = fixture()
    state.etag = old
    state.failImport = true
    assert.equal((await run()).success, false)
    assert.equal(state.etag, old)
    assert.equal(state.forced, 0)
    assert.equal(state.writes.length, 0)
    state.failImport = false
    assert.equal((await run()).success, true)
    assert.deepEqual(state.imports, ['A', 'A'])
  }
})

test('GET and PUT are bound to the same revision, and 412 recomputes the snapshot and hash', async () => {
  const { state, run, client } = fixture()
  client.getBuffer = async () => {
    const current = state.remote
    state.remote = reply(200, '"B"', 'B')
    if (current.headers.etag === '"B"') state.localSha = 'merged'
    return current
  }
  assert.equal((await run()).success, true)
  assert.deepEqual(state.writes.map(w => w.headers), [{ 'If-Match': '"A"' }, { 'If-Match': '"B"' }])
  assert.equal(state.writes.at(-1).value, 'merged/A,B')
  assert.equal(state.published, 2)
  assert.equal(state.sha, 'merged')
  assert.equal(state.etag, '"uploaded"')
})

test('first publication uses create-only PUT and merges a concurrent creation', async () => {
  const { state, run, client } = fixture()
  client.head = async () => null
  let first = true
  client.getBuffer = async () => {
    if (!first) return state.remote
    first = false
    return null
  }
  assert.equal((await run()).success, true)
  assert.deepEqual(state.writes.map(w => w.headers), [{ 'If-None-Match': '*' }, { 'If-Match': '"A"' }])
  assert.deepEqual(state.imports, ['A'])
})

test('Huawei main archive guards both create and update, remerging after a daemon delivery', async () => {
  for (const creating of [false, true]) {
    class Huawei {}
    const { state, sync, client, run } = fixture(Huawei)
    if (creating) state.remote = null
    const tags = []
    const provider = Object.assign(new Huawei(), { head: client.head, getBuffer: client.getBuffer,
      getText: client.getText, putBuffer(path, data, tag) {
        tags.push(tag)
        if (tags.length === 1) {
          state.remote = reply(200, '"B"', 'B')
          return reply(412)
        }
        return reply(201, '"published"')
      } })
    sync.clientFromConfig = () => provider
    const result = await run()
    assert.equal(result.success, true, result.message)
    assert.deepEqual(tags, [creating ? '' : '"A"', '"B"'])
    assert.deepEqual(state.imports, creating ? ['B'] : ['A', 'B'])
    assert.equal(state.etag, '"published"')
  }
})

test('missing, weak and wildcard validators never authorize replacement', async () => {
  for (const etag of ['', 'W/"abc"', '*']) {
    const { state, run } = fixture()
    state.remote.headers.etag = etag
    assert.equal((await run()).success, false)
    assert.equal(state.writes.length, 0)
    assert.deepEqual(state.imports, ['A'])
  }
})

test('PUT without returned ETag uses the next verified download instead of re-uploading', async () => {
  const { state, run, client } = fixture()
  const put = client.requestWithExtraHeader
  client.requestWithExtraHeader = async (...args) => {
    await put(...args)
    return reply(204, '')
  }
  assert.equal((await run()).success, true)
  assert.equal(state.etag, '')
  state.remoteContentSha = state.localSha
  assert.equal((await run()).success, true)
  assert.equal(state.imports.length, 2)
  assert.equal(state.etag, '"uploaded"')
  assert.equal(state.writes.length, 1)
  assert.equal((await run()).success, true)
  assert.equal(state.imports.length, 2)
  assert.equal(state.writes.length, 1)
})

test('range download pins every chunk to the probe revision and validates the server response', async () => {
  for (const variant of ['ok', 'changed', 'short', 'wrong range', 'whole', 'deleted']) {
    const { state, run, client, sync } = fixture()
    sync.RANGE_CHUNK = 2
    client.getBuffer = async () => reply(409)
    const put = client.requestWithExtraHeader
    const ranges = []
    client.requestWithExtraHeader = async (...args) => {
      if (args[0] === 'PUT') return put(...args)
      const headers = args.at(-1)
      ranges.push(headers)
      const range = headers.Range.slice(6)
      const part = reply(206, '"A"', { '0-0': 'a', '0-1': 'ab', '2-3': 'cd' }[range])
      part.headers['content-range'] = 'bytes ' + range + '/4'
      if (range === '2-3') {
        if (variant === 'changed') part.headers.etag = '"B"'
        if (variant === 'short') part.body = bytes('c')
        if (variant === 'wrong range') part.headers['content-range'] = 'bytes 0-1/4'
        if (variant === 'whole') part.status = 200
        if (variant === 'deleted') return reply(404)
      }
      return part
    }
    assert.equal((await run()).success, variant === 'ok', variant)
    assert.deepEqual(ranges.map(r => r['If-Match']), [undefined, '"A"', '"A"'])
    assert.deepEqual(state.imports, variant === 'ok' ? ['abcd'] : [])
    assert.equal(state.writes.length, variant === 'ok' ? 1 : 0)
  }
})

test('different export times yield the same content hash, suppressing only the archive PUT', async () => {
  const transfer = load('LibraryTransferService', {
    fs: { write: (fd, bytes) => bytes.byteLength },
    util: { TextEncoder: class { encodeInto(str) { return new TextEncoder().encode(str) } } }
  })
  async function digest(exportedAt, title) {
    const hash = createHash('sha256')
    await transfer.writeJsonlRecord(1, { recordType: 'header', exportedAt }, hash)
    await transfer.writeJsonlRecord(1, { recordType: 'item', title }, hash)
    return hash.digest('hex')
  }
  const { state, run } = fixture()
  state.localSha = await digest(1000, '论文')
  assert.equal((await run()).success, true)
  state.localSha = await digest(2000, '论文')
  assert.equal((await run()).success, true)
  assert.equal(state.writes.length, 1)
  assert.equal(state.pdfPasses, 2)
  state.localSha = await digest(3000, '更新')
  assert.equal((await run()).success, true)
  assert.equal(state.writes.length, 2)
  state.remote = null
  assert.equal((await run()).success, true)
  assert.deepEqual(state.writes[2].headers, { 'If-None-Match': '*' })
})

test('412 after cached HEAD commits the re-pulled ETag and notifies the UI even if no PUT is needed', async () => {
  const { state, client, run } = fixture()
  state.etag = '"A"'
  state.forced = Date.now()
  state.remoteContentSha = state.localSha
  client.head = async () => {
    const old = state.remote
    state.remote = reply(200, '"B"', 'B')
    return old
  }
  const result = await run()
  assert.equal(result.success, true)
  assert.equal(result.changed, true)
  assert.equal(state.etag, '"B"')
  assert.equal(state.sha, state.localSha)
  assert.equal((await run()).changed, false)
  assert.deepEqual(state.imports, ['B'])
  assert.equal(state.writes.length, 1)
})

test('failed ZIP, HTTP rejection and request budget retain pending events until retry succeeds', async () => {
  for (const failure of ['missing', 'http', 'budget']) {
    const { sync, client, state, run, uploadItemZips, db } = fixture()
    state.etag = '"A"'
    state.forced = Date.now()
    state.sha = state.localSha
    const synced = zipReceipts(db, client)
    Object.assign(db, {
      queryAllLiteratureItems: () => [{ id: 1 }, { id: 2 }], queryAttachmentsByItemId: () => [{}]
    })
    let retry = false
    Object.assign(sync, {
      uploadItemZips, identityKeyFor: item => String(item.id), itemZipName: id => id + '.zip',
      buildItemZip: id => {
        if (id === 2 && !retry && failure === 'missing') throw new Error('Missing PDF')
        return 'work/' + id + '.zip'
      },
      readAllBytes: () => bytes('zip')
    })
    const puts = []
    client.putBufferIfMatch = async name => {
      puts.push(name)
      return reply(name === '2.zip' && !retry && failure === 'http' ? 503 : 200, '"published"')
    }
    const previous = WebDavClient.budgetExhausted
    try {
      WebDavClient.budgetExhausted = () => !retry && failure === 'budget' && synced.size > 0
      const failed = await run()
      assert.equal(failed.success, false)
      assert.match(failed.message, /cloud_zip_upload_pending/)
      assert.equal(state.completed, undefined)
      assert.equal(state.published, 0)
      assert.equal(state.successMarked, undefined)
      assert.deepEqual([...synced.keys()], ['webdav|test|1.zip'])
      retry = true
      assert.equal((await run()).success, true)
      assert.equal(state.completed, true)
      assert.equal(state.successMarked, true)
      assert.equal(puts.filter(name => name === '1.zip').length, 1)
      assert.equal(synced.size, 2)
    } finally {
      WebDavClient.budgetExhausted = previous
    }
  }
})

test('a downloaded ZIP merged into an existing article refreshes the PDF indicator only for new files', async () => {
  for (const attachments of [0, 2]) {
    const { state, sync, db, downloadItemZips, LibraryTransferService, run } = fixture()
    state.etag = '"A"'
    state.forced = Date.now()
    state.localSha = state.sha
    db.queryLiteratureItemsWithoutPdf = (_, __, prefix) => {
      assert.equal(prefix, 'webdav|test|absent|zip|')
      return [{ id: 1, title: 'paper' }]
    }
    Object.assign(sync, { downloadItemZips, identityKeyFor: () => 'key', itemZipName: () => 'item.zip' })
    LibraryTransferService.importLibraryFile = () => ({ success: true, imported: 0, merged: 1, attachments })
    const result = await run()
    assert.equal(result.success, true)
    assert.equal(result.changed, attachments > 0)
    assert.equal(state.pdfVersion ?? 0, attachments ? 1 : 0)
    assert.equal(state.pulled ?? 0, attachments)
  }
})

test('adding an attachment invalidates a ZIP even with an unchanged article revision', async () => {
  const { sync, client, db, state, run, uploadItemZips } = fixture()
  state.etag = '"A"'
  state.forced = Date.now()
  state.localSha = state.sha
  const files = [{ id: 'original', fileName: 'paper.pdf', isPrimary: true, fileSize: 100 }]
  const receipts = zipReceipts(db, client)
  Object.assign(db, {
    queryAllLiteratureItems: () => [{ id: 1, dateModified: 10 }],
    queryAttachmentsByItemId: () => files
  })
  Object.assign(sync, { uploadItemZips, identityKeyFor: () => 'doi:10.1/t',
    buildItemZip: () => 'archive.zip', readAllBytes: () => bytes('zip') })
  let puts = 0
  client.putBufferIfMatch = () => { puts++; return reply(200, '"tag' + puts + '"') }
  assert.equal((await run()).success, true)
  files.push({ id: 'second', fileName: 'appendix.pdf', isPrimary: false, fileSize: 90 })
  assert.equal((await run()).changed, true)
  assert.equal(puts, 2)
  files.reverse()
  assert.equal((await run()).changed, false)
  assert.equal(puts, 2)
  files[0].id = 'replacement'
  assert.equal((await run()).changed, true)
  assert.equal(puts, 3)
  state.mtime = 2
  assert.equal((await run()).changed, true)
  assert.equal(puts, 4)
  assert.equal(receipts.size, 1)
})

test('cloud identity distinguishes coauthors and links, and rejects a colliding legacy package before import', async () => {
  const db = { prepareImport: noop, citationPeers:()=>[item], itemSyncOrigin:()=>'', findLiteratureItemIdByIdentity: () => 1, queryActiveLiteratureItemById: () => item,
    artifactAddressConflict:()=>false, archiveHint:()=>'', queryAttachmentsByItemId: () => [] }
  const LibraryTransferService = load('LibraryTransferService', {
    ServiceMsg: { format: key => key }, zlib: { decompressFile: noop }, hilog: { error: noop },
    DBHelper: db, StorageService: { resumeImportFiles: noop }, Sha256Compat, LiteratureItem: class {}
  })
  const sync = load('CloudSyncService', { LibraryTransferService, LiteratureItem: class {}, Sha256Compat, WebDavClient, HuaweiCloudClient: class {},
    PreferencesUtil: { getCloudRemoteDir: () => '', getCloudProvider: () => 'webdav', cloudTargetPrefix:()=> 'test|' } })
  const item = { id: 1, title: '同名', year: 2020, author: 'A, B', link: 'https://example.org/a' }
  const other = { ...item, author: 'A, C' }
  const key = await sync.identityKeyFor(item)
  const old = LibraryTransferService.legacyItemIdentity(item)
  assert.equal(LibraryTransferService.legacyItemIdentity(other), old)
  assert.notEqual(await sync.itemZipName(key), await sync.itemZipName(await sync.identityKeyFor(other)))
  assert.notEqual(key, await sync.identityKeyFor({ ...item, link: 'https://example.org/b' }))
  const doi = { ...item, doi: '10.1234/ABC' }
  assert.equal(await sync.identityKeyFor(doi), LibraryTransferService.legacyItemIdentity(doi))
  const client = new WebDavClient('', '', '')
  const calls = []
  sync.downloadArchiveTo = (_, name, target, transfer) => {
    calls.push(name)
    transfer.status = 404
    return calls.length === 3
  }
  assert.equal(await sync.downloadItemZip(client, item, key, 'tmp', new WebDavResponse()), true)
  const beforeLink = await sync.itemZipName(await sync.identityKeyFor({...item, link: ''}))
  assert.deepEqual(calls, [await sync.itemZipName(key), beforeLink, await sync.itemZipName(old)])
  sync.downloadArchiveTo = (_, name, target, transfer) => {
    transfer.status = name === beforeLink ? 200 : 404
    transfer.headers.etag = '"original"'
    return transfer.status === 200
  }
  const transfer = new WebDavResponse()
  assert.equal(await sync.downloadItemZip(client, item, key, 'tmp', transfer), true)
  assert.equal(transfer.headers.etag, '', 'old revision cannot be used to update the new key')
  let imported = 0
  let records = [other]
  Object.assign(LibraryTransferService, {
    ensureDirectory: noop, copyFileContents: noop, removeCreatedTree: noop, findArchivePackageRoot: () => 'root',
    readJsonlRecords: async (_, handle) => {
      await handle(JSON.stringify({ recordType: 'header', kind: 'citeora-library', schemaVersion: 2 }))
      for (const row of records) await handle(JSON.stringify({ recordType: 'item', item: { item: row, attachments: [{}] } }))
      await handle(JSON.stringify({ recordType: 'end', itemCount: records.length, attachmentCount: 1 }))
    },
    importLibrary: () => { imported++; return { success: true } }
  })
  const attempt = () => LibraryTransferService.importLibraryFile('archive.zip', { cacheDir: 'mock' }, false, key)
  assert.equal((await attempt()).success, false)
  records = [item, other]
  assert.equal((await attempt()).success, false)
  assert.equal(imported, 0)
  records = [item]
  assert.equal((await attempt()).success, true)
  assert.equal(imported, 1)
  const restore = () => LibraryTransferService.importLibraryFile('archive.zip', { cacheDir: 'mock' }, false, key, item)
  records = [{ ...item, link: '' }]
  LibraryTransferService.importAttachments = (_, id, root, ctx, refs) => {
    refs.add('local-file')
    return { imported: 1, failed: 0 }
  }
  LibraryTransferService.finalizeImportExecution = s => ({...s.result, success: true})
  const restored = await restore()
  assert.equal(restored.success, true)
  assert.equal(restored.attachments, 1)
  assert.equal(restored.pdfAttachmentReferences, 1)
  assert.equal(imported, 1, 'only attachments can be imported from a stale ZIP')
  db.findLiteratureItemIdByIdentity = () => 0
  const ambiguous = await restore()
  assert.equal(ambiguous.success, false, 'ambiguous missing-link package refused')
  assert.equal(ambiguous.zipIdentityMismatch,true,'the next legacy candidate should still be attempted')
  records = [{ ...item, link: 'https://elsewhere/' }]
  assert.equal((await restore()).success, false)
  const legacy={...item}
  item.pages='421'
  const issueKey=await sync.identityKeyFor(item)
  const issueRestore=()=>LibraryTransferService.importLibraryFile('archive.zip',{cacheDir:'mock'},false,issueKey,item)
  records=[legacy]
  assert.equal((await issueRestore()).success,false,'ambiguous old citation must not supply a PDF')
  db.findLiteratureItemIdByIdentity=()=>item.id
  assert.equal((await issueRestore()).success,true,'old ZIP may predate pages')
  records=[{...item,pages:'999'}]
  const sibling=await issueRestore()
  assert.equal(sibling.success,false)
  assert.equal(sibling.zipIdentityMismatch,true)
})

test('ZIP with extra remote PDFs is merged on upgrade and again on a later ETag change', async () => {
  const { sync, db, client, state, uploadItemZips, LibraryTransferService, run } = fixture()
  state.etag = '"A"'
  state.forced = Date.now()
  state.sha = state.localSha
  const receipts = zipReceipts(db, client)
  const files = [{ id: 'a' }]
  const item = { id: 1, dateModified: 10 }
  const remotePath = 'webdav|test|attachments/test.zip'
  receipts.set(remotePath, { itemId: 1, sha256: '', etag: '' })
  db.queryAllLiteratureItems = () => [item]
  db.queryAttachmentsByItemId = () => files
  let version = 2
  let probes = 0
  let gets = 0
  let puts = 0
  Object.assign(sync, { uploadItemZips, identityKeyFor: () => 'doi:test', itemZipName: () => 'attachments/test.zip',
    buildItemZip: () => 'cache/out.zip', readAllBytes: () => bytes(files.map(f => f.id).join(',')) })
  client.listCollection = () => ({ ok: true, entries: version === 2 ? [] : [{ name: 'test.zip', etag: '"' + version + '"' }] })
  const head = client.head
  client.head = name => {
    if (!name.endsWith('.zip')) return head(name)
    probes++
    return reply(200, '"2"')
  }
  client.getBuffer = () => { gets++; return reply(200, '"' + version + '"', 'zip') }
  LibraryTransferService.importLibraryFile = (path, context, compute, key, target) => {
    assert.equal(target, item)
    assert.equal(key, 'doi:test')
    files.push({ id: 'remote-' + version })
    return { success: true, attachments: 1, pdfAttachmentReferences: version }
  }
  client.putBufferIfMatch = (path, body, tag) => {
    puts++
    assert.equal(tag, '"' + version + '"')
    assert.match(text(body), /local,remote-/)
    return puts === 1 ? reply(412) : reply(201, '"merged"')
  }
  assert.equal((await run()).success, true)
  assert.equal(probes, 1, 'incomplete listing was checked by HEAD')
  assert.equal(gets, 1)
  assert.equal(puts, 0)
  assert.equal(files.length, 2)
  version = 3
  assert.equal((await run()).success, true)
  assert.equal(files.length, 3)
  assert.equal((await run()).changed, false)
  assert.equal(gets, 2)
  assert.equal(puts, 0)
  files.push({id: 'local'})
  version = 4
  state.completed = false
  assert.equal((await run()).success, false, '412 cannot acknowledge pending changes')
  assert.equal(state.completed, false)
  assert.equal(receipts.get(remotePath).etag, '"3"')
  version = 5
  assert.equal((await run()).success, true)
  assert.equal(puts, 2)
  assert.equal(gets, 4)
  assert.equal(receipts.get(remotePath).etag, '"merged"')
})

test('missing physical PDF bypasses a matching receipt and merges remote additions without replacing the ZIP', async () => {
  const { sync, db, client, state, uploadItemZips, LibraryTransferService, run } = fixture()
  Object.assign(state, { etag: '"A"', forced: Date.now(), sha: state.localSha })
  const item = { id: 1, dateModified: 10 }
  const files = [{ id: 'a', isPrimary: true }]
  const receipts = zipReceipts(db, client)
  const path = 'webdav|test|attachments/test.zip'
  receipts.set(path, { itemId: 1, sha256: sync.attachmentManifest(files, {}), etag: '"2"' })
  files[0].missing = true
  db.queryAllLiteratureItems = () => [item]
  db.queryAttachmentsByItemId = () => files
  let gets = 0
  let puts = 0
  Object.assign(sync, { uploadItemZips, identityKeyFor: () => 'doi:test', itemZipName: () => 'attachments/test.zip',
    buildItemZip: () => 'out.zip', readAllBytes: () => bytes('partial') })
  client.getBuffer = () => { gets++; return reply(200, '"2"', 'zip') }
  client.putBufferIfMatch = () => { puts++; return reply(201, '"wrong"') }
  LibraryTransferService.importLibraryFile = () => {
    files[0].missing = false
    files.push({ id: 'b' })
    return { success: true, attachments: 2, pdfAttachmentReferences: 2 }
  }
  assert.equal((await run()).success, true)
  assert.equal(gets, 1)
  assert.equal(state.pulled, 2)
  assert.equal((await run()).changed, false)
  assert.equal(gets, 1)
  files[0].missing = true
  receipts.clear()
  assert.equal((await run()).success, false, 'nothing to restore from')
  assert.equal(puts, 0)
  assert.equal(files.length, 2)
})

test('ZIP dedup promotes an existing supplement atomically, preserves another primary and can roll back',async t=>{
  const sql=new DatabaseSync(':memory:')
  t.after(()=>sql.close())
  sql.exec("CREATE TABLE local_articles(id,deletedAt,hasPrimaryAttachment); INSERT INTO local_articles VALUES(1,0,0);"+
    "CREATE TABLE attachments(id,itemId,fileName,relativePath,isPrimary,createdTime,fileSize);"+
    "INSERT INTO attachments VALUES('00000001',1,'extra.pdf','local/extra.pdf',0,11,200);"+
    "CREATE TABLE cloud_sync_events(id INTEGER PRIMARY KEY,itemId,attachmentId,operation,revision,createdAt,status);"+
    "INSERT INTO cloud_sync_events VALUES(91,1,'00000001','update',10,10,'pending')")
  const migration=readFileSync(path.join(__dirname,'../../entry/src/main/ets/model/DBHelper.ets'),'utf8')
    .match(/"(ALTER TABLE attachments ADD COLUMN promotionDigest [^"]+)"/)[1]
  sql.exec(migration)
  class RdbPredicates {
    constructor(table){this.table=table;this.where={}}
    equalTo(k,v){this.where[k]=v;return this}
    and(){return this}
  }
  const db=load('../model/DBHelper',{relationalStore:{RdbPredicates,SecurityLevel:{},ConflictResolution:{}}},'DBHelper')
  const target={id:1,doi:'10/test'}
  const rows=()=>sql.prepare('SELECT * FROM attachments').all().map(a=>({...a,isPrimary:!!a.isPrimary}))
  const state=()=>[rows().map(a=>a.isPrimary),sql.prepare('SELECT hasPrimaryAttachment AS flag FROM local_articles').get().flag]
  let failed=false
  Object.assign(db,{
    queryActiveLiteratureItemById:()=>target,queryAttachmentsByItemId:rows,queryPrimaryAttachment:()=>rows().find(a=>a.isPrimary)??null,
    store:sql, notifyCommittedImport:noop,
    runTransaction:async work=>{sql.exec('BEGIN');try{await work();sql.exec('COMMIT')}catch(e){sql.exec('ROLLBACK');throw e}},
    updateUnlocked:(updates,p)=>sql.prepare('UPDATE '+p.table+' SET '+Object.keys(updates).map(k=>k+'=?').join(',')+
      ' WHERE '+Object.keys(p.where).map(k=>k+'=?').join(' AND ')).run(...Object.values(updates),...Object.values(p.where)).changes,
    queryAttachmentById:id=>rows().find(a=>a.id===id)??null,
    insertUnlocked:(table,values)=>{
      if(failed)throw Error('event failed')
      return sql.prepare('INSERT INTO '+table+' ('+Object.keys(values).join(',')+') VALUES ('+
        Object.keys(values).map(()=>'?').join(',')+')').run(...Object.values(values)).lastInsertRowid
    },
    executeSqlUnlocked:(query,args)=>sql.prepare(query).run(...args),
    safeQuerySql:(query,args)=>{
      const row=sql.prepare(query).get(...args)
      return {goToNextRow:()=>!!row,close:noop}
    }
  })
  const writes=()=>sql.prepare('SELECT id FROM cloud_sync_events ORDER BY id').all().map(row=>row.id)
  let published=0,failPublication=false,mirror
  const files=new Map([['root/main.pdf','a'.repeat(64)],['local/extra.pdf','a'.repeat(64)]])
  const service=load('LibraryTransferService',{DBHelper:db,hilog:{warn:noop,error:noop},ServiceMsg:{format:key=>key},
    fs:{stat:p=>{assert.ok(files.has(p));return {size:200}},access:p=>files.has(p),unlink:p=>files.delete(p),
      copyFile:(s,d)=>files.set(d,files.get(s)),
      moveFile:(s,d)=>{assert.ok(files.has(s)&&!files.has(d));files.set(d,files.get(s));files.delete(s)}},
    StorageService:{resumeImportFiles:noop,hasPdfEnvelope:()=>false,mayContainEditedPdf:()=>false,resolveAttachmentPath:a=>files.has(a.relativePath)?a.relativePath:'',sha256File:p=>files.get(p),
      verifyPdfRevision:(_row,p,size,sha)=>size===200&&files.get(p)===sha,
      ensureHexDirForImport:()=> 'local',isExternalStorage:()=>failPublication,resolveExternalAttachmentPath:()=>'',
      syncLibraryStructure:()=>{published++;mirror=state();return true}}
  })
  const main={attachment:{id:'00000002',isPrimary:true,fileName:'main.pdf'},relativePath:'main.pdf',sha256:'a'.repeat(64)}
  const merge=(attachments=[main])=>service.mergeZipAttachments({attachments},target,'root',{})
  failed=true
  await assert.rejects(merge(),/event failed/)
  assert.deepEqual(state(),[[false],0])
  failed=false
  await assert.rejects(merge([main,{...main,sha256:'b'.repeat(64)}]),/lt_bad_attachments/)
  assert.deepEqual(state(),[[false],0])
  assert.deepEqual(writes(),[91])
  failPublication=true
  const rolled=await merge()
  assert.equal(rolled.success,false)
  assert.equal(rolled.message,'lt_import_undone_rollback')
  assert.deepEqual(writes(),[91])
  assert.deepEqual(mirror,[[false],0])
  assert.equal(rows()[0].promotionDigest,'')
  assert.equal(published,2)
  failPublication=false
  published=0
  const result=await merge()
  assert.equal(result.success,true)
  assert.equal(result.pdfAttachmentReferences,1)
  assert.equal(result.attachments,0)
  assert.deepEqual(state(),[[true],1])
  assert.equal((await merge()).success,true)
  assert.equal(published,1)
  // An existing ordinary primary can absorb a protected same-content
  // archive. Late failure must not partially commit its pin.
  sql.exec("UPDATE attachments SET promotionDigest=''")
  const protectedMain={...main,attachment:{...main.attachment,promotionDigest:'f'.repeat(64)}}
  await assert.rejects(merge([protectedMain,{...main,sha256:'b'.repeat(64)}]),/lt_bad_attachments/)
  assert.equal(rows()[0].promotionDigest,'')
  assert.ok((await merge([protectedMain])).success)
  assert.equal(rows()[0].promotionDigest,main.sha256)
  assert.deepEqual(writes(),[91,92])
  files.delete('local/extra.pdf')
  // Neither a matching local name nor a matching length may bypass the
  // digest recorded when an existing supplement was promoted.
  files.set('root/extra.pdf','b'.repeat(64))
  for (const id of ['00000001','00000002']) {
    await assert.rejects(merge([{attachment:{id,isPrimary:true,fileName:'extra.pdf',fileSize:200},
      relativePath:'extra.pdf',sha256:'b'.repeat(64)}]),/lt_bad_attachments/)
    assert.equal(files.has('local/extra.pdf'),false)
    assert.equal(rows()[0].promotionDigest,main.sha256)
  }
  await assert.rejects(merge([{...main,sha256:'b'.repeat(64)}]),/lt_bad_attachments/)
  assert.equal(files.has('local/extra.pdf'),false)
  assert.equal((await merge()).attachments,1)
  assert.equal(files.get('local/extra.pdf'),main.sha256)
  assert.deepEqual(state(),[[true],1])
  assert.deepEqual(writes(),[91,92])
  const pinned=rows()[0]
  await db.refreshBackupDigests(new Map([[pinned,'c'.repeat(64)]]))
  await assert.rejects(db.refreshBackupDigests(new Map([[rows()[0],'e'.repeat(64)],[pinned,'d'.repeat(64)]])),
    /changed during backup/)
  assert.equal(rows()[0].promotionDigest,'c'.repeat(64))
  sql.exec("UPDATE attachments SET isPrimary=0; INSERT INTO attachments VALUES('00000003',1,'primary.pdf','local/primary.pdf',1,12,200,'')")
  files.set('local/primary.pdf','b'.repeat(64))
  assert.equal((await merge()).success,true)
  assert.deepEqual(state(),[[false,true],1])
  await assert.rejects(db.setImportedPrimary(rows()[0],true),/Primary attachment changed/)
})

for(const staged of ['gone','busy','changed'])test('ZIP rollback removes only its own surviving copies: '+staged,async()=>{
  const row={id:'11111111',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:0}
  const current={...row,fileSize:303}
  const files=new Map([['published/main.pdf','a'.repeat(64)]])
  if(staged!=='gone')files.set('incoming/main.pdf',(staged==='changed'?'b':'a').repeat(64))
  const service=load('LibraryTransferService',{
    ServiceMsg:{format:key=>key},fs:{access:p=>files.has(p),stat:p=>{
      if(!files.has(p))throw Object.assign(Error('ENOENT'),{code:13900002})
      return {size:303}
    },moveFile:(src,dst)=>{
      if(dst.startsWith('incoming/')&&staged==='gone')throw Error('missing parent directory')
      files.set(dst,files.get(src));files.delete(src)
    },unlink:path=>files.delete(path)},
    StorageService:{isExternalStorage:()=>true,resolveAttachmentPath:()=> 'published/main.pdf',sha256File:path=>files.get(path),
      unlinkVerifiedRepair:(p,size,digest)=>{assert.equal(files.get(p),digest);files.delete(p)},
      ownsAttachmentDirectory:(dir,owner)=>['published','incoming'].includes(dir)&&owner.id===row.id},
    DBHelper:{queryAttachmentById:()=>current,correctRepairedSize:(_,expected,size)=>{
      assert.equal(current.fileSize,expected);current.fileSize=size
    }},hilog:{error:noop,warn:noop}
  })
  const rollback=()=>service.finishRepairs([{row,external:true,recordedSize:row.fileSize,path:'incoming/main.pdf',digest:'a'.repeat(64),size:303,backup:''}],
    false,{},new Map([['incoming/main.pdf','published/main.pdf']]))
  if(staged==='changed'){
    await assert.rejects(rollback())
    assert.equal(files.get('incoming/main.pdf'),'b'.repeat(64))
    assert.equal(current.fileSize,303)
    return
  }
  await rollback()
  assert.equal(current.fileSize,0)
  assert.equal(files.size,0)
})

test('ZIP repair reuses the missing primary row and verifies the copy without overwriting a concurrent file', async () => {
  const target = { id: 1, doi: '10.1234/test' }
  const primary = { id: 'abcdef01', itemId: 1, fileName: 'first.pdf', isPrimary: true, fileSize: 303 }
  const added = { id: 'abcdef02', itemId: 1, fileName: 'second.pdf', isPrimary: false }
  const rows = [primary]
  const files = new Map([['root/first.pdf', 'one'], ['root/second.pdf', 'two']])
  const hash = str => createHash('sha256').update(str).digest('hex')
  const record = { attachments: [primary, added].map(a => ({ attachment: a, relativePath: a.fileName,
    sha256: hash(files.get('root/' + a.fileName)) })) }
  const dest = 'local/first.pdf'
  let concurrent = false
  let busy = false
  let failedSizeRestores = 0
  let failBackupMove = false
  let externalFailure = false
  const publishedSizes = []
  const fileSize = path => files.get(path).length === 3 ? 303 : files.get(path).length
  const service = load('LibraryTransferService', {
    Attachment: class {}, ServiceMsg: { format: key => key }, hilog: { error: noop, warn: noop },
    fs: {
      stat: path => ({ size: fileSize(path) }), access: path => files.has(path),
      copyFile: (src, dest) => files.set(dest, files.get(src)), unlink: path => {
        if (busy && path.includes('.rollback-')) { busy=false; throw Error('busy') }
        return files.delete(path)
      },
      moveFile(src, path, mode) {
        assert.equal(mode, 1)
        if(failBackupMove && src.endsWith('.empty')) throw Error('cannot move placeholder')
        if (concurrent) files.set(path, 'new')
        if (files.has(path)) throw new Error('already exists')
        files.set(path, files.get(src))
        files.delete(src)
      }
    },
    StorageService: {
      resumeImportFiles: noop, beginImportFile: () => '', finishImportFile: noop,
      privateImportStamp: () => '', resolveIncomingFilePath: p => files.has(p) ? p : '',
      hasPdfEnvelope:()=>false,mayContainEditedPdf:()=>false,ownsAttachmentDirectory:()=>true,verifyPdfRevision:()=>true,
      ensureHexDirForImport: () => 'local', sha256File: path => hash(files.get(path)),
      unlinkVerifiedRepair(path,size,digest){
        if(size && hash(files.get(path))!==digest)throw Error('changed')
        if(busy && path.includes('.rollback-')){busy=false;throw Error('busy')}
        files.delete(path)
      },
      syncLibraryStructure:()=>{publishedSizes.push(primary.fileSize);return true},
      isExternalStorage:()=>externalFailure,resolveExternalAttachmentPath:()=>'',
      resolveAttachmentPath: a => files.has('local/' + a.fileName) ? 'local/' + a.fileName : '',
      saveFileToHexStorage(id, src, name, itemId) {
        files.set('local/' + name, files.get(src))
        return { id, fileName: name, itemId, relativePath: 'local/' + name, fileSize: fileSize(src) }
      }
    },
    DBHelper: { queryActiveLiteratureItemById: () => target, queryAttachmentsByItemId: () => rows.map(r=>({...r})),
      queryAttachmentById: id => rows.find(a => a.id === id) ?? null,
      queryLiteratureItemById: id => id === target.id ? target : null,
      async insertAttachment(a, _touch, _primary, _doi, _retire, _empty, validateIncoming) {
        assert.ok(await validateIncoming())
        rows.push(a)
        return a.id
      },
      prepareImport: noop, readCommittedImport: read => read(), migrationIdReserved:()=>false,
      correctRepairedSize:(r,expected,size)=>{
        const current=rows.find(a=>a.id===r.id)
        assert.equal(current.fileSize,expected)
        if(size===9 && failedSizeRestores>0){ failedSizeRestores--; throw Error('db unavailable') }
        current.fileSize=size
      } }
  })
  const result = await service.mergeZipAttachments(record, target, 'root', {})
  assert.equal(result.attachments, 2)
  assert.equal(result.pdfAttachmentReferences, 2)
  assert.equal(files.get(dest), 'one')
  assert.deepEqual(rows.map(a => [a.id, a.isPrimary]), [[primary.id, true], [added.id, false]])
  files.set(dest, '')
  const repaired = await service.mergeZipAttachments(record, target, 'root', {})
  assert.equal(repaired.attachments, 1)
  assert.equal(files.get(dest), 'one')
  assert.equal((await service.mergeZipAttachments(record, target, 'root', {})).attachments, 0)
  assert.deepEqual(rows.map(a => [a.id, a.isPrimary]), [[primary.id, true], [added.id, false]])
  // Cross-device hex ids differ. Use the one verified primary, even
  // when a previous failed pass already left a readable supplement.
  files.set(dest,'')
  const foreign={attachments:record.attachments.map(r=>({...r,attachment:{...r.attachment}}))}
  foreign.attachments[0].attachment.id='12345678'
  const ambiguous={attachments:[...foreign.attachments,foreign.attachments[0]]}
  await assert.rejects(service.mergeZipAttachments(ambiguous,target,'root',{}),/lt_bad_attachments/)
  assert.equal(files.get(dest),'')
  assert.equal(rows.length,2)
  const incompatible={attachments:[{...foreign.attachments[0],attachment:
    {...foreign.attachments[0].attachment,fileSize:404}}]}
  await assert.rejects(service.mergeZipAttachments(incompatible,target,'root',{}),/lt_bad_attachments/)
  assert.equal(files.get(dest),'')
  assert.equal((await service.mergeZipAttachments(foreign,target,'root',{})).attachments,1)
  assert.equal((await service.mergeZipAttachments(foreign,target,'root',{})).attachments,0)
  assert.equal(files.get(dest),'one')
  assert.deepEqual(rows.map(a=>[a.id,a.isPrimary]),[[primary.id,true],[added.id,false]])
  files.delete(dest)
  // A lost file has no path at all. A foreign ID must still repair the
  // existing primary, without creating another PDF under a suffixed name.
  assert.equal((await service.mergeZipAttachments(foreign,target,'root',{})).attachments,1)
  assert.equal(files.get(dest),'one')
  assert.deepEqual(rows.map(a=>[a.id,a.isPrimary]),[[primary.id,true],[added.id,false]])
  files.delete(dest)
  // Any failure must leave the full pre-import state, even if the
  // first repair has been published or a later sync fails.
  files.set('root/second.pdf','bad')
  await assert.rejects(service.mergeZipAttachments(foreign,target,'root',{}),/lt_bad_attachments/)
  assert.equal(files.has(dest),false)
  files.set('root/second.pdf','two')
  externalFailure=true
  for(const original of [undefined,'','truncated']){
    if(original!==undefined) files.set(dest,original)
    assert.equal((await service.mergeZipAttachments(foreign,target,'root',{})).success,false)
    assert.equal(files.get(dest),original)
    assert.equal([...files.keys()].some(p=>p.includes('citeora-repair')),false)
  }
  primary.fileSize=9
  files.set(dest,'truncated')
  busy=true
  const failure=await service.mergeZipAttachments(foreign,target,'root',{})
  assert.equal(failure.success,false)
  assert.equal(failure.message,'lt_import_undone_rollback')
  assert.deepEqual(publishedSizes.slice(-2),[303,9])
  assert.equal(primary.fileSize,9)
  assert.equal(files.get(dest),'truncated')
  assert.equal(busy,false)
  assert.equal([...files.keys()].some(p=>p.includes('.rollback-')),false)
  failedSizeRestores=1
  assert.equal((await service.mergeZipAttachments(foreign,target,'root',{})).success,false)
  assert.equal(primary.fileSize,9)
  assert.equal(files.get(dest),'truncated')
  externalFailure=false
  for(const size of [0,32,100]){
    primary.fileSize=size
    files.set(dest,'x'.repeat(size))
    assert.equal((await service.mergeZipAttachments(foreign,target,'root',{})).success,true)
    assert.equal(primary.fileSize,303)
    assert.equal(files.get(dest),'one')
  }
  assert.equal((await service.mergeZipAttachments(foreign,target,'root',{})).success,true)
  assert.equal(files.get(dest),'one')
  files.delete(dest)
  files.set('root/first.pdf', 'bad')
  await assert.rejects(service.repairMissingZipFiles(record, target, 'root', {}), /lt_bad_attachments/)
  assert.equal(files.has(dest), false)
  files.set('root/first.pdf', 'one')
  concurrent = true
  await assert.rejects(service.repairMissingZipFiles(record, target, 'root', {}), /already exists/)
  assert.equal(files.get(dest), 'new')
  assert.equal(rows.length, 2)
  assert.equal([...files.keys()].some(p => p.includes('citeora-repair')), false)
  // A persistent compensation failure cannot be labelled a full rollback.
  // Keep the repaired bytes aligned with the DB and retain the old bytes.
  concurrent=false
  primary.fileSize=9
  files.set(dest,'truncated')
  externalFailure=true
  failedSizeRestores=2
  const incomplete=await service.mergeZipAttachments(foreign,target,'root',{})
  assert.equal(incomplete.success,false)
  assert.equal(incomplete.message,'lt_import_undone_no_rollback')
  assert.equal(primary.fileSize,303)
  assert.equal(files.get(dest),'one')
  assert.equal([...files.keys()].some(p=>p.includes('.rollback-')),false)
  assert.ok([...files.entries()].some(([path,data])=>path.endsWith('.empty') && data==='truncated'))
  // Publication failed, the placeholder cannot be moved, and size writes
  // would also fail. The new file must keep its matching 303-byte DB size.
  primary.fileSize=9
  files.set(dest,'truncated')
  failBackupMove=true
  failedSizeRestores=2
  const blocked=await service.mergeZipAttachments(foreign,target,'root',{})
  assert.equal(blocked.success,false)
  assert.equal(blocked.message,'lt_import_undone_no_rollback')
  assert.equal(primary.fileSize,303)
  assert.equal(files.get(dest),'one')
  assert.equal(failedSizeRestores,2)
  assert.equal([...files.keys()].some(p=>p.includes('.rollback-')),false)
})

test('ZIP upload merges the unlinked meta2 package before conditional creation of a linked name', async () => {
  const { sync, db, client, state, uploadItemZips, LibraryTransferService, run } = fixture()
  const service = load('LibraryTransferService', {DBHelper:{citationPeers:()=>[],itemSyncOrigin:()=>''}})
  Object.assign(state, { etag: '"A"', forced: Date.now(), sha: state.localSha })
  Object.assign(LibraryTransferService, { publicItemIdentity: service.publicItemIdentity,
    artifactIdentity: service.artifactIdentity,
    boundArtifactAddress: service.boundArtifactAddress,
    legacyItemIdentity: service.legacyItemIdentity })
  const item = { id: 1, title: 'test', author: 'A, B', year: 2021, link: 'https://example.org' }
  const old = await sync.itemZipName(await sync.identityKeyFor({...item, link: ''}))
  const name = await sync.itemZipName(await sync.identityKeyFor(item))
  const files = [{id:'a'}]
  const receipts = zipReceipts(db, client)
  receipts.set('webdav|test|' + old, {itemId: 1, etag: '"old"'})
  db.queryAllLiteratureItems = () => [item]
  db.queryAttachmentsByItemId = () => files
  Object.assign(sync, { uploadItemZips, buildItemZip: () => 'out.zip', readAllBytes: () => bytes(files.map(f=>f.id).join()) })
  client.getBuffer = path => { assert.equal(path, old); return reply(200, '"old"', 'zip') }
  LibraryTransferService.importLibraryFile = () => {
    files.push({id:'b'})
    return {success:true, attachments:1, pdfAttachmentReferences:2}
  }
  client.putBufferIfMatch = (path, body, tag) => {
    assert.equal(path, name)
    assert.equal(tag, '')
    assert.equal(text(body), 'a,b')
    return reply(201, '"new"')
  }
  assert.equal((await run()).success, true)
  assert.equal(receipts.get('webdav|test|' + name).etag, '"new"')
})

test('offline WebDAV ZIP download leaves pending events untouched and does not cache absence', async () => {
  const { sync, db, client, state, downloadItemZips, run } = fixture()
  Object.assign(state, { etag: '"A"', forced: Date.now(), sha: state.localSha })
  const receipts = zipReceipts(db, client)
  db.queryLiteratureItemsWithoutPdf = () => [{ id: 1, title: 'test' }]
  Object.assign(sync, { downloadItemZips, identityKeyFor: () => 'doi:test' })
  let attempts = 0
  client.getBufferRange = client.getBuffer = () => {
    attempts++
    return Object.assign(new WebDavResponse(), { errorMessage: 'offline' })
  }
  const result = await run()
  assert.equal(attempts, 2)
  assert.equal(result.success, false)
  assert.match(result.message, /cloud_zip_upload_pending/)
  assert.equal(state.completed, undefined)
  assert.equal(receipts.size, 0)
})

test('sync lock is held until shared cache cleanup finishes', async () => {
  const {sync, run} = fixture()
  const gate = Promise.withResolvers()
  const entered = Promise.withResolvers()
  sync.removeTreeSafe = async path => {
    if (path.endsWith('citeora-zipdl')) { entered.resolve(); await gate.promise }
  }
  sync.busyMessage = () => 'busy'
  const first = run()
  await entered.promise
  try {
    assert.equal(sync.isSyncInProgress(), true)
    assert.equal((await run()).message, 'busy')
  } finally {
    gate.resolve()
    await first
  }
  assert.equal(sync.isSyncInProgress(), false)
})

test('manual restore reports a failed download after a successful probe', async () => {
  for (const response of [reply(0), null, reply(503)]) {
    const { sync, client, state } = fixture()
    client.getBuffer = () => response
    client.getBufferRange = () => reply(0)
    const result = await sync.downloadAndRestore({cacheDir:'cache'})
    assert.equal(result.success, false)
    assert.ok(result.message)
    assert.equal(sync.isSyncInProgress(), false)
    assert.deepEqual(state.imports, [])
  }
})

test('a failing split index and missing plain ZIP cannot create a negative receipt', async () => {
  for (const failure of [reply(0), reply(503), reply(200)]) {
    const { sync, db, client, state, downloadItemZips, run } = fixture()
    Object.assign(state, { etag: '"A"', forced: Date.now(), sha: state.localSha })
    const receipts = zipReceipts(db, client)
    db.queryLiteratureItemsWithoutPdf = () => [{id: 1, title: 'test'}]
    Object.assign(sync, { downloadItemZips, identityKeyFor: () => 'doi:test' })
    client.getText = () => failure
    client.getBuffer = () => null
    client.getBufferRange = () => reply(404)
    assert.equal((await run()).success, false)
    assert.equal(state.completed, undefined)
    assert.equal(receipts.size, 0)
  }
})

test('unreadable ZIP does not report up-to-date or clear pending changes', async () => {
  const { sync, db, state, downloadItemZips, LibraryTransferService, run } = fixture()
  state.etag = '"A"'
  state.forced = Date.now()
  state.sha = state.localSha
  db.queryLiteratureItemsWithoutPdf = () => [{id: 1, title: 'test'}]
  Object.assign(sync, { downloadItemZips, identityKeyFor: () => 'doi:test' })
  LibraryTransferService.importLibraryFile = () => ({ success: false, message: 'invalid package' })
  const result = await run()
  assert.equal(result.success, false)
  assert.equal(result.message, 'invalid package')
  assert.equal(state.completed, undefined)
})

test('WebDAV accounts for PROPFIND and preserves the first child when the collection appears last', async () => {
  const xml = '<d:multistatus>' +
    '<d:response><d:href>/attachments/a.zip</d:href><d:propstat><d:prop>' +
    '<d:getetag>&quot;V1&quot;</d:getetag></d:prop></d:propstat></d:response>' +
    '<d:response><d:href>https://example.invalid/attachments/</d:href></d:response></d:multistatus>'
  const rcp = {
    createSession: () => ({fetch: req => {
      assert.match(req.body, /getetag/)
      return { statusCode: 207, body: bytes(xml) }
    }, close: noop}),
    Request: class { constructor(url, method, headers, body) { this.body = body } }
  }
  const Client = load('WebDavClient', {rcp, http, util:{TextDecoder:{create: () => ({decodeToString:text})}},
    hilog: {warn:noop}})
  const client = new Client('https://example.invalid', '', '')
  client.basicAuth = () => ''
  const response = await client.listCollection('attachments')
  assert.equal(Client.requestCount,1)
  assert.equal(response.entries.length, 1)
  assert.equal(response.entries[0].etag, '"V1"')
  Client.requestCount=Client.REQUEST_BUDGET
  assert.equal((await client.listCollection('attachments')).ok,false)
  assert.ok((await client.getText('test')).budgetPaused)
  assert.ok((await client.putBufferIfMatch('test',bytes('file'),'')).budgetPaused)
  assert.equal(Client.requestCount,Client.REQUEST_BUDGET)
})

test('checking the ZIP folder cannot spend the reserved PUT or advance a pin before a successful PUT',async()=>{
  const {sync,client,db,uploadItemZips,state}=fixture()
  const start=WebDavClient.requestWindowStart,count=WebDavClient.requestCount
  let pushes=0,advances=0
  const row={id:'11111111',isPrimary:true,fileSize:410}
  try{
    Object.assign(db,{queryAllLiteratureItems:()=>[{id:1}],queryAttachmentsByItemId:()=>[row],
      queryZipReceipt:()=>null,upsertCloudSyncObject:noop,refreshBackupDigests:pins=>{
        assert.equal(pins.get(row),'abc');advances++
      }})
    Object.assign(sync,{identityKeyFor:()=> 'A',zipLookupKeys:()=>['A'],itemZipName:()=> 'a.zip',
      ensureRemoteFolder:()=>WebDavClient.noteRequest(),readAllBytes:()=>bytes('file'),
      buildItemZip:(_id,_context,_key,_manifest,pins)=>{pins.set(row,'abc');return 'out.zip'}})
    Object.assign(client,{listCollection:()=>{WebDavClient.noteRequest();return {ok:true,entries:[]}},
      head:()=>{WebDavClient.noteRequest();return null},
      putBufferIfMatch:()=>{WebDavClient.noteRequest();return reply(++pushes===1?412:201,'"new"')}})
    WebDavClient.requestWindowStart=Date.now()
    WebDavClient.requestCount=277
    await assert.rejects(uploadItemZips({},client))
    assert.equal(WebDavClient.requestCount,280)
    assert.equal(pushes,0)
    WebDavClient.requestCount=0
    await assert.rejects(uploadItemZips({},client))
    assert.equal(advances,0)
    assert.equal(await uploadItemZips({},client),1)
    assert.equal(advances,1)
    assert.throws(()=>sync.attachmentManifest([{...row,fileSize:1234}],{}),/Incomplete PDF/)
    state.compacted=true
    assert.equal(sync.attachmentManifest([{...row,fileSize:1234}],{}),sync.attachmentManifest([row],{}))
  }finally{ WebDavClient.requestWindowStart=start;WebDavClient.requestCount=count }
})

test('Huawei ZIP pins advance only after confirmed completion and retry a staged pending receipt without another PUT',async()=>{
  for(const first of ['failed','timeout','completed']){
    class Huawei { pathFor(){return 'mounted.zip'} }
    const {sync,db,LibraryTransferService:transfer,uploadItemZips,PreferencesUtil:prefs}=fixture(Huawei)
    const client=new Huawei()
    prefs.getCloudProvider=()=>'huawei'
    const row={id:'11111111',isPrimary:true,fileSize:410,promotionDigest:'old'}
    let verdict=first,puts=0,staged=false,pending=0,confirmed=0
    Object.assign(db,{queryAllLiteratureItems:()=>[{id:1}],queryAttachmentsByItemId:()=>[row],
      queryZipReceipt:()=>null,upsertCloudSyncObject:noop,markCloudSyncObjectPending:()=>{pending++},
      refreshBackupDigests:pins=>{assert.equal(verdict,'completed');confirmed++;row.promotionDigest=pins.get(row)}})
    Object.assign(sync,{identityKeyFor:()=> 'A',zipLookupKeys:()=>['A'],itemZipName:()=> 'a.zip',
      waitForFileSyncRound:()=>{assert.equal(row.promotionDigest,'old');return verdict},
      readAllBytes:()=>bytes('file'),
      buildItemZip:(_id,_context,_key,_manifest,pins)=>{pins.set(row,'new');return 'out.zip'}})
    Object.assign(client,{head:()=>staged?reply(200,'"new"'):null,getText:()=>null,
      getBuffer:()=>reply(200,'"new"','file'),
      putBuffer:()=>{puts++;staged=true;return reply(201,'"new"')}})
    transfer.importLibraryFile=()=>({success:true,attachments:0,pdfAttachmentReferences:1,
      matchedBackupPins:new Map([[row,'new']])})
    if(first!=='completed'){
      await assert.rejects(uploadItemZips({},client))
      assert.equal(row.promotionDigest,'old')
      assert.equal(pending,1)
      verdict='completed'
    }
    await uploadItemZips({},client)
    assert.equal(row.promotionDigest,'new')
    assert.equal(confirmed,1)
    assert.equal(puts,1)
  }
})

test('category mirror advances a pin only for a complete and confirmed PDF + metadata pair',async()=>{
  const digest=await Sha256Compat.hashString('g'.repeat(303))
  for(const mode of ['webdav','failed','timeout','completed','metadata','changed']){
    const row={id:'11111111',isPrimary:true,fileName:'main.pdf',fileSize:303,promotionDigest:'old'}
    const db={queryAllCollections:()=>[],queryAllLiteratureItems:()=>[{id:1,dateModified:9}],queryAttachmentsByItemId:()=>[row],
      queryCollectionIdsByArticleId:()=>[],isCloudSyncObjectCurrent:()=>false,upsertCloudSyncObject:noop,queryZipReceipt:()=>null,
      queryCloudSyncObjectPaths:()=>[],refreshBackupDigests:pins=>{row.promotionDigest=pins.get(row)}}
    const remote=new Map(),receipts=new Map()
    db.queryZipReceipt=k=>receipts.get(k)??null
    db.upsertCloudSyncObject=(k,itemId,key,aid,src,remotePath,sha256,rev,state,etag)=>receipts.set(k,{itemId,sha256,etag})
    const put=p=>{
      const meta=p.endsWith('metadata.json')
      if(meta&&mode==='metadata')return reply(500)
      remote.set(p,meta?'"meta"':'"pdf"')
      return reply(200,remote.get(p))
    }
    const client=Object.assign(mode==='webdav'?new WebDavClient('','',''):{},
      {pathFor:p=>p,putText:put,putBuffer:put,putTextIfMatch:put,putBufferIfMatch:put,
        head:path=>remote.has(path)?reply(200,remote.get(path)):null})
    const sync=load('CloudSyncService',{DBHelper:db,Sha256Compat,WebDavClient,
      fs:{access:()=>true,stat:()=>({size:303})},
      LibraryTransferService:{buildSingleItemArchiveJson:(_id,_context,_aid,pins,digests)=>{
        pins.set(row,digest);digests.set(row.id,digest);return 'metadata'
      }},
      StorageService:{sha256File:p=>p.endsWith('metadata.json')?Sha256Compat.hashString('metadata'):digest,
        isExternalStorageAvailable:()=>true,getPrimaryCollectionRelativePath:()=>'category',
        resolveAttachmentPath:()=>'/source'},
      PreferencesUtil:{cloudTargetPrefix:()=>'',getCloudRemoteDir:()=>'',getCloudMirrorIndex:()=>'[]',
        getCloudProvider:()=>mode==='webdav'?'webdav':'huawei',setCloudMirrorIndex:noop,setCloudMirrorBuiltAt:noop},
      $r:key=>({id:key}),I18nUtil:{getString:()=>'',format:()=>''},hilog:{error:noop,info:noop,warn:noop}})
    Object.assign(sync,{ensureRemoteFolder:noop,ensureFolderPath:noop,clientFromConfig:()=>client,
      identityKeyFor:()=> 'A',waitForFileSyncRound:()=>{assert.equal(row.promotionDigest,'old');return mode},
      readAllBytes:()=>bytes((mode==='changed'?'x':'g').repeat(303))})
    const result=await sync.rebuildCategoryMirror({},noop)
    if(mode==='webdav'||mode==='completed')assert.ok(result.success,result.message)
    assert.equal(row.promotionDigest,mode==='webdav'||mode==='completed'?digest:'old',mode)
    if(mode==='webdav'){
      const rewrites=[]
      db.isCloudSyncObjectCurrent=()=>true
      db.upsertCloudSyncObject=(...args)=>rewrites.push(args)
      assert.ok((await sync.rebuildCategoryMirror({},noop)).success)
      assert.deepEqual(rewrites,[],'clean files retain their original DELETE validator')
    }
  }
})

test('WebDAV upload handles a split canonical ZIP or resumes a split-only alias after an identity mismatch',async()=>{
  for(const slot of [0,2,191]){
    const {sync,db,client,LibraryTransferService:transfer,uploadItemZips}=fixture()
    const start=WebDavClient.requestWindowStart,count=WebDavClient.requestCount
    const files=[{id:'main'}],keys=Array.from({length:slot+1},(_,i)=>'z'+i)
    const hit='z'+slot+'.zip'
    let pushes=0,parts=0,wrong=0
    Object.assign(db,{queryAllLiteratureItems:()=>[{id:1}],queryAttachmentsByItemId:()=>files,
      queryZipReceipt:()=>null,upsertCloudSyncObject:noop})
    Object.assign(sync,{identityKeyFor:()=>keys[0],zipLookupKeys:()=>keys,itemZipName:k=>k+'.zip',
      readAllBytes:()=>bytes(files.map(f=>f.id).join()),buildItemZip:()=> 'out.zip'})
    Object.assign(client,{head:()=>{WebDavClient.noteRequest();return null},
      listCollection:()=>{WebDavClient.noteRequest();return {ok:true,entries:[]}},
      getBuffer:name=>{
        WebDavClient.noteRequest()
        if(name==='z1.zip'){wrong++;return reply(200,'"old"','wrong')}
        if(name===hit+'.p0'){parts++;return reply(200,'','zip')}
        return null
      },
      getText:name=>{WebDavClient.noteRequest();return name===hit+'.idx'?
        {ok:true,headers:{},bodyText:JSON.stringify({parts:1,size:3})}:null},
      putBufferIfMatch:(path,data,tag)=>{
        WebDavClient.noteRequest()
        assert.equal(path,'z0.zip')
        assert.equal(text(data),'main,supp')
        assert.equal(tag,'')
        pushes++
        return reply(201,'"current"')
      }})
    transfer.importLibraryFile=()=>{
      if(parts===0)return {success:false,zipIdentityMismatch:true}
      files.push({id:'supp'})
      return {success:true,attachments:1,pdfAttachmentReferences:2}
    }
    try{
      WebDavClient.requestWindowStart=Date.now()
      WebDavClient.requestCount=0
      if(slot===191){
        await assert.rejects(uploadItemZips({},client))
        assert.equal(WebDavClient.requestCount,280)
        assert.equal(pushes,0)
        assert.equal(sync.zipUploadCursor.size,1)
        WebDavClient.requestCount=0
      }
      await uploadItemZips({},client)
      assert.ok(WebDavClient.requestCount<=280)
      assert.equal(sync.zipUploadCursor.size,0)
      assert.equal(wrong,Number(slot>0))
      assert.equal(parts,4)
      assert.equal(pushes,1)
    } finally { WebDavClient.requestWindowStart=start;WebDavClient.requestCount=count }
  }
})

test('138-part item ZIP resumes publication with a fresh double scan and refuses a changed first part',async()=>{
  const start=WebDavClient.requestWindowStart,count=WebDavClient.requestCount
  try{
    for(const changed of [false,true]){
      const {sync,db,client,LibraryTransferService:transfer,uploadItemZips}=fixture()
      const files=[{id:'main'}]
      let mutate=false,puts=0,imports=0
      Object.assign(db,{queryAllLiteratureItems:()=>[{id:1}],queryAttachmentsByItemId:()=>files,
        queryZipReceipt:()=>null,upsertCloudSyncObject:noop})
      Object.assign(sync,{identityKeyFor:()=> 'A',zipLookupKeys:()=>['A'],itemZipName:()=> 'a.zip',
        readAllBytes:()=>bytes('file'),buildItemZip:()=> 'out.zip'})
      Object.assign(client,{head:()=>{WebDavClient.noteRequest();return null},
        listCollection:()=>{WebDavClient.noteRequest();return {ok:true,entries:[]}},
        getText:()=>{WebDavClient.noteRequest();return {ok:true,headers:{},bodyText:'{"parts":138,"size":414}'}},
        getBuffer:name=>{WebDavClient.noteRequest();return reply(200,'',mutate&&name.endsWith('.p0')?'new':'old')},
        putBufferIfMatch:()=>{WebDavClient.noteRequest();puts++;return reply(201,'"new"')}})
      transfer.importLibraryFile=()=>{imports++;files.push({id:'extra'});return {success:true,attachments:1}}
      WebDavClient.requestWindowStart=Date.now()
      WebDavClient.requestCount=0
      await assert.rejects(uploadItemZips({},client))
      assert.equal(WebDavClient.requestCount,280)
      assert.equal(sync.pendingZipMerges.size,1)
      assert.equal(puts,0)
      WebDavClient.requestCount=0
      mutate=changed
      if(changed)await assert.rejects(uploadItemZips({},client))
      else await uploadItemZips({},client)
      assert.equal(sync.pendingZipMerges.size,0)
      assert.equal(imports,1)
      assert.equal(puts,changed?0:1)
      assert.ok(WebDavClient.requestCount<=280)
    }
  }finally{ WebDavClient.requestWindowStart=start;WebDavClient.requestCount=count }
})

test('fallback HEAD probes rotate across runs and preserve throttling status', async () => {
  const { sync, db, client, state, uploadItemZips, run } = fixture()
  state.etag = '"A"'
  state.forced = Date.now()
  state.sha = state.localSha
  db.queryAllLiteratureItems = () => [{id:1}, {id:2}, {id:3}]
  db.queryAttachmentsByItemId = () => [{id:'main'}]
  const manifest = sync.attachmentManifest([{id:'main'}], {})
  db.queryZipReceipt = path => ({itemId:Number(path.split('|').pop().split('.')[0]), sha256:manifest, etag:'"old"'})
  Object.assign(sync, { uploadItemZips, identityKeyFor:item=>String(item.id), itemZipName:k=>k+'.zip' })
  const probes = []
  const head = client.head
  let quota = 0
  client.head = name => {
    if (!name.endsWith('.zip')) return head(name)
    probes.push(name)
    quota--
    return reply(probes.length === 3 ? 503 : 200, '"old"')
  }
  const oldBudget = WebDavClient.budgetExhausted
  try {
    WebDavClient.budgetExhausted = () => quota <= 0
    quota = 1
    assert.equal((await run()).success, true)
    quota = 1
    assert.equal((await run()).success, true)
    quota = 1
    assert.match((await run()).message, /503/)
    assert.deepEqual(probes, ['1.zip','2.zip','3.zip'])
  } finally {
    WebDavClient.budgetExhausted = oldBudget
  }
})

test('on-demand PDF pins the target and releases the lock on success and failure', async () => {
  const { sync } = fixture()
  sync.busyMessage = () => 'busy'
  sync.pullItemPdf = async () => {
    await Promise.resolve()
    assert.equal(sync.isSyncInProgress(), true)
    await assert.rejects(sync.resetCloudData({}, noop), /busy/)
    return 'local.pdf'
  }
  assert.equal(await sync.ensureItemPdfReady({}, {}), 'local.pdf')
  assert.equal(sync.isSyncInProgress(), false)
  sync.pullItemPdf = () => { throw new Error('offline') }
  await assert.rejects(sync.ensureItemPdfReady({}, {}), /offline/)
  assert.equal(sync.isSyncInProgress(), false)
})

test('Huawei ZIP reader rejects a revision delivered during a read, even within the same second', async () => {
  let revision = 1n
  const fs = { stat: () => ({size: 2, mtime: 1, mtimeNs: revision, ino: 10n}), open: () => ({fd: 1}),
    OpenMode: {}, close: noop, read: () => 1 }
  const Huawei = load('HuaweiCloudClient', { fs, WebDavResponse, hilog: {warn:noop} })
  const client = new Huawei('cloud')
  Object.assign(client, { pathExists: () => true, ensureCached: noop })
  assert.equal((await client.getBuffer('a.zip')).ok, false, 'short read')
  client.readBuffer = () => { revision++; return bytes('a1') }
  const stale = await client.getBuffer('a.zip')
  assert.equal(stale.status, 412)
  assert.equal(stale.body.byteLength, 0)
  client.readBuffer = () => bytes('a2')
  const current = await client.getBuffer('a.zip')
  assert.equal(text(current.body), 'a2')
  assert.equal(current.headers.etag, (await client.head('a.zip')).headers.etag)
})

test('Huawei ZIP guarded rename refuses a version delivered during temp write', async () => {
  let renamed = 0
  const fs = { stat: () => ({size: 11, mtime: 2}), open: () => ({fd: 1}), OpenMode: {},
    write: (fd, data) => data.byteLength, fsync: noop, close: noop, unlink: p => assert.match(p, /\.citeora-tmp$/),
    rename: () => { renamed++ } }
  const Huawei = load('HuaweiCloudClient', { fs, WebDavResponse, hilog: {warn:noop} })
  const client = new Huawei('cloud')
  client.ensureParent = noop
  assert.equal((await client.putBuffer('a.zip', bytes('zip'), '"11-1"')).status, 412)
  assert.equal(renamed, 0)
  assert.equal((await client.putBuffer('a.zip', bytes('zip'), '"11-2"')).status, 201)
  assert.equal(renamed, 1)
  fs.stat = path => ({size: 11, mtime: path.endsWith('.citeora-tmp') ? 3 : renamed === 1 ? 2 : 4})
  const written = await client.putBuffer('a.zip', bytes('zip'), '"11-2"')
  assert.equal(written.headers.etag, '"11-3"', 'receipt cannot include the later daemon revision')
  assert.equal((await client.head('a.zip')).headers.etag, '"11-4"')
  assert.equal((await client.putBuffer('a.zip', bytes('zip'), written.headers.etag)).status, 412)
  assert.equal(renamed, 2)
})

test('reset holds the sync lock through deletion, refuses concurrent operations and clears only the saved target', async () => {
  class HuaweiCloudClient {}
  const deleted = []
  let target = 'huawei|'
  const prefs = { cloudTargetPrefix: () => target, setCloudLastSuccess: noop, setCloudMirrorIndex: noop,
    setCloudRemoteEtag: noop, setCloudPushedSha: noop, setCloudWeeklyBackupAt: noop, setCloudMirrorScanAt: noop,
    setCloudPullBlockedUntil: noop, setCloudPushBlockedUntil: noop }
  const sync = load('CloudSyncService', { PreferencesUtil: prefs, HuaweiCloudClient,
    DBHelper: { deleteCloudSyncObjectsForTarget: key => deleted.push(key) } })
  const client = new HuaweiCloudClient()
  Object.assign(sync, { clientFromConfig: () => client, busyMessage: () => 'busy',
    syncProviderTransport: noop, waitForFileSyncCompleted: () => true })
  client.deleteAllContents = async () => {
    assert.equal(sync.isSyncInProgress(), true)
    await assert.rejects(sync.resetCloudData({}, noop), /busy/)
  }
  await sync.resetCloudData({}, noop)
  assert.equal(sync.isSyncInProgress(), false)
  assert.deepEqual(deleted, ['huawei|'])
  client.deleteAllContents = () => { target = 'webdav|b|' }
  await assert.rejects(sync.resetCloudData({}, noop), /destination changed/)
  assert.equal(sync.isSyncInProgress(), false)
  assert.deepEqual(deleted, ['huawei|', 'huawei|'])
})

test('exhausted WebDAV budget never suppresses Huawei ZIP downloads', async () => {
  class HuaweiCloudClient { isMaterialized() { return true } }
  const sync = load('CloudSyncService', {
    WebDavClient, WebDavResponse, HuaweiCloudClient, Sha256Compat, hilog: { info: noop },
    DBHelper: { queryLiteratureItemsWithoutPdf: () => [{ id: 1, title: 'test' }] },
    AppStorage: { get: noop, setOrCreate: noop },
    PreferencesUtil: { cloudTargetPrefix: () => 'huawei|', getCloudProvider: () => 'huawei',
      getCloudRemoteDir: () => '', addCloudPdfPulledTotal: noop },
    LibraryTransferService: { importLibraryFile: () => ({ success: true, attachments: 1 }) }
  })
  let probes = 0
  Object.assign(sync, { identityKeyFor: () => 'doi:test', ensureDirectory: noop,
    downloadArchiveTo: () => { probes++; return true } })
  const previous = WebDavClient.budgetExhausted
  try {
    WebDavClient.budgetExhausted = () => true
    assert.equal(await sync.downloadItemZips({}, new WebDavClient('', '', ''), 1), 0)
    assert.equal(await sync.downloadItemZips({}, new HuaweiCloudClient(), 1), 1)
    assert.equal(probes, 1)
  } finally {
    WebDavClient.budgetExhausted = previous
  }
})

test('manual deferred sync refreshes the UI exactly when PDFs landed', async () => {
  const source = readFileSync(path.join(__dirname, '../../entry/src/main/ets/components/CloudSyncDialog.ets'), 'utf8')
  const start = source.indexOf('  private async runUpload(')
  const method = source.slice(start, source.indexOf('\n  }', start) + 4)
  for (const changed of [false, true]) {
    const service = { isSyncInProgress: () => false, scheduleDeferredPullRetry: noop,
      uploadArchive: () => ({ deferred: true, changed, message: 'deferred' }) }
    const Dialog = Function('CloudSyncService', 'AppStorage',
      stripTypeScriptTypes('class Dialog {\n' + method + '\n}') + '\nreturn Dialog')(service, { get: () => ({}) })
    let refreshes = 0
    const dialog = Object.assign(new Dialog(), { busyKind: '', configFilled: () => true, saveConfig: noop,
      setStatus: noop, showToast: noop, refreshLastSyncLine: noop, loadCloudUsage: noop,
      onRestored: () => refreshes++ })
    await dialog.runUpload()
    assert.equal(refreshes, Number(changed))
  }
})

test('WebDAV validators and ZIP skips follow the normalized server, account and directory', async () => {
  const prefs = load('../utils/PreferencesUtil', { Sha256Compat }, 'PreferencesUtil')
  const kv = new Map()
  prefs.prefs = { getSync: (key, def) => kv.get(key) ?? def,
    putSync: (key, value) => kv.set(key, value), flush: async () => {} }
  const db = {
    queryAllLiteratureItems: () => [{ id: 1, dateModified: 20 }], queryAttachmentsByItemId: () => [{}]
  }
  const sync = load('CloudSyncService', { PreferencesUtil: prefs, DBHelper: db, WebDavClient, Sha256Compat,
    WebDavResponse,hilog:{warn:noop},StorageService: { resolveAttachmentPath: () => 'paper.pdf' },
    fs: { statSync: () => ({size: 410}), unlink:noop } })
  Object.assign(sync, { identityKeyFor: () => 'key', itemZipName: () => 'attachments/file.zip',
    ensureRemoteFolder: noop, buildItemZip: () => 'file.zip', readAllBytes: () => bytes('zip') })
  const sent = []
  const client = new WebDavClient('', '', '')
  client.listCollection = () => ({ ok: false })
  client.getText = () => null
  client.putBufferIfMatch = path => { sent.push(path); return reply(201, '"published"') }
  zipReceipts(db, client, prefs.cloudTargetPrefix)
  const set = (server, user, dir) => {
    prefs.setCloudServer(server)
    prefs.setCloudUser(user)
    prefs.setCloudRemoteDir(dir)
  }
  set('https://a.invalid', '测试用户', 'A')
  const initial = prefs.cloudTargetPrefix()
  const normalized = JSON.stringify(['https://a.invalid', '测试用户', 'A'])
  assert.equal(initial, 'webdav|' + createHash('sha256').update(normalized).digest('hex').slice(0, 32) + '|')
  assert.equal(await sync.uploadItemZips({}, client), 1)
  prefs.setCloudRemoteEtag('"A"')
  prefs.setCloudPushedSha('digest-A')
  prefs.setCloudPushBlockedUntil(100)
  for (const config of [['https://a.invalid', '测试用户', 'B'], ['https://b.invalid', '测试用户', 'A'],
    ['https://a.invalid', 'another', 'A']]) {
    set(...config)
    assert.equal(prefs.getCloudRemoteEtag(), '')
    assert.equal(prefs.getCloudPushedSha(), '')
    assert.equal(prefs.getCloudPushBlockedUntil(), 0)
    assert.equal(sync.stripDbRemotePath(initial + 'paper.pdf'), '')
    assert.equal(await sync.uploadItemZips({}, client), 1)
  }
  set('https://a.invalid/', '测试用户', '/A/')
  assert.equal(prefs.getCloudRemoteEtag(), '"A"')
  assert.equal(prefs.getCloudPushedSha(), 'digest-A')
  assert.equal(await sync.uploadItemZips({}, client), 0)
  assert.deepEqual(sent, ['A', 'B', 'A', 'A'].map(dir => dir + '/attachments/file.zip'))
  assert.equal(sync.isMirrorRecord(initial + 'attachments/file.zip'), false)
  assert.equal(sync.isMirrorRecord(initial + 'category/paper.pdf'), true)
})

test('SQLite isolates legacy mirror, ZIP negative cache and reset by destination', async () => {
  const src = readFileSync(path.join(__dirname, '../../entry/src/main/ets/model/DBHelper.ets'), 'utf8')
  const names = ['queryLiteratureItemsWithoutPdf', 'queryCloudSyncPdfPathByItem',
    'queryCloudSyncMetaPathByItem', 'deleteCloudSyncObjectsForTarget','queryMirrorDigest',
    'queryZipReceipt','isCloudSyncObjectCurrent']
  const methods = names.map(name => {
    const start = src.indexOf('  static async ' + name + '(')
    assert.ok(start >= 0)
    return src.slice(start, src.indexOf('\n  }', start) + 4)
  }).join('\n')
  const db = Function('CloudSyncObjectRecord',stripTypeScriptTypes('class DBHelper {\n' + methods + '\n}') +
    '\nreturn DBHelper')(class {})
  const sql = new DatabaseSync(':memory:')
  try {
    sql.exec("CREATE TABLE local_articles(id,deletedAt,dateModified);INSERT INTO local_articles VALUES(1,0,10);" +
      "CREATE TABLE attachments(itemId,id,isPrimary);CREATE TABLE cloud_sync_tombstones(objectKey,attachmentId);" +
      "CREATE TABLE cloud_sync_objects(itemId,remotePath,objectKey,syncState,modifiedAt);" +
      "INSERT INTO cloud_sync_objects VALUES(1,'A|paper.pdf','a','synced',1),(1,'B|paper.pdf','b','synced',1)," +
      "(1,'A|.citeora-sync/objects/meta/1','c','synced',1),(1,'A|absent|mirror|1','A|absent|mirror|1','absent',10);")
    Object.assign(db, { store: sql, ITEM_COLUMNS: ['id'], safeGetString: (row, key) => row[key],
      safeClose: noop, safeGoToNextRow: Boolean, safeQuerySql: (q, args) => sql.prepare(q).get(...args),
      safeExecuteSql: (q, args) => sql.prepare(q).run(...args),
      queryLiteratureItemsFromSql: (q, args) => sql.prepare(q).all(...args) })
    sql.exec("ALTER TABLE cloud_sync_objects ADD COLUMN attachmentId TEXT DEFAULT 'main'")
    assert.equal(await db.queryCloudSyncPdfPathByItem(1, 'A|'), 'A|paper.pdf')
    assert.equal(await db.queryCloudSyncMetaPathByItem(1, 'B|'), '')
    sql.exec("ALTER TABLE cloud_sync_objects ADD COLUMN itemKey TEXT DEFAULT 'original';" +
      "ALTER TABLE cloud_sync_objects ADD COLUMN sha256 TEXT DEFAULT '';" +
      "UPDATE cloud_sync_objects SET objectKey=remotePath,sha256='expected' WHERE objectKey='a';" +
      "ALTER TABLE local_articles ADD COLUMN doi TEXT DEFAULT 'original'")
    sql.exec("INSERT INTO cloud_sync_objects(itemId,remotePath,objectKey,syncState,modifiedAt,itemKey,sha256,attachmentId) VALUES(1,'A|zzz.pdf','A|zzz.pdf','synced',2,'original','suppDigest','supp')")
    assert.equal(await db.queryCloudSyncPdfPathByItem(1,'A|','main'),'A|paper.pdf')
    assert.equal(await db.queryCloudSyncPdfPathByItem(1,'A|','missing'),'')
    assert.equal(await db.queryCloudSyncPdfPathByItem(1,'A|'),'')
    assert.equal(await db.queryMirrorDigest(1,'original','A|zzz.pdf','main'),'')
    sql.exec("INSERT INTO cloud_sync_tombstones VALUES('A|paper.pdf','previous');INSERT INTO attachments VALUES(1,'supp',0)")
    assert.equal(await db.queryCloudSyncPdfPathByItem(1,'A|','main'),'A|paper.pdf')
    assert.equal(await db.queryMirrorDigest(1,'original','A|paper.pdf','main'),'expected')
    sql.exec("UPDATE cloud_sync_tombstones SET attachmentId='main'")
    assert.equal(await db.queryCloudSyncPdfPathByItem(1,'A|','main'),'')
    assert.equal(await db.queryMirrorDigest(1,'original','A|paper.pdf','main'),'')
    sql.exec("UPDATE cloud_sync_tombstones SET attachmentId=''")
    assert.equal(await db.queryCloudSyncPdfPathByItem(1,'A|'),'')
    assert.equal(await db.queryMirrorDigest(1,'original','A|zzz.pdf'),'')
    assert.equal(await db.queryMirrorDigest(1,'original','A|paper.pdf'),'')
    sql.exec("DELETE FROM attachments;DELETE FROM cloud_sync_tombstones;DELETE FROM cloud_sync_objects WHERE attachmentId='supp'")
    assert.equal(await db.queryMirrorDigest(1,'original','A|paper.pdf'),'expected')
    assert.equal(await db.queryMirrorDigest(1,'other','A|paper.pdf'),'')
    assert.equal(await db.queryMirrorDigest(2,'original','A|paper.pdf'),'')
    assert.equal(await db.queryMirrorDigest(1,'original','B|paper.pdf'),'')
    const get = prefix => db.queryLiteratureItemsWithoutPdf(10, 0, prefix, item => item.doi)
    const methodsBefore = {...db}
    const cursor = (q,args) => ({rows:sql.prepare(q).all(...args)})
    Object.assign(db, { ITEM_COLUMNS:['id','doi'], safeQuerySql:cursor,
      safeGoToNextRow:c=>!!(c.row=c.rows.shift()), readLiteratureItemFromRow:c=>c.row,
      safeGetString:(c,key)=>c.row[key] })
    assert.equal((await get('A|absent|mirror|')).length, 0)
    assert.equal((await get('A|absent|zip|')).length, 1)
    assert.equal((await get('B|absent|mirror|')).length, 1)
    sql.exec("UPDATE local_articles SET doi='corrected'")
    assert.equal((await get('A|absent|mirror|')).length, 1)
    Object.assign(db,methodsBefore)
    db.safeGetLong=(row,key)=>row[key]
    sql.exec("ALTER TABLE cloud_sync_objects ADD COLUMN etag TEXT DEFAULT 'tag';" +
      "ALTER TABLE cloud_sync_objects ADD COLUMN revision INTEGER DEFAULT 2;")
    for(const state of ['staged','pending','synced']){
      sql.prepare("UPDATE cloud_sync_objects SET syncState=? WHERE objectKey='A|paper.pdf'").run(state)
      const current=state==='synced'
      assert.equal(!!await db.queryZipReceipt('A|paper.pdf'),current)
      assert.equal(!!await db.queryZipReceipt('A|paper.pdf',true),!current)
      assert.equal(await db.isCloudSyncObjectCurrent('A|paper.pdf','expected',2),current)
      assert.equal(await db.isCloudSyncObjectCurrent('A|paper.pdf','expected',2,'staged'),state==='staged')
    }
    await db.deleteCloudSyncObjectsForTarget('A|')
    assert.equal(await db.queryCloudSyncPdfPathByItem(1, 'A|'), '')
    assert.equal(await db.queryCloudSyncPdfPathByItem(1, 'B|'), 'B|paper.pdf')
  } finally {
    sql.close()
  }
})

test('Huawei restore distinguishes stat permission loss from an absent archive',async()=>{
  for(const denied of [true,false]) {
    const fs={stat:()=>{throw Error(denied?'EACCES':'ENOENT')}}
    const Huawei=load('HuaweiCloudClient',{fs,WebDavResponse,hilog:{warn:noop}})
    const {sync}=fixture(Huawei)
    const client=new Huawei('cloud')
    sync.clientFromConfig=()=>client
    const status=await sync.downloadAndRestore({cacheDir:'cache'})
    assert.equal(status.success,!denied)
    assert.match(status.message,denied?/EACCES/:/cloud_no_remote/)
  }
})

function splitLibraryFixture() {
  const f=fixture()
  const {client,state}=f
  state.remote=null
  state.index=Object.assign(reply(200,'"index"'),{bodyText:'{"parts":2,"size":6}'})
  client.head=path=>path.endsWith('.idx')?state.index:state.remote
  client.getText=path=>path.endsWith('.idx')?state.index:null
  client.getBuffer=path=>path.endsWith('.p0')?reply(200,'"p0"','old'):
    path.endsWith('.p1')?reply(200,'"p1"','zip'):state.remote
  return f
}

test('69 and 138-part migrations finish in two windows only after a fresh double scan',async()=>{
  const start=WebDavClient.requestWindowStart,count=WebDavClient.requestCount
  try{
    for(const parts of [69,138])for(const changed of [false,true]){
      const {client,state,run}=splitLibraryFixture()
      state.index.bodyText=JSON.stringify({parts,size:parts*3})
      let mutate=false,reads=0
      client.getBuffer=p=>{WebDavClient.noteRequest()
        if(!p.includes('.p'))return null
        reads++
        return reply(200,'"p"',mutate&&p.endsWith('.p1')?'new':'old')
      }
      for(const k of ['head','getText','requestWithExtraHeader']){
        const prev=client[k]
        client[k]=(...args)=>{WebDavClient.noteRequest();return prev(...args)}
      }
      WebDavClient.requestWindowStart=Date.now()
      WebDavClient.requestCount=0
      const first=await run()
      assert.equal(first.deferred,true,first.message)
      assert.equal(state.writes.length,0)
      assert.equal(WebDavClient.requestCount,parts*2+4)
      assert.equal(state.completed,undefined)
      WebDavClient.requestCount=280
      assert.equal((await run()).deferred,true)
      assert.equal(WebDavClient.requestCount,280)
      assert.equal(state.imports.length,1)
      WebDavClient.requestCount=0
      reads=0
      mutate=changed
      const next=await run()
      assert.equal(next.success,!changed,next.message)
      assert.equal(state.imports.length,1)
      assert.equal(state.writes.length,changed?0:1)
      if(!changed)assert.equal(reads,parts*2)
      assert.ok(WebDavClient.requestCount<=280)
    }
  }finally{WebDavClient.requestWindowStart=start;WebDavClient.requestCount=count}
})

test('manual restore detects split-only backups and prefers a later canonical archive',async()=>{
  const {sync,state}=splitLibraryFixture()
  assert.equal((await sync.probeCloudLibrary()).cloudHasArchive,true)
  assert.equal(await sync.hasRemoteLibraryChanged(),true)
  const first=await sync.downloadAndRestore({cacheDir:'cache'})
  assert.equal(first.success,true,first.message)
  assert.equal(first.changed,true)
  state.remote=reply(200,'"new"','latest')
  const second=await sync.downloadAndRestore({cacheDir:'cache'})
  assert.equal(second.success,true,second.message)
  assert.deepEqual(state.imports,['oldzip','latest'])
})

test('split-only archive migrates by create-only PUT and never reimports obsolete parts',async()=>{
  const {sync,state,run}=splitLibraryFixture()
  const result=await run()
  assert.equal(result.success,true,result.message)
  assert.deepEqual(state.writes.map(w=>w.headers),[{'If-None-Match':'*'}])
  assert.deepEqual(state.imports,['oldzip'])
  state.forced=0
  state.remoteContentSha=state.localSha
  assert.equal((await run()).success,true)
  assert.deepEqual(state.imports,['oldzip','current/oldzip'])
  assert.equal(state.writes.length,1)
})

test('zero-byte archive does not hide an intact split backup and replacement matches the empty revision',async()=>{
  const {sync,state,run}=splitLibraryFixture()
  state.remote=reply(200,'"empty"','')
  const manual=await sync.downloadAndRestore({cacheDir:'cache'})
  assert.equal(manual.success,true,manual.message)
  const automatic=await run()
  assert.equal(automatic.success,true,automatic.message)
  assert.deepEqual(state.imports,['oldzip','oldzip'])
  assert.deepEqual(state.writes.map(w=>w.headers),[{'If-Match':'"empty"'}])
})

test('a broken index next to an interrupted upload cannot be acknowledged or overwritten',async()=>{
  const {state,run}=splitLibraryFixture()
  state.remote=reply(200,'"empty"','')
  state.index.bodyText='{'
  const result=await run()
  assert.equal(result.success,false)
  assert.deepEqual(state.writes,[])
  assert.equal(state.completed,undefined)
})

test('an equal split-only library still migrates once and avoids repeated downloads',async()=>{
  const {state,run}=splitLibraryFixture()
  state.remoteContentSha=state.localSha
  for(let i=0;i<2;i++){
    const result=await run()
    assert.equal(result.success,true,result.message)
  }
  assert.deepEqual(state.imports,['oldzip'])
  assert.deepEqual(state.writes.map(w=>w.headers),[{'If-None-Match':'*'}])
  assert.equal(state.etag,'"uploaded"')
})

test('a canonical archive appearing during split migration must be merged before replacement',async()=>{
  const {state,client,run}=splitLibraryFixture()
  const put=client.requestWithExtraHeader
  client.requestWithExtraHeader=(...args)=>{
    if(!state.remote)state.remote=reply(200,'"new"','latest')
    return put(...args)
  }
  assert.equal((await run()).success,true)
  assert.deepEqual(state.imports,['oldzip','latest'])
  assert.deepEqual(state.writes.map(w=>w.headers),[{'If-None-Match':'*'},{'If-Match':'"new"'}])
})

test('incomplete or changing legacy archive cannot be published or acknowledged',async()=>{
  for(const mode of ['short','changed','changed after merge']) {
    const {client,state,run}=splitLibraryFixture()
    if(mode==='short')state.index.bodyText='{"parts":2,"size":7}'
    let reads=0
    client.getText=()=> (++reads=== (mode==='changed'?2:3)) ?
      Object.assign(reply(200,'"changed"'),{bodyText:state.index.bodyText}):state.index
    const result=await run()
    assert.equal(result.success,false)
    assert.equal(state.completed,undefined)
    assert.equal(state.writes.length,0)
    assert.equal(state.imports.length,mode==='changed after merge'?1:0)
  }
})

test('a split rewrite with unchanged length, part ETag and index blocks migration',async()=>{
  for(const phase of ['during download','after merge']){
    const {client,state,run}=splitLibraryFixture()
    const get=client.getBuffer
    let seen=0
    client.getBuffer=path=>{
      if(path.endsWith('.p1')&&++seen>1&&(phase==='during download'||state.imports.length)){
        return reply(200,'"p1"','new')
      }
      return get(path)
    }
    const res=await run()
    assert.equal(res.success,false)
    assert.equal(state.writes.length,0)
    assert.equal(state.completed,undefined)
    assert.deepEqual(state.imports,phase==='during download'?[]:['oldzip'])
  }
})

test('migration rejects replacement of a previously verified first part during the final forward sweep',async()=>{
  const {client,state,run}=splitLibraryFixture()
  const get=client.getBuffer
  let replaced=false
  client.getBuffer=path=>{
    if(path.endsWith('.p1')&&state.imports.length)replaced=true
    if(path.endsWith('.p0')&&replaced)return reply(200,'"p0"','new')
    return get(path)
  }
  const result=await run()
  assert.equal(replaced,true)
  assert.equal(result.success,false)
  assert.equal(state.writes.length,0)
  assert.equal(state.completed,undefined)
})

test('legacy download and metadata reads retain the exact old DOI prefix and never reuse its ETag',async()=>{
  for(const doi of ['DOI: 10.1000/ABC','doi:10.1000/abc','https://doi.org/ 10.1000/ABC']){
    const {sync,client,LibraryTransferService}=fixture()
    const service=load('LibraryTransferService',{})
    Object.assign(LibraryTransferService,{matchesItemMetadata:service.matchesItemMetadata})
    const item={id:1,doi}, key=service.publicItemIdentity(item)
    const prior='doi:'+doi.toLowerCase().replace('https://doi.org/','')
    assert.deepEqual(sync.zipKeys(item,key),[key,prior])
    const zip=await sync.itemZipName(prior)
    const meta=await sync.metaPathFor(prior)
    const payload=JSON.stringify({recordType:'item',item:{item,attachments:[]}})
    client.getBuffer=path=>path===zip?reply(200,'"old"','zip'):null
    client.getText=path=>path===meta?Object.assign(reply(200),{bodyText:payload}):null
    const transfer=new WebDavResponse()
    assert.equal(await sync.downloadItemZip(client,item,key,'tmp',transfer),true)
    assert.equal(transfer.headers.etag,'')
    assert.equal((await sync.readItemMetadata(client,item,key)).bodyText,payload)
  }
})

test('an upload merges a historical DOI archive before creating its canonical successor',async()=>{
  const {sync,db,client,state,LibraryTransferService:transfer,uploadItemZips,run}=fixture()
  const service=load('LibraryTransferService',{})
  Object.assign(state,{etag:'"A"',forced:Date.now(),sha:state.localSha})
  const item={id:1,doi:'DOI: 10.1/A',title:'A'}
  transfer.publicItemIdentity=service.publicItemIdentity
  const old=await sync.itemZipName('doi:doi: 10.1/a')
  const current=await sync.itemZipName('doi:10.1/a')
  const receipts=zipReceipts(db,client)
  const wrong=await sync.itemZipName('wrong')
  sync.zipLookupKeys=()=>['doi:10.1/a','wrong','doi:doi: 10.1/a']
  receipts.set('webdav|test|'+wrong,{itemId:2,etag:'"wrong"'})
  receipts.set('webdav|test|'+old,{itemId:1,etag:'"old"'})
  const files=[{id:'main'}]
  db.queryAllLiteratureItems=()=>[item]
  db.queryAttachmentsByItemId=()=>files
  Object.assign(sync,{uploadItemZips,buildItemZip:()=> 'out.zip',readAllBytes:()=> bytes(files.map(a=>a.id).join())})
  const probes=[]
  client.getBuffer=path=>{probes.push(path);return reply(200,'"old"','legacy')}
  transfer.importLibraryFile=(_file,_context,_compute,key)=>{
    assert.equal(key,'doi:10.1/a')
    if(probes.at(-1)===wrong)return {success:false,zipIdentityMismatch:true}
    files.push({id:'supp'})
    return {success:true,attachments:1,pdfAttachmentReferences:2}
  }
  client.putBufferIfMatch=(path,data,tag)=>{
    assert.equal(path,current)
    assert.equal(text(data),'main,supp')
    assert.equal(tag,'')
    return reply(201,'"current"')
  }
  assert.ok((await run()).success)
  assert.deepEqual(probes,[wrong,old])
  assert.equal(receipts.get('webdav|test|'+current).etag,'"current"')
  assert.equal(receipts.get('webdav|test|'+old).etag,'"old"')
})

test('all first five legacy accent combinations survive a sixth decomposable character',()=>{
  const service=load('LibraryTransferService',{})
  const sync=load('CloudSyncService',{LibraryTransferService:service})
  for(const field of ['title','author'])for(const link of ['url','']){
    const item={year:2023,title:'abc',author:'def',link,[field]:'é'.repeat(6)}
    const keys=sync.zipKeys(item,service.publicItemIdentity(item))
    for(let mask=0;mask<32;mask++){
      const value=Array.from(item[field],(ch,i)=>mask&(1<<i)?ch.normalize('NFD'):ch).join('')
      const mixed={...item,[field]:value}
      assert.ok(keys.includes('meta2:'+JSON.stringify([mixed.title,'2023',mixed.author,link])))
    }
    assert.ok(keys.length<=108)
  }
})

test('additional accent masks do not displace old long-name spellings or first-author aliases',()=>{
  const service=load('LibraryTransferService',{})
  const sync=load('CloudSyncService',{LibraryTransferService:service})
  const item={year:2023,title:'é'.repeat(12),author:'author',link:'url'}
  const keys=sync.zipKeys(item,service.publicItemIdentity(item))
  for(let j=0;j<12;j++)for(const inverse of [true,false]){
    const mixed=Array.from(item.title,(ch,i)=>((j===i)!==inverse)?ch.normalize('NFD'):ch).join('')
    for(const link of ['url',''])assert.ok(keys.includes('meta2:'+JSON.stringify([mixed,'2023','author',link])))
    assert.ok(keys.includes('meta:'+mixed+'|2023|author'))
  }
  assert.ok(keys.length<=108)
})

test('lookup includes historical unlinked and first-author aliases for later mixed-accent candidates',()=>{
  const service=load('LibraryTransferService',{})
  const sync=load('CloudSyncService',{LibraryTransferService:service})
  for(const field of ['title','author']){
    const item={year:2023,title:'abc',author:'def',link:'url',[field]:'é'.repeat(6)}
    const key=service.publicItemIdentity(item)
    const keys=sync.zipLookupKeys(item,key)
    const initial=sync.zipKeys(item,key)
    assert.deepEqual(keys.slice(0,initial.length),initial)
    assert.equal(keys.length,192)
    const extended={...item,pages:'82-84'}
    const withIssue=sync.zipLookupKeys(extended,service.publicItemIdentity(extended))
    for(const prior of keys)assert.ok(withIssue.includes(prior))
    for(let mask=0;mask<64;mask++){
      const mixed={...item,[field]:Array.from(item[field],(ch,i)=>mask&(1<<i)?ch.normalize('NFD'):ch).join('')}
      for(const link of ['url',''])assert.ok(keys.includes('meta2:'+JSON.stringify([mixed.title,'2023',mixed.author,link])))
      assert.ok(keys.includes('meta:'+mixed.title+'|2023|'+mixed.author))
    }
  }
})

test('mixed decomposition on the sixth character remains discoverable within the probe limit',()=>{
  const service=load('LibraryTransferService',{})
  const sync=load('CloudSyncService',{LibraryTransferService:service})
  for(const field of ['title','author']){
    const item={year:2023,title:'abc',author:'def',link:'url',[field]:'\u00e9'.repeat(6)}
    const keys=sync.zipKeys(item,service.publicItemIdentity(item))
    for(let i=0;i<6;i++){
      const mixed={...item,[field]:'\u00e9'.repeat(i)+'e\u0301'+'\u00e9'.repeat(5-i)}
      assert.ok(keys.includes('meta2:'+JSON.stringify([mixed.title,'2023',mixed.author,'url'])))
    }
    assert.ok(keys.length<=108)
  }
})

test('mixed accents within one title or author remain discoverable after a canonical restore',()=>{
  const service=load('LibraryTransferService',{})
  const sync=load('CloudSyncService',{LibraryTransferService:service})
  const item={year:2023,title:'\u00c9tude Montr\u00e9al',author:'M\u00fcller, Ren\u00e9',link:'url'}
  const keys=sync.zipKeys(item,service.publicItemIdentity(item))
  for(const a of ['NFC','NFD'])for(const b of ['NFC','NFD'])for(const c of ['NFC','NFD'])for(const d of ['NFC','NFD']){
    const title='\u00e9tude '.normalize(a)+'montr\u00e9al'.normalize(b)
    const author='m\u00fcller, '.normalize(c)+'ren\u00e9'.normalize(d)
    for(const link of ['url',''])assert.ok(keys.includes('meta2:'+JSON.stringify([title,'2023',author,link])))
    assert.ok(keys.includes('meta:'+title+'|2023|'+author.split(',')[0]))
  }
  const long={...item,title:'\u00e9'.repeat(100)}
  assert.ok(sync.zipKeys(long,service.publicItemIdentity(long)).length<=108)
})

test('a later metadata window resumes the unlinked citation search after a canonical recheck',async()=>{
  const service=load('LibraryTransferService',{Sha256Compat,DBHelper:{artifactAddressConflict:()=>false,archiveHint:()=>'',citationPeers:()=>[],itemSyncOrigin:()=>'',findLiteratureItemIdByIdentity:()=>7},LiteratureItem:class{}})
  const sync=load('CloudSyncService',{LibraryTransferService:service,WebDavClient,WebDavResponse,
    PreferencesUtil:{getCloudRemoteDir:()=>'',getCloudProvider:()=>'webdav',cloudTargetPrefix:()=>'one|'}})
  sync.metaPathFor=k=>k
  const current={id:7,title:'éééééé',year:2024,author:'one',link:'https://example.test/1',
    publication:'journal',volume:'2',issue:'3',pages:'23',publisher:'press',conference:'conf'}
  const old={...current,link:'',publication:''}
  const key=service.publicItemIdentity(current),address=service.publicItemIdentity(old)
  const keys=sync.zipLookupKeys(current,key)
  assert.ok(keys.indexOf(address)>280)
  const client=new WebDavClient('','',''),calls=[]
  const bodyText=JSON.stringify({recordType:'item',item:{item:old}})
  let quota=280
  const original=WebDavClient.budgetExhausted
  try{
    WebDavClient.budgetExhausted=()=>quota<=0
    client.getText=path=>{calls.push(path);quota--;return path===address?{ok:true,bodyText}:null}
    assert.ok(!(await sync.readItemMetadata(client,current,key)).ok)
    assert.equal(quota,0)
    quota=280
    assert.equal((await sync.readItemMetadata(client,current,key)).bodyText,bodyText)
    assert.equal(calls[280],key)
    assert.equal(calls[281],keys[280])
    assert.equal(sync.metadataCursor.size,0)
  }finally{WebDavClient.budgetExhausted=original}
})

test('completed citations find every prior subset and require a unique owner before reusing metadata',async()=>{
  let owner=7
  const service=load('LibraryTransferService',{Sha256Compat,DBHelper:{artifactAddressConflict:()=>false,archiveHint:()=>'',citationPeers:()=>[],itemSyncOrigin:()=>'',findLiteratureItemIdByIdentity:()=>owner},LiteratureItem:class{}})
  const sync=load('CloudSyncService',{LibraryTransferService:service,WebDavClient,
    PreferencesUtil:{getCloudRemoteDir:()=>'',getCloudProvider:()=>'webdav'}})
  sync.metaPathFor=k=>k
  const current={id:7,title:'same',year:2024,author:'one',link:'https://example.test/1',
    publication:'journal',volume:'2',issue:'3',pages:'23',publisher:'press',conference:'conf'}
  const key=service.publicItemIdentity(current)
  const keys=sync.zipLookupKeys(current,key)
  const fields=['publication','volume','issue','pages','publisher','conference']
  for(let mask=0;mask<64;mask++){
    const old={...current}
    for(let i=0;i<6;i++)if(!(mask&(1<<i)))old[fields[i]]=''
    const address=service.publicItemIdentity(old)
    assert.ok(keys.includes(address),address)
    assert.ok(keys.includes(service.publicItemIdentity({...old,link:''})),address)
    if(mask>1)continue
    for(owner of [7,0,9]){
      const bodyText=JSON.stringify({recordType:'item',item:{item:old}})
      const client={getText:path=>path===address?{ok:true,bodyText}:null}
      const result=await sync.readItemMetadata(client,current,key)
      assert.equal(!!result,owner===7)
    }
  }
})

test('issue-aware keys read four-field metadata and ZIP addresses without taking a different issue',async()=>{
  const service=load('LibraryTransferService',{})
  const sync=load('CloudSyncService',{LibraryTransferService:service,WebDavClient,
    PreferencesUtil:{getCloudRemoteDir:()=>'',getCloudProvider:()=>'webdav'}})
  const item={title:'same',year:2024,author:'one',link:'https://example.test/1',pages:'23',publication:'journal'}
  const key=service.publicItemIdentity(item)
  const legacy='meta2:'+JSON.stringify(['same','2024','one',item.link])
  assert.equal(JSON.parse(key.slice(6)).length,10)
  assert.deepEqual(sync.zipKeys(item,key).slice(0,2),[key,legacy])
  assert.equal(sync.zipLookupKeys(item,key).filter(k=>k===legacy).length,1)
  sync.metaPathFor=k=>k
  for(const pages of ['23','45']){
    const bodyText=JSON.stringify({recordType:'item',item:{item:{...item,pages}}})
    const reads=[]
    const result=await sync.readItemMetadata({getText:path=>{
      reads.push(path)
      return path===legacy?{ok:true,bodyText}:null
    }},item,key)
    assert.deepEqual(reads.slice(0,2),[key,legacy])
    assert.equal(result!==null,pages==='23')
  }
})

test('canonical metadata paths also probe pre-normalization ZIP addresses without changing URLs',()=>{
  const service=load('LibraryTransferService',{})
  const sync=load('CloudSyncService',{LibraryTransferService:service,LiteratureItem:class {}})
  const item={year:2020,title:'\u00c9tude clinique',author:'M\u00fcller',link:'https://example.org/a\u0301'}
  const other={...item,title:item.title.normalize('NFD'),author:item.author.normalize('NFD')}
  const key=service.publicItemIdentity(item)
  assert.equal(key,service.publicItemIdentity(other))
  assert.notEqual(key,service.publicItemIdentity({...item,link:item.link.normalize('NFC')}))
  const old='meta2:'+JSON.stringify([other.title.toLowerCase(),'2020',other.author.toLowerCase(),other.link])
  for (const target of [item,other]){
    const keys=sync.zipKeys(target,key)
    assert.equal(keys[0],key)
    assert.ok(keys.includes(old))
    for(const title of [item.title,other.title])for(const author of [item.author,other.author]){
      const fields=[title.toLowerCase(),'2020',author.toLowerCase(),item.link]
      assert.ok(keys.includes('meta2:'+JSON.stringify(fields)))
      assert.ok(keys.includes('meta:'+fields.slice(0,3).join('|')))
    }
    assert.equal(keys.length,new Set(keys).size)
  }
})

test('missing primary rejects stale mirror identity, digest, size or owner and publishes only verified bytes',async()=>{
  for(const mode of ['identity','digest','size','owner','pin','valid','legacy']){
    const primary={id:'abcdef01',itemId:1,isPrimary:true,fileName:'a.pdf',fileSize:404}
    const item={id:1,doi:'10/x'}
    const files=new Map()
    const hash=s=>createHash('sha256').update(s).digest('hex')
    if(mode==='pin')primary.promotionDigest=hash('different')
    const final='local/a.pdf'
    const fs={stat:p=>({size:files.get(p).length*101}),unlink:p=>files.delete(p),access:p=>files.has(p),
      moveFile:(a,b)=>{files.set(b,files.get(a));files.delete(a)},copyFile:(a,b)=>files.set(b,files.get(a))}
    const DBHelper={queryAttachmentsByItemId:()=>[primary],queryCloudSyncPdfPathByItem:()=> 'stored.pdf',
      queryMirrorDigest:()=>hash('good'),
      queryCollectionIdsByArticleId:()=>[],queryAllCollections:()=>[],queryAttachmentById:()=>primary,
      queryActiveLiteratureItemById:()=>mode==='owner'?{...item,doi:'10/y'}:item}
    const StorageService={hasPdfEnvelope:()=>false,isExternalStorage:()=>false,resolveAttachmentPath:()=>files.has(final)?final:'',
      getPrimaryCollectionRelativePath:()=>'',ensureHexDirForImport:()=>'local',getSandboxStorageDir:()=>'sandbox',
      verifyPdfRevision:(_row,p,size,sha)=>size===404&&files.has(p)&&hash(files.get(p))===sha,
      unlinkVerifiedRepair(p,size,digest){
        assert.equal(fs.stat(p).size,size)
        assert.equal(hash(files.get(p)),digest)
        files.delete(p)
      },
      sha256File:p=>hash(files.get(p))}
    const service=load('LibraryTransferService',{DBHelper,StorageService,fs,ServiceMsg:{format:k=>k}})
    const sync=load('CloudSyncService',{DBHelper,StorageService,fs,WebDavResponse,LibraryTransferService:service,
      setTimeout:cb=>cb(),
      PreferencesUtil:{isCloudSyncConfigured:()=>true,getCloudProvider:()=>'webdav',cloudTargetPrefix:()=>''},
      hilog:{info:noop,warn:noop},$r:()=>({}),I18nUtil:{getString:()=>''}})
    const payload=mode==='size'?'xx':'good'
    const bodyText=JSON.stringify({recordType:'item',item:{item:{...item,doi:mode==='identity'?'10/y':'10/x'},
      attachments:[{attachment:primary,sha256:hash(payload)}]}})
    let zip=0
    Object.assign(sync,{clientFromConfig:()=>({}),syncProviderTransport:noop,ensureDirectory:noop,
      stripDbRemotePath:v=>v,remotePath:v=>v,identityKeyFor:()=>'doi:10/x',
      readItemMetadata:()=>mode==='legacy'?null:{ok:true,status:200,bodyText},downloadItemZip:()=>{zip++;return false},
      downloadArchiveTo:(_c,_r,p)=>{files.set(p,mode==='digest'?'oops':payload);return true}})
    const result=await sync.ensureItemPdfReady(item,{cacheDir:'cache'})
    const valid=mode==='valid'||mode==='legacy'
    assert.equal(result,valid?final:'',mode)
    assert.equal(zip,valid?0:1,mode)
    assert.deepEqual([...files],valid?[[final,'good']]:[],mode)
  }
})

test('truncated primary triggers ZIP recovery instead of selecting a supplement in either storage mode',async()=>{
  for(const external of [false,true])for(const size of [0,32,100,234]){
    const rows=[{id:'s',isPrimary:false},{id:'p',isPrimary:true,fileSize:410}]
    const sizes={s:450,p:size}
    const sync=load('CloudSyncService',{
      StorageService:{hasPdfEnvelope:()=>false,isExternalStorage:()=>external,checkExternalStorageHealth:()=>true,
        resolveAttachmentPath:r=>r.id,getPrimaryCollectionRelativePath:()=>''},
      PreferencesUtil:{isCloudSyncConfigured:()=>true,getCloudProvider:()=>'webdav',cloudTargetPrefix:()=>''},
      WebDavResponse,DBHelper:{queryAttachmentsByItemId:()=>rows,queryCloudSyncPdfPathByItem:()=>'',
        queryCollectionIdsByArticleId:()=>[],queryAllCollections:()=>[]},
      fs:{stat:p=>({size:sizes[p]}),unlink:noop,access:()=>false},hilog:{info:noop,warn:noop},
      LibraryTransferService:{importLibraryFile:()=>{sizes.p=410;return {success:true}}},
      AppStorage:{get:()=>0,setOrCreate:noop},$r:()=>({}),I18nUtil:{getString:()=>''}
    })
    Object.assign(sync,{clientFromConfig:()=>({}),syncProviderTransport:noop,ensureDirectory:noop,
      identityKeyFor:()=>'doi:10/1',readItemMetadata:()=>({ok:true,status:200,bodyText:''}),downloadItemZip:()=>true})
    assert.equal(await sync.ensureItemPdfReady({id:1},{cacheDir:'cache'}),'p')
    assert.equal(sizes.p,410)
  }
})

test('automatic mirror sweep verifies the local receipt or remote descriptor and checks ownership before insertion',async()=>{
  for(const mode of ['receipt','descriptor','wrong digest','wrong identity','deleted','unverified']){
    const item={id:7,title:'test',doi:'10.1234/test'}
    const receipt=mode==='receipt'||mode==='wrong digest'||mode==='deleted'
    let saves=0,attached=0,remembered=0
    const sync=load('CloudSyncService',{
      DBHelper:{queryLiteratureItemsWithoutPdf:()=>[item],queryAllCollections:()=>[],queryCollectionIdsByArticleId:()=>[],
        queryCloudSyncPdfPathByItem:()=>'cached.pdf',queryMirrorDigest:()=>receipt?'a'.repeat(64):'',
        queryActiveLiteratureItemById:()=>mode==='deleted'?null:item,
        upsertCloudSyncObject:()=>remembered++,insertAttachment:(a,t,id,doi)=>{assert.equal(doi,item.doi);attached++}},
      LibraryTransferService:{describeSingleItemArchive:()=>({title:'test',attachmentSha256:mode==='unverified'?'':'a'.repeat(64)}),
        matchesItemMetadata:()=>mode!=='wrong identity'},
      StorageService:{sha256File:()=>mode==='wrong digest'?'b'.repeat(64):'a'.repeat(64),
        generateHexId:()=>'12345678',saveFileToHexStorage:()=>{saves++;return {}},getPrimaryCollectionRelativePath:()=>''},
      PreferencesUtil:{isCloudSyncConfigured:()=>true,cloudTargetPrefix:()=>''},hilog:{info:noop,warn:noop},
      fs:{unlink:noop,stat:()=>({size:512})},$r:()=>({}),I18nUtil:{getString:()=>''},HuaweiCloudClient:class{}
    })
    Object.assign(sync,{requestBudgetExhausted:()=>false,ensureDirectory:noop,notifyPulledPdfs:noop,remotePath:x=>x,dbRemotePath:x=>x,
      stripDbRemotePath:x=>x,identityKeyFor:()=>item.doi,itemIdentityKey:x=>x.doi,downloadArchiveTo:()=>true,
      discoverMirrorPdf:()=>'discovered.pdf',readItemMetadata:()=>({ok:true,bodyText:'meta'})})
    const n=await sync.sweepMissingCloudPdfs({cacheDir:'cache'},{},1)
    const expected=Number(mode==='descriptor'||mode==='receipt')
    assert.deepEqual([saves,attached,n],[expected,expected,expected],mode)
    if(!expected)assert.equal(remembered,0)
  }
})

test('all 64 paired spellings of a three-accent title and author include both legacy aliases',()=>{
  const service=load('LibraryTransferService',{})
  const sync=load('CloudSyncService',{LibraryTransferService:service})
  const item={year:2023,title:'ééé',author:'ààà',link:'url'}
  const keys=sync.zipLookupKeys(item,service.publicItemIdentity(item))
  assert.equal(keys.length,192)
  for(let mask=0;mask<64;mask++){
    const spelling=Array.from(item.title+item.author,(c,i)=>mask&(1<<i)?c.normalize('NFD'):c)
    const title=spelling.slice(0,3).join(''),author=spelling.slice(3).join('')
    for(const url of ['url',''])assert.ok(keys.includes('meta2:'+JSON.stringify([title,'2023',author,url])))
    assert.ok(keys.includes('meta:'+title+'|2023|'+author))
  }
})

test('a missing public ZIP, earlier requests and repeated 429s still allow verified split recovery',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    for(const [a,b,used,interval] of [[0,138,0,0],[138,1,2,0],[0,150,0,70],[90,80,0,70],[0,3,0,2],
      [70,1,134,0],[70,1,135,0],[70,1,136,0],[70,1,137,0],[70,1,138,0]]){
      const {sync,client,LibraryTransferService:lib,files}=fixture()
      let last='',reads=0,accepted=0,result
      sync.artifactKeys=()=>['public','scoped']
      sync.itemZipName=k=>k+'.zip'
      client.getText=name=>{
        WebDavClient.noteRequest()
        const parts=name==='public.zip.idx'?a:b
        return parts?{ok:true,headers:{},bodyText:JSON.stringify({parts,size:3*parts})}:null
      }
      client.getBuffer=name=>{
        WebDavClient.noteRequest()
        if(!name.includes('.p'))return null
        last=name
        if(name.startsWith('scoped')){
          reads++
          if(interval&&reads%interval===0)return reply(429)
        }
        return reply(200,'','zip')
      }
      lib.importLibraryFile=()=>{
        if(last.startsWith('public'))return {success:false,zipIdentityMismatch:true}
        assert.equal(text(files.get('tmp.zip')),'zip'.repeat(b))
        accepted++
        return {success:true,attachments:1}
      }
      for(let n=0;n<12&&!result;n++){
        WebDavClient.requestWindowStart=Date.now()
        WebDavClient.requestCount=used
        result=await sync.fetchItemZip({},client,{id:1},'public','tmp.zip',new WebDavResponse())
        assert.ok(WebDavClient.requestCount<=WebDavClient.REQUEST_BUDGET)
      }
      assert.equal(result?.success,true)
      assert.equal(accepted,1)
      assert.equal(reads-(interval?Math.floor(reads/interval):0),2*b)
      assert.equal(sync.splitDownloads.size,0)
      assert.equal(sync.zipDownloadCursor.size,0)
    }
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

test('a rejected listed split ZIP yields to the rest of a long legacy search',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    for(const count of [39,40,41,42]){
      const {sync,client,LibraryTransferService:service}=fixture()
      const keys=Array.from({length:192},(_,i)=>'k'+i)
      sync.artifactKeys=()=>keys
      sync.itemZipName=k=>'attachments/'+k+'.zip'
      let selected='',accepted=0,reads=0,result
      client.listCollection=()=>{
        WebDavClient.noteRequest()
        return {ok:true,entries:['k1.zip.idx','k191.zip.idx'].map(name=>({isCollection:false,name}))}
      }
      client.getText=name=>{
        WebDavClient.noteRequest()
        const parts=name==='attachments/k1.zip.idx'?count:name==='attachments/k191.zip.idx'?1:0
        return parts?{ok:true,headers:{},bodyText:JSON.stringify({parts,size:3*parts})}:null
      }
      client.getBuffer=name=>{
        WebDavClient.noteRequest()
        if(!name.includes('.zip.p'))return null
        selected=name
        if(name.startsWith('attachments/k191.'))reads++
        return reply(200,'','zip')
      }
      service.importLibraryFile=()=>{
        if(!selected.startsWith('attachments/k191.'))return {success:false,zipIdentityMismatch:true}
        accepted++
        return {success:true}
      }
      for(let n=0;n<10&&!result;n++){
        WebDavClient.requestCount=0
        WebDavClient.requestWindowStart=Date.now()
        const row={id:1}
        await sync.readItemMetadata(client,row,keys[0])
        result=await sync.fetchItemZip({},client,row,keys[0],'tmp.zip',new WebDavResponse())
        assert.ok(WebDavClient.requestCount<=WebDavClient.REQUEST_BUDGET)
      }
      assert.equal(result?.success,true,String(count))
      assert.equal(accepted,1)
      assert.equal(reads,2)
      assert.equal(sync.zipDownloadCursor.size,0)
      assert.equal(sync.splitDownloads.size,0)
    }
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

test('a foreign split public package cannot starve the correct split alias across windows',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    for(const [a,b] of [[90,80],[80,90],[1,138],[138,1],[130,20],[10,150],[138,138]]){
      const {sync,client,LibraryTransferService:lib}=fixture()
      let last='',reads=0,accepted=0,result
      sync.artifactKeys=()=>['public','scoped']
      sync.itemZipName=k=>k+'.zip'
      client.getText=name=>{
        WebDavClient.noteRequest()
        const parts=name==='public.zip.idx'?a:b
        return {ok:true,headers:{},bodyText:JSON.stringify({parts,size:3*parts})}
      }
      client.getBuffer=name=>{
        WebDavClient.noteRequest()
        if(!name.includes('.p'))return null
        last=name
        if(name.startsWith('scoped'))reads++
        return reply(200,'','zip')
      }
      lib.importLibraryFile=()=>{
        if(last.startsWith('public'))return {success:false,zipIdentityMismatch:true}
        accepted++
        return {success:true,attachments:1}
      }
      for(let n=0;n<10&&!result;n++){
        WebDavClient.requestWindowStart=Date.now()
        WebDavClient.requestCount=0
        result=await sync.fetchItemZip({},client,{id:1},'public','tmp.zip',new WebDavResponse())
        assert.ok(WebDavClient.requestCount<=WebDavClient.REQUEST_BUDGET)
      }
      assert.equal(result?.success,true)
      assert.equal(accepted,1)
      assert.equal(reads,2*b)
      assert.equal(sync.splitDownloads.size,0)
      assert.equal(sync.zipDownloadCursor.size,0)
    }
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

test('a late 138-part WebDAV alias resumes across windows without blocking the next item',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try {
    const {sync,db,client,LibraryTransferService:transfer,uploadItemZips}=fixture()
    const puts=[]
    let changed=false, imports=0, parts=0
    Object.assign(db,{queryAllLiteratureItems:()=>[{id:1},{id:2}],queryAttachmentsByItemId:()=>[{id:'main'}],
      queryZipReceipt:()=>null,upsertCloudSyncObject:noop})
    Object.assign(sync,{identityKeyFor:item=>item.id===1?'canonical':'other',
      zipLookupKeys:item=>item.id===1?['canonical','legacy']:['other'],itemZipName:k=>k+'.zip',
      readAllBytes:()=>bytes('file'),buildItemZip:()=> 'out.zip'})
    Object.assign(client,{head:()=>{WebDavClient.noteRequest();return null},
      listCollection:()=>{WebDavClient.noteRequest();return {ok:true,entries:[]}},
      getBuffer:name=>{
        WebDavClient.noteRequest()
        if(!name.startsWith('legacy.zip.p'))return null
        parts++
        return reply(200,'',changed&&name.endsWith('.p0')?'bad':'zip')
      },
      getText:name=>{
        WebDavClient.noteRequest()
        return name==='legacy.zip.idx'?{ok:true,headers:{},bodyText:JSON.stringify({parts:138,size:414})}:null
      },
      putBufferIfMatch:name=>{WebDavClient.noteRequest();puts.push(name);return reply(201,'"current"')}})
    transfer.importLibraryFile=()=>{imports++;return {success:true,attachments:1,pdfAttachmentReferences:1}}
    for(let i=0;i<6;i++){
      WebDavClient.requestWindowStart=Date.now()
      WebDavClient.requestCount=0
      changed=i===1
      if(i<5)await assert.rejects(uploadItemZips({},client))
      else await uploadItemZips({},client)
      assert.ok(WebDavClient.requestCount<=WebDavClient.REQUEST_BUDGET)
      if(i===0){
        assert.equal(parts,138)
        assert.deepEqual(puts,['other.zip'])
      }
      if(i<3)assert.equal(imports,0)
      assert.equal(puts.includes('canonical.zip'),i===5)
    }
    assert.equal(imports,1)
  } finally {
    Object.assign(WebDavClient,{requestWindowStart,requestCount})
  }
})

test('a split larger than the request window cannot starve the tail of a large library',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try {
    const {sync,db,client,uploadItemZips}=fixture()
    const files=[{id:'main'}],items=Array.from({length:400},(_,i)=>({id:i+1}))
    const manifest=sync.attachmentManifest(files,{})
    const heads=new Set()
    Object.assign(db,{queryAllLiteratureItems:()=>items,queryAttachmentsByItemId:()=>files,
      queryZipReceipt:path=>({itemId:Number(path.split('|').pop().split('.')[0]),sha256:manifest,etag:'"ok"'})})
    Object.assign(sync,{identityKeyFor:item=>String(item.id),zipLookupKeys:item=>[String(item.id)],
      itemZipName:k=>k+'.zip'})
    Object.assign(client,{head:name=>{
      WebDavClient.noteRequest()
      heads.add(name)
      return name==='1.zip'?null:reply(200,'"ok"')
    },listCollection:()=>{WebDavClient.noteRequest();return {ok:true,entries:[]}},
    getText:()=>{WebDavClient.noteRequest();return {ok:true,headers:{},bodyText:'{"parts":300,"size":900}'}}})
    for(let i=0;i<2;i++){
      WebDavClient.requestWindowStart=Date.now()
      WebDavClient.requestCount=0
      await assert.rejects(uploadItemZips({},client))
      assert.ok(WebDavClient.requestCount<=WebDavClient.REQUEST_BUDGET)
    }
    assert.equal(heads.size,400)
  } finally {
    Object.assign(WebDavClient,{requestWindowStart,requestCount})
  }
})

test('Huawei ZIP survives interruption before daemon confirmation or while committing the digest',async()=>{
  for(const failure of ['wait','database','unpinned','oldReceipt','sameStat']){
    class Huawei { pathFor(){return 'mounted.zip'} }
    const {sync,db,state,LibraryTransferService:transfer,uploadItemZips,PreferencesUtil:prefs}=fixture(Huawei)
    const client=new Huawei()
    prefs.getCloudProvider=()=>'huawei'
    const pinned=failure!=='unpinned'
    const row={id:'11111111',isPrimary:true,fileSize:410,promotionDigest:pinned?'old':''}
    let puts=0,staged=false,confirmed=0,receipt=null,fail=true
    Object.assign(db,{queryAllLiteratureItems:()=>[{id:1}],queryAttachmentsByItemId:()=>[row],
      queryZipReceipt:(_,unconfirmed=false)=>receipt&&(receipt.status==='synced')!==unconfirmed?receipt:null,
      upsertCloudSyncObject:(path,itemId,key,aid,src,remote,sha256,rev,status,etag)=>receipt={itemId,sha256,etag,status},
      markCloudSyncObjectPending:()=>{receipt.status='pending'},
      refreshBackupDigests:pins=>{if(fail&&failure==='database')throw Error('db busy');row.promotionDigest=pins.get(row)}})
    Object.assign(sync,{identityKeyFor:()=> 'A',zipLookupKeys:()=>['A'],itemZipName:()=> 'a.zip',
      waitForFileSyncRound:()=>{
        confirmed++
        if(fail&&failure==='sameStat'){state.mountedZip='evil';return 'completed'}
        if(fail&&failure!=='database'&&confirmed===1)throw Error('interrupted')
        return fail&&!pinned?'timeout':'completed'
      },
      readAllBytes:()=>bytes('file'),
      buildItemZip:(_id,_context,_key,_manifest,pins)=>{if(pinned)pins.set(row,'new');return 'out.zip'}})
    Object.assign(client,{head:()=>staged?reply(200,'"new"'):null,getText:()=>null,
      getBuffer:()=>reply(200,'"new"','file'),
      putBuffer:()=>{puts++;staged=true;return reply(201,'"new"')}})
    transfer.importLibraryFile=()=>({success:true,attachments:0,pdfAttachmentReferences:1,
      matchedBackupPins:new Map(pinned?[[row,'new']]:[])})
    await assert.rejects(uploadItemZips({},client),/interrupted|db busy|cloud_zip_upload_pending/)
    assert.equal(receipt.status,failure==='sameStat'?'pending':'staged')
    state.mountedZip='file'
    assert.equal(row.promotionDigest,pinned?'old':'')
    if(failure==='oldReceipt')receipt.status='synced'
    if(!pinned){
      await assert.rejects(uploadItemZips({},client))
      assert.equal(receipt.status,'pending')
    }
    fail=false
    await uploadItemZips({},client)
    assert.equal(receipt.status,'synced')
    assert.equal(row.promotionDigest,pinned?'new':'')
    await uploadItemZips({},client)
    assert.equal(puts,1)
    assert.equal(confirmed,pinned?2:3)
    if(failure==='sameStat'){
      state.mountedZip='evil'
      client.getBuffer=()=>reply(200,'"new"','evil')
      let attempts=0
      transfer.importLibraryFile=()=>{attempts++;return {success:false,message:'invalid zip'}}
      await assert.rejects(uploadItemZips({},client))
      assert.equal(attempts,1)
      assert.equal(puts,1)
    }
  }
})

test('Huawei mirror rechecks a staged upload, retries failed writes and only confirms published digests',async()=>{
  const digest=await Sha256Compat.hashString('g'.repeat(303))
  const row={id:'11111111',isPrimary:true,fileName:'main.pdf',fileSize:303,promotionDigest:'old'}
  const receipts=new Map(),tags=new Map(),remote=new Map()
  let mode='timeout', puts=0,waits=0,built=0,index='[]'
  const db={queryAllCollections:()=>[],queryAllLiteratureItems:()=>[{id:1}],queryAttachmentsByItemId:()=>[row],
    queryCollectionIdsByArticleId:()=>[],isCloudSyncObjectCurrent:(key,sha,rev,state='synced')=>receipts.get(key)===state,
    upsertCloudSyncObject:(k,a,b,c,d,e,f,g,h,tag)=>{receipts.set(k,h);tags.set(k,tag)},
    queryZipReceipt:async key=>({itemId:1,etag:tags.get(key),
      sha256:key.endsWith('metadata.json')?await Sha256Compat.hashString('metadata'):digest}),
    queryCloudSyncObjectPaths:()=>[],refreshBackupDigests:pins=>{row.promotionDigest=pins.get(row)}}
  const put=path=>{const tag='"rev'+(++puts)+'"';remote.set(path,tag);return reply(200,tag)}
  const client={pathFor:p=>p,putText:put,putBuffer:put,head:path=>remote.has(path)?reply(200,remote.get(path)):null}
  const sync=load('CloudSyncService',{DBHelper:db,Sha256Compat,WebDavClient,
    fs:{access:()=>true,stat:()=>({size:303})},
    LibraryTransferService:{buildSingleItemArchiveJson:(_id,_context,_aid,pins,digests)=>{
      if(pins)pins.set(row,digest);if(digests)digests.set(row.id,digest);return 'metadata'
    }},
    StorageService:{sha256File:p=>p.endsWith('metadata.json')?Sha256Compat.hashString('metadata'):digest,
      isExternalStorageAvailable:()=>true,getPrimaryCollectionRelativePath:()=>'category',
      resolveAttachmentPath:()=>'/source'},
    PreferencesUtil:{cloudTargetPrefix:()=>'',getCloudRemoteDir:()=>'',getCloudMirrorIndex:()=>index,
      getCloudProvider:()=>'huawei',setCloudMirrorIndex:value=>{index=value},setCloudMirrorBuiltAt:()=>{built++}},
    $r:key=>({id:key}),I18nUtil:{getString:()=>'',format:()=>''},hilog:{error:noop,info:noop,warn:noop}})
  Object.assign(sync,{ensureRemoteFolder:noop,ensureFolderPath:noop,clientFromConfig:()=>client,
    identityKeyFor:()=> 'A',waitForFileSyncRound:()=>{
      waits++
      if(mode==='lostDuringWait'){remote.clear();return 'completed'}
      return mode
    },
    readAllBytes:()=>bytes('g'.repeat(303))})
  for(const [verdict,status,count] of [['timeout','staged',2],['failed','pending',2],['timeout','staged',4],
      ['lostDuringWait','pending',6],['completed','synced',8]]){
    mode=verdict
    if(mode==='lostDuringWait'){
      const [pdf,meta]=remote.keys()
      remote.delete(pdf)
      remote.set(meta,'"replaced"')
    }
    const result=await sync.rebuildCategoryMirror({},noop)
    assert.equal(result.success,mode==='completed')
    assert.equal(puts,count)
    assert.deepEqual([...receipts.values()],[status,status])
    assert.equal(row.promotionDigest,mode==='completed'?digest:'old')
    assert.equal(built,mode==='completed'?1:0)
    assert.equal(JSON.parse(index).length,mode==='completed'?2:0)
  }
  assert.equal(waits,5)
  assert.equal(remote.size,2)
  assert.ok((await sync.rebuildCategoryMirror({},noop)).success)
  assert.equal(puts,8)
})

test('WebDAV split ZIP reserves requests for every verification read before starting',async()=>{
  const Dav=load('WebDavClient',{http},'WebDavClient')
  const client=new Dav('','','')
  const sync=load('CloudSyncService',{WebDavClient:Dav,WebDavResponse,Sha256Compat,
    fs:{OpenMode:{},open:()=>({fd:1}),write:(_,body)=>body.byteLength,close:noop},hilog:{warn:noop}})
  client.getBuffer=name=>{Dav.noteRequest();return name.endsWith('.p0')?reply(200,'','zip'):null}
  client.getText=()=>{Dav.noteRequest();return {ok:true,headers:{},bodyText:JSON.stringify({parts:1,size:3})}}
  client.getBufferRange=()=>{throw Error('unexpected range fallback')}
  for(const remaining of [0,1,2,4,5]){
    Dav.requestWindowStart=Date.now()
    Dav.requestCount=Dav.REQUEST_BUDGET-remaining
    const transfer=new WebDavResponse()
    assert.equal(await sync.downloadArchiveTo(client,'file.zip','local',transfer),remaining===5)
    assert.ok(Dav.requestCount<=Dav.REQUEST_BUDGET)
    assert.notEqual(transfer.status,404)
  }
})

test('a completed mirror scan leaves the next window for ZIP recovery unless the digest changes',async()=>{
  for(const [count,changed] of [[136,false],[137,false],[275,false],[137,true]]){
    const Dav=load('WebDavClient',{http},'WebDavClient'),client=new Dav('','','')
    const rows=[],item={id:3,doi:'10.1234/xx',title:'work'}
    const service={describeSingleItemArchive:body=>({attachmentSha256:body}),matchesItemMetadata:()=>true,
      importLibraryFile:()=>{rows.push({isPrimary:true});return {success:true}}}
    const {fs:cache}=fixture()
    const sync=load('CloudSyncService',{
      WebDavResponse,WebDavClient:Dav,HuaweiCloudClient:class{},LibraryTransferService:service,Sha256Compat,
      DBHelper:{queryAttachmentsByItemId:()=>rows,queryCloudSyncPdfPathByItem:()=>'',
        queryCollectionIdsByArticleId:()=>[],queryAllCollections:()=>[]},
      StorageService:{isExternalStorage:()=>false,getPrimaryCollectionRelativePath:()=> 'old/A',resolveAttachmentPath:()=> 'ok.pdf'},
      PreferencesUtil:{getCloudProvider:()=>'webdav',cloudTargetPrefix:()=> 'webdav|test|',getCloudRemoteDir:()=>'',
        isCloudSyncConfigured:()=>true},
      AppStorage:{get:()=>0,setOrCreate:noop},$r:()=>({}),I18nUtil:{getString:()=>''},
      fs:{...cache,stat:p=>p==='ok.pdf'?{size:450}:cache.stat(p),access:()=>false},
      hilog:{info:noop,warn:noop},setTimeout:cb=>cb()
    })
    let digest='a'.repeat(64),probes=0,scans=0,path=''
    Object.assign(sync,{clientFromConfig:()=>client,syncProviderTransport:noop,ensureDirectory:noop,
      identityKeyFor:()=> 'doi:10.1234/xx',itemZipName:()=> 'good.zip',
      readItemMetadata:()=>{Dav.noteRequest();return {ok:true,status:200,bodyText:digest}}})
    client.listCollection=p=>{
      Dav.noteRequest()
      if(!p)scans++
      const names=!p?['articles']:p==='articles'?Array.from({length:count},(_,i)=>i.toString(16).padStart(16,'0')):[]
      return {ok:true,entries:names.map(name=>({isCollection:true,name}))}
    }
    client.getText=()=>{Dav.noteRequest();return null}
    client.getBuffer=p=>{
      Dav.noteRequest()
      if(p!=='good.zip')return null
      probes++
      return reply(200,'"a"','zip')
    }
    for(let n=0;n<4&&!path;n++){
      if(changed&&n===1)digest='b'.repeat(64)
      Dav.requestCount=0
      Dav.requestWindowStart=Date.now()
      path=await sync.ensureItemPdfReady(item,{cacheDir:'cache'})
      assert.ok(Dav.requestCount<=Dav.REQUEST_BUDGET)
    }
    assert.equal(path,'ok.pdf')
    assert.equal(probes,1)
    assert.equal(scans,changed?2:1)
    assert.equal(sync.zipRetry.size,0)
  }
})

test('WebDAV opens a historical ZIP without repeating a metadata miss and resumes late aliases within budget',async()=>{
  for(const [slot,listed,partial,split] of [[27,false],[191,false],[191,true],[0,true],[1,true,true],[1,false,false,true]]){
    const Dav=load('WebDavClient',{http},'WebDavClient')
    const client=new Dav('','','')
    const service=load('LibraryTransferService',{DBHelper:{citationPeers:()=>[],itemSyncOrigin:()=>''}})
    const item={id:1,title:'é'.repeat(6),author:'abc',year:2023,link:'url'}
    const rows=[],meta=[],probes=[]
    const {fs:cache,files}=fixture()
    const sync=load('CloudSyncService',{
      WebDavResponse,WebDavClient:Dav,HuaweiCloudClient:class{},LibraryTransferService:service,Sha256Compat,
      DBHelper:{queryAttachmentsByItemId:()=>rows,queryCloudSyncPdfPathByItem:()=>'',
        queryCollectionIdsByArticleId:()=>[],queryAllCollections:()=>[]},
      StorageService:{isExternalStorage:()=>false,getPrimaryCollectionRelativePath:()=>'',resolveAttachmentPath:()=> 'ok.pdf',
        sha256File:p=>createHash('sha256').update(new Uint8Array(files.get(p))).digest('hex')},
      PreferencesUtil:{getCloudProvider:()=>'webdav',cloudTargetPrefix:()=> 'webdav|test|',getCloudRemoteDir:()=>'',
        isCloudSyncConfigured:()=>true},
      AppStorage:{get:()=>0,setOrCreate:noop},$r:()=>({}),I18nUtil:{getString:()=>''},
      fs:{...cache,stat:p=>p==='ok.pdf'?{size:450}:cache.stat(p),access:()=>false},
      hilog:{info:noop,warn:noop},setTimeout:cb=>cb()
    })
    Object.assign(sync,{clientFromConfig:()=>client,syncProviderTransport:noop,ensureDirectory:noop})
    const key=service.publicItemIdentity(item)
    const names=sync.zipLookupKeys(item,key)
    const hit=await sync.itemZipName(names[slot])
    const hint=partial?await sync.itemZipName(names[191]):hit
    service.importLibraryFile=()=>{
      if(probes.at(-1)!==hit)return {success:false,zipIdentityMismatch:true}
      if(split)assert.ok([...files.values()].some(data=>text(data)==='zip'.repeat(50)))
      rows.push({isPrimary:true});return {success:true}
    }
    let listings=0
    client.listCollection=()=>{
      Dav.noteRequest()
      listings++
      return {ok:true,entries:listed?[{name:hint.split('/').pop()}]:[]}
    }
    client.getText=name=>{
      Dav.noteRequest()
      if(!name.endsWith('.idx'))meta.push(name)
      return split&&name===hit+'.idx'?{ok:true,headers:{},bodyText:JSON.stringify({parts:50,size:150})}:null
    }
    client.getBuffer=name=>{
      Dav.noteRequest()
      if(split&&name.startsWith(hit+'.p'))return reply(200,'','zip')
      probes.push(name)
      return !split&&(name===hit||name===hint)?reply(200,'"old"','zip'):null
    }
    for(let n=0;n<6;n++){
      const path=await sync.ensureItemPdfReady(item,{cacheDir:'cache'})
      assert.equal(meta.length,split&&n>0?1:names.length)
      assert.equal(new Set(meta).size,meta.length)
      assert.ok(Dav.requestCount<=Dav.REQUEST_BUDGET)
      assert.equal(probes[0],await sync.itemZipName(key))
      if(path){
        assert.equal(path,'ok.pdf')
        assert.equal(probes.at(-1),hit)
        if(slot===0)assert.equal(listings,0)
        else if(listed){
          assert.equal(listings,1)
          assert.equal(probes.length,partial?3:2)
        }
        assert.equal(sync.zipDownloadCursor.size,0)
        break
      }
      assert.ok(slot===191||split)
      assert.equal(sync.lastPdfFetchThrottled,true)
      assert.equal(sync.zipDownloadCursor.size,1)
      Dav.requestWindowStart=0
      meta.length=0
      probes.length=0
    }
    assert.equal(rows.length,1)
  }
})

test('Huawei requires confirmation even when a ZIP write outlives both staging and pending DB writes',async()=>{
  class Huawei { pathFor(){return 'mounted.zip'} }
  const {sync,db,LibraryTransferService:transfer,uploadItemZips,downloadItemZips,PreferencesUtil:prefs}=fixture(Huawei)
  const client=new Huawei(),row={id:'11111111',isPrimary:true,fileSize:410,promotionDigest:''}
  let tag='',puts=0,waits=0,receipt=null,mode='dbFailure'
  prefs.getCloudProvider=()=>'huawei'
  Object.assign(db,{queryAllLiteratureItems:()=>[{id:1}],queryAttachmentsByItemId:()=>[row],
    queryZipReceipt:()=>receipt?.status==='synced'?receipt:null,
    upsertCloudSyncObject:(path,itemId,key,aid,src,remote,sha256,rev,status,etag)=>{
      if(mode==='dbFailure')throw Error('DB unavailable')
      receipt={itemId,sha256,etag,status}
    },
    markCloudSyncObjectPending:()=>{
      if(mode==='dbFailure')throw Error('DB unavailable')
      receipt.status='pending'
    }})
  Object.assign(sync,{identityKeyFor:()=> 'A',zipLookupKeys:()=>['A'],itemZipName:()=> 'a.zip',
    waitForFileSyncRound:()=>{
      waits++
      if(mode==='replaced')tag='"changed"'
      return mode==='dbFailure'||mode==='timeout'?'timeout':'completed'
    },
    readAllBytes:()=>bytes('file'),buildItemZip:()=> 'out.zip'})
  Object.assign(client,{head:()=>tag?reply(200,tag):null,getText:()=>null,
    getBuffer:()=>reply(200,tag,'file'),
    putBuffer:()=>{puts++;tag='"new"';return reply(201,tag)}})
  transfer.importLibraryFile=()=>({success:true,attachments:0,pdfAttachmentReferences:1})
  await assert.rejects(uploadItemZips({},client))
  assert.equal(receipt,null)
  // The attachment row is lost after PUT. Reading our local staging file
  // can restore it, but a successful GET is not an upload acknowledgement.
  mode='timeout'
  let present=false
  client.isMaterialized=()=>true
  db.queryLiteratureItemsWithoutPdf=()=>present?[]:[{id:1,title:'paper'}]
  db.queryAttachmentsByItemId=()=>present?[row]:[]
  transfer.importLibraryFile=()=>{
    const restored=present?0:1
    present=true
    return {success:true,attachments:restored,pdfAttachmentReferences:1}
  }
  assert.equal(await downloadItemZips({},client,1),1)
  assert.equal(receipt,null)
  for(mode of ['timeout','replaced']){
    await assert.rejects(uploadItemZips({},client))
    assert.equal(receipt.status,'pending')
  }
  mode='confirmed'
  await uploadItemZips({},client)
  assert.equal(receipt.status,'synced')
  assert.equal(receipt.etag,'"changed"')
  await uploadItemZips({},client)
  assert.equal(puts,1)
  assert.equal(waits,4)
})

for(const scenario of ['retry','remove-after-timeout','remove-after-failed','replace-on-rename','empty-on-rename','same-stat-rename',
  'remove-replaced','remove-sibling','meta-same-stat-rename','remove-race','remove-legacy','annotation','annotation-race',
  'remove-long','remove-busy','annotation-busy','annotation-db','unknown-peer','legacy-peer','different-owner','pdf-peer',
  'annotation-db-next','annotation-db-replaced','annotation-db-restart','annotation-busy-next',
  'annotation-db-deleted','annotation-db-deleted-changed','initial-db-deleted','annotation-pdf-race',
  'confirmed-history','confirmed-pinned-history']){
  test('Huawei mirror verifies actual client revisions and clears stale SQLite entries: '+scenario,async t=>{
    const src=readFileSync(path.join(__dirname,'../../entry/src/main/ets/model/DBHelper.ets'),'utf8')
    const names=['queryZipReceipt','isCloudSyncObjectCurrent','upsertCloudSyncObject','deleteCloudSyncObjectByRemotePath','queryCloudSyncObjectPaths','markCloudSyncObjectPending']
    const methods=names.map(name=>{const start=src.indexOf('  static async '+name+'(');return src.slice(start,src.indexOf('\n  }',start)+4)}).join('\n')
    const db=Function('CloudSyncObjectRecord',stripTypeScriptTypes('class DBHelper {\n'+methods+'\n}')+'\nreturn DBHelper')(class{})
    const sql=new DatabaseSync(':memory:')
    t.after(()=>sql.close())
    sql.exec("CREATE TABLE cloud_sync_objects(objectKey TEXT PRIMARY KEY,itemId,itemKey,attachmentId,localPath,remotePath,sha256,etag,revision,syncState,modifiedAt)")
    const data='g'.repeat(303),digest=await Sha256Compat.hashString(data)
    const row={id:'11111111',isPrimary:true,fileName:'main.pdf',fileSize:303,promotionDigest:'old'}
    let list=[{id:1,dateModified:9}],idx='[]',mode=scenario.endsWith('rename')?'completed':scenario==='remove-after-failed'?'failed':'timeout',writes=0,waits=0,n=0
    if(scenario==='remove-long')row.fileName='长'.repeat(81)+'.pdf'
    Object.assign(db,{store:sql,safeQuerySql:(q,a)=>({rows:sql.prepare(q).all(...a)}),safeExecuteSql:(q,a)=>sql.prepare(q).run(...a),safeGetString:(c,k)=>c.row[k],safeGetLong:(c,k)=>c.row[k],safeGoToNextRow:c=>!!(c.row=c.rows.shift()),safeClose:noop,
    queryAllCollections:()=>[],queryAllLiteratureItems:()=>list,queryAttachmentsByItemId:()=>[row],queryCollectionIdsByArticleId:()=>[],refreshBackupDigests:pins=>row.promotionDigest=pins.get(row)})
    const files=new Map()
    let annotation=1,exports=0,busy=scenario.includes('-busy'),history=''
    const fs={OpenMode:{},access:()=>true,stat:path=>{
     if(path==='/source')return {size:303}
     const d=files.get(path);if(!d)throw Error('ENOENT')
     return {size:d.value.byteLength,ino:d.n,mtime:d.n,isDirectory:()=>false}
    },open:p=>({fd:p}),close:noop,fsync:noop,write:(p,data)=>{files.set(p,{value:data,n:++n});writes++;return data.byteLength},
    rename:(p,q)=>{
      files.set(q,files.get(p));files.delete(p)
      if(scenario==='meta-same-stat-rename'){
        if(q.endsWith('metadata.json'))files.set(q,{value:bytes('tampered'),n:files.get(q).n})
      }else if(scenario.endsWith('rename')&&q.endsWith('.pdf'))files.set(q,{
        value:bytes(scenario==='empty-on-rename'?'':'x'.repeat(303)),n:scenario==='same-stat-rename'?files.get(q).n:++n})
    },
    unlink:p=>{
      if(busy&&p.includes('.citeora-held-')){busy=false;throw Error('EBUSY')}
      return files.delete(p)
    }}
    fs.moveFile=(p,q,mode)=>{
      for(const path of [p,q])assert.ok(Buffer.byteLength(path.split('/').pop())<=255)
      assert.equal(mode,1)
      if(files.has(q))throw Error('EEXIST')
      if(q.includes('.citeora-held-')&&((['remove-race','annotation-pdf-race'].includes(scenario)&&p.endsWith('.pdf'))||
          (scenario==='annotation-race'&&p.endsWith('metadata.json')))){
        files.get(p).value=bytes('x'.repeat(files.get(p).value.byteLength))
      }
      fs.rename(p,q)
    }
    const hilog={info:noop,warn:noop,error:noop}
    const StorageService={sha256File:p=>Sha256Compat.hashString(text(files.get(p).value)),isExternalStorageAvailable:()=>true,
      getPrimaryCollectionRelativePath:()=>'category',resolveAttachmentPath:()=>'/source'}
    const Huawei=load('HuaweiCloudClient',{fs,StorageService,WebDavResponse,hilog,util:{TextEncoder:class{encodeInto(v){return new TextEncoder().encode(v)}}}})
    const client=new Huawei('cloud');client.ensureParent=noop
    client.getText=p=>Object.assign(reply(200),{bodyText:text(files.get(client.pathFor(p)).value)})
    const sync=load('CloudSyncService',{DBHelper:db,Sha256Compat,WebDavClient,fs,
      LibraryTransferService:{buildSingleItemArchiveJson:(_id,_context,_aid,pins,digests)=>{
        if(scenario.startsWith('confirmed-'))pins.set(row,history)
        else if(row.promotionDigest!==digest)pins.set(row,digest)
        digests.set(row.id,digest)
        return scenario.startsWith('annotation')?JSON.stringify({exportedAt:++exports})+'\n'+JSON.stringify({annotation}):'metadata'
      }},StorageService,
      PreferencesUtil:{cloudTargetPrefix:()=>'huawei|',getCloudRemoteDir:()=>'',getCloudMirrorIndex:()=>idx,getCloudProvider:()=>'huawei',setCloudMirrorIndex:v=>idx=v,setCloudMirrorBuiltAt:noop},
      $r:key=>({id:key}),I18nUtil:{getString:()=>'',format:()=>''},hilog})
    Object.assign(sync,{ensureRemoteFolder:noop,ensureFolderPath:noop,clientFromConfig:()=>client,identityKeyFor:()=> 'A',waitForFileSyncRound:()=>{waits++;return mode},readAllBytes:()=>bytes(data)})
    const states=()=>sql.prepare('SELECT syncState FROM cloud_sync_objects').all().map(row=>row.syncState)
    if(scenario.startsWith('confirmed-')){
      const updates=[]
      const locked=scenario==='confirmed-pinned-history'
      row.promotionDigest=locked?digest:''
      const same=locked?digest:'303:'+digest
      db.refreshBackupDigests=pins=>updates.push(pins.get(row))
      history=[same,same,1].join('\n')
      mode='completed'
      assert.ok((await sync.rebuildCategoryMirror({},noop)).success)
      mode='timeout'
      history=[same,same,2].join('\n')
      assert.ok((await sync.rebuildCategoryMirror({},noop)).success)
      assert.equal(waits,1,'an unchanged verified pair requires only local confirmation')
      assert.equal(updates.length,2)
      assert.equal(updates[1],history)
      history=locked?[same,'e'.repeat(64),3].join('\n'):['302','303:'+digest,3].join('\n')
      assert.equal((await sync.rebuildCategoryMirror({},noop)).success,false)
      assert.equal(waits,2,'a genuine revision change still requires the daemon')
      assert.equal(updates.length,2)
      if(locked){
        const other='e'.repeat(64)
        assert.ok(sync.mirrorRevisionChanged(new Map([[row,[other,other,3].join('\n')]]),new Map()))
        assert.ok(sync.mirrorRevisionChanged(new Map([[row,digest]]),new Map()))
      }
      return
    }
    if(scenario==='initial-db-deleted'){
      const upsert=db.upsertCloudSyncObject
      db.upsertCloudSyncObject=()=>{throw Error('DB busy')}
      assert.equal((await sync.rebuildCategoryMirror({},noop)).success,false)
      assert.equal(sync.unrecordedMirrorWrites.size,2)
      assert.deepEqual(states(),[])
      db.upsertCloudSyncObject=upsert
      list=[]
      assert.ok((await sync.rebuildCategoryMirror({},noop)).success)
      assert.equal(sync.unrecordedMirrorWrites.size,0)
      assert.equal(files.size,0)
      return
    }
    const result=await sync.rebuildCategoryMirror({},noop)
    assert.equal(result.success,false)
    const expected=mode==='timeout'?'staged':'pending'
    assert.deepEqual(states(),[expected,expected])
    assert.equal(row.promotionDigest,'old')
    assert.equal(idx,'[]')
    assert.equal(files.size,2)
    if(scenario.endsWith('rename')){
      // Both a same-length daemon replacement and a placeholder must be rejected.
      assert.equal(waits,1)
      return
    }
    mode='completed'
    if(scenario.startsWith('remove'))list=[]
    if(scenario==='remove-legacy')sql.exec("UPDATE cloud_sync_objects SET sha256='' WHERE remotePath LIKE '%metadata.json'")
    if(scenario.startsWith('annotation'))annotation=2
    if(scenario==='annotation-pdf-race')list[0].dateModified++
    const upsert=db.upsertCloudSyncObject
    if(scenario.startsWith('annotation-db'))db.upsertCloudSyncObject=(...args)=>{
      if(args[0].endsWith('metadata.json'))throw Error('database busy')
      return upsert(...args)
    }
    if(scenario==='different-owner')sql.exec('UPDATE cloud_sync_objects SET itemId=2')
    if(scenario.endsWith('-peer')){
      if(scenario==='legacy-peer')sql.exec("UPDATE cloud_sync_objects SET sha256=''")
      else sql.exec('DELETE FROM cloud_sync_objects')
      const target=[...files.keys()].find(p=>p.endsWith(scenario==='pdf-peer'?'.pdf':'metadata.json'))
      files.get(target).value=bytes('x'.repeat(files.get(target).value.byteLength))
    }
    const sibling=[...files.keys()].find(p=>p.endsWith('.pdf'))+'.foreign'
    if(scenario==='remove-sibling'){
      files.set(sibling,{value:bytes('untracked'),n:++n})
      client.delete=()=>{files.clear();return reply(204)}
    }else if(scenario==='remove-replaced'){
      for(const [p,f] of files)files.set(p,{value:bytes('x'.repeat(f.value.byteLength)),n:f.n})
    }
    const next=await sync.rebuildCategoryMirror({},noop)
    if(scenario==='annotation-pdf-race'){
      assert.equal(next.success,false)
      assert.equal(writes,3,'the descriptor must not follow a rejected PDF publication')
      const meta=files.get([...files.keys()].find(p=>p.endsWith('metadata.json')))
      assert.equal(JSON.parse(text(meta.value).split('\n')[1]).annotation,1)
      assert.deepEqual(states(),['staged','staged'])
      assert.equal(row.promotionDigest,'old')
      return
    }
    if(scenario.endsWith('-peer')||scenario==='different-owner'){
      assert.equal(next.success,false)
      assert.equal(writes,2,'a foreign occupant blocks both writes')
      assert.equal(files.size,2)
      assert.equal(row.promotionDigest,'old')
      if(scenario.endsWith('-peer'))assert.ok([...files.values()].some(f=>text(f.value).startsWith('x')))
      return
    }
    if(scenario==='remove-busy'){
      assert.equal(next.success,false)
      assert.equal(files.size,1)
      assert.deepEqual(states(),['staged'])
      assert.ok([...files.keys()][0].endsWith('.pdf'))
      assert.ok((await sync.rebuildCategoryMirror({},noop)).success)
      assert.equal(files.size,0)
      assert.deepEqual(states(),[])
      return
    }
    if(scenario.startsWith('annotation-db-deleted')){
      assert.equal(next.success,false)
      assert.equal(sync.unrecordedMirrorWrites.size,1)
      db.upsertCloudSyncObject=upsert
      list=[]
      const changed=scenario.endsWith('-changed')
      const meta=files.get([...files.keys()].find(p=>p.endsWith('metadata.json')))
      if(changed)meta.value=bytes('x'.repeat(meta.value.byteLength))
      assert.equal((await sync.rebuildCategoryMirror({},noop)).success,!changed)
      assert.equal(files.size,changed?1:0)
      assert.equal(sync.unrecordedMirrorWrites.size,changed?1:0)
      assert.equal(states().length,changed?1:0)
      if(changed)assert.match(text([...files.values()][0].value),/^x+$/)
      return
    }
    if(scenario.startsWith('annotation-db-')||scenario==='annotation-busy-next'){
      assert.equal(next.success,false)
      assert.equal(sync.unrecordedMirrorWrites.size,1)
      db.upsertCloudSyncObject=upsert
      const meta=files.get([...files.keys()].find(p=>p.endsWith('metadata.json')))
      if(scenario==='annotation-db-replaced')meta.value=bytes('x'.repeat(meta.value.byteLength))
      if(scenario==='annotation-db-restart')sync.unrecordedMirrorWrites.clear()
      else annotation=3
      const retry=await sync.rebuildCategoryMirror({},noop)
      if(scenario==='annotation-db-replaced'){
        assert.equal(retry.success,false)
        assert.equal(writes,3)
        assert.match(text(meta.value),/^x+$/)
      }else{
        assert.ok(retry.success,retry.message)
        assert.equal(writes,scenario.endsWith('-next')?4:3)
        assert.equal(files.size,2)
        assert.equal(sync.unrecordedMirrorWrites.size,0)
        assert.deepEqual(states(),['synced','synced'])
        assert.equal(JSON.parse(text(files.get([...files.keys()].find(p=>p.endsWith('metadata.json'))).value).split('\n')[1]).annotation,annotation)
      }
      return
    }
    if(scenario==='annotation-db'||scenario==='annotation-busy'){
      assert.equal(next.success,false)
      db.upsertCloudSyncObject=upsert
      assert.ok((await sync.rebuildCategoryMirror({},noop)).success)
      assert.equal(writes,3,'recover matching content without another PUT')
      assert.equal(files.size,2)
      assert.deepEqual(states(),['synced','synced'])
      assert.equal(row.promotionDigest,digest)
      annotation=3
      assert.ok((await sync.rebuildCategoryMirror({},noop)).success)
      assert.equal(writes,4)
      return
    }
    if(scenario==='remove-race'||scenario==='annotation-race'){
      const suffix=scenario==='remove-race'?'.pdf':'metadata.json'
      assert.equal(next.success,false)
      assert.match(text(files.get([...files.keys()].find(p=>p.endsWith(suffix))).value),/^x+$/)
      assert.equal(row.promotionDigest,'old')
      return
    }
    if(scenario==='remove-legacy'){
      assert.ok(next.success,next.message)
      assert.deepEqual(states(),[])
      assert.equal(files.size,1)
      assert.match([...files.keys()][0],/metadata.json$/)
      assert.equal(idx,'[]')
      assert.ok((await sync.rebuildCategoryMirror({},noop)).success)
      return
    }
    if(scenario==='annotation'){
      assert.ok(next.success,next.message)
      assert.equal(writes,3)
      assert.match(text(files.get([...files.keys()].find(p=>p.endsWith('metadata.json'))).value),/"annotation":2/)
      assert.ok((await sync.rebuildCategoryMirror({},noop)).success)
      assert.equal(writes,3,'changing the export timestamp alone must not trigger a write')
      return
    }
    if(scenario==='remove-replaced'){
      assert.equal(next.success,false)
      assert.equal(files.size,2)
      assert.deepEqual(states(),['staged','staged'])
      return
    }
    assert.ok(next.success,next.message)
    assert.equal(writes,2)
    if(scenario==='remove-sibling')assert.deepEqual([...files.keys()],[sibling])
    else assert.equal(files.size,list.length*2)
    assert.deepEqual(states(),list.length?['synced','synced']:[])
    assert.equal(row.promotionDigest,list.length?digest:'old')
  })
}

test('275 and 300-part library migrations resume both scans under the WebDAV request cap',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    for(const [count,long] of [[275,false],[300,false],[300,true]]){
      const {client,state,run,files,sync}=splitLibraryFixture()
      state.index.bodyText=JSON.stringify({parts:count,size:count*3})
      if(long)client.server='https://cloud.example.org/webdav/remote.php/dav/files/research/'
      const tag=count===275?'':long?'"'+'x'.repeat(64)+'"':'"p"'
      let reads=0
      const request=client.requestWithExtraHeader
      client.requestWithExtraHeader=(...args)=>{
        if(args[0]==='HEAD'){
          assert.ok(args[5].If.includes('Not ['+tag+']'))
          return reply(412)
        }
        return request(...args)
      }
      client.getBuffer=p=>{
        WebDavClient.noteRequest()
        if(!p.includes('.p'))return null
        reads++
        return reply(200,tag,'old')
      }
      for(const k of ['head','getText','requestWithExtraHeader','listCollection']){
        const prev=client[k]
        client[k]=(...args)=>{WebDavClient.noteRequest();return prev(...args)}
      }
      for(let i=0;i<12;i++){
        WebDavClient.requestWindowStart=Date.now()
        WebDavClient.requestCount=0
        const before=reads
        const result=await run()
        assert.ok(WebDavClient.requestCount<=WebDavClient.REQUEST_BUDGET)
        assert.ok(reads>before)
        if(result.success)break
        assert.ok(result.deferred,result.message)
        assert.equal(state.writes.length,0)
        assert.equal(state.completed,undefined)
        const pending=[...sync.pendingMigrations.values()][0]
        if(count===275&&pending?.legacyVerifiedParts===count*2-1){
          const used=WebDavClient.requestCount
          for(let n=0;n<3;n++){
            assert.equal((await run()).deferred,true)
            assert.equal(WebDavClient.requestCount,used,'immediate retries must not burn the window')
            assert.equal([...sync.pendingMigrations.values()][0],pending)
          }
        }
        WebDavClient.requestCount=WebDavClient.REQUEST_BUDGET
        assert.ok((await run()).deferred)
        assert.equal(WebDavClient.requestCount,WebDavClient.REQUEST_BUDGET)
      }
      assert.ok(reads>count*4&&reads<=count*5)
      assert.deepEqual(state.imports,['old'.repeat(count)])
      assert.equal(state.writes.length,1)
      assert.equal(state.writes[0].headers['If-None-Match'],'*')
      if(long)assert.ok(state.writes[0].headers.If.length<=8192)
      else if(count===300)assert.match(state.writes[0].headers.If,/\.p170> \(\["p"\]\)/)
      assert.equal(sync.splitDownloads.size,0)
      assert.equal(sync.pendingMigrations.size,0)
      assert.ok(![...files.keys()].some(path=>path.endsWith('.part')))
    }
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

test('large WebDAV item ZIPs never import a corrupt resume or publish a changed legacy package',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    for(const scenario of ['canonical','alias','index','cache','early-part','late-part','canonical-arrives','tagless']){
      const {sync,db,client,files,LibraryTransferService:transfer,uploadItemZips}=fixture()
      const count=scenario==='alias'?275:300
      const hit=['alias','canonical-arrives'].includes(scenario)?'old.zip':'a.zip'
      const puts=[]
      let imports=0,reads=0,changed=false,transient=false
      Object.assign(db,{queryAllLiteratureItems:()=>[{id:1},{id:2}],queryAttachmentsByItemId:()=>[{id:'main'}],
        queryZipReceipt:()=>null,upsertCloudSyncObject:noop})
      Object.assign(sync,{identityKeyFor:item=>item.id===1?'a':'other',zipLookupKeys:item=>item.id===1?['a','old']:['other'],
        itemZipName:k=>k+'.zip',readAllBytes:()=>bytes('file'),buildItemZip:()=> 'out.zip'})
      const hasCanonical=name=>scenario==='canonical-arrives'&&reads>=140&&name==='a.zip'
      Object.assign(client,{head:name=>{
          WebDavClient.noteRequest()
          if(!transient&&scenario==='alias'&&name==='a.zip.idx'&&imports){
            transient=true
            return reply(503)
          }
          return hasCanonical(name)?reply(200,'"done"'):null
        },
        listCollection:()=>{WebDavClient.noteRequest();return {ok:true,entries:[]}},
        getBuffer:name=>{
          WebDavClient.noteRequest()
          if(hasCanonical(name))return reply(200,'"done"','zip'.repeat(count))
          if(!name.startsWith(hit+'.p'))return null
          reads++
          return reply(200,scenario==='tagless'?'':'"part"',changed&&name.endsWith('.p0')?'bad':'zip')
        },
        getText:name=>{
          WebDavClient.noteRequest()
          return name===hit+'.idx'?{ok:true,headers:{etag:changed&&scenario==='index'?'"new"':'"old"'},
            bodyText:JSON.stringify({parts:count,size:3*count})}:null
        },
        requestWithExtraHeader:(method,path,type,data,timeout,headers)=>{
          WebDavClient.noteRequest()
          assert.equal(method,'HEAD')
          assert.ok(headers.If.includes('Not ["part"]'))
          return reply(412)
        },
        putBufferIfMatch:(name,body,tag,conditions)=>{
          WebDavClient.noteRequest()
          if(name==='a.zip')assert.ok(conditions.includes(hit+'.p'))
          puts.push([name,tag])
          return reply(201,'"current"')
        }})
      transfer.importLibraryFile=path=>{
        imports++
        assert.equal(text(files.get(path)),'zip'.repeat(count))
        return {success:true,attachments:1,pdfAttachmentReferences:1}
      }
      for(let i=0;i<12;i++){
        WebDavClient.requestWindowStart=Date.now()
        WebDavClient.requestCount=0
        if(i===1&&scenario==='cache'){
          const partial=[...sync.splitDownloads.values()][0]
          const bytesInFile=new Uint8Array(files.get(partial.path))
          bytesInFile[0]^=1
        }
        changed=i>=1&&['index','early-part'].includes(scenario)||
          scenario==='late-part'&&reads>count*3
        try{await uploadItemZips({cacheDir:'cache'},client)}catch(e){
          assert.match(e.message,/cloud_zip_upload_pending/)
          if(scenario==='tagless'&&!sync.splitDownloads.size&&!sync.pendingZipMerges.size)assert.match(e.message,/旧分片/)
        }
        assert.ok(WebDavClient.requestCount<=WebDavClient.REQUEST_BUDGET)
        if(!i){
          assert.deepEqual(puts,[['other.zip','']])
          assert.ok(reads>0,'large split download must make progress in the first window')
        }
        if(!sync.splitDownloads.size&&!sync.pendingZipMerges.size)break
      }
      const success=['canonical','alias'].includes(scenario)
      if(scenario==='alias')assert.ok(transient,'exercise a transient HEAD on the replacement index')
      assert.equal(imports,success||['late-part','canonical-arrives','tagless'].includes(scenario)?1:0,scenario)
      assert.deepEqual(puts.filter(([name])=>name==='a.zip'),success?[['a.zip','']]:[],scenario)
      if(success)assert.ok(reads>count*4&&reads<=count*5)
      assert.equal(sync.splitDownloads.size,0)
      assert.ok(![...files.keys()].some(path=>path.endsWith('.part')))
      assert.equal(sync.pendingZipMerges.size,0)
    }
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

test('WebDAV mirror only deletes with an exact strong revision',async()=>{
  const {client,state}=fixture()
  await assert.rejects(client.deleteFileIfMatch('path','W/"A"'))
  assert.equal(state.writes.length,0)
  await client.deleteFileIfMatch('path','"A"')
  assert.equal(state.writes[0].method,'DELETE')
  assert.deepEqual(state.writes[0].headers,{'If-Match':'"A"'})
})

test('cross-window migration rechecks reverse parts, tolerates index throttling and honors the request budget',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    for(const mode of ['strong','changed','untagged','changed-after-p39','lost-get-tag','lost-list-tag']){
      const count=300
      const {client,state,run,sync}=splitLibraryFixture()
      state.index.bodyText=JSON.stringify({parts:count,size:count*3})
      let reads=0,changed=false,throttle=false,lists=0
      const target=mode==='changed-after-p39'||mode.startsWith('lost-')?39:299
      const tag=i=>mode==='untagged'?'':changed&&i===target?'"q"':'"p"'
      client.getBuffer=p=>{
        WebDavClient.noteRequest()
        if(!p.includes('.p'))return null
        reads++
        const i=Number(p.split('.p').pop())
        if(target===39&&reads>1160&&i===38)changed=true
        const missing=mode==='lost-get-tag'&&i===target&&reads>1160&&!changed
        return reply(200,missing?'':tag(i),changed&&i===target?'new':'old')
      }
      client.listCollection=dir=>{
        WebDavClient.noteRequest()
        lists++
        assert.equal(dir,'.citeora-sync')
        return {ok:true,entries:Array.from({length:count},(_,i)=>({name:'library.citeora.p'+i,
          etag:mode==='lost-list-tag'&&i===target?'':tag(i)}))}
      }
      for(const k of ['head','getText','requestWithExtraHeader']){
        const prev=client[k]
        client[k]=(...args)=>{
          WebDavClient.noteRequest()
          if(throttle&&k==='getText'&&args[0].endsWith('.idx'))return reply(503)
          return prev(...args)
        }
      }
      for(let i=0;i<14;i++){
        WebDavClient.requestWindowStart=Date.now()
        WebDavClient.requestCount=0
        if(reads>=1160&&['changed','untagged'].includes(mode))changed=true
        throttle=i===1||i===7
        const before=reads
        const result=await run()
        assert.ok(WebDavClient.requestCount<=WebDavClient.REQUEST_BUDGET)
        if(throttle){
          assert.equal(reads,before)
          assert.equal(i===1?sync.splitDownloads.size:sync.pendingMigrations.size,1)
          continue
        }
        if(!result.deferred)break
      }
      assert.equal(state.writes.length,mode==='strong'?1:0,mode)
      assert.equal(state.imports.length,1)
      if(mode==='strong')assert.equal(reads,count*4)
      else assert.ok(changed)
      assert.equal(lists,mode==='untagged'?0:1)
    }
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

test('p170 changing after reverse verification cannot publish under a missing PROPFIND result',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    for(const mode of ['no-tags','ignores-If','honors-If']){
      const count=300
      const {client,state,run}=splitLibraryFixture()
      state.index.bodyText=JSON.stringify({parts:count,size:count*3})
      let reads=0,probes=0,rejected=0,changed=false,result
      client.getBuffer=p=>{
        WebDavClient.noteRequest()
        if(!p.includes('.p'))return null
        reads++
        const different=changed&&p.endsWith('.p170')
        return reply(200,mode==='no-tags'?'':different?'"q"':'"p"',different?'new':'old')
      }
      const request=client.requestWithExtraHeader
      client.requestWithExtraHeader=(...args)=>{
        if(args[0]==='HEAD'){
          probes++
          assert.match(args[5].If,/Not \["p"\]/)
          return reply(mode==='ignores-If'?200:412)
        }
        if(changed&&args[5].If?.includes('.p170> (["p"])')){
          rejected++
          return reply(412)
        }
        return request(...args)
      }
      for(const k of ['head','getText','listCollection','requestWithExtraHeader']){
        const prev=client[k]
        client[k]=(...args)=>{WebDavClient.noteRequest();return prev(...args)}
      }
      for(let i=0;i<12;i++){
        WebDavClient.requestWindowStart=Date.now()
        WebDavClient.requestCount=0
        if(reads>=1160)changed=true
        result=await run()
        assert.ok(WebDavClient.requestCount<=WebDavClient.REQUEST_BUDGET)
        if(!result.deferred)break
      }
      assert.ok(changed)
      assert.equal(result.success,false)
      assert.equal(result.deferred,false)
      assert.match(result.message,mode==='honors-If'?/已变化/:/旧分片/)
      assert.equal(probes,mode==='no-tags'?0:1)
      assert.equal(rejected,mode==='honors-If'?1:0)
      assert.deepEqual(state.imports,['old'.repeat(count)])
      assert.equal(state.writes.length,0)
      assert.equal(state.completed,undefined)
    }
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

test('a split cache outlives failed Range probes and retires when the new canonical archive arrives',async()=>{
  const {client,state,sync,files}=splitLibraryFixture()
  const name='attachments/a.zip'
  state.index.bodyText=JSON.stringify({parts:300,size:900})
  let phase=0,probes=0
  client.getBuffer=p=>p.includes('.p')?reply(200,'"p"','old'):phase?reply(409,''):null
  client.getBufferRange=(p,start,end)=>{
    probes++
    if(phase===1)return reply(503)
    const out=reply(206,'"v"','zip'.slice(start,end+1))
    out.headers['content-range']='bytes '+start+'-'+end+'/3'
    return out
  }
  for(phase=0;phase<3;phase++){
    const transfer=new WebDavResponse()
    assert.equal(await sync.downloadArchiveTo(client,name,'cache/target.zip',transfer),phase===2)
    assert.equal(sync.splitDownloads.size,phase===2?0:1)
  }
  assert.equal(probes,3)
  assert.equal(text(files.get('cache/target.zip')),'zip')
  assert.deepEqual([...files.keys()],['cache/target.zip'])
})

test('a transient index response does not erase the first 138-part ZIP sweep',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    const {client,state,sync}=splitLibraryFixture()
    state.index.bodyText=JSON.stringify({parts:138,size:414})
    let phase=0,reads=0
    client.getBuffer=()=>{WebDavClient.noteRequest();reads++;return phase===2?reply(503):reply(200,'"p"','old')}
    client.getText=()=>{
      WebDavClient.noteRequest()
      return phase===1||phase===3&&WebDavClient.requestCount===280?reply(503):state.index
    }
    for(phase=0;phase<5;phase++){
      WebDavClient.requestWindowStart=Date.now()
      WebDavClient.requestCount=140
      const transfer=new WebDavResponse()
      const read=sync.getLarge(client,'a.zip','cache/in.zip',transfer,true,'key')
      if(phase===3)await assert.rejects(read,/HTTP 503/)
      else assert.equal(await read,phase===4)
      if(phase===1||phase===2)assert.equal(transfer.status,503)
      assert.equal(sync.pendingZipReads.size,phase===4?0:1)
      assert.ok(WebDavClient.requestCount<=WebDavClient.REQUEST_BUDGET)
    }
    assert.equal(reads,415)
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

test('Huawei ZIP checks the bytes actually displaced by a guarded publication',async()=>{
  for(const mode of ['ordinary','same-stat','delivery-during-rollback']){
    const objects=new Map()
    const target='cloud/Citeora/a.zip'
    const read=p=>{const o=objects.get(p);if(!o)throw Error('ENOENT');return o}
    let n=0,race=false
    const fs={OpenMode:{},open:p=>({fd:p}),close:noop,fsync:noop,unlink:p=>objects.delete(p),
      stat:p=>({size:read(p).data.byteLength,ino:read(p).n,mtime:read(p).n,isDirectory:()=>false}),
      write:(p,data)=>{objects.set(p,{data,n:++n});return data.byteLength},
      moveFile:(p,q,flag)=>{
        assert.equal(flag,1)
        if(objects.has(q))throw Error('EEXIST')
        if(p===target&&mode!=='ordinary'){read(p).data=bytes('peer');race=true}
        objects.set(q,read(p))
        objects.delete(p)
        if(p===target&&mode==='delivery-during-rollback')objects.set(target,{data:bytes('next'),n:++n})
      }}
    const StorageService={sha256File:p=>Sha256Compat.hashString(text(read(p).data))}
    const Huawei=load('HuaweiCloudClient',{fs,StorageService,WebDavResponse,hilog:{warn:noop}})
    const client=new Huawei('cloud')
    client.ensureParent=noop
    client.getText=()=>null
    client.pathFor=()=>'mounted.zip'
    const {state,sync,db,uploadItemZips,PreferencesUtil:prefs}=fixture(Huawei)
    Object.defineProperty(state,'mountedZip',{get:()=>text(read(target).data)})
    prefs.getCloudProvider=()=>'huawei'
    const row={id:'1',fileName:'x.pdf',fileSize:410,isPrimary:true}
    let receipt=null,waits=0
    Object.assign(db,{queryAllLiteratureItems:()=>[{id:1}],queryAttachmentsByItemId:()=>[row],
      queryZipReceipt:()=>receipt,upsertCloudSyncObject:(path,itemId,key,aid,src,remote,sha256,rev,status,etag)=>
        receipt={itemId,sha256,etag,status}})
    Object.assign(sync,{identityKeyFor:()=> 'A',zipLookupKeys:()=>['A'],itemZipName:()=> 'a.zip',
      waitForFileSyncRound:()=>{waits++;return 'completed'},buildItemZip:()=> 'out.zip',
      readAllBytes:()=>bytes(row.fileName==='x.pdf'?'file':'edit')})
    await uploadItemZips({},client)
    const before=receipt
    assert.equal(text(read(target).data),'file')
    row.fileName='y.pdf'
    if(mode==='ordinary'){
      await uploadItemZips({},client)
      assert.equal(text(read(target).data),'edit')
      assert.equal(objects.size,1)
      assert.equal(waits,2)
    }else{
      await assert.rejects(uploadItemZips({},client),/412/)
      assert.ok(race)
      assert.equal(receipt,before)
      assert.equal(waits,1)
      assert.equal(text(read(target).data),mode==='same-stat'?'peer':'next')
      assert.ok([...objects.values()].some(o=>text(o.data)==='peer'))
      assert.ok(![...objects.keys()].some(p=>p.endsWith('.citeora-tmp')))
    }
  }
})

test('direct and ranged ZIP replacements keep the split cache on a short write or failed close',async()=>{
  for(const ranged of [false,true])for(const fault of ['shortWrite','failClose']){
    const {client,state,sync,files}=splitLibraryFixture()
    const name='attachments/a.zip'
    state.index.bodyText=JSON.stringify({parts:300,size:900})
    client.getBuffer=p=>p.includes('.p')?reply(200,'"p"','old'):null
    assert.equal(await sync.downloadArchiveTo(client,name,'cache/target.zip',new WebDavResponse()),false)
    const partial=[...sync.splitDownloads.values()][0]
    assert.equal(partial.digests.length,140)
    client.getBuffer=()=>ranged?reply(409,''):reply(200,'"v"','zip')
    client.getBufferRange=(p,start,end)=>{
      const out=reply(206,'"v"','zip'.slice(start,end+1))
      out.headers['content-range']='bytes '+start+'-'+end+'/3'
      return out
    }
    state[fault]=true
    const response=new WebDavResponse()
    await assert.rejects(sync.downloadArchiveTo(client,name,'cache/target.zip',response),/Incomplete|close/)
    assert.equal(response.headers.etag,undefined)
    assert.equal(sync.splitDownloads.size,1)
    assert.ok(files.has(partial.path))
    state[fault]=false
    assert.ok(await sync.downloadArchiveTo(client,name,'cache/target.zip',new WebDavResponse()))
    assert.equal(sync.splitDownloads.size,0)
    assert.equal(text(files.get('cache/target.zip')),'zip')
  }
})

test('WebDAV mirror conditions protect creations and replacements including metadata',async()=>{
  const Dav=load('WebDavClient',{http,util:{TextEncoder:class{encodeInto(v){return new TextEncoder().encode(v)}}}})
  const client=new Dav('','',''),requests=[]
  const remote=new Map()
  client.head=path=>remote.has(path)?reply(200,remote.get(path).tag):null
  client.getText=path=>Object.assign(reply(200,remote.get(path).tag),{bodyText:remote.get(path).text})
  client.requestWithExtraHeader=(method,path,_kind,body,_timeout,headers)=>{
    assert.equal(method,'PUT')
    requests.push({path,headers})
    if(race){
      race=false
      remote.set(path,{tag:'"peer"',text:'peer'})
    }
    const previous=remote.get(path)
    if(previous?headers['If-Match']!==previous.tag:headers['If-None-Match']!=='*')return reply(412)
    const tag='"'+requests.length+'"'
    remote.set(path,{text:text(body),tag})
    return reply(201,tag)
  }
  const receipts=new Map(),row={id:'11111111',isPrimary:true,fileName:'main.pdf',fileSize:303}
  const data='x'.repeat(303),digest=await Sha256Compat.hashString(data)
  let annotation=1,race=false
  const db={queryAllCollections:()=>[],queryAllLiteratureItems:()=>[{id:1,dateModified:9}],queryAttachmentsByItemId:()=>[row],
    queryCollectionIdsByArticleId:()=>[],queryCloudSyncObjectPaths:()=>[],queryZipReceipt:k=>receipts.get(k)??null,
    isCloudSyncObjectCurrent:(k,sha256)=>receipts.get(k)?.sha256===sha256,
    upsertCloudSyncObject:(k,itemId,key,aid,src,remotePath,sha256,rev,state,etag)=>receipts.set(k,{itemId,sha256,etag})}
  const sync=load('CloudSyncService',{DBHelper:db,Sha256Compat,WebDavClient:Dav,
    fs:{access:()=>true,stat:()=>({size:303})},
    LibraryTransferService:{buildSingleItemArchiveJson:(_id,_context,_aid,_pins,digests)=>{
      digests.set(row.id,digest)
      return JSON.stringify({annotation})
    }},
    StorageService:{isExternalStorageAvailable:()=>true,getPrimaryCollectionRelativePath:()=>'category',resolveAttachmentPath:()=>'/source'},
    PreferencesUtil:{cloudTargetPrefix:()=>'',getCloudRemoteDir:()=>'',getCloudMirrorIndex:()=>'[]',
      getCloudProvider:()=>'webdav',setCloudMirrorIndex:noop,setCloudMirrorBuiltAt:noop},
    $r:key=>({id:key}),I18nUtil:{getString:()=>'',format:()=>''},hilog:{error:noop,info:noop,warn:noop}})
  Object.assign(sync,{ensureRemoteFolder:noop,ensureFolderPath:noop,clientFromConfig:()=>client,
    identityKeyFor:()=> 'A',readAllBytes:()=>bytes(data)})
  const run=()=>sync.rebuildCategoryMirror({},noop)
  assert.ok((await run()).success)
  const pdfGuard='<'+client.buildUrl(requests[0].path)+'> (["1"])'
  assert.deepEqual(requests.map(r=>r.headers),[{'If-None-Match':'*'},{'If-None-Match':'*',If:pdfGuard}])
  annotation=2
  race=true
  assert.equal((await run()).success,false)
  assert.equal(requests.length,3)
  assert.deepEqual(requests[2].headers,{'If-Match':'"2"',If:pdfGuard})
  assert.equal(remote.get(requests[1].path).text,'peer')
  assert.equal((await run()).success,false)
  assert.equal(requests.length,3)
  remote.set(requests[1].path,{tag:'W/"2"',text:'same weak tag'})
  assert.equal((await run()).success,false)
  assert.equal(requests.length,3,'a weak ETag must not authorize an update')
  const pdf=requests[0].path,meta=requests[1].path
  remote.set(meta,{tag:'"2"',text:JSON.stringify({annotation:1})})
  remote.delete(pdf)
  assert.ok((await run()).success)
  assert.equal(remote.get(pdf).text,data)
  assert.deepEqual(requests[3].headers,{'If-None-Match':'*',If:'<'+client.buildUrl(meta)+'> (["2"])'})
  assert.equal(remote.get(meta).text,JSON.stringify({annotation:2}))
  annotation=3
  remote.set(pdf,{tag:'"foreign"',text:'other'})
  client.getBuffer=p=>reply(200,remote.get(p).tag,remote.get(p).text)
  assert.equal((await run()).success,false)
  assert.equal(remote.get(meta).text,JSON.stringify({annotation:2}))
  assert.equal(remote.get(pdf).text,'other')
})

test('Huawei short writes leave no unique temporary siblings even when every retry fails',async()=>{
  const files=new Map()
  let short=true
  const fs={OpenMode:{},open:p=>({fd:p}),close:noop,fsync:noop,stat:p=>{
    if(!files.has(p))throw Error('ENOENT')
    return {size:files.get(p).length,mtime:3}
  },unlink:p=>files.delete(p),write:(fd,buf)=>{
    files.set(fd,short?'partial':text(buf))
    return files.get(fd).length
  },moveFile:(p,q,mode)=>{assert.equal(mode,1);files.set(q,files.get(p));files.delete(p)}}
  const Huawei=load('HuaweiCloudClient',{fs,WebDavResponse,hilog:{warn:noop}})
  Huawei.sleep=noop
  const client=new Huawei('mount')
  client.ensureParent=noop
  const write=()=>client.putBuffer('Library/paper.pdf',bytes('data'.repeat(100)),'','')
  for(let i=0;i<3;i++){
    assert.equal((await write()).status,500)
    assert.equal(files.size,0)
  }
  short=false
  assert.ok((await write()).ok)
  assert.deepEqual([...files.keys()],['mount/Library/paper.pdf'])
})

test('split publication handles sparse validators and a reverse sweep losing every GET tag',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    for(const count of [175,300]){
      const {client,state,run,sync}=splitLibraryFixture()
      state.index.bodyText=JSON.stringify({parts:count,size:count*3})
      let reads=0,changed=false,observed=false,result
      client.getBuffer=p=>{
        WebDavClient.noteRequest()
        if(!p.includes('.p'))return null
        reads++
        const i=Number(p.split('.p').pop())
        if(count===175&&reads>count*3&&i===38)changed=true
        if(changed&&i===39)observed=true
        const hasTag=count===300?i>=270:reads<=count*3
        return reply(200,hasTag?'"p"':'',changed&&i===39?'new':'old')
      }
      client.listCollection=()=>({ok:true,entries:Array.from({length:count},(_,i)=>({
        name:'library.citeora.p'+i,etag:changed&&i===39?'"new"':'"p"'
      }))})
      for(const k of ['head','getText','listCollection','requestWithExtraHeader']){
        const prev=client[k]
        client[k]=(...args)=>{WebDavClient.noteRequest();return prev(...args)}
      }
      for(let i=0;i<14;i++){
        WebDavClient.requestWindowStart=Date.now()
        WebDavClient.requestCount=0
        result=await run()
        assert.ok(WebDavClient.requestCount<=WebDavClient.REQUEST_BUDGET)
        if(!result.deferred)break
      }
      assert.equal(state.imports.length,1)
      assert.equal(result.success,count===300)
      assert.equal(state.writes.length,count===300?1:0)
      assert.equal(sync.pendingMigrations.size,0)
      if(count===175){
        assert.ok(changed&&observed)
        assert.match(result.message,/part changed/)
      }
    }
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

const safeMirrorSegment=load('LibraryTransferService',{}).safeSegment
function webDavMirrorFixture(count,categoryPath=()=>'category',confirmations=null,size=303,mixed=false,sharedPdf=false,describe=null){
  const Dav=load('WebDavClient',{http,util:{TextEncoder:class{encodeInto(v){return new TextEncoder().encode(v)}}}})
  const client=new Dav('','',''),remote=new Map(),receipts=new Map()
  const items=Array.from({length:count},(_,i)=>({id:i+1,dateModified:9}))
  const payload=id=>String(sharedPdf?1:id).padStart(size,'x')
  let edits=0,serial=0
  const db={queryAllCollections:()=>[],queryAllLiteratureItems:()=>items,
    validItemOrigin:value=>/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(value),
    itemBySyncOrigin:(origin,ignoreCase=false)=>{
      const matches=items.filter(row=>ignoreCase?row.origin?.toLowerCase()===origin.toLowerCase():row.origin===origin)
      return matches.length>1?(ignoreCase?-1:0):matches[0]?.id??0
    },
    queryAttachmentsByItemId:id=>[{id:String(id),fileName:id+'.pdf',fileSize:size,isPrimary:true}],
    queryCollectionIdsByArticleId:()=>[],queryCloudSyncObjectPaths:()=>[...receipts.keys()],
    queryZipReceipt:k=>receipts.get(k)??null,isCloudSyncObjectCurrent:(k,sha256)=>receipts.get(k)?.sha256===sha256,
    upsertCloudSyncObject:(k,itemId,key,aid,src,remotePath,sha256,rev,state,etag)=>
      receipts.set(k,{itemId,itemKey:key,attachmentId:aid,sha256,etag})}
  client.head=path=>{Dav.noteRequest();return remote.has(path)?reply(200,remote.get(path).tag):null}
  client.getBuffer=p=>{Dav.noteRequest();return remote.has(p)?reply(200,remote.get(p).tag,remote.get(p).body):null}
  client.getText=p=>{Dav.noteRequest();return remote.has(p)?Object.assign(reply(200,remote.get(p).tag),{bodyText:remote.get(p).body}):null}
  client.listCollection=path=>{
    Dav.noteRequest()
    const members=new Map()
    for(const [key,file] of remote){
      if(!key.startsWith(path+'/'))continue
      const rest=key.slice(path.length+1),name=rest.split('/')[0],isCollection=name!==rest
      members.set(name,{name,isCollection,etag:isCollection?'':file.tag})
    }
    return {ok:true,status:207,entries:[...members.values()]}
  }
  client.deleteFileIfMatch=(p,tag)=>{
    Dav.noteRequest()
    if(remote.get(p)?.tag!==tag)return reply(412)
    remote.delete(p)
    return reply(204)
  }
  db.deleteCloudSyncObjectByRemotePath=k=>receipts.delete(k)
  if(confirmations)db.refreshBackupDigests=pins=>{
    for(const row of pins.keys())confirmations.set(row.id,(confirmations.get(row.id)??0)+1)
  }
  db.markCloudSyncObjectPending=k=>{receipts.get(k).pending=true}
  client.putTextIfMatch=(path,body,etag)=>{
    Dav.noteRequest()
    assert.equal(etag,remote.get(path)?.tag??'')
    const tag='"'+(++serial)+'"'
    remote.set(path,{tag,body})
    return reply(201,tag)
  }
  client.putBufferIfMatch=(path,body,etag)=>client.putTextIfMatch(path,text(body),etag)
  const sync=load('CloudSyncService',{DBHelper:db,Sha256Compat,WebDavClient:Dav,
    util:{TextDecoder:class { decodeToString(bytes){return new TextDecoder().decode(bytes)} }},
    fs:{access:()=>true,stat:()=>({size})},
    LibraryTransferService:{safeSegment:safeMirrorSegment,publicItemIdentity:item=>item.publicKey,boundArtifactAddress:item=>item.boundKey,
      buildSingleItemArchiveJson:async(id,_context,aid,_pins,digests)=>{
      digests.set(aid,await Sha256Compat.hashString(payload(id)))
      if(confirmations){
        const promotionDigest=mixed&&id%2?digests.get(aid):''
        const history=promotionDigest||size+':'+digests.get(aid)
        _pins.set({id:aid,isPrimary:true,promotionDigest},[history,history,confirmations.get(aid)??0].join('\n'))
      }
      return describe?describe(id,aid,digests.get(aid),edits):JSON.stringify({id,revision:id===1?edits:0})
    }},
    StorageService:{isExternalStorageAvailable:()=>true,getPrimaryCollectionRelativePath:categoryPath,resolveAttachmentPath:r=>r.id},
    PreferencesUtil:{cloudTargetPrefix:()=>'dav|',getCloudRemoteDir:()=>'',getCloudMirrorIndex:()=>'[]',
      getCloudProvider:()=>'webdav',setCloudMirrorIndex:noop,setCloudMirrorBuiltAt:noop},
    $r:key=>({id:key}),I18nUtil:{getString:()=>'',format:()=>''},hilog:{error:noop,info:noop,warn:noop}})
  const ensureFolderPath=sync.ensureFolderPath
  Object.assign(sync,{ensureRemoteFolder:noop,ensureFolderPath:noop,clientFromConfig:()=>client,
    identityKeyFor:r=>'A'+r.id,readAllBytes:id=>bytes(payload(id))})
  const run=async()=>{
    Dav.requestWindowStart=Date.now()
    Dav.requestCount=0
    const r=await sync.rebuildCategoryMirror({},noop)
    assert.ok(Dav.requestCount<=Dav.REQUEST_BUDGET)
    return r
  }
  return {Dav,client,remote,receipts,items,payload,sync,run,ensureFolderPath,db,edit:()=>edits++}
}

for(const mixed of [false,true])test('unchanged histories are confirmed once per WebDAV scan, mixed pins: '+mixed,async()=>{
  const confirmations=new Map()
  const {sync,remote,run}=webDavMirrorFixture(155,undefined,confirmations,303,mixed)
  for(let pass=1;pass<=2;pass++){
    let result
    for(let i=0;i<6;i++){
      result=await run()
      if(!result.deferred)break
    }
    assert.ok(result.success)
    assert.equal(sync.mirrorContinuation.size,0)
    assert.equal(remote.size,310)
    assert.equal(confirmations.size,155)
    assert.deepEqual([...new Set(confirmations.values())],[pass])
  }
})

test('a budgeted WebDAV mirror finishes a complete scan, revisits edited pairs and rechecks on the next scan',async()=>{
  const {Dav,sync,remote,payload,edit}=webDavMirrorFixture(155)
  const scan=async mutate=>{
    for(let i=0;i<8;i++){
      Dav.requestWindowStart=Date.now()
      Dav.requestCount=0
      const result=await sync.rebuildCategoryMirror({},noop)
      assert.ok(Dav.requestCount<=Dav.REQUEST_BUDGET)
      if(i===0&&mutate)edit()
      if(result.success){assert.ok(i>0);return}
      assert.ok(result.deferred,result.message)
    }
    assert.fail('mirror did not advance')
  }
  await scan(true)
  assert.equal(remote.size,310)
  const pdf=[...remote.keys()].find(p=>p.endsWith('/1.pdf'))
  assert.equal(JSON.parse(remote.get(pdf.replace('1.pdf','metadata.json')).body).revision,1)
  remote.delete(pdf)
  await scan(false)
  assert.equal(remote.get(pdf).body,payload(1))
  assert.equal(sync.mirrorContinuation.size,0)
})

test('WebDAV owner conflicts never starve later independent uploads or stale file retirement',async()=>{
  const {sync,remote,receipts,items,run,payload}=webDavMirrorFixture(69)
  for(let i=1;i<=68;i++){
    const digest=await Sha256Compat.hashString(payload(i))
    const prefix='category/'+sync.visibleAttachmentFolder(digest,''+i,i)+'/'
    remote.set(prefix+i+'.pdf',{tag:'"pdf"',body:payload(i)})
    remote.set(prefix+'metadata.json',{tag:'"other"',body:'{"peer":1}'})
  }
  assert.ok((await run()).deferred)
  const next=await run()
  assert.equal(next.deferred,false)
  assert.equal(next.success,false,'the original conflicts must still be reported')
  assert.ok([...remote.keys()].some(p=>p.endsWith('/69.pdf')))
  assert.equal([...remote.values()].filter(r=>r.tag==='"other"').length,68)
  assert.equal(sync.mirrorContinuation.size,0)
  items.length=0
  remote.clear()
  receipts.clear()
  for(let i=0;i<279;i++){
    const p='category/'+(1000+i)+'/paper.pdf'
    remote.set(p,{tag:i===278?'"ours"':'"peer"',body:'file'})
    receipts.set('dav|'+p,{itemId:1,etag:'"ours"',sha256:'old'})
  }
  assert.ok((await run()).deferred)
  const end=await run()
  assert.equal(end.deferred,false)
  assert.equal(end.success,false)
  assert.equal(remote.size,278)
  assert.equal(receipts.size,278)
  assert.ok(!remote.has('category/1278/paper.pdf'))
})

test('WebDAV re-creates a missing cached directory once and keeps create-only conditions',async()=>{
  const {sync,remote,run,client,ensureFolderPath}=webDavMirrorFixture(1)
  sync.ensureFolderPath=ensureFolderPath
  const dirs=new Set(),put=client.putBufferIfMatch
  let mkdir=0,conflicts=0
  client.getText=p=>dirs.has(p.slice(0,-1))?reply(200):null
  client.makeCollection=p=>{dirs.add(p);mkdir++;return reply(201)}
  client.putBufferIfMatch=(p,b,tag)=>{
    assert.equal(tag,'')
    if(!dirs.has(p.slice(0,p.lastIndexOf('/')))){conflicts++;return reply(409)}
    return put(p,b,tag)
  }
  assert.ok((await run()).success)
  dirs.clear()
  remote.clear()
  assert.ok((await run()).success)
  assert.equal(conflicts,1)
  assert.equal(mkdir,4)
  assert.equal(remote.size,2)
})

test('WebDAV missing PUT validators require actual GET bytes and recover old receipts before edits or removal',async()=>{
  for(const external of [false,true]){
    const {remote,receipts,items,run,client,edit}=webDavMirrorFixture(1)
    const put=client.putTextIfMatch
    client.putTextIfMatch=(path,body,tag)=>{
      const r=put(path,body,tag)
      if(external&&path.endsWith('.pdf'))remote.set(path,{tag:'"peer"',body:'peer'})
      r.headers={}
      return r
    }
    const first=await run()
    if(external){
      assert.equal(first.success,false)
      assert.equal(receipts.size,0)
      assert.equal(remote.size,1)
      assert.equal([...remote.values()][0].body,'peer')
      continue
    }
    assert.ok(first.success)
    assert.deepEqual([...receipts.values()].map(r=>r.etag),['"1"','"2"'])
    edit()
    assert.ok((await run()).success)
    for(const r of receipts.values())r.etag=''
    edit()
    assert.ok((await run()).success)
    const meta=[...remote.keys()].find(p=>p.endsWith('metadata.json'))
    assert.equal(JSON.parse(remote.get(meta).body).revision,2)
    for(const r of receipts.values())r.etag=''
    items.length=0
    assert.ok((await run()).success)
    assert.equal(remote.size,0)
    assert.equal(receipts.size,0)
  }
})

test('WebDAV metadata publication binds the PDF and detects servers ignoring the tagged If header',async()=>{
  for(const ignore of [false,true]){
    const {remote,receipts,run,client,edit}=webDavMirrorFixture(1)
    assert.ok((await run()).success)
    const [pdf,meta]=[...remote.keys()]
    edit()
    delete client.putTextIfMatch
    delete client.putBufferIfMatch
    let condition
    client.requestWithExtraHeader=(method,p,type,body,timeout,headers)=>{
      condition=headers.If
      remote.set(pdf,{tag:'"3"',body:'other'})
      if(!ignore&&headers.If)return reply(412)
      remote.set(p,{tag:'"4"',body:text(body)})
      return reply(201,'"4"')
    }
    assert.equal((await run()).success,false)
    assert.equal(condition,'<'+client.buildUrl(pdf)+'> (["1"])')
    assert.equal(receipts.get('dav|'+meta).etag,'"2"')
    assert.equal(remote.get(pdf).body,'other')
    if(!ignore)assert.equal(JSON.parse(remote.get(meta).body).revision,0)
    else assert.ok(receipts.get('dav|'+pdf).pending)
  }
})

test('a tagless WebDAV PUT followed by a transient GET error preserves verifiable ownership',async()=>{
  for(const external of [false,true]){
    const {remote,receipts,run,client,edit,sync}=webDavMirrorFixture(1)
    assert.ok((await run()).success)
    edit()
    const [pdf,meta]=[...remote.keys()]
    const put=client.putTextIfMatch,get=client.getBuffer
    client.putTextIfMatch=(p,b,t)=>{
      const r=put(p,b,t)
      r.headers={}
      return r
    }
    client.getBuffer=p=>p===meta?reply(503):get(p)
    assert.equal((await run()).success,false)
    assert.equal(sync.unrecordedMirrorWrites.size,1)
    assert.equal(receipts.get('dav|'+meta).etag,'"2"')
    if(external)remote.set(meta,{tag:'"peer"',body:'peer'})
    client.getBuffer=get
    edit()
    assert.equal((await run()).success,!external)
    assert.equal(remote.get(pdf).tag,'"1"')
    if(external)assert.equal(remote.get(meta).body,'peer')
    else{
      assert.equal(JSON.parse(remote.get(meta).body).revision,2)
      assert.equal(sync.unrecordedMirrorWrites.size,0)
      assert.equal(receipts.get('dav|'+meta).etag,remote.get(meta).tag)
    }
  }
})

test('same-window retries also preserve item ZIP verification, including both legacy alias probes',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    for(const alias of [true,false]){
      const {sync,db,client,LibraryTransferService:transfer,uploadItemZips}=fixture()
      const hit=alias?'old.zip':'a.zip',count=alias?274:276
      let imports=0,puts=0,checked=false
      Object.assign(db,{queryAllLiteratureItems:()=>[{id:1}],queryAttachmentsByItemId:()=>[{id:'main'}],
        queryZipReceipt:()=>null,upsertCloudSyncObject:noop})
      Object.assign(sync,{identityKeyFor:()=>'a',zipLookupKeys:()=>['a','old'],itemZipName:k=>k+'.zip',
        readAllBytes:()=>bytes('file'),buildItemZip:()=> 'out.zip'})
      Object.assign(client,{head:()=>{WebDavClient.noteRequest();return null},
        listCollection:()=>{WebDavClient.noteRequest();return {ok:true,entries:[]}},
        getBuffer:name=>{WebDavClient.noteRequest();return name.startsWith(hit+'.p')?reply(200,'','zip'):null},
        getText:name=>{WebDavClient.noteRequest();return name===hit+'.idx'?{ok:true,headers:{etag:'"old"'},
          bodyText:JSON.stringify({parts:count,size:3*count})}:null},
        putBufferIfMatch:()=>{WebDavClient.noteRequest();puts++;return reply(201,'"new"')}})
      transfer.importLibraryFile=()=>{imports++;return {success:true,attachments:1,pdfAttachmentReferences:1}}
      const run=async()=>{
        try{await uploadItemZips({cacheDir:'cache'},client)}catch(e){assert.match(e.message,/cloud_zip_upload_pending/)}
      }
      for(let i=0;i<12&&!puts;i++){
        WebDavClient.requestWindowStart=Date.now()
        WebDavClient.requestCount=0
        await run()
        assert.ok(WebDavClient.requestCount<=280)
        if([...sync.pendingZipMerges.values()][0]?.transfer.legacyPublicationReserve){
          const n=WebDavClient.requestCount
          await run()
          assert.equal(WebDavClient.requestCount,n)
          assert.equal(sync.pendingZipMerges.size,1)
          checked=true
        }
      }
      assert.ok(checked)
      assert.equal(imports,1)
      assert.equal(puts,1)
      assert.equal(WebDavClient.requestCount,280)
    }
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

test('full sync budgets the library HEAD before a split ZIP, with and without strong validators',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    for(const alias of [false,true])for(const kind of ['long','exact','oversize','get-exact','get-oversize','lost-validator',
      'get-head-only-oversize','get-different-oversize','get-range','get-range-oversize',
      'get-range-small','get-range-small-oversize','get-range-neighbor','get-range-before-index-oversize']){
      const {state,sync,db,client,LibraryTransferService:transfer,uploadItemZips,run}=fixture()
      const mandatoryGet=kind.startsWith('get-')
      const oversize=kind.endsWith('oversize')||kind==='lost-validator'
      const divergent=kind==='get-head-only-oversize'||kind==='get-different-oversize'
      const ranged=kind.startsWith('get-range')
      if(mandatoryGet&&!divergent)state.remote.headers.etag=''
      state.etag=divergent?'':state.remote.headers.etag
      if(ranged)sync.RANGE_CHUNK=1
      state.sha=state.localSha
      state.forced=Date.now()
      const hit=alias?'old.zip':'a.zip',tag=kind==='long'?'"'+'x'.repeat(64)+'"':''
      const small=kind.startsWith('get-range-small')||kind==='get-range-neighbor'
      const count=small?(kind==='get-range-small'?2:3):ranged?138:tag?300:
        (alias?273:275)+(kind.endsWith('oversize')?1:0)-(mandatoryGet?1:0)
      const beforeIndex=kind==='get-range-before-index-oversize'
      const rangeCount=beforeIndex?275:small?(kind==='get-range-neighbor'?271:272)-(alias?2:0):(oversize?138:130)
      let imports=0,heads=0,puts=0,condition='',res
      Object.assign(db,{queryAllLiteratureItems:()=>[{id:1}],queryAttachmentsByItemId:()=>[{id:'main'}],
        queryZipReceipt:()=>null,upsertCloudSyncObject:noop})
      Object.assign(sync,{uploadItemZips,identityKeyFor:()=>'a',zipLookupKeys:()=>['a','old'],
        itemZipName:k=>k+'.zip',readAllBytes:()=>bytes('file'),buildItemZip:()=> 'out.zip'})
      client.server='https://cloud.example.org/webdav/remote.php/dav/files/research/'
      Object.assign(client,{head:name=>{
          WebDavClient.noteRequest()
          if(!name.endsWith('library.citeora'))return null
          heads++
          if(kind==='lost-validator'&&[...sync.pendingZipMerges.values()][0]?.transfer.legacyPublicationReserve){
            state.remote.headers.etag=''
          }
          return state.remote
        },
        listCollection:()=>{WebDavClient.noteRequest();return {ok:true,entries:[]}},
        getBuffer:name=>{
          WebDavClient.noteRequest()
          if(name.endsWith('library.citeora')){
            if(divergent)return reply(200,kind==='get-head-only-oversize'?'':'"B"','A')
            return ranged?reply(409):state.remote
          }
          return name.startsWith(hit+'.p')?reply(200,tag,'zip'):null
        },
        getBufferRange:(name,start,end)=>{
          WebDavClient.noteRequest()
          const r=reply(206,'"strong"','x')
          r.headers['content-range']='bytes '+start+'-'+end+'/'+rangeCount
          return r
        },
        getText:name=>{WebDavClient.noteRequest();return name===hit+'.idx'?{ok:true,headers:{etag:'"old"'},
          bodyText:JSON.stringify({parts:count,size:3*count})}:null},
        requestWithExtraHeader:(method,path,type,body,timeout,headers)=>{
          WebDavClient.noteRequest()
          if(method==='HEAD')return reply(412)
          puts++
          condition=headers.If??''
          return reply(201,'"new"')
        }})
      transfer.importLibraryFile=(_file,_context,library)=>{
        if(library)return {success:true,contentSha:state.localSha}
        imports++
        return {success:true,attachments:1,pdfAttachmentReferences:1}
      }
      for(let i=0;i<14;i++){
        WebDavClient.requestWindowStart=Date.now()
        WebDavClient.requestCount=0
        res=await run()
        assert.equal(heads,i+1)
        assert.ok(WebDavClient.requestCount<=280)
        if(puts||res.message.includes('旧分片')||beforeIndex)break
      }
      assert.equal(imports,beforeIndex?0:1)
      assert.equal(sync.pendingZipMerges.size,0)
      assert.equal(puts,oversize?0:1)
      if(beforeIndex)assert.match(res.message,/剩余额度不足/)
      else if(oversize)assert.match(res.message,/旧分片/)
      else assert.ok(res.success,res.message)
      if(mandatoryGet&&!oversize&&!ranged)assert.equal(WebDavClient.requestCount,280)
      if(tag)assert.ok(condition.includes(hit+'.p')&&condition.length<=8192)
    }
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

test('repairing the PDF alone guards the descriptor even when a server ignores WebDAV If',async()=>{
  for(const ignore of [false,true]){
    const {remote,receipts,run,client}=webDavMirrorFixture(1)
    assert.ok((await run()).success)
    const [pdf,meta]=[...remote.keys()]
    remote.delete(pdf)
    delete client.putBufferIfMatch
    let condition
    client.requestWithExtraHeader=(method,p,type,body,timeout,headers)=>{
      condition=headers
      remote.set(meta,{tag:'"3"',body:'peer'})
      if(!ignore&&headers.If)return reply(412)
      remote.set(p,{tag:'"4"',body:text(body)})
      return reply(201,'"4"')
    }
    assert.equal((await run()).success,false)
    assert.deepEqual(condition,{'If-None-Match':'*',If:'<'+client.buildUrl(meta)+'> (["2"])'})
    assert.equal(remote.get(meta).body,'peer')
    assert.equal(receipts.get('dav|'+pdf).etag,'"1"')
    if(ignore)assert.ok(receipts.get('dav|'+meta).pending)
    else assert.ok(!remote.has(pdf))
  }
})

test('a stale ancestor is rebuilt when creating a child fails before PDF upload',async()=>{
  let category='category'
  const {sync,remote,run,client,ensureFolderPath}=webDavMirrorFixture(1,()=>category)
  sync.ensureFolderPath=ensureFolderPath
  const dirs=new Set()
  let conflicts=0
  client.getText=p=>dirs.has(p.slice(0,-1))?reply(200):null
  client.makeCollection=p=>{
    if(p.includes('/')&&!dirs.has(p.slice(0,p.lastIndexOf('/')))){conflicts++;return reply(409)}
    dirs.add(p)
    return reply(201)
  }
  assert.ok((await run()).success)
  dirs.clear()
  remote.clear()
  category='category/sub'
  assert.ok((await run()).success)
  assert.equal(conflicts,1)
  assert.ok(dirs.has('category')&&dirs.has('category/sub'))
  assert.equal(remote.size,2)
  assert.ok([...remote.keys()].every(k=>k.startsWith('category/sub/')))
})

test('tagless mirror PUT verifies a 409-blocked GET with revision-bound ranges across windows',async()=>{
  for(const mode of ['ok','changed','truncated','offset','different-bytes','resume','resume-replaced']){
    const {Dav,sync,remote,receipts,run,client,payload}=webDavMirrorFixture(1)
    sync.RANGE_CHUNK=100
    delete client.putBufferIfMatch
    delete client.putTextIfMatch
    let pdf='',meta='',puts=0
    const ranges=[]
    client.getBuffer=()=>{Dav.noteRequest();return reply(409)}
    client.requestWithExtraHeader=(method,p,type,body,timeout,headers)=>{
      Dav.noteRequest()
      if(method==='PUT'){
        puts++
        if(p.endsWith('.pdf'))pdf=p
        else meta=p
        const tag='"'+puts+'"'
        remote.set(p,{tag,body:text(body)})
        return reply(201,'')
      }
      const [,start,end]=headers.Range.match(/bytes=(\d+)-(\d+)/).map(Number)
      const data=remote.get(p).body
      const tag=mode==='changed'&&start===100?'"peer"':remote.get(p).tag
      ranges.push([start,end,headers['If-Match']])
      const r=reply(206,tag,mode==='different-bytes'?'x'.repeat(end-start+1):
        data.slice(start,mode==='truncated'?end:end+1))
      r.headers['content-range']='bytes '+(mode==='offset'?start+1:start)+'-'+end+'/'+data.length
      if(mode.startsWith('resume')&&ranges.length===1)Dav.requestCount=274
      return r
    }
    let r=await run()
    if(mode.startsWith('resume')){
      assert.ok(r.deferred)
      assert.equal(receipts.size,0)
      assert.equal(sync.mirrorRanges.size,1)
      if(mode==='resume-replaced')remote.set(pdf,{tag:'"peer"',body:'f'.repeat(303)})
      r=await run()
    }
    assert.equal(sync.mirrorRanges.size,0)
    if(mode==='ok'||mode==='resume'){
      assert.ok(r.success,r.message)
      assert.equal(puts,2)
      assert.equal(remote.get(pdf).body,payload(1))
      assert.equal(receipts.get('dav|'+pdf).etag,'"1"')
      assert.equal(receipts.get('dav|'+meta).etag,'"2"')
      assert.deepEqual(ranges.slice(0,4),[[0,99,'"1"'],[100,199,'"1"'],[200,299,'"1"'],[300,302,'"1"']])
    }else{
      assert.equal(r.success,false,mode)
      assert.equal(puts,1)
      assert.equal(receipts.size,0)
      if(mode==='resume-replaced')assert.equal(remote.get(pdf).body,'f'.repeat(303))
    }
  }
})

test('first WebDAV connection creates each configured root level before testing and syncing',async()=>{
  for(const root of ['Citeora','/papers/work/Citeora/']){
    const {sync,client,state,run,PreferencesUtil:prefs,ensureRemoteFolder}=fixture()
    sync.ensureRemoteFolder=ensureRemoteFolder
    prefs.getCloudRemoteDir=()=>root
    state.remote=null
    const base=root.replace(/^\/+|\/+$/g,''),dirs=new Set(),created=[]
    client.getText=p=>dirs.has(p.slice(0,-1))?reply(200):null
    client.makeCollection=p=>{
      if(p.includes('/')&&!dirs.has(p.slice(0,p.lastIndexOf('/'))))return reply(409)
      created.push(p)
      dirs.add(p)
      return reply(201)
    }
    const request=client.requestWithExtraHeader
    client.requestWithExtraHeader=(method,p,...rest)=>{
      if(method==='PUT'&&!dirs.has(p.slice(0,p.lastIndexOf('/'))))return reply(409)
      return request(method,p,...rest)
    }
    await sync.ensureRemoteFolder({})
    assert.deepEqual(created,base.split('/').map((_,i,a)=>a.slice(0,i+1).join('/')))
    assert.ok((await sync.probeCloudLibrary()).success)
    assert.ok((await run()).success)
    assert.ok(dirs.has(base+'/.citeora-sync'))
    assert.equal(state.writes.length,1)
    dirs.clear()
    state.remote=null
    assert.ok((await run()).success)
    assert.ok(dirs.has(base+'/.citeora-sync'))
    assert.equal(state.writes.length,2)
  }
})

test('nested WebDAV shares work when users can only access a descendant',async()=>{
  for(const missing of [false,true]){
    const {sync,state,client,PreferencesUtil:p,ensureRemoteFolder,run}=fixture()
    sync.ensureRemoteFolder=ensureRemoteFolder
    p.getCloudRemoteDir=()=>'/company/allocated/papers'
    state.etag='"A"'
    state.sha=state.localSha
    state.forced=Date.now()
    const created=[]
    client.getText=path=>{
      assert.notEqual(path,'company/')
      return missing&&path==='company/allocated/papers/'?null:reply(200)
    }
    client.makeCollection=path=>{created.push(path);return reply(201)}
    for(let i=0;i<2;i++)assert.ok((await run()).success)
    assert.deepEqual(created,missing?['company/allocated/papers']:[])
  }
})

test('a WebDAV directory permits depth-zero PROPFIND but forbids GET and MKCOL',async()=>{
  for(const status of [403,405]){
    const {sync,state,client,PreferencesUtil:p,ensureRemoteFolder,run}=fixture()
    sync.ensureRemoteFolder=ensureRemoteFolder
    p.getCloudRemoteDir=()=>'/company/allocated/papers'
    state.etag='"A"'
    state.sha=state.localSha
    state.forced=Date.now()
    const ops=[]
    client.getText=path=>{ops.push('GET '+path);return path.endsWith('.citeora-sync/')?reply(200):reply(status)}
    client.makeCollection=path=>{ops.push('MKCOL '+path);return reply(403)}
    client.listCollection=(path,probe)=>{ops.push('PROPFIND '+path);assert.ok(probe);return {ok:true,entries:[]}}
    assert.ok((await run()).success)
    assert.deepEqual(ops,['GET company/allocated/papers/','PROPFIND company/allocated/papers',
      'GET company/allocated/papers/.citeora-sync/'])
  }
})

test('PROPFIND depth zero requires the requested collection itself in a successful propstat',async()=>{
  for(const variant of ['denied','missing','regular','property denied','different href','empty','directory']){
    const type='<d:resourcetype>'+(variant==='regular'?'':'<d:collection/>')+'</d:resourcetype>'
    const detail=variant==='denied'?'<d:status>HTTP/1.1 403 Forbidden</d:status>':
      variant==='missing'?'<d:status>HTTP/1.1 404 Not Found</d:status>':
      '<d:propstat><d:prop>'+type+'</d:prop><d:status>HTTP/1.1 '+
      (variant==='property denied'?'403 Forbidden':'200 OK')+'</d:status></d:propstat>'+
      '<d:propstat><d:prop><d:getetag/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
    const xml='<d:multistatus xmlns:d="DAV:"><d:response><d:href>https://example.invalid/'+
      (variant==='different href'?'else':'papers')+'/</d:href>'+detail+'</d:response></d:multistatus>'
    let depth,creates=0
    const rcp={createSession:()=>({fetch:()=>({statusCode:207,body:variant==='empty'?undefined:bytes(xml)}),close:noop}),
      Request:class{constructor(url,method,headers){depth=headers.depth}}}
    const Dav=load('WebDavClient',{rcp,http,util:{TextDecoder:{create:()=>({decodeToString:text})}},hilog:{warn:noop}})
    const web=new Dav('https://example.invalid','','')
    web.basicAuth=()=>''
    const {sync,client,PreferencesUtil:p}=fixture()
    p.getCloudRemoteDir=()=>'/papers'
    client.getText=()=>reply(403)
    client.listCollection=web.listCollection.bind(web)
    client.makeCollection=()=>{creates++;return reply(201)}
    const result=sync.ensureFolderPath({},client,[])
    if(['missing','directory'].includes(variant))await result
    else {
      await assert.rejects(result,/could not be verified/)
      assert.equal(Object.keys(sync.ensuredFolders).length,0)
    }
    assert.equal(depth,'0')
    assert.equal(creates,variant==='missing'?1:0)
  }
})

test('fresh depth probes and MKCOL reserve a complete mirror pair across request windows',async()=>{
  let index=0
  const {Dav,sync,client,remote,ensureFolderPath}=webDavMirrorFixture(16,()=>('top'+index+++'/b/c/d/e'))
  sync.ensureFolderPath=ensureFolderPath
  client.getText=()=>{Dav.noteRequest();return reply(403)}
  client.listCollection=()=>{Dav.noteRequest();return {status:404,ok:false}}
  client.makeCollection=()=>{Dav.noteRequest();return reply(201)}
  for(let i=0;i<2;i++){
    index=0
    Dav.requestWindowStart=Date.now()
    Dav.requestCount=i?0:6
    const result=await sync.rebuildCategoryMirror({},noop)
    assert.ok(Dav.requestCount<=280)
    assert.equal(result.deferred,!i)
    assert.equal(result.success,!!i)
    assert.equal(remote.size%2,0)
  }
  assert.equal(remote.size,32)
})

test('very deep WebDAV categories can resume creation with requests already in use',async()=>{
  const {Dav,sync,client,remote,ensureFolderPath}=webDavMirrorFixture(1,()=>Array(100).fill('sub').join('/'))
  sync.ensureFolderPath=ensureFolderPath
  client.getText=()=>{Dav.noteRequest();return reply(403)}
  client.listCollection=()=>{Dav.noteRequest();return {status:404,ok:false}}
  client.makeCollection=()=>{Dav.noteRequest();return reply(201)}
  for(let i=0;i<2;i++){
    Dav.requestWindowStart=Date.now()
    Dav.requestCount=6
    const result=await sync.rebuildCategoryMirror({},noop)
    assert.ok(Dav.requestCount<=280)
    assert.equal(result.deferred,!i)
    assert.equal(result.success,!!i)
  }
  assert.equal(remote.size,2)
})

test('paused descriptor reads reuse only the exact verified PDF and leave later items reachable',async()=>{
  for(const swapped of [false,true]){
    // One-byte slices put the first file right at the end of the window.
    const {Dav,sync,remote,receipts,items,run,client}=webDavMirrorFixture(1,undefined,null,270)
    sync.RANGE_CHUNK=1
    assert.ok((await run()).success)
    const [pdf,meta]=remote.keys()
    for(const entry of receipts.values())entry.etag=''
    items.push({id:2,dateModified:9})
    const parts=[]
    client.getBuffer=()=>{Dav.noteRequest();return reply(409)}
    client.requestWithExtraHeader=(method,p,type,body,timeout,headers)=>{
      Dav.noteRequest()
      const current=remote.get(p)
      if(headers['If-Match']!==current.tag)return reply(412)
      const [,start,end]=headers.Range.match(/bytes=(\d+)-(\d+)/).map(Number)
      parts.push(p)
      const r=reply(206,current.tag,current.body.slice(start,end+1))
      r.headers['content-range']='bytes '+start+'-'+end+'/'+current.body.length
      return r
    }
    assert.ok((await run()).deferred)
    assert.equal(parts.filter(p=>p===pdf).length,270)
    assert.equal(parts.filter(p=>p===meta).length,0)
    assert.equal(sync.mirrorRanges.size,1)
    if(swapped)remote.set(pdf,{tag:'"peer"',body:'z'.repeat(270)})
    parts.length=0
    const next=await run()
    if(swapped){
      assert.ok(parts.includes(pdf),'a replacement must not inherit the previous digest')
      assert.equal(next.success,false)
      assert.equal(remote.get(pdf).body,'z'.repeat(270))
      assert.equal(receipts.get('dav|'+pdf).etag,'')
    }else{
      assert.ok(next.success,next.message)
      assert.ok(parts.includes(meta))
      assert.ok(!parts.includes(pdf))
      assert.equal(remote.size,4)
      assert.equal(receipts.size,4)
      assert.equal(sync.mirrorRanges.size,0)
    }
  }
})

test('a PDF lost while rejoining untagged metadata cannot receive a confirmed mirror pair',async()=>{
  for(const lost of [true,false]){
    const {Dav,sync,remote,receipts,run,client}=webDavMirrorFixture(1)
    sync.RANGE_CHUNK=8
    assert.ok((await run()).success)
    const [pdf,meta]=remote.keys()
    receipts.get('dav|'+meta).etag=''
    let reads=0
    client.getBuffer=()=>{Dav.noteRequest();return reply(409)}
    client.requestWithExtraHeader=(method,p,type,body,timeout,headers)=>{
      Dav.noteRequest()
      const current=remote.get(p)
      if(headers['If-Match']!==current.tag)return reply(412)
      const [,start,end]=headers.Range.match(/bytes=(\d+)-(\d+)/).map(Number)
      if(++reads===1){
        if(lost)remote.delete(pdf)
        else remote.set(pdf,{tag:'"peer"',body:'z'.repeat(303)})
      }
      const r=reply(206,current.tag,current.body.slice(start,end+1))
      r.headers['content-range']='bytes '+start+'-'+end+'/'+current.body.length
      return r
    }
    assert.equal((await run()).success,false)
    assert.ok(reads>1)
    assert.ok(receipts.get('dav|'+pdf).pending)
    assert.equal(receipts.get('dav|'+meta).etag,'')
    assert.equal(remote.get(pdf)?.tag,lost?undefined:'"peer"')
  }
})

test('mirror metadata without a receipt can rejoin through ranges, ignoring only the header timestamp',async()=>{
  for(const changed of [false,true]){
    const {Dav,sync,remote,receipts,items,run,client}=webDavMirrorFixture(1,undefined,null,270)
    sync.RANGE_CHUNK=1
    assert.ok((await run()).success)
    const [pdf,meta]=remote.keys()
    receipts.get('dav|'+pdf).etag=''
    receipts.delete('dav|'+meta)
    items.push({id:2,dateModified:9})
    const parts=[]
    client.getBuffer=client.getText=()=>{Dav.noteRequest();return reply(409)}
    client.requestWithExtraHeader=(method,p,type,body,timeout,headers)=>{
      Dav.noteRequest()
      const current=remote.get(p)
      const [,start,end]=headers.Range.match(/bytes=(\d+)-(\d+)/).map(Number)
      assert.equal(headers['If-Match'],current.tag)
      parts.push(p)
      const r=reply(206,current.tag,current.body.slice(start,end+1))
      r.headers['content-range']='bytes '+start+'-'+end+'/'+current.body.length
      return r
    }
    assert.ok((await run()).deferred)
    assert.equal(parts.filter(p=>p===pdf).length,270)
    if(changed)remote.set(meta,{tag:'"other"',body:'{"id":1,"revision":88}'})
    parts.length=0
    const result=await run()
    assert.equal(result.success,!changed)
    assert.ok(parts.includes(meta))
    assert.ok(!parts.includes(pdf))
    assert.equal(receipts.has('dav|'+meta),!changed)
    assert.equal(remote.size,4)
    const content='{"exportedAt":1710000000000}\n{"exportedAt":22,"a":"'+ 'a'.repeat(320)+'"}\n'
    remote.set(meta,{tag:'"3"',body:content})
    let revision
    for(let i=0;i<2;i++){
      Dav.requestCount=0
      try {revision=await sync.readMirrorRevision(client,meta,'"3"',0,true)}
      catch(e){assert.equal(e.message,sync.MIRROR_PAUSED)}
    }
    assert.equal(revision.digest,await Sha256Compat.hashString(content))
    assert.equal(revision.suffix,await sync.mirrorMetadataSuffix(content.replace('1710000000000','123')))
    assert.notEqual(revision.suffix,await sync.mirrorMetadataSuffix(content.replace(':22',':23')))
  }
})

test('stale untagged receipts hash a large descriptor and its timestamp-free content in one pass',async()=>{
  for(const changed of [false,true]){
    const {Dav,sync,remote,receipts,client}=webDavMirrorFixture(1)
    const meta='category/metadata.json',content='{"exportedAt":1}\n'+'X'.repeat(600)
    const body=content.replace(':1',':2')
    remote.set(meta,{tag:'"2"',body})
    receipts.set('dav|'+meta,{itemId:1,etag:'',sha256:await Sha256Compat.hashString(content)})
    const file={remote:meta,isMetadata:true,text:content.replace(':1',':3')+(changed?'!':''),itemId:1}
    client.getBuffer=client.getText=()=>{Dav.noteRequest();return reply(409)}
    let offset=0
    client.requestWithExtraHeader=(method,p,type,bytes,timeout,headers)=>{
      Dav.noteRequest()
      assert.equal(headers['If-Match'],'"2"')
      assert.equal(headers.Range,'bytes='+offset+'-'+offset)
      const r=reply(206,'"2"',body[offset])
      r.headers['content-range']='bytes '+offset+'-'+offset+'/'+body.length
      offset++
      return r
    }
    sync.RANGE_CHUNK=1
    for(let i=0;i<3;i++){
      Dav.requestWindowStart=Date.now()
      Dav.requestCount=0
      const attempt=sync.prepareMirrorTarget(client,file,false)
      if(i<2)await assert.rejects(attempt,e=>e.message===sync.MIRROR_PAUSED)
      else if(changed)await assert.rejects(attempt,/Cloud mirror metadata changed/)
      else assert.ok((await attempt).staged)
      assert.ok(Dav.requestCount<=Dav.REQUEST_BUDGET)
    }
    assert.equal(offset,content.length)
  }
})

test('current and recovered mirror pairs recheck the PDF even with an untaggable descriptor ETag',async()=>{
  for(const missing of [false,true])for(const lost of [false,true])for(const tag of ['"[d2]"','"d2"']){
    const {run,client,remote,receipts}=webDavMirrorFixture(1)
    assert.ok((await run()).success)
    const [pdf,meta]=remote.keys()
    remote.get(meta).tag=tag
    if(missing)receipts.delete('dav|'+meta)
    else receipts.get('dav|'+meta).etag=tag
    const head=client.head
    client.head=(path,condition)=>{
      if(path===meta&&lost)remote.delete(pdf)
      return head(path,condition)
    }
    assert.equal((await run()).success,!lost)
    if(!lost)assert.equal(receipts.get('dav|'+meta).etag,tag)
    else assert.ok(receipts.get('dav|'+pdf).pending)
  }
})

test('a bracket-tagged descriptor disappearing during the last PDF probe is not confirmed',async()=>{
  for(const missing of [true,false])for(const bracketPdf of [true,false]){
    const {run,client,remote,receipts}=webDavMirrorFixture(1)
    assert.ok((await run()).success)
    const [pdf,meta]=remote.keys()
    remote.get(meta).tag='"[d2]"'
    if(bracketPdf)remote.get(pdf).tag=receipts.get('dav|'+pdf).etag='"[p1]"'
    if(missing)receipts.delete('dav|'+meta)
    else receipts.get('dav|'+meta).etag=remote.get(meta).tag
    let heads=0
    const head=client.head
    client.head=(path,c)=>{
      if(path===pdf&&++heads===(missing?3:2))remote.delete(meta)
      return head(path,c)
    }
    assert.equal((await run()).success,false)
    if(missing)assert.ok(!receipts.has('dav|'+meta))
    else assert.ok(receipts.get('dav|'+meta).pending)
  }
})

test('resumed mirror scans validate the current location before retiring the previous copy',async()=>{
  for(const scenario of ['lost','changed','late','stable']){
    const count=100
    let moved=false,index=0
    const {run,remote,client,receipts}=webDavMirrorFixture(count,()=>index++%count===0&&moved?'new':'old')
    async function finish(){
      for(let i=0;i<8;i++){
        const result=await run()
        if(!result.deferred)return result
      }
      assert.fail('mirror scan did not advance')
    }
    assert.ok((await finish()).success)
    const first=[...remote.keys()][0]
    moved=true
    assert.ok((await run()).deferred)
    const dest=first.replace('old/','new/')
    assert.ok(remote.has(first)&&remote.has(dest))
    if(scenario==='lost')remote.delete(dest)
    if(scenario==='changed')remote.set(dest,{tag:'"other"',body:'peer'})
    if(scenario==='late'){
      const head=client.head
      client.head=(path,c)=>{
        if(path===first)remote.delete(dest)
        return head(path,c)
      }
    }
    const result=await finish()
    assert.equal(result.success,scenario==='stable',scenario)
    assert.equal(remote.has(first),scenario!=='stable')
    if(scenario==='changed')assert.equal(remote.get(dest).body,'peer')
    if(scenario!=='stable')assert.ok(receipts.get('dav|'+dest).pending)
    if(scenario==='lost'){
      assert.ok((await finish()).success)
      assert.ok(remote.has(dest)&&!remote.has(first))
    }
  }
})

test('the old PDF DELETE binds both new files in case the new PDF disappears after verification',async()=>{
  let category='old'
  const {run,client,remote,receipts}=webDavMirrorFixture(1,()=>category)
  assert.ok((await run()).success)
  const [first,meta]=remote.keys()
  const next=first.replace('old/','new/'),descriptor=meta.replace('old/','new/')
  receipts.get('dav|'+first).attachmentId='1'
  category='new'
  let guarded=false
  delete client.deleteFileIfMatch
  client.requestWithExtraHeader=(method,path,type,body,timeout,headers)=>{
    assert.equal(method,'DELETE')
    assert.equal(path,first)
    assert.equal(headers['If-Match'],remote.get(first).tag)
    const condition=client.taggedFileCondition(next,remote.get(next).tag)+' '+
      client.taggedFileCondition(descriptor,remote.get(descriptor).tag)+' '+
      client.taggedFileCondition(meta,remote.get(meta).tag)
    remote.delete(next)
    guarded=headers.If===condition
    return reply(guarded?412:204)
  }
  assert.equal((await run()).success,false)
  assert.ok(guarded&&remote.has(first)&&remote.has(meta))
})

test('old mirror files survive when either replacement tag cannot guard DELETE',async()=>{
  for(const pos of [0,1]){
    let category='old'
    const {run,client,remote,receipts}=webDavMirrorFixture(1,()=>category)
    assert.ok((await run()).success)
    const old=[...remote.keys()]
    category='new'
    const next=old[pos].replace('old/','new/')
    const remove=client.deleteFileIfMatch
    client.deleteFileIfMatch=()=>reply(412)
    assert.equal((await run()).success,false)
    const tag=remote.get(next).tag
    remote.get(next).tag=receipts.get('dav|'+next).etag='"[special]"'
    let deletes=0
    client.deleteFileIfMatch=(path,etag,condition)=>{
      deletes++
      remote.delete(next)
      return remove(path,etag,condition)
    }
    assert.equal((await run()).success,false)
    assert.equal(deletes,0)
    assert.ok(old.every(path=>remote.has(path)))
    client.deleteFileIfMatch=remove
    remote.get(next).tag=receipts.get('dav|'+next).etag=tag
    assert.ok((await run()).success)
    assert.ok(old.every(path=>!remote.has(path)))
  }
})

test('mirror confirmation guards against PDF loss during the last descriptor HEAD',async()=>{
  for(const mode of ['deleted','replaced','conditional','stable']){
    const {run,client,remote,receipts}=webDavMirrorFixture(1)
    assert.ok((await run()).success)
    const [pdf,meta]=remote.keys()
    receipts.get('dav|'+meta).etag=''
    const head=client.head
    let count=0,guarded=false
    client.head=(path,condition)=>{
      if(path===meta&&++count===2){
        if(mode==='deleted')remote.delete(pdf)
        if(mode==='replaced')remote.set(pdf,{tag:'"peer"',body:'other'})
      }
      if(condition){
        guarded=true
        assert.equal(path,pdf)
        assert.equal(condition,client.taggedFileCondition(meta,'"2"'))
        if(mode==='conditional')return reply(412)
      }
      return head(path)
    }
    assert.equal((await run()).success,mode==='stable')
    assert.ok(guarded)
    assert.equal(receipts.get('dav|'+meta).etag,mode==='stable'?'"2"':'')
    if(mode!=='stable')assert.ok(receipts.get('dav|'+(mode==='conditional'?meta:pdf)).pending)
  }
})

test('depth-zero directory probes accept valid XML spellings but require the DAV namespace and origin',async()=>{
  for(const [name,href,type,expected] of [
    ["O'Brien",'/O&apos;Brien/','<x.y:collection/>',true],
    ['R&D','https://EXAMPLE.invalid/R&#38;D/','<collection xmlns="DAV:"/>',true],
    ['R&D','/R&#x26;D/','<x.y:collection/>',true],
    ['papers','https://example.invalid:443/pa<!-- comment -->pers/','<x.y:collection/>',true],
    ['papers','/papers/','<x.y:collection xmlns:x.y="urn:custom" other=" xmlns:x.y=\'DAV:\'"/>',false],
    ['papers','https://else.invalid/papers/','<x.y:collection/>',false],
    ['papers','/papers/','<x.y:collection xmlns:x.y="urn:custom"/>',false],
    ['papers','/papers/','<collection/>',false],
    ['papers','/papers/','<!--<x.y:collection/>-->',false]
  ]){
    const xml='<x.y:multistatus xmlns:x.y="DAV:"><x.y:response><x.y:href>'+href+
      '</x.y:href><x.y:propstat><x.y:prop><x.y:resourcetype>'+type+
      '</x.y:resourcetype></x.y:prop><x.y:status>HTTP/1.1 200 OK</x.y:status></x.y:propstat></x.y:response></x.y:multistatus>'
    const rcp={createSession:()=>({fetch:()=>({statusCode:207,body:bytes(xml)}),close:noop}),Request:class{}}
    const Dav=load('WebDavClient',{rcp,http,util:{TextDecoder:{create:()=>({decodeToString:text})}},hilog:{warn:noop}})
    const web=new Dav('https://example.invalid','','')
    web.basicAuth=()=>''
    assert.equal((await web.listCollection(name,true)).ok,expected,xml)
  }
})

test('a 405 from MKCOL must not promote a failed directory probe to a verified directory',async()=>{
  for(const status of [403,500,0,404]){
    const {sync,client,PreferencesUtil:p}=fixture()
    p.getCloudRemoteDir=()=>'/papers'
    client.getText=()=>reply(403)
    let probes=0
    client.listCollection=()=>({ok:++probes===2&&status===404,status})
    client.makeCollection=()=>reply(405)
    const result=sync.ensureFolderPath({},client,[])
    if(status===404)await result
    else await assert.rejects(result,/could not be verified/)
    assert.equal(Object.keys(sync.ensuredFolders).length,status===404?1:0)
  }
})

test('root discovery resumes even if finding a writable ancestor takes an entire window',async()=>{
  for(const count of [100,141,300]){
    const {sync,client,PreferencesUtil:p,ensureRemoteFolder}=fixture()
    const Dav=client.constructor,dirs=new Set()
    p.getCloudRemoteDir=()=>Array(count).fill('a').join('/')
    client.getText=()=>{Dav.noteRequest();return reply(403)}
    client.listCollection=path=>{Dav.noteRequest();return {status:dirs.has(path)?207:404,ok:dirs.has(path)}}
    client.makeCollection=path=>{
      Dav.noteRequest()
      assert.equal(path.split('/').length,dirs.size+1)
      dirs.add(path)
      return reply(201)
    }
    for(let i=0;i<8;i++){
      Dav.requestWindowStart=Date.now()
      Dav.requestCount=6
      let done=false
      try{await ensureRemoteFolder({});done=true}
      catch(e){assert.equal(e.message,sync.MIRROR_PAUSED)}
      assert.ok(Dav.requestCount<=Dav.REQUEST_BUDGET)
      if(done)break
    }
    assert.equal(dirs.size,count)
    assert.equal(sync.rootProbeDepth.size,0)
  }
})

test('mirror repair verifies the just-written member again before recording its revision',async()=>{
  for(const scenario of ['fresh','pdf','metadata'])for(const ignore of [true,false]){
    const {run,client,remote,receipts}=webDavMirrorFixture(1)
    if(scenario!=='fresh')assert.ok((await run()).success)
    const [pdf,meta]=remote.keys()
    if(scenario!=='fresh')remote.delete(scenario==='pdf'?pdf:meta)
    const head=client.head
    let removed='',guarded=false
    client.head=(path,c)=>{
      if(remote.size===2&&!removed){
        removed=[...remote.keys()].find(k=>k!==path)
        guarded=c===client.taggedFileCondition(removed,remote.get(removed).tag)
        remote.delete(removed)
        if(guarded&&!ignore)return reply(412)
      }
      return head(path,c)
    }
    assert.equal((await run()).success,false)
    assert.ok(removed&&guarded)
    assert.ok(!receipts.has('dav|'+removed)||receipts.get('dav|'+removed).pending)
    client.head=head
    assert.ok((await run()).success)
    assert.ok(remote.has(removed))
  }
})

test('a re-imported attachment with a new local ID protects the old copy during category changes',async()=>{
  for(const variant of ['late','after-check','stable']){
    let category='old'
    const {run,remote,receipts,client}=webDavMirrorFixture(1,()=>category)
    assert.ok((await run()).success)
    const [first,meta]=remote.keys()
    for(const row of receipts.values())row.attachmentId='former-id'
    const next=first.replace('old/','new/')
    const descriptor=meta.replace('old/','new/')
    category='new'
    const head=client.head,remove=client.deleteFileIfMatch
    client.head=(path,c)=>{
      if(variant==='late'&&path===first)remote.delete(next)
      return head(path,c)
    }
    let attempts=0
    client.deleteFileIfMatch=(path,etag,guard)=>{
      attempts++
      assert.equal(guard,client.taggedFileCondition(next,remote.get(next).tag)+' '+
        client.taggedFileCondition(descriptor,remote.get(descriptor).tag)+
        (path===first?' '+client.taggedFileCondition(meta,remote.get(meta).tag):''))
      if(variant==='after-check'){remote.delete(next);return reply(412)}
      return remove(path,etag,guard)
    }
    assert.equal((await run()).success,variant==='stable')
    assert.equal(attempts,variant==='stable'?2:variant==='late'?0:1)
    assert.equal(remote.has(first),variant!=='stable')
    assert.equal(remote.has(meta),variant!=='stable')
  }
})

test('final mirror verification revisits pairs carried over from a completed verification window',async()=>{
  for(const count of [155,250]){
    const {run,sync,remote,receipts}=webDavMirrorFixture(count)
    let lost='',result
    for(let i=0;i<12;i++){
      result=await run()
      if(!result.deferred)break
      const checked=sync.mirrorContinuation.get('dav|').rechecked
      if(!lost&&checked.size){
        lost=JSON.parse([...checked][0])[0]
        assert.ok(remote.delete(lost))
      }
    }
    assert.ok(lost)
    assert.equal(result.deferred,false)
    assert.equal(result.success,false)
    assert.ok(receipts.get('dav|'+lost).pending)
  }
})

test('listing uses scoped DAV namespaces and returns only direct children with successful properties',async()=>{
  for(const prefix of ['d','x.y']){
    const child=(path,props,status=200)=>'<d:response><d:href>'+path+'</d:href><d:propstat><d:prop>'+
      props+'</d:prop><d:status>HTTP/1.1 '+status+' Result</d:status></d:propstat></d:response>'
    const folder='<d:resourcetype><d:collection/></d:resourcetype>'
    const xml=('<d:multistatus xmlns:d="DAV:">'+child('/papers/',folder)+
      child('/papers/a%20b&amp;c.pdf','<d:resourcetype xmlns:e="urn:other"><e:collection/></d:resourcetype>'+
        '<d:getetag>&quot;file&amp;1&quot;</d:getetag>')+
      child('https://EXAMPLE.invalid:443/papers/sub/',folder)+
      child('/papers/bad.pdf',folder+'<d:getetag>&quot;missing&quot;</d:getetag>',404)+
      child('/papers/sub/a.pdf',folder)+child('/other/a.pdf',folder)+child('/papers/100%',folder)+
      child('https://other.invalid/papers/a.pdf',folder)+'</d:multistatus>')
      .replaceAll('<d:', '<'+prefix+':').replaceAll('</d:', '</'+prefix+':').replace('xmlns:d=', 'xmlns:'+prefix+'=')
    const rcp={createSession:()=>({fetch:()=>({statusCode:207,body:bytes(xml)}),close:noop}),Request:class{}}
    const Dav=load('WebDavClient',{rcp,http,util:{TextDecoder:{create:()=>({decodeToString:text})}},hilog:{warn:noop}})
    const web=new Dav('https://example.invalid','','')
    web.basicAuth=()=>''
    assert.ok((await web.listCollection('papers',true)).ok)
    const result=await web.listCollection('papers')
    assert.ok(result.ok)
    assert.deepEqual(Array.from(result.entries,e=>[e.name,e.isCollection,e.etag]),[
      ['a b&c.pdf',false,'"file&1"'],['sub',true,''],['bad.pdf',false,'']])
  }
})

test('archive upload reports deferred sync when remote root setup runs short of requests',async()=>{
  for(const [count,used] of [[1,277],[141,0]]){
    const {sync,client,PreferencesUtil:p,ensureRemoteFolder,run}=fixture()
    sync.ensureRemoteFolder=ensureRemoteFolder
    const Dav=client.constructor
    p.getCloudRemoteDir=()=>Array(count).fill('a').join('/')
    client.getText=()=>{Dav.noteRequest();return reply(403)}
    client.listCollection=()=>{Dav.noteRequest();return {status:404,ok:false}}
    client.makeCollection=()=>{Dav.noteRequest();return reply(201)}
    Dav.requestWindowStart=Date.now()
    Dav.requestCount=used
    const result=await run()
    assert.equal(result.success,false)
    assert.equal(result.deferred,true)
    assert.match(result.message,/WebDAV.*请求/)
    assert.ok(Dav.requestCount<=Dav.REQUEST_BUDGET)
  }
})

test('replacement guards survive reassignment of both article and attachment IDs',async()=>{
  for(const variant of ['pdf','metadata','after-check','stable']){
    let category='old'
    const {run,remote,receipts,client}=webDavMirrorFixture(1,()=>category)
    assert.ok((await run()).success)
    const [first,meta]=remote.keys()
    for(const row of receipts.values()){
      row.itemId=2
      row.attachmentId='former-id'
    }
    const next=first.replace('old/','new/')
    const descriptor=meta.replace('old/','new/')
    category='new'
    const head=client.head,remove=client.deleteFileIfMatch
    client.head=(path,c)=>{
      if(path===first&&variant==='pdf')remote.delete(next)
      if(path===first&&variant==='metadata')remote.delete(descriptor)
      return head(path,c)
    }
    const oldGuard=client.taggedFileCondition(meta,remote.get(meta).tag)
    const guards=[]
    client.deleteFileIfMatch=(path,tag,guard)=>{
      guards.push({path,guard})
      if(variant==='after-check')return reply(412)
      return remove(path,tag,guard)
    }
    assert.equal((await run()).success,variant==='stable')
    assert.equal(guards.length,variant==='stable'||variant==='after-check'?2:0)
    for(const {path,guard} of guards)assert.equal(guard,client.taggedFileCondition(next,remote.get(next).tag)+' '+
      client.taggedFileCondition(descriptor,remote.get(descriptor).tag)+(path===first?' '+oldGuard:''))
    assert.equal(remote.has(first),variant!=='stable')
    assert.equal(remote.has(meta),variant!=='stable')
  }
})

test('final mirror verification covers the tail and metadata even when HEAD ignores DAV If',async()=>{
  for(const variant of ['tail','metadata','stable']){
    const count=variant==='tail'?260:variant==='metadata'?155:500
    const {run,sync,remote,receipts}=webDavMirrorFixture(count)
    let lost='',result
    for(let i=0;i<25;i++){
      result=await run()
      if(!result.deferred)break
      const checked=sync.mirrorContinuation.get('dav|').rechecked
      if(lost||!checked.size||variant==='stable')continue
      if(variant==='tail'){
        if(checked.size<142)continue
        const ids=[...checked].map(key=>JSON.parse(key)).sort((a,b)=>Number(b[1])-Number(a[1]))
        lost=ids[0][0]
      }else lost=JSON.parse([...checked][0])[0].replace(/[^/]+$/,'metadata.json')
      assert.ok(remote.delete(lost))
    }
    assert.equal(result.deferred,false)
    assert.equal(result.success,variant==='stable')
    if(variant==='stable'){
      assert.equal(remote.size,count*2)
      assert.equal(sync.mirrorContinuation.size,0)
    }else assert.ok(lost&&receipts.get('dav|'+lost).pending)
  }
})

function davXmlClient(xml){
  const rcp={createSession:()=>({fetch:()=>({statusCode:207,body:bytes(xml)}),close:noop}),Request:class{}}
  const Dav=load('WebDavClient',{rcp,http,util:{TextDecoder:{create:()=>({decodeToString:text})}},hilog:{warn:noop}})
  const client=new Dav('https://example.invalid/dav/','','')
  client.basicAuth=()=>''
  return client
}

test('PROPFIND matches whole Unicode QNames and ignores extension names that start with DAV properties',async()=>{
  for(const prefix of ['d','文献']){
    for(const type of ['<d:collection/>','<d:collection属性/>','<测试 xmlns="urn:other"/>']){
      const response=href=>'<d:response><d:href>'+href+'</d:href><d:propstat><d:prop>'+
        '<d:resourcetype>'+type+'</d:resourcetype><d:getetag>&quot;Z&quot;</d:getetag>'+
        '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>'
      const xml=('<d:multistatus xmlns:d="DAV:">'+response('/dav/papers/')+response('/dav/papers/item')+
        '</d:multistatus>').replaceAll('d:',prefix+':').replace('xmlns:d=','xmlns:'+prefix+'=')
      const client=davXmlClient(xml)
      assert.equal((await client.listCollection('papers',true)).ok,type==='<d:collection/>')
      const result=await client.listCollection('papers')
      assert.ok(result.ok)
      assert.deepEqual(result.entries.map(e=>[e.name,e.isCollection,e.etag]),[['item',type==='<d:collection/>','"Z"']])
    }
  }
})

test('relative DAV child hrefs support legacy listings without accepting other parents or probe aliases',async()=>{
  const paths=['a.zip','./sub/','name%20%26%20other.zip','../other.zip','%2E%2E','a%2Fb','./%5Cbad',
    'sub/inside','https://other.invalid/dav/papers/x','//other.invalid/x','?x','a#frag','app:other','./','papers/../bad']
  const xml='<d:multistatus xmlns:d="DAV:">'+paths.map(path=>'<d:response><d:href>'+path+'</d:href>'+
    '<d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>'+
    '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>').join('')+'</d:multistatus>'
  const client=davXmlClient(xml)
  const result=await client.listCollection('papers')
  assert.ok(result.ok)
  assert.deepEqual(result.entries.map(e=>e.name),['a.zip','sub','name & other.zip'])
  assert.equal((await client.listCollection('papers',true)).ok,false)
})

test('a pending migration survives an exhausted HEAD after a directory creation race',async()=>{
  const {sync,client,run,PreferencesUtil:p,ensureRemoteFolder}=fixture()
  sync.ensureRemoteFolder=ensureRemoteFolder
  p.getCloudRemoteDir=()=>'a'
  const Dav=client.constructor
  const previous=reply(200,'"x"')
  previous.legacyPartDigests=['part']
  sync.pendingMigrations.set(p.cloudTargetPrefix(),previous)
  const start=Dav.requestWindowStart,count=Dav.requestCount
  try{
    Dav.requestWindowStart=Date.now()
    Dav.requestCount=274
    client.getText=()=>{Dav.noteRequest();return reply(403)}
    let i=0
    client.listCollection=()=>{Dav.noteRequest();return ++i===2?{status:404,ok:false}:{status:207,ok:true}}
    client.makeCollection=()=>{Dav.noteRequest();return reply(405)}
    delete client.head
    const result=await run()
    assert.equal(Dav.requestCount,Dav.REQUEST_BUDGET)
    assert.equal(result.success,false)
    assert.equal(result.deferred,true)
    assert.equal(sync.pendingMigrations.get(p.cloudTargetPrefix()),previous)
    assert.match(result.message,/WebDAV.*请求/)
    Dav.requestCount=0
    client.head=()=>reply(503)
    const error=await run()
    assert.equal(error.success,false)
    assert.equal(error.deferred,false)
  }finally{
    Dav.requestWindowStart=start
    Dav.requestCount=count
  }
})

test('closing a mirror scan refreshes earlier finalized pairs and reports any remaining window boundaries',async()=>{
  for(const variant of ['missing','last-missing','stable','unsupported','large']){
    const count=variant==='large'?500:155
    const {run,sync,remote,receipts,client,Dav}=webDavMirrorFixture(count)
    let result,lost='',listed=0
    client.listCollection=path=>{
      Dav.noteRequest()
      listed++
      if(variant==='unsupported'||variant==='missing')return {ok:false,status:405}
      const entries=[]
      for(const [key,file] of remote){
        if(key.startsWith(path+'/'))entries.push({name:key.slice(path.length+1),isCollection:false,etag:file.tag})
      }
      return {ok:true,status:207,entries}
    }
    for(let i=0;i<25;i++){
      result=await run()
      if(!result.deferred)break
      const checked=[...sync.mirrorContinuation.get('dav|').finalized]
      if(!lost&&checked.length&&variant.endsWith('missing')){
        const key=variant==='missing'?checked[0]:checked.at(-1)
        lost=JSON.parse(key)[0].replace(/[^/]+$/,'metadata.json')
        assert.ok(remote.delete(lost))
      }
    }
    assert.ok(listed>0)
    assert.equal(result.deferred,false)
    assert.equal(result.success,!variant.endsWith('missing'))
    assert.equal(sync.mirrorContinuation.size,0)
    if(variant.endsWith('missing'))assert.ok(lost&&receipts.get('dav|'+lost).pending)
    else if(variant==='stable')assert.doesNotMatch(result.message,/分批核验/)
    else assert.match(result.message,/分批核验.*\d+ 组/)
  }
})

test('DAV property namespaces stay separate from undeclared legacy listings',async()=>{
  for(const [root,prefix] of [['xmlns:d="DAV:"','d:'],['xmlns="DAV:"',''],['','d:'],['','']]){
    const ns=prefix?'':' xmlns=""'
    const extra=root?'<collection'+ns+'/><x:collection xmlns:x="urn:other"/><D:collection\uFEFFextra/>':''
    const other=root?'<getetag'+ns+'>&quot;old&quot;</getetag>':''
    const xml=('<D:multistatus '+root+'><D:response><D:href>./2026-03-20T15:40:00.zip</D:href>'+
      '<D:propstat><D:prop><D:resourcetype>'+extra+'</D:resourcetype><D:getetag>&quot;live&quot;</D:getetag>'+
      other+'</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>')
      .replaceAll('<D:', '<'+prefix).replaceAll('</D:', '</'+prefix)
    const result=await davXmlClient(xml).listCollection('papers')
    assert.ok(result.ok)
    assert.deepEqual(result.entries.map(e=>[e.name,e.etag,e.isCollection]),[['2026-03-20T15:40:00.zip','"live"',false]])
  }
})

test('unqualified getetag cannot mask a revision change during the closing mirror window',async()=>{
  const {run,sync,remote,receipts,client,Dav}=webDavMirrorFixture(155)
  let result,changed='',before='',probes=0
  client.listCollection=async path=>{
    Dav.noteRequest()
    let xml='<d:multistatus xmlns:d="DAV:">'
    for(const [key,file] of remote){
      if(!key.startsWith(path+'/'))continue
      const extra=key===changed?'<getetag>'+before+'</getetag>':''
      xml+='<d:response><d:href>/dav/'+key+'</d:href><d:propstat><d:prop><d:getetag>'+file.tag+
        '</d:getetag>'+extra+'</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>'
    }
    return davXmlClient(xml+'</d:multistatus>').listCollection(path)
  }
  const head=client.head
  client.head=(path,c)=>{if(path===changed)probes++;return head(path,c)}
  for(let i=0;i<12;i++){
    result=await run()
    if(!result.deferred)break
    const earlier=sync.mirrorContinuation.get('dav|').finalized
    if(changed||!earlier.size)continue
    changed=JSON.parse([...earlier][0])[0].replace(/[^/]+$/,'metadata.json')
    before=remote.get(changed).tag
    remote.get(changed).tag='"changed"'
  }
  assert.ok(changed&&probes>0)
  assert.equal(result.success,false)
  assert.equal(result.deferred,false)
  assert.ok(receipts.get('dav|'+changed).pending)
})

test('server backoff during final DAV refresh stops all further requests and resumes on recovery',async()=>{
  for(const status of [429,503,409]){
    const {run,sync,remote,client,Dav}=webDavMirrorFixture(155)
    let result,at=0,limited=true
    client.listCollection=path=>{
      Dav.noteRequest()
      if(path==='category')return {ok:true,status:207,entries:[]}
      if(limited){
        if(!at)at=Dav.requestCount
        return {ok:false,status,entries:[]}
      }
      const entries=[]
      for(const [key,file] of remote){
        if(key.startsWith(path+'/'))entries.push({name:key.slice(path.length+1),isCollection:false,etag:file.tag})
      }
      return {ok:true,status:207,entries}
    }
    for(let i=0;i<12;i++){
      result=await run()
      if(at||!result.deferred)break
    }
    assert.ok(at)
    assert.equal(Dav.requestCount,at)
    assert.equal(result.deferred,true)
    assert.equal(result.success,false)
    assert.match(result.message,new RegExp('HTTP '+status))
    assert.ok(sync.mirrorContinuation.has('dav|'))
    limited=false
    const recovered=await run()
    assert.equal(recovered.success,true)
    assert.equal(recovered.deferred,false)
    assert.equal(sync.mirrorContinuation.size,0)
    assert.equal(remote.size,310)
  }
})

test('ZIP publication retries only a confirmed foreign public address and uses the scoped validator',async()=>{
  for(const mode of ['existing','merge','new','foreign-scoped','invalid','unbound']){
    const {sync,db,client,uploadItemZips,LibraryTransferService:lib}=fixture()
    const item={id:2,title:'same',year:2024,author:'A',dateModified:5}
    const base='meta2:["same","2024","a",""]',scoped='meta2:["same","2024","a","","origin:B"]'
    const occupied=await sync.itemZipName(base),own=await sync.itemZipName(scoped)
    const receipts=zipReceipts(db,client)
    const puts=[],gets=[]
    let bound=false,reservations=0,source=''
    db.queryAllLiteratureItems=()=>[item]
    db.queryAttachmentsByItemId=()=>[{id:'b',fileName:'b.pdf'}]
    Object.assign(sync,{buildItemZip:()=> 'cache/out.zip',readAllBytes:()=>bytes('B'),
      artifactKeys:(_,key)=>[key,base]})
    Object.assign(lib,{publicItemIdentity:()=>base,artifactIdentity:()=>bound?scoped:base,
      reserveArtifactAddress:()=>{reservations++;bound=mode!=='unbound';return bound?scoped:''},
      importLibraryFile:(_,ctx,compute,key)=>{
        if(mode==='invalid')return {success:false,zipIdentityMismatch:false}
        if(source===occupied||mode==='foreign-scoped')return {success:false,zipIdentityMismatch:true}
        return {success:key===scoped,attachments:0,pdfAttachmentReferences:mode==='merge'?0:1}
      }})
    client.head=path=>path===occupied?reply(200,'"A"'):path===own&&mode!=='new'?reply(200,'"B"'):null
    client.getBuffer=path=>{
      source=path
      gets.push(path)
      return path===occupied?reply(200,'"A"','A'):path===own&&mode!=='new'?reply(200,'"B"','B'):null
    }
    client.putBufferIfMatch=(path,body,tag)=>{puts.push([path,tag]);return reply(201,'"new"')}
    const publish=()=>uploadItemZips({cacheDir:'cache'},client)
    if(['foreign-scoped','invalid','unbound'].includes(mode))await assert.rejects(publish())
    else await publish()
    assert.equal(gets[0],occupied)
    assert.equal(reservations,mode==='invalid'?0:1)
    assert.deepEqual(puts,mode==='merge'?[[own,'"B"']]:mode==='new'?[[own,'']]:[])
    assert.equal(receipts.has('webdav|test|'+occupied),false)
    assert.equal(receipts.has('webdav|test|'+own),['existing','merge','new'].includes(mode))
  }
})

test('verified mirror receipts follow a citation address change without rewriting remote files',async()=>{
  const {sync,run,remote,receipts}=webDavMirrorFixture(1)
  let key='meta2:["same","2024","a",""]'
  sync.identityKeyFor=()=>key
  assert.ok((await run()).success)
  const files=[...remote.entries()]
  for(const next of ['meta2:["same","2024","a","","origin:B"]',key]){
    key=next
    const result=await run()
    assert.ok(result.success)
    assert.equal(result.changed,false)
    assert.deepEqual([...remote.entries()],files)
    assert.equal(receipts.size,2)
    for(const row of receipts.values())assert.equal(row.itemKey,key)
  }
})

test('partial retirement keeps the removed PDF owner until its guarded delete succeeds',async()=>{
  for(const count of [2,3])for(const status of [412,503])for(const legacy of [false,true]){
    const {db,client,items,remote,receipts,run}=webDavMirrorFixture(count,undefined,null,303,false,true)
    db.queryAttachmentsByItemId=id=>[{id:String(id),fileName:'same.pdf',fileSize:303,isPrimary:true}]
    db.queryCloudSyncObjectPaths=()=>[...receipts.keys()].sort()
    assert.ok((await run()).success)
    const [pdf,meta,...survivors]=remote.keys(),before=survivors.map(p=>[p,remote.get(p).tag])
    items.shift()
    // Older clients could remove the descriptor before a throttled PDF
    // DELETE. A new scan must also recover that partially retired pair.
    if(legacy){
      remote.delete(meta)
      receipts.delete('dav|'+meta)
    }
    const remove=client.deleteFileIfMatch,guards=[]
    client.deleteFileIfMatch=(path,tag,guard)=>{
      if(path===pdf){
        guards.push(guard)
        if(guards.length===1)return reply(status)
      }
      return remove(path,tag,guard)
    }
    const partial=await run()
    assert.equal(partial.success,false)
    assert.equal(partial.deferred,status===503)
    assert.ok(remote.has(pdf))
    assert.equal(remote.has(meta),!legacy&&status===503)
    assert.ok((await run()).success)
    assert.ok(!remote.has(pdf)&&!remote.has(meta))
    assert.equal(guards.length,2)
    for(const guard of guards)assert.match(guard,/\.pdf>.*metadata\.json>/)
    const stable=await run()
    assert.ok(stable.success&&!stable.changed)
    assert.deepEqual([...remote].map(([key,row])=>[key,row.tag]),before)
    assert.equal(receipts.size,before.length)
  }
})

test('many surviving scoped groups do not spend every request window probing retired bases',async()=>{
  const {run,client,Dav,items,remote,receipts,db}=webDavMirrorFixture(45,ids=>'category'+ids[0],null,303,false,true)
  db.queryCollectionIdsByArticleId=id=>[Math.floor((id-1)/3)]
  const finish=async()=>{
    for(let i=0;i<50;i++){
      const outcome=await run()
      if(!outcome.deferred){assert.ok(outcome.success);return}
    }
    assert.fail('scoped mirror did not advance')
  }
  await finish()
  const retired=new Set([...receipts].filter(([path])=>!path.includes('-')).map(([,row])=>row.itemId))
  assert.equal(retired.size,15)
  items.splice(0,items.length,...items.filter(item=>!retired.has(item.id)))
  await finish()
  assert.equal(remote.size,60)
  const previous=[...remote.entries()],budget=Dav.REQUEST_BUDGET
  let probes=0
  const get=client.getText
  client.getText=path=>{probes++;return get(path)}
  try{
    Dav.REQUEST_BUDGET=16
    await finish()
    assert.equal(probes,0)
    assert.deepEqual([...remote.entries()],previous)
  }finally{Dav.REQUEST_BUDGET=budget}
})

test('fresh mirror reuses surviving scoped folders and refuses edited scoped descriptors',async()=>{
  for(const count of [2,3])for(const mode of ['listing','unsupported','edited']){
    const {run,client,Dav,items,remote,receipts}=webDavMirrorFixture(count,undefined,null,303,false,true)
    assert.ok((await run()).success)
    items.shift()
    assert.ok((await run()).success)
    receipts.clear()
    if(mode==='unsupported')client.listCollection=()=>{Dav.noteRequest();return {status:405,ok:false}}
    if(mode==='edited'){
      const path=[...remote.keys()].find(p=>p.endsWith('/metadata.json'))
      remote.set(path,{tag:'"edited"',body:'{"changed":true}'})
    }
    const previous=[...remote.entries()]
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.equal(outcome.success,mode!=='edited')
      assert.equal(outcome.changed,false)
      assert.deepEqual([...remote.entries()],previous)
    }
    if(mode!=='edited')assert.equal(receipts.size,previous.length)
  }
})

test('prior mirror conflicts do not spend new windows probing untracked sibling paths',async()=>{
  for(const unsupported of [false,true]){
    const {sync,run,remote,receipts,db,client,Dav,payload}=webDavMirrorFixture(281,
      ids=>unsupported?'group':'group'+ids[0])
    db.queryCollectionIdsByArticleId=id=>[id]
    for(let i=1;i<=280;i++){
      const digest=await Sha256Compat.hashString(payload(i))
      const prefix=(unsupported?'group':'group'+i)+'/'+sync.visibleAttachmentFolder(digest,''+i,i)+'/'
      remote.set(prefix+i+'.pdf',{tag:'"pdf"',body:payload(i)})
      remote.set(prefix+'metadata.json',{tag:'"other"',body:'{"peer":1}'})
    }
    client.listCollection=()=>{
      Dav.noteRequest()
      return {ok:!unsupported,status:unsupported?405:207,entries:[]}
    }
    let outcome
    for(let window=0;window<12;window++){
      outcome=await run()
      if(!outcome.deferred)break
    }
    assert.equal(outcome.deferred,false)
    assert.equal(outcome.success,false)
    assert.equal(receipts.size,2)
    assert.ok([...remote.keys()].some(path=>path.endsWith('/281.pdf')))
    assert.equal([...remote.values()].filter(row=>row.tag==='"other"').length,280)
    assert.equal(sync.mirrorContinuation.size,0)
  }
})

test('mirror folder probes and MKCOL pause immediately on server backoff and resume',async()=>{
  for(const status of [429,503])for(const method of ['GET','PROPFIND','MKCOL','verify']){
    const {sync,run,remote,client,Dav,ensureFolderPath}=webDavMirrorFixture(3)
    sync.ensureFolderPath=ensureFolderPath
    const get=client.getText,list=client.listCollection
    let blockedAt=0
    const pause=()=>{Dav.noteRequest();blockedAt ||= Dav.requestCount;return reply(status)}
    client.getText=p=>p.endsWith('/')&&method==='GET'?pause():method==='PROPFIND'?reply(403):get(p)
    client.listCollection=(p,probe)=>probe?pause():list(p)
    client.makeCollection=()=>method==='MKCOL'?pause():reply(method==='verify'?405:201)
    const result=await run()
    assert.ok(blockedAt>0&&result.deferred&&!result.success)
    assert.equal(Dav.requestCount,blockedAt)
    assert.equal(remote.size,0)
    client.getText=get
    client.listCollection=list
    client.makeCollection=()=>reply(201)
    assert.ok((await run()).success)
    assert.equal(remote.size,6)
  }
})

test('a partial 207 cannot hide a scoped mirror, including a PDF without its descriptor',async()=>{
  for(const mode of ['missing','other-pdf','423','429','503']){
    const {run,client,items,remote,receipts,Dav}=webDavMirrorFixture(2,undefined,null,303,false,true)
    assert.ok((await run()).success)
    items.shift()
    assert.ok((await run()).success)
    receipts.clear()
    const [pdf,meta]=remote.keys(),list=client.listCollection
    const folder=pdf.slice(0,pdf.lastIndexOf('/')+1)
    if(mode==='missing'||mode==='other-pdf'){
      remote.delete(meta)
      if(mode==='other-pdf')remote.set(pdf,{tag:'"other"',body:'changed'})
    }else{
      const xml='<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/'+folder+
        '</d:href><d:status>HTTP/1.1 '+mode+' Failed</d:status></d:response></d:multistatus>'
      const listing=await davXmlClient(xml).listCollection('category')
      assert.ok(listing.ok&&listing.partial)
      assert.equal(listing.entries.length,0)
      client.listCollection=()=>{Dav.noteRequest();return listing}
    }
    const before=remote.get(pdf)
    let result=await run()
    if(mode==='429'||mode==='503'){
      assert.ok(result.deferred&&!result.success)
      assert.equal(Dav.requestCount,1)
      client.listCollection=list
      result=await run()
    }
    assert.equal(result.success,mode!=='other-pdf')
    assert.equal(result.changed,mode==='missing')
    assert.equal(remote.size,mode==='other-pdf'?1:2)
    assert.equal(remote.get(pdf),before)
    assert.equal(remote.has(meta),mode!=='other-pdf')
  }
})

test('a fresh peer with a public citation reuses its prior origin-specific mirror only after verification',async()=>{
  for(const mode of ['matching','unsupported','edited','partial','foreign']){
    const {run,sync,items,client,remote,receipts,edit}=webDavMirrorFixture(2,undefined,null,303,false,true,
      (id,aid,digest,edits)=>JSON.stringify({id,aid,digest,edits,origin:'source-'+id}))
    for(const item of items){
      item.title='Same'
      item.publicKey='meta2:["same","2024","a",""]'
      item.boundKey='meta2:["same","2024","a","","origin:source-'+item.id+'"]'
    }
    sync.identityKeyFor=item=>mode==='foreign'&&item.id===2?item.publicKey:item.boundKey
    assert.ok((await run()).success)
    if(mode==='foreign')items.pop()
    else {
      items.shift()
      assert.ok((await run()).success)
      sync.identityKeyFor=item=>item.publicKey
    }
    const before=[...remote.entries()]
    if(mode==='partial')remote.delete(before[1][0])
    receipts.clear()
    if(mode==='unsupported')client.listCollection=()=>({ok:false,status:405})
    if(mode==='edited')edit()
    for(let i=0;i<2;i++){
      const result=await run()
      assert.equal(result.success,mode!=='edited')
      assert.equal(result.changed,mode==='partial'&&i===0)
      if(mode==='partial')assert.deepEqual([...remote.keys()],before.map(([key])=>key))
      else assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,mode==='edited'?0:2)
    }
  }
})

test('a foreign public mirror never hides a recoverable base descriptor or PDF',async()=>{
  for(const mode of ['range','tracked','pdf-only','changed-pdf','changed-base']){
    // The competing owner must be verifiable, including for a PDF-only
    // recovery. Use the same one-item JSONL envelope as the actual export.
    const {run,items,remote,receipts,client,Dav}=await publicMirrorFixture(false,true)
    items.pop()
    for(const [key,row] of receipts)if(mode!=='tracked'||row.itemId===1)receipts.delete(key)
    const [pdf,meta,foreignPdf,foreignMeta]=remote.keys()
    if(mode==='pdf-only'||mode==='changed-pdf')remote.delete(meta)
    if(mode==='changed-pdf')remote.set(pdf,{tag:'"other"',body:'other file'})
    if(mode==='changed-base')remote.set(meta,{tag:'"changed"',body:'{"changed":true}'})
    const before=[...remote.entries()]
    let reads=0
    if(mode==='range'){
      const get=client.getText
      client.getText=path=>path===meta?reply(409):get(path)
      client.getBufferRange=(p,start,end,t,tag)=>{
        Dav.noteRequest()
        const obj=remote.get(p)
        assert.equal(p,meta)
        assert.equal(tag,obj.tag)
        const r=reply(206,obj.tag,obj.body.slice(start,end+1))
        r.headers['content-range']='bytes '+start+'-'+end+'/'+obj.body.length
        reads++
        return r
      }
    }
    const conflict=mode.startsWith('changed-')
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.equal(outcome.success,!conflict)
      assert.equal(outcome.changed,!i&&(mode==='pdf-only'||mode==='tracked'))
      if(conflict)assert.deepEqual([...remote.entries()],before)
      else {
        assert.equal(receipts.size,2)
        assert.equal(receipts.get('dav|'+pdf).itemId,1)
        assert.equal(receipts.get('dav|'+meta).itemId,1)
        assert.equal(remote.has(foreignPdf),mode!=='tracked')
        assert.equal(remote.has(foreignMeta),mode!=='tracked')
      }
    }
    if(mode==='range')assert.equal(reads,2)
  }
})

test('an untracked scoped mirror is reused regardless of another equal PDF sorting first',async()=>{
  for(const first of [true,false]){
    const {run,sync,items,remote,receipts}=webDavMirrorFixture(2,undefined,null,303,false,true)
    for(const item of items){
      item.title='Same'
      item.publicKey='meta2:["same","2024","a",""]'
      item.boundKey='meta2:["same","2024","a","","origin:source-'+item.id+'"]'
    }
    sync.identityKeyFor=item=>item.boundKey
    assert.ok((await run()).success)
    items.shift()
    assert.ok((await run()).success)
    const scoped=[...remote.entries()]
    receipts.clear()
    sync.identityKeyFor=item=>item.publicKey
    const title=first?'addon':'third'
    items.push({id:3,dateModified:9,title,publicKey:'meta2:["'+title+'","2024","a",""]',
      boundKey:'meta2:["'+title+'","2024","a","","origin:extra"]'})
    for(let i=0;i<3;i++){
      items.reverse()
      const outcome=await run()
      assert.ok(outcome.success)
      assert.equal(outcome.changed,i===0)
      assert.equal(remote.size,4)
      assert.equal(receipts.size,4)
      for(const [key,file] of scoped)assert.equal(remote.get(key),file)
    }
  }
})

test('failed base PDFs in many mirror groups cannot starve independent siblings or later groups',async()=>{
  const count=16
  const {run,items,remote,receipts,db,Dav,sync}=webDavMirrorFixture(2*count+1,
    ids=>'cat'+Math.floor((ids[0]-1)/2),null,303,false,true)
  db.queryCollectionIdsByArticleId=id=>[id]
  const last=items.pop()
  assert.ok((await run()).success)
  receipts.clear()
  items.push(last)
  for(const [path,file] of remote)if(path.endsWith('.pdf')&&!path.includes('-'))file.body='edited'
  const budget=Dav.REQUEST_BUDGET
  try{
    Dav.REQUEST_BUDGET=16
    let result
    for(let round=0;round<36;round++){
      result=await run()
      if(!result.deferred)break
      for(let j=0;j<2*count;j+=2)[items[j],items[j+1]]=[items[j+1],items[j]]
    }
    assert.equal(result.deferred,false)
    assert.equal(result.success,false)
    assert.equal(sync.mirrorContinuation.size,0)
    assert.equal(receipts.size,2*(count+1))
    assert.ok([...remote.keys()].some(path=>path.endsWith('/'+last.id+'.pdf')))
    assert.equal([...remote.values()].filter(file=>file.body==='edited').length,count)
  }finally{Dav.REQUEST_BUDGET=budget}
})

test('multiple scoped peers share a historical public mirror only with its matching owner',async()=>{
  for(const tracked of [true,false]){
    const {run,sync,items,remote,receipts}=webDavMirrorFixture(3,undefined,null,303,false,true)
    for(const item of items){
      item.title='Same'
      item.publicKey='meta2:["same","2024","a",""]'
      item.boundKey='meta2:["same","2024","a","","origin:source-'+item.id+'"]'
    }
    const third=items.pop()
    sync.identityKeyFor=item=>item.id===1?item.boundKey:item.publicKey
    assert.ok((await run()).success)
    const previous=[...remote.entries()]
    if(!tracked)receipts.clear()
    items.unshift(third)
    sync.identityKeyFor=item=>item.boundKey
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.ok(outcome.success)
      assert.equal(outcome.changed,!i)
      assert.equal(remote.size,6)
      assert.equal(receipts.size,6)
      for(const [key,file] of previous)assert.equal(remote.get(key),file)
    }
  }
})

async function publicMirrorFixture(large=false,keepReceipts=false){
  const localNotes=[],fileNames=new Map()
  const origin=id=>'aabbccdd-2222-3333-4444-'+String(id).padStart(12,'0')
  const fixture=webDavMirrorFixture(3,undefined,null,303,false,true,(id,aid,sha256)=>{
    const fileName=fileNames.get(id)??id+'.pdf'
    return [
      {recordType:'header',kind:'citeora-library',schemaVersion:2,exportedAt:100},
      {recordType:'item',origin:origin(id),item:{sourceId:id,item:{id,title:'Same',year:2024,author:'a'},
        tags:[],collectionIds:[],notes:large&&id===2?
          [{id:1,articleId:id,type:'item',dateAdded:55,dateModified:55,content:'x'.repeat(1048576)}]:id===2?localNotes:[],
        attachments:[{sha256,attachment:{id:aid,itemId:id,fileName,relativePath:'storage/'+aid+'/'+fileName,isPrimary:true},
          relativePath:'files/'+aid+'/'+fileName}]}},
      {recordType:'end',itemCount:1,attachmentCount:1}
    ].map(row=>JSON.stringify(row)).join('\n')+'\n'
  })
  const {items,sync,run,receipts,remote}=fixture
  for(const item of items){
    item.title='Same'
    item.origin=origin(item.id)
    item.publicKey='meta2:["same","2024","a",""]'
    item.boundKey='meta2:["same","2024","a","","origin:'+item.origin+'"]'
  }
  const third=items.pop()
  sync.identityKeyFor=item=>item.id===1?item.boundKey:item.publicKey
  assert.ok((await run()).success)
  if(!keepReceipts)receipts.clear()
  sync.identityKeyFor=item=>item.boundKey
  const [basePdf,baseMeta,publicPdf,publicMeta]=remote.keys()
  const suffix=(await Sha256Compat.hashString(items[1].boundKey)).slice(0,16)
  const scoped=path=>path.replace(/-[a-f0-9]{16}\//,'-'+suffix+'/')
  return {...fixture,third,basePdf,baseMeta,publicPdf,publicMeta,scoped,localNotes,fileNames}
}

test('a foreign public descriptor cannot block a different scoped mirror owner',async()=>{
  for(const mode of ['foreign','alias','unverified']){
    const {items,third,remote,receipts,db,run,publicMeta}=await publicMirrorFixture()
    items.pop()
    items.push(third)
    if(mode==='alias')db.itemBySyncOrigin=()=>third.id
    if(mode==='unverified')remote.get(publicMeta).body='{"origin":"unknown"}'
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.equal(outcome.success,mode==='foreign')
      assert.equal(outcome.changed,mode==='foreign'&&!i)
      assert.equal(remote.size,mode==='foreign'?6:4)
      assert.equal(receipts.size,mode==='foreign'?4:0)
      for(const [path,file] of before)assert.equal(remote.get(path),file)
    }
  }
})

test('a moved mirror pair supersedes both a carried assignment and an old receipt',async()=>{
  for(const interrupted of [false,true])for(const mode of ['complete','partial','changed','different-pdf']){
    const changed=mode==='changed'||mode==='different-pdf'
    const {run,client,remote,receipts,publicPdf,publicMeta,scoped}=await publicMirrorFixture()
    const head=client.head
    if(interrupted)client.head=path=>path===publicPdf?reply(429):head(path)
    const result=await run()
    assert.equal(result.deferred,interrupted)
    assert.equal(receipts.size,interrupted?2:4)
    client.head=head
    for(const path of [publicPdf,publicMeta]){
      const file=remote.get(path)
      remote.delete(path)
      remote.set(scoped(path),{body:file.body,tag:'"moved-'+file.tag.slice(1)})
    }
    if(mode==='changed')remote.get(scoped(publicMeta)).body='{"changed":true}'
    if(mode==='partial'||mode==='different-pdf')remote.delete(scoped(publicMeta))
    if(mode==='different-pdf')remote.get(scoped(publicPdf)).body='other'
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.equal(outcome.success,!changed)
      assert.equal(outcome.changed,mode==='partial'&&!i)
      for(const [path,file] of before)assert.equal(remote.get(path),file)
      assert.equal(remote.size,mode==='different-pdf'?3:4)
      if(!changed){
        assert.equal(receipts.size,4)
        assert.equal(receipts.get('dav|'+scoped(publicMeta)).itemId,2)
        assert.equal(receipts.has('dav|'+publicPdf),false)
      }
    }
  }
})

test('a public-key singleton prefers its verified scoped mirror to an occupied public path',async()=>{
  for(const supported of [true,false]){
    const {run,items,sync,client,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta,scoped,third}=await publicMirrorFixture()
    items.shift()
    sync.identityKeyFor=item=>item.publicKey
    remote.delete(basePdf)
    remote.delete(baseMeta)
    for(const path of [publicPdf,publicMeta]){
      const file=remote.get(path)
      remote.set(scoped(path),file)
      remote.set(path,{tag:'"other"',body:file.body.replace(items[0].origin,third.origin)})
    }
    if(!supported)client.listCollection=()=>({ok:false,status:405})
    const previous=[...remote.entries()]
    for(let i=0;i<2;i++){
      const result=await run()
      assert.ok(result.success&&!result.changed)
      assert.deepEqual([...remote.entries()],previous)
      assert.equal(receipts.size,2)
      assert.equal(receipts.get('dav|'+scoped(publicPdf)).itemId,2)
    }
  }
})

test('a short mirror claimant cannot truncate the comparison of a large public descriptor',async()=>{
  for(const first of [true,false]){
    const {run,items,third,remote,receipts,db,client,Dav,publicMeta}=await publicMirrorFixture(true)
    db.queryAttachmentsByItemId=id=>[{id:'new-'+id,fileName:id+'.pdf',fileSize:303,isPrimary:true}]
    const get=client.getText,raw=bytes(remote.get(publicMeta).body)
    const offsets=[]
    client.getText=path=>path===publicMeta?reply(409):get(path)
    client.getBufferRange=(p,start,end,t,tag)=>{
      Dav.noteRequest()
      assert.equal(p,publicMeta)
      assert.equal(tag,remote.get(publicMeta).tag)
      offsets.push(start)
      const part=reply(206,tag)
      part.body=raw.slice(start,end+1)
      part.headers['content-range']='bytes '+start+'-'+end+'/'+raw.byteLength
      return part
    }
    if(first)third.boundKey='meta2:["same","2024","a","","origin:00000000-0000-0000-0000-000000000003"]'
    items.push(third)
    const previous=[...remote.entries()]
    for(let i=0;i<2;i++){
      const result=await run()
      assert.ok(result.success)
      assert.equal(result.changed,!i)
      assert.equal(receipts.size,6)
      assert.equal(remote.size,6)
      assert.equal(receipts.get('dav|'+publicMeta).itemId,2)
      for(const [path,file] of previous)assert.equal(remote.get(path),file)
    }
    assert.equal(offsets.filter(offset=>offset===0).length,1)
  }
})

test('a complete public pair or neutral pair takes precedence over a scoped fragment across scans',async()=>{
  for(const key of ['boundKey','publicKey'])for(const mode of ['pdf','other-pdf','descriptor'])for(const base of [false,true]){
    const {run,items,sync,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta,scoped}=await publicMirrorFixture()
    items.shift()
    sync.identityKeyFor=item=>item[key]
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const path=mode==='descriptor'?publicMeta:publicPdf
    remote.set(scoped(path),{tag:'"fragment"',body:mode==='other-pdf'?'other':remote.get(path).body})
    if(base)for(const p of [publicPdf,publicMeta]){
      remote.set(p.replace(/-[a-f0-9]{16}\//,'/'),remote.get(p))
      remote.delete(p)
    }
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      const result=await run()
      assert.ok(result.success&&!result.changed)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,2)
      assert.equal(receipts.get('dav|'+(base?baseMeta:publicMeta)).itemId,2)
    }
  }
})

test('mirror receipt recovery follows moves between neutral, public and scoped addresses',async()=>{
  const locations=['base','public','scoped']
  for(const from of locations)for(const to of locations)if(from!==to)for(const clean of [true,false]){
    const {run,items,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta,scoped}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const path=(p,mode)=>mode==='base'?p.replace(/-[a-f0-9]{16}\//,'/'):mode==='scoped'?scoped(p):p
    const move=(prev,next)=>{
      for(const p of [publicPdf,publicMeta]){
        const old=path(p,prev),file=remote.get(old)
        remote.delete(old)
        remote.set(path(p,next),file)
      }
    }
    move('public',from)
    assert.ok((await run()).success)
    move(from,to)
    const before=[...remote.entries()]
    if(clean)receipts.clear()
    else if(to==='base'||from==='base'){
      const head=client.head
      client.head=p=>p===path(publicMeta,from)?reply(to==='base'?429:503):head(p)
      assert.ok((await run()).deferred)
      client.head=head
      assert.deepEqual([...remote.entries()],before)
    }
    for(let i=0;i<2;i++){
      const result=await run()
      assert.ok(result.success&&!result.changed)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,2)
      for(const p of [publicPdf,publicMeta])assert.equal(receipts.get('dav|'+path(p,to)).itemId,2)
    }
  }
})

test('mirror receipt recovery never republishes over a move with concurrent edits',async()=>{
  for(const direction of ['from-base','to-base'])for(const mode of ['edit','wrong-pdf','descriptor-only']){
    const {run,items,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const neutralPdf=publicPdf.replace(/-[a-f0-9]{16}\//,'/')
    const move=(from,to)=>{
      remote.set(to,remote.get(from))
      remote.delete(from)
    }
    if(direction==='from-base'){
      move(publicPdf,neutralPdf)
      move(publicMeta,baseMeta)
    }
    assert.ok((await run()).success)
    const [pdf,meta,oldPdf,oldMeta]=direction==='from-base'?
      [publicPdf,publicMeta,neutralPdf,baseMeta]:[neutralPdf,baseMeta,publicPdf,publicMeta]
    move(oldPdf,pdf)
    move(oldMeta,meta)
    if(mode==='edit')remote.get(meta).body=remote.get(meta).body.replace('Same','Edited')
    if(mode==='wrong-pdf')remote.get(pdf).body='bad-pdf'
    if(mode==='descriptor-only')remote.delete(pdf)
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      const result=await run()
      assert.equal(result.success,mode==='descriptor-only')
      assert.equal(result.changed,mode==='descriptor-only'&&!i)
      for(const [path,file] of before)assert.equal(remote.get(path),file)
      assert.equal(remote.size,2)
      assert.equal(receipts.size,2)
    }
  }
})

test('a singleton mirror leaves a verified foreign public pair untouched',async()=>{
  for(const key of ['boundKey','publicKey'])for(const base of [true,false]){
    const {run,items,third,remote,receipts,basePdf,baseMeta,sync}=await publicMirrorFixture()
    items.splice(0,2,third)
    sync.identityKeyFor=item=>item[key]
    if(!base){remote.delete(basePdf);remote.delete(baseMeta)}
    const before=[...remote.entries()]
    const suffix=(await Sha256Compat.hashString(third.boundKey)).slice(0,16)
    for(let i=0;i<2;i++){
      const result=await run()
      assert.ok(result.success)
      assert.equal(result.changed,!i)
      assert.equal(remote.size,before.length+2)
      for(const [path,file] of before)assert.equal(remote.get(path),file)
      assert.equal(receipts.size,2)
      for(const [path,row] of receipts){
        assert.ok(path.includes('-'+suffix+'/'))
        assert.equal(row.itemId,third.id)
      }
    }
  }
})

test('a foreign public owner cannot hide edits or a fragment in the neutral mirror',async()=>{
  for(const key of ['boundKey','publicKey'])for(const mode of ['edit','damaged','pdf','metadata','bad-pdf']){
    const {run,items,sync,remote,receipts,basePdf,baseMeta,client}=await publicMirrorFixture()
    items.pop()
    sync.identityKeyFor=item=>item[key]
    if(mode==='edit')remote.get(baseMeta).body=remote.get(baseMeta).body.replace('Same','Edited')
    if(mode==='damaged')remote.get(baseMeta).body='incomplete'
    if(mode==='pdf'||mode==='bad-pdf')remote.delete(baseMeta)
    if(mode==='bad-pdf')remote.get(basePdf).body='changed'
    if(mode==='metadata')remote.delete(basePdf)
    if(key==='publicKey')client.listCollection=()=>({ok:false,status:405})
    const before=[...remote.entries()],repair=mode==='pdf'||mode==='metadata'
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.equal(outcome.success,repair)
      assert.equal(outcome.changed,repair&&!i)
      for(const [path,file] of before)assert.equal(remote.get(path),file)
      assert.equal(remote.size,repair?4:before.length)
      assert.equal(receipts.size,repair?2:0)
      if(repair)for(const p of [basePdf,baseMeta])assert.equal(receipts.get('dav|'+p).itemId,1)
    }
  }
})

test('a scoped fragment cannot be completed past an edited descriptor of the same origin',async()=>{
  for(const base of [false,true])for(const pdf of [false,true]){
    const {run,items,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta,scoped}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const fragment=pdf?publicPdf:publicMeta
    remote.set(scoped(fragment),{...remote.get(fragment)})
    remote.get(publicMeta).body=remote.get(publicMeta).body.replace('Same','Edited')
    if(base)for(const p of [publicPdf,publicMeta]){
      remote.set(p.replace(/-[a-f0-9]{16}\//,'/'),remote.get(p))
      remote.delete(p)
    }
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.ok(!outcome.success&&!outcome.changed)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,0)
    }
  }
})

test('verified external neutral mirrors reserve their directory without blocking the other members',async()=>{
  for(const group of [false,true])for(const mode of ['base','both','alias','invalid','backoff']){
    const {run,items,third,sync,remote,receipts,db,client,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
    items.shift()
    if(!group)items.pop()
    items.push(third)
    if(!group)sync.identityKeyFor=item=>item.publicKey
    if(mode!=='both'){remote.delete(publicPdf);remote.delete(publicMeta)}
    if(mode==='alias')db.itemBySyncOrigin=()=>third.id
    if(mode==='invalid')remote.get(baseMeta).body='bad-json'
    const before=[...remote.entries()],valid=mode!=='invalid'&&mode!=='alias'
    if(mode==='backoff'){
      const get=client.getText
      client.getText=p=>p===baseMeta?reply(group?429:503):get(p)
      assert.ok((await run()).deferred)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,0)
      client.getText=get
    }
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.equal(outcome.success,valid)
      assert.equal(outcome.changed,valid&&!i)
      for(const [path,file] of before)assert.equal(remote.get(path),file)
      assert.equal(remote.size,valid?(group||mode==='both'?6:4):before.length)
      assert.equal(receipts.size,valid?items.length*2:0)
      assert.equal(receipts.has('dav|'+baseMeta),false)
      if(valid&&group&&mode==='both')assert.equal(receipts.get('dav|'+publicMeta).itemId,2)
    }
  }
})

test('a neutral PDF fragment stays with its later-sorting mirror owner across request windows',async()=>{
  for(const damaged of [false,true]){
    const {run,items,remote,receipts,basePdf,baseMeta,publicMeta,client}=await publicMirrorFixture()
    items[1].boundKey=items[1].boundKey.replace('aabbccdd','00000000')
    remote.delete(baseMeta)
    if(damaged)remote.get(basePdf).body='changed'
    const before=[...remote.entries()],head=client.head
    client.listCollection=()=>({ok:false,status:405})
    client.head=p=>p===basePdf?reply(429):head(p)
    assert.ok((await run()).deferred)
    assert.deepEqual([...remote.entries()],before)
    client.head=head
    for(let i=0;i<2;i++){
      items.reverse()
      const outcome=await run()
      assert.equal(outcome.success,!damaged)
      assert.equal(outcome.changed,!damaged&&!i)
      for(const [path,file] of before)assert.equal(remote.get(path),file)
      assert.equal(remote.size,damaged?3:4)
      assert.equal(receipts.get('dav|'+publicMeta).itemId,2)
      if(!damaged)assert.equal(receipts.get('dav|'+baseMeta).itemId,1)
    }
  }
})

test('a neutral fragment never hides a same-origin edit at the public address',async()=>{
  for(const key of ['boundKey','publicKey'])for(const fragment of ['pdf','metadata'])for(const mode of ['edit','unverified']){
    const {run,items,sync,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
    items.shift()
    sync.identityKeyFor=item=>item[key]
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const source=fragment==='pdf'?publicPdf:publicMeta
    remote.set(source.replace(/-[a-f0-9]{16}\//,'/'),{...remote.get(source)})
    const metadata=remote.get(publicMeta)
    if(mode==='edit'){
      const rows=metadata.body.trim().split('\n').map(JSON.parse)
      rows[1].item.notes.push({id:9,articleId:2,type:'item',dateAdded:55,dateModified:66,content:'peer-edit'})
      metadata.body=rows.map(row=>JSON.stringify(row)).join('\n')+'\n'
    }else metadata.body='invalid'
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.ok(!outcome.success&&!outcome.changed)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,0)
    }
  }
})

test('a neutral descriptor alone cannot displace a complete sibling in a collision group',async()=>{
  for(const key of ['boundKey','publicKey'])for(const scopedCopy of [false,true]){
    const {run,items,sync,third,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta,scoped}=await publicMirrorFixture()
    items.shift()
    items.push(third)
    sync.identityKeyFor=item=>item.id===2?item[key]:item.boundKey
    remote.delete(basePdf)
    remote.set(baseMeta,{...remote.get(publicMeta)})
    if(scopedCopy)for(const p of [publicPdf,publicMeta]){
      remote.set(scoped(p),remote.get(p))
      remote.delete(p)
    }
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      items.reverse()
      const outcome=await run()
      assert.ok(outcome.success)
      assert.equal(outcome.changed,!i)
      for(const [path,file] of before)assert.equal(remote.get(path),file)
      assert.equal(remote.size,5)
      assert.equal(receipts.size,4)
      assert.equal(receipts.has('dav|'+baseMeta),false)
      for(const p of [publicPdf,publicMeta])assert.equal(receipts.get('dav|'+(scopedCopy?scoped(p):p)).itemId,2)
    }
  }
})

test('a complete neutral mirror needs no access to a same-name public peer',async()=>{
  for(const key of ['boundKey','publicKey'])for(const status of [403,409])for(const fragment of [false,true]){
    const {run,items,sync,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta,client}=await publicMirrorFixture()
    items.pop()
    sync.identityKeyFor=item=>item[key]
    const peer=publicPdf.replace('2.pdf','1.pdf')
    remote.set(peer,remote.get(publicPdf))
    remote.delete(publicPdf)
    remote.get(publicMeta).body=remote.get(publicMeta).body.replaceAll('2.pdf','1.pdf')
    if(fragment){
      const suffix=(await Sha256Compat.hashString(items[0].boundKey)).slice(0,16)
      remote.set(basePdf.replace('/1.pdf','-'+suffix+'/1.pdf'),{...remote.get(basePdf)})
    }
    const get=client.getText,before=[...remote.entries()]
    let reads=0
    client.getText=p=>{
      if(p!==publicMeta)return get(p)
      reads++
      return reply(status)
    }
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.ok(outcome.success&&!outcome.changed)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,2)
      for(const p of [basePdf,baseMeta])assert.equal(receipts.get('dav|'+p).itemId,1)
    }
    assert.equal(reads,0)
  }
})

test('a complete public mirror survives an unrelated or unreadable neutral descriptor',async()=>{
  for(const key of ['boundKey','publicKey'])for(const mode of ['doi','unreadable','malformed','edited-public','partial-public','limited']){
    const {run,items,sync,remote,receipts,client,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
    items.shift()
    sync.identityKeyFor=item=>item[key]
    const rows=remote.get(baseMeta).body.trim().split('\n').map(JSON.parse)
    delete rows[1].origin
    rows[1].item.item.doi='10.1000/test'
    remote.get(baseMeta).body=mode==='malformed'?'invalid':rows.map(row=>JSON.stringify(row)).join('\n')+'\n'
    if(mode==='edited-public')remote.get(publicMeta).body=remote.get(publicMeta).body.replace('Same','Edited')
    if(mode==='partial-public')remote.delete(publicPdf)
    const get=client.getText,before=[...remote.entries()]
    if(mode==='unreadable'||mode==='limited'){
      client.getText=p=>p===baseMeta?reply(mode==='limited'?429:403):get(p)
      if(mode==='limited'){
        assert.ok((await run()).deferred)
        assert.equal(receipts.size,0)
        client.getText=get
      }
    }
    const valid=!mode.endsWith('-public')
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.equal(outcome.success,valid)
      assert.equal(outcome.changed,false)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,valid?2:0)
      if(valid)for(const p of [publicPdf,publicMeta])assert.equal(receipts.get('dav|'+p).itemId,2)
    }
  }
})

test('neutral PDF selection verifies content before discarding the healthy public choice',async()=>{
  for(const mode of ['healthy','damaged','both-damaged','changed-tag','range']){
    const {run,items,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta,Dav}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    const neutralPdf=publicPdf.replace(/-[a-f0-9]{16}\//,'/')
    remote.set(neutralPdf,{...remote.get(publicPdf)})
    remote.set(baseMeta,{...remote.get(publicMeta)})
    if(mode==='damaged'||mode==='both-damaged'||mode==='range')remote.get(neutralPdf).body='bad-pdf'
    if(mode==='both-damaged')remote.get(publicPdf).body='bad-pdf'
    const get=client.getBuffer,offsets=[]
    let reads=0
    client.getBuffer=p=>{
      if(p!==neutralPdf)return get(p)
      reads++
      if(mode==='range')return reply(409)
      const result=get(p)
      if(mode==='changed-tag'&&reads===1)remote.set(p,{body:'changed',tag:'"replacement"'})
      return result
    }
    if(mode==='range')client.getBufferRange=(p,start,end,t,tag)=>{
      Dav.noteRequest()
      assert.equal(p,neutralPdf)
      offsets.push(start)
      if(offsets.length===2)return reply(503)
      const raw=bytes(remote.get(p).body)
      const part=reply(206,tag)
      part.body=raw.slice(start,end+1)
      part.headers['content-range']='bytes '+start+'-'+end+'/'+raw.byteLength
      return part
    }
    if(mode==='range'){
      assert.ok((await run()).deferred)
      assert.equal(receipts.size,0)
    }
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      const outcome=await run()
      const valid=mode!=='both-damaged'&&(mode!=='changed-tag'||i===1)
      assert.equal(outcome.success,valid,mode+' pass '+i)
      assert.equal(outcome.changed,false)
      assert.equal(remote.size,4)
      if(mode!=='changed-tag')assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,valid?2:0)
      if(valid)assert.equal(receipts.get('dav|'+(mode==='healthy'?neutralPdf:publicPdf)).itemId,2)
    }
    if(mode==='healthy')assert.equal(reads,1)
    if(mode==='range')assert.deepEqual(offsets,[0,1,1])
  }
})

function mirrorNote(content){
  return {id:9,articleId:2,type:'item',dateAdded:55,dateModified:66,content}
}

function mirrorPeerEdit(body){
  const rows=body.trim().split('\n').map(JSON.parse)
  rows[1].item.notes.push(mirrorNote('peer edit'))
  return rows.map(row=>JSON.stringify(row)).join('\n')+'\n'
}

async function seedMixedMirrorReceipt(alt,name,aid){
  const x=await publicMirrorFixture()
  x.items.shift()
  x.remote.clear()
  x.fileNames.set(2,name)
  x.db.queryAttachmentsByItemId=()=>[{id:aid,fileName:name,fileSize:303,isPrimary:true}]
  x.sync.identityKeyFor=item=>item.publicKey
  assert.ok((await x.run()).success)
  const [pdf,meta]=x.remote.keys(),origin=x.items[0].origin
  const hash=(await Sha256Compat.hashString(x.items[0].boundKey.replace(origin,alt))).slice(0,16)
  const path=p=>p.replace(/\/([a-f0-9]{16})\//,'/$1-'+hash+'/')
  for(const p of [pdf,meta]){
    const file=x.remote.get(p)
    x.remote.delete(p)
    x.remote.set(path(p),{tag:file.tag,body:file.body.replace(origin,alt)})
  }
  x.receipts.clear()
  assert.ok((await x.run()).success)
  return {...x,pdf:path(pdf),meta:path(meta)}
}

test('old mixed UUID receipts never displace a renamed live attachment on a HEAD-only server',async()=>{
  const old=await seedMixedMirrorReceipt('AaBbCcDd-2222-3333-4444-000000000002','2.pdf','2')
  for(const aid of ['new-2','2'])for(const peer of [false,true]){
    const {run,client,remote,receipts,meta,db,Dav}=await seedMixedMirrorReceipt('aaBBccdd-2222-3333-4444-000000000002','renamed-2.pdf',aid)
    receipts.clear()
    for(const [p,f] of old.receipts)receipts.set(p,{...f})
    const head=client.head
    client.head=p=>receipts.has('dav|'+meta)&&[old.meta,old.pdf].includes(p)?reply(403):head(p)
    assert.ok(!(await run()).success)
    assert.equal(receipts.size,4)
    client.head=head
    client.listCollection=()=>{Dav.noteRequest();return {ok:false,status:405}}
    if(peer){
      remote.set(meta,{tag:'"peer"',body:mirrorPeerEdit(remote.get(meta).body)})
      db.queryCloudSyncObjectPaths=()=>[...receipts.keys()].reverse()
    }
    const before=[...remote.entries()]
    for(let i=0;i<2;++i){
      const result=await run()
      assert.equal(result.success,!peer)
      assert.equal(result.changed,false)
      assert.deepEqual([...remote.entries()],before)
      assert.ok(receipts.has('dav|'+meta))
      if(!peer)assert.equal(receipts.size,2)
    }
  }
})

test('reverting a rename still uses the live mixed UUID folder after interrupted retirement',async()=>{
  const old=await seedMixedMirrorReceipt('AaBbCcDd-2222-3333-4444-000000000002','2.pdf','2')
  for(const listing of [true,false])for(const edited of [false,true]){
    const {run,client,db,remote,receipts,meta,pdf,fileNames,items,Dav}=
      await seedMixedMirrorReceipt('aaBBccdd-2222-3333-4444-000000000002','renamed-2.pdf','2')
    db.queryCloudSyncObjectPaths=()=>[...receipts.keys()].sort()
    receipts.clear()
    for(const [path,row] of old.receipts)receipts.set(path,{...row})
    const head=client.head
    client.head=p=>receipts.has('dav|'+meta)&&[old.meta,old.pdf].includes(p)?reply(403):head(p)
    assert.ok(!(await run()).success)
    assert.equal(receipts.size,4)
    client.head=head
    if(!listing)client.listCollection=()=>{Dav.noteRequest();return {ok:false,status:405}}
    fileNames.set(2,'2.pdf')
    items[0].dateModified++
    db.queryAttachmentsByItemId=()=>[{id:'2',fileName:'2.pdf',fileSize:303,isPrimary:true}]
    if(edited)remote.set(meta,{tag:'"peer"',body:mirrorPeerEdit(remote.get(meta).body)})
    const before=[...remote.entries()]
    for(let i=0;i<2;++i){
      const result=await run()
      assert.equal(result.success,!edited)
      assert.equal(result.changed,!edited&&!i)
      assert.equal(remote.size,2)
      assert.ok(remote.has(meta))
      if(edited)assert.deepEqual([...remote.entries()],before)
      else{
        assert.ok(remote.has(pdf.replace('renamed-2.pdf','2.pdf')))
        assert.equal(receipts.size,2)
      }
    }
  }
})

test('equally ranked mixed UUID receipts resume remote probing across small windows',async()=>{
  const {run,items,Dav,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
  items.shift()
  remote.delete(basePdf)
  remote.delete(baseMeta)
  const origin=items[0].origin,alternatives=[]
  for(let i=1;i<=21;i++){
    const alt=origin.slice(0,8).split('').map((ch,j)=>(i>>j)&1?ch.toUpperCase():ch).join('')+origin.slice(8)
    const hash=(await Sha256Compat.hashString(items[0].boundKey.replace(origin,alt))).slice(0,16)
    alternatives.push({hash,alt})
  }
  alternatives.sort((a,b)=>a.hash.localeCompare(b.hash))
  const live=alternatives.pop()
  const path=(p,hash)=>p.replace(/-[a-f0-9]{16}\//,'-'+hash+'/')
  for(const p of [publicPdf,publicMeta]){
    const file=remote.get(p)
    remote.delete(p)
    remote.set(path(p,live.hash),{...file,body:file.body.replace(origin,live.alt)})
  }
  assert.ok((await run()).success)
  const before=[...remote.entries()]
  const active=new Map(receipts)
  receipts.clear()
  for(const {hash}of alternatives)for(const p of [publicPdf,publicMeta]){
    receipts.set('dav|'+path(p,hash),{...active.get('dav|'+path(p,live.hash))})
  }
  for(const [key,row] of active)receipts.set(key,row)
  client.listCollection=()=>{Dav.noteRequest();return {ok:false,status:405}}
  Dav.REQUEST_BUDGET=16
  for(let i=0;i<16;++i){
    const result=await run()
    assert.equal(result.changed,false)
    assert.deepEqual([...remote.entries()],before)
    if(!result.deferred){
      assert.ok(result.success)
      assert.equal(receipts.size,2)
      return
    }
  }
  assert.fail('mixed UUID resolution restarted from the first stale receipt')
})

test('retiring a PDF protects peer notes after the metadata receipt write failed, even after restart',async()=>{
  for(const restart of [true,false]){
    const a=await publicMirrorFixture()
    a.remote.clear()
    a.items.shift()
    const upsert=a.db.upsertCloudSyncObject
    a.db.upsertCloudSyncObject=(p,...args)=>{
      if(p.endsWith('metadata.json'))throw new Error('simulated unavailable db')
      return upsert(p,...args)
    }
    assert.ok(!(await a.run()).success)
    assert.equal(a.remote.size,2)
    assert.equal(a.receipts.size,1)
    const [pdf,meta]=a.remote.keys()
    const b=restart?await publicMirrorFixture():a
    if(restart)for(const key of ['remote','receipts']){
      b[key].clear()
      for(const [p,f] of a[key])b[key].set(p,{...f})
    }
    b.items.length=0
    b.remote.set(meta,{tag:'"peer"',body:mirrorPeerEdit(b.remote.get(meta).body)})
    const before=[...b.remote.entries()]
    for(let i=0;i<2;i++){
      const result=await b.run()
      assert.ok(!result.success&&!result.changed)
      assert.deepEqual([...b.remote.entries()],before)
      assert.ok(b.receipts.has('dav|'+pdf))
    }
    b.remote.delete(meta)
    assert.ok((await b.run()).success)
    assert.equal(b.remote.size,0)
    assert.equal(b.receipts.size,0)
  }
})

function bracketRetirementServer(client,remote,Dav){
  const head=client.head
  client.head=(path,condition)=>{
    if(!condition||!condition.includes('"[rev-2]"'))return head(path,condition)
    const meta=path.replace(/[^/]+$/,'metadata.json')
    const prefix='<'+client.buildUrl(meta)+'> (["[rev-2]"]'
    if(condition===prefix+' Not ["[rev-2]"])'||remote.get(meta)?.tag!=='"[rev-2]"'){
      Dav.noteRequest()
      return reply(412)
    }
    assert.equal(condition,prefix+')')
    return head(path)
  }
}

test('a bracketed descriptor ETag guards PDF retirement in either receipt order',async()=>{
  for(const mode of ['normal','reverse','denied','defer']){
    const {run,client,db,items,remote,receipts,Dav}=webDavMirrorFixture(1)
    const put=client.putTextIfMatch,remove=client.deleteFileIfMatch
    client.putTextIfMatch=(path,...args)=>{
      const r=put(path,...args)
      if(path.endsWith('metadata.json'))remote.get(path).tag=r.headers.etag='"[rev-2]"'
      return r
    }
    if(mode==='reverse')db.queryCloudSyncObjectPaths=()=>[...receipts.keys()].reverse()
    assert.ok((await run()).success)
    const [pdf,meta]=remote.keys(),order=[]
    bracketRetirementServer(client,remote,Dav)
    items.length=0
    client.deleteFileIfMatch=(p,tag,...args)=>{
      order.push(p)
      if(p===meta)assert.equal(tag,'"[rev-2]"')
      if(p===pdf){
        assert.equal(args[0],'<'+client.buildUrl(meta)+'> (["[rev-2]"])')
        if(order.length===1&&['defer','denied'].includes(mode)){
          Dav.noteRequest()
          return reply(mode==='defer'?503:412)
        }
      }
      return remove(p,tag,...args)
    }
    if(['defer','denied'].includes(mode)){
      const blocked=await run()
      assert.ok(!blocked.success&&!blocked.changed)
      assert.equal(blocked.deferred,mode==='defer')
      assert.equal(remote.size,2)
      assert.deepEqual(order,[pdf])
    }
    const result=await run()
    assert.ok(result.success&&result.changed,mode)
    assert.deepEqual(order.slice(-2),[pdf,meta])
    assert.equal(remote.size,0)
    assert.equal(receipts.size,0)
  }
})

test('a bracketed descriptor can never leave an unguarded PDF DELETE between peer edits',async()=>{
  for(const mode of ['edit','ignored','unsupported','malformed','pause','stable']){
    const {run,client,items,remote,receipts,db,Dav}=await publicMirrorFixture()
    remote.clear()
    items.shift()
    assert.ok((await run()).success)
    const [pdf,meta]=remote.keys(),body=remote.get(meta).body
    remote.get(meta).tag=receipts.get('dav|'+meta).etag='"[rev-2]"'
    db.queryCloudSyncObjectPaths=()=>[...receipts.keys()].reverse()
    items.length=0
    const guard='<'+client.buildUrl(meta)+'> (["[rev-2]"])'
    const head=client.head,probes=[],deletes=[]
    client.head=(path,condition)=>{
      if(!condition)return head(path)
      probes.push(condition)
      Dav.noteRequest()
      if(mode==='pause')return reply(429)
      if(mode==='ignored')return reply(200,remote.get(pdf).tag)
      if(mode==='unsupported')return reply(400)
      if(mode==='malformed'||condition.includes(' Not '))return reply(412)
      assert.equal(condition,guard)
      return reply(200,remote.get(pdf).tag)
    }
    delete client.deleteFileIfMatch
    client.requestWithExtraHeader=(method,path,type,data,timeout,headers)=>{
      Dav.noteRequest()
      assert.equal(method,'DELETE')
      deletes.push(path)
      if(path===pdf&&mode==='edit')remote.set(meta,{body:mirrorPeerEdit(body),tag:'"peer"'})
      if(path===pdf){
        assert.equal(headers.If,guard)
        if(remote.get(meta)?.tag!=='"[rev-2]"')return reply(412)
      }
      if(remote.get(path)?.tag!==headers['If-Match'])return reply(412)
      remote.delete(path)
      return reply(204)
    }
    const result=await run()
    assert.equal(result.success,mode==='stable',mode)
    assert.equal(result.deferred,mode==='pause',mode)
    assert.equal(result.changed,mode==='stable',mode)
    assert.equal(remote.size,mode==='stable'?0:2,mode)
    assert.equal(receipts.size,remote.size)
    assert.equal(probes[0],'<'+client.buildUrl(meta)+'> (["[rev-2]"] Not ["[rev-2]"])')
    if(mode==='stable')assert.deepEqual(deletes,[pdf,meta])
    else if(mode==='edit')assert.ok(remote.get(meta).body.includes('peer edit'))
    else assert.deepEqual(deletes,[])
  }
})

test('legacy receipt checks stay within the window when retiring bracketed metadata',async()=>{
  const {run,client,db,items,remote,receipts,Dav}=webDavMirrorFixture(8)
  const put=client.putTextIfMatch
  client.putTextIfMatch=(path,...args)=>{
    const r=put(path,...args)
    if(path.endsWith('metadata.json'))remote.get(path).tag=r.headers.etag='"[rev-2]"'
    return r
  }
  assert.ok((await run()).success)
  for(const [path,row] of receipts){
    if(path.endsWith('metadata.json'))row.sha256=row.sha256.split(':')[0]
    else row.etag=''
  }
  items.length=0
  Dav.REQUEST_BUDGET=17
  bracketRetirementServer(client,remote,Dav)
  db.queryCloudSyncObjectPaths=()=>[...receipts.keys()].sort((a,b)=>a.endsWith('metadata.json')-b.endsWith('metadata.json'))
  for(let i=0;i<16;i++){
    const result=await run()
    if(result.deferred)continue
    assert.ok(result.success)
    assert.equal(remote.size,0)
    assert.equal(receipts.size,0)
    return
  }
  assert.fail('legacy descriptor validation did not resume')
})

test('neutral descriptor edits between GET and HEAD remain visible with weak or missing validators',async()=>{
  for(const [before,after] of [['W/"old"','"peer"'],['"old"','W/"peer"'],['','"peer"'],['W/"old"','W/"old"'],['','']]){
    for(const tracked of [false,true]){
      const {run,items,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
      items.shift()
      remote.delete(basePdf)
      if(tracked){
        remote.delete(baseMeta)
        assert.ok((await run()).success)
      }
      remote.set(baseMeta,{...remote.get(publicMeta),tag:before})
      const neutral=publicPdf.replace(/-[a-f0-9]{16}\//,'/')
      remote.set(neutral,{...remote.get(publicPdf),tag:'"pdf"'})
      const head=client.head
      let changed=false
      client.head=path=>{
        if(!changed&&path===baseMeta){
          changed=true
          remote.set(baseMeta,{body:mirrorPeerEdit(remote.get(baseMeta).body),tag:after})
        }
        return head(path)
      }
      for(let i=0;i<2;i++){
        const result=await run()
        assert.ok(changed&&!result.success&&!result.changed,[before,after,tracked,i].join('/'))
        assert.equal(remote.size,4)
        assert.ok(remote.get(baseMeta).body.includes('peer edit'))
        assert.equal(receipts.size,tracked?2:0)
      }
    }
  }
})

test('failed repeat reads of a neutral descriptor cannot approve a local edit from stale bytes',async()=>{
  for(const status of [403,409,500,503,404])for(const tag of ['','W/"neutral"']){
    const {run,items,remote,client,localNotes,basePdf,baseMeta,publicPdf,publicMeta,Dav}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    assert.ok((await run()).success)
    remote.set(baseMeta,{...remote.get(publicMeta),tag})
    remote.set(publicPdf.replace(/-[a-f0-9]{16}\//,'/'),{...remote.get(publicPdf),tag:'"pdf"'})
    localNotes.push(mirrorNote('local edit'))
    items[0].dateModified++
    const head=client.head,get=client.getText,original=remote.get(publicMeta)
    let reads=0,edited=false
    client.getText=path=>{
      if(path===baseMeta&&++reads===2){
        Dav.noteRequest()
        return status===404?null:reply(status)
      }
      return get(path)
    }
    client.head=(path,c)=>{
      if(!edited&&path===baseMeta){
        edited=true
        remote.set(baseMeta,{body:mirrorPeerEdit(remote.get(baseMeta).body),tag})
      }
      return head(path,c)
    }
    for(let i=0;i<2;i++){
      const result=await run()
      assert.ok(!result.success&&!result.changed)
      assert.equal(result.deferred,status===503&&!i)
      assert.ok(reads>=2&&remote.get(baseMeta).body.includes('peer edit'))
      assert.equal(remote.get(publicMeta),original)
    }
  }
})

test('a neutral mirror catching up with later public edits advances its baseline without hiding peer notes',async()=>{
  for(const mode of ['same','upper','returned']){
    const {run,items,remote,basePdf,baseMeta,publicMeta,localNotes}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.set(baseMeta,{...remote.get(publicMeta),tag:'"neutral"'})
    assert.ok((await run()).success)
    for(let i=0;i<4;i++){
      if(i===1&&mode==='returned')remote.delete(baseMeta)
      else if(i===1||i===2){
        const prior=remote.get(publicMeta).body
        const origin=items[0].origin
        const body=mode==='upper'?prior.replace(origin,origin.toUpperCase()):prior
        remote.set(baseMeta,{tag:'"neutral-'+i+'"',body})
      }
      const peer=remote.get(baseMeta)
      localNotes.splice(0,localNotes.length,mirrorNote('local edit '+i))
      items[0].dateModified++
      const result=await run()
      assert.ok(result.success&&result.changed,mode+' edit '+i)
      assert.equal(remote.get(baseMeta),peer)
      assert.ok(remote.get(publicMeta).body.includes('local edit '+i))
      const repeat=await run()
      assert.ok(repeat.success&&!repeat.changed)
    }
    remote.set(baseMeta,{body:mirrorPeerEdit(remote.get(publicMeta).body),tag:'"peer"'})
    const before=[...remote.entries()],conflict=await run()
    assert.ok(!conflict.success&&!conflict.changed)
    assert.deepEqual([...remote.entries()],before)
  }
})

test('a neutral descriptor changing between GET and HEAD blocks alternate receipts in the same scan',async()=>{
  for(const mode of ['public','fragment','tracked','group']){
    const {run,items,third,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta,scoped}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    if(mode==='tracked')assert.ok((await run()).success)
    const tracked=[...receipts.entries()]
    remote.set(baseMeta,{...remote.get(publicMeta),tag:'"neutral"'})
    if(mode!=='fragment')remote.set(publicPdf.replace(/-[a-f0-9]{16}\//,'/'),{...remote.get(publicPdf)})
    if(mode==='group'){
      items.push(third)
      for(const path of [publicPdf,publicMeta]){
        remote.set(scoped(path),remote.get(path))
        remote.delete(path)
      }
    }
    const head=client.head
    let updated=false
    client.head=(path,...args)=>{
      if(!updated&&path===baseMeta){
        updated=true
        remote.set(baseMeta,{body:mirrorPeerEdit(remote.get(baseMeta).body),tag:'"peer"'})
      }
      return head(path,...args)
    }
    for(let i=0;i<2;i++){
      const result=await run()
      assert.ok(updated,mode)
      assert.ok(!result.success&&!result.changed,mode)
      assert.deepEqual([...receipts.entries()],tracked)
      assert.ok(remote.get(baseMeta).body.includes('peer edit'))
    }
  }
})

test('mixed UUID folders keep renamed and pending same-byte attachments through replacement',async()=>{
  for(const rename of [false,true])for(const pending of [false,true])for(const edit of [false,true]){
    const {db,sync,run,items,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta,fileNames}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const origin=items[0].origin,alternate=origin.replace('aabbccdd','AaBbCcDd')
    const hash=(await Sha256Compat.hashString(items[0].boundKey.replace(origin,alternate))).slice(0,16)
    const destination=p=>p.replace(/-[a-f0-9]{16}\//,'-'+hash+'/')
    for(const p of [publicPdf,publicMeta]){
      const file=remote.get(p)
      remote.delete(p)
      remote.set(destination(p),{...file,body:file.body.replace(origin,alternate)})
    }
    sync.identityKeyFor=item=>item.publicKey
    assert.ok((await run()).success)
    const pdf=destination(publicPdf),metadata=destination(publicMeta)
    if(pending){
      // Reproduce the separate confirmed and pending receipt queries.
      const current=db.isCloudSyncObjectCurrent
      db.queryZipReceipt=(key,unconfirmed=false)=>{
        const receipt=receipts.get(key)
        return receipt&&!!receipt.pending===unconfirmed?receipt:null
      }
      db.isCloudSyncObjectCurrent=(key,...args)=>!receipts.get(key)?.pending&&current(key,...args)
      const head=client.head
      let probes=0
      client.head=(p,...args)=>p===pdf&&++probes===3?reply(403):head(p,...args)
      assert.equal((await run()).success,false)
      assert.ok(receipts.get('dav|'+pdf).pending)
      client.head=head
    }
    const name=rename?'renamed-2.pdf':'2.pdf'
    fileNames.set(2,name)
    db.queryAttachmentsByItemId=id=>[{id:'new-'+id,fileName:name,fileSize:303,isPrimary:true}]
    client.listCollection=()=>({ok:false,status:405})
    if(edit)remote.set(metadata,{body:mirrorPeerEdit(remote.get(metadata).body),tag:'"peer"'})
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      const result=await run()
      assert.equal(result.success,!edit)
      assert.equal(remote.size,2)
      assert.equal(receipts.size,2)
      if(edit){
        assert.ok(!result.changed)
        assert.deepEqual([...remote.entries()],before)
      }else{
        assert.ok(remote.has(pdf.replace(/2\.pdf$/,name)))
        assert.ok(remote.get(metadata).body.includes(name))
        for(const row of receipts.values())assert.equal(row.attachmentId,'new-2')
      }
    }
  }
})

test('retirement protects the previous PDF if a verified descriptor changes before DELETE',async()=>{
  for(const timing of ['before','during']){
    const {run,items,remote,client,receipts}=webDavMirrorFixture(1)
    assert.ok((await run()).success)
    items.length=0
    const [pdf,meta]=remote.keys(),tag=remote.get(meta).tag
    const edit=()=>remote.set(meta,{tag:'"other"',body:'peer edit'})
    if(timing==='before')edit()
    const remove=client.deleteFileIfMatch
    let protectedDelete=false
    client.deleteFileIfMatch=(path,etag,condition)=>{
      if(path===pdf&&timing==='during'){
        edit()
        protectedDelete=condition===client.taggedFileCondition(meta,tag)
        if(protectedDelete)return reply(412)
      }
      return remove(path,etag,condition)
    }
    const result=await run()
    assert.equal(protectedDelete,timing==='during')
    assert.ok(!result.success&&!result.changed)
    assert.ok(remote.has(pdf))
    assert.equal(remote.get(meta).body,'peer edit')
    assert.equal(receipts.size,2)
  }
})

test('legacy mirror receipts must verify the actual descriptor before acknowledgment, edit or retirement',async()=>{
  for(const retire of [false,true])for(const valid of [false,true])for(const metadataFirst of [true,false]){
    const {run,items,sync,scoped,basePdf,baseMeta,publicPdf,publicMeta,remote,receipts,localNotes}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.set(baseMeta,{...remote.get(publicMeta)})
    for(const p of [publicPdf,publicMeta]){
      remote.set(scoped(p),remote.get(p))
      remote.delete(p)
    }
    // Historical receipts could use the neutral digest for a different
    // scoped descriptor whose server happened to issue the same tag.
    const address=scoped(publicMeta),pdf=scoped(publicPdf),md=remote.get(baseMeta).body
    if(!valid)remote.get(address).body=mirrorPeerEdit(md)
    const row={itemId:2,itemKey:items[0].boundKey,attachmentId:'2'}
    for(const p of metadataFirst?[address,pdf]:[pdf,address]){
      const sha256=p===address?await Sha256Compat.hashString(md)+await sync.mirrorMetadataSuffix(md):
        await Sha256Compat.hashString(remote.get(p).body)
      receipts.set('dav|'+p,{...row,sha256,etag:remote.get(p).tag})
    }
    if(retire)items.length=0
    const before=[...remote.entries()]
    for(let i=0;i<2;++i){
      if(i&&!retire){
        localNotes.push(mirrorNote('local edit'))
        items[0].dateModified++
      }
      const result=await run()
      assert.equal(result.success,valid)
      assert.equal(result.changed,valid&&(retire?i===0:i===1))
      if(!valid){
        assert.deepEqual([...remote.entries()],before)
        assert.ok(remote.get(address).body.includes('peer edit'))
      }else if(retire){
        assert.ok(!remote.has(address)&&!remote.has(pdf))
        assert.equal(receipts.size,0)
      }else{
        assert.ok(receipts.get('dav|'+address).sha256.includes(':dav2:'))
        assert.equal(remote.get(address).body.includes('local edit'),i===1)
      }
    }
  }
})

test('an unchanged neutral mirror baseline permits local notes but a new peer edit stays a conflict',async()=>{
  for(const mode of ['fragment','bad-pdf','later-copy','legacy','legacy-case']){
    const {run,items,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta,localNotes}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    if(mode==='later-copy')assert.ok((await run()).success)
    remote.set(baseMeta,{...remote.get(publicMeta),tag:'"neutral"'})
    if(mode==='legacy-case'){
      const neutral=remote.get(baseMeta)
      neutral.body=neutral.body.replace(items[0].origin,items[0].origin.toUpperCase())
    }
    if(mode==='bad-pdf')remote.set(publicPdf.replace(/-[a-f0-9]{16}\//,'/'),{body:'damaged',tag:'"bad"'})
    assert.ok((await run()).success)
    assert.ok(receipts.has('dav|'+publicMeta))
    if(mode.startsWith('legacy')){
      const receipt=receipts.get('dav|'+publicMeta),parts=receipt.sha256.split(':')
      receipt.sha256=parts[0]+':'+parts.at(-1)
    }
    const original=remote.get(baseMeta)
    for(let i=0;i<2;i++){
      const text='local edit '+i
      localNotes.splice(0,localNotes.length,mirrorNote(text))
      items[0].dateModified++
      const result=await run()
      assert.ok(result.success&&result.changed,mode)
      assert.equal(remote.get(baseMeta),original)
      assert.ok(remote.get(publicMeta).body.includes(text))
      const clean=await run()
      assert.ok(clean.success&&!clean.changed)
    }
    remote.set(baseMeta,{body:mirrorPeerEdit(original.body),tag:'"peer"'})
    const before=[...remote.entries()],conflict=await run()
    assert.ok(!conflict.success&&!conflict.changed)
    assert.deepEqual([...remote.entries()],before)
  }
})

test('shared mirror groups verify both neutral validators before discarding a healthy scoped copy',async()=>{
  for(const mode of ['weak','missing','head-denied','weak-pdf','good']){
    const {run,items,third,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta,scoped}=await publicMirrorFixture()
    items.shift()
    items.push(third)
    remote.delete(basePdf)
    remote.set(baseMeta,{...remote.get(publicMeta),tag:mode==='weak'?'W/"neutral"':mode==='missing'?'':'"neutral"'})
    const neutral=publicPdf.replace(/-[a-f0-9]{16}\//,'/')
    remote.set(neutral,{...remote.get(publicPdf),tag:mode==='weak-pdf'?'W/"pdf"':'"pdf"'})
    for(const p of [publicPdf,publicMeta]){
      remote.set(scoped(p),remote.get(p))
      remote.delete(p)
    }
    if(mode==='head-denied'){
      const head=client.head
      client.head=p=>p===baseMeta?reply(403):head(p)
    }
    const before=[...remote.entries()]
    for(let i=0;i<2;++i){
      const result=await run()
      assert.ok(result.success,mode)
      assert.equal(result.changed,i===0)
      assert.equal(receipts.size,4)
      assert.equal(receipts.get('dav|'+(mode==='good'?baseMeta:scoped(publicMeta))).itemId,2)
      for(const [path,file] of before)assert.equal(remote.get(path),file)
    }
  }
})

test('a shared mirror group rediscovers the healthy neutral copy immediately after server backoff',async()=>{
  for(const status of [429,503])for(const privateCopy of [false,true]){
    const {run,items,third,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta,scoped}=await publicMirrorFixture()
    items.shift()
    items.push(third)
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const source=p=>privateCopy?scoped(p):p
    if(privateCopy)for(const p of [publicPdf,publicMeta]){
      remote.set(scoped(p),remote.get(p))
      remote.delete(p)
    }
    const get=client.getBuffer
    client.getBuffer=p=>p===source(publicPdf)?reply(status):get(p)
    assert.ok((await run()).deferred)
    client.getBuffer=get
    remote.set(baseMeta,{...remote.get(source(publicMeta)),tag:'"neutral"'})
    const neutral=publicPdf.replace(/-[a-f0-9]{16}\//,'/')
    remote.set(neutral,{...remote.get(source(publicPdf)),tag:'"pdf"'})
    remote.set(source(publicPdf),{body:'damaged',tag:'"bad"'})
    const before=[...remote.entries()]
    items.reverse()
    assert.ok((await run()).success)
    assert.equal(receipts.get('dav|'+baseMeta).itemId,2)
    assert.equal(receipts.size,4)
    for(const [path,file] of before)assert.equal(remote.get(path),file)
  }
})

test('same-byte attachment replacement retains a mixed UUID receipt and never retires peer edits',async()=>{
  for(const changeKey of [true,false])for(const edit of [true,false]){
    const {db,sync,run,items,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const origin=items[0].origin,alternate=origin.replace('aabbccdd','AaBbCcDd')
    const hash=(await Sha256Compat.hashString(items[0].boundKey.replace(origin,alternate))).slice(0,16)
    const destination=p=>p.replace(/-[a-f0-9]{16}\//,'-'+hash+'/')
    for(const p of [publicPdf,publicMeta]){
      const file=remote.get(p)
      remote.delete(p)
      remote.set(destination(p),{...file,body:file.body.replace(origin,alternate)})
    }
    sync.identityKeyFor=item=>item.publicKey
    assert.ok((await run()).success)
    if(changeKey)sync.identityKeyFor=item=>item.boundKey
    db.queryAttachmentsByItemId=id=>[{id:'new-'+id,fileName:id+'.pdf',fileSize:303,isPrimary:true}]
    client.listCollection=()=>({ok:false,status:405})
    const meta=remote.get(destination(publicMeta))
    if(edit){
      meta.body=mirrorPeerEdit(meta.body)
      meta.tag='"changed"'
    }
    const before=[...remote.entries()],pdf=remote.get(destination(publicPdf))
    for(let i=0;i<2;i++){
      const result=await run()
      assert.equal(result.success,!edit)
      assert.equal(remote.size,2)
      assert.equal(receipts.size,2)
      assert.equal(remote.get(destination(publicPdf)),pdf)
      if(edit){
        assert.equal(result.changed,false)
        assert.deepEqual([...remote.entries()],before)
      }else for(const row of receipts.values())assert.equal(row.attachmentId,'new-2')
    }
  }
})

test('a strong ETag shared by two mirror paths never authenticates the other descriptor',async()=>{
  for(const neutral of ['missing','damaged','healthy'])for(const equal of [true,false]){
    const {run,items,third,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta,scoped,localNotes}=await publicMirrorFixture()
    items.shift()
    items.push(third)
    remote.delete(basePdf)
    remote.set(baseMeta,{...remote.get(publicMeta)})
    if(neutral!=='missing')remote.set(publicPdf.replace(/-[a-f0-9]{16}\//,'/'),{
      ...remote.get(publicPdf),body:neutral==='healthy'?remote.get(publicPdf).body:'damaged'})
    for(const p of [publicPdf,publicMeta]){
      remote.set(scoped(p),remote.get(p))
      remote.delete(p)
    }
    const address=scoped(publicMeta),peer=remote.get(address)
    peer.body=mirrorPeerEdit(peer.body)
    if(!equal)peer.tag='"different"'
    const original=peer.body
    for(let i=0;i<2;i++){
      if(i){
        localNotes.push(mirrorNote('local edit'))
        items[0].dateModified++
      }
      const result=await run()
      assert.equal(result.success,neutral==='healthy',neutral)
      assert.equal(receipts.has('dav|'+address),false)
      assert.equal(remote.get(address).body,original)
      if(neutral==='healthy'&&i)assert.ok(remote.get(baseMeta).body.includes('local edit'))
    }
  }
})

test('a verified neutral mirror keeps its group owner when a complete scoped PDF is corrupt',async()=>{
  const {run,items,third,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta,scoped}=await publicMirrorFixture()
  items.shift()
  items.push(third)
  remote.delete(basePdf)
  remote.set(baseMeta,{...remote.get(publicMeta)})
  const neutral=publicPdf.replace(/-[a-f0-9]{16}\//,'/')
  remote.set(neutral,{...remote.get(publicPdf)})
  remote.set(scoped(publicMeta),{...remote.get(publicMeta),tag:'"scoped"'})
  remote.set(scoped(publicPdf),{body:'damaged',tag:'"bad"'})
  remote.delete(publicPdf)
  remote.delete(publicMeta)
  const before=[...remote.entries()]
  for(let i=0;i<2;i++){
    items.reverse()
    const result=await run()
    assert.ok(result.success)
    assert.equal(result.changed,i===0)
    assert.equal(receipts.size,4)
    assert.equal(receipts.get('dav|'+baseMeta).itemId,2)
    assert.equal(receipts.get('dav|'+neutral).itemId,2)
    for(const [path,file] of before)assert.equal(remote.get(path),file)
  }
})

test('a public receipt cannot mask a later neutral edit from the same origin or alias',async()=>{
  for(const mode of ['same','upper','alias','foreign','unreadable','backoff'])for(const pdf of [true,false]){
    const {run,items,third,db,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta,client}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    assert.ok((await run()).success)
    assert.equal(receipts.size,2)
    const origin=items[0].origin
    const other=mode==='upper'?origin.toUpperCase():mode==='alias'||mode==='foreign'?third.origin:origin
    if(mode==='alias')db.itemBySyncOrigin=()=>2
    remote.set(baseMeta,{body:mirrorPeerEdit(remote.get(publicMeta).body).replace(origin,other),tag:'"changed"'})
    if(pdf)remote.set(publicPdf.replace(/-[a-f0-9]{16}\//,'/'),{...remote.get(publicPdf)})
    const before=[...remote.entries()],get=client.getText
    if(mode==='unreadable'||mode==='backoff'){
      client.getText=p=>p===baseMeta?reply(mode==='backoff'?429:403):get(p)
      if(mode==='backoff'){
        assert.ok((await run()).deferred)
        client.getText=get
      }
    }
    for(let i=0;i<2;i++){
      const result=await run()
      assert.equal(result.success,mode==='foreign'||mode==='unreadable',mode)
      assert.equal(result.changed,false)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,2)
    }
  }
})

test('mirror range backoff rediscovers a moved pair while preserving an unchanged cursor',async()=>{
  for(const status of [429,503])for(const changed of [true,false])for(const at of [0,1,5]){
    const {run,sync,items,remote,receipts,client,Dav,basePdf,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
    // At request 10 of 16 the range reserve is also exhausted. The
    // server's explicit backoff must still trigger a fresh directory check.
    if(at===5){Dav.REQUEST_BUDGET=16;sync.RANGE_CHUNK=64}
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const get=client.getBuffer,offsets=[]
    client.getBuffer=p=>p===publicPdf?reply(409):get(p)
    client.getBufferRange=(p,start,end,t,tag)=>{
      Dav.noteRequest()
      assert.equal(p,publicPdf)
      offsets.push(start)
      if(offsets.length===at+1)return reply(status)
      const raw=bytes(remote.get(p).body)
      const part=reply(206,tag)
      part.body=raw.slice(start,end+1)
      part.headers['content-range']='bytes '+start+'-'+end+'/'+raw.byteLength
      return part
    }
    assert.ok((await run()).deferred)
    assert.equal(receipts.size,0)
    if(changed){
      remote.set(publicPdf.replace(/-[a-f0-9]{16}\//,'/'),{...remote.get(publicPdf)})
      remote.set(baseMeta,{...remote.get(publicMeta)})
      remote.set(publicPdf,{tag:'"replaced"',body:'wrong-pdf'})
    }
    const before=[...remote.entries()]
    let result=await run()
    if(!changed&&result.deferred)result=await run()
    assert.ok(result.success&&!result.changed)
    assert.deepEqual([...remote.entries()],before)
    assert.equal(receipts.get('dav|'+(changed?baseMeta:publicMeta)).itemId,2)
    const requests=at===5?[0,1,65,129,193,257]:[0,1]
    assert.deepEqual(offsets,requests.slice(0,at+1).concat(changed?[]:requests.slice(at)))
  }
})

test('a mixed UUID receipt follows public and scoped key changes even without a listing',async()=>{
  for(const startPublic of [true,false])for(const edit of [true,false]){
    const {sync,run,items,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const origin=items[0].origin,alternate=origin.replace('aabbccdd','AaBbCcDd')
    const hash=(await Sha256Compat.hashString(items[0].boundKey.replace(origin,alternate))).slice(0,16)
    const destination=p=>p.replace(/-[a-f0-9]{16}\//,'-'+hash+'/')
    for(const p of [publicPdf,publicMeta]){
      const file=remote.get(p)
      remote.delete(p)
      remote.set(destination(p),{...file,body:file.body.replace(origin,alternate)})
    }
    sync.identityKeyFor=item=>startPublic?item.publicKey:item.boundKey
    assert.ok((await run()).success)
    assert.equal(receipts.size,2)
    client.listCollection=()=>({ok:false,status:405})
    sync.identityKeyFor=item=>startPublic?item.boundKey:item.publicKey
    const meta=remote.get(destination(publicMeta))
    if(edit){
      meta.body=mirrorPeerEdit(meta.body)
      meta.tag='"changed"'
    }
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      const result=await run()
      assert.equal(result.success,!edit)
      assert.equal(result.changed,false)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,2)
      if(!edit)for(const p of [publicMeta,publicPdf]){
        assert.equal(receipts.get('dav|'+destination(p)).itemKey,sync.identityKeyFor(items[0]))
      }
    }
  }
})

test('shared PDFs keep healthy verified siblings when their neutral directory is unusable',async()=>{
  for(const mode of ['unreadable','malformed','doi','bad-pdf','missing-pdf','partial-sibling','edited-sibling']){
    const {run,items,third,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
    items.shift()
    items.push(third)
    assert.ok((await run()).success)
    assert.equal(remote.size,6)
    receipts.clear()
    if(mode==='unreadable'){
      const get=client.getText
      client.getText=p=>p===baseMeta?reply(403):get(p)
    }else if(mode==='bad-pdf'||mode==='missing-pdf'){
      remote.delete(basePdf)
      remote.set(baseMeta,{...remote.get(publicMeta)})
      if(mode==='bad-pdf')remote.set(publicPdf.replace(/-[a-f0-9]{16}\//,'/'),{body:'other',tag:'"bad"'})
    }else if(mode==='doi'){
      const rows=remote.get(baseMeta).body.trim().split('\n').map(JSON.parse)
      delete rows[1].origin
      rows[1].item.item.doi='10.1000/unrelated'
      remote.get(baseMeta).body=rows.map(row=>JSON.stringify(row)).join('\n')+'\n'
    }else remote.get(baseMeta).body='invalid'
    if(mode==='partial-sibling')remote.delete(publicPdf)
    if(mode==='edited-sibling')remote.get(publicMeta).body=remote.get(publicMeta).body.replace('Same','Edited')
    const before=[...remote.entries()],complete=!mode.endsWith('-sibling')
    for(let i=0;i<2;i++){
      items.reverse()
      const result=await run()
      assert.equal(result.success,complete,mode)
      assert.equal(result.changed,false)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.has('dav|'+baseMeta),false)
      assert.equal(receipts.size,complete?4:2)
      if(complete)assert.equal(receipts.get('dav|'+publicMeta).itemId,2)
    }
  }
})

test('a healthy public mirror cannot hide same-origin peer notes in a neutral descriptor',async()=>{
  for(const pdf of [true,false])for(const upper of [true,false]){
    const {run,items,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    if(pdf)remote.set(publicPdf.replace(/-[a-f0-9]{16}\//,'/'),{...remote.get(publicPdf)})
    const rows=remote.get(publicMeta).body.trim().split('\n').map(JSON.parse)
    if(upper)rows[1].origin=rows[1].origin.toUpperCase()
    rows[1].item.notes.push({id:9,articleId:2,type:'item',dateAdded:55,dateModified:66,content:'peer-edit'})
    remote.set(baseMeta,{tag:'"edited"',body:rows.map(row=>JSON.stringify(row)).join('\n')+'\n'})
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      const result=await run()
      assert.ok(!result.success&&!result.changed)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,0)
    }
  }
})

test('rate-limited singletons rediscover a healthy neutral mirror after a public PDF changes',async()=>{
  for(const status of [429,503]){
    const {run,items,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const get=client.getBuffer
    client.getBuffer=p=>p===publicPdf?reply(status):get(p)
    assert.ok((await run()).deferred)
    assert.equal(receipts.size,0)
    client.getBuffer=get
    const neutralPdf=publicPdf.replace(/-[a-f0-9]{16}\//,'/')
    remote.set(neutralPdf,{...remote.get(publicPdf)})
    remote.set(baseMeta,{...remote.get(publicMeta)})
    remote.set(publicPdf,{tag:'"other"',body:'wrong-pdf'})
    const before=[...remote.entries()]
    const result=await run()
    assert.ok(result.success&&!result.changed)
    assert.deepEqual([...remote.entries()],before)
    assert.equal(receipts.get('dav|'+neutralPdf).itemId,2)
    assert.equal(receipts.get('dav|'+baseMeta).itemId,2)
  }
})

test('mixed UUID mirror moves supersede receipts, standard fragments and interrupted choices',async()=>{
  for(const mode of ['receipt','edited','pdf-fragment','meta-fragment','paused','to-public','to-base','to-mixed']){
    const {run,items,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta,scoped}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const origin=items[0].origin,alternate=origin.replace('aabbccdd','AaBbCcDd')
    const hash=(await Sha256Compat.hashString(items[0].boundKey.replace(origin,alternate))).slice(0,16)
    const destination=(p,mode)=>mode==='base'?p.replace(/-[a-f0-9]{16}\//,'/'):
      mode==='mixed'?p.replace(/-[a-f0-9]{16}\//,'-'+hash+'/'):p
    const move=(prev,next)=>{
      for(const p of [publicPdf,publicMeta]){
        const path=destination(p,prev),file=remote.get(path)
        remote.delete(path)
        remote.set(destination(p,next),{...file,body:file.body.replace(prev==='mixed'?alternate:origin,
          next==='mixed'?alternate:origin)})
      }
    }
    if(mode==='receipt'||mode==='edited')assert.ok((await run()).success)
    if(mode.endsWith('-fragment')){
      const p=mode==='pdf-fragment'?publicPdf:publicMeta
      remote.set(scoped(p),{...remote.get(p)})
    }
    const from=mode==='to-mixed'?'public':'mixed'
    if(from==='mixed')move('public',from)
    const to=mode.startsWith('to-')?mode.slice(3):'mixed'
    if(mode==='paused'||mode.startsWith('to-')){
      const get=client.getBuffer
      client.getBuffer=p=>p===destination(publicPdf,from)?reply(429):get(p)
      assert.ok((await run()).deferred)
      assert.equal(receipts.size,0)
      client.getBuffer=get
      if(from!==to)move(from,to)
    }
    if(mode==='edited'){
      const file=remote.get(destination(publicMeta,to))
      file.body=file.body.replace('Same','Edited')
    }
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      const result=await run()
      assert.equal(result.success,mode!=='edited',mode)
      assert.equal(result.changed,false,mode)
      assert.deepEqual([...remote.entries()],before)
      if(mode!=='edited'){
        assert.equal(receipts.size,2)
        assert.equal(receipts.get('dav|'+destination(publicMeta,to)).itemId,2)
      }
    }
  }
})

test('a mixed UUID folder remains discoverable when a peer normalizes only the descriptor',async()=>{
  for(const mode of ['receipt','no-listing','fresh','changed','missing']){
    const {run,items,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const origin=items[0].origin,alternate=origin.replace('aabbccdd','AaBbCcDd')
    const hash=(await Sha256Compat.hashString(items[0].boundKey.replace(origin,alternate))).slice(0,16)
    const destination=p=>p.replace(/-[a-f0-9]{16}\//,'-'+hash+'/')
    for(const p of [publicPdf,publicMeta]){
      const file=remote.get(p)
      remote.delete(p)
      remote.set(destination(p),{...file,body:file.body.replace(origin,alternate)})
    }
    assert.ok((await run()).success)
    if(mode==='no-listing')client.listCollection=()=>({ok:false,status:405})
    else if(mode!=='receipt')receipts.clear()
    const metadata=remote.get(destination(publicMeta))
    metadata.body=metadata.body.replace(alternate,origin)
    metadata.tag='"normalized"'
    if(mode==='changed')metadata.body=metadata.body.replace('Same','Edited')
    if(mode==='missing')remote.delete(destination(publicPdf))
    const before=[...remote.entries()],valid=!['changed','missing'].includes(mode)
    for(let i=0;i<2;i++){
      const result=await run()
      assert.equal(result.success,valid,mode)
      assert.equal(result.changed,false)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,valid?2:0)
      if(valid)assert.equal(receipts.get('dav|'+destination(publicMeta)).itemId,2)
    }
  }
})

test('UUID spelling in a historical mirror suffix survives reinstallation and receipt reuse',async()=>{
  for(const key of ['boundKey','publicKey'])for(const mode of ['upper','mixed','unsupported','receipt','edited','other-pdf']){
    const {run,items,sync,remote,receipts,client,basePdf,baseMeta,publicPdf,publicMeta}=await publicMirrorFixture()
    items.shift()
    sync.identityKeyFor=item=>item[key]
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const origin=items[0].origin
    const alternate=mode==='mixed'?origin.replace('aabbccdd','AaBbCcDd'):origin.toUpperCase()
    const bound=items[0].boundKey.replace(origin,alternate)
    const hash=(await Sha256Compat.hashString(bound)).slice(0,16)
    const destination=p=>p.replace(/-[a-f0-9]{16}\//,'-'+hash+'/')
    for(const p of [publicPdf,publicMeta]){
      const file=remote.get(p)
      remote.delete(p)
      remote.set(destination(p),{tag:file.tag,body:file.body.replace(origin,alternate)})
    }
    if(mode==='receipt'){
      items[0].boundKey=bound
      assert.ok((await run()).success)
      items[0].boundKey=bound.replace(alternate,origin)
    }
    if(mode==='unsupported')client.listCollection=()=>({ok:false,status:405})
    if(mode==='edited'){
      const metadata=remote.get(destination(publicMeta))
      metadata.body=metadata.body.replace('Same','Edited')
    }
    if(mode==='other-pdf')remote.get(destination(publicPdf)).body='different'
    const before=[...remote.entries()],valid=mode!=='edited'&&mode!=='other-pdf'
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.equal(outcome.success,valid,mode)
      assert.equal(outcome.changed,false)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,valid?2:0)
      if(valid)for(const p of [publicPdf,publicMeta])assert.equal(receipts.get('dav|'+destination(p)).itemId,2)
    }
  }
})

test('UUID case alone never creates a second mirror or makes a peer edit safe to overwrite',async()=>{
  for(const neutral of [false,true])for(const mode of ['same','edit','alias','ambiguous']){
    const {run,items,third,remote,receipts,basePdf,baseMeta,publicPdf,publicMeta,db}=await publicMirrorFixture()
    items.shift()
    remote.delete(basePdf)
    remote.delete(baseMeta)
    const metadata=remote.get(publicMeta)
    const aliased=mode==='alias'||mode==='ambiguous'
    const origin=aliased?third.origin:items[0].origin
    metadata.body=metadata.body.replace(items[0].origin,origin.toUpperCase())
    if(mode==='edit')metadata.body=metadata.body.replace('Same','Modified')
    let queries=0
    if(aliased)db.itemBySyncOrigin=(value,ignoreCase)=>{
      queries++
      const stored=third.origin.replace('aabbccdd','AaBbCcDd')
      if(!ignoreCase||value.toLowerCase()!==stored.toLowerCase())return 0
      return mode==='ambiguous'?-1:2
    }
    if(neutral)for(const p of [publicPdf,publicMeta]){
      remote.set(p.replace(/-[a-f0-9]{16}\//,'/'),remote.get(p))
      remote.delete(p)
    }
    const before=[...remote.entries()]
    for(let i=0;i<2;i++){
      const outcome=await run()
      assert.equal(outcome.success,mode==='same')
      assert.equal(outcome.changed,false)
      assert.deepEqual([...remote.entries()],before)
      assert.equal(receipts.size,mode==='same'?2:0)
    }
    if(aliased)assert.equal(queries,2)
  }
})

test('a large foreign public descriptor needs a complete JSONL envelope even on range fallback',async()=>{
  for(const ranged of [false,true])for(const mode of ['foreign','header','end','count','schema','alias',
    'space','tab','bom','long','long-bad','empty-name','bad-path','fraction','overflow','legacy-name']){
    const {items,third,remote,receipts,db,run,client,Dav,publicMeta,sync}=await publicMirrorFixture(mode==='foreign')
    items.pop()
    items.push(third)
    if(mode==='alias')db.itemBySyncOrigin=()=>third.id
    const descriptor=remote.get(publicMeta)
    const lines=descriptor.body.split('\n')
    if(mode==='header')lines[0]='invalid'
    if(mode==='end')lines[2]='invalid'
    if(mode==='count')lines[2]=lines[2].replace('"itemCount":1','"itemCount":2')
    if(mode==='schema')lines[0]=lines[0].replace('"schemaVersion":2','"schemaVersion":3')
    if(mode==='space')lines[0]=' '+lines[0]
    if(mode==='tab')lines[0]='\t'+lines[0]
    if(mode==='bom')lines[0]='\ufeff'+lines[0]
    if(mode.startsWith('long')){
      lines[0]=' '.repeat(4097)+lines[0]
      if(mode==='long-bad')lines[0]=lines[0].replace('"schemaVersion":2','"schemaVersion":3')
      sync.RANGE_CHUNK=1024
    }
    const record=JSON.parse(lines[1]),item=record.item,entry=item.attachments[0]
    if(mode==='fraction'||mode==='overflow'){
      item.sourceId=item.item.id=entry.attachment.itemId=mode==='fraction'?2.75:Number.MAX_SAFE_INTEGER+1
    }
    if(mode==='empty-name'||mode==='legacy-name')entry.attachment.fileName=''
    if(mode==='bad-path')entry.relativePath='files/2/'
    if(mode==='legacy-name')entry.relativePath='files/2/original.pdf'
    lines[1]=JSON.stringify(record)
    descriptor.body=lines.join('\n')
    const get=client.getText,raw=bytes(descriptor.body)
    const offsets=[]
    if(ranged){
      client.getText=path=>path===publicMeta?reply(409):get(path)
      client.getBufferRange=(p,start,end,t,tag)=>{
        Dav.noteRequest()
        assert.equal(p,publicMeta)
        assert.equal(tag,descriptor.tag)
        offsets.push(start)
        const part=reply(206,tag)
        part.body=raw.slice(start,end+1)
        part.headers['content-range']='bytes '+start+'-'+end+'/'+raw.byteLength
        return part
      }
    }
    const before=[...remote.entries()]
    const valid=['foreign','space','tab','bom','long','legacy-name'].includes(mode)
    for(let i=0;i<2;i++){
      const result=await run()
      assert.equal(result.success,valid)
      assert.equal(result.changed,valid&&!i)
      assert.equal(receipts.size,valid?4:0)
      assert.equal(remote.size,valid?6:4)
      for(const [path,file] of before)assert.equal(remote.get(path),file)
    }
    if(ranged&&mode==='foreign')assert.ok(offsets.length>2)
    if(ranged&&mode.startsWith('long'))assert.ok(offsets.includes(4097))
  }
})

test('UUID alias probes cannot starve singleton or grouped uploads without PROPFIND',async()=>{
  for(const count of [1,2]){
    const {run,sync,items,remote,receipts,Dav,client}=webDavMirrorFixture(count,undefined,null,303,false,true)
    for(const item of items){
      item.title='Title '+item.id
      item.publicKey='meta2:["name'+item.id+'","2024","a",""]'
      const origin='AaBbCcDd-2222-3333-4444-'+String(item.id).padStart(12,'0')
      item.boundKey=item.publicKey.slice(0,-1)+',"origin:'+origin+'"]'
    }
    sync.identityKeyFor=item=>item.publicKey
    client.listCollection=()=>{Dav.noteRequest();return {ok:false,status:405}}
    const budget=Dav.REQUEST_BUDGET
    try{
      Dav.REQUEST_BUDGET=16
      let result
      for(let i=0;i<10;i++){
        result=await run()
        if(!result.deferred)break
        items.reverse()
      }
      assert.ok(result.success)
      assert.equal(remote.size,2*count)
      assert.equal(receipts.size,2*count)
      assert.equal(sync.mirrorContinuation.size,0)
    }finally{Dav.REQUEST_BUDGET=budget}
  }
})

test('one large mirror group can finish sibling probes without PROPFIND across windows',async()=>{
  const {run,sync,items,remote,receipts,Dav,client}=webDavMirrorFixture(20,undefined,null,303,false,true)
  for(const item of items){
    item.title='Title '+item.id
    item.publicKey='meta2:["name'+item.id+'","2024","a",""]'
    item.boundKey='meta2:["name'+item.id+'","2024","a","","origin:source-'+item.id+'"]'
  }
  sync.identityKeyFor=item=>item.publicKey
  client.listCollection=()=>{Dav.noteRequest();return {ok:false,status:405}}
  const budget=Dav.REQUEST_BUDGET
  try{
    Dav.REQUEST_BUDGET=16
    let result
    for(let i=0;i<40;i++){
      result=await run()
      if(!result.deferred)break
      items.reverse()
    }
    assert.ok(result.success)
    assert.equal(sync.mirrorContinuation.size,0)
    assert.equal(remote.size,40)
    assert.equal(receipts.size,40)
  }finally{Dav.REQUEST_BUDGET=budget}
})

test('ranged mirror descriptor backoff stops later categories and resumes from the same byte',async()=>{
  for(const status of [429,503]){
    const {run,db,items,remote,receipts,Dav,client,sync}=webDavMirrorFixture(2,
      ids=>ids[0]===3?'later':'same',null,303,false,true)
    db.queryCollectionIdsByArticleId=id=>[id]
    assert.ok((await run()).success)
    receipts.clear()
    items.push({id:3,dateModified:9})
    sync.RANGE_CHUNK=4
    const offsets=[]
    let pausedAt=0
    client.getText=path=>{Dav.noteRequest();return remote.has(path)?reply(409):null}
    client.getBufferRange=(path,start,end,timeout,tag)=>{
      Dav.noteRequest()
      offsets.push(start)
      if(offsets.length===2){
        pausedAt=Dav.requestCount
        return reply(status)
      }
      const file=remote.get(path)
      assert.equal(file.tag,tag)
      const part=reply(206,file.tag,file.body.slice(start,end+1))
      part.headers['content-range']='bytes '+start+'-'+end+'/'+file.body.length
      return part
    }
    const paused=await run()
    assert.ok(paused.deferred&&!paused.success)
    assert.equal(Dav.requestCount,pausedAt)
    assert.equal(remote.size,4)
    assert.ok((await run()).success)
    assert.deepEqual(offsets.slice(0,3),[0,1,1])
    assert.equal(remote.size,6)
    assert.equal(receipts.size,6)
  }
})

test('removing any one of three equal PDF owners retires both of its files with replacement guards',async()=>{
  for(const removed of [1,2,3]){
    const {run,client,items,remote,receipts}=webDavMirrorFixture(3,undefined,null,303,false,true)
    assert.ok((await run()).success)
    assert.equal(remote.size,6)
    items.splice(items.findIndex(item=>item.id===removed),1)
    const remove=client.deleteFileIfMatch,guards=[]
    client.deleteFileIfMatch=(path,tag,guard)=>{
      guards.push(guard)
      return remove(path,tag,guard)
    }
    for(let i=0;i<3;i++){
      const result=await run()
      assert.ok(result.success)
      assert.equal(remote.size,4)
      assert.equal(receipts.size,4)
      for(const row of receipts.values())assert.notEqual(row.itemId,removed)
      if(!i)assert.equal(guards.length,2)
    }
    for(const guard of guards)assert.match(guard,/\.pdf>.*metadata\.json>/)
  }
})

test('same-byte primary replacement refreshes both attachment IDs without rewriting its PDF',async()=>{
  const {run,db,remote,receipts}=webDavMirrorFixture(1,undefined,null,303,false,true,
    (id,aid)=>JSON.stringify({id,aid}))
  assert.ok((await run()).success)
  const [pdf,meta]=remote.keys(),tag=remote.get(pdf).tag
  db.queryAttachmentsByItemId=()=>[{id:'replacement',fileName:'1.pdf',fileSize:303,isPrimary:true}]
  assert.ok((await run()).success)
  assert.equal(remote.get(pdf).tag,tag)
  assert.equal(JSON.parse(remote.get(meta).body).aid,'replacement')
  assert.equal(receipts.get('dav|'+pdf).attachmentId,'replacement')
  assert.equal(receipts.get('dav|'+meta).attachmentId,'replacement')
})

test('a fresh mirror tolerates only device-local descriptor differences and never duplicates an edited owner',async()=>{
  for(const ranged of [false,true])for(const mode of ['renumber','edited','changed-origin','secondary','large','large-edit',
    'tag-edit','wrong-article','time-edit','equal-time','equal-time-edit','duplicate-note']){
    let otherDevice=false
    const large=mode.startsWith('large'),equivalent=mode==='renumber'||mode==='large'||mode==='equal-time'
    const describe=(id,aid,sha256,edits)=>{
      const owner=id%10
      const origin=mode==='changed-origin'&&otherDevice&&owner===1?'elsewhere':'owner-'+owner
      const fileName=owner+'.pdf'
      const attachment={id:aid,itemId:id,fileName,relativePath:'storage/'+aid+'/'+fileName,isPrimary:true}
      return [
        {recordType:'header',kind:'citeora-library',schemaVersion:2,exportedAt:otherDevice?200:100},
        {recordType:'item',origin,item:{sourceId:id,item:{id,title:'Same'},
          collectionIds:mode==='secondary'?(otherDevice?[20,50]:[5,7]):otherDevice?[20]:[5],
          tags:[{id:otherDevice?31:3,name:otherDevice&&mode==='tag-edit'?'changed':'work'}],
          notes:mode.startsWith('equal-time')||mode==='duplicate-note'?
            (otherDevice?[mode==='equal-time-edit'?'changed':'two',mode==='duplicate-note'?'two':'one']:['one','two'])
              .map((content,i)=>({id:i+(otherDevice?22:5),articleId:id,type:'item',dateAdded:55,dateModified:55,content})):
            [{id:otherDevice?22:5,articleId:otherDevice&&mode==='wrong-article'?99:id,type:'item',
            dateAdded:45,dateModified:otherDevice&&mode==='time-edit'?100:50,
            content:(large?'\u6587'.repeat(360000):'memo')+(owner===1&&edits?'edited':'')}],
          attachments:[{attachment,sha256,relativePath:'files/'+aid+'/'+fileName}]}},
        {recordType:'end',itemCount:1,attachmentCount:1}
      ].map(value=>JSON.stringify(value)).join('\n')+'\n'
    }
    const {run,sync,items,remote,receipts,edit,db,client,Dav}=webDavMirrorFixture(2,undefined,null,303,false,true,describe)
    sync.identityKeyFor=item=>'meta2:["same","2024","a","","origin:'+(item.id%10)+'"]'
    assert.ok((await run()).success)
    const previous=[...remote.entries()]
    receipts.clear()
    otherDevice=true
    for(const item of items)item.id+=10
    items.reverse()
    db.queryAttachmentsByItemId=id=>[{id:'new-'+id,fileName:(id%10)+'.pdf',fileSize:303,isPrimary:true}]
    if(mode==='edited'||mode==='large-edit')edit()
    if(ranged){
      sync.RANGE_CHUNK=large?65536:31
      client.getText=path=>{Dav.noteRequest();return remote.has(path)?reply(409):null}
      client.getBufferRange=(path,start,end)=>{
        Dav.noteRequest()
        const file=remote.get(path)
        const raw=bytes(file.body),part=reply(206,file.tag)
        part.body=raw.slice(start,end+1)
        part.headers['content-range']='bytes '+start+'-'+end+'/'+raw.byteLength
        return part
      }
    }
    for(let attempt=0;attempt<2;attempt++){
      const result=await run()
      assert.equal(result.success,equivalent)
      assert.equal(result.changed,false)
      assert.deepEqual([...remote.entries()],previous)
    }
    assert.equal(receipts.size,equivalent?4:0)
    for(const row of receipts.values())assert.equal(row.attachmentId,'new-'+row.itemId)
  }
})

test('colliding PDF folder assignment pauses on server backoff before probing files',async()=>{
  for(const status of [429,503]){
    const {run,client,Dav,remote,receipts}=webDavMirrorFixture(2,undefined,null,303,false,true)
    assert.ok((await run()).success)
    receipts.clear()
    const get=client.getText
    client.getText=()=>{Dav.noteRequest();return reply(status)}
    const paused=await run()
    assert.equal(paused.deferred,true)
    assert.equal(Dav.requestCount,1)
    client.getText=get
    assert.ok((await run()).success)
    assert.equal(remote.size,4)
    assert.equal(receipts.size,4)
  }
})

test('colliding PDF folders resume descriptor recovery when whole GET returns 409',async()=>{
  for(const mode of ['stable','invalid']){
    const {run,sync,client,Dav,remote,receipts}=webDavMirrorFixture(2,undefined,null,303,false,true,
      id=>JSON.stringify({id,body:'x'.repeat(540)}))
    assert.ok((await run()).success)
    const before=[...remote.entries()]
    receipts.clear()
    sync.RANGE_CHUNK=1
    let reads=0,baseStarts=0,result
    client.getText=path=>{Dav.noteRequest();return remote.has(path)?reply(409):null}
    client.getBufferRange=(path,start,end)=>{
      reads++
      Dav.noteRequest()
      if(start===0&&/\/[a-f0-9]{16}\/metadata\.json$/.test(path))baseStarts++
      const file=remote.get(path)
      const part=reply(206,mode==='invalid'?'"other"':file.tag,file.body.slice(start,end+1))
      part.headers['content-range']='bytes '+start+'-'+end+'/'+file.body.length
      return part
    }
    for(let i=0;i<12;i++){
      result=await run()
      if(!result.deferred)break
    }
    assert.equal(result.deferred,false)
    assert.equal(result.success,mode==='stable')
    assert.ok(reads>0)
    assert.equal(baseStarts,1)
    assert.equal(receipts.size,mode==='stable'?4:0)
    assert.deepEqual([...remote.entries()],before)
  }
})

test('equal PDFs from different owners retain separate descriptors across reorder, move and retirement',async()=>{
  for(const prior of [true,false]){
    let category='old'
    const {sync,run,items,remote,receipts}=webDavMirrorFixture(2,()=>category,null,303,false,true)
    sync.identityKeyFor=item=>'meta2:["same","2024","a","","origin:'+item.id+'"]'
    let original=''
    if(prior){
      const other=items.shift()
      assert.ok((await run()).success)
      original=[...remote.keys()][0]
      items.push(other)
    }
    const check=()=>{
      assert.equal(remote.size,4)
      assert.equal(receipts.size,4)
      for(const path of remote.keys()){
        if(!path.endsWith('.pdf'))continue
        const meta=path.replace(/[^/]+$/,'metadata.json')
        const id=JSON.parse(remote.get(meta).body).id
        assert.ok(path.endsWith('/'+id+'.pdf'))
        assert.equal(receipts.get('dav|'+meta).itemId,id)
        assert.equal(receipts.get('dav|'+path).itemId,id)
      }
    }
    assert.ok((await run()).success)
    check()
    if(prior)assert.ok(remote.has(original))
    const files=[...remote.entries()]
    items.reverse()
    // Simulate another device that has no local mirror receipts. Its
    // iteration order must not reassign the legacy hash folder.
    if(prior)receipts.clear()
    const again=await run()
    assert.ok(again.success&&!again.changed)
    assert.deepEqual([...remote.entries()],files)
    check()
    category='new'
    assert.ok((await run()).success)
    check()
    for(const path of remote.keys())assert.ok(path.startsWith('new/'))
    items.splice(items.findIndex(row=>row.id===1),1)
    for(let i=0;i<2;i++){
      assert.ok((await run()).success)
      assert.equal(remote.size,2)
      for(const path of remote.keys())assert.equal(receipts.get('dav|'+path).itemId,2)
    }
  }
})

test('a 207 child backoff pauses mirror discovery without probing later folders',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    for(const backoffStatus of [429,503]){
      WebDavClient.requestWindowStart=Date.now()
      WebDavClient.requestCount=0
      const {sync,client,LibraryTransferService:lib}=fixture()
      const sha='a'.repeat(64),folder=sha.slice(0,16)
      lib.describeSingleItemArchive=JSON.parse
      let limited=true,probes=0
      client.listCollection=p=>({ok:true,status:207,backoffStatus:p==='articles'&&limited?backoffStatus:0,
        entries:(p===''?['articles']:p==='articles'?['one']:[]).map(name=>({isCollection:true,name}))})
      client.getText=p=>{
        probes++
        return p==='articles/one/'+folder+'/metadata.json'?{ok:true,bodyText:JSON.stringify({
          attachmentRelativePath:'p/x.pdf',attachmentSha256:sha})}:null
      }
      const state={paused:false}
      assert.equal(await sync.discoverMirrorPdf(client,sha,'',state),'')
      assert.equal(state.paused,true)
      assert.equal(probes,1)
      limited=false
      assert.equal(await sync.discoverMirrorPdf(client,sha,''),'articles/one/'+folder+'/x.pdf')
      assert.equal(probes,2)
    }
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

test('nested mirror searches resume across windows and allow hash-shaped user categories',async()=>{
  const {requestWindowStart,requestCount}=WebDavClient
  try{
    for(const name of ['deadbeefdeadbeef','deadbeefdeadbeef-0123456789abcdef','late']){
      const sha='a'.repeat(64),folder=sha.slice(0,16)+(name==='deadbeefdeadbeef'?'':'-0000000000000000')
      const reader=load('CloudSyncService',{WebDavClient,Sha256Compat,LibraryTransferService:{describeSingleItemArchive:JSON.parse},
        PreferencesUtil:{getCloudProvider:()=>'webdav',getCloudRemoteDir:()=>'',cloudTargetPrefix:()=>'test|'},hilog:{info:noop}})
      const client=new WebDavClient('','',''),category='articles/'+name
      const others=name==='late'?Array.from({length:145},(_,i)=>'topic'+i):[]
      client.listCollection=p=>{
        WebDavClient.noteRequest()
        const names=p===''?['articles']:p==='articles'?[...others,name]:p===category?[folder]:[]
        return {ok:true,entries:names.map(name=>({isCollection:true,name}))}
      }
      client.getText=p=>{
        WebDavClient.noteRequest()
        return p===category+'/'+folder+'/metadata.json'?{ok:true,bodyText:JSON.stringify({
          attachmentRelativePath:'p/x.pdf',attachmentSha256:sha})}:null
      }
      let result=''
      for(let n=0;n<3&&!result;n++){
        WebDavClient.requestWindowStart=Date.now()
        WebDavClient.requestCount=0
        result=await reader.discoverMirrorPdf(client,sha,'old/A')
        assert.ok(WebDavClient.requestCount<=WebDavClient.REQUEST_BUDGET)
      }
      assert.equal(result,category+'/'+folder+'/x.pdf')
      assert.equal(reader.mirrorSearches.size,0)
    }
  }finally{Object.assign(WebDavClient,{requestWindowStart,requestCount})}
})

test('a fresh search sees newly added mirror folders without probing other digest directories',async()=>{
  const sha='a'.repeat(64),folder=sha.slice(0,16)+'-0000000000000000'
  for(const category of ['articles','articles/one']){
    const reader=load('CloudSyncService',{WebDavClient,Sha256Compat,LibraryTransferService:{describeSingleItemArchive:JSON.parse},
      PreferencesUtil:{getCloudProvider:()=>'webdav',getCloudRemoteDir:()=>'',cloudTargetPrefix:()=>'test|'},hilog:{info:noop}})
    let present=false,reads=0
    const articleFolders=Array.from({length:275},(_,i)=>i.toString(16).padStart(16,'0'))
    const client={
      listCollection:p=>{
        const names=p===''?['articles']:!present?[]:p==='articles'?
          [...articleFolders,category==='articles'?folder:'one']:p===category?[folder]:[]
        return {ok:true,entries:names.map(name=>({isCollection:true,name}))}
      },
      getText:p=>{
        reads++
        return p===category+'/'+folder+'/metadata.json'?{ok:true,bodyText:JSON.stringify({
          attachmentRelativePath:'p/x.pdf',attachmentSha256:sha})}:null
      }}
    const find=()=>reader.discoverMirrorPdf(client,sha,'old/A')
    assert.equal(await find(),'')
    present=true
    assert.equal(await find(),category+'/'+folder+'/x.pdf')
    assert.ok(reads<=6)
  }
})

test('a renamed secondary collection still exposes a surviving scoped mirror PDF',async()=>{
  const sha='a'.repeat(64),folder=sha.slice(0,16)+'-0000000000000000'
  const reader=load('CloudSyncService',{WebDavClient,Sha256Compat,LibraryTransferService:{describeSingleItemArchive:JSON.parse},
    PreferencesUtil:{getCloudProvider:()=>'webdav',getCloudRemoteDir:()=>'',cloudTargetPrefix:()=>'test|'},hilog:{info:noop}})
  let throttled=true,digest=''
  const client={
    listCollection:p=>p==='articles/one'&&throttled?{ok:false,status:429}:
      {ok:true,entries:(p==='articles/one'?[folder]:p===''?['articles']:p==='articles'?['one']:[]).map(name=>({isCollection:true,name}))},
    getText:p=>p==='articles/one/'+folder+'/metadata.json'?{ok:true,bodyText:JSON.stringify({
      attachmentRelativePath:'p/x.pdf',attachmentSha256:digest})}:null}
  const find=()=>reader.discoverMirrorPdf(client,sha,'old/A')
  assert.equal(await find(),'')
  throttled=false
  assert.equal(await find(),'')
  digest=sha
  assert.equal(await find(),'articles/one/'+folder+'/x.pdf')
})

test('a fresh device discovers the remaining PDF between retirement and the next mirror rebuild',async()=>{
  const category='journals/A'
  const {sync,client,items,remote,run,payload}=webDavMirrorFixture(2,()=>category,null,303,false,true)
  const sha=await Sha256Compat.hashString(payload(2))
  assert.ok((await run()).success)
  items.shift()
  assert.ok((await run()).success)
  const path=[...remote.keys()].find(p=>p.endsWith('/2.pdf'))
  assert.match(path,/\/[a-f0-9]{16}-[a-f0-9]{16}\/2\.pdf$/)
  const folder=path.split('/')[2]
  const reader=load('CloudSyncService',{WebDavClient,Sha256Compat,LibraryTransferService:{describeSingleItemArchive:JSON.parse},
    PreferencesUtil:{getCloudProvider:()=>'webdav',getCloudRemoteDir:()=>'',cloudTargetPrefix:()=>'test|'},hilog:{info:noop}})
  let listCalls=0,advertised=sha,paused=false
  client.listCollection=p=>{
    listCalls++
    return {ok:true,entries:p===category?[{isCollection:true,name:folder}]:[]}
  }
  client.getText=p=>paused?reply(429):remote.has(p)?{ok:true,bodyText:JSON.stringify({
    attachmentRelativePath:'attachments/2.pdf',attachmentSha256:advertised})}:null
  const find=()=>reader.discoverMirrorPdf(client,sha,category)
  paused=true
  assert.equal(await find(),'')
  assert.equal(listCalls,0)
  paused=false
  for(advertised of ['',sha.slice(0,16)+'0'.repeat(48)])assert.equal(await find(),'')
  advertised=sha
  assert.equal(await find(),path)
})

test('a confirmed former ZIP owner activates persistent scoped upload after an edit',async()=>{
  for(const present of [true,false]){
    const {sync,db,client,uploadItemZips,LibraryTransferService:lib}=fixture()
    const item={id:2,title:'same',year:2024,author:'A',dateModified:5}
    const former={...item,id:1}
    const origins=['','11111111-1111-4111-8111-111111111111','22222222-2222-4222-8222-222222222222']
    const receipts=zipReceipts(db,client)
    let reserved=false,source=former
    Object.assign(db,{queryAllLiteratureItems:()=>[item],queryAttachmentsByItemId:()=>[{id:'b',fileName:'b.pdf'}],
      citationPeers:()=>[item],ensureItemSyncKey:id=>origins[id],itemSyncOrigin:id=>origins[id],
      itemBySyncOrigin:origin=>origins.indexOf(origin),hasArtifactScope:()=>reserved,
      reserveArtifactScope:()=>{reserved=true},validItemOrigin:origin=>origins.includes(origin),itemSyncAliases:()=>new Map()})
    const transfer=load('LibraryTransferService',{DBHelper:db,LiteratureItem:class{}})
    for(const name of ['publicItemIdentity','artifactIdentity','legacyItemIdentity','boundArtifactAddress',
      'reserveArtifactAddress','artifactAliases'])lib[name]=transfer[name]
    const base=await sync.itemZipName(await sync.identityKeyFor(item))
    const scoped=await sync.itemZipName(await lib.boundArtifactAddress(item))
    assert.notEqual(base,scoped)
    const files=new Map([[base,'"A"']]),gets=[],puts=[]
    if(present)files.set(scoped,'"B"')
    client.head=path=>files.has(path)?reply(200,files.get(path)):null
    client.getBuffer=path=>{
      gets.push(path)
      source=path===base?former:item
      return files.has(path)?reply(200,files.get(path),'data'):null
    }
    client.putBufferIfMatch=(path,body,tag)=>{puts.push([path,tag]);files.set(path,'"new"');return reply(201,'"new"')}
    transfer.readJsonlRecords=async (_,handle)=>{
      await handle(JSON.stringify({recordType:'header',kind:'citeora-library',schemaVersion:2}))
      await handle(JSON.stringify({recordType:'item',origin:origins[source.id],item:{item:source,attachments:[{}]}}))
      await handle(JSON.stringify({recordType:'end',itemCount:1,attachmentCount:1}))
    }
    lib.importLibraryFile=async(path,context,compute,key,target)=>{
      const result={attachments:0,pdfAttachmentReferences:1}
      result.success=!!await transfer.readItemPackage('',key,result,target)
      return result
    }
    Object.assign(sync,{buildItemZip:()=> 'work/out.zip',readAllBytes:()=>bytes('data')})
    assert.equal(await uploadItemZips({cacheDir:'work'},client),present?0:1)
    assert.ok(reserved)
    assert.equal(await sync.itemZipName(await sync.identityKeyFor(item)),scoped)
    assert.equal(await uploadItemZips({cacheDir:'work'},client),0)
    assert.deepEqual(gets,present?[base,scoped]:[base])
    assert.deepEqual(puts,present?[]:[[scoped,'']])
    assert.equal(files.get(base),'"A"')
    assert.equal(receipts.get('webdav|test|'+scoped).itemId,item.id)
  }
})
