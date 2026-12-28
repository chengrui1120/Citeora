'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')

const read = file => readFileSync(join(__dirname, '../../entry/src/main', file), 'utf8').replaceAll('\r', '')
const component = name => read('ets/components/' + name + '.ets')
const page = read('ets/pages/Index.ets')
const list = component('ArticleTable')
const article = component('ArticleDetail')
const settings = component('StorageSettingsDialog')
const sync = component('CloudSyncDialog')
const overlay = component('CloudSyncOverlay')
function part(text, start, end) {
  const from = text.indexOf(start)
  const to = text.indexOf(end, from + start.length)
  assert.ok(from >= 0 && to > from, start + ' to ' + end)
  return text.slice(from, to)
}

test('single and aggregate subscriptions have a title without a filter row, manual refresh or batch controls', () => {
  const table = list.slice(list.indexOf('export struct ArticleTable'))
  const header = part(table, '  build() {', '      if (!this.stacked) {')
  assert.match(header, /Text\(this.feedTitle/)
  assert.doesNotMatch(header, /Button\(|ForEach\(|\.onClick\(|\.bindMenu\(/)
  assert.doesNotMatch(list, /onFilter|onMarkAllRead|onRefresh\b|onUndo|btn_refresh|btn_sync_now|暂无收藏/)
  assert.doesNotMatch(page, /RssReadPanel\(|refreshRssCounts\(|this\.filterRss\(|this\.toggleRssFavorite\(/)
  const views = [...page.matchAll(/\bArticleTable\(\{([\s\S]+?)onLoadMore:/g)]
  assert.equal(views.length, 2)
  for (const [, view] of views) {
    assert.doesNotMatch(view, /onRefresh:|onMarkArticleRead:|onFilter:|onUndo:|onMarkAllRead:/)
    assert.match(view, /onRetry:.*this\.refreshCurrentFeed\(\)/)
    assert.match(view, /onViewArticleOnline:/)
    assert.match(view, /firstVisible: this\.rssAnchor/)
  }
  assert.equal((table.match(/this\.onRetry\(\)/g) || []).length, 1)
  assert.match(part(table, 'this.errorMessage.length > 0', 'this.articles.length === 0'), /btn_retry[\s\S]*this\.onRetry\(\)/)
  assert.match(part(page, 'private async finishFeedRefresh(', 'private clearManualRssRetry('), /await this\.refreshCurrentFeed\(false, downloads\)/)
})

test('scheduled feed refresh updates cached rows and unread badges without a refresh button', async () => {
  const calls = []
  const feeds = [
    { id: 5, lastSyncTime: 0, refreshIntervalMinutes: 30 },
    { id: 6, lastSyncTime: Date.now(), refreshIntervalMinutes: 30 },
    { id: 7, lastSyncTime: 0, refreshIntervalMinutes: 0 }
  ]
  class Parser {
    static downloadKey(feed) { return String(feed.id) }
    async syncFeed(feed) { calls.push(['sync', feed.id]) }
  }
  const db = { queryAllFeeds: async () => feeds, cleanupExpiredArticles: async id => calls.push(['cleanup', id]) }
  const methods = part(page, 'private async autoRefresh(', 'private get isLibraryView()')
  const subject = Function('DBHelper', 'RssParser', stripTypeScriptTypes('class Page {\n' + methods + '\n}') +
    '\nreturn new Page()')(db, Parser)
  Object.assign(subject, { selectedFeedId: 5, feedDataVersion: 1, rssFailCount: new Map(), rssRetryNotBefore: new Map(),
    loadArticles: async id => calls.push(['load', id]) })
  await subject.autoRefresh(false)
  assert.deepEqual(calls, [['sync', 5], ['cleanup', 5], ['load', 5]])
  assert.equal(subject.feedDataVersion, 2)
  assert.equal(subject.autoRefreshRunning, false)
})

test('reading and import remain available without manual read or favorite actions on either RSS layout', () => {
  assert.doesNotMatch(list + article, /isFavorite|[★☆]|onFavorite|onToggleRead|ctx_mark_(?:un)?read|标为[已未]读/)
  assert.match(list, /this\.article\.inLibrary/)
  assert.match(list, /!this\.article\.isRead/)
  assert.match(list, /ctx_view_online/)
  assert.match(article, /this\.openImport\(\)/)
  assert.match(page, /onClassification: \(open: boolean\) => \{ this\.rssReadPanel = open \}/)
  assert.match(part(page, 'private rssObscured(', 'private rssVisibilityChanged('), /this\.rssReadPanel/)
  assert.match(page, /this\.persistRssRead\(row, true\)/)
  const menus = component('CollectionTree')
  const commands = part(menus, "if (this.contextMenuType === 'feed') {", "} else if (this.contextMenuType === 'col') {") +
    part(menus, "} else if (this.contextMenuType === 'subscriptions') {", "} else if (this.contextMenuType === 'websites') {")
  assert.doesNotMatch(commands, /ctx_refresh|ctx_mark_all_read/)
  for (const action of ['ctx_edit_subscription','ctx_unsubscribe','ctx_add_subscription']) assert.ok(commands.includes(action))
})

test('appearance retains the brand and original controls without a preview caption or an orphaned separator', () => {
  const details = part(settings, 'private Details()', 'this.StorageSection()')
  assert.doesNotMatch(details, /文献列表预览|Library preview|Citeora ·/)
  assert.match(details, /Text\('Citeora'\)/)
  for (const section of ['AppearanceSection','AppearanceOptions','SidebarOrderSettings','ColorSchemeSection','LanguageSection']) {
    assert.ok(details.includes(section + '()'))
  }
})

test('RSS import never announces an unfiled destination before the chosen collection is saved', () => {
  const commit = part(article, 'private async addToLibrary(', 'private static rssEntry(')
  assert.match(commit, /result\.errorMessage \|\| I18nUtil\.getString/)
  assert.match(commit, /rss_already_in_library/)
  assert.match(commit, /msg_added_to_library/)
  assert.doesNotMatch(commit, /rss_added_to_library|未分类|uncategorized/i)
})
for (const locale of ['base','zh_CN','en_US']) test(locale + ' RSS guidance matches the remaining actions', () => {
  const data = JSON.parse(read('resources/' + locale + '/element/string.json'))
  const entries = data.string.filter(row => /^help_web_feed_text[12]$/.test(row.name))
  assert.equal(entries.length, 2)
  const help = entries.map(row => row.value).join(' ')
  assert.doesNotMatch(help, /标记已读|刷新|mark all read|refresh/i)
  assert.match(help, /取消订阅|unsubscribe/)
  assert.match(help, /自动|automatically/)
})

// The old badge gave SymbolGlyph the entire tile width, which aligned its ink
// to the start. A centered container must own the tile, with a natural-size glyph.
test('cloud account, in-progress and completed badges center their glyphs independently of the tile size', () => {
  const logo = part(sync, 'private logo()', 'private providers()')
  const badge = part(overlay, 'private badge()', 'private minimized()')
  for (const tile of [logo, badge]) {
    const glyph = part(tile, 'Stack({ alignContent: Alignment.Center })', '}.width(')
    assert.match(glyph, /SymbolGlyph\([\s\S]*sys\.symbol\.icloud/)
    assert.doesNotMatch(glyph, /\.(width|height|padding|offset|position)\(/)
    assert.match(tile, /\}\.width\(.+\)\.height\(.+\)\n\s*\.backgroundColor\(/)
  }
  assert.match(logo, /externaldrive_3/)
  assert.match(badge, /checkmark_circle[\s\S]*exclamationmark_triangle/)
  assert.match(overlay, /private receiptPanel\(\)[\s\S]*Stack\(\{ alignContent: Alignment\.Center \}\)[\s\S]*ProgressType\.Ring[\s\S]*sys\.symbol\.icloud/)
})

const Metrics = Function(stripTypeScriptTypes(read('ets/utils/LayoutMetrics.ets').replace(/^export /gm, '')) +
  '\nreturn LayoutMetrics')()
const view = Function(stripTypeScriptTypes('class Panel {\n' + part(sync, 'private wide()', 'private cards()') +
  '\n}') + '\nreturn new Panel()')()
function sizes(tile, state) {
  const value = key => Function('return ' + tile.match(new RegExp('\\.' + key + '\\((.+?)\\)\\.(?:fontColor|height)\\('))[1]).call(state)
  return [value('fontSize'), value('width')]
}
for (const [name,width,height,desktop] of [['phone',360,780,false], ['tablet',820,1024,false],
  ['desktop',1440,900,true], ['expanded fold',760,720,false], ['short split',320,230,false]]) {
  test(name + ' cloud badge fits the account tile and progress control, inline and standalone', () => {
    for (const embedded of [true, false]) {
      Object.assign(view, { windowWidth:width, paneWidth:width, embedded, ui:new Metrics(width,height,0,2,desktop) })
      for (const tile of [part(sync,'private logo()', 'private providers()'), part(overlay,'private badge()', 'private minimized()')]) {
        const [icon, tileWidth] = sizes(tile,view)
        assert.ok(icon > 0 && tileWidth > icon)
      }
    }
  })
}
