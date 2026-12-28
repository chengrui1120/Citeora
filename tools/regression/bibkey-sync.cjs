'use strict'
// Real parser, archive writer, JSONL importer and merge decisions. Reuse the
// existing transfer suite's in-memory platform fixture without loading its tests.
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {resolve} = require('node:path')
const {stripTypeScriptTypes} = require('node:module')
const fixtureText = readFileSync(resolve(__dirname, 'transfer.cjs'), 'utf8')
const {fixture,item} = Function('require','__dirname',
  fixtureText.slice(0,fixtureText.indexOf('function libraryFixture(')) +
  '\nreturn {fixture,item}')(require,__dirname)
function load(name, env, result) {
  const body = readFileSync(resolve(__dirname,'../../entry/src/main/ets',name+'.ets'),'utf8')
    .replace(/^import .*$/gm,'').replace(/^export \{.*$/gm,'').replace(/^@Observed|^export /gm,'')
  return Function(...Object.keys(env),stripTypeScriptTypes(body)+'\nreturn '+result)(...Object.values(env))
}
const LiteratureItem = load('model/LiteratureItem',{ReadStatus:{Unread:0}},'LiteratureItem')
const parser = load('services/BibtexParser',{LiteratureItem,hilog:{info(){}}},'BibtexParser')
const doi = '10.1234/water'
const keyOf = r => [r.bibKey,r.bibKeyLocked]

test('BibTeX entry keys survive whitespace, batch parsing and the staged import clone', () => {
  const text = '@comment{ignore}\r\n@article{  Li:2024_A-1+X.2/3 ,\nkey={sort},title={The {H2O} story}, year=2024}\r\n' +
    '@book{Smith24, title = "First edition"}'
  const entries = parser.parseMultiple(text)
  assert.deepEqual(entries.map(row=>keyOf(row.clone())),[['Li:2024_A-1+X.2/3',true],['Smith24',true]])
  assert.equal(entries[0].year,2024)
  assert.equal(entries[1].itemType,'book')
  const single = parser.parse('@inproceedings{CaseSensitive, title={Work}}')
  assert.equal(single.itemType,'conferencePaper')
  assert.deepEqual(keyOf(single),['CaseSensitive',true])
})
test('pasted macros, commented out citations and adjacent entries are handled as in picked files',()=>{
  const input='\uFEFF% @article{Ignored, title={Do not import}}\n@string{abbr = "Journal"}\n' +
    '@article\n{Keep, title={First}}@book{Keep2, title={Second}}'
  assert.equal(parser.looksLikeBibtex(input),true)
  assert.deepEqual(parser.parseMultiple(input).map(keyOf),[['Keep',true],['Keep2',true]])
  const broken=parser.parseMultiple('@article{{{malformed}},title={Valid title}}\n'+'@article{'.repeat(5000))
  assert.equal(broken.length,1)
  assert.equal(broken[0].title,'Valid title')
  assert.deepEqual(keyOf(broken[0]),['',false])
})
test('missing, unsafe or oversized BibTeX keys leave valid metadata for auto generation', () => {
  for(const token of ['', 'abc def','...','bad%key','bad\\key','a'.repeat(129),'中文']){
    const entry = parser.parse('@article{'+token+', title={Still valid}, key={sort}}')
    assert.equal(entry.title,'Still valid')
    assert.deepEqual(keyOf(entry),['',false])
  }
  assert.deepEqual(keyOf(parser.parse('@book{title={No key}, year={2024}}')),['',false])
})

test('full backup and metadata-only sync carry pinned and automatic keys without changing the item identity', async () => {
  for (const withFiles of [false,true]) {
    const source=fixture()
    source.add({doi,bibKey:'Li:2024',bibKeyLocked:true})
    source.add({doi:'10.1234/ice',bibKey:'Smith2024',bibKeyLocked:false})
    const before=await source.backup(withFiles)
    const records=source.state.output.trim().split('\n').map(line=>JSON.parse(line)).filter(r=>r.recordType==='item')
    assert.deepEqual(records.map(r=>keyOf(r.item.item)),[['Smith2024',false],['Li:2024',true]])
    const target=fixture()
    target.state.output=source.state.output
    const result=await target.replay(!withFiles)
    assert.equal(result.success,true,result.message)
    assert.deepEqual([...target.rows.values()].map(keyOf),[['Smith2024',false],['Li:2024',true]])
    const identity=source.transfer.publicItemIdentity(source.rows.get(1))
    source.rows.get(1).bibKey='Changed'
    assert.equal(source.transfer.publicItemIdentity(source.rows.get(1)),identity)
    if(!withFiles)assert.notEqual((await source.backup()).contentSha,before.contentSha)
  }
})

// Isolate the merge policy from the writer's independent uniqueness tests.
// The fixture exposes metadata after the conflict decision, before SQL.
function receiver(local) {
  const f=fixture()
  f.add({doi,bibKey:'Pinned',bibKeyLocked:true,dateModified:20,...local})
  f.db.updateLiteratureItemPreservingModified=async (before,incoming)=>{
    const row=incoming.clone()
    row.id=before.id
    f.rows.set(before.id,row)
    return row.clone()
  }
  return f
}
test('remote key edits and explicit unlocks follow item revisions, stale replay keeps the newer local value', async () => {
  const f=receiver()
  const send=async (dateModified,bibKey,bibKeyLocked)=>{
    const result=await f.restore([item(f.make({doi,bibKey,bibKeyLocked,dateModified}))])
    assert.equal(result.success,true,result.message)
  }
  await send(30,'NewKey',true)
  assert.deepEqual(keyOf(f.rows.get(1)),['NewKey',true])
  await send(40,'Auto2024',false)
  assert.deepEqual(keyOf(f.rows.get(1)),['Auto2024',false])
  await send(30,'NewKey',true)
  assert.deepEqual(keyOf(f.rows.get(1)),['Auto2024',false])
  assert.equal(f.rows.size,1)
})
test('legacy and malformed remote keys do not clear a local pinned key when metadata wins', async () => {
  for (const token of [undefined,null,{},'','bad key']) {
    const f=receiver()
    f.state.pending=true
    f.state.strategy='cloud'
    const result=await f.restore([item(f.make({doi,dateModified:30,bibKey:token,bibKeyLocked:false,title:'Updated'}))])
    assert.equal(result.success,true,result.message)
    assert.equal(f.rows.get(1).title,'Updated')
    assert.deepEqual(keyOf(f.rows.get(1)),['Pinned',true])
  }
})
test('an equal-clock pinned key wins over an automatic key without a conflict copy on replay', async () => {
  const f=receiver({bibKey:'Auto2024',bibKeyLocked:false})
  const incoming=item(f.make({doi,dateModified:20,bibKey:'ZhouRef',bibKeyLocked:true}))
  for(let i=0;i<2;i++){
    const result=await f.restore([incoming])
    assert.equal(result.success,true,result.message)
    assert.deepEqual(keyOf(f.rows.get(1)),['ZhouRef',true])
    assert.equal(f.rows.size,1)
  }
})
test('archive rollback tracks the reserved key rather than the colliding requested one', async () => {
  const f=fixture()
  const save=f.db.insertLocalArticle
  f.db.insertLocalArticle=row=>{row.bibKey+='a';return save(row)}
  f.state.sync=false
  const result=await f.restore([item(f.make({doi,bibKey:'Smith2024',bibKeyLocked:true}))])
  assert.equal(result.success,false)
  assert.equal(f.rows.size,0)
})

function fileFixture(bytes, size = bytes.length, onRead = () => {}) {
  const text=readFileSync(resolve(__dirname,'../../entry/src/main/ets/components/SmartImportDialog.ets'),'utf8')
  const methods=text.slice(text.indexOf('  private async readBibtexFile('),text.indexOf('  private startImport('))+
    text.slice(text.indexOf('  private async startBibtexImport('),text.indexOf('  private async rollbackConfirmationChanges('))
  let offset=0
  const status={filesClosed:0,dialogClosed:0,opened:0,rows:[]}
  const fs={OpenMode:{READ_ONLY:0},open:async()=>{status.opened++;return {fd:42}},stat:async()=>({size}),
    read:async (fd,buffer)=>{
      onRead(d)
      const chunk=bytes.subarray(offset,offset+3)
      new Uint8Array(buffer).set(chunk)
      offset+=chunk.length
      return chunk.length
    },
    close:async file=>{assert.equal(file.fd,42);status.filesClosed++}}
  const env={fs,picker:{DocumentSelectOptions:class{},DocumentViewPicker:class{
    async select(options){
      assert.equal(options.maxSelectNumber,1)
      assert.deepEqual(options.fileSuffixFilters,['BibTeX (*.bib)|.bib'])
      return status.cancelled ? [] : ['file://one.bib']
    }
  }},util:{TextDecoder:{create:(type,options)=>{
    const decoder=new TextDecoder(type,options)
    return {decodeToString:(v,o)=>decoder.decode(v,o)}
  }}},$r:r=>r,BibtexParser:parser,SmartImportResult:class{},hilog:{info(){},error(){}},DOMAIN:1,TAG:'test',
    DBHelper:{saveBibtexItem:async(article,collection)=>{
      status.rows.push([article.bibKey,article.bibKeyLocked,collection]);return {id:status.rows.length,created:true,linked:true}
    }}}
  const Dialog=Function(...Object.keys(env),stripTypeScriptTypes('class Dialog{'+methods+'}')+'\nreturn Dialog')(...Object.values(env))
  const d=Object.assign(new Dialog(),{pendingBibtexItems:[],fileRequest:0,
    getUIContext:()=>({getHostContext(){}}),controller:{close(){status.dialogClosed++}}})
  return {d,status}
}

test('file import reads short UTF-8 chunks and stages all entries until the destination is confirmed', async () => {
  const {d,status}=fileFixture(Buffer.from('\uFEFF@book{Li2026, title={中文文献}}\n@article{Z-2024, title={Second}}'))
  await d.chooseBibtexFile()
  assert.equal(status.filesClosed,1)
  assert.equal(d.importState,'preview')
  assert.equal(d.previewArticle.title,'中文文献')
  assert.deepEqual(status.rows,[])
  const changes={links:[],collectionId:28}
  await d.confirmPendingBibtex(changes)
  assert.deepEqual(status.rows,[['Li2026',true,28],['Z-2024',true,28]])
  assert.equal(changes.links.length,2)
})
test('file cancellation and navigation invalidate reads without writing or displaying a stale preview',async()=>{
  const a=fileFixture(Buffer.from('data'))
  a.status.cancelled=true
  await a.d.chooseBibtexFile()
  assert.equal(a.status.dialogClosed,1)
  assert.equal(a.status.opened,0)
  const b=fileFixture(Buffer.from('@article{Key,title={Test}}'),0,d=>d.fileRequest++)
  await b.d.chooseBibtexFile()
  assert.equal(b.status.filesClosed,1)
  assert.equal(b.d.pendingBibtexItems.length,0)
  assert.deepEqual(b.status.rows,[])
})
test('oversized, truncated, broken UTF-8 and empty inputs always close the file and stay out of preview',async()=>{
  for (const [bytes,size,label] of [
    [Buffer.alloc(0),4*1024*1024+1,'import_bibtex_too_large'],
    [Buffer.from('@article{Key,title={Test}}'),1000,'import_bibtex_file_failed'],
    [Buffer.from([0xff]),1,'import_bibtex_file_failed'],
    [Buffer.alloc(0),0,'smart_import_no_valid_bibtex']
  ]){
    const {d,status}=fileFixture(bytes,size)
    await d.chooseBibtexFile()
    assert.equal(status.filesClosed,1)
    assert.equal(d.importState,'error')
    assert.equal(d.errorMessage,'app.string.'+label)
    assert.equal(d.pendingBibtexItems.length,0)
    assert.deepEqual(status.rows,[])
  }
})
