'use strict'
// Node 22.13+. Real ArkTS formatters and export handlers, memory-only platform adapters.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')

const root = join(__dirname, '../../entry/src/main')
const source = name => readFileSync(join(root, 'ets', name + '.ets'), 'utf8')
function load(code, env, name) {
  const body = code.replace(/^import .*$/gm, '').replace(/^export \{.*$/gm, '')
    .replace(/^export /gm, '').replace(/^@Observed$/gm, '')
  return Function(...Object.keys(env), stripTypeScriptTypes(body) + '\nreturn ' + name)(...Object.values(env))
}

const noop = () => {}
const failures = []
const hilog = { info: noop, warn: noop, error: (_, tag, error) => failures.push(tag + ' ' + error) }
const LiteratureItem = load(source('model/LiteratureItem'), { ReadStatus: { Unread: 0 } }, 'LiteratureItem')
const AuthorName = load(source('utils/AuthorName'), {}, 'AuthorName')
const JournalAbbrevService = load(source('services/JournalAbbrevService'), {
  hilog,
  AppStorage: { get: () => ({ resourceManager: {
    getRawFileContentSync: file => readFileSync(join(root, 'resources/rawfile', file))
  } }) },
  util: { TextDecoder: { create: () => ({ decodeToString: data => data.toString('utf8') }) } }
}, 'JournalAbbrevService')
JournalAbbrevService.init()
const CitationService = load(source('services/CitationService'),
  { LiteratureItem, AuthorName, JournalAbbrevService }, 'CitationService')
const CitationTestRunner = load(source('../../test/CitationTestRunner'),
  { LiteratureItem, CitationService, hilog }, 'CitationTestRunner')

// Keep the dialog's real fields, preview, clipboard and streaming export methods.
const dialog = source('components/CitationExportDialog')
const build = dialog.indexOf('  build() {')
const methods = dialog.indexOf('\n  private ', build)
assert.ok(build > 0 && methods > build)
const dialogCode = (dialog.slice(0, build) + dialog.slice(methods))
  .replace('@Component', '').replace('export struct ', 'class ')
  .replace(/@(StorageLink\([^)]+\)|Prop|State)\s+/g, '')
function fixture(format, articles, onYield = noop) {
  const output = { file: '', clipboard: '', closed: false, yields: [] }
  const context = {}
  const Dialog = load(dialogCode, {
    LiteratureItem, CitationService, hilog, $r: name => ({ id: name }),
    AppStorage: { get: () => context },
    I18nUtil: { format: (_, id, ...args) => [id, ...args].join(' ') },
    pasteboard: {
      createData: (_, data) => data,
      getSystemPasteboard: () => ({ setData: async data => { output.clipboard = data } })
    },
    picker: {
      DocumentSaveOptions: class {},
      DocumentViewPicker: class {
        async save(options) {
          output.name = options.newFileNames[0]
          return ['memory://citations']
        }
      }
    },
    fs: {
      OpenMode: { READ_WRITE: 1, TRUNC: 2 },
      openSync: () => ({ fd: 1 }),
      writeSync: (_, text) => { output.file += text; return Buffer.byteLength(text) },
      closeSync: () => { output.closed = true }
    },
    setTimeout: resume => {
      output.yields.push(output.file)
      onYield(view)
      queueMicrotask(resume)
    }
  }, 'CitationExportDialog')
  const view = Object.assign(new Dialog(), {
    articles, selectedIndex: format, getUIContext: () => ({ getHostContext: () => context })
  })
  return { view, output }
}

const samples = () => CitationTestRunner.createSamples()
const batch = () => {
  const base = samples()[0]
  return Array.from({ length: 101 }, (_, index) => Object.assign(base.clone(), {
    id: index + 1, title: 'Study "' + (index + 1) + '" 文献'
  }))
}

test('bookSection and bookChapter agree across all 22 formats and previews', () => {
  const chapter = samples().find(item => item.itemType === 'bookChapter')
  const section = Object.assign(chapter.clone(), { itemType: 'bookSection' })
  const { view } = fixture(0, [section])
  assert.equal(view.formats.length, 22)
  for (let i = 0; i < 22; i++) {
    view.selectedIndex = i
    const expected = CitationService.formatArticles([chapter], i)
    assert.ok(expected.length > 0, view.formats[i])
    assert.equal(view.getFullOutput(), expected, view.formats[i])
    view.updatePreview()
    assert.equal(view.previewText, view.formatSingle(chapter), 'preview ' + view.formats[i])
  }
  assert.equal(JSON.parse(CitationService.toCslJson(section)).type, 'chapter')
  assert.equal(section.itemType, 'bookSection')
})

test('101 CSL records keep their format and order across a selection change at item 100', async () => {
  const items = batch()
  const { view, output } = fixture(11, items.slice(), active => {
    active.selectedIndex = 1
    active.useAbbrev = true
    active.articles.pop()
    active.articles = []
  })
  view.copyToClipboard()
  await view.saveToFile()
  assert.equal(output.name, 'citations.json')
  assert.ok(output.closed && !view.isSaving)
  assert.equal(output.yields.length, 1)
  assert.equal(JSON.parse(output.yields[0] + ']').length, 100)
  const records = JSON.parse(output.file)
  assert.deepEqual(records.map(r => r.title), items.map(item => item.title))
  assert.deepEqual(records, JSON.parse(output.clipboard))
})

test('switching journal abbreviation at item 100 does not change the last CSL record', async () => {
  const items = batch()
  assert.notEqual(JournalAbbrevService.resolve(items[0].publication), items[0].publication)
  const { view, output } = fixture(11, items, active => { active.useAbbrev = true })
  await view.saveToFile()
  assert.equal(output.yields.length, 1)
  const records = JSON.parse(output.file)
  assert.equal(records.length, 101)
  assert.equal(records[100]['container-title'], items[100].publication)
})

for (const format of [6, 16, 17, 18, 19, 20]) {
  test('copy and saved file use the same 101 reference numbers for format ' + format, async () => {
    const { view, output } = fixture(format, batch(), active => { active.selectedIndex = 11 })
    view.copyToClipboard()
    await view.saveToFile()
    assert.ok(output.closed && !view.isSaving)
    assert.equal(output.yields.length, 1)
    const copied = output.clipboard.split('\n\n')
    const saved = output.file.split('\n\n')
    assert.equal(copied.length, 101)
    assert.equal(saved.length, 101)
    for (let i = 0; i < 101; i++) {
      const prefix = format === 6 || format === 16 ? '[' + (i + 1) + '] ' : (i + 1) + '. '
      assert.ok(copied[i].startsWith(prefix), 'expected ' + prefix + 'in ' + copied[i])
      assert.equal(saved[i], copied[i])
    }
  })
}

test('sample matrix has no comma-period or semicolon-period artifacts', () => {
  const invalid = []
  for (const item of samples()) {
    for (let i = 0; i < 22; i++) {
      const output = CitationService.formatArticles([item], i)
      if (/[,;]\./.test(output)) invalid.push({ item: item.id, format: i, output })
    }
  }
  assert.deepEqual(invalid, [])
})

test('GB/T uses the online patent marker and retains its URL', () => {
  const patent = samples().find(item => item.itemType === 'patent')
  patent.link = 'https://example.org/patent/123'
  for (const output of [CitationService.toGbt7714(patent), CitationService.toGbtAuthorDate(patent)]) {
    assert.ok(output.includes('[P/OL]') && output.includes(patent.link), output)
  }
})

test('AMA report preserves publisher, publication, volume, issue and page range', () => {
  const report = Object.assign(samples().find(item => item.itemType === 'report'), {
    publication: 'Report Series', publisher: 'NIST', volume: '47', issue: '15', pages: '321-338'
  })
  const output = CitationService.toAmaSingle(report)
  for (const field of [report.publisher, report.publication, report.volume, report.issue, '321', '338']) {
    assert.ok(output.includes(field), output)
  }
})

test('GB/T author-date marks online journals and preserves URLs with and without DOI', () => {
  const items = samples().filter(item => item.itemType === 'journalArticle' && item.link)
  assert.ok(items.some(item => item.doi) && items.some(item => !item.doi))
  for (const item of items) {
    const output = CitationService.toGbtAuthorDate(item)
    assert.ok(output.includes('[J/OL]') && output.includes(item.link), output)
  }
})

test('CitationTestRunner reports zero failed assertions', () => {
  failures.length = 0
  assert.equal(CitationTestRunner.runAll(), 0, failures.join('\n'))
})

test('missing book years and punctuated journal abbreviations never add an empty field', () => {
  for (const itemType of ['book','bookSection','bookChapter']) {
    const book=Object.assign(new LiteratureItem(),{itemType,title:'Chapter',publisher:'MIT Press'})
    assert.match(CitationService.formatSingle(book,18,0),/\(MIT Press\)\.$/)
    book.publisher=''
    assert.doesNotMatch(CitationService.formatSingle(book,18,0),/,$|,\.|\(\)/)
  }
  const journal=Object.assign(new LiteratureItem(),{title:'Test',publication:'Phys. Rev.',year:2023,doi:'10.1000/test'})
  assert.equal(CitationService.formatSingle(journal,21,0),'2023. Test[J]. Phys. Rev. DOI:10.1000/test.')
  for (const format of [1,3,5,8,16,19,21]) {
    assert.doesNotMatch(CitationService.formatSingle(journal,format,0),/\.\./)
  }
})

test('formatted references do not emit duplicate stops or dangling delimiters for sparse metadata', () => {
  for (const itemType of ['bookSection','book','journalArticle','report','conferencePaper','thesis','patent']) {
    for (const publisher of ['MIT Press','']) for (const publication of ['Phys. Rev.','']) for (const year of [0,2023]) {
      const item=Object.assign(new LiteratureItem(),{itemType,title:'Study',publication,publisher,year})
      for (const format of [1,2,3,4,5,6,7,8,16,17,18,19,20,21]) {
        const text=CitationService.formatSingle(item,format,0)
        assert.doesNotMatch(text,/[;,][ )]*\.|\.\.|, \)|\(\)|[,;]$/,itemType+' format '+format+': '+text)
      }
    }
  }
})

test('journal titles and sparse publication fields have no doubled or orphaned separators', () => {
  for (const title of ['Study.', 'Does it work?', 'Study!', 'Study', 'Study. ', 'Study\u3002']) {
    for (const publication of ['', 'Journal.']) for (const volume of ['', '4']) for (const issue of ['', '3']) {
      for (const pages of ['', '10-14']) for (const year of [0, 2020]) {
        const row=Object.assign(new LiteratureItem(),{title,publication,volume,issue,pages,year})
        for (const format of [1,2,3,4,5,6,7,8,16,17,18,19,20,21]) {
          const text=CitationService.formatSingle(row,format,0)
          assert.doesNotMatch(text,/[?.!\u3002]\.|^[,;:]|\s[,;:]|[.?!\u3002],"|[;,]$|\s\.( |$)|  /,format+' '+text)
          if ([3,5,20].includes(format)) {
            if (issue) assert.ok(text.includes(issue),text)
            if (pages) assert.ok(text.includes(pages),text)
          }
        }
      }
    }
  }
})

test('book, chapter and thesis references avoid duplicated punctuation and missing fields',()=>{
  const format=(index,fields)=>CitationService.formatSingle(Object.assign(new LiteratureItem(),fields),index,0)
  assert.equal(format(5,{itemType:'bookSection',title:'Study',publication:'Handbook Vol.',pages:'10-14'}),
    'Study. In: Handbook Vol. p. 10-14.')
  for(const i of [18,20])for(const title of ['Study.','Does it work?','Yes!']){
    assert.equal(format(i,{itemType:'book',title,year:2020}),'1. '+title+' (2020).')
    assert.equal(format(i,{itemType:'book',title,publisher:'MIT Press'}),'1. '+title+' (MIT Press).')
  }
  assert.equal(format(1,{itemType:'thesis',title:'Study'}),'(n.d.). Study [Doctoral dissertation].')
  assert.equal(format(1,{itemType:'thesis',title:'Study',publication:'MIT'}),'(n.d.). Study [Doctoral dissertation, MIT].')
})

test('publisher punctuation is preserved without duplicate sentence stops in prose references',()=>{
  for(const itemType of ['book','bookSection','bookChapter','report','webpage','thesis','conferencePaper']) {
    for(const publisher of ['Press Inc.', 'Press Inc.  ','Example\u3002'])for(const year of [0,2020]) {
      const item=Object.assign(new LiteratureItem(),{itemType,title:'Study',publisher,year,publication:'Handbook Vol.',pages:'10-14'})
      for(const format of [1,2,3,4,5,6,7,8,16,17,18,19,20,21]){
        const text=CitationService.formatSingle(item,format,0)
        assert.doesNotMatch(text,/[.\u3002]\s*\./,itemType+' '+format+' '+text)
        if(itemType==='book'&&[1,2,3,4,6,7].includes(format))assert.ok(text.includes(publisher.trim()),text)
      }
    }
  }
})

test('AMA imprints add separators only for a real year and Chicago notes delimit a quoted chapter once',()=>{
  const work=Object.assign(new LiteratureItem(),{title:'Study',publisher:'Press Inc.  ',publication:'Book'})
  for(const type of ['book','bookChapter','bookSection','thesis']){
    work.itemType=type
    work.year=0
    assert.ok(CitationService.formatSingle(work,19,0).endsWith('Press Inc.'))
    work.year=2020
    assert.ok(CitationService.formatSingle(work,19,0).endsWith('Press Inc.; 2020.'))
  }
  work.itemType='bookSection'
  assert.equal(CitationService.formatSingle(work,20,0),'1. "Study," In Book, (Press Inc., 2020).')
  work.title='Question?'
  assert.equal(CitationService.formatSingle(work,20,0),'1. "Question?" In Book, (Press Inc., 2020).')
  work.title='Only title';work.publication='';work.year=0;work.publisher='  '
  assert.equal(CitationService.formatSingle(work,20,0),'1. "Only title."')
})

test('publisher whitespace has no effect across prose formats and article types',()=>{
  for(const itemType of ['book','bookSection','bookChapter','report','webpage','thesis','conferencePaper']) {
    for(const year of [0,2020])for(const format of [1,2,3,4,5,6,7,8,16,17,18,19,20,21]){
      const item=Object.assign(new LiteratureItem(),{itemType,title:'Study',year,publication:'Book',pages:'10-14'})
      const formatWith=p=>CitationService.formatSingle(Object.assign(item,{publisher:p}),format,0)
      assert.equal(formatWith('   Press Inc.  '),formatWith('Press Inc.'),itemType+' '+format)
      assert.equal(formatWith('   '),formatWith(''),itemType+' '+format)
    }
  }
})
