'use strict'
const test = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes: strip} = require('node:module')
const source = readFileSync(join(__dirname, '../../entry/src/main/ets/utils/PdfTextCache.ets'), 'utf8')
  .replace(/^import .*$/gm, '').replace(/^export /gm, '')
const ctx = {cacheDir: 'sandbox'}
const path = 'sandbox/citeora-pdf-text/71.txt'
function fixture(previous, fail) {
  const files = new Map()
  if (previous) files.set(path, Buffer.from(previous))
  let legacy = 'legacy', stamp = 4
  const fs = {
    OpenMode: {}, accessSync: p => files.has(p), mkdirSync() {},
    openSync(p) { files.set(p, Buffer.alloc(0)); return {fd: p} },
    closeSync() { if (fail === 'close') throw Error('close failed') },
    writeSync(p, text) {
      const bytes = Buffer.from(text)
      const written = fail === 'short' ? bytes.length - 1 : bytes.length
      files.set(p, bytes.subarray(0, written))
      return written
    },
    renameSync(from, to) {
      if (fail === 'rename') throw Error('rename failed')
      files.set(to, files.get(from)); files.delete(from); stamp++
    },
    readTextSync: p => files.get(p).toString(), unlinkSync: p => files.delete(p),
    statSync: p => ({size: files.get(p).length, ino: 7, mtimeNs: 8, ctimeNs: stamp}),
    stat: async p => fs.statSync(p)
  }
  const Cache = Function('fs', 'PreferencesUtil', 'hilog', strip(source) + '\nreturn PdfTextCache')(fs,
    {getPdfTextCache: () => legacy, removePdfTextCache() { legacy = '' }}, {error() {}, warn() {}})
  return {Cache, files, legacy: () => legacy}
}
for (const fail of ['short', 'close', 'rename']) {
  test('a ' + fail + ' failure preserves both prior caches and cleans temporary data', () => {
    const {Cache, files, legacy} = fixture('previous', fail)
    assert.equal(Cache.writeStamped(ctx, 71, '新文献 😀', 0), '')
    assert.deepEqual([...files.keys()], [path])
    assert.equal(Cache.readSync(ctx, 71), 'previous')
    assert.equal(legacy(), 'legacy')
  })
}
test('first short write does not become a cache hit or mask legacy text', () => {
  const {Cache, files} = fixture('', 'short')
  assert.equal(Cache.writeStamped(ctx, 71, 'head and full text', 0), '')
  assert.equal(files.size, 0)
  assert.equal(Cache.readSync(ctx, 71), 'legacy')
})
test('successful UTF-8 replacements use the final file stamp', async () => {
  const {Cache, files, legacy} = fixture('previous')
  const text = 'ASCII é 论文 😀'
  const stamp = Cache.writeStamped(ctx, 71, text, 0)
  assert.ok(stamp)
  assert.equal(await Cache.matches(ctx, 71, 0, stamp), true)
  assert.deepEqual([...files.keys()], [path])
  assert.equal(Cache.readSync(ctx, 71), text)
  assert.equal(legacy(), '')
})
