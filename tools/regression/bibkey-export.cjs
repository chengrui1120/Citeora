'use strict'
// Run actual formatters, rule generation and dialog actions with in-memory platform adapters.
const {test} = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const {stripTypeScriptTypes} = require('node:module')
const source = name => fs.readFileSync(path.join(__dirname, '../../entry/src/main/ets',name+'.ets'),'utf8')
function load(name, env, result, text=source(name)) {
  const code=text.replace(/^import .*|^export \{.*|^@Observed|^export /gm,'')
  return Function(...Object.keys(env),stripTypeScriptTypes(code)+'\nreturn '+result)(...Object.values(env))
}
const LiteratureItem=load('model/LiteratureItem',{ReadStatus:{Unread:0}},'LiteratureItem')
const AuthorName=load('utils/AuthorName',{},'AuthorName')
const JournalAbbrevService={resolve: s=>s==='Journal of Chemical Physics'?'J. Chem. Phys.':s}
const CitationService=load('services/CitationService',{AuthorName,LiteratureItem,JournalAbbrevService},'CitationService')
const make=fields=>Object.assign(new LiteratureItem(),{id:35,title:'The Dynamics of Water',year:2024,
  author:'John Smith and Alice Jones and Thomas Brown',publication:'Journal of Chemical Physics',volume:'160',
  pages:'123–135'},fields)
function fixture() {
  const state={raw:'',format:0,clipboard:'',file:'',closed:false}
  const PreferencesUtil={getBibKeyRule:()=>state.raw,setBibKeyRule:async v=>{state.raw=v},
    getCitationFormat:()=>state.format,setCitationFormat:v=>{state.format=v}}
  const i18n={Transliterator:{getInstance(id){
    assert.equal(id,'Han-Latin')
    return {transform:text=>({三:'sān',伟:'wěi',明:'míng',赵:'zhào'}[text]||text)}
  }}}
  const {BibKeyService:B,BibKeyRule:R}=load('services/BibKeyService',
    {AuthorName,LiteratureItem,PreferencesUtil,CitationService,JournalAbbrevService,i18n},'{BibKeyService,BibKeyRule}')
  const DBHelper={}
  const env={LiteratureItem,DBHelper,BibKeyService:B,CitationService,PreferencesUtil,
    I18nUtil:{getString:(_,id)=>id,format:(_,id)=>id},$r:id=>({id}),hilog:{info(){},error(){},warn(){}},
    AppStorage:{get:()=>({})},pasteboard:{createData:(_,text)=>text,getSystemPasteboard:()=>({
      setData:async text=>{state.clipboard=text}})},
    picker:{DocumentSaveOptions:class{},DocumentViewPicker:class{
      constructor(ctx){state.usedHost=ctx?.windowActive===true}
      async save(o){state.name=o.newFileNames[0];return state.cancel?[]:['test']}
    }},
    fs:{OpenMode:{},openSync:()=>({fd:1}),writeSync:(_,s)=>{state.file+=s},closeSync:()=>{state.closed=true}}}
  function component(name,start,end){
    const src=source('components/'+name)
    const code=(src.slice(0,src.indexOf(start))+(end?src.slice(src.indexOf(end)): '\n}'))
      .replace('@Component','').replace('export struct ','class ')
      .replace(/@(StorageLink\([^)]+\)|Watch\([^)]+\)|Prop|State)\s+/g,'')
    const Cls=load('',env,name,code)
    return Object.assign(new Cls(),{getUIContext:()=>({getHostContext:()=>({windowActive:true}),getPromptAction:()=>({showToast(){}})})})
  }
  const dialog=component('CitationExportDialog','  build() {','  private unitLabel()')
  const field=component('BibKeyField','  @Builder')
  return {B,R,state,dialog,field,DBHelper}
}

test('all variables, English stopwords, accents and casing yield deterministic BibKeys',async()=>{
  const {B,R}=fixture()
  const r=new R()
  assert.equal(B.generate(make(),r),'Smith2024')
  r.template='{author}_{author2}_{author3}_{initials}_{year}_{yy}_{title}_{title2}_{journal}_{volume}_{page}_{id}'
  assert.equal(B.generate(make(),r),'Smith_Jones_Brown_SJB_2024_24_Dynamics_DynamicsWater_JCP_160_123_35')
  r.template='ref-{author}:{year}'
  for(const [mode,want] of ['ref-Garcia:2024','ref-garcia:2024','REF-GARCIA:2024','Ref-Garcia:2024'].entries()){
    r.casing=mode
    assert.equal(B.generate(make({author:'García, José'}),r),want)
  }
  assert.equal(B.generate(make({author:'',year:0}),new R()),'cite35')
  assert.equal(B.generate(make({author:'John Smith',year:0}),new R()),'Smith')
  assert.equal(B.generate(make({author:'A'.repeat(200)}),new R()).length,128)
})

test('Chinese surnames, compound names, full pinyin and disabled conversion',()=>{
  const {B,R}=fixture(),r=new R()
  for(const [author,key] of [['张三','Zhang'],['王伟','Wang'],['欧阳明','Ouyang'],['赵伟','Zhao'],['单明','Shan']]){
    assert.equal(B.generate(make({author}),r),key+'2024')
  }
  r.fullName=true
  assert.equal(B.generate(make({author:'欧阳明'}),r),'OuyangMing2024')
  r.pinyin=false
  assert.equal(B.generate(make({author:'张三'}),r),'cite35')
})

test('reject malformed rules and preserve persisted rules against cancelled edits and invalid preferences',async()=>{
  const {B,R,state}=fixture(),r=new R()
  for(const input of ['','author','{bad}','{{id}}','{id} ','{year}#','{author}{','{title},','{year}\n','{id}'.repeat(40)]){
    assert.equal(B.validTemplate(input),false,input)
  }
  r.template='{author}_{year}'
  await B.save(r)
  const changed=B.read()
  changed.template='{yy}'
  assert.equal(B.assign(make(),false),'Smith_2024')
  assert.equal(B.assign(make(),true),'smith2024the')
  await assert.rejects(B.save({...r,template:'{oops}'}))
  assert.equal(B.read().template,r.template)
  for(const bad of ['null','{','[]',JSON.stringify({...r,casing:-1})]){
    state.raw=bad
    assert.equal(B.read().template,'{author}{year}')
  }
})

test('suffixes support spreadsheet letters, numerical separators and title words',async()=>{
  const {B,R}=fixture(),r=new R()
  for(const [i,s] of [[0,''],[1,'a'],[26,'z'],[27,'aa'],[703,'aaa']])assert.equal(B.suffix('Foo',i),'Foo'+s)
  for(const [mode,s] of [[1,'_2'],[2,'-2'],[3,'a']]){
    r.suffix=mode
    await B.save(r)
    assert.equal(B.suffix('Foo',1),'Foo'+s)
    assert.equal(B.suffix('x'.repeat(128),1).length,128)
  }
  assert.equal(B.alternative('Smith2024',make()),'Smith2024Dynamics')
  assert.equal(B.alternative('Smith2024Dynamics',make()),'Smith2024Dynamics')
})

test('editing an individual key affects only BibTeX among all 22 formats',()=>{
  const a=make(),b=make({bibKey:'my:custom_42',bibKeyLocked:true})
  assert.match(CitationService.toBibtex(b),/^@article\{my:custom_42,/)
  for(let i=1;i<22;i++)assert.equal(CitationService.formatArticles([b],i),CitationService.formatArticles([a],i))
  assert.equal(CitationService.toBibtex(make({bibKey:'invalid,{}'})),CitationService.toBibtex(a))
})

test('refresh, paging, explicit edits, copy and streaming export agree for the whole batch',async()=>{
  const {dialog:v,DBHelper:d,state}=fixture()
  v.articles=[make({id:1}),make({id:2,title:'Other'})]
  d.queryBibKeys=async()=>new Map([[1,'Smith2024'],[2,'Smith2024a']])
  await v.refreshKeys()
  assert.equal(v.keyFailure,false)
  assert.match(v.previewText,/^@article\{Smith2024,/)
  v.showArticle(1)
  assert.match(v.previewText,/^@article\{Smith2024a,/)
  v.showArticle(2)
  assert.equal(v.previewIndex,1)
  v.replaceItem(make({id:2,bibKey:'MyKey',bibKeyLocked:true}))
  assert.match(v.previewText,/^@article\{MyKey,/)
  assert.equal(v.previewText.split('\n').map(l=>v.linePrefix(l)+v.lineValue(l)).join('\n'),v.previewText)
  v.copyToClipboard()
  await v.saveToFile()
  assert.equal(state.file,state.clipboard)
  assert.equal(state.name,'citations.bib')
  assert.equal(state.closed,true)
  assert.deepEqual(state.file.match(/@article\{\w+,/g),['@article{Smith2024,','@article{MyKey,'])
  v.selectFormat(6)
  assert.equal(state.format,6)
  assert.match(v.previewText,/^\[2\]/)
  v.selectFormat(45)
  assert.equal(v.selectedIndex,6)
})

test('read failures, missing or duplicate live keys block BibTeX output but allow other formats',async()=>{
  const {dialog:v,DBHelper:d,state}=fixture()
  v.articles=[make({id:1}),make({id:2})]
  for(const query of [async()=>new Map(),async()=>new Map([[1,'X'],[2,'x']]),async()=>{throw Error('read')}]){
    d.queryBibKeys=query
    await v.refreshKeys()
    assert.equal(v.keyFailure,true)
    v.copyToClipboard()
    await v.saveToFile()
    assert.equal(state.file+state.clipboard,'')
  }
  v.selectFormat(1)
  v.copyToClipboard()
  assert.ok(state.clipboard.length>0)
})

test('key editor handles duplicates, prevents double commits, locks, copies and unlocks',async()=>{
  const {field:f,DBHelper:d,state}=fixture()
  f.item=make({bibKey:'Initial'})
  f.onSaved=item=>{f.item=item}
  let writes=0
  d.saveBibKey=async(id,value,expected)=>{
    assert.equal(expected,f.item.bibKey)
    writes++
    if(value==='Smith')throw Error('duplicate:Smitha')
    return make({id,bibKey:value||'Smith2024',bibKeyLocked:!!value})
  }
  f.startEdit()
  f.draft='bad word'
  await f.commit(false)
  assert.equal(writes,0)
  f.draft='Smith'
  await f.commit(false)
  assert.equal(f.suggestion,'Smitha')
  f.draft=f.suggestion
  await Promise.all([f.commit(false),f.commit(false)])
  assert.equal(writes,2)
  assert.equal(f.item.bibKeyLocked,true)
  await f.copyKey(false)
  assert.equal(state.clipboard,'Smitha')
  await f.copyKey(true)
  assert.equal(state.clipboard,'\\cite{Smitha}')
  f.startEdit()
  await f.commit(true)
  assert.equal(f.item.bibKeyLocked,false)
  assert.equal(f.item.bibKey,'Smith2024')
})

test('regeneration refreshes the open detail without overwriting a newer selection and warns on folder failure',async()=>{
  const page=source('pages/Index')
  const start=page.indexOf('  private async onBibKeyVersionChanged(')
  const end=page.indexOf('  private onPendingSmartImport(',start)
  assert.ok(start>0 && end>start)
  const db={},warnings=[]
  let projections=0
  const Page=load('',{DBHelper:db,AppStorage:{get:()=>({})},
    StorageService:{syncLibraryStructure:async()=>++projections===1},$r:id=>id},'Page',
    'class Page {\n'+page.slice(start,end)+'\n}')
  const selected=Object.assign(new Page(),{selectedLocalArticleId:35,selectionToken:9,bibKeyVersion:1,
    selectedLocalArticle:make({bibKey:'previous'}),showToast:id=>warnings.push(id)})
  db.queryActiveLiteratureItemById=async id=>make({id,bibKey:'current'})
  await selected.onBibKeyVersionChanged()
  assert.equal(selected.selectedLocalArticle.bibKey,'current')
  const pending=selected.onBibKeyVersionChanged()
  selected.selectionToken++
  selected.selectedLocalArticleId=42
  selected.selectedLocalArticle=make({id:42,bibKey:'other'})
  await pending
  assert.equal(selected.selectedLocalArticle.bibKey,'other')
  assert.equal(projections,2)
  assert.equal(warnings.length,1)
})

test('file picker cancellation releases the export guard and receives the active window context',async()=>{
  const {dialog:v,state}=fixture()
  v.articles=[make({bibKey:'MyKey'})]
  state.cancel=true
  await v.saveToFile()
  assert.equal(state.usedHost,true)
  assert.equal(v.citationGuard,false)
  assert.equal(v.isSaving,false)
  assert.equal(state.file,'')
  assert.equal(state.closed,false)
})
