'use strict'
// Exercise the HarmonyOS subscription menus, delayed read and RDB together.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const suite = readFileSync(join(__dirname, 'library.cjs'), 'utf8').replaceAll('\r', '')
const { load, source, fixture } = Function('require', '__dirname',
  suite.slice(0, suite.indexOf("\ntest('")) + '\nreturn { load, source, fixture }')(require, __dirname)
const index = source('pages/Index')
const tree = source('components/CollectionTree')
const list = source('components/ArticleTable').replaceAll('\r', '')
const Article = load(source('model/RssArticle').replace('@Observed', ''), {}, 'RssArticle')
const tick = () => new Promise(resolve => setImmediate(resolve))
const hilog = { info() {}, warn() {}, error() {} }
function part(src, start, end) {
  const i = src.indexOf(start), j = src.indexOf(end, i + start.length)
  assert.ok(i >= 0 && j > i, start)
  return src.slice(i, j)
}
function subject(body, env = {}) {
  return load('class View {\n' + body + '\n}', { hilog, TAG: '', DOMAIN: 0, ...env }, 'new View()')
}
function article(id, feedId = 1, read = false) {
  return Object.assign(new Article(), { id, feedId, dateAdded: id + 100, isRead: read, link: 'https://example.test/' + id })
}
function setup(DBHelper = {}) {
  const timers = new Map(), notices = []
  let timer = 0
  const view = subject(part(index, '  private isAggregateFeedView(', '  private async loadAggregateFeedData(') +
    part(index, '  private async checkRssSelection(', '  private openUrl('), {
    DBHelper, RssArticle: Article, RSS_ARTICLE_PAGE_SIZE: 200, $r: id => id,
    setTimeout(f, ms) { assert.equal(ms, 1500); timers.set(++timer, f); return timer },
    clearTimeout(id) { timers.delete(id) }
  })
  Object.assign(view, { articles: [article(1), article(2, 2), article(3)], selectedArticleId: 0, readingArticleId: 0,
    selectedFeedId: 0, activeTabType: 'subscription', rssReadVersion: 0, feedDataVersion: 1, feedViewToken: 1,
    rssLoadToken: 0, rssFilter: 0, rssAnchor: 0, feedUnreadCounts: { feed_1: 2, feed_2: 1 },
    showToast: message => notices.push(message) })
  return { view, timers, notices }
}
function sidebar(db) {
  return Object.assign(subject(part(tree, '  private async loadFeeds(', '  private async loadCollections(') +
    part(tree, '  private getUnreadCount(', '  private parseFeedId(') +
    part(tree, '  private isFeedNode(', '  private getAnimNodeId('), {
    AppStorage: { setOrCreate() {} }, DBHelper: db
  }), { feedLoadToken: 0, rssReadVersion: 0, feedUnreadCounts: {}, rebuildVisibleNodes() {},
    fontSecondary: 'gray', fontPrimary: 'normal', fontAccent: 'selected' })
}
function runMenu(type, end, target) {
  const group = part(tree, "if (this.contextMenuType === '" + type + "') {",
    "} else if (this.contextMenuType === '" + end + "') {")
  const action = group.match(/MenuItem\(\{ content: \$r\('app\.string\.(?:rss_mark_feed_read|btn_mark_all_read)'\) \}\)\s*\.onClick\(\(\) => \{([^}]+)\}/)
  assert.ok(action, type + ' read command')
  return Function(action[1]).call(target)
}

test('feed and root menus target the clicked scope, including on long press', () => {
  const calls = [], target = { menuFeedId: 2, selectedFeedId: 1, onMarkFeedRead: id => calls.push(id) }
  runMenu('feed', 'col', target)
  for (const id of [0, NaN, -1]) { target.menuFeedId = id; runMenu('feed', 'col', target) }
  runMenu('subscriptions', 'websites', target)
  assert.deepEqual(calls, [2, 0])
  const rows = Object.assign(subject(part(list, '  private markContextFeedRead(', '  @Builder\n  articleContextMenuBuilder(')), target, { articles: [article(1), article(2, 2)], selectedArticleId: 1, contextMenuArticleId: 2 })
  rows.markContextFeedRead()
  rows.contextMenuArticleId = 99
  rows.markContextFeedRead()
  assert.deepEqual(calls, [2, 0, 2])
  for (const [src, builder] of [[tree, 'nodeContextMenuBuilder'], [list, 'articleContextMenuBuilder']]) {
    for (const gesture of ['RightClick', 'LongPress']) {
      assert.match(src, new RegExp('this\\.' + builder + ',\\s*ResponseType\\.' + gesture))
    }
  }
  assert.equal((list.match(/onAppear: .*this\.contextMenuArticleId = article\.id/g) || []).length, 2)
  assert.equal((index.match(/onMarkFeedRead: .*this\.requestMarkFeedRead\(feedId\)/g) || []).length, 3)
})

test('read flags and badges persist beyond the first page, including an off-page detail and a later new arrival', async t => {
  const { db, DBHelper: d } = fixture(t)
  db.exec("INSERT INTO rss_feeds(url,title) VALUES ('one','Alpha'),('two','Beta')")
  const insert = db.prepare('INSERT INTO rss_articles(feedId,dateAdded,guid,title) VALUES (?,?,?,?)')
  for (let i = 1; i <= 421; i++) insert.run(i % 2 ? 1 : 2, 100 + i, 'a' + i, 'Item ' + i)
  const { view, notices } = setup(d)
  view.selectedArticleId = 420
  view.selectedArticle = article(420, 2)
  view.feedUnreadCounts = await d.queryAllUnreadCounts()
  const other = view.articles[0]
  await view.requestMarkFeedRead(2)
  assert.equal(view.articles[0], other)
  assert.deepEqual(view.articles.map(row => row.isRead), [false, true, false])
  assert.equal(view.selectedArticle.isRead, true)
  assert.deepEqual(view.feedUnreadCounts, { feed_1: 211, feed_2: 0 })
  assert.deepEqual(await d.queryAllUnreadCounts(), { feed_1: 211 })
  const nav = sidebar({ queryAllFeeds: async () => [{ id: 1 }, { id: 2 }], queryAllUnreadCounts: () => d.queryAllUnreadCounts() })
  assert.equal(nav.nodeTextColor('feed_2'), 'normal')
  await nav.loadFeeds()
  assert.equal(nav.nodeTextColor('feed_2'), 'gray')
  assert.equal(nav.nodeTextColor('feed_1'), 'normal')
  await view.requestMarkFeedRead(0)
  await nav.loadFeeds()
  assert.deepEqual(nav.feedUnreadCounts, { feed_1: 0, feed_2: 0 })
  assert.equal(nav.feeds.length, 2)
  assert.ok(view.articles.every(row => row.isRead))
  assert.deepEqual(await d.rssCounts(0), [421, 0, 0])
  insert.run(1, 999, 'later', 'New arrival')
  await nav.loadFeeds()
  assert.deepEqual(nav.feedUnreadCounts, { feed_1: 1, feed_2: 0 })
  assert.equal(nav.nodeTextColor('feed_1'), 'normal')
  assert.deepEqual(notices, ['app.string.rss_feed_read_done', 'app.string.rss_all_read_done'])
})

test('a pending read grays only the active title, a quick switch cancels it, and commit publishes a fresh row', async () => {
  const writes = []
  const { view, timers } = setup({ updateArticleReadStatus: async (...args) => writes.push(args) })
  const row = subject(part(list, '  private showsUnread(', '  build() {'))
  const unread = i => Object.assign(row, { article: view.articles[i], readingArticleId: view.readingArticleId }).showsUnread()
  const initial = view.articles
  view.handleArticleClick(1)
  const stale = timers.get(view.articleReadTimerId)
  assert.equal(unread(0), false)
  assert.equal(unread(1), true)
  assert.equal(initial[0].isRead, false)
  view.handleArticleClick(2)
  stale()
  assert.equal(unread(0), true)
  assert.equal(unread(1), false)
  assert.deepEqual(writes, [])
  timers.get(view.articleReadTimerId)()
  await tick()
  assert.deepEqual(writes, [[2, true]])
  assert.notEqual(view.articles[1], initial[1])
  assert.equal(view.articles[0], initial[0])
  assert.equal(view.readingArticleId, 0)
  assert.equal(unread(1), false)
  assert.equal(view.selectedArticle.isRead, true)
  assert.deepEqual(view.feedUnreadCounts, { feed_1: 2, feed_2: 0 })
  assert.equal((list.match(/fontColor\(this\.showsUnread\(\) \? this\.fontPrimary : this\.fontSecondary\)/g) || []).length, 2)
})

test('read titles and feed names stay legible on selected rows and both backgrounds in every theme', () => {
  const theme = source('utils/ThemePalette')
  const palettes = load(theme.slice(0, theme.indexOf('export const SCHEME_IDS')), {}, 'SCHEME_MAP')
  function luminance(rgb) {
    const [r, g, b] = rgb.slice(1).match(/../g).map(v => parseInt(v, 16) / 255)
      .map(v => v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4)
    return 0.2126 * r + 0.7152 * g + 0.0722 * b
  }
  for (const variants of Object.values(palettes)) for (const colors of Object.values(variants)) {
    assert.notEqual(colors.themeFontSecondary, colors.themeFontPrimary)
    const text = luminance(colors.themeFontSecondary)
    for (const background of [colors.themeRowSelected, colors.themeComponentBackground, colors.themeSidebarBackground]) {
      const surface = luminance(background)
      assert.ok((Math.max(text, surface) + 0.05) / (Math.min(text, surface) + 0.05) >= 4.5)
    }
  }
})

test('a stale badge query cannot restore unread counts after a commit', async () => {
  let resolve, calls = 0
  const nav = sidebar({ queryAllFeeds: async () => [{ id: 1 }], queryAllUnreadCounts: async () =>
    ++calls === 1 ? new Promise(r => { resolve = r }) : {} })
  const loading = nav.loadFeeds()
  await tick()
  nav.rssReadVersion++
  resolve({ feed_1: 2 })
  await loading
  assert.deepEqual(nav.feedUnreadCounts, { feed_1: 0 })
  assert.equal(calls, 2)
})

for (const aggregate of [true, false]) for (const more of [true, false]) {
  test('late RSS page after read, combined=' + aggregate + ', next page=' + more, async () => {
    let release, calls = 0
    const query = async () => ++calls === 1 ? new Promise(r => { release = r }) : [article(3, 1, true)]
    const { view } = setup({ queryAllFeedsArticlesPage: query, queryArticlesByFeedIdPage: query,
      updateArticleReadStatus: async () => {}, markAllReadByFeedId: async () => {} })
    if (!aggregate) Object.assign(view, { selectedFeedId: 1, activeTabType: 'feed' })
    view.articles = more ? [article(1)] : [article(3)]
    view.rssHasMore = more
    view.selectedArticle = article(3)
    view.selectedArticleId = 3
    const loading = more ? view.loadMoreRssArticles() : aggregate ? view.loadAggregateArticles() : view.loadArticles(1)
    if (more) await view.requestMarkFeedRead(1)
    else await view.persistRssRead(view.articles[0], true)
    release([article(3)])
    await loading
    assert.equal(view.articles.at(-1).isRead, true)
    assert.equal(view.selectedArticle.isRead, true)
    assert.equal(view.rssLoadingMore, false)
    assert.equal(calls, 2)
  })
}

test('a read committed during a detail lookup survives an off-page stale result', async () => {
  let release, calls = 0
  const { view } = setup({ queryArticleById: async () => ++calls === 1 ?
    new Promise(r => { release = r }) : article(9, 1, true), updateArticleReadStatus: async () => {} })
  view.selectedArticleId = 9
  view.selectedArticle = article(9)
  const check = view.checkRssSelection(0)
  await view.persistRssRead(view.selectedArticle, true)
  release(article(9))
  await check
  assert.equal(view.selectedArticle.isRead, true)
  assert.equal(calls, 2)
})

test('invalid scopes do nothing and failed writes restore the unread appearance without changing the data', async () => {
  const fail = async () => { throw Error('write failed') }
  const { view, notices, timers } = setup({ updateArticleReadStatus: fail, markAllReadByFeedId: fail,
    markAllRssArticlesRead: fail })
  for (const invalid of [-1, undefined, NaN, 1.5]) await view.requestMarkFeedRead(invalid)
  assert.deepEqual(notices, [])
  view.handleArticleClick(1)
  timers.get(view.articleReadTimerId)()
  await tick()
  await view.requestMarkFeedRead(1)
  await view.requestMarkFeedRead(0)
  assert.equal(view.readingArticleId, 0)
  assert.equal(view.rssReadVersion, 0)
  assert.equal(view.selectedArticle.isRead, false)
  assert.ok(view.articles.every(row => !row.isRead))
  assert.deepEqual(view.feedUnreadCounts, { feed_1: 2, feed_2: 1 })
  assert.deepEqual(notices, Array(3).fill('app.string.msg_status_update_failed'))
})

test('online menu, double-click and detail links persist reads only after browser activation succeeds', async () => {
  const writes = []
  const { view } = setup({ updateArticleReadStatus: async id => writes.push(id) })
  view.openUrl = () => false
  await view.handleArticleDoubleClick(1)
  assert.deepEqual(writes, [])
  view.openUrl = () => true
  view.viewArticleOnline(2)
  await tick()
  await view.handleArticleDoubleClick(1)
  await view.openRssLink(view.articles[2], 'https://example.test/3', 'Third')
  await view.handleArticleDoubleClick(2)
  assert.deepEqual(writes, [2, 1, 3])
  assert.deepEqual(view.feedUnreadCounts, { feed_1: 0, feed_2: 0 })
})

test('an unchanged order updates the RSS data source without jumping to the first visible row', () => {
  const rows = [article(1), article(2), article(3)]
  const table = subject(part(list, '  private onArticlesChanged(', '  aboutToDisappear('),
    { setTimeout() { assert.fail('unnecessary scroll') } })
  Object.assign(table, { articleSource: { totalCount: () => rows.length, getData: i => rows[i],
    reloadData: next => assert.equal(next[1].isRead, true) }, firstVisible: 1,
    articles: [rows[0], article(2, 1, true), rows[2]] })
  table.onArticlesChanged()
})

test('opening a link during the delayed write cannot decrement the badge twice after a tab change', async () => {
  const writes = []
  const { view, timers } = setup({ updateArticleReadStatus: () => new Promise(r => writes.push(r)) })
  view.handleArticleClick(1)
  timers.get(view.articleReadTimerId)()
  view.openUrl = () => true
  const online = view.openRssLink(view.selectedArticle, 'https://example.test/1', 'First')
  Object.assign(view, { selectedArticleId: 0, articles: [], feedViewToken: 2 })
  writes.forEach(done => done())
  await online
  await tick()
  assert.equal(writes.length, 1)
  assert.deepEqual(view.feedUnreadCounts, { feed_1: 1, feed_2: 1 })
})

test('new arrivals during mark-all require a fresh query instead of clearing new badges', async () => {
  let done
  const { view } = setup({ markAllRssArticlesRead: () => new Promise(r => { done = r }) })
  const marking = view.requestMarkFeedRead(0)
  view.feedDataVersion++
  view.articles = [article(4)]
  view.feedUnreadCounts = { feed_1: 1 }
  done()
  await marking
  assert.equal(view.articles[0].isRead, false)
  assert.deepEqual(view.feedUnreadCounts, { feed_1: 1 })
  assert.equal(view.feedDataVersion, 3)
})

for (const when of ['before', 'after', 'deleted', 'replaced']) {
  test('only a verified off-page detail can finish reading after refresh: ' + when, async () => {
    const writes = []
    let resolve
    const { view, timers } = setup({ queryArticleById: () => new Promise(r => { resolve = r }),
      updateArticleReadStatus: async id => writes.push(id) })
    view.handleArticleClick(1)
    view.articles = [article(4)]
    const check = view.checkRssSelection(++view.rssLoadToken)
    if (when === 'after') {
      timers.get(view.articleReadTimerId)()
      await tick()
      assert.deepEqual(writes, [])
    }
    resolve(when === 'deleted' ? null : article(1, when === 'replaced' ? 2 : 1))
    await check
    if (view.articleReadTimerId !== -1) timers.get(view.articleReadTimerId)()
    await tick()
    if (when === 'deleted' || when === 'replaced') {
      assert.deepEqual(writes, [])
    } else {
      assert.deepEqual(writes, [1])
      assert.equal(view.selectedArticle.isRead, true)
      assert.equal(view.feedUnreadCounts.feed_1, 1)
    }
  })
}

test('a sync during a single read cannot deduct the same badge again on a different tab', async () => {
  let done
  const { view } = setup({ updateArticleReadStatus: () => new Promise(r => { done = r }) })
  const saving = view.persistRssRead(view.articles[0], true)
  view.feedDataVersion++
  view.feedUnreadCounts = { feed_1: 1, feed_2: 1 }
  view.articles = [article(2, 2)]
  done()
  await saving
  assert.deepEqual(view.feedUnreadCounts, { feed_1: 1, feed_2: 1 })
  assert.equal(view.articles[0].isRead, false)
  assert.equal(view.feedDataVersion, 3)
})

for (const aggregate of [true, false]) {
  test('a first-page refresh and load-more keep a continuous cursor, combined=' + aggregate, async () => {
    const page = (top, n) => Array.from({ length: n }, (_, i) => article(top - i))
    const calls = []
    const query = (...args) => new Promise(resolve => calls.push({ resolve, cursor: args[aggregate ? 1 : 2] }))
    const { view } = setup({ queryAllFeedsArticlesPage: query, queryArticlesByFeedIdPage: query })
    if (!aggregate) Object.assign(view, { selectedFeedId: 1, activeTabType: 'feed' })
    view.articles = page(401, 200)
    view.rssHasMore = true
    const first = aggregate ? view.loadAggregateArticles() : view.loadArticles(1)
    const next = view.loadMoreRssArticles()
    calls[0].resolve(page(402, 201))
    await first
    calls[1].resolve(page(201, 201))
    await tick()
    assert.deepEqual(calls.map(c => c.cursor), [0, 202, 203])
    calls[2].resolve(page(202, 201))
    await next
    assert.deepEqual(view.articles.map(item => item.id), page(402, 400).map(item => item.id))
    assert.equal(view.rssLoadingMore, false)
  })
}
