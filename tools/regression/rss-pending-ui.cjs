'use strict'
// Use the production page and sidebar, with the RDB promises held at specific
// points so we can observe the UI before, during and after each commit.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const source = readFileSync(join(__dirname, 'rss-read-actions.cjs'), 'utf8').replaceAll('\r', '')
const { setup, article, tick, sidebar } = Function('require', '__dirname',
  source.slice(0, source.indexOf("\ntest('")) + '\nreturn { setup, article, tick, sidebar }')(require, __dirname)

function dwell({ view, timers }, id) {
  view.handleArticleClick(id)
  timers.get(view.articleReadTimerId)()
}

test('a quick scan cancels, a completed dwell immediately updates detail, list and badge despite a slow save', async () => {
  const write = Promise.withResolvers(), writes = []
  const page = setup({ updateArticleReadStatus(id, value) { writes.push([id, value]); return write.promise } })
  const { view, timers } = page
  const rows = view.articles
  view.handleArticleClick(2)
  const stale = timers.get(view.articleReadTimerId)
  view.handleArticleClick(1)
  stale()
  assert.deepEqual(writes, [])
  assert.equal(view.articles, rows)
  assert.deepEqual(view.feedUnreadCounts, { feed_1: 2, feed_2: 1 })
  timers.get(view.articleReadTimerId)()
  assert.equal(view.selectedArticle.isRead, true)
  assert.equal(view.articles[0].isRead, true)
  assert.equal(rows[0].isRead, false)
  assert.equal(view.articles[1], rows[1])
  assert.deepEqual(view.feedUnreadCounts, { feed_1: 1, feed_2: 1 })
  view.handleArticleClick(2)
  assert.equal(view.articles[0].isRead, true)
  view.handleArticleClick(1)
  assert.equal(view.articleReadTimerId, -1)
  assert.equal(view.selectedArticle.isRead, true)
  write.resolve()
  await tick()
  assert.deepEqual(writes, [[1, true]])
  assert.equal(view.rssPendingReadCount, 0)
  assert.equal(view.rssReadVersion, 1)
  assert.equal(view.feedUnreadCounts.feed_1, 1)
})

for (const failFirst of [true, false]) {
  test('two reads on one feed settle independently, first rejects=' + failFirst, async () => {
    const first = Promise.withResolvers(), second = Promise.withResolvers()
    const page = setup({ updateArticleReadStatus: id => id === 1 ? first.promise : second.promise })
    const { view, notices } = page
    dwell(page, 1)
    dwell(page, 3)
    assert.deepEqual(view.articles.map(a => a.isRead), [true, false, true])
    assert.equal(view.feedUnreadCounts.feed_1, 0)
    if (failFirst) second.resolve()
    else second.reject(Error('write failed'))
    await tick()
    assert.equal(view.selectedArticle.isRead, failFirst)
    assert.equal(view.rssPendingReadCount, 1)
    if (failFirst) first.reject(Error('write failed'))
    else first.resolve()
    await tick()
    assert.deepEqual(view.articles.map(a => a.isRead), [!failFirst, false, failFirst])
    assert.equal(view.feedUnreadCounts.feed_1, 1)
    assert.equal(view.rssPendingReadCount, 0)
    assert.deepEqual(notices, ['app.string.msg_status_update_failed'])
  })
}

for (const aggregate of [true, false]) {
  test('a concurrent reload keeps pending rows gray, preserves new arrivals and fresh metadata, aggregate=' + aggregate, async () => {
    const write = Promise.withResolvers()
    const query = async () => [article(4), Object.assign(article(1), { title: 'Updated while saving' })]
    const { view, notices } = setup({ markAllReadByFeedId: () => write.promise, markAllRssArticlesRead: () => write.promise,
      queryAllFeedsArticlesPage: query, queryArticlesByFeedIdPage: query, queryArticleById: async id => article(id) })
    if (!aggregate) Object.assign(view, { selectedFeedId: 1, activeTabType: 'feed' })
    view.handleArticleClick(3)
    const marking = view.requestMarkFeedRead(aggregate ? 0 : 1)
    assert.deepEqual(view.articles.map(a => a.isRead), [true, aggregate, true])
    assert.equal(view.selectedArticle.isRead, true)
    assert.equal(view.articleReadTimerId, -1)
    assert.deepEqual(view.feedUnreadCounts, { feed_1: 0, feed_2: aggregate ? 0 : 1 })
    assert.deepEqual(notices, [])
    view.feedDataVersion++
    if (aggregate) await view.loadAggregateArticles()
    else await view.loadArticles(1)
    assert.deepEqual(view.articles.map(a => a.isRead), [false, true])
    assert.equal(view.selectedArticle.isRead, true)
    write.reject(Error('write failed'))
    await marking
    assert.deepEqual(view.articles.map(a => a.isRead), [false, false])
    assert.equal(view.articles[1].title, 'Updated while saving')
    assert.equal(view.selectedArticle.isRead, false)
    assert.deepEqual(view.feedUnreadCounts, { feed_1: 2, feed_2: 1 })
    assert.deepEqual(notices, ['app.string.msg_status_update_failed'])
  })
}

for (const commitSingle of [true, false]) for (const commitAll of [true, false]) {
  test('overlapping pending reads preserve committed changes, single=' + commitSingle + ', bulk=' + commitAll, async () => {
    const single = Promise.withResolvers(), all = Promise.withResolvers()
    const page = setup({ updateArticleReadStatus: () => single.promise, markAllRssArticlesRead: () => all.promise })
    const { view } = page
    dwell(page, 1)
    const bulk = view.requestMarkFeedRead(0)
    assert.ok(view.articles.every(a => a.isRead))
    if (commitAll) all.resolve()
    else all.reject(Error('bulk failed'))
    await bulk
    assert.equal(view.articles[0].isRead, true)
    assert.equal(view.feedUnreadCounts.feed_1, commitAll ? 0 : 1)
    if (commitSingle) single.resolve()
    else single.reject(Error('single failed'))
    await tick()
    assert.deepEqual(view.articles.map(a => a.isRead), [commitAll || commitSingle, commitAll, commitAll])
    assert.equal(view.selectedArticle.isRead, commitAll || commitSingle)
    assert.deepEqual(view.feedUnreadCounts, { feed_1: commitAll ? 0 : commitSingle ? 1 : 2, feed_2: commitAll ? 0 : 1 })
    assert.equal(view.rssPendingReadCount, 0)
  })
}

test('a page appended before a slow detail write finishes keeps the preview for that identity only', async () => {
  const write = Promise.withResolvers()
  const { view } = setup({ updateArticleReadStatus: () => write.promise,
    queryAllFeedsArticlesPage: async () => [article(3), article(2, 2), article(1)] })
  Object.assign(view, { articles: [article(4)], rssHasMore: true, selectedArticleId: 3, selectedArticle: article(3) })
  const saving = view.persistRssRead(view.selectedArticle, true)
  await view.loadMoreRssArticles()
  assert.deepEqual(view.articles.map(a => a.isRead), [false, true, false, false])
  view.articles = [Object.assign(article(3, 1, true), { dateAdded: 1010 })]
  write.reject(Error('failed'))
  await saving
  assert.equal(view.articles[0].isRead, true)
  assert.equal(view.selectedArticle.isRead, false)
})

test('an explicit unread during a failed auto-read cannot double increment the badge', async () => {
  const read = Promise.withResolvers(), unread = Promise.withResolvers()
  const page = setup({ updateArticleReadStatus: (id, state) => state ? read.promise : unread.promise })
  const { view } = page
  dwell(page, 1)
  view.markSingleArticleRead(1)
  assert.equal(view.feedUnreadCounts.feed_1, 2)
  read.reject(Error('write failed'))
  await tick()
  assert.equal(view.feedUnreadCounts.feed_1, 2)
  unread.resolve()
  await tick()
  assert.equal(view.selectedArticle.isRead, false)
  assert.equal(view.feedUnreadCounts.feed_1, 2)
})

test('the latest explicit choice wins when read, unread and read overlap a delayed save', async () => {
  const writes = []
  const page = setup({ updateArticleReadStatus(id, value) {
    const gate = Promise.withResolvers()
    writes.push({ id, value, gate })
    return gate.promise
  } })
  const { view } = page
  dwell(page, 1)
  view.markSingleArticleRead(1)
  view.markSingleArticleRead(1)
  assert.deepEqual(writes.map(w => w.value), [true, false, true])
  assert.equal(view.selectedArticle.isRead, true)
  assert.equal(view.feedUnreadCounts.feed_1, 1)
  for (const write of writes) {
    write.gate.resolve()
    await tick()
    assert.equal(view.articles[0].isRead, true)
    assert.equal(view.feedUnreadCounts.feed_1, 1)
  }
  assert.equal(view.rssPendingReadCount, 0)
})

test('repeat taps share the same bulk save until a new feed revision arrives', async () => {
  const calls = []
  const { view, notices } = setup({ markAllReadByFeedId() {
    const next = Promise.withResolvers()
    calls.push(next)
    return next.promise
  } })
  const first = view.requestMarkFeedRead(1)
  const duplicate = view.requestMarkFeedRead(1)
  assert.equal(calls.length, 1)
  assert.deepEqual(notices, [])
  view.feedDataVersion++
  view.articles = [article(4)]
  const next = view.requestMarkFeedRead(1)
  assert.equal(calls.length, 2)
  assert.equal(view.articles[0].isRead, true)
  calls[0].resolve()
  calls[1].resolve()
  await Promise.all([first, duplicate, next])
  assert.equal(view.rssPendingReadCount, 0)
  assert.deepEqual(notices, ['app.string.rss_feed_read_done', 'app.string.rss_feed_read_done'])
})

test('the sidebar defers a stale count query but keeps feed titles current until the last write completes', async () => {
  const query = Promise.withResolvers()
  let calls = 0
  const nav = sidebar({ queryAllFeeds: async () => [{ id: 1, title: 'Fresh title' }],
    queryAllUnreadCounts: async () => ++calls === 1 ? query.promise : { feed_1: 1 } })
  const loading = nav.loadFeeds()
  await tick()
  nav.rssPendingReadCount = 2
  nav.feedUnreadCounts = { feed_1: 0 }
  query.resolve({ feed_1: 3 })
  await loading
  assert.equal(nav.feedUnreadCounts.feed_1, 0)
  await nav.loadFeeds()
  assert.equal(nav.feeds[0].title, 'Fresh title')
  assert.equal(calls, 1)
  nav.rssPendingReadCount = 1
  nav.onRssPendingReadCountChanged()
  await tick()
  assert.equal(calls, 1)
  nav.rssPendingReadCount = 0
  nav.onRssPendingReadCountChanged()
  await tick()
  assert.equal(calls, 2)
  assert.equal(nav.feedUnreadCounts.feed_1, 1)
})
