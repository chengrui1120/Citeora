'use strict'
// Exercise the actual archive reader with synthetic files. The native FileIO
// test double takes an ArrayBuffer, unlike the CryptoFramework DataBlob API.
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {createHash} = require('node:crypto')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes} = require('node:module')
const code = name => stripTypeScriptTypes(readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
  .replace(/^import \{[^}]*\} from [^\n]+/gm, '').replace(/^export /gm, ''))
const read = Function('fs', 'fileHash', 'ServiceMsg', 'canIUse', 'Date', 'DBHelper',
  code('utils/Sha256Compat') + '\n' + code('services/StorageService') + '\nreturn {StorageService, PdfRevisionScanner}')
const load = Function('StorageService', code('services/LibraryTransferService') + '\nreturn LibraryTransferService')
const digest = bytes => createHash('sha256').update(bytes).digest('hex')
const block = 1024 * 1024

function fixture(bytes) {
  const stats = {native: 0, scanned: 0, closed: 0, yields: 0, reads: 0}
  const stamp = {size: bytes.length, ino: 9, mtime: 11, ctime: 3, mtimeNs: 4, ctimeNs: 5}
  const fs = {
    OpenMode: {}, statSync: () => ({...stamp}), openSync: () => ({fd: {offset: 0}}),
    closeSync() { stats.closed++ },
    readSync(fd, buffer) {
      stats.reads++
      const n = bytes.copy(Buffer.from(buffer), 0, fd.offset, fd.offset + (fs.limit || block))
      fd.offset += n
      return n
    }
  }
  const fileHash = {
    createHash(name) {
      assert.equal(name, 'sha256')
      stats.native++
      const hash = createHash(name)
      return {
        update(buf) {
          assert.ok(buf instanceof ArrayBuffer)
          hash.update(new Uint8Array(buf))
        },
        digest: () => hash.digest('hex').toUpperCase()
      }
    }
  }
  const {StorageService: storage, PdfRevisionScanner} = read(fs, fileHash, {format: (_, args) => args[0]},
    () => false, {now: () => 5 * stats.reads}, {pdfRevisionEnds: async () => ''})
  const scan = PdfRevisionScanner.prototype.consumeBlock
  PdfRevisionScanner.prototype.consumeBlock = function (bytes, offset) {
    stats.scanned += bytes.length
    return scan.call(this, bytes, offset)
  }
  storage.yieldToUi = async () => { stats.yields++ }
  return {storage, fs, stamp, stats, fileHash, service: load(storage)}
}

test('archive byte progress, exact final block, cooperative yielding and no PDF revision cache', async () => {
  const bytes = Buffer.alloc(block * 3 + 19, 0x37)
  bytes.write('PK')
  const {storage, service, stats} = fixture(bytes)
  const progress = []
  assert.equal(await service.packageHash('archive', (...args) => progress.push(args)), digest(bytes))
  assert.deepEqual(progress.shift(), [1])
  assert.deepEqual(progress.map(args => [args[0], args[5], args[6]]),
    [block, 2 * block, 3 * block, bytes.length].map(n => [1, n, bytes.length]))
  assert.deepEqual(stats, {native: 1, scanned: 0, closed: 1, yields: 2, reads: 5})
  assert.equal(storage.fileHashCache.has('archive'), false)
  bytes[5]++
  assert.equal(await service.archiveDigest('archive'), digest(bytes))
  assert.equal(stats.native, 2)
})

test('archive checksum covers short reads and falls back when FileIO HashStream is unavailable', async () => {
  const bytes = Buffer.from('several short reads including the last partial block')
  const {fs, service, stats, fileHash} = fixture(bytes)
  fs.limit = 7
  assert.equal(await service.archiveDigest('short'), digest(bytes))
  assert.equal(stats.native, 1)
  fileHash.createHash = () => { throw Error('no streaming provider') }
  assert.equal(await service.archiveDigest('fallback'), digest(bytes))
  assert.equal(stats.scanned, 0)
  assert.equal(stats.closed, 2)
})

test('digest-only verification rejects a stale public name, wrong size, bad EOF or provider error', async () => {
  for (const failure of ['rename', 'mtime', 'short', 'long', 'read', 'digest', 'update']) {
    const {fs, stamp, stats, storage, service, fileHash} = fixture(Buffer.from('test data'))
    if (failure === 'short') stamp.size++
    if (failure === 'long') stamp.size--
    if (failure === 'read') fs.readSync = () => -1
    if (failure === 'digest') fileHash.createHash = () => ({update() {}, digest: () => ''})
    if (failure === 'update') fileHash.createHash = () => ({update() { throw Error('hash failed') }})
    await assert.rejects(service.archiveDigest('input', () => {
      if (failure === 'rename') stamp.ino++
      if (failure === 'mtime') stamp.mtimeNs++
    }), /verification|Incomplete file hash|hash failed/, failure)
    assert.equal(stats.closed, 1)
    assert.equal(storage.fileHashCache.size, 0)
  }
})

test('byte-only preview cannot certify a PDF or override registration and cleanup checks', async () => {
  const bytes = Buffer.from('%PDF-1.7\nmissing page tree\n%%EOF')
  const {service, storage, stats} = fixture(bytes)
  const expected = digest(bytes)
  const option = {digestOnly: true}
  const row = {isPrimary: true}
  assert.equal(await service.archiveDigest('source'), expected)
  assert.equal(stats.scanned, 0)
  storage.heldBytesMatch = () => false
  storage.confirmCleanupAfterHash = async () => false
  await assert.rejects(storage.sha256File('source', true, '', true, false, option), /Invalid or changed PDF/)
  await assert.rejects(storage.sha256File('source', true, '', false, true, option), /Imported PDF changed/)
  await assert.rejects(storage.sha256File('source', true, 'duplicate', false, false, option), /duplicate cleanup/)
  assert.equal(await storage.sha256File('source', true, '', false, false, {...option, expected}), expected)
  assert.equal(await storage.sha256File('source', true, '', false, false, {...option, confirm: () => true}), expected)
  assert.equal(await storage.sha256File('uncached', false, '', false, false, option), expected)
  assert.equal(stats.scanned, 6 * bytes.length)
  assert.equal(stats.native, 1)
  assert.equal(await service.archiveDigest('source'), expected)
  assert.equal(storage.fileHashCache.has('source'), false)
  assert.equal(await storage.verifyPdfRevision(row, 'source', bytes.length, expected), false)
  assert.equal(stats.scanned, 7 * bytes.length)
})

test('a native stream failure aborts the entire checksum and a retry starts from byte zero', async () => {
  for (const stage of ['update', 'digest']) {
    const bytes = Buffer.alloc(block + 29, 0x41)
    const {storage, service, stats, fileHash} = fixture(bytes)
    const create = fileHash.createHash
    fileHash.createHash = name => {
      const stream = create(name)
      const update = stream.update
      let writes = 0
      if (stage === 'update') stream.update = data => {
        if (++writes === 2) throw Error('provider failed')
        update(data)
      }
      else stream.digest = () => { throw Error('provider failed') }
      return stream
    }
    await assert.rejects(service.archiveDigest('input'), new RegExp('FileIO SHA-256 '+stage+': provider failed'))
    assert.equal(stats.closed, 1)
    assert.equal(storage.fileHashCache.size, 0)
    fileHash.createHash = create
    assert.equal(await service.archiveDigest('input'),digest(bytes))
    assert.equal(stats.closed,2)
  }
})
