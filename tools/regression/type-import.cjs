'use strict'
// Execute the shipped parser, decision logic and metadata migration against in-memory SQLite.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const env = readFileSync(join(__dirname, 'roundtrip-export.cjs'), 'utf8').split("test('BibTeX recognizes")[0]
const { source, load, doc, database, drafts, C, L, readers, parser, hilog } =
  Function('require', '__dirname', env + '\nreturn {source,load,doc,database,drafts,C,L,readers,parser,hilog}')(require, __dirname)
const P = load(source('model/PublicationTypes'), { LiteratureItem: L }, 'PublicationTypes')
const DOI = load(source('services/DoiService'), { LiteratureItem: L, hilog }, 'DoiService')
function logic(name, start, end, globals) {
  const text = source('components/' + name)
  const a = text.indexOf(start), b = text.indexOf(end, a)
  assert.ok(a > 0 && b > a)
  return load('class Logic {\n' + text.slice(a, b) + '\n}', globals, 'Logic')
}
function dialog(db) {
  const D = logic('SmartImportDialog', '  private async startBibtexImport(',
    '  private async rollbackConfirmationChanges(', {
      BibtexParser: parser, DBHelper: db, hilog, DOMAIN: 1, TAG: 'test',
      SmartImportResult: class {}, $r: key => key,
      ServiceMsg: { format: (key, [title]) => key + ' ' + title }
    })
  return Object.assign(new D(), { fileRequest: 0, pendingBibtexItems: [] })
}
async function setup(t) {
  const data = database(t)
  data.configure()
  await data.D.migrateBibKeys()
  data.db.exec("INSERT INTO collections(id,name) VALUES(1,'Papers'),(2,'Archives')")
  return data
}

test('type catalog supports Chinese, English, exact category codes, aliases, degrees and legacy unknowns', () => {
  for (const [term, kind] of [['[J]', 'journalArticle'], ['硕士', 'unclassifiedThesis'],
    ['会议', 'conferencePaper'], ['dataset', 'dataset'], ['专著', 'book'], ['bookSection', 'bookChapter']]) {
    assert.equal(P.find(term)[0].key, kind)
  }
  for (const [term, kind, type] of [['期刊论文', 'journalArticle', 'article'], ['paper-conference', 'conferencePaper', 'inproceedings'],
    ['学位论文', 'unclassifiedThesis', 'thesis'], ['硕士论文', 'mastersthesis', 'mastersthesis'],
    ['博士论文', 'thesis', 'phdthesis'], ['预印本', 'preprint', 'preprint'], ['bookSection', 'bookChapter', 'incollection']]) {
    assert.equal(L.canonicalType(term), kind)
    assert.ok(C.toBibtex(doc(term)).startsWith('@' + type + '{'), term)
  }
  assert.equal(P.label('manuscript42', true), 'manuscript42')
  assert.ok(P.primary('网页').includes('accessDate'))
  assert.ok(P.primary('图书').includes('edition'))
  assert.equal(P.fieldLabel('硕士论文', 'publisher', true), '授予单位')
  assert.equal(P.fieldLabel('patent', 'publication', true), '专利号')
  for (const [type, genre, expected] of [['thesis', '', 'unclassifiedThesis'], ['dissertation', 'Master', 'mastersthesis'],
    ['thesis', 'Ph.D.', 'thesis'], ['book-chapter', '', 'bookChapter'], ['posted-content', '', 'preprint'],
    ['proceedings-article', '', 'conferencePaper'], ['dataset', '', 'dataset']]) {
    assert.equal(DOI.workType(type, genre), expected)
  }
})

for (const [name, parse] of Object.entries({ ...readers, BibTeX: item => parser.parse(C.toBibtex(item)) })) {
  test(name + ' preserves type, location, edition and access date through export and import', () => {
    for (const kind of ['book', 'bookChapter', 'webpage', 'standard', 'patent', 'dataset', 'software', 'preprint']) {
      const item = Object.assign(doc(kind), { place: 'Paris & Beijing', edition: '3', accessDate: '2026-02-14' })
      const after = parse(item)
      for (const key of ['itemType', 'place', 'edition', 'accessDate']) assert.equal(after[key], item[key], kind + '.' + key)
    }
  })
}

test('manual DOI preview is selection-only and rejects stale, partially conflicting and superseded results', () => {
  const row = doc('book')
  const draft = new (drafts({}))(row)
  draft.manual = true
  const before = draft.values
  const remote = Object.assign(doc('conferencePaper'), { title: 'Replacement', publisher: 'Only selected',
    place: 'Paris', edition: '4', accessDate: '2025-04-15' })
  draft.set('publisher', 'Typed while waiting')
  const changes = draft.mergeDoi(remote, before)
  assert.equal(draft.values.title, row.title)
  assert.ok(!changes.some(c => c.key === 'publisher'))
  assert.equal(draft.applyDoi(row.doi, changes, ['edition', 'place']), true)
  assert.equal(draft.values.place, 'Paris')
  assert.equal(draft.values.itemType, 'book')
  assert.equal(draft.values.publisher, 'Typed while waiting')
  draft.set('title', 'New local title')
  assert.equal(draft.applyDoi(row.doi, changes, ['title', 'itemType']), false)
  assert.equal(draft.values.itemType, 'book')
  draft.set('doi', '10.1234/different')
  assert.equal(draft.applyDoi(row.doi, changes, ['accessDate']), false)
  assert.equal(draft.values.accessDate, '')
  assert.deepEqual(draft.mergeDoi(remote, before), [])
})

test('repeat migration, metadata save, UI reload and export snapshot keep type-specific fields and detect concurrent edits', async t => {
  const { D, db, configure } = database(t)
  db.exec("INSERT INTO local_articles(title,year,doi) VALUES('Original',2000,'10.1/abc')")
  configure()
  await D.migrateBibKeys()
  await D.migrateBibKeys()
  const base = await D.queryLiteratureItemById(1)
  assert.equal(base.edition, '')
  const edited = Object.assign(base.clone(), { itemType: 'book', place: '北京', edition: '第 2 版', accessDate: '2025-04-13' })
  const saved = await D.saveArticleMetadata(base, edited)
  const snapshot = (await D.citationSnapshot([base], -1))[0]
  for (const key of ['place', 'edition', 'accessDate', 'itemType']) {
    assert.equal(saved[key], edited[key])
    assert.equal(snapshot[key], edited[key])
    assert.equal((await D.queryActiveLiteratureItemById(1))[key], edited[key])
  }
  await assert.rejects(D.saveArticleMetadata(base, Object.assign(base.clone(), { place: 'Paris' })), /metadata_conflict/)
})

test('a single correction preserves valid neighbours, macros, full records and prior decisions', async () => {
  const input = '@string{n="Main"}' + '\r\n@book{a,title=n}\r\n@book{b,author={Alice},year=oops,note={' +
    'x'.repeat(1600) + '}}\r\n@book{c,title={Last}}'
  const d = dialog({ findLiteratureItemIdByIdentity: async () => 0 })
  await d.startBibtexImport(input)
  const row = d.batchRecords[1]
  d.batchRecords[0].decision = 'skip'
  assert.equal(row.source.length, 1200)
  const original = parser.recordSource(input, row)
  assert.ok(original.length > 1600)
  assert.equal(parser.correctRecord(input, row, '@book{e,title={a}}\n@book{f,title={b}}'), '')
  assert.equal(parser.correctRecord(input, row, original.replace('oops', '2020')), '')
  const corrected = parser.correctRecord(input, row, original.replace('oops', '2020,title={Fixed}'))
  await d.startBibtexImport(corrected, row.ordinal)
  assert.deepEqual(d.batchRecords.map(r => r.article.title), ['Main', 'Fixed', 'Last'])
  assert.deepEqual(d.pendingBibtexItems.map(r => r.title), ['Fixed', 'Last'])
})

test('library matches: keep both, link only, explicit skip overrides bulk, stale target and DOI duplicate are guarded', async t => {
  const { D, db, item } = await setup(t)
  const incoming = item({ title: 'Sample', author: 'Smith', year: 2023, publication: 'Journal B' })
  const local = Object.assign(incoming.clone(), { publication: 'Journal A', dateAdded: 3, dateModified: 4 })
  await D.insertLocalArticle(local)
  const d = dialog(D)
  await d.startBibtexImport('@article{new,title={Sample},author={Smith},year=2023,journal={Journal B}}')
  const row = d.batchRecords[0]
  assert.equal(row.existing, 1)
  assert.equal(row.matched.publication, 'Journal A')
  row.decision = 'skip'
  assert.deepEqual(d.queuedBibtex(d.batchRecords, true), [])
  row.decision = 'link'
  d.pendingBibtexItems = d.queuedBibtex(d.batchRecords, false)
  const links = { links: [], collectionId: 1 }
  await d.confirmPendingBibtex(links)
  assert.equal(links.linkedExisting, 1)
  assert.equal((await D.queryActiveLiteratureItemById(1)).publication, 'Journal A')
  await assert.rejects(D.saveBibtexItem(incoming, 2, 1, false, row.matched), /bibtex-match-changed/)
  const current = await D.queryActiveLiteratureItemById(1)
  await assert.rejects(D.saveBibtexItem(Object.assign(incoming.clone(), { doi: '10.1/test' }), 2, 1, true, current), /bibtex-match-changed/)
  const kept = await D.saveBibtexItem(incoming, 2, 1, true, current)
  assert.equal(kept.created, true)
  assert.equal((await D.queryActiveLiteratureItemById(kept.id)).publication, 'Journal B')
  assert.equal(db.prepare('SELECT count(*) AS n FROM local_articles').get().n, 2)
})

test('multiple conference siblings remain separate on approval, exact DOI duplicates never create a second owner', async t => {
  const { D, db } = await setup(t)
  const d = dialog(D)
  await d.startBibtexImport(['A','B','C'].map((s, i) =>
    '@inproceedings{x' + i + ', title={Same}, year=2025, eventtitle={' + s + '}}').join('\n') +
    '\n@article{doi1,title={One},doi={10.1/foo}}\n@article{doi2,title={Two},doi={10.1/FOO}}')
  assert.deepEqual(d.batchRecords.map(r => r.duplicateOf), [0, 1, 1, 0, 4])
  for (const row of d.batchRecords.filter(r => r.duplicateOf)) row.decision = 'keep'
  d.pendingBibtexItems = d.queuedBibtex(d.batchRecords, false)
  assert.equal(d.pendingBibtexItems.length, 4)
  const data = { links: [], collectionId: 1 }
  await d.confirmPendingBibtex(data)
  assert.equal(data.created, 4)
  assert.deepEqual(db.prepare("SELECT conference FROM local_articles WHERE title='Same' ORDER BY id").all().map(r => r.conference), ['A','B','C'])
})

test('phone, tablet, desktop and unfolded layouts share the same per-item choices, difference count and summary', () => {
  const V = logic('BibtexBatchReview', '  aboutToAppear()', '  @Builder', { PublicationTypes: P, Edge: { Top: 0 } })
  const records = parser.inspect('@book{x,title={A}}\n@article{y,title={B}}\n@book{z,year=oops}')
  records[1].matched = Object.assign(records[1].article.clone(), { id: 1, pages: '12' })
  records[1].existing = 1
  const v = Object.assign(new V(), { records, overrides: [], zh: true, linkExisting: false })
  v.aboutToAppear()
  assert.equal(v.differences(records[1]), 1)
  Object.assign(v, { widthVp: 320, fold: { expanded: false }, pageSize: 32, scroller: { scrollEdge() {} } })
  v.openReview(v.nextReview())
  assert.deepEqual(v.visible().map(r => r.ordinal), [2])
  assert.deepEqual(v.options(records[1]), ['keep','link','skip'])
  assert.deepEqual([v.queued(), v.links(), v.skipped()], [1,0,2])
  v.overrides[2] = 'link'
  assert.equal(v.nextReview(), -1)
  for (const [widthVp, expanded, wide] of [[320,false,false],[720,false,true],[850,false,true],[584,true,true]]) {
    Object.assign(v, { widthVp, fold: { expanded } })
    assert.equal(v.wide(), wide)
    assert.deepEqual([v.queued(), v.links(), v.skipped()], [2,1,1])
  }
})

test('skipping the first file candidate still permits two explicitly retained siblings', async t => {
  const { D, db } = await setup(t)
  const d = dialog(D)
  await d.startBibtexImport(['A','B','C'].map(s =>
    '@book{' + s + ',title={Same},edition={' + s + '}}').join('\n'))
  for (const row of d.batchRecords) row.decision = row.ordinal === 1 ? 'skip' : 'keep'
  d.pendingBibtexItems = d.queuedBibtex(d.batchRecords, false)
  await d.confirmPendingBibtex({ links: [], collectionId: 1 })
  assert.deepEqual(db.prepare('SELECT edition FROM local_articles ORDER BY id').all().map(r => r.edition), ['B','C'])
})

test('failed structure sync rolls back only this upload in reverse order, resets progress and preserves the reviewed queue', async () => {
  const undone = [], published = [], active = new Set()
  const db = {
    findLiteratureItemIdByIdentity: async () => 0,
    saveBibtexItem: async row => {
      const id = row.title === 'A' ? 1 : 2
      assert.ok(!active.has(id))
      active.add(id)
      return { id, created: true, linked: true }
    },
    rollbackBibtexInsert: async row => { active.delete(row.id); undone.push(row.id); return true },
    finishImportLink() {}, finishBibtexInsert() {}
  }
  const sync = { syncLibraryStructure: async () => false }
  const globals = { DBHelper: db, StorageService: sync, $r: key => key, SmartImportResult: class {},
    hilog, DOMAIN: 1, TAG: 'test', AppStorage: { get() {} }, PreferencesUtil: { rememberImportCollection() {} } }
  const R = logic('SmartImportDialog', '  private async rollbackConfirmationChanges(', '  private async loadCollections(', globals)
  const W = logic('SmartImportDialog', '  private async publishConfirmation(', '  private getDoneStatusText(', globals)
  const d = Object.assign(dialog(db), {
    rollbackConfirmationChanges: R.prototype.rollbackConfirmationChanges,
    publishConfirmation: W.prototype.publishConfirmation, onImported: id => published.push(id)
  })
  await d.startBibtexImport('@book{a,title={A}}\n@book{b,title={B}}')
  await d.publishConfirmation({ links: [], collectionId: 1 })
  assert.deepEqual(undone, [2,1])
  assert.equal(active.size, 0)
  assert.equal(d.batchProgress, 0)
  assert.equal(d.pendingBibtexItems.length, 2)
  assert.deepEqual(published, [])
  sync.syncLibraryStructure = async () => true
  await d.publishConfirmation({ links: [], collectionId: 1 })
  assert.equal(active.size, 2)
  assert.deepEqual(published, [1])
  assert.equal(d.batchComplete, true)
  assert.equal(d.batchAdded, 2)
  assert.equal(d.pendingBibtexItems.length, 0)
})
