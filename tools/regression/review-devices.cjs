'use strict'
// Execute the production layout predicates and handlers with controlled window sizes.
// This covers ArkTS decisions. Native ArkUI measurement still requires a device.
const {test}=require('node:test')
const assert=require('node:assert/strict')
const {readFileSync}=require('node:fs')
const {join}=require('node:path')
const {stripTypeScriptTypes}=require('node:module')
const read=name=>readFileSync(join(__dirname,'../../entry/src/main/ets/',
  name==='Index'?'pages':'components',name+'.ets'),'utf8')
function component(name,names,env={}){
 const src=read(name)
 const methods=names.split(' ').map(n=>{
  const start=src.search(new RegExp('^  (?:private )?(?:async )?'+n+'\\(','m'))
  assert.ok(start>=0,name+'.'+n)
  return src.slice(start,src.indexOf('\n  }',start)+4)
 })
 return Function(...Object.keys(env),stripTypeScriptTypes('class Panel {\n'+methods.join('\n')+'\n}')+
   '\nreturn new Panel()')(...Object.values(env))
}
function resize(name,state,width,height,field){
 const line=read(name).split(/\r?\n/).find(s=>s.includes('this.'+field+' = ')&&s.includes('area.'))
 assert.ok(line,name+'.'+field)
 Function('area',line).call(state,{width,height})
 return state[field]
}
for(const [device,w,h,expanded,dual] of [
 ['phone',360,780,false,false],['tablet',820,1024,false,true],
 ['desktop',1440,900,false,true],['expanded fold',760,720,true,true],
 ['small floating window',320,230,false,false]
]){
 test(device+' uses the expected workspace, version, sync, backup, AI and subscription layout',()=>{
  const width=Math.floor(w*(w<600?1:.92))
  const size={widthVp:width,panelWidth:width,panelHeight:h,windowWidth:w,fold:{expanded}}
  for(const name of ['PdfVersionDialog','BackupCenter','BibtexBatchReview']){
   assert.equal(Object.assign(component(name,'wide'),size).wide(),dual,name)
  }
  const cloud=Object.assign(component('CloudSyncOverlay','splitReview'),size)
  assert.equal(cloud.splitReview(),dual)
  const ai=Object.assign(component('AiStreamDialog','split shortWindow'),size)
  assert.equal(ai.split(),dual)
  assert.equal(ai.shortWindow(),h<345)
  for(const name of ['CitationExportDialog','BibKeyRules']){
   const state={folded:expanded}
   assert.equal(resize(name,state,width,h,'wide'),dual)
   assert.equal(resize(name,state,595,h,'wide'),expanded)
   assert.equal(resize(name,state,340,h,'wide'),false)
  }
  const rss=Object.assign(component('Index','rssView inspectorWidth rssNeedsDrawer detailDrawerWidth'),size,
    {contentAreaWidth:w,leftWidth:250,rightWidth:360,isRightOpen:true,activeTabType:'feed'})
  assert.equal(rss.rssNeedsDrawer(),device!=='desktop')
  assert.equal(rss.detailDrawerWidth(),w)
  if(w>=640) assert.equal(rss.inspectorWidth(),device==='desktop'?360:Math.floor(w/2))
  assert.equal(Object.assign(component('RssReadPanel','folded'),size).folded(),expanded)
  assert.equal(resize('AddToCollectionsDialog',{},width,h,'shortPanel'),h<400)
  assert.equal(resize('AddToCollectionsDialog',{},width,294,'shortPanel'),true)
  assert.equal(resize('MoveCollectionDialog',{byPosition:false},width,294,'compact'),true)
  assert.equal(resize('MoveCollectionDialog',{byPosition:false},width,h,'compact'),h<296)
 })
}
test('backup restore requires separate review and commit, rejects reentry and refreshes the approved file',async()=>{
 const env={Edge:{Top:1}},seen=[]
 let done
 const ui=Object.assign(component('BackupCenter','confirm back locked',env),{
   uri:'file://chosen',preview:{valid:true,sha256:'first'},policy:'add',panel:{scrollEdge(){}},
   onReturn(){seen.push('exit')},onRestore(...args){seen.push(args);return new Promise(r=>done=r)},
   count(){seen.push('count')},verify(uri){seen.push(uri)}
 })
 await ui.confirm()
 assert.equal(ui.reviewing,true)
 assert.deepEqual(seen,[])
 ui.back()
 assert.equal(ui.reviewing,false)
 await ui.confirm()
 ui.policy='fill'
 const restore=ui.confirm()
 await ui.confirm()
 assert.deepEqual(seen,[['file://chosen','first','fill']])
 done()
 await restore
 assert.deepEqual(seen,[['file://chosen','first','fill'],'count','file://chosen'])
 assert.equal(ui.reviewing,false)
 assert.equal(ui.busy,false)
 for(const invalid of [{valid:false,sha256:'other'},{valid:true,sha256:''}]){
   ui.preview=invalid
   await ui.confirm()
   assert.equal(ui.reviewing,false)
 }
 ui.back()
 assert.equal(seen.at(-1),'exit')
})
test('a failed picker operation invalidates approval of the previously displayed archive',async()=>{
 const ui=Object.assign(component('BackupCenter','reportFailure confirm locked',{LibraryBackupPreview:class{}}),{
   uri:'picked',preview:{valid:true,sha256:'previous'},reviewing:true,policy:'',onRestore:assert.fail
 })
 ui.reportFailure('Cannot open file')
 await ui.confirm()
 assert.equal(ui.reviewing,false)
 assert.equal(ui.policy,'add')
 assert.ok(!ui.preview.sha256)
})
test('backup verification never reuses old confirmation or updates preferences after closing the panel',async()=>{
 let resolve
 const remembered=[]
 const ui=Object.assign(component('BackupCenter','t locked verify aboutToDisappear',{
   LibraryBackupPreview:class{},PreferencesUtil:{rememberBackup:uri=>remembered.push(uri),recentBackups:()=>remembered},
   LibraryTransferService:{previewLibraryFile:()=>new Promise(r=>resolve=r)}
 }),{request:0,policy:'',reviewing:true,getUIContext:()=>({getHostContext:()=>({})})})
 const first=ui.verify('missing')
 assert.equal(ui.policy,'add')
 assert.equal(ui.reviewing,false)
 resolve({valid:false,message:'expired'})
 await first
 assert.match(ui.message,/expired/)
 const second=ui.verify('ok')
 ui.aboutToDisappear()
 resolve({valid:true,sha256:'verified'})
 await second
 assert.deepEqual(remembered,[])
 assert.ok(!ui.preview.valid)
})
test('PDF review separates unmapped marks and cannot accept a late match after cancellation',async()=>{
 let done
 const choices=[]
 const env={PdfVersionService:{match:()=>new Promise(r=>done=r)}}
 const preview={rows:[{id:3,page:5,text:'found'},{id:4,page:6,text:'unmatched'}],moved:[{id:3,page:7}]}
 const ui=Object.assign(component('PdfVersionDialog','t matchRows finish next aboutToDisappear',env),
  {preview,closed:false,scanning:false,unmatched:false,matched:-1,option:1,controller:{close(){}},onChoose:v=>choices.push(v)})
 assert.deepEqual(ui.matchRows(),['p. 5 → 7   found'])
 ui.unmatched=true
 assert.deepEqual(ui.matchRows(),['p. 6   unmatched'])
 const scan=ui.next()
 ui.finish(-1)
 ui.aboutToDisappear()
 done()
 await scan
 await ui.next()
 assert.equal(preview.cancelled,true)
 assert.deepEqual(choices,[-1])
 assert.equal(ui.matched,-1)
})
test('a busy PDF importer or absent context rejects a drop before requesting its payload',()=>{
 let context
 const results=[],toasts=[]
 const page=Object.assign(component('Index','handlePdfDrop',{DragResult:{DRAG_FAILED:-1,DRAG_SUCCESSFUL:1},
   $r:v=>v,AppStorage:{get:()=>context},uniformTypeDescriptor:{UniformDataType:{FILE:'file'}}}),
   {showToast:x=>toasts.push(x),importDroppedPdfUris:uris=>results.push(uris)})
 const event={setResult:v=>results.push(v),getData(){throw Error('too early')}}
 page.handlePdfDrop(event)
 context={}
 page.manualPdfImportRunning=true
 page.handlePdfDrop(event)
 assert.deepEqual(toasts,['app.string.msg_pdf_upload_failed','app.string.msg_pdf_upload_busy'])
 page.manualPdfImportRunning=false
 page.handlePdfDrop({...event,getData:()=>({getRecords:()=>[{getType:()=>'file',uri:'file://a.PDF'}]})})
 assert.deepEqual(results,[-1,-1,1,['file://a.PDF']])
})
test('a new target snapshot after preview also aborts a plain history switch atomically',async t=>{
 const source=readFileSync(join(__dirname,'pdf-versions.cjs'),'utf8')
 const fixture=Function('require','__dirname',source.split("test('atomic replacement")[0]+';return fixture')(require,__dirname)
 const {D,next,old,replace,db}=await fixture(t)
 await replace()
 const target=await D.pdfVersionData(71,old.id)
 const plan={baseline:await D.queryPdfAnnotationSnapshot(71),migrated:'[]',archive:false,
   mergeHistory:false,reviewedDigest:'a'.repeat(64),historyBaseline:{...target.marks},invalidate(){}}
 target.marks.modifiedTime++
 db.prepare('UPDATE citeora_app_metadata SET metadataValue=? WHERE metadataKey=?').run(JSON.stringify(target),'pdfVersion:71:'+old.id)
 await assert.rejects(D.restorePdfVersion(next,old,plan,()=>true),/历史版本批注已变化/)
 assert.equal((await D.queryPrimaryAttachment(71)).id,next.id)
 assert.deepEqual(await D.pdfVersionData(71,old.id),target)
})
