// node tools/regression/reader.cjs (Node 22.13+). No SDK, database or files written.
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const vm = require('node:vm')
const test = require('node:test')

const source = file => readFileSync(join(__dirname, '../../entry/src/main', file), 'utf8')
const ets = source('ets/components/PdfReaderView.ets')
const html = source('resources/rawfile/pdfjs/pdf_viewer.html')
const selection = Function('window', source('resources/rawfile/pdfjs/pdf_selection_engine.js') +
  '\nreturn window.CiteoraPdfSelection')({})
const shell = { clientWidth: 100, clientHeight: 100,
  _citeoraTextModel: { viewport: { convertToPdfPoint: (x, y) => [x, y] } } }
function part(text, start, end) {
  const a = text.indexOf(start)
  const b = text.indexOf(end, a + start.length)
  assert.ok(a >= 0 && b > a, 'Missing source section ' + start)
  return text.slice(a, b)
}

// Exercise production lifecycle handlers, session, bridge, and viewer commands.
// Only the ArkUI renderer, ArkWeb transport, PDF resources and RDB are stubbed.
const readerCode = stripTypeScriptTypes([
  part(ets, 'class ReaderAnnotationSession', '@Component'),
  'class Reader {',
  part(ets, '  private onArticleIdChanged()', '  private onSearchFocusRequested()'),
  part(ets, '  aboutToDisappear()', '  private async loadArticleInfo('),
  part(ets, '  private runJs(', '  private async waitForViewerScript('),
  part(ets, '  private dismissReaderPopup(', '  private async pollSelection('),
  part(ets, '  private async loadPdfAnnotations(', '  private readingRecord('),
  part(ets, '  private clampPopupX(', '  private clampPanelCoord('),
  part(ets, '  private onAnnotationPopupColorChange(', '  @Builder'),
  part(ets, '  private readingRecord(', '  private runViewerScript('),
  part(ets, '  private normalizeJavaScriptResult(', '  private changeZoom('),
  '}',
  '({ Reader, ReaderAnnotationBridge, ReaderAnnotationSession })'
].join('\n'))
const viewerCode = [
  part(html, '    function markAnnotationsChanged(', '\n    }') + '\n    }',
  part(html, '    function snapshotAnnotations()', '    function nextAnnotationId()'),
  part(html, '    function annotationForPage(', '    function closeNoteEditor('),
  part(html, '    function renderAnnotations(shell)', '    function renderAllAnnotations('),
  part(html, '    window.closeReaderSession =', '    window.beginPdfTransfer ='),
  part(html, '    function migrateLegacyAnnotations(items)', '    function clearSelectionPreviews()'),
  part(html, '    var originalLegacySnapshot', '    window.getSelectionText ='),
  part(html, '    window.getViewerState =', "    viewportHost.addEventListener('touchstart'"),
  part(html, '    window.selectAnnotationById =', '    window.setSelectionColor ='),
  part(html, '    function rememberAnnotationClick(', '\n    };') + '\n    };',
  part(html, '    window.updateAnnotationColor =', '    window.captureCurrentSelection =')
].join('\n')

const PdfAnnotationSnapshot = Function(stripTypeScriptTypes(
  part(source('ets/model/DBHelper.ets'), 'class PdfAnnotationSnapshot', '// Bump only')) +
  '\nreturn PdfAnnotationSnapshot')()

function environment(ready = () => true) {
  const rows = new Map([[1, '[{"id":"a","color":"red"}]'], [2, '[]']])
  const revisions = new Map([[1, 10], [2, 10]])
  const pages = new Map()
  const notices = []
  const decisions = []
  const snapshot = id => rows.has(id) ? { annotationsJson: rows.get(id), modifiedTime: revisions.get(id) } : null
  const db = {
    queryPdfAnnotationSnapshot: async id => snapshot(id),
    replacePdfAnnotationSnapshot: async (id, expected, next) => {
      if (expected?.annotationsJson !== rows.get(id) || expected?.modifiedTime !== revisions.get(id)) return false
      rows.set(id, next.annotationsJson)
      revisions.set(id, next.modifiedTime)
      return true
    },
    savePdfAnnotationsJson: async (id, json, expected, receipt) => {
      const next = { annotationsJson: json, modifiedTime: (expected?.modifiedTime || 0) + 1 }
      if (!await db.replacePdfAnnotationSnapshot(id, expected, next)) return null
      if (receipt) Object.assign(receipt,next)
      return next
    },
    savePdfReadingState: async record => pages.set(record.articleId, record.currentPage)
  }
  const { Reader, ReaderAnnotationBridge, ReaderAnnotationSession } = vm.runInNewContext(readerCode, {
    DBHelper: db, PdfAnnotationSnapshot, PdfReadingState: class {}, PreferencesUtil: { setPdfReadPage() {} },
    hilog: { warn() {}, error() {} }, DOMAIN: 0, TAG: '', setTimeout, clearTimeout, clearInterval,
    $r: name => name, display: {getDefaultDisplaySync: () => ({densityPixels: 2})}
  })
  async function open(id = 1) {
    const reader = Object.assign(new Reader(), {
      annotationBridge: new ReaderAnnotationBridge(), annotationFlushPromise: null,
      loadedArticleId: id, articleId: id, loadToken: 1, isActive: true,
      popupMode:'', sidebarMode:'', readerToolbarWidth:800, readerAreaHeight:600,
      savedZoomScale:1, highlightColor:'#ffd400',
      restoreReaderViewPrefs() {}, async loadArticleInfo() { this.documentOpened = true },
      getUIContext: () => ({
        getPromptAction: () => ({ showToast: t => notices.push(t.message) }),
        showAlertDialog: options => (decisions.shift() || (dialog => dialog.cancel()))(options)
      }),
      pdfSearchTimerId: -1, pdfSearchPollTimerId: -1, syncTimerId: -1, selTimerId: -1,
      searchFocusTimerId: -1, pdfSearchRequestToken: 0
    })
    await reader.initializeReader(1)
    const session = reader.annotationBridge.session
    if (!session) return { reader, session }
    const window = { CiteoraAnnotations: reader.annotationBridge, matchMedia: () => ({ matches: false }) }
    const context = vm.createContext({
      window, currentPage: 7, activeNoteId: '', contextMenuAnnotationId: '',
      documentHandle:null, zoomScale:1, viewMode:'', fitMode:'', annotationColor:'#ffd400',
      sidebarMode:'', _clickedAnnotation:null,
      statusHost: { style: {} }, viewerMessages: {},
      releasePdfResources() { context.annotations = [] },
      CiteoraPdfSelection: selection, pagesHost: { querySelector: selector => ready(selector) ? shell : null },
      pageTextModel: page => page._citeoraTextModel, renderAllAnnotations() {}
    })
    vm.runInContext(viewerCode, context)
    window.loadAnnotations(JSON.parse(session.json), session.id, session.revision, session.readOnly)
    reader.controller = { runJavaScript: async code => JSON.stringify(vm.runInContext(code, context)) }
    reader.viewerReady = true
    reader.runViewerScript = code => vm.runInContext(code, context)
    return { reader, window, session, context }
  }
  return { open, rows, pages, db, notices, decisions, revisions, closing: ReaderAnnotationSession.closing,
    unsaved: ReaderAnnotationSession.unsaved }
}

test('undo then immediate close persists the old color even after ArkWeb detaches', async () => {
  const { open, rows, closing } = environment()
  const { reader, window, session } = await open()
  window.updateAnnotationColor('a', 'blue')
  await session.flush()
  window.undoAnnotation()
  reader.controller.runJavaScript = async () => { throw Error('detached') }
  reader.getUIContext = () => { throw Error('detached') }
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  assert.equal(JSON.parse(rows.get(1))[0].color, 'red')
  assert.equal(closing.size, 0)
})

test('fallback snapshot precedes release and uses the old article on a switch', async () => {
  const { open, rows, pages } = environment()
  const { reader, window } = await open()
  delete window.CiteoraAnnotations
  window.updateAnnotationColor('a', 'blue')
  reader.isActive = false
  reader.articleId = 2
  reader.onArticleIdChanged()
  await reader.annotationFlushPromise
  assert.equal(window.exportAnnotations(), '[]')
  assert.equal(JSON.parse(rows.get(1))[0].color, 'blue')
  assert.equal(rows.get(2), '[]')
  assert.deepEqual([...pages], [[1, 7]])
})

test('reopening waits for a slow write and ignores stale bridge messages', async () => {
  const { open, rows, db } = environment()
  const { reader, window, session } = await open()
  const gate = Promise.withResolvers()
  const save = db.savePdfAnnotationsJson
  db.savePdfAnnotationsJson = async (...args) => { await gate.promise; return save(...args) }
  window.updateAnnotationColor('a', 'blue')
  reader.isActive = false
  reader.onActiveChanged()
  const pending = reader.annotationFlushPromise
  reader.aboutToDisappear()
  assert.equal(reader.annotationFlushPromise, pending)
  const reopened = open()
  await new Promise(resolve => setImmediate(resolve))
  gate.resolve()
  const next = await reopened
  next.reader.annotationBridge.changed(session.id, 99, '[]')
  assert.equal(JSON.parse(next.session.json)[0].color, 'blue')
})

test('failed save remains dirty, invalid and older revisions cannot replace it', async () => {
  const { open, rows, db } = environment()
  const { reader, window, session } = await open()
  const original = db.savePdfAnnotationsJson
  db.savePdfAnnotationsJson = async () => { throw Error('busy') }
  window.updateAnnotationColor('a', 'blue')
  await session.flush()
  assert.equal(JSON.parse(rows.get(1))[0].color, 'red')
  reader.annotationBridge.changed(session.id, 0, '[]')
  reader.annotationBridge.changed(session.id, 2, 'null')
  db.savePdfAnnotationsJson = original
  await session.flush()
  assert.equal(JSON.parse(rows.get(1))[0].color, 'blue')
})

test('deleting the last annotation is not confused with an empty released viewer', async () => {
  const { open, rows } = environment()
  const { reader, window, session } = await open()
  assert.equal(window.closeReaderSession(session.id + 1), '{}')
  assert.equal(window.exportAnnotations(), rows.get(1))
  assert.equal(window.deleteAnnotationById('a'), 'ok')
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  assert.equal(rows.get(1), '[]')
})

test('legacy quoted arrays are repaired once without advancing their revision', async () => {
  const { open, rows, db, revisions } = environment()
  const canonical = rows.get(1)
  rows.set(1, JSON.stringify(canonical))
  let writes = 0
  const replace = db.replacePdfAnnotationSnapshot
  db.replacePdfAnnotationSnapshot = async (...args) => { writes++; return replace(...args) }
  const { reader, window } = await open()
  assert.equal(window.exportAnnotations(), canonical)
  assert.equal(rows.get(1), canonical)
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  await open()
  assert.equal(writes, 1)
  assert.equal(revisions.get(1), 10)
})

test('migration rereads a newer clear instead of overwriting it', async () => {
  const { open, rows, db, revisions } = environment()
  rows.set(1, JSON.stringify(rows.get(1)))
  const replace = db.replacePdfAnnotationSnapshot
  db.replacePdfAnnotationSnapshot = async (...args) => {
    rows.set(1, '[]')
    revisions.set(1, 20)
    return replace(...args)
  }
  const { window } = await open()
  assert.equal(window.exportAnnotations(), '[]')
  assert.equal(revisions.get(1), 20)
})

const legacy = '[{"id":"a","color":"red","page":1,"rects":[{"x":0.1,"y":0.2,"w":0.1,"h":0.3}]}]'

test('legacy rendering and load preserve the original until an actual edit', async () => {
  const item = JSON.parse(legacy)[0]
  assert.deepEqual(selection.positionForPage(item, 0, shell).rects, [[10,20,20,50]])
  assert.equal(JSON.stringify([item]), legacy)
  const { open, rows, revisions } = environment()
  rows.set(1, legacy)
  const { reader, window } = await open()
  assert.equal(window.exportAnnotations(), legacy)
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  assert.equal(revisions.get(1), 10)
  const reopened = await open()
  reopened.window.updateAnnotationColor('a', 'blue')
  await reopened.session.flush()
  const saved = JSON.parse(rows.get(1))[0]
  assert.equal(saved.color, 'blue')
  assert.deepEqual(saved.position.rects, [[10,20,20,50]])
  assert.equal(saved.rects, undefined)
})

test('failed save then undo preserves raw whitespace and legacy positions without a revision or draft', async () => {
  for (const raw of [legacy, JSON.stringify(JSON.parse(legacy), null, 2), '[ { "id": "a", "color": "red" } ]']) {
    for (const fallback of [false, true]) {
      const { open, rows, db, revisions, unsaved } = environment()
      rows.set(1, raw)
      const { reader, session, window } = await open()
      const save = db.savePdfAnnotationsJson
      db.savePdfAnnotationsJson = async () => { throw Error('busy') }
      window.updateAnnotationColor('a', 'blue')
      await session.flush()
      if (fallback) delete window.CiteoraAnnotations
      db.savePdfAnnotationsJson = save
      window.undoAnnotation()
      reader.aboutToDisappear()
      await reader.annotationFlushPromise
      assert.equal(rows.get(1), raw)
      assert.equal(revisions.get(1), 10)
      assert.equal(unsaved.size, 0)
    }
  }
})

test('failed migration still permits reading and a later edit uses the original raw baseline', async () => {
  const { open, rows, db, revisions } = environment()
  const original = rows.get(1)
  rows.set(1, JSON.stringify(original))
  const replace = db.replacePdfAnnotationSnapshot
  db.replacePdfAnnotationSnapshot = async () => { throw Error('read only') }
  const { window, session } = await open()
  assert.equal(window.exportAnnotations(), original)
  assert.equal(session.needsSave(), false)
  db.replacePdfAnnotationSnapshot = replace
  window.updateAnnotationColor('a', 'blue')
  await session.flush()
  assert.equal(JSON.parse(rows.get(1))[0].color, 'blue')
  assert.equal(revisions.get(1), 11)
})

test('database guards annotation revisions and commits pending events atomically', async t => {
  const { DatabaseSync } = require('node:sqlite')
  const sql = new DatabaseSync(':memory:')
  t.after(() => sql.close())
  const code = source('ets/model/DBHelper.ets').replace(/^import .*$/gm, '').replace(/^export /gm, '')
  class RdbPredicates {
    constructor(table) { this.table = table }
    equalTo(column, value) { this.column = column; this.value = value }
  }
  const { DBHelper: db, tables } = Function('relationalStore', 'hilog', 'AppStorage',
    stripTypeScriptTypes(code) + '\nreturn {DBHelper, tables: [SQL_CREATE_LOCAL_ARTICLES_TABLE,' +
    'SQL_CREATE_PDF_ANNOTATIONS_TABLE,SQL_CREATE_CLOUD_SYNC_EVENTS_TABLE]}')(
    { RdbPredicates, SecurityLevel: {}, ConflictResolution: {} }, { error() {}, warn() {} },
    { get() {}, setOrCreate() {} })
  sql.exec(tables.join(';') + ';INSERT INTO local_articles (id,dateModified) VALUES (1,10)')
  const cursor = rows => {
    let row
    return {
      goToNextRow: () => !!(row = rows.shift()), close() {}, getColumnIndex: key => Object.keys(row).indexOf(key),
      isColumnNull: i => Object.values(row)[i] === null, getLong: i => Object.values(row)[i],
      getString: i => Object.values(row)[i]
    }
  }
  db.store = {
    beginTransaction: () => sql.exec('BEGIN'), commit: () => sql.exec('COMMIT'), rollBack: () => sql.exec('ROLLBACK'),
    query: p => cursor(sql.prepare('SELECT * FROM '+p.table+' WHERE '+p.column+'=?').all(p.value)),
    querySql: (s, args) => cursor(sql.prepare(s).all(...args)),
    executeSql: (s, args) => sql.prepare(s).run(...args),
    update: (v,p) => sql.prepare('UPDATE '+p.table+' SET dateModified=? WHERE '+p.column+'=?')
      .run(v.dateModified, p.value).changes,
    insert: (table,v) => sql.prepare('INSERT OR REPLACE INTO '+table+' ('+Object.keys(v).join(',')+
      ') VALUES ('+Object.keys(v).map(() => '?').join(',')+')').run(...Object.values(v)).lastInsertRowid
  }
  await db.recordCloudSyncEvent(1, '', 'update')
  assert.equal(await db.hasPendingCloudSyncEventForItem(1), true)
  assert.equal(await db.hasPendingCloudSyncEventForItem(1, '', true), true)
  assert.equal(await db.hasPendingCloudSyncEventForItem(1, 'annotation'), false)
  sql.exec("CREATE TRIGGER busy BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'busy'); END")
  await assert.rejects(db.savePdfAnnotationsJson(1, '[1]', null), /busy/)
  assert.equal(await db.queryPdfAnnotationSnapshot(1), null)
  assert.equal(sql.prepare('SELECT dateModified FROM local_articles').get().dateModified, 10)
  sql.exec('DROP TRIGGER busy')
  const notify = db.notifyCloudChange
  db.notifyCloudChange = () => { throw Error('AppStorage unavailable') }
  const original = await db.savePdfAnnotationsJson(1, '[1]', null)
  db.notifyCloudChange = notify
  assert.equal(sql.prepare('SELECT dateModified FROM local_articles').get().dateModified, 10)
  assert.equal(await db.hasPendingCloudSyncEventForItem(1, 'annotation'), true)
  const concurrent = { annotationsJson: '[2]', modifiedTime: original.modifiedTime }
  assert.equal(await db.replacePdfAnnotationSnapshot(1, original, concurrent), true)
  assert.equal(await db.savePdfAnnotationsJson(1, '[]', original), null)
  assert.equal(await db.queryPdfAnnotationsJson(1), '[2]')
  assert.equal(await db.savePdfAnnotationsJson(1, '[]', null), null)
  assert.equal(await db.savePdfAnnotationsJson(1, '[]', { ...concurrent, modifiedTime: 1 }), null)
  assert.equal(sql.prepare('SELECT count(*) AS n FROM cloud_sync_events').get().n, 2)
  const cutoff = Date.now() + 100
  await db.completeCloudSyncEventsCreatedBefore(cutoff)
  assert.equal(await db.hasPendingCloudSyncEventForItem(1, '', true), false)
  assert.equal(await db.hasPendingCloudSyncEventForItem(1, 'annotation'), true)
  await db.recordCloudSyncEvent(1, 'zip', 'create')
  await db.recordCloudSyncEvent(1, '', 'metadata')
  assert.equal(await db.hasPendingCloudSyncEventForItem(1, '', true), true)
  await db.completePublishedAnnotations(new Map([[1, concurrent.modifiedTime]]), cutoff)
  assert.equal(await db.hasPendingCloudSyncEventForItem(1, 'annotation'), false)
  assert.equal(await db.hasPendingCloudSyncEventForItem(1, 'create'), true)
  assert.equal(await db.hasPendingCloudSyncEventForItem(1, '', true), false)
  const updated = await db.savePdfAnnotationsJson(1, '[3]', concurrent)
  await db.completePublishedAnnotations(new Map([[1, concurrent.modifiedTime]]), cutoff)
  await db.completeCloudSyncEventsCreatedBefore(cutoff)
  assert.equal(await db.hasPendingCloudSyncEventForItem(1, 'annotation'), true)
  // The sync can start before the latest edit but export it after the pull.
  await db.completePublishedAnnotations(new Map([[1, updated.modifiedTime]]), 1)
  assert.equal(await db.hasPendingCloudSyncEventForItem(1, 'annotation'), false)
})

test('undo after a rejected write does not create a fresh revision or draft', async () => {
  for (const conflict of [false, true]) {
    const { open, rows, db, revisions, unsaved } = environment()
    const { reader, window, session } = await open()
    const save = db.savePdfAnnotationsJson
    if (conflict) {
      rows.set(1, '[]')
      revisions.set(1, 20)
    } else {
      db.savePdfAnnotationsJson = async () => { throw Error('busy') }
    }
    window.updateAnnotationColor('a', 'blue')
    await session.flush()
    db.savePdfAnnotationsJson = save
    window.undoAnnotation()
    reader.aboutToDisappear()
    await reader.annotationFlushPromise
    assert.equal(revisions.get(1), conflict ? 20 : 10)
    assert.equal(unsaved.size, 0)
  }
})

test('read failure never creates a writable empty viewer and a retry restores the original', async () => {
  const { open, rows, db } = environment()
  const original = db.queryPdfAnnotationSnapshot
  db.queryPdfAnnotationSnapshot = async () => { throw Error('busy') }
  const { reader, session } = await open()
  assert.equal(session, null)
  assert.equal(reader.annotationLoadFailed, true)
  assert.ok(!reader.documentOpened)
  db.queryPdfAnnotationSnapshot = original
  await reader.initializeReader(++reader.loadToken)
  assert.equal(reader.annotationLoadFailed, false)
  assert.ok(reader.documentOpened)
  assert.equal(reader.annotationBridge.session.json, rows.get(1))
})

test('invalid arrays cannot be replaced by a blank document', async () => {
  for (const value of ['[', 'null', '{}', JSON.stringify('bad'), '[null]', '[1]', '[{"rects":[null]}]',
    '[{"positions":[null]}]', '[{"position":{"rects":[null]}}]', '[{"points":[null]}]']) {
    const { open, rows } = environment()
    rows.set(1, value)
    const { reader } = await open()
    reader.aboutToDisappear()
    assert.equal(reader.annotationLoadFailed, true)
    assert.equal(rows.get(1), value)
  }
})

test('undo after a partial commit writes the previous value even if the last save threw', async () => {
  const { open, rows, db } = environment()
  const original = rows.get(1)
  let writes = 0
  const save = db.savePdfAnnotationsJson
  db.savePdfAnnotationsJson = async (...args) => {
    const result = await save(...args)
    if (++writes === 1) throw Error('sync metadata not committed')
    return result
  }
  const { reader, session, window } = await open()
  window.updateAnnotationColor('a', 'blue')
  await session.flush()
  assert.notEqual(rows.get(1), original)
  window.undoAnnotation()
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  assert.equal(rows.get(1), original)
  assert.equal(writes, 2)
})

test('undo after a lost save response and failed confirmation resolves the attempted value first', async () => {
  for (const committed of [true, false]) {
    const { open, rows, db, revisions, unsaved } = environment()
    const { reader, session, window } = await open()
    const original = rows.get(1)
    const save = db.savePdfAnnotationsJson
    const read = db.queryPdfAnnotationSnapshot
    db.savePdfAnnotationsJson = async (...args) => {
      if (committed) await save(...args)
      throw Error('save response unavailable')
    }
    db.queryPdfAnnotationSnapshot = async () => { throw Error('offline') }
    window.updateAnnotationColor('a', 'blue')
    await session.flush()
    window.undoAnnotation()
    await session.flush()
    assert.equal(session.needsSave(), true)
    db.savePdfAnnotationsJson = save
    db.queryPdfAnnotationSnapshot = read
    reader.aboutToDisappear()
    await reader.annotationFlushPromise
    assert.equal(rows.get(1), original)
    assert.equal(revisions.get(1), committed ? 12 : 10)
    assert.equal(unsaved.size, 0)
  }
})

test('closing snapshot retries a transient failure without the live bridge', async () => {
  const { open, rows, db, notices } = environment()
  let writes = 0
  const save = db.savePdfAnnotationsJson
  db.savePdfAnnotationsJson = async (...args) => {
    if (++writes === 1) throw Error('busy')
    return save(...args)
  }
  const { reader, window } = await open()
  delete window.CiteoraAnnotations
  window.deleteAnnotationById('a')
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  assert.equal(writes, 2)
  assert.equal(rows.get(1), '[]')
  assert.equal(notices.length, 0)
})

test('persistent failure reports unsaved edits and retries only the original article on reopen', async () => {
  const { open, rows, db, notices, unsaved } = environment()
  const save = db.savePdfAnnotationsJson
  db.savePdfAnnotationsJson = async () => { throw Error('busy') }
  const { reader, window } = await open()
  window.updateAnnotationColor('a', 'blue')
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  assert.equal(unsaved.size, 1)
  assert.deepEqual(notices, ['app.string.pdf_annotations_save_pending'])
  assert.equal(JSON.parse(rows.get(1))[0].color, 'red')
  db.savePdfAnnotationsJson = save
  await open(2)
  assert.equal(rows.get(2), '[]')
  const reopened = await open()
  assert.equal(unsaved.size, 0)
  assert.equal(JSON.parse(rows.get(1))[0].color, 'blue')
  assert.equal(reopened.window.exportAnnotations(), rows.get(1))
})

for(const wrapped of [false,true])test('undo survives reordered keys on confirmation, legacy wrapper: '+wrapped,async()=>{
  const {open,db,rows,revisions,unsaved,notices,decisions}=environment()
  const {reader,session,window}=await open()
  const save=db.savePdfAnnotationsJson,read=db.queryPdfAnnotationSnapshot
  db.savePdfAnnotationsJson=async(...args)=>{await save(...args);throw Error('offline')}
  db.queryPdfAnnotationSnapshot=async()=>{throw Error('offline')}
  window.updateAnnotationColor('a','blue')
  await session.flush()
  window.undoAnnotation()
  await session.flush()
  const json='[{"color":"blue","id":"a"}]'
  const other=wrapped?JSON.stringify(json):json
  rows.set(1,other)
  revisions.set(1,99)
  db.savePdfAnnotationsJson=save
  db.queryPdfAnnotationSnapshot=read
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  assert.equal(rows.get(1),other)
  assert.equal(revisions.get(1),99)
  assert.equal(JSON.parse(unsaved.get(1)[0].json)[0].color,'red')
  assert.deepEqual(notices,['app.string.pdf_annotations_save_pending'])
  decisions.push(dialog=>dialog.secondaryButton.action())
  await open()
  assert.equal(JSON.parse(rows.get(1))[0].color,'red')
  assert.equal(revisions.get(1),100)
})

test('draft recovery ignores nested key order but preserves array order and exact CAS bytes',async()=>{
  for(const mode of ['baseline','committed','array','revision']){
    const {open,rows,db,revisions,unsaved}=environment()
    const save=db.savePdfAnnotationsJson
    const item={id:'a',color:'red',custom:{b:2,a:[1,2]}}
    rows.set(1,JSON.stringify([item]))
    db.savePdfAnnotationsJson=async()=>{throw Error('busy')}
    const {reader,window}=await open()
    window.updateAnnotationColor('a','blue')
    reader.aboutToDisappear()
    await reader.annotationFlushPromise
    assert.equal(unsaved.size,1)
    db.savePdfAnnotationsJson=save
    const committed=mode==='committed'
    const raw=JSON.stringify([{custom:{a:mode==='array'?[2,1]:[1,2],b:2},color:committed?'blue':'red',id:'a'}],null,1)
    rows.set(1,JSON.stringify(raw))
    if(committed||mode==='revision')revisions.set(1,11)
    await open()
    assert.equal(unsaved.size,mode==='array'||mode==='revision'?1:0,mode)
    if(mode==='baseline')assert.equal(JSON.parse(rows.get(1))[0].color,'blue')
    else assert.equal(rows.get(1),raw)
    assert.equal(revisions.get(1),mode==='array'?10:11)
  }
})

test('dismissed recovery keeps the draft while opening the current document, then allows discarding it', async () => {
  const { open, rows, db, unsaved, decisions } = environment()
  const save = db.savePdfAnnotationsJson
  db.savePdfAnnotationsJson = async () => { throw Error('busy') }
  const { reader, window } = await open()
  window.deleteAnnotationById('a')
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  db.savePdfAnnotationsJson = save
  const other = '[{"id":"another"}]'
  rows.set(1, other)
  const next = await open()
  assert.equal(next.reader.annotationLoadFailed, false)
  assert.equal(next.reader.documentOpened, true)
  assert.equal(next.window.exportAnnotations(), other)
  assert.equal(rows.get(1), other)
  assert.equal(unsaved.size, 1)
  decisions.push(dialog => dialog.primaryButton.action())
  await open()
  assert.equal(unsaved.size, 0)
  assert.equal(rows.get(1), other)
})

test('active save retry and close respect a concurrent edit until the user explicitly recovers the draft', async () => {
  const { open, rows, db, unsaved, revisions, decisions } = environment()
  const save = db.savePdfAnnotationsJson
  const { reader, session, window } = await open()
  db.savePdfAnnotationsJson = async () => { throw Error('busy') }
  window.updateAnnotationColor('a', 'blue')
  await session.flush()
  const other = '[{"id":"a","color":"green"},{"id":"extra"}]'
  rows.set(1, other)
  revisions.set(1, 20)
  db.savePdfAnnotationsJson = save
  await session.flush()
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  assert.equal(rows.get(1), other)
  assert.equal(unsaved.size, 1)
  decisions.push(dialog => dialog.secondaryButton.action())
  const next = await open()
  assert.equal(unsaved.size, 0)
  assert.equal(JSON.parse(next.window.exportAnnotations())[0].color, 'blue')
  assert.equal(rows.get(1), next.window.exportAnnotations())
  assert.equal(revisions.get(1), 21)
})

test('a second failed save after dismissing a conflict does not overwrite the earlier draft', async () => {
  const { open, rows, db, revisions, unsaved, decisions } = environment()
  const first = await open()
  first.window.updateAnnotationColor('a', 'blue')
  rows.set(1, '[{"id":"a","color":"green"}]')
  revisions.set(1, 20)
  first.reader.aboutToDisappear()
  await first.reader.annotationFlushPromise
  const second = await open()
  const save = db.savePdfAnnotationsJson
  db.savePdfAnnotationsJson = async () => { throw Error('offline') }
  second.window.updateAnnotationColor('a', 'yellow')
  second.reader.aboutToDisappear()
  await second.reader.annotationFlushPromise
  assert.equal(unsaved.get(1).length, 2)
  db.savePdfAnnotationsJson = save
  const recovered = await open()
  assert.equal(JSON.parse(recovered.window.exportAnnotations())[0].color, 'yellow')
  assert.equal(unsaved.get(1).length, 1)
  recovered.reader.aboutToDisappear()
  await recovered.reader.annotationFlushPromise
  decisions.push(dialog => dialog.secondaryButton.action())
  const earlier = await open()
  assert.equal(JSON.parse(earlier.window.exportAnnotations())[0].color, 'blue')
  assert.equal(unsaved.size, 0)
})

test('a remote edit during the conflict dialog is read before opening or applying a draft', async () => {
  for (const choice of ['primaryButton', 'secondaryButton']) {
    const { open, rows, revisions, unsaved, decisions } = environment()
    const first = await open()
    first.window.updateAnnotationColor('a', 'blue')
    rows.set(1, '[{"id":"a","color":"green"}]')
    revisions.set(1, 20)
    first.reader.aboutToDisappear()
    await first.reader.annotationFlushPromise
    decisions.push(dialog => {
      rows.set(1, '[]')
      revisions.set(1, 30)
      dialog[choice].action()
    })
    const next = await open()
    assert.equal(next.window.exportAnnotations(), '[]')
    assert.equal(revisions.get(1), 30)
    assert.equal(unsaved.size, choice === 'primaryButton' ? 0 : 1)
  }
})

test('recovery recognizes a partial commit followed by a failed undo write', async () => {
  const { open, rows, db } = environment()
  const save = db.savePdfAnnotationsJson
  const initial = rows.get(1)
  let writes = 0
  db.savePdfAnnotationsJson = async (...args) => {
    if (++writes === 1) await save(...args)
    throw Error('busy')
  }
  const { reader, window, session } = await open()
  window.updateAnnotationColor('a', 'blue')
  await session.flush()
  window.undoAnnotation()
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  assert.notEqual(rows.get(1), initial)
  db.savePdfAnnotationsJson = save
  const next = await open()
  assert.equal(next.window.exportAnnotations(), initial)
  assert.equal(rows.get(1), initial)
})

test('late page shells migrate legacy rects on real edits and retain the original on undo', async()=>{
  let ready=false
  const {open,rows}=environment(()=>ready)
  rows.set(1,legacy)
  const {window,session}=await open()
  ready=true
  assert.equal(window.exportAnnotations(),legacy)
  window.updateAnnotationColor('a','blue')
  await session.flush()
  const item=JSON.parse(rows.get(1))[0]
  assert.deepEqual(item.position.rects,[[10,20,20,50]])
  assert.equal(item.rects,undefined)
  window.undoAnnotation()
  await session.flush()
  assert.equal(rows.get(1),legacy)
})

test('failed confirmation cannot adopt an identical competing revision after undo',async()=>{
  for(const committed of [true,false]){
    const {open,db,rows,revisions}=environment()
    const {reader,session,window}=await open()
    const save=db.savePdfAnnotationsJson,read=db.queryPdfAnnotationSnapshot
    db.savePdfAnnotationsJson=async(...args)=>{if(committed)await save(...args);throw Error('offline')}
    db.queryPdfAnnotationSnapshot=async()=>{throw Error('offline')}
    window.updateAnnotationColor('a','blue')
    await session.flush()
    const other=session.json
    window.undoAnnotation()
    await session.flush()
    rows.set(1,other)
    revisions.set(1,99)
    db.savePdfAnnotationsJson=save
    db.queryPdfAnnotationSnapshot=read
    reader.aboutToDisappear()
    await reader.annotationFlushPromise
    assert.equal(rows.get(1),other)
    assert.equal(revisions.get(1),99)
  }
})

test('viewer annotation shapes survive validation, editing and persistence',async()=>{
  const {open,rows}=environment()
  const first={pageIndex:0,rects:[selection.localRectToPdf({left:5,top:8,right:60,bottom:9},shell._citeoraTextModel.viewport)]}
  const second={pageIndex:1,rects:[[10,20,40,60],[10,60,30,70]]}
  const list=['ink','note','text','area','textHighlight','underline'].map((type,i)=>{
    const item={id:'id'+i,page:1,type,color:'#ef5350',x:0.2,y:0.1,w:0.3,h:0.5,text:'text',points:[]}
    if(type==='ink')Object.assign(item,{points:[{x:0.1,y:0.1},{x:0.2,y:0.3}],strokeWidth:5})
    if(type==='textHighlight'||type==='underline'){
      Object.assign(item,{schemaVersion:2,position:first,selection:{anchor:{},head:{}}})
      if(type==='underline')item.positions=[first,second]
    }
    return item
  })
  rows.set(1,JSON.stringify(list))
  const {window,session}=await open()
  assert.deepEqual(JSON.parse(window.exportAnnotations()),list)
  window.updateAnnotationColor('id0','blue')
  await session.flush()
  list[0].color='blue'
  assert.deepEqual(JSON.parse(rows.get(1)),list)
})

test('invalid or colliding annotation IDs cannot replace a live document or pass the reader bridge',async()=>{
  const {open,rows}=environment()
  const {window,session}=await open()
  const original=rows.get(1)
  for(const list of [[{}],[{id:' '}],[{id:false}],[{id:'a'},{id:'a'}],[{id:7},{id:'7'}]]) {
    const text=JSON.stringify(list)
    assert.equal(PdfAnnotationSnapshot.validPayload(list),false)
    assert.throws(()=>window.loadAnnotations(list,999,0),/Invalid PDF annotation/)
    session.accept(1,text)
    assert.equal(session.json,original)
    assert.equal(window.exportAnnotations(),original)
    rows.set(2,text)
    const invalid=await open(2)
    assert.equal(invalid.reader.annotationLoadFailed,true)
    assert.equal(rows.get(2),text)
  }
  window.updateAnnotationColor('a','blue')
  await session.flush()
  assert.equal(JSON.parse(rows.get(1))[0].color,'blue')
})

test('cross-page edits keep converted coordinates after releasing the old page, undo still restores legacy bytes',async()=>{
  let currentPage=0
  const {open,rows}=environment(selector=>selector.includes('data-page="'+currentPage+'"'))
  const pages=JSON.parse(legacy)
  pages.push({...pages[0],id:'b',page:20})
  const original=JSON.stringify(pages)
  rows.set(1,original)
  const {window,session}=await open()
  currentPage=1
  window.updateAnnotationColor('a','blue')
  await session.flush()
  assert.ok(JSON.parse(rows.get(1))[0].position)
  currentPage=20
  window.updateAnnotationColor('b','purple')
  await session.flush()
  for(const item of JSON.parse(rows.get(1))) {
    assert.equal(item.position.pageIndex,item.page-1)
    assert.equal(item.rects,undefined)
  }
  window.undoAnnotation()
  window.undoAnnotation()
  await session.flush()
  assert.equal(rows.get(1),original)
})

test('final snapshot includes geometry prepared after the last edit but never writes a read-only migration',async()=>{
  for(const edited of [true,false]) {
    let ready=false
    const {open,rows,revisions}=environment(()=>ready)
    rows.set(1,legacy)
    const {window,session,reader}=await open()
    if(edited){
      window.updateAnnotationColor('a','blue')
      await session.flush()
      assert.ok(JSON.parse(rows.get(1))[0].rects)
    }
    ready=true
    reader.aboutToDisappear()
    await reader.annotationFlushPromise
    if(edited){
      const row=JSON.parse(rows.get(1))[0]
      assert.equal(row.color,'blue')
      assert.equal(row.position.pageIndex,0)
      assert.equal(row.rects,undefined)
    } else {
      assert.equal(rows.get(1),legacy)
      assert.equal(revisions.get(1),10)
    }
  }
})

test('invalid legacy rectangles and ink points cannot corrupt an editable document', async()=>{
  const {open,rows}=environment()
  const {session,window}=await open()
  const original=rows.get(1)
  for(const fields of [{rects:[{}]},{rects:[{x:0,y:0.5,w:0.1,h:null}]},
    {rects:[{x:0,y:0.5,w:'bad',h:0.1}]},{points:[{x:1}]},{points:[{x:null,y:0.2}]}]){
    const list=[...JSON.parse(original),{id:'bad',type:'textHighlight',page:1,...fields}]
    assert.equal(PdfAnnotationSnapshot.validPayload(list),false)
    assert.throws(()=>window.loadAnnotations(list,999,0),/Invalid PDF annotation/)
    session.accept(99,JSON.stringify(list))
    assert.equal(session.json,original)
    assert.equal(window.exportAnnotations(),original)
  }
  window.updateAnnotationColor('a','blue')
  await session.flush()
  assert.equal(JSON.parse(rows.get(1))[0].color,'blue')
  const old=JSON.parse(legacy)
  old[0].rects[0]={x:'0.1',y:'0.2',w:'0.1',h:'0.3'}
  assert.ok(PdfAnnotationSnapshot.validPayload(old))
  window.loadAnnotations(old,session.id,session.revision)
  window.updateAnnotationColor('a','green')
  await session.flush()
  assert.deepEqual(JSON.parse(rows.get(1))[0].position.rects,[[10,20,20,50]])
})

test('polling persists late legacy geometry on close without rewriting an undone edit',async()=>{
  for(const undo of [false,true]){
    let ready=false
    const {open,rows}=environment(()=>ready)
    rows.set(1,legacy)
    const {window,reader,session}=await open()
    delete window.CiteoraAnnotations
    window.updateAnnotationColor('a','blue')
    await reader.syncViewerState()
    await session.flush()
    assert.equal(JSON.parse(rows.get(1))[0].color,'blue')
    if(undo) window.undoAnnotation()
    ready=true
    reader.aboutToDisappear()
    await reader.annotationFlushPromise
    if(undo) assert.equal(rows.get(1),legacy)
    else assert.deepEqual(JSON.parse(rows.get(1))[0].position.rects,[[10,20,20,50]])
  }
})

test('left-click popup consumes a nested rect once and edits string and numeric annotation IDs',async()=>{
  for(const id of ["a'b",7]){
    const {open,rows}=environment()
    const item={id,color:'#fed123',type:'textHighlight',text:'Example',position:{pageIndex:0,rects:[[2,3,4,5]]}}
    rows.set(1,JSON.stringify([item]))
    const {window,reader,session,context}=await open()
    window.innerWidth=400
    context.rememberAnnotationClick(item,{clientX:160,clientY:120})
    await reader.syncViewerState()
    assert.equal(reader.popupMode,'annotation')
    assert.equal(reader.annotationPopupText,'Example')
    assert.equal(reader.annotationPopupX,320)
    assert.equal(reader.annotationPopupY,240)
    assert.equal(window.getClickedAnnotation(),'null')
    assert.equal(context.selectedAnnotationId,id)
    reader.onAnnotationPopupColorChange('#dd0000')
    await session.flush()
    assert.equal(JSON.parse(rows.get(1))[0].color,'#dd0000')
    reader.onAnnotationPopupDelete()
    await session.flush()
    assert.equal(rows.get(1),'[]')
  }
})

test('a delayed popup result cannot select an annotation after a document switch',async()=>{
  const {open}=environment()
  const {reader,window,context}=await open()
  context.rememberAnnotationClick({id:'a'},{clientX:50,clientY:40})
  const request=reader.controller.runJavaScript
  reader.controller.runJavaScript=async code=>{
    const result=await request(code)
    if(code==='window.getClickedAnnotation()') reader.annotationBridge.session=null
    return result
  }
  await reader.syncViewerState()
  assert.equal(window.getClickedAnnotation(),'null')
  assert.equal(reader.popupMode,'')
})

test('commit lost before assigning a receipt preserves undo as an explicit recovery choice',async()=>{
  const {open,rows,db,unsaved,notices,decisions}=environment()
  const {window,session,reader}=await open()
  const original=rows.get(1)
  const save=db.savePdfAnnotationsJson
  db.savePdfAnnotationsJson=async(id,json,expected)=>{
    await save(id,json,expected)
    throw Error('no receipt')
  }
  window.updateAnnotationColor('a','blue')
  await session.flush()
  db.savePdfAnnotationsJson=save
  window.undoAnnotation()
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  assert.equal(unsaved.get(1)[0].json,original)
  assert.deepEqual(notices,['app.string.pdf_annotations_save_pending'])
  assert.equal(JSON.parse(rows.get(1))[0].color,'blue')
  let asked=false
  decisions.push(dialog=>{asked=true;dialog.secondaryButton.action()})
  await open()
  assert.ok(asked)
  assert.equal(rows.get(1),original)
  assert.equal(unsaved.size,0)
})

test('position validation rejects invisible highlights without discarding existing annotations',async()=>{
  const {open,rows}=environment()
  const {window,session}=await open()
  const original=rows.get(1)
  const valid={pageIndex:0,rects:[[1,2,3,4]]}
  for(const type of ['textHighlight','underline']){
    const item={id:'bad',type}
    for(const fields of [{positions:[{}]},{position:{...valid,pageIndex:-1}},{position:{...valid,pageIndex:0.4}},
      {position:{rects:valid.rects}},{position:{pageIndex:0,rects:[]}},{position:valid,positions:[]},
      {position:valid,positions:[valid,{}]},{positions:[{pageIndex:0,rects:[[0,1,2]]}]},
      {position:{pageIndex:0,rects:[[0,1,0,1]]}},{page:1,rects:[]},{}]){
      const list=[{...item,...fields}]
      assert.equal(PdfAnnotationSnapshot.validPayload(list),false,JSON.stringify(list))
      assert.throws(()=>window.loadAnnotations(list,99,0),/Invalid PDF annotation/)
      session.accept(99,JSON.stringify(list))
      assert.equal(session.json,original)
      assert.equal(window.exportAnnotations(),original)
    }
    assert.equal(PdfAnnotationSnapshot.validPayload([{...item,positions:[{...valid,pageIndex:'0'}]}]),true)
  }
})

test('a damaged stored annotation opens the PDF read-only without saving a blank collection or losing drafts',async()=>{
  const {open,rows,unsaved,pages}=environment()
  const bad='[{"id":"bad","type":"textHighlight","page":1,"rects":[{}]}]'
  const draft={json:'[{"id":"pending"}]'}
  unsaved.set(1,[draft])
  rows.set(1,bad)
  const {reader,session,window}=await open()
  assert.ok(reader.documentOpened)
  assert.ok(session.readOnly)
  session.accept(10,'[{"id":"new"}]')
  assert.equal(session.needsSave(),false)
  assert.equal(window.exportAnnotations(),'[]')
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  assert.equal(rows.get(1),bad)
  assert.equal(pages.get(1),7)
  assert.equal(unsaved.get(1)[0],draft)
})

test('rendering caches late legacy coordinates before the page model is recycled',async()=>{
  for(const edit of [false,true]){
    let ready=false
    const {open,rows}=environment(()=>ready)
    const list=JSON.parse(legacy)
    list[0].type='textHighlight'
    const stored=JSON.stringify(list)
    rows.set(1,stored)
    const {window,reader,context}=await open()
    delete window.CiteoraAnnotations
    if(edit)window.updateAnnotationColor('a','blue')
    await reader.syncViewerState()
    ready=true
    const page={...shell,dataset:{page:'1'},querySelector:()=>({appendChild(){}}),
      _citeoraTextModel:{viewport:{...shell._citeoraTextModel.viewport,convertToViewportPoint:(x,y)=>[x,y]}}}
    Object.assign(context,{updateShellToolState(){},document:{createElement:()=>({style:{},dataset:{},addEventListener(){}})},colorWithAlpha:()=>''})
    context.renderAnnotations(page)
    ready=false
    page._citeoraTextModel=null
    reader.aboutToDisappear()
    await reader.annotationFlushPromise
    if(edit)assert.deepEqual(JSON.parse(rows.get(1))[0].position.rects,[[10,20,20,50]])
    else assert.equal(rows.get(1),stored)
  }
})

test('polling cannot open a popup for an annotation removed before the click was consumed',async()=>{
  const {open}=environment()
  const {window,reader,context}=await open()
  context.rememberAnnotationClick({id:'a'},{clientX:11,clientY:17})
  window.deleteAnnotationById('a')
  await reader.syncViewerState()
  assert.equal(reader.popupMode,'')
  assert.equal(context.selectedAnnotationId,'')
})

test('numeric id zero works with keyboard and context menu deletion',async()=>{
  const {open,rows}=environment()
  rows.set(1,'[{"id":0},{"id":1}]')
  const {window,context}=await open()
  window.selectAnnotationById(0)
  context.documentHandle={}
  let key,click
  context.annotationMenuDelete={addEventListener:(name,fn)=>{if(name==='click')click=fn}}
  context.document={addEventListener:(name,fn)=>{if(name==='keydown')key=fn}}
  context.hideAnnotationContextMenu=()=>{}
  vm.runInContext(part(html,"    annotationMenuDelete.addEventListener('pointerdown'", "      if (key === 'ArrowRight'")+"    });",context)
  const event={key:'Delete',stopPropagation(){},preventDefault(){}}
  key(event)
  assert.deepEqual(JSON.parse(window.exportAnnotations()),[{id:1}])
  window.undoAnnotation()
  context.contextMenuAnnotationId=0
  click(event)
  assert.deepEqual(JSON.parse(window.exportAnnotations()),[{id:1}])
})

test('invisible ink and off-page legacy highlights cannot replace a live snapshot',async()=>{
  const {open,rows}=environment()
  const {session,window}=await open()
  const point={x:0,y:1}
  const ink={id:'bad',type:'ink',page:1}
  const mark={id:'bad',type:'textHighlight',page:1}
  for(const item of [ink,{...ink,points:[]},{...ink,points:[point]},{...ink,points:[point,point],page:0},
    {...ink,points:[point,{x:0.5,y:0.5}],positions:[]},
    {...ink,points:[point,{x:0.5,y:0.5}],position:{pageIndex:-1}},
    {id:1,type:'note',x:0.1,y:0.2},{id:1,type:'area',page:0,x:0.1,y:0.1,w:0.2,h:0.4},
    {id:1,type:'note',page:1,x:1,y:0.5},{id:1,type:'text',page:1,x:0.5,y:1},
    {id:1,type:'text',page:1,x:0.2,y:0.1,positions:[]},
    {id:1,type:'area',page:1,x:0.1,y:0.1,w:0,h:0.4},
    {...ink,points:[point,{x:1.5,y:1}]},{...mark,rects:[{x:1.9,y:0.2,w:0.1,h:0.1}]},
    {...mark,type:'underline',rects:[{x:0.3,y:-0.5,w:0.3,h:0.5}]}]){
    assert.equal(PdfAnnotationSnapshot.validPayload([item]),false)
    assert.throws(()=>window.loadAnnotations([item],1,20),/Invalid PDF annotation/)
    session.accept(20,JSON.stringify([item]))
    assert.equal(session.json,rows.get(1))
    assert.equal(window.exportAnnotations(),rows.get(1))
  }
  const clipped=[{...mark,rects:[{x:-0.05,y:0.9,w:0.1,h:0.2}]}]
  assert.equal(PdfAnnotationSnapshot.validPayload(clipped),true)
  window.loadAnnotations(clipped,session.id,0)
})

test('a newer text-layer click owns keyboard deletion even before an older popup poll completes',async()=>{
  for(const oldId of [0,'A'])for(const pending of [false,true]){
    const {open,rows}=environment()
    const list=[oldId,'B'].map(id=>({id,type:'textHighlight',position:{pageIndex:0,rects:[[2,3,4,5]]}}))
    rows.set(1,JSON.stringify(list))
    const {reader,window,context,session}=await open()
    const handlers={}
    Object.assign(context,{annotationTool:'select',documentHandle:{},hideSelectionColorMenu(){},
      annotationMenuDelete:{addEventListener(){}},
      document:{addEventListener:(key,fn)=>handlers[key]=fn},
      findAnnotationAtPoint:(_,x)=>JSON.stringify({annotationId:x===1?oldId:'B'})})
    vm.runInContext(part(html,"    annotationMenuDelete.addEventListener('pointerdown'", "      if (key === 'ArrowRight'")+"    });",context)
    vm.runInContext(part(html,'    function bindTextSelectionEvents(', "    document.addEventListener('selectionchange'"),context)
    context.bindTextSelectionEvents({addEventListener:(key,fn)=>handlers[key]=fn},{dataset:{page:1}})
    const click=x=>handlers.pointerdown({button:0,clientX:x,clientY:20})
    click(1)
    if(pending){
      const run=reader.controller.runJavaScript
      reader.controller.runJavaScript=async code=>{
        const result=await run(code)
        if(code==='window.getClickedAnnotation()')click(2)
        return result
      }
      await reader.syncViewerState()
      assert.equal(reader.popupMode,'')
    }else{
      await reader.syncViewerState()
      reader.dismissReaderPopup()
      click(2)
    }
    handlers.keydown({key:'Delete',preventDefault(){}})
    await session.flush()
    assert.deepEqual(JSON.parse(rows.get(1)).map(x=>x.id),[oldId])
    assert.equal(window.getClickedAnnotation(),'null')
  }
})

test('a context menu owns keyboard deletion even with a pending left-click on another highlight',async()=>{
  for(const target of [0,'B']){
    const {open,rows}=environment()
    const list=['A',target].map(id=>({id,type:'textHighlight',position:{pageIndex:0,rects:[[2,3,4,5]]}}))
    rows.set(1,JSON.stringify(list))
    const {context,window,session}=await open()
    let key
    Object.assign(context,{annotationPalette:[],annotationMenuTitle:{},annotationMenuColors:{},
      addAnnotationStyleOptions(){},annotationContextMenu:{style:{},getBoundingClientRect:()=>({width:100,height:80})},
      clamp:x=>x,documentHandle:{},hideSelectionColorMenu(){},hideAnnotationContextMenu(){},
      annotationMenuDelete:{addEventListener(){}},document:{addEventListener:(name,f)=>{if(name==='keydown')key=f}}})
    vm.runInContext(part(html,'    function showAnnotationContextMenu(', "      if (key === 'ArrowRight'")+"    });",context)
    context.rememberAnnotationClick(list[0],{clientX:10,clientY:10})
    context.showAnnotationContextMenu(list[1],20,20)
    key({key:'Delete',preventDefault(){}})
    await session.flush()
    assert.deepEqual(JSON.parse(rows.get(1)).map(x=>x.id),['A'])
    assert.equal(window.getClickedAnnotation(),'null')
  }
})

test('native popup commands cannot edit an undone annotation before the next poll',async()=>{
  for(const bridge of [true,false]){
    const {open,rows}=environment()
    const {reader,context,window,session}=await open()
    window.updateAnnotationColor('a','blue')
    context.rememberAnnotationClick({id:'a'},{clientX:10,clientY:10})
    await reader.syncViewerState()
    assert.equal(reader.popupMode,'annotation')
    if(!bridge)delete window.CiteoraAnnotations
    window.undoAnnotation()
    if(bridge)assert.equal(reader.popupMode,'')
    // A later click on the same ID cannot authorize a command from a stale menu.
    context.rememberAnnotationClick({id:'a'},{clientX:10,clientY:10})
    reader.onAnnotationPopupColorChange('green')
    reader.onAnnotationPopupDelete()
    assert.equal(JSON.parse(context.snapshotAnnotations())[0].color,'red')
    await reader.syncViewerState()
    await session.flush()
    assert.equal(JSON.parse(rows.get(1))[0].color,'red')
  }
})

test('undo, redo and reload dismiss the context menu and clear pending native clicks',async()=>{
  const {open,rows}=environment()
  const list=['a',0].map(id=>({id,type:'note',page:1,x:0.1,y:0.1,color:'red'}))
  rows.set(1,JSON.stringify(list))
  const {context,window}=await open()
  const menu={hidden:true}
  context.annotationContextMenu=menu
  vm.runInContext(part(html,'    function hideAnnotationContextMenu()', '    function hideSelectionColorMenu()'),context)
  window.updateAnnotationColor('a','blue')
  for(const action of ['undoAnnotation','redoAnnotation','loadAnnotations']){
    menu.hidden=false
    context.contextMenuAnnotationId=0
    context.selectedAnnotationId=0
    context.rememberAnnotationClick(list[1],{clientX:10,clientY:20})
    if(action==='loadAnnotations')assert.equal(window.loadAnnotations(list,99,1),'2')
    else assert.equal(window[action](),'ok')
    assert.equal(menu.hidden,true)
    assert.equal(context.contextMenuAnnotationId,'')
    assert.equal(window.deleteSelectedAnnotation(),'empty')
    assert.equal(window.getClickedAnnotation(),'null')
    assert.equal(JSON.parse(window.exportAnnotations()).length,2)
  }
})

test('selecting a second area closes the previous context menu before bubbling is stopped',async()=>{
  const {open,rows}=environment()
  const list=['a','b'].map(id=>({id,type:'area',page:1,x:0.1,y:0.1,w:0.2,h:0.2}))
  rows.set(1,JSON.stringify(list))
  const {context,window}=await open()
  let capture
  const menu={hidden:false,contains:()=>false}
  Object.assign(context,{annotationContextMenu:menu,contextMenuAnnotationId:'a',
    document:{addEventListener:(name,fn,phase)=>{if(name==='pointerdown'&&phase===true)capture=fn}}})
  vm.runInContext(part(html,'    function hideAnnotationContextMenu()', '    function hideSelectionColorMenu()')+
    part(html.replaceAll('\r',''),"    document.addEventListener('pointerdown', function (event) {\n      if (!annotationContextMenu.hidden",
      "    document.addEventListener('contextmenu', function (event) {")+
    part(html,'    function selectAnnotation(item, event)', '    function renderAnnotations(shell)'),context)
  const event={target:{},stopPropagation(){}}
  capture(event)
  context.selectAnnotation(list[1],event)
  assert.equal(menu.hidden,true)
  assert.equal(context.contextMenuAnnotationId,'')
  window.deleteSelectedAnnotation()
  assert.deepEqual(JSON.parse(window.exportAnnotations()).map(a=>a.id),['a'])
})

test('moving and resizing an area each add just one undo step and keep tiny legacy anchors visible',async()=>{
  for(const kind of ['move','se']){
    const {open,rows}=environment()
    const box={id:0,type:'area',page:1,x:0.3,y:0.4,w:Number.MIN_VALUE,h:0.1}
    rows.set(1,JSON.stringify([box,{id:1,type:'note',page:1,color:'red',x:0.3,y:0.4}]))
    const {context,window,session}=await open()
    const handlers={},down={}
    const layer={appendChild(){},setPointerCapture(){},removeEventListener(){},addEventListener:(k,fn)=>handlers[k]=fn}
    const page={...shell,dataset:{page:'1'},querySelector:()=>layer,getBoundingClientRect:()=>({width:100,height:100})}
    Object.assign(context,{clamp:(v,min,max)=>Math.max(min,Math.min(v,max)),updateShellToolState(){},
      document:{createElement:()=>({style:{},dataset:{},appendChild(){},addEventListener(k,f){
        if(k==='pointerdown'&&this.dataset.dir)down[this.dataset.dir]=f
        if(k==='pointerdown'&&this.style.cursor==='move')down.move??=f
      }})}})
    window.updateAnnotationColor(1,'blue')
    window.selectAnnotationById(0)
    context.renderAnnotations(page)
    down[kind]({pointerId:1,button:0,clientX:30,clientY:40,target:{classList:{contains:()=>false}},
      preventDefault(){},stopPropagation(){},stopImmediatePropagation(){}})
    handlers.pointermove({pointerId:1,clientX:50,clientY:60})
    handlers.pointermove({pointerId:1,clientX:155,clientY:150})
    handlers.pointerup({pointerId:1})
    const after=JSON.parse(window.exportAnnotations())
    assert.ok(after[0].x<1&&after[0].y<1)
    assert.notDeepEqual(after[0],box)
    assert.equal(window.undoAnnotation(),'ok')
    const prior=JSON.parse(window.exportAnnotations())
    assert.deepEqual(prior[0],box)
    assert.equal(prior[1].color,'blue')
    assert.equal(window.redoAnnotation(),'ok')
    window.updateAnnotationColor(1,'green')
    await session.flush()
    assert.equal(JSON.parse(rows.get(1))[1].color,'green')
  }
})

test('dragging area edges past the page bounds preserves the next annotation edit',async()=>{
  const {open,rows}=environment()
  rows.set(1,JSON.stringify([{id:0,type:'area',page:1,x:0.7,y:0.7,w:0.2,h:0.2},
    {id:1,type:'note',page:1,color:'red',x:0.3,y:0.4}]))
  const {context,window,reader}=await open()
  const handlers={},handles={}
  const layer={appendChild(){},setPointerCapture(){},removeEventListener(){},addEventListener:(k,fn)=>handlers[k]=fn}
  const page={...shell,dataset:{page:'1'},querySelector:()=>layer,getBoundingClientRect:()=>({width:100,height:100})}
  Object.assign(context,{clamp:(v,min,max)=>Math.max(min,Math.min(v,max)),updateShellToolState(){},
    document:{createElement:()=>({style:{},dataset:{},appendChild(){},addEventListener(k,f){
      if(k==='pointerdown'&&this.dataset.dir)handles[this.dataset.dir]=f
    }})}})
  window.selectAnnotationById(0)
  for(const [dir,start,end] of [['se',90,110],['nw',70,105],['nw',98,-30],['se',100,-10]]){
    context.renderAnnotations(page)
    handles[dir]({pointerId:1,button:0,clientX:start,clientY:start,preventDefault(){},stopPropagation(){},stopImmediatePropagation(){}})
    handlers.pointermove({pointerId:1,clientX:end,clientY:end})
    handlers.pointerup({pointerId:1})
    const box=JSON.parse(window.exportAnnotations())[0]
    assert.ok(box.x>=0&&box.y>=0&&box.w>0&&box.h>0&&box.x+box.w<=1&&box.y+box.h<=1)
  }
  window.updateAnnotationColor(1,'blue')
  reader.aboutToDisappear()
  await reader.annotationFlushPromise
  assert.equal(JSON.parse(rows.get(1))[1].color,'blue')
})

test('legacy local area overflow and edge anchors remain editable without a write on open',async()=>{
  for(const wrapped of [false,true]){
    const {open,rows}=environment()
    const list=[{id:'a',type:'area',page:1,x:1.05,y:-0.2,w:0.05,h:0.1},
      {id:'b',type:'note',page:1,x:1,y:1,color:'red'}]
    const raw=JSON.stringify(wrapped?JSON.stringify(list):list)
    rows.set(1,raw)
    const {window,reader,session}=await open()
    assert.equal(session.readOnly,false)
    assert.equal(rows.get(1),raw)
    assert.ok(PdfAnnotationSnapshot.validPayload(JSON.parse(window.exportAnnotations())))
    window.updateAnnotationColor('b','blue')
    reader.aboutToDisappear()
    await reader.annotationFlushPromise
    const saved=JSON.parse(rows.get(1))
    assert.equal(saved.length,2)
    assert.equal(saved[1].color,'blue')
  }
})

test('tiny legacy rectangles preserve edits on other annotations after close',async()=>{
  for(const w of [0.000001,Number.MIN_VALUE]){
    const {open,rows}=environment()
    const list=[{id:0,type:'textHighlight',page:1,rects:[{x:0.1,y:0.2,w,h:0.1}]},{id:1,color:'red'}]
    rows.set(1,JSON.stringify(list))
    const {window,reader}=await open()
    window.updateAnnotationColor(1,'blue')
    reader.aboutToDisappear()
    await reader.annotationFlushPromise
    const stored=JSON.parse(rows.get(1))
    assert.equal(stored[1].color,'blue')
    assert.ok(PdfAnnotationSnapshot.validPayload(stored))
    if(w===Number.MIN_VALUE)assert.deepEqual(stored[0],list[0])
    else assert.ok(stored[0].position.rects[0][2]>stored[0].position.rects[0][0])
  }
})

test('undo and a second click on the same ID cannot reopen a popup at obsolete coordinates',async()=>{
  for(const polling of [true,false])for(const undo of [false,true])for(const timing of ['click','select']){
    const {open}=environment()
    const {reader,window,context,session}=await open()
    if(polling)delete window.CiteoraAnnotations
    window.updateAnnotationColor('a','blue')
    context.rememberAnnotationClick({id:'a'},{clientX:10,clientY:20})
    const run=reader.controller.runJavaScript
    reader.controller.runJavaScript=async code=>{
      const value=await run(code)
      if(timing==='click'?code==='window.getClickedAnnotation()':code.startsWith('window.selectAnnotationById(')){
        if(undo)window.undoAnnotation()
        context.rememberAnnotationClick({id:'a'},{clientX:190,clientY:270})
      }
      return value
    }
    await reader.syncViewerState()
    assert.equal(reader.popupMode,'')
    reader.controller.runJavaScript=run
    await reader.syncViewerState()
    assert.equal(reader.popupMode,'annotation')
    assert.equal(reader.annotationPopupY,270)
    assert.equal(window.getClickedAnnotation(),'null')
    await session.flush()
  }
})

test('a polling annotation check preserves a simultaneous search shortcut until the main poll',async()=>{
  const {open}=environment()
  const {reader,window,context}=await open()
  delete window.CiteoraAnnotations
  reader.pdfSearchActive=false
  reader.pdfSearchInputController={caretPosition(){}}
  context.rememberAnnotationClick({id:'a'},{clientX:10,clientY:20})
  const run=reader.controller.runJavaScript
  reader.controller.runJavaScript=async code=>{
    const value=await run(code)
    if(code.startsWith('window.selectAnnotationById('))window.__requestSearchFocus=true
    return value
  }
  await reader.syncViewerState()
  assert.equal(reader.popupMode,'annotation')
  assert.equal(window.__requestSearchFocus,true)
  reader.controller.runJavaScript=run
  await reader.syncViewerState()
  assert.equal(reader.pdfSearchActive,true)
  assert.equal(window.__requestSearchFocus,false)
  clearTimeout(reader.searchFocusTimerId)
  reader.pdfSearchActive=false
  await reader.syncViewerState()
  assert.equal(reader.pdfSearchActive,false)
})

test('a keyboard deletion during or after popup selection leaves no stale native popup',async()=>{
  for(const timing of ['click','select','visible']){
    const {open,rows}=environment()
    rows.set(1,'[{"id":0}]')
    const {reader,window,context,session}=await open()
    context.rememberAnnotationClick({id:0},{clientX:12,clientY:15})
    const run=reader.controller.runJavaScript
    reader.controller.runJavaScript=async code=>{
      const value=await run(code)
      if(timing==='click'&&code==='window.getClickedAnnotation()')window.deleteAnnotationById(0)
      if(timing==='select'&&code.startsWith('window.selectAnnotationById('))window.deleteSelectedAnnotation()
      return value
    }
    await reader.syncViewerState()
    if(timing==='visible'){
      assert.equal(reader.popupMode,'annotation')
      window.deleteSelectedAnnotation()
      await reader.syncViewerState()
    }
    await session.flush()
    assert.equal(rows.get(1),'[]')
    assert.equal(reader.popupMode,'')
    assert.ok(!reader.annotationPopupIdJson)
    assert.ok(!reader.annotationPopupVisible)
    assert.equal(context.selectedAnnotationId,'')
  }
})

test('legacy integer colors render in the menu and popup without rewriting saved colors',async()=>{
  const {open,rows}=environment()
  const list=[{id:0,color:16776960},{id:1,color:0}]
  rows.set(1,JSON.stringify(list))
  const {reader,context,window}=await open()
  const buttons=[]
  Object.assign(context,{annotationPalette:['#ffff00','#000000'],annotationMenuTitle:{},
    annotationMenuColors:{appendChild:b=>buttons.push(b)},document:{createElement:()=>({style:{},addEventListener(){}})},
    addAnnotationStyleOptions(){},annotationContextMenu:{style:{},getBoundingClientRect:()=>({width:100,height:80})},
    clamp:x=>x})
  vm.runInContext(part(html,'    function showAnnotationContextMenu(', '    function showAnnotationContextMenuAtPoint('),context)
  context.showAnnotationContextMenu(list[0],10,20)
  assert.match(buttons[0].className,/active/)
  context.rememberAnnotationClick(list[1],{clientX:10,clientY:20})
  await reader.syncViewerState()
  assert.equal(reader.annotationPopupColor,'#000000')
  assert.deepEqual(JSON.parse(window.exportAnnotations()),list)
})

test('tab restore repairs short PDFs and never opens stale results after a tab switch',async()=>{
  const methods=part(ets,'  private async loadArticleInfo(','  private goToPage(')
  for(const [size,expected] of [[0,0],[50,0],[100,0],[101,0],[234,303],[303,303],[410,303]])
    for(const mode of ['recover','switched','bad','offline']){
    const calls=[],sent=[]
    const Reader=vm.runInNewContext(stripTypeScriptTypes('class Reader {\n'+methods+'}\nReader'),{
      PreferencesUtil:{getPdfReadPage:()=>1,isCloudSyncConfigured:()=>mode!=='offline'},
      StorageService:{resolveReaderAttachmentPath:async()=>'local.pdf',resolveLegacyFilePath:path=>path},
      DBHelper:{queryActiveLiteratureItemById:id=>({id,filePath:'local.pdf'}),queryPdfReadingState:()=>null,
        queryPrimaryAttachment:()=>({fileSize:expected})},
      fs:{accessSync:()=>true,statSync:path=>({size:path==='local.pdf'||mode==='bad'?size:501})},
      CloudSyncService:{ensureItemPdfReady:item=>{calls.push(item.id);if(mode==='switched')reader.loadToken++;return 'repaired.pdf'}},
      hilog:{error(){}},TAG:'',DOMAIN:0
    })
    const reader=Object.assign(new Reader(),{loadedArticleId:1,loadToken:1,isActive:true,webPageReady:true,
      pdfPath:'',getUIContext:()=>({getHostContext:()=>({})}),sendPdfToViewer(){sent.push(this.pdfPath)}})
    await reader.loadArticleInfo(1)
    const healthy=size>100&&size>=expected
    assert.deepEqual(calls,healthy||mode==='offline'?[]:[1])
    assert.deepEqual(sent,healthy?['local.pdf']:mode==='recover'?['repaired.pdf']:[])
    if(mode!=='switched')assert.equal(reader.pdfUnavailable,sent.length===0)
  }
})

test('restored tab checks a valid legacy path before a network retry for a missing or damaged primary',async()=>{
  const methods=part(ets,'  private async loadArticleInfo(','  private goToPage(')
  for(const primary of ['', 'short.pdf', 'main.pdf']){
    const Reader=vm.runInNewContext(stripTypeScriptTypes('class Reader {\n'+methods+'}\nReader'),{
      PreferencesUtil:{getPdfReadPage:()=>1,isCloudSyncConfigured:()=>false},
      StorageService:{resolveReaderAttachmentPath:async()=>primary,resolveLegacyFilePath:p=>p},
      DBHelper:{queryActiveLiteratureItemById:id=>({id,filePath:'legacy.pdf'}),queryPdfReadingState:()=>null,
        queryPrimaryAttachment:()=>primary?{fileSize:303}:null},
      fs:{accessSync:()=>true,statSync:path=>({size:path==='short.pdf'?234:501})},
      hilog:{error(){}},TAG:'',DOMAIN:0
    })
    const reader=Object.assign(new Reader(),{loadedArticleId:1,loadToken:1,isActive:true,webPageReady:true,
      pdfPath:'',getUIContext:()=>({getHostContext:()=>({})}),sendPdfToViewer(){}})
    await reader.loadArticleInfo(1)
    assert.equal(reader.pdfPath,primary==='main.pdf'?primary:'legacy.pdf')
  }
})

test('restored tab does not reopen a rejected candidate under the legacy name',async()=>{
  const methods=part(ets,'  private async loadArticleInfo(','  private goToPage(')
  const Reader=vm.runInNewContext(stripTypeScriptTypes('class Reader {\n'+methods+'}\nReader'),{
    PreferencesUtil:{getPdfReadPage:()=>1,isCloudSyncConfigured:()=>false},
    StorageService:{resolveReaderAttachmentPath:async(row,ctx,rejected)=>{rejected.add('broken.pdf');return ''},
      resolveLegacyFilePath:p=>p},
    DBHelper:{queryActiveLiteratureItemById:id=>({id,filePath:'broken.pdf'}),queryPdfReadingState:()=>null,
      queryPrimaryAttachment:()=>({fileSize:303})},
    fs:{accessSync:()=>true,statSync:()=>({size:501})},
    hilog:{error(){}},TAG:'',DOMAIN:0
  })
  const reader=Object.assign(new Reader(),{loadedArticleId:1,loadToken:1,isActive:true,webPageReady:true,
    pdfPath:'',getUIContext:()=>({getHostContext:()=>({})}),sendPdfToViewer(){}})
  await reader.loadArticleInfo(1)
  assert.equal(reader.pdfPath,'')
  assert.equal(reader.pdfUnavailable,true)
})

test('retrying a missing PDF preserves pending annotation edits',async()=>{
  const {open,db,rows}=environment()
  const {reader,session,window}=await open()
  const write=db.savePdfAnnotationsJson
  db.savePdfAnnotationsJson=async()=>{throw Error('busy')}
  window.updateAnnotationColor('a','blue')
  await session.flush()
  assert.equal(session.needsSave(),true)
  Object.assign(reader,{pdfUnavailable:true,isLoading:false,documentOpened:false})
  reader.retryReader()
  assert.ok(reader.documentOpened)
  assert.equal(reader.annotationBridge.session,session)
  db.savePdfAnnotationsJson=write
  await session.flush()
  assert.equal(JSON.parse(rows.get(1))[0].color,'blue')
})

