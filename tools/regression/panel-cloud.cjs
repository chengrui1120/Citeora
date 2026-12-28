'use strict'
// Evaluate the real presentation decisions with the offline cloud adapter.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const harness = readFileSync(join(__dirname, 'cloud-ui.cjs'), 'utf8')
const { settings, dialog } = Function('require', '__dirname', harness.slice(0, harness.indexOf("\ntest('")) +
  "\ncases.push('wide','stackedProfile','optionHeight','profileTitle','title','connectionLabel')\nreturn {settings,dialog}"
)(require, __dirname)

test('embedded cloud account stays horizontal, independent of whether the options fit beside it', () => {
  const { ui } = settings()
  Object.assign(ui, { embedded: true, windowWidth: 1440 })
  for (const width of [307, 374, 439, 379, 572, 671, 672, 723, 739, 320]) {
    ui.paneWidth = width
    for (const control of [34, 36, 44]) {
      ui.ui = { control }
      assert.equal(ui.stackedProfile(), false)
      assert.equal(ui.wide(), width >= 672)
      assert.equal(ui.optionHeight(), width >= 672 ? 55 : 44)
    }
  }
  ui.embedded = false
  assert.equal(ui.stackedProfile(), true)
  assert.equal(ui.optionHeight(), 50)
  ui.windowWidth = 390
  assert.equal(ui.stackedProfile(), false)
  assert.match(dialog, /if \(this\.stackedProfile\(\)\)[\s\S]*?else \{\s*Row\([\s\S]*?this\.logo\(\)[\s\S]*?this\.profileText\(\)/)
})

test('WebDAV profile shows the server without account details, directories or URL parameters', () => {
  const { ui } = settings()
  for (const [server, label] of [
    [' HTTPS://sample@docs.invalid:8443/sync ', 'docs.invalid:8443'],
    ['https://docs.invalid?ref=user@other.invalid', 'docs.invalid'],
    ['https://docs.invalid#section', 'docs.invalid'],
    ['http://[::1]:9080/library', '[::1]:9080'],
    ['', 'WebDAV']
  ]) {
    ui.server = server
    assert.equal(ui.profileTitle(), label)
    assert.equal(ui.server, server)
  }
  ui.provider = 'huawei'
  assert.equal(ui.profileTitle().id, 'app.string.cloud_ui_system')
  assert.match(dialog, /this\.provider === 'huawei' \? \$r\('sys\.symbol\.icloud'\) : \$r\('sys\.symbol\.externaldrive_3'\)/)
})

test('account summary exposes actual verification and system switch states', () => {
  const { ui } = settings()
  assert.equal(ui.connectionLabel().id, 'app.string.cloud_ui_unverified')
  ui.server = ''
  assert.equal(ui.connectionLabel().id, 'app.string.cloud_ui_unset')
  ui.cloudConnected = true
  assert.equal(ui.connectionLabel().id, 'app.string.cloud_status_connected')
  ui.huaweiSwitchOff = true
  assert.equal(ui.connectionLabel().id, 'app.string.cloud_ui_switch_off')
})

test('settings options keep all destinations, keyboard focus and scrollable short-window content', () => {
  const { ui } = settings()
  const options = dialog.slice(dialog.indexOf('  private options()'), dialog.indexOf('  private editAccount()'))
  assert.deepEqual(Array.from(options.matchAll(/this\.row\(.*?, '(\w+)'/g), m => m[1]),
    ['auto', 'conflict', 'location', 'account', 'history', 'advanced'])
  for (const page of ['account', 'history', 'location', 'conflict', 'advanced']) {
    ui.panel = page
    assert.equal(ui.title().id, 'app.string.cloud_ui_' + page)
  }
  assert.match(dialog, /\.focusable\(page !== 'auto'\)/)
  assert.match(dialog, /Scroll\(this\.scroller\)[\s\S]*?this\.subpage\(\)[\s\S]*?this\.options\(\)[\s\S]*?minHeight: this\.embedded \? this\.paneHeight : 0/)
  assert.match(dialog, /this\.paneHeight = Number\(area\.height\)/)
})
