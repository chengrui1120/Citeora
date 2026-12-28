'use strict'
// Run actual ArkTS logic with memory-only adapters. No file picker or system clipboard required.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const citations = readFileSync(join(__dirname, 'citations.cjs'), 'utf8')
const start = citations.indexOf("test('bookSection")
assert.ok(start > 0)
const { load, source, dialogCode, C, L, fixture, hilog } = Function('require', '__dirname',
  citations.slice(0, start) + 'return {load, source, dialogCode, C:CitationService, L:LiteratureItem, fixture, hilog}'
)(require, __dirname)
const parser = load(source('services/BibtexParser'), { LiteratureItem: L, hilog }, 'BibtexParser')
const sample = () => Object.assign(new L(), {
  itemType: 'journalArticle', title: 'Testing A & B <C>', author: 'John Smith', year: 2024,
  publication: 'Journal of Art & Design', volume: '15', doi: '10.1000/abc'
})

test('CSL IDs are unique through chunk 101 and identical across preview, file and clipboard', async () => {
  const articles = Array.from({ length: 101 }, (_, i) => Object.assign(sample(), {
    id: i + 1, title: 'Equal title \f\b\u0002 "a" \\ next\tline'
  }))
  const { view, output } = fixture(11, articles)
  view.previewIndex = 100
  view.updatePreview()
  view.copyToClipboard()
  await view.saveToFile()
  const records = JSON.parse(output.file)
  assert.equal(records.length, 101)
  assert.equal(new Set(records.map(item => item.id)).size, 101)
  assert.deepEqual(records, JSON.parse(output.clipboard))
  assert.deepEqual(records[100], JSON.parse(view.previewText))
  assert.equal(records[0].title, articles[0].title)
})

test('clipboard offers real HTML plus a matching plain text record and falls back on failure', async () => {
  const articles = [sample(), sample()]
  let clipboard
  let rejectRich = false
  const Dialog = load(dialogCode, {
    LiteratureItem: L, CitationService: C, hilog, $r: x => x, AppStorage: { get: () => ({}) },
    pasteboard: {
      MIMETYPE_TEXT_HTML: 'text/html', MIMETYPE_TEXT_PLAIN: 'text/plain',
      createData: (type, text) => text === undefined ? type : { [type]: text },
      getSystemPasteboard: () => ({ setData: async data => {
        if (rejectRich && data['text/html']) throw Error('unsupported HTML')
        clipboard = data
      } })
    }
  }, 'CitationExportDialog')
  const view = Object.assign(new Dialog(), { articles, selectedIndex: 1 })
  view.copyToClipboardHtml()
  await new Promise(setImmediate)
  assert.equal(clipboard['text/plain'], C.formatArticles(articles, 1))
  const html = clipboard['text/html']
  assert.equal(html.match(/<p\b/g).length, 2)
  assert.ok(html.includes('<i>Journal of Art &amp; Design, 15</i>'), html)
  // APA applies sentence case before encoding the markup.
  assert.ok(html.includes('Testing a &amp; b &lt;c&gt;') && !/<c>/i.test(html))
  assert.ok(html.includes('<a href="https://doi.org/10.1000/abc">'))
  rejectRich = true
  view.copyToClipboardHtml()
  await new Promise(setImmediate)
  assert.deepEqual(clipboard, { 'text/plain': C.formatArticles(articles, 1) })
})

test('a malformed record does not swallow valid records or change original source lines', () => {
  const input = '\ufeff% metadata\r\n@comment{ @article{x,title={omitted}} }\r\n\r\n' +
    '@article{a,title={A}}\r\n@book{b,title={missing}\r\n@article(c,title="C (1999)",year=1999)'
  assert.ok(parser.looksLikeBibtex(input))
  const rows = parser.inspect(input)
  assert.deepEqual(rows.map(row => [row.issue, row.ordinal, row.line]),
    [['', 1, 4], ['unclosed', 2, 5], ['', 3, 6]])
  assert.deepEqual(parser.parseMultiple(input).map(row => row.title), ['A', 'C (1999)'])
})

test('defects are localized and records with nested braces/escaped quotes stay valid', () => {
  const input = ['@article broken', '@book{a,title="oops}', '@article{b,title={valid},year=20X3}',
    '@book{c,year=2004}', '@article{d,title="The {A} and {B}",year=2000}'].join('\n')
  assert.deepEqual(parser.inspect(input).map(row => row.issue), ['opening', 'quote', 'year', 'empty', ''])
  assert.equal(parser.parseMultiple(input)[0].title, 'The A and B')
})

test('BibTeX escaped punctuation, literal braces and backslashes round-trip', () => {
  for (const title of ['x } and {\\', 'Abc {X}', 'A&%_#', 'A\\B {test} 50%', 'Set { of elements']) {
    const bib = C.toBibtex(Object.assign(sample(), { title }))
    const rows = parser.inspect(bib)
    assert.equal(rows.length, 1)
    assert.equal(rows[0].issue, '', bib)
    assert.equal(rows[0].article.title, title, bib)
  }
})
test('structural punctuation in names, volume and links cannot terminate the surrounding entry', () => {
  const item = Object.assign(sample(), { author: 'John Smith}', volume: '9{', issue: '}', pages: '15}',
    link: 'https://example.org/a}?b=foo%20bar&x=z#frag', doi: '10.1000/{b_a#' })
  const bib = C.toBibtex(item)
  assert.ok(bib.includes('foo%20bar&x=z#frag'))
  const [record] = parser.inspect(bib)
  assert.equal(record.issue, '')
  for (const field of ['volume', 'issue', 'pages', 'link', 'doi']) assert.equal(record.article[field], item[field])
})

function logic(name, begin, end, env) {
  const src = source('components/' + name)
  const a = src.indexOf(begin)
  const b = src.indexOf(end, a)
  assert.ok(a > 0 && b > a)
  return load('class Logic {\n' + src.slice(a, b) + '\n}', env, 'Logic')
}
function smart(db = {}) {
  const Dialog = logic('SmartImportDialog', '  private async startBibtexImport(',
    '  private async rollbackConfirmationChanges(', {
      BibtexParser: parser, DBHelper: {
        importDoi: doi => doi.toLowerCase(), findLiteratureItemIdByIdentity: async () => 0,
        queryLiteratureItemByDoi: async () => undefined, ...db
      },
      hilog, DOMAIN: 1, TAG: 'test', SmartImportResult: class {}, $r: x => x,
      ServiceMsg: { format: (key, [title]) => key + ' ' + title }
    })
  return Object.assign(new Dialog(), { fileRequest: 0, pendingBibtexItems: [] })
}
test('review is read-only, skips duplicates and errors, offers optional library links, counts actual writes', async () => {
  const saved = []
  const d = smart({
    queryLiteratureItemByDoi: async doi => doi === '10.1/exists' ? { id: 4 } : undefined,
    saveBibtexItem: async (item, id) => {
      saved.push([item.title, id])
      return { created: !item.doi, linked: true, id: item.doi ? 4 : 1 }
    }
  })
  await d.startBibtexImport(['@book{x,title={New}}', '@book{y,title={New}}',
    '@article{a,title={Old},doi={10.1/exists}}', '@article{b,title={Old copy},doi={10.1/EXISTS}}',
    '@article{c,year={2000}}'].join('\n'))
  assert.equal(d.importState, 'preview')
  assert.deepEqual(saved, [])
  assert.deepEqual(d.pendingBibtexItems.map(r => r.title), ['New'])
  assert.deepEqual(d.batchRecords.map(r => r.duplicateOf), [0, 1, 0, 3, 0])
  d.pendingBibtexItems = d.queuedBibtex(d.batchRecords, true)
  const changes = { links: [], collectionId: 3 }
  assert.equal(await d.confirmPendingBibtex(changes), 1)
  assert.deepEqual(saved, [['New', 3], ['Old', 3]])
  assert.deepEqual([changes.created, changes.linkedExisting, d.batchProgress], [1, 1, 2])
})
test('cancelled lookup cannot publish a stale result and invalid-only files can still be reviewed', async () => {
  let finish
  const d = smart({ findLiteratureItemIdByIdentity: () => new Promise(resolve => { finish = resolve }) })
  const old = d.startBibtexImport('@book{x,title={Old}}')
  await d.startBibtexImport('@book{x,title={Bad},year=oops}')
  finish(0)
  await old
  assert.equal(d.importState, 'preview')
  assert.equal(d.batchRecords[0].issue, 'year')
  assert.deepEqual(d.pendingBibtexItems, [])
})
test('ambiguous identities are isolated while transient failures are rechecked on save', async () => {
  const d = smart({ findLiteratureItemIdByIdentity: async item => {
    if (item.title === 'Ambiguous') throw new Error('lt_ambiguous_item Ambiguous')
    if (item.title === 'Transient') throw new Error('lookup unavailable')
    return 0
  } })
  await d.startBibtexImport('@book{a,title={Ambiguous}}\n@book{b,title={Transient}}\n@book{c,title={New}}')
  assert.equal(d.batchCheckFailed, true)
  assert.equal(d.batchRecords[0].issue, 'ambiguous')
  assert.deepEqual(d.pendingBibtexItems.map(r => r.title), ['Transient', 'New'])
})
test('responsive review switches layout, prioritizes errors and keeps every source record accessible', () => {
  const Review = logic('BibtexBatchReview', '  aboutToAppear()', '  @Builder', { Edge: { Top: 0 } })
  const records = parser.inspect(Array.from({ length: 68 }, (_, n) => '@book{b' + n + ',title={Book ' + n + '}}')
    .concat('@book{bad,year=wrong}').join('\n'))
  records[0].existing = 4
  const v = Object.assign(new Review(), { records, pageSize: 32, page: 0, scroller: { scrollEdge() {} } })
  v.aboutToAppear()
  for (const [widthVp, expanded, wide] of [[340,false,false], [680,false,true], [940,false,true],
    [590,true,true], [490,true,false]]) {
    Object.assign(v, { widthVp, fold: { expanded } })
    assert.equal(v.wide(), wide)
  }
  assert.equal(v.filter, 2)
  assert.equal(v.visible()[0].issue, 'year')
  assert.deepEqual([v.queued(), v.skipped()], [67, 2])
  v.linkExisting = true
  assert.deepEqual([v.queued(), v.skipped()], [68, 1])
  v.show(0)
  assert.equal(v.pageCount(), 3)
  v.jump(99)
  assert.equal(v.visible().length, 3)
  v.show(3)
  assert.equal(v.page, 0)
  assert.equal(v.visible()[0].existing, 4)
  v.jump(2)
  assert.equal(v.visible()[4].ordinal, 69)
})
