'use strict'
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes} = require('node:module')
const source = name => stripTypeScriptTypes(readFileSync(join(__dirname,
  '../../entry/src/main/ets/services', name+'.ets'),'utf8')
  .replace(/^import \{[^}]*\} from [^\n]+/gm,'').replace(/^export /gm,''))
const load = Function('DBHelper','fs','hilog',source('StorageService')+
  '\n{\n'+source('LibraryTransferService')+'\nreturn {StorageService,LibraryTransferService,DirectoryCounter}\n}')
function setup() {
  const rows = ['one','two','three'].map((name,i)=>({id:String(i),fileName:name+'.pdf',fileSize:1001}))
  const db = {queryMirrorAttachmentCount:()=>rows.length,queryAttachmentById:id=>rows[Number(id)]}
  const fs = {stat:async()=>({size:1001})}
  const {StorageService:S,LibraryTransferService:L,DirectoryCounter:C}=load(db,fs,{error(){},warn(){}})
  const history=[]
  const session={progress(...args){history.push(args)},promotedAttachments:[],repairedAttachments:[],
    noteRevisions:new Map(),noteUpdates:new Map(),insertedNoteOwners:new Set(),matchedPrimaries:new Map()}
  const observe = L.directoryObserver(session)
  const events=()=>history.map(args=>{assert.equal(args[0],3);return args[7]})
  S.ensureDirectory=S.publishMetadata=()=>true
  S.copyPdfIfChanged=async()=>true
  return {rows,db,fs,S,L,C,session,observe,events}
}

test('directory counts cover existing files once per active item, not category links or trash',async t=>{
  const fixture=Function('require','__dirname',readFileSync(join(__dirname,'library.cjs'),'utf8')
    .split("test('library finds item 201")[0]+'\nreturn fixture')(require,__dirname)
  const {db,DBHelper:D}=fixture(t)
  assert.equal(await D.queryMirrorAttachmentCount(),0)
  db.exec("INSERT INTO local_articles(id,title,deletedAt) VALUES(1,'active',0),(2,'trash',1),(3,'notes',0);"+
    "INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) VALUES "+
    "('00000001',1,'one.pdf','one',300,1,1),('00000002',1,'two.pdf','two',300,0,2),"+
    "('00000003',2,'three.pdf','three',300,1,3);"+
    "CREATE TABLE collections(id INTEGER PRIMARY KEY,name TEXT);INSERT INTO collections(id,name) VALUES(1,'a'),(2,'b');"+
    "INSERT INTO collection_articles(collectionId,articleId) VALUES(1,1),(2,1)")
  assert.equal(await D.queryMirrorAttachmentCount(),2)
  assert.equal(await D.queryMirrorAttachmentCount(true),1)
})

test('copy starts are distinct from verified files, and failure never advances the count',async()=>{
  const {rows,S,C,observe,events}=setup()
  const counter=new C(observe)
  await counter.files(false)
  S.copyPdfIfChanged=async p=>p!=='two'
  assert.equal(await S.publishItemMirror('/a','b',rows,['one','two','three'],'{}',false,
    undefined,undefined,undefined,counter),false)
  assert.deepEqual(events().map(e=>[e.completed,e.total,e.name]),[
    [0,3,''],[0,3,'one.pdf'],[1,3,'one.pdf'],[1,3,'two.pdf']])
})

test('count query failure, growing library and disposed views never block publication',async()=>{
  const {db,C,S,rows,events,observe}=setup()
  db.queryMirrorAttachmentCount=()=>{throw Error('unavailable')}
  const counter=new C(e=>{observe(e);throw Error('closed')})
  await counter.files(false)
  assert.equal(events().at(-1).total,-1)
  counter.start('mirror',1)
  assert.equal(await S.publishItemMirror('/a','b',rows,['one','two','three'],'{}',false,
    undefined,undefined,undefined,counter),true)
  assert.equal(events().at(-1).completed,3)
  assert.equal(events().at(-1).total,-1)
})

test('a watched import waits for an unrelated pass and receives only its own progress',async()=>{
  const {S,L,session,events}=setup()
  let finish
  let calls=0
  S.syncLibraryStructureOnce=async(ctx,notes,pubs,id,org,observe)=>{
    calls++
    if(!observe)return new Promise(resolve=>{finish=resolve})
    observe({phase:'mirror',completed:1,total:5,name:'one.pdf'})
    return true
  }
  const previous=S.syncLibraryStructure({})
  const pending=L.publishImportStructure(session,{})
  assert.equal(calls,1)
  finish(true)
  assert.equal(await previous,true)
  assert.equal(await pending,true)
  assert.equal(calls,2)
  assert.equal(events().length,1)
  assert.equal(events()[0].name,'one.pdf')
  session.noteUpdates.set(1,{original:{articleId:2}})
  assert.equal(await L.publishImportStructure(session,{}),true)
  assert.equal(events().length,2)
})

for(const failure of ['none','size','cleanup']){
  test('external verification and cleanup are distinct and ordered, failure='+failure,async()=>{
    const {L,S,rows,fs,observe,events}=setup()
    const removed=[]
    S.isExternalStorage=()=>true
    S.resolveExternalAttachmentPath=row=>row.fileName
    S.removePrivateAttachmentCopy=async row=>{
      if(failure==='cleanup'&&row.id==='1')return false
      removed.push(row.id)
      return true
    }
    fs.stat=async name=>({size:failure==='size'&&name==='two.pdf'?101:1001})
    const ok=await L.finalizeImportedExternalAttachments(new Set(rows.map(r=>r.id)),{},observe)
    assert.equal(ok,failure==='none')
    assert.equal(events().at(-1).completed,ok?3:1)
    assert.equal(events().at(-1).phase,failure==='size'?'external':'finalize')
    assert.deepEqual(removed,ok?['0','1','2']:failure==='size'?[]:['0'])
  })
}
