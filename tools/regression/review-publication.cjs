'use strict'
const {test}=require('node:test')
const assert=require('node:assert/strict')
const fs=require('node:fs'),path=require('node:path')
function use(file,marker,out){
 const src=fs.readFileSync(path.join(__dirname,file+'.cjs'),'utf8')
 assert.ok(src.includes(marker))
 return Function('require','__dirname',src.split(marker)[0]+'\nreturn '+out)(require,__dirname)
}
const {source,load,dialogCode,C,L,hilog}=use('citations',"test('bookSection",
  '{source,load,dialogCode,C:CitationService,L:LiteratureItem,hilog}')
const parser=load(source('services/BibtexParser'),{LiteratureItem:L,hilog},'BibtexParser')
const database=use('bibkey-db',"test('old database",'fixture')
const search=use('suite-cjk',"test('Han substring",'fixture')
const peer=use('cloud-organize',"test('cloud JSONL",'peer')

test('BibTeX respects macro scope, concatenation, school and patent across a SQLite round trip',async t=>{
 const {D,db,configure}=database(t)
 configure()
 await D.migrateBibKeys()
 db.exec("INSERT INTO collections(id,name) VALUES(2,'Papers')")
 const input='@string{ uni = "North " # {University} }\n'+
   '@mastersthesis{liu,title={A} # {B # C} # " 中文",school=UNI,doi={https://dx.doi.org/10.1234/Test},year=2024}\n'+
   '@string(uni = "Changed")\n@patent{ab,title=uni,number={CN10001}}'
 const rows=parser.inspect(input)
 assert.equal(rows.length,2)
 const a=rows[0].article
 assert.equal(a.publisher,'North University')
 assert.equal(a.title,'AB # C 中文')
 assert.equal(a.doi,'10.1234/Test')
 assert.equal(a.link,'https://doi.org/10.1234/Test')
 const saved=await D.saveBibtexItem(a,2,0)
 const back=await D.queryLiteratureItemById(saved.id)
 assert.match(C.toBibtex(back),/^@mastersthesis\{/)
 assert.match(C.toBibtex(back),/school = \{North University\}/)
 for(let k=0;k<22;k++)assert.doesNotMatch(C.formatArticles([back],k),/ph\.?d|doctoral dissertation/i)
 assert.equal(rows[1].article.title,'Changed')
 const patent=C.toBibtex(rows[1].article)
 assert.match(patent,/^@patent\{/)
 assert.match(patent,/number = \{CN10001\}/)
 assert.equal(parser.parse(patent).itemType,'patent')
 assert.equal(parser.parse('@article{a,title=uni}').title,'uni')
})

test('retry excludes successful records and retains macros and text past the preview truncation point',()=>{
 const src='@string{k="Key"}\n@article{a,title={Already imported}}\n@article{b,title=k # {'+'X'.repeat(1500)+'},year={invalid}}'
 const rows=parser.inspect(src)
 const retry=parser.retrySource(src,rows)
 assert.ok(!retry.includes('Already imported'))
 assert.equal(parser.parseMultiple(retry.replace('invalid','2026'))[0].title,'Key'+'X'.repeat(1500))
})

test('identity changed since confirmation cannot turn a creation into a link or link into a new row',async t=>{
 const {D,db,item,configure,state}=database(t)
 configure()
 await D.migrateBibKeys()
 db.exec("INSERT INTO collections(id,name) VALUES(2,'Papers')")
 const article=item({title:'In flight',doi:'10.4444/in-flight'})
 const id=await D.insertLocalArticle(article)
 const unchanged=state()
 for(const expected of [0,id+1]){
  await assert.rejects(D.saveBibtexItem(article,2,expected),/bibtex-match-changed/)
  assert.deepEqual(state(),unchanged)
 }
 db.prepare('UPDATE local_articles SET doi=? WHERE id=?').run('10.4444/else',id)
 const after=state()
 await assert.rejects(D.saveBibtexItem(article,2,id),/bibtex-match-changed/)
 assert.deepEqual(state(),after)
 assert.equal(db.prepare('SELECT COUNT(*) AS n FROM collection_articles').get().n,0)
})

for(const fts of [true,false])test('technical symbols are literal before pagination, FTS='+fts,async t=>{
 const {DB,add}=search(t)
 DB.ftsAvailable=fts
 const titles=['C++ 模型','C# 模型','Cancer cells','pH-5','pH 5','C','C++ tutorial']
 titles.forEach((s,j)=>add.run(6+j,s,'',2024,6+j,0))
 const titlesFor=async q=>(await DB.searchWorkspace(q,1,0,0,0,0)).rows.map(r=>r.title).sort()
 assert.deepEqual(await titlesFor('C++'),['C++ tutorial','C++ 模型'])
 assert.deepEqual(await titlesFor('C#'),['C# 模型'])
 assert.deepEqual(await titlesFor('C++ 模型'),['C++ 模型'])
 assert.deepEqual(await titlesFor('pH-5'),['pH-5'])
})

const doc=()=>Object.assign(new L(),{title:'术语 · Dynamics α 😀',doi:'10.1234/test',author:'Lin Chen',year:2024})
function view(env,context={}){
 const Dialog=load(dialogCode,{LiteratureItem:L,CitationService:C,hilog,AppStorage:{get:()=>context},$r:id=>({id}),
  picker:{DocumentSaveOptions:class{},DocumentViewPicker:class{async save(){return ['picked']}}},
  I18nUtil:{format:()=> 'saved'},...env},'CitationExportDialog')
 return Object.assign(new Dialog(),{articles:[doc()],selectedIndex:11,getUIContext:()=>({getHostContext:()=>context})})
}
test('rich-text rejection falls back to the captured style, never to a subsequent BibTeX selection',async()=>{
 let reject,clip
 const v=view({pasteboard:{MIMETYPE_TEXT_HTML:'html',MIMETYPE_TEXT_PLAIN:'plain',
   createData:(a,b)=>b===undefined?a:{[a]:b},getSystemPasteboard:()=>({
     setData:data=>data.html?new Promise((_,fail)=>{reject=fail}):Promise.resolve(clip=data.plain)})}})
 v.selectedIndex=1
 const expected=v.getFullOutput()
 v.copyToClipboardHtml()
 v.selectedIndex=0
 reject(Error('unsupported'))
 await new Promise(setImmediate)
 assert.equal(clip,expected)
 assert.equal(v.success,false)
})

function memoryFiles(fault){
 const original=Buffer.from('previous export 中文'.repeat(30))
 const files=new Map([['picked',original]])
 const pos=new Map()
 let failed=false
 const api={
  OpenMode:{CREATE:1,READ_WRITE:2,TRUNC:4,READ_ONLY:8},WhenceType:{SEEK_SET:0},
  openSync:(p,m)=>{if(!files.has(p)||(m&4))files.set(p,Buffer.alloc(0));pos.set(p,0);return {fd:p}},
  statSync:p=>({size:files.get(p).length}),closeSync:()=>{},unlinkSync:p=>files.delete(p),
  fsyncSync:p=>{if(fault==='flush'&&p==='picked'&&!failed){failed=true;throw Error('flush failed')}},
  truncateSync:(p,n)=>files.set(p,files.get(p).subarray(0,n)),lseek:(p,n)=>pos.set(p,n),
  readSync:(p,b,{length})=>{const n=files.get(p).copy(Buffer.from(b),0,pos.get(p),pos.get(p)+length)
    pos.set(p,pos.get(p)+n);return n},
  writeSync:(p,data,opts)=>{
   const src=Buffer.from(data)
   let length=opts?.length??src.length
   if(!failed&&((fault==='stage'&&typeof data==='string')||(fault==='commit'&&p==='picked'))){
     failed=true;length=Math.floor(length/2)
   }
   const old=files.get(p),buf=Buffer.alloc(Math.max(old.length,pos.get(p)+length))
   old.copy(buf);src.copy(buf,pos.get(p),0,length);files.set(p,buf);pos.set(p,pos.get(p)+length);return length
  }
 }
 return {original,files,api}
}
for(const fault of ['','stage','commit','flush'])test('verified UTF-8 streaming and rollback: '+(fault||'successful'),async()=>{
 const {original,files,api}=memoryFiles(fault)
 const v=view({fs:api},{cacheDir:'private'})
 await v.saveToFile()
 assert.equal(v.success,!fault)
 assert.equal(v.isSaving,false)
 assert.deepEqual(files.get('picked'),fault?original:Buffer.from(v.getFullOutput()))
 assert.equal(files.size,1)
})

for(const policy of ['add','fill'])test('manual restore '+policy+' never replaces edited metadata or activates a deletion',async t=>{
 const a=peer(t),b=peer(t)
 a.add({title:'From backup',doi:'10.4444/shared',year:2025,dateModified:901,author:'Backup Author'})
 a.add({title:'New article',doi:'10.4444/new',year:2026})
 b.add({title:'Local edit',doi:'10.4444/shared',author:'',year:2025,dateModified:3})
 const archive=await a.save(false)
 const svc=b.transfer
 svc.readJsonlRecords=async(_,fn)=>{
   for(const [index,line] of archive.text.trim().split('\n').entries())await fn(line,index+1)
 }
 svc.applyTombstones=()=>{throw Error('destructive policy')}
 const r=await svc.importJsonlArchive('library.jsonl','root',{},false,true,undefined,undefined,undefined,undefined,policy)
 assert.ok(r.success,r.message)
 assert.equal(b.rows.size,2)
 assert.equal(b.rows.get(1).title,'Local edit')
 assert.equal(b.rows.get(1).author,policy==='add'?'':'Backup Author')
 assert.equal(r.imported,1)
})

for(let format=0;format<22;format++)test('file and copy use identical record separators for format '+format,async()=>{
 const {api,files}=memoryFiles('')
 const ui=view({fs:api},{cacheDir:'private'})
 ui.articles=['mastersthesis','patent','journalArticle'].map((itemType,i)=>
   Object.assign(doc(),{id:i+1,itemType,bibKey:'k'+i,title:'文献 & source '+i,doi:'https://doi.org/10.1123/'+i}))
 ui.selectedIndex=format
 const expected=Buffer.from(ui.getFullOutput())
 const job=ui.saveToFile()
 ui.articles[0].title='Updated after opening the file picker'
 ui.selectedIndex=(format+1)%22
 await job
 assert.equal(ui.success,true)
 assert.deepEqual(files.get('picked'),expected)
})

test('a replaced backup cannot inherit approval from the same picker URI',async()=>{
 const decompressed=[],cleaned=[]
 const svc=load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),
   {hilog,ServiceMsg:{format:()=>''},zlib:{decompressFile:path=>decompressed.push(path)},
    StorageService:{sha256File:async()=>'b'.repeat(64)}},'LibraryTransferService')
 svc.ensureDirectory=async()=>{}
 svc.copyFileContents=async()=>{}
 svc.removeCreatedTree=async p=>cleaned.push(p)
 const result=await svc.importLibraryFile('picked',{cacheDir:'cache'},false,'',undefined,true,
   undefined,undefined,undefined,undefined,'a'.repeat(64),'','fill')
 assert.equal(result.success,false)
 assert.match(result.message,/重新预览/)
 assert.deepEqual(decompressed,[])
 assert.equal(cleaned.length,1)
})

const localLibrary=use('library',"test('library finds item 201",'fixture')
for(const mode of ['fill','add']){
 test(mode+' restore cannot replay retirement records over local notes or settings',async t=>{
  const {db,DBHelper:D}=localLibrary(t)
  db.exec("INSERT INTO local_articles(id,title) VALUES (1,'a'); ALTER TABLE notes ADD COLUMN type TEXT DEFAULT 'item'")
  const notes=()=>db.prepare('SELECT * FROM notes WHERE articleId=1 ORDER BY id').all()
  D.queryNotesByArticleId=async()=>notes()
  await D.insertNote(1,'keep',10,20)
  await D.insertNote(1,'unchanged',10,20)
  const svc=load(source('services/LibraryTransferService').replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,''),
    {DBHelper:D,Note:class{}},'LibraryTransferService')
  const session={restorePolicy:mode,noteRevisions:new Map(),noteUpdates:new Map(),createdWrites:new Map(),insertedNoteOwners:new Set()}
  await svc.importItemRelations({notes:[{content:'new note',dateModified:30},{content:'unchanged',dateModified:60}],
    noteRevisions:[{digest:D.noteDigest('keep'),through:55}]},1,new Map(),null,session)
  assert.equal(session.noteRevisions.size,0)
  assert.equal(session.noteUpdates.size,0)
  const calls=[]
  D.queryAllFeeds=async()=>[{url:'current',id:2}]
  D.queryAllWebsites=async()=>[{url:'kept',id:1}]
  D.upsertFeedForSyncUnlocked=async f=>calls.push(f.url)
  D.applyFeedReadsUnlocked=async()=>calls.push('overwrite')
  await D.commitArchiveSubscriptions([{url:'current'},{url:'new'}],[{url:'kept'}],[{feedUrl:'current'}],
    session.noteRevisions,[],new Map(),new Map(),session.noteUpdates,new Map(),new Map(),new Map(),new Map(),
    new Map(),new Map(),undefined,undefined,true)
  assert.deepEqual(calls,['new'])
  assert.deepEqual(notes().map(n=>[n.content,n.dateModified]),[['keep',20],['unchanged',20],['new note',30]])
 })
}

test('system back is handled only by the active browser instance, and a stale release cannot remove its replacement',()=>{
 const B=load(source('services/BrowserTabManager'),{hilog},'BrowserTabManager')
 B.activeTabId='a'
 const calls=[]
 const old=()=>{calls.push('old');return false}
 const handler=()=>{calls.push('active');return true}
 B.attachBack('a',old);B.attachBack('a',handler);B.attachBack('b',old)
 B.detachBack('a',old)
 assert.equal(B.goBack(),true)
 B.detachBack('a',handler)
 assert.equal(B.goBack(),false)
 assert.deepEqual(calls,['active'])
})
