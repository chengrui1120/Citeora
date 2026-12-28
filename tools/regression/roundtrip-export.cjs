'use strict'
// Execute production parsers, export handlers, real SQLite queries, and adaptive dialog decisions.
const {test}=require('node:test')
const assert=require('node:assert/strict')
const fs=require('fs'),path=require('path'),dir=__dirname
const read=f=>fs.readFileSync(path.join(dir,f+'.cjs'),'utf8').replaceAll('\r','')
const {source,load,C,L,hilog,parser,use}=Function('require','__dirname', read('review-publication').split("test('BibTeX respects")[0]+';return {source,load,C,L,hilog,parser,use}')(require,dir)
const E=load(source('services/EndnoteXmlParser'),{LiteratureItem:L,hilog,Tag:class{},Attachment:class{},Note:class{}},'EndnoteXmlParser')
const doc=type=>Object.assign(new L(),{itemType:type,title:'Test & Sample 2',author:'Ada Lovelace; Li Ming',year:2025,publication:'Journal of Testing',conference:'Conf. 2024',volume:'7',issue:'8',pages:'4-15',publisher:'Foo University',doi:'10.1234/test',keywords:'A1; B2',link:'https://example.org/sample',summary:'Testing',bibKey:'Key25',bibKeyLocked:true})
const R=load(source('services/RisParser'),{LiteratureItem:L,hilog},'RisParser'),J=load(source('services/CslJsonParser'),{LiteratureItem:L,hilog},'CslJsonParser')

const {fixture}=use('citations',"test('bookSection",'{fixture}')
const database=use('bibkey-db',"test('old database",'fixture')
const drafts=db=>load(source('model/MetadataDraft'),{DBHelper:db,LiteratureItem:L},'MetadataDraft')
const {component,resize}=use('review-devices','for(const [device', '{component,resize}')
const record=(id,key)=>Object.assign(doc('journalArticle'),{id,bibKey:key,dateAdded:100+id})
const noChange=()=>{}
const readers={
  XML: x=>new E().parse(C.toEndnoteXml(x),'').items[0].item,
  RIS: x=>R.toLiteratureItem(R.parseSingle(C.toRis(x))),
  CSL: x=>J.parseSingle(C.toCslJson(x))
}

test('BibTeX recognizes same-line string declarations, detects malformed patent and retains unknown types',()=>{
 const input='@string{n="North"} @online{k,title=n # " Library",date={2024-01-20}}'
 assert.equal(parser.looksLikeBibtex(input),true)
 assert.equal(parser.looksLikeBibtex('@string{n="North"}'),false)
 const item=parser.parseMultiple(input)[0]
 assert.equal(item.title,'North Library')
 assert.equal(item.year,2024)
 for (const kind of ['online','misc','custom','patent','standard','dataset','thesis','mastersthesis','phdthesis']){
   const src='@'+kind+'{cite,title={Demo}}'
   assert.ok(C.toBibtex(parser.parse(src)).startsWith('@'+kind+'{'),kind)
 }
 assert.equal(parser.inspect('@patent{p,title={missing}')[0].issue,'unclosed')
})

for(const [format,readItem] of Object.entries(readers)){
 test(format+' preserves title, keywords, links, DOI and degree without inventing a doctorate',()=>{
  for(const type of ['mastersthesis','thesis','unclassifiedThesis','standard','patent','misc','journalArticle']){
   const a=doc(type),b=readItem(a)
   for(const key of ['title','year','link','publisher','doi','itemType']) assert.equal(b[key],a[key],type+'.'+key)
   assert.deepEqual(b.keywords.split(/[,;]\s*/),['A1','B2'])
   if(type==='unclassifiedThesis'){
    for(let i=0;i<22;i++)assert.doesNotMatch(C.formatArticles([b],i),/doctoral|ph\.?d|master's/i)
   }
  }
 })
}
test('conference name and proceedings title remain separate across all four formats',()=>{
 const a=doc('conferencePaper')
 for(const readItem of [...Object.values(readers),x=>parser.parse(C.toBibtex(x))]){
  const next=readItem(a)
  assert.equal(next.publication,a.publication)
  assert.equal(next.conference,a.conference)
 }
})

test('RIS terminators are not appended to URLs, and embedded line breaks cannot create new records',()=>{
 const a=doc('journalArticle'),b=doc('book')
 a.summary='Abstract\nER  -\r\nTY  - JOUR\nTI  - Example'
 const entries=R.parse(C.toRis(a).trim()+'\r\n\r\n'+C.toRis(b).trim())
 assert.equal(entries.length,2)
 assert.equal(entries[0].url,a.link)
 assert.ok(entries[0].abstract.endsWith('TI  - Example'))
 assert.equal(entries[1].url,b.link)
})

test('SQLite export snapshots preserve order across pages, detect changed scope, trash and reused IDs',async t=>{
 const {D,db,configure}=database(t)
 configure()
 await D.migrateBibKeys()
 db.exec("INSERT INTO collections(id,name) VALUES(2,'Library')")
 const rows=[]
 for(let i=1;i<=251;i++){
   const row=record(i,'key'+i)
   db.prepare('INSERT INTO local_articles(id,title,dateAdded,bibKey) VALUES (?,?,?,?)').run(i,'Latest '+i,row.dateAdded,row.bibKey)
   db.prepare('INSERT INTO collection_articles(collectionId,articleId) VALUES (2,?)').run(i)
   rows.unshift(row)
 }
 const snapshot=await D.citationSnapshot(rows,2)
 assert.deepEqual(snapshot.map(r=>r.title),rows.map(r=>'Latest '+r.id))
 assert.equal((await D.citationSnapshot(rows,0)).length,251)
 await assert.rejects(D.citationSnapshot(rows.slice(1),0),/metadata_missing/)
 await assert.rejects(D.citationSnapshot([rows[0],rows[0]],-1),/metadata_missing/)
 db.exec('DELETE FROM collection_articles WHERE articleId=2')
 await assert.rejects(D.citationSnapshot(rows,2),/metadata_missing/)
 db.exec('UPDATE local_articles SET dateAdded=33 WHERE id=1')
 await assert.rejects(D.citationSnapshot([rows.at(-1)],-1),/metadata_missing/)
 db.exec('UPDATE local_articles SET deletedAt=44 WHERE id=251')
 await assert.rejects(D.citationSnapshot([rows[0]],-1),/metadata_missing/)
})

test('preflight locks the requested format and rejects late changes before the clipboard or picker',async()=>{
 const {view,output}=fixture(0,[record(1,'Ada')])
 let release
 view.prepare=()=>new Promise(r=>{release=r})
 const copying=view.copySnapshot(false)
 view.selectFormat(1)
 assert.equal(view.selectedIndex,0)
 view.selectedIndex=1
 release(view.articles)
 await copying
 assert.equal(output.clipboard,'')
 const saving=view.saveToFile()
 view.useAbbrev=!view.useAbbrev
 release(view.articles)
 await saving
 assert.equal(output.file,'')
 assert.equal(output.name,undefined)
})

test('immediate export joins a blur save and never reads a stale title',async()=>{
 let stored=record(2,'Ada'),release,writes=0,reads=0
 const Draft=drafts({
   saveArticleMetadata:async(_old,next)=>{writes++;await new Promise(r=>{release=r});stored=next;return next},
   citationSnapshot:async()=>{reads++;return [stored]}
 })
 const draft=Draft.open(stored)
 draft.set('title','Updated title')
 const saving=draft.flush(noChange)
 const pending=Draft.prepareExport([stored],-1,noChange)
 assert.equal(reads,0)
 release()
 assert.equal(await saving,true)
 assert.equal((await pending)[0].title,'Updated title')
 assert.equal(writes,1)
 assert.equal(reads,1)
})

test('manual draft, failed write and edits made during query block export and keep user input', async()=>{
 const row=record(1,'a')
 let reads=0
 const Draft=drafts({saveArticleMetadata:async()=>{throw Error('disk full')},
   citationSnapshot:async()=>{reads++;draft.set('year','2001');return [row]}})
 const draft=Draft.open(row)
 draft.manual=true
 draft.set('title','Draft')
 await assert.rejects(Draft.prepareExport([row],-1,noChange),/metadata_pending/)
 draft.manual=false
 await assert.rejects(Draft.prepareExport([row],-1,noChange),/disk full/)
 assert.equal(draft.values.title,'Draft')
 assert.equal(reads,0)
 draft.discard()
 await assert.rejects(Draft.prepareExport([row],-1,noChange),/metadata_pending/)
 assert.equal(draft.values.year,'2001')
})

test('a key edit refreshes all rows, and concurrent cloud edits require review before writing or copying',async()=>{
 let rows=[record(1,'alpha'),record(2,'beta')]
 const {view,output}=fixture(0,rows.slice())
 view.prepare=async()=>rows.slice()
 view.locale=zh=>zh
 await view.refreshKeys()
 rows=[record(1,'beta'),record(2,'gamma')]
 view.replaceItem(rows[0])
 await new Promise(r=>setImmediate(r))
 assert.deepEqual(view.articles.map(x=>x.bibKey),['beta','gamma'])
 assert.equal(view.keyFailure,false)
 rows=[record(1,'beta'),record(2,'delta')]
 await view.copySnapshot(false)
 assert.equal(output.clipboard,'')
 assert.equal(view.hasSaveMessage,true)
 await view.copySnapshot(false)
 assert.match(output.clipboard,/@article\{delta,/)
 rows=[record(1,'beta'),record(2,'epsilon')]
 await view.saveToFile()
 assert.equal(output.file,'')
 assert.equal(view.isSaving,false)
})

test('export preflight rejects duplicate keys, counts missing data, handles a failed read, retry and late close',async()=>{
 const bad=Object.assign(record(1,'same'),{doi:'',author:''})
 const {view,output}=fixture(0,[bad,record(2,'SAME')])
 view.prepare=async()=>view.articles
 await view.refreshKeys()
 assert.equal(view.missingDoi,1)
 assert.equal(view.missingCount,1)
 assert.equal(view.duplicateKeys,1)
 assert.equal(view.canCopyWholeResult(),false)
 view.prepare=async()=>{throw Error('disk full')}
 await view.refreshKeys()
 await view.saveToFile()
 assert.equal(output.file,'')
 assert.equal(view.preparationFailed,true)
 let release
 view.prepare=async()=>new Promise(r=>{release=r})
 const pending=view.refreshKeys()
 assert.equal(view.canCopyWholeResult(),false)
 view.aboutToDisappear()
 release([record(1,'new')])
 await pending
 assert.equal(view.articles[0].bibKey,'same')
})

for(const [name,w,h,expanded,dual] of [
 ['phone',360,780,false,false],['tablet',820,1024,false,true],['desktop',1440,900,false,true],
 ['expanded fold',760,720,true,true],['narrow fold',660,690,true,false],['short window',320,230,false,false]
]){
 test(name+' AI and translation settings keep navigation and draft state when resized',()=>{
  const ai=Object.assign(component('AiConfigDialog','splitPanel openSection requestClose resetProbe'),{fold:{expanded},detailOpen:false,probeId:0})
  const tr=Object.assign(component('TranslateConfigDialog','wide'),{fold:{expanded}})
  resize('AiConfigDialog',ai,w,h,'panelWidth')
  resize('TranslateConfigDialog',tr,w,h,'availableWidth')
  assert.equal(ai.splitPanel(),dual)
  assert.equal(tr.wide(),dual)
  ai.openSection(4)
  ai.openSection(5)
  assert.equal(ai.historyOpen,true)
  assert.equal(ai.currentTab,4)
  resize('AiConfigDialog',ai,320,h,'panelWidth')
  ai.requestClose(true)
  assert.equal(ai.detailOpen,false)
  assert.equal(ai.currentTab,4)
 })
}
test('a model list that arrives after changing endpoint cannot replace the visible model list',async()=>{
 let release
 const ai=Object.assign(component('AiConfigDialog','resetProbe fetchModels selectedEndpoint',{LlmService:{
   listModelsFor:()=>new Promise(r=>{release=r})
 }}),{selectedId:'a',probeId:0,firstKey:()=>'',endpoints:[{id:'a',url:'https://a.example.org'}]})
 const first=ai.fetchModels()
 ai.resetProbe()
 ai.selectedId='b'
 ai.models=['current']
 release(['stale'])
 await first
 assert.deepEqual(ai.models,['current'])
 assert.equal(ai.fetchingModels,false)
})

for(const change of ['select','edit','none']){
 test('a connection test only adjusts its original configuration: '+change,async()=>{
  const src=source('services/llm/LlmService').replaceAll('\r','')
  const start=src.indexOf('  static async testConnection(')
  const method=src.slice(start,src.indexOf('\n  }',start)+4)
  let active='a',raw=JSON.stringify([{id:'a',url:'https://test.example.org/chat/completions'},{id:'b',url:'https://b.example.org'}])
  let release,writes=0
  const Service=load('class LlmService {\n'+method+'\n}',{PreferencesUtil:{
    getActiveAiEndpointId:()=>active,getAiEndpoints:()=>raw,getAiEndpointUrl:()=>'',
    setAiEndpoints:v=>{raw=v;writes++}
  }},'LlmService')
  Service.resolveEndpoint=()=>JSON.parse(raw)[0]
  Service.activeEndpoint=()=>({id:active})
  Service.chat=()=>new Promise(r=>{release=r})
  const result=Service.testConnection()
  if(change==='select')active='b'
  if(change==='edit')raw=JSON.stringify([{id:'a',url:'https://edited.example.org'}])
  release()
  const message=await result
  assert.equal(writes,change==='none'?1:0)
  if(change==='none')assert.equal(JSON.parse(raw)[0].url,'https://test.example.org')
  else assert.match(message,/重新测试/)
 })
}

test('AI close offers to keep editing, and cancelling a new round never persists an empty prompt',()=>{
 const prefs=new Proxy({},{get:()=>()=>''})
 let dialog,closed=0
 const ai=Object.assign(component('AiConfigDialog','splitPanel requestClose hasPromptDraft openSection addRound cancelRound resetProbe',
   {PreferencesUtil:prefs}),{panelWidth:360,fold:{expanded:false},roundPrompts:[],editingRound:-1,
   summaryPromptBuf:'draft',mindmapPromptBuf:'',tableBuf:'',fillBuf:'',reviewSumBuf:'',
   getUIContext:()=>({showAlertDialog:options=>dialog=options}),controller:{close:()=>{closed++}}})
 ai.requestClose(false)
 assert.equal(closed,0)
 dialog.primaryButton.action()
 assert.equal(ai.currentTab,3)
 ai.addRound()
 ai.cancelRound()
 assert.equal(ai.roundPrompts.length,0)
 ai.summaryPromptBuf=''
 ai.requestClose(false)
 assert.equal(closed,1)
})
