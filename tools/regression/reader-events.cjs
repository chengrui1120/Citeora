'use strict'
// Production WebView listeners and bridge methods, with a deterministic frame queue.
const test = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes: strip } = require('node:module')
const read = path => readFileSync(join(__dirname, path), 'utf8').replaceAll('\r', '')
const source = read('../../entry/src/main/ets/components/PdfReaderView.ets')
const bridge = read('translate-bridge.cjs')
const viewer = Function('require', '__dirname', bridge.slice(0, bridge.indexOf("\ntest('")) +
  '\nreturn viewer')(require, __dirname)
const tick = () => new Promise(resolve => setImmediate(resolve))

function mount() {
  const v = viewer()
  const { api, document, text, sel } = v
  const signals = [], captures = [], handlers = {}
  const frames = new Map(), tasks = new Map()
  let index = 0
  api.requestAnimationFrame = fn => { frames.set(++index, fn); return index }
  api.cancelAnimationFrame = id => frames.delete(id)
  api.setTimeout = fn => { tasks.set(++index, fn); return index }
  api.clearTimeout = id => tasks.delete(id)
  api.CiteoraAnnotations.readerEvent = (id, type) => signals.push([id, type])
  api.CiteoraPdfSelection.captureSelection = (_, selection, preview) => {
    captures.push(preview)
    return selection.isCollapsed ? null : v.capture()
  }
  const layer = {
    children: [], appendChild(el) { this.children.push(el) },
    set innerHTML(value) { assert.equal(value, ''); this.children = [] }
  }
  document.createElement = () => ({ style: {} })
  const page = document.getElementById('pages').querySelector()
  Object.assign(page, { dataset: {page: 1}, isConnected: true, querySelector: () => layer })
  api.loadAnnotations([{id: 0, type: 'textHighlight', page: 1, text: 'original',
    position: {pageIndex: 0, rects: [[10, 40, 22, 52]]}}], 7, 11, false)
  api.findAnnotationAtPoint = () => '{"annotationId":0}'
  api.bindTextSelectionEvents({addEventListener: (name, fn) => handlers[name] = fn}, page)
  function send(type, x = 12, pointerId = 1) {
    const event = {type, target: text, pointerId, button: 0, clientX: x, clientY: 44}
    if (type === 'pointerdown') document.send(type, event)
    handlers[type]?.(event)
    if (type !== 'pointerdown') document.send(type, event)
  }
  const drain = queue => { for (const [id, fn] of queue) { queue.delete(id); fn() } }
  return {...v, signals, captures, layer, send, frames, draw: () => drain(frames), finish: () => drain(tasks)}
}

test('a press selects immediately for keyboard use, but only a released click opens the popup once', () => {
  const {api, sel, send, signals} = mount()
  sel.removeAllRanges()
  send('pointerdown')
  assert.equal(api.selectedAnnotationId, 0)
  assert.equal(api.getClickedAnnotation(), 'null')
  send('pointerup', 12, 2)
  assert.equal(api.selectionPointerActive, true)
  assert.deepEqual(signals, [])
  send('pointerup', 13)
  assert.deepEqual(signals, [[7, 'viewer']])
  assert.equal(JSON.parse(api.getClickedAnnotation()).annotationId, 0)
  assert.equal(api.getClickedAnnotation(), 'null')
  send('pointerdown')
  send('pointercancel')
  send('pointerup')
  assert.equal(api.getClickedAnnotation(), 'null')
  assert.equal(signals.length, 1)
})

test('polling mid-drag skips text extraction and range layout', () => {
  const {sel, send, poll} = mount()
  send('pointerdown')
  sel.toString = () => assert.fail('polling forced text extraction during pointer movement')
  sel.getRangeAt = () => assert.fail('polling forced range layout during pointer movement')
  const info = poll()
  assert.equal(info.pointerActive, true)
  assert.equal(info.rect, null)
  assert.equal(info.canAnnotate, false)
})

test('dragging across a highlight updates only preview geometry and never opens its popup', () => {
  const {api, document, sel, send, captures, signals, layer, frames, draw, finish, menu} = mount()
  send('pointerdown')
  send('pointermove', 60)
  document.send('selectionchange')
  document.send('selectionchange')
  assert.equal(frames.size, 1)
  draw()
  assert.deepEqual(captures, [true])
  const node = layer.children[0]
  assert.ok(node)
  sel.focusOffset++
  document.send('selectionchange')
  send('pointerup', 80)
  finish()
  draw()
  assert.equal(api.getClickedAnnotation(), 'null')
  assert.deepEqual(captures, [true, false])
  assert.equal(layer.children[0], node)
  assert.equal(menu.hidden, false)
  assert.deepEqual(signals, [[7, 'selection']])
  assert.equal(JSON.parse(api.getSelectionText()).canAnnotate, true)
  assert.deepEqual(captures, [true, false])
  sel.removeAllRanges()
  document.send('selectionchange')
  draw()
  assert.equal(layer.children.length, 0)
})

test('copy, explicit translation and external links wake the correct consumer with polling fallback', () => {
  const {api, document, click, signals, poll, sel} = mount()
  click('copy')
  assert.equal(poll().copy, sel.raw)
  assert.equal(poll().copy, '')
  click('translate')
  assert.equal(poll().translate, true)
  const link = {href: 'https://example.invalid/article', dataset: {}}
  document.getElementById('pages').send('click', {
    target: {closest: s => s.includes('pdf-link-annotation') ? link : null},
    preventDefault() {}, stopPropagation() {}
  })
  assert.deepEqual(signals, [[7, 'selection'], [7, 'selection'], [7, 'viewer']])
  assert.equal(JSON.parse(api.getClickedPdfLink()).url, link.href)
  assert.equal(api.getClickedPdfLink(), 'null')
  api.CiteoraAnnotations.readerEvent = () => { throw Error('proxy detached') }
  click('translate')
  assert.equal(poll().translate, true)
})

test('reverse selection across pages preserves exact positions while preview skips text and PDF conversion', () => {
  const engine = Function('window', 'Node', read('../../entry/src/main/resources/rawfile/pdfjs/pdf_selection_engine.js') +
    '\nreturn window.CiteoraPdfSelection')({}, {ELEMENT_NODE: 1, TEXT_NODE: 3})
  let conversions = 0, reads = 0
  function page(pageIndex) {
    const shell = {getBoundingClientRect: () => ({left: 0, top: 0})}
    const node = {nodeType: 3, parentElement: {closest: () => shell}}
    shell._citeoraTextModel = {
      pageIndex, pageNumber: pageIndex + 1, shell,
      nodeMaps: new Map([[node, { boundaries: [0, 1, 1, 2, 3, 4] }]]),
      viewport: {convertToPdfPoint(x, y) { conversions++; return [x, y] }},
      chars: Array.from('a😀 b', (c, i) => ({c, lineId: 0, ignorable: c === ' ',
        rawRect: {width: 8, height: 12}, inlineRect: {left: i * 8, right: (i + 1) * 8, top: 0, bottom: 12}}))
    }
    return node
  }
  const start = page(0), end = page(1)
  const sel = {anchorNode: end, focusNode: start, anchorOffset: 3, focusOffset: 1, rangeCount: 1,
    getRangeAt: () => ({startContainer: start, startOffset: 1}),
    toString() { reads++; return '😀 b\na😀' }}
  const host = {contains: () => true}
  const preview = engine.captureSelection(host, sel, true)
  assert.equal(reads + conversions, 0)
  const exact = engine.captureSelection(host, sel)
  assert.deepEqual(preview.ranges.map(r => r.rects), exact.ranges.map(r => r.rects))
  assert.deepEqual(exact.positions.map(p => p.rects), [[[8, 0, 32, 12]], [[0, 0, 16, 12]]])
  assert.equal(exact.text, '😀 b\na😀')
  assert.equal(exact.anchorIsStart, false)
})

function native() {
  function part(start, end) {
    const a = source.indexOf(start), b = source.indexOf(end, a + start.length)
    assert.ok(a > 0 && b > a, start)
    return source.slice(a, b)
  }
  const scheduled = []
  const code = part('class ReaderAnnotationBridge', '/** Embedded PDF reader') +
    'class Reader { wire(session) { ' + part('this.annotationBridge.onReaderEvent =', 'this.annotationBridge.onEditorChanged =') +
    '}\n' + part('  private async pollSelection(', '  private clampPopupX(') +
    part('  private async syncViewerState(', '  private readingRecord(') + '}'
  const {Reader, ReaderAnnotationBridge} = Function('setTimeout', 'hilog', 'DOMAIN', 'TAG',
    strip(code) + '\nreturn {Reader, ReaderAnnotationBridge}')(fn => scheduled.push(fn), {
      warn(...args) { throw Error(args.join(' ')) }
    }, 1, 'reader')
  const bridge = new ReaderAnnotationBridge()
  bridge.session = {id: 7}
  const reader = Object.assign(new Reader(), {annotationBridge: bridge, viewerReady: true,
    isActive: true, loadToken: 1, normalizeJavaScriptResult: v => v, consumeSelection() {}})
  reader.wire(bridge.session)
  return {reader, bridge, drain() { while (scheduled.length) scheduled.shift()() }}
}

for (const kind of ['viewer', 'selection']) {
  test('bridge coalesces ' + kind + ' signals and drains a wake-up during an outstanding read', async () => {
    const {reader, bridge, drain} = native()
    const gate = Promise.withResolvers(), calls = []
    reader.runJs = cmd => { calls.push(cmd); return gate.promise }
    bridge.readerEvent(8, kind)
    bridge.readerEvent(7, 'unknown')
    drain()
    assert.equal(calls.length, 0)
    bridge.readerEvent(7, kind)
    bridge.readerEvent(7, kind)
    assert.equal(calls.length, 0)
    drain()
    assert.deepEqual(calls, [kind === 'viewer' ? 'window.getViewerState()' : 'window.getSelectionText()'])
    bridge.readerEvent(7, kind)
    drain()
    assert.equal(calls.length, 1)
    gate.resolve(kind === 'viewer' ? 'null' : '{"page":0}')
    await tick()
    assert.equal(calls.length, 2)
    bridge.readerEvent(7, kind)
    bridge.session = {id: 8}
    drain()
    assert.equal(calls.length, 2)
  })
}

test('a delayed click acknowledgement cannot cover a newly opened editor', async () => {
  const {reader, bridge, drain} = native()
  const gate = Promise.withResolvers(), calls = []
  Object.assign(reader, {popupMode: '', sidebarMode: '', currentPage: 1, totalPages: 1,
    toolCommand: 2, highlightColor: '#ffd400'})
  Object.assign(bridge.session, {revision: 0, saveStatus: () => 'saved', flush: async () => {}})
  reader.runJs = async cmd => {
    calls.push(cmd)
    if (cmd === 'window.getViewerState()') return '{"page":1}'
    if (cmd === 'window.getClickedAnnotation()') return gate.promise
    return 'null'
  }
  bridge.readerEvent(7, 'viewer')
  drain()
  await tick()
  assert.deepEqual(calls, ['window.getViewerState()', 'window.getClickedAnnotation()'])
  reader.webEditorOpen = true
  gate.resolve('{"annotationId":0,"epoch":2,"rect":{"left":15,"top":12}}')
  await tick()
  assert.equal(calls.length, 2)
  assert.equal(reader.popupMode, '')
})
