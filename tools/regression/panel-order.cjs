'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { stripTypeScriptTypes } = require('node:module')
const fs = require('node:fs')
const path = require('node:path')

const src = fs.readFileSync(path.join(__dirname, '../../entry/src/main/ets/components/SidebarOrderSettings.ets'), 'utf8')
const methods = src.slice(src.indexOf('  aboutToAppear()'), src.indexOf('  @Builder'))
const editor = stripTypeScriptTypes('class Editor {' + methods + '}')
const KeyType = { Down: 0, Up: 1 }
const KeyCode = { KEYCODE_DPAD_UP: 1, KEYCODE_DPAD_DOWN: 2, KEYCODE_ESCAPE: 3 }
const [site, library, rss] = ['root_websites', 'root_library', 'root_subscriptions']
const up = KeyCode.KEYCODE_DPAD_UP, down = KeyCode.KEYCODE_DPAD_DOWN, esc = KeyCode.KEYCODE_ESCAPE
const key = (keyCode, modifier, type = KeyType.Down) => ({
  keyCode, type, getModifierKeyState: keys => keys.includes(modifier)
})
const tick = () => new Promise(resolve => setImmediate(resolve))

function mount() {
  const writes = [], focus = []
  const store = {
    persist: async () => true,
    async saveSidebarOrder(old, next) {
      assert.equal(old, panel.order)
      writes.push(next)
      if (!await this.persist()) return false
      panel.order = next
      panel.resetDrag()
      return true
    }
  }
  const Editor = Function('PreferencesUtil', 'KeyType', 'KeyCode', editor + '\nreturn Editor')(store, KeyType, KeyCode)
  const panel = Object.assign(new Editor(), {
    order: [site, library, rss].join(','), ui: { control: 44 }, saving: false, error: false,
    getUIContext: () => ({ getFocusController: () => ({ requestFocus: id => focus.push(id) }) })
  })
  panel.aboutToAppear()
  panel.resetDrag()
  return { panel, store, focus, writes, roots: () => panel.order.split(',') }
}

test('sidebar keeps a focusable grip keyed by root, with fresh positions for keys, arrows and pointer drops', async () => {
  assert.match(src, /\.id\('sidebar_grip_' \+ id\)\.focusable\(true\)/)
  assert.match(src, /\.onKeyEvent\(\(event: KeyEvent\) => this\.gripKey\(id, event\)\)/)
  assert.match(src, /ForEach\(this\.order\.split\(','\), \(id: string\) => \{[^]*?\}, \(id: string\) => id\)/)
  const { panel, roots, focus } = mount()
  for (const expected of [[library, site, rss], [library, rss, site]]) {
    assert.equal(panel.gripKey(site, key(down)), true)
    await tick()
    assert.deepEqual(roots(), expected)
  }
  assert.deepEqual(focus, [])
  panel.step(site, -1)
  await tick()
  assert.deepEqual(roots(), [library, site, rss])
  panel.beginDrag(site, -panel.rowHeight())
  assert.equal(panel.source, 1)
  assert.deepEqual(focus, ['sidebar_grip_' + site])
  panel.drop(panel.orderIndex(site), -panel.rowHeight())
  await tick()
  assert.deepEqual(roots(), [site, library, rss])
})

test('sidebar consumes boundary arrows without writing and lets unrelated keys reach their owners', () => {
  const { panel, writes } = mount()
  assert.equal(panel.gripKey(site, key(up)), true)
  assert.equal(panel.gripKey(rss, key(down)), true)
  assert.equal(panel.gripKey(site, key(down, null, KeyType.Up)), false)
  assert.equal(panel.gripKey(site, key(esc)), false)
  assert.equal(panel.gripKey(site, key(99)), false)
  for (const mod of ['Ctrl', 'Alt', 'Shift']) assert.equal(panel.gripKey(site, key(down, mod)), false)
  assert.deepEqual(writes, [])
})

test('Escape cancels an in-flight sidebar drag without closing settings or committing a late pointer release', () => {
  const { panel, writes } = mount()
  const delta = 2 * panel.rowHeight()
  panel.beginDrag(rss, -delta)
  assert.equal(panel.target, 0)
  assert.equal(panel.gripKey(rss, key(up)), true)
  assert.equal(panel.gripKey(rss, key(esc)), true)
  assert.equal(panel.source, -1)
  assert.equal(panel.target, -1)
  assert.equal(panel.shift(2), 0)
  panel.drag(2, -delta)
  panel.drop(2, -delta)
  assert.equal(panel.gripKey(rss, key(esc)), false)
  assert.deepEqual(writes, [])
})

test('pending sidebar writes cannot race repeated key presses or take focus after closing settings', async () => {
  const { panel, store, focus, writes } = mount()
  let finish
  store.persist = () => new Promise(resolve => { finish = resolve })
  panel.gripKey(library, key(up))
  panel.gripKey(library, key(down))
  panel.beginDrag(library, 12)
  assert.equal(panel.source, -1)
  panel.aboutToDisappear()
  finish(true)
  await tick()
  assert.equal(panel.gripKey(rss, key(up)), false)
  panel.beginDrag(rss, -10)
  assert.deepEqual(focus, [])
  assert.deepEqual(writes, [[library, site, rss].join(',')])
})

test('failed keyboard moves can be retried and a missing focus controller does not block touch', async () => {
  const { panel, roots, store } = mount()
  store.persist = async () => false
  panel.gripKey(library, key(up))
  await tick()
  assert.equal(panel.error, true)
  assert.deepEqual(roots(), [site, library, rss])
  store.persist = async () => true
  panel.gripKey(library, key(up))
  await tick()
  assert.equal(panel.error, false)
  assert.deepEqual(roots(), [library, site, rss])
  panel.getUIContext = () => { throw Error('focus unavailable') }
  panel.beginDrag(library, panel.rowHeight())
  panel.drop(0, panel.rowHeight())
  await tick()
  assert.deepEqual(roots(), [site, library, rss])
})
