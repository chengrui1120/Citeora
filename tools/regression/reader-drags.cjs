'use strict'
// Keep the viewer's drag, undo, handoff, tool and redraw handlers intact.
const test = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const vm = require('node:vm')
const paint = readFileSync(join(__dirname, 'reader-paint.cjs'), 'utf8')
const {fixture, area, part} = Function('require', '__dirname',
  paint.slice(0, paint.indexOf("test('one local")) + '\nreturn {fixture, area, part}')(require, __dirname)
const handlers = [
  part('function cancelAnnotationInteractionForPinch()', 'function beginPinch('),
  part('async function paintDocument()', 'function releasePdfResources('),
  part('window.closeReaderSession =', 'window.releasePdfDocument =')
].join('\n')

function setup(readOnly = false) {
  const {api, context, layers, changes} = fixture()
  vm.runInContext(handlers, context)
  const noop = () => {}
  Object.assign(context, {currentPage: 1, zoomScale: 1, viewMode: 'continuous', fitMode: 'width',
    pendingZoomAnchor: null, interaction: null, resetTranslationRange: noop, cancelSelectionFrame: noop,
    clearSelectionPreviews: noop, disconnectPageObserver: noop, closeNoteEditor: noop,
    // Supersede this repaint just after it has detached the old page.
    documentHandle: {numPages: 1, getPage() { context.renderEpoch++; return Promise.resolve({}) }}})
  api.getSelection = () => null
  api.releasePdfDocument = noop
  api.loadAnnotations([area(0, 1)], 3, 5, readOnly)
  api.selectAnnotationById(0)
  const layer = layers[0], node = layer.children[0]
  const event = {pointerId: 1, button: 0, clientX: 10, clientY: 10, target: {classList: {contains: () => false}},
    preventDefault: noop, stopPropagation: noop, stopImmediatePropagation: noop}
  let captured
  layer.setPointerCapture = id => { captured = id }
  layer.hasPointerCapture = id => captured === id
  layer.releasePointerCapture = id => { assert.equal(id, captured); captured = undefined }
  const press = kind => {
    const target = kind === 'move' ? node : node.children.find(handle => handle.dataset.dir === 'se')
    target.events.pointerdown[0](event)
  }
  return {api, context, layer, node, changes, event, press}
}

for (const kind of ['move', 'resize']) {
  for (const boundary of ['close', 'repaint', 'tool']) {
    test(kind + ' persists once when ' + boundary + ' precedes pointerup', async () => {
      const {api, context, changes, layer, event, press} = setup()
      press(kind)
      const move = layer.events.pointermove[0], up = layer.events.pointerup[0]
      move({...event, clientX: 20, clientY: 30})
      up({...event, pointerId: 2})
      assert.equal(changes.length, 0)
      assert.equal(api.closeReaderSession(4), '{}')
      assert.equal(changes.length, 0)
      if (boundary === 'repaint') await context.paintDocument()
      if (boundary === 'tool') api.setAnnotationTool('ink', '#123456')
      const state = JSON.parse(api.closeReaderSession(3))
      assert.equal(state.revision, 6)
      assert.equal(layer.hasPointerCapture(1), false)
      assert.ok(Object.values(layer.events).every(list => list.length === 0))
      move({...event, clientX: 50})
      up(event)
      assert.equal(changes.length, 1)
      assert.equal(changes[0].rev, 6)
      assert.deepEqual(changes[0].data, JSON.parse(state.json))
      assert.equal(api.exportAnnotations(), state.json)
      const mark = changes[0].data[0]
      assert.ok(Math.abs(mark[kind === 'move' ? 'x' : 'w'] - (kind === 'move' ? .2 : .3)) < 1e-9)
      assert.ok(Math.abs(mark[kind === 'move' ? 'y' : 'h'] - .3) < 1e-9)
      assert.equal(api.undoAnnotation(), 'ok')
      assert.deepEqual(JSON.parse(api.exportAnnotations()), [area(0, 1)])
      assert.equal(api.undoAnnotation(), 'empty')
    })
  }
}

test('a stationary area press creates no revision; read-only marks have no drag handles', () => {
  const {api, changes, press} = setup()
  press('move')
  assert.equal(JSON.parse(api.closeReaderSession(3)).revision, 5)
  assert.equal(changes.length, 0)
  assert.equal(api.undoAnnotation(), 'empty')
  const locked = setup(true)
  assert.equal(locked.node.children.length, 0)
  locked.press('move')
  assert.equal(locked.layer.events.pointermove, undefined)
  assert.equal(locked.changes.length, 0)
})
