'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')

const source = readFileSync(join(__dirname, '../../entry/src/main/ets/components/StorageSettingsDialog.ets'),
  'utf8').replaceAll('\r', '')
const url = 'https://github.com/chengrui1120/Citeora-Windows/releases/tag/2.5.1'
const file = 'Citeora-Setup-2.5.1-x64.exe'

function method(name) {
  const start = source.search(new RegExp('^  private (?:async )?' + name + '\\(', 'm'))
  assert.ok(start >= 0, name)
  return source.slice(start, source.indexOf('\n  }', start) + 4)
}

function settings(zh = true) {
  const opened = [], copied = [], messages = []
  const context = { openLink: async (...args) => { opened.push(args) } }
  const board = { setData: async data => { copied.push(data) } }
  const deps = {
    PreferencesUtil: { isAppLanguageZh: () => zh }, $r: name => name, Edge: { Top: 0 },
    pasteboard: { getSystemPasteboard: () => board, MIMETYPE_TEXT_PLAIN: 'text/plain',
      createData: (type, text) => ({ type, text }) }
  }
  const constants = source.match(/^const WINDOWS_.*$/gm) || []
  const methods = ['t', 'sectionTitle', 'sectionIcon', 'dualPane', 'currentSection', 'retainSection',
    'selectSection', 'navigate', 'checkLeave', 'back', 'bindEditor', 'openWindowsRelease',
    'copyWindowsRelease', 'downloadMessage'].map(method)
  const code = stripTypeScriptTypes([...constants, 'class Settings {', ...methods, '}'].join('\n'))
  const page = Function(...Object.keys(deps), code + '\nreturn new Settings()')(...Object.values(deps))
  const ui = { getHostContext: () => context,
    getPromptAction: () => ({ showToast: ({ message }) => messages.push(message) }) }
  Object.assign(page, { sectionIndex: -1, windowWidth: 360, sectionScroll: { scrollEdge() {} },
    getUIContext: () => ui, onRequestClose() { this.closed = true } })
  return { page, context, ui, board, opened, copied, messages }
}

test('download links are an inline Support destination, preserving the existing settings IDs', () => {
  assert.match(method('Sections'), /'支持', 'Support'\), \[8, 7\]/)
  assert.match(method('Details'), /currentSection\(\) === 8\) \{\s*this\.DownloadSection\(\)/)
  for (const zh of [true, false]) {
    const { page } = settings(zh)
    assert.equal(page.sectionTitle(5), zh ? '云同步' : 'Cloud sync')
    assert.equal(page.sectionTitle(6), zh ? '导入与导出' : 'Import & export')
    assert.equal(page.sectionTitle(7), zh ? '帮助与关于' : 'Help & about')
    assert.equal(page.sectionTitle(8), zh ? '下载链接' : 'Download links')
    assert.equal(page.sectionIcon(8), 'sys.symbol.square_and_arrow_down')
  }
})

for (const width of [320, 390, 679, 680, 760, 1024, 1440]) {
  test('download links keep back navigation, resize and unsaved changes intact at ' + width + 'vp', () => {
    const { page, opened, copied } = settings()
    page.windowWidth = width
    page.retainSection()
    page.navigate(5)
    let proceed
    page.bindEditor(5, (back, next) => { assert.equal(back, false); proceed = next })
    page.navigate(8)
    assert.equal(page.currentSection(), 5)
    proceed()
    assert.equal(page.currentSection(), 8)
    page.windowWidth = width < 680 ? 760 : 360
    page.retainSection()
    assert.equal(page.currentSection(), 8)
    page.windowWidth = width
    page.back()
    if (width < 680) assert.equal(page.currentSection(), -1)
    else assert.equal(page.closed, true)
    assert.deepEqual([opened, copied], [[], []])
  })
}

test('Windows package and selectable release URL stay readable in narrow settings panes', () => {
  const section = method('DownloadSection')
  const constants = source.match(/^const WINDOWS_.*$/gm).join('\n')
  assert.equal(Function(stripTypeScriptTypes(constants) + '\nreturn WINDOWS_INSTALLER')(), file)
  assert.match(section, /Citeora for Windows/)
  assert.match(section, /Windows x64/)
  assert.match(section, /Text\(WINDOWS_INSTALLER\)/)
  assert.match(section, /Text\(WINDOWS_RELEASE_URL\)[^]*copyOption\(CopyOptions.LocalDevice\)/)
  assert.ok((section.match(/wordBreak\(WordBreak.BREAK_ALL\)/g) || []).length >= 2)
  assert.match(section, /BreakpointsReference.ComponentSize/)
  assert.match(section, /onClick\(\(\) => this\.openWindowsRelease\(\)\)/)
  assert.match(section, /onClick\(\(\) => this\.copyWindowsRelease\(\)\)/)
  assert.doesNotMatch(section, /maxLines|TextOverflow|appVersionName|onAppear|Web\(|\.download\(/)
})

test('only explicit open hands the exact Windows release to the OS and coalesces double taps', async () => {
  const { page, opened, copied, messages } = settings()
  page.navigate(8)
  await Promise.all([page.openWindowsRelease(), page.openWindowsRelease()])
  assert.deepEqual(opened, [[url, { appLinkingOnly: false }]])
  assert.deepEqual([copied, messages], [[], []])
  await page.openWindowsRelease()
  assert.equal(opened.length, 2)
  assert.equal(page.currentSection(), 8)
})

test('copy uses the same release page in plain text, without launching or downloading anything', async () => {
  const { page, copied, opened, messages } = settings(false)
  page.navigate(8)
  await Promise.all([page.copyWindowsRelease(), page.copyWindowsRelease()])
  assert.deepEqual(copied, [{ type: 'text/plain', text: url }])
  assert.deepEqual(opened, [])
  assert.equal(messages.length, 1)
  assert.match(messages[0], /copied/i)
})

test('missing host and refused open both give a manual fallback and allow another attempt', async () => {
  const { page, ui, context, messages, copied, opened } = settings()
  page.navigate(8)
  const host = ui.getHostContext, open = context.openLink
  ui.getHostContext = () => undefined
  await page.openWindowsRelease()
  ui.getHostContext = host
  context.openLink = async () => { throw Error('internal service error') }
  await page.openWindowsRelease()
  context.openLink = open
  await page.openWindowsRelease()
  assert.equal(messages.length, 2)
  for (const message of messages) {
    assert.match(message, /复制.*浏览器/)
    assert.doesNotMatch(message, /internal service error/)
  }
  assert.equal(opened.length, 1)
  assert.deepEqual(copied, [])
})

test('a failed clipboard write offers manual selection, recovers and does not report false success', async () => {
  const { page, board, messages, copied } = settings()
  page.navigate(8)
  const set = board.setData
  board.setData = async () => { throw Error('clipboard unavailable') }
  await page.copyWindowsRelease()
  assert.deepEqual(copied, [])
  assert.equal(messages.length, 1)
  assert.match(messages[0], /手动|长按|选中/)
  board.setData = set
  await page.copyWindowsRelease()
  assert.match(messages[1], /已复制/)
  assert.equal(copied[0].text, url)
})

test('completion after leaving the download section cannot disturb the next settings page', async () => {
  const { page, context, messages, ui } = settings()
  page.navigate(8)
  context.openLink = async () => { throw Error('unavailable') }
  const work = [page.openWindowsRelease(), page.copyWindowsRelease()]
  page.navigate(7)
  await Promise.all(work)
  assert.deepEqual(messages, [])
  page.navigate(8)
  ui.getPromptAction = () => { throw Error('window closed') }
  await page.copyWindowsRelease()
  await page.openWindowsRelease()
})

test('both download actions have readable labels across all light and dark themes', () => {
  const theme = readFileSync(join(__dirname, '../../entry/src/main/ets/utils/ThemePalette.ets'), 'utf8')
  const definitions = theme.slice(0, theme.indexOf('export const SCHEME_IDS'))
    .replace(/^import .*$/gm, '').replace(/^export /gm, '')
  const schemes = Function(stripTypeScriptTypes(definitions) + '\nreturn SCHEME_MAP')()
  const controls = method('DownloadSection').split('GridCol() {').slice(1)
  assert.equal(controls.length, 2)
  function luminance(color) {
    assert.match(color, /^#[a-f0-9]{6}$/i)
    const [r, g, b] = color.slice(1).match(/../g).map(v => parseInt(v, 16) / 255)
      .map(c => c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4)
    return 0.2126 * r + 0.7152 * g + 0.0722 * b
  }
  const bindings = new Map(Array.from(source.matchAll(/@StorageLink\('(theme\w+)'\) (\w+): string/g),
    m => [m[2], m[1]]))
  for (const [id, pair] of Object.entries(schemes)) {
    for (const mode of ['light', 'dark']) {
      for (const control of controls) {
        const fg = bindings.get(control.match(/\.fontColor\(this\.(\w+)\)/)[1])
        const bg = bindings.get(control.match(/\.backgroundColor\(this\.(\w+)\)/)[1])
        const [a, b] = [fg, bg].map(key => luminance(pair[mode][key])).sort((x, y) => y - x)
        assert.ok((a + 0.05) / (b + 0.05) >= 4.5, [id, mode, fg, bg].join(' '))
      }
    }
  }
})
