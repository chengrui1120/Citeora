'use strict'
// Run the production mirror publisher and file verifier against synthetic files.
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {createHash} = require('node:crypto')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes} = require('node:module')
const src = name => readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
  .replace(/^import .*$/gm, '').replace(/^export /gm, '')
const load = Function('fs', 'fileHash', 'ServiceMsg', 'hilog', 'canIUse',
  stripTypeScriptTypes(src('utils/Sha256Compat') + '\n' + src('services/StorageService')) +
  '\nreturn {StorageService, PdfRevisionScanner}')
const from = 'Storage/12345678/main.pdf'
const to = 'Collections/Articles/main.pdf'
const fresh = Buffer.from('%PDF-1.7\n' + 'a'.repeat(497) + '\n%%EOF')
const previous = Buffer.from(fresh)
previous[100]++

function fixture(t, existing) {
  const files = new Map(), open = new Set()
  const stats = {native: 0, scanned: 0, reads: [], moves: []}
  let ino = 0
  const put = (path, data) => files.set(path, {ino: ++ino, bytes: Buffer.from(data), mtime: 1})
  put(from, fresh)
  if (existing) put(to, existing)
  function file(path) {
    if (!files.has(path)) throw Object.assign(Error('missing'), {code: 13900002})
    return files.get(path)
  }
  const fs = {
    OpenMode: {READ_ONLY: 0}, accessSync: path => files.has(path),
    statSync(path) {
      const entry = file(path)
      return {ino: entry.ino, size: entry.bytes.length, mtime: entry.mtime, ctime: 1}
    },
    openSync(path) {
      const fd = {path, offset: 0, entry: file(path)}
      open.add(fd)
      return {fd}
    },
    closeSync(handle) { assert.ok(open.delete(handle.fd ?? handle)) },
    readSync(fd, dest, opts) {
      assert.ok(open.has(fd))
      if (fd.offset === 0) {
        stats.reads.push(fd.path)
        fs.onRead?.(fd.path)
      }
      const n = fd.entry.bytes.copy(Buffer.from(dest), 0, fd.offset, fd.offset + (opts?.length ?? dest.byteLength))
      fd.offset += n
      return n
    },
    async copyFile(src, dst) {
      put(dst, file(src).bytes)
      fs.afterCopy?.(dst)
    },
    moveFileSync(src, dst) {
      files.set(dst, file(src))
      files.delete(src)
      stats.moves.push([src, dst])
      fs.afterMove?.(src, dst)
    },
    unlinkSync: path => files.delete(path)
  }
  const fileHash = {createHash(name) {
    stats.native++
    const hash = createHash(name)
    return {update: buf => hash.update(new Uint8Array(buf)), digest: () => hash.digest('hex').toUpperCase()}
  }}
  const {StorageService: storage, PdfRevisionScanner} = load(fs, fileHash, {format: key => key},
    {info(){}, warn(){}, error(){}}, () => false)
  const scan = PdfRevisionScanner.prototype.consumeBlock
  PdfRevisionScanner.prototype.consumeBlock = function (bytes, offset) {
    stats.scanned += bytes.length
    return scan.call(this, bytes, offset)
  }
  t.after(() => assert.equal(open.size, 0))
  return {storage, fs, stats, files, file, put}
}

test('a fresh mirror checks both the staged file and its final name without rebuilding PDF indexes', async t => {
  const {storage, stats, file, files} = fixture(t)
  assert.equal(await storage.copyPdfIfChanged(from, to), true)
  assert.deepEqual(file(to).bytes, fresh)
  assert.deepEqual([...files.keys()].sort(), [from, to].sort())
  const temporary = stats.moves[0][0]
  assert.ok(stats.reads.includes(temporary))
  assert.ok(stats.reads.includes(to))
  assert.equal(stats.scanned, 0)
  assert.ok(stats.native >= 4)
})

test('mirror comparison bypasses a warm cache after an edit with identical size and timestamps', async t => {
  const {storage, file, stats} = fixture(t, fresh)
  assert.equal(await storage.filesMatchBySha256(from, to), true)
  assert.ok(stats.scanned > 0)
  file(to).bytes[100]++
  assert.equal(await storage.filesMatchBySha256(from, to, false, true), false)
  assert.ok(stats.native >= 2)
  assert.equal(await storage.copyPdfIfChanged(from, to), true)
  assert.deepEqual(file(to).bytes, fresh)
})

for (const change of ['replacement', 'modification']) {
  test('mirror comparison rejects source ' + change + ' while reading the destination', async t => {
    const {storage, fs, file, put} = fixture(t, fresh)
    let changed = false
    fs.onRead = path => {
      if (path !== to) return
      changed = true
      if (change === 'replacement') put(from, previous)
      else {
        file(from).bytes[100]++
        file(from).mtime++
      }
    }
    assert.equal(await storage.filesMatchBySha256(from, to, false, true), false)
    assert.ok(changed)
  })
}

for (const phase of ['staging', 'installed', 'read error']) {
  test('mirror keeps the previous file after ' + phase + ' verification failure', async t => {
    const {storage, fs, file, files} = fixture(t, previous)
    let injected = false
    fs.afterCopy = path => {
      if (phase === 'staging') {
        file(path).bytes[150]++
        injected = true
      }
    }
    fs.afterMove = (_, dst) => {
      if (dst !== to || injected) return
      if (phase === 'installed') {
        file(to).bytes[150]++
        injected = true
      } else if (phase === 'read error') {
        fs.onRead = path => {
          if (path === to) {
            injected = true
            throw Error('read failed')
          }
        }
      }
    }
    assert.equal(await storage.copyPdfIfChanged(from, to), false)
    assert.ok(injected)
    assert.deepEqual(file(to).bytes, previous)
    assert.deepEqual(file(from).bytes, fresh)
    assert.deepEqual([...files.keys()].sort(), [from, to].sort())
  })
}

test('an unreadable existing mirror is not treated as a mismatching file to replace', async t => {
  const {storage, fs, file, stats} = fixture(t, previous)
  fs.onRead = path => { if (path === to) throw Error('provider offline') }
  assert.equal(await storage.copyPdfIfChanged(from, to), false)
  assert.deepEqual(file(to).bytes, previous)
  assert.deepEqual(stats.moves, [])
})

test('bounded cleanup still checks bytes and a mismatching publication pin cannot install a copy', async t => {
  const {storage, file, files} = fixture(t, fresh)
  assert.equal(await storage.filesMatchBySha256(from, to, true), true)
  file(to).bytes[100]++
  assert.equal(await storage.filesMatchBySha256(from, to, true), false)
  const wrong = createHash('sha256').update(previous).digest('hex')
  assert.equal(await storage.copyPdfIfChanged(from, 'other.pdf', false, undefined, '', undefined, wrong), false)
  assert.equal(files.has('other.pdf'), false)
  assert.deepEqual(file(to).bytes, previous)
})

test('a same-stamp in-place edit of the source while reading its peer aborts the copy', async t => {
  const {storage, fs, file, stats} = fixture(t, fresh)
  let changed = false
  fs.onRead = path => {
    if (path === to && !changed) {
      file(from).bytes[110]++
      changed = true
    }
  }
  assert.equal(await storage.copyPdfIfChanged(from, to), false)
  assert.equal(changed, true)
  assert.deepEqual(file(to).bytes, fresh)
  assert.deepEqual(stats.moves, [])
})
