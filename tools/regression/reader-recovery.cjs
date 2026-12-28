'use strict'
const test = require('node:test')
const assert = require('node:assert/strict')
const {join} = require('node:path')
const {readFileSync} = require('node:fs')
const {stripTypeScriptTypes:strip} = require('node:module')
const read = file=>readFileSync(join(__dirname,file),'utf8').replaceAll('\r','')
const source = name=>read('../../entry/src/main/ets/components/'+name+'.ets')
const tick=()=>new Promise(setImmediate)
function setup(name,provided) {
  return Function('require','__dirname',read(name+'.cjs').split("\ntest('")[0]+';return '+provided)(require,__dirname)
}
const ai=setup('suite-reader','setup')
const notes=setup('suite-workspace','panel')
const fixture=setup('library','fixture')
const pdf=source('PdfReaderView')
function methods(start,end) {
  const a=pdf.indexOf('  private '+start), b=pdf.indexOf('  private '+end,a+1)
  assert.ok(a>0&&b>a,start)
  return pdf.slice(a,b)
}
function reader(extra={}) {
  const env={hilog:{info(){},warn(){},error(){}},DOMAIN:0,TAG:'reader',...extra}
  const code=methods('runJs(', 'async waitForViewerScript(')+methods('async sendPdfToViewer(', 'async pollTextCache(')+
    methods('async syncViewerState(', 'readingRecord(')+methods('clampPopupX(', 'clampPanelCoord(')+
    methods('translationDraftKey(', 'startTranslationNote(')+methods('async leaveTranslationNote(', 'async loadPdfAnnotations(')
  const Reader=Function(...Object.keys(env),strip('class Reader {'+code+'}')+';return Reader')(...Object.values(env))
  return Object.assign(new Reader(),{
    layerRegistered:true,isActive:true,viewerReady:true,loadToken:1,sidebarMode:'',popupMode:'',highlightColor:'#fff',
    annotationBridge:{session:{revision:0,saveStatus:()=>'saved',flush:async()=>{}}},normalizeJavaScriptResult:s=>s,
    currentPage:1,totalPages:20,readerToolbarWidth:960,readerAreaHeight:720,loadedArticleId:1,
    pdfPath:'paper',pdfFileSize:300,activeTransferToken:0,webPageReady:true,transferRetryTimer:-1
  })
}
for(const change of ['deactivate','session','token','popup','editing','none']){
  test('PDF delayed link delivery checks the active viewer and overlays: '+change,async()=>{
    const gate=Promise.withResolvers(),opened=[]
    const r=reader()
    r.openExternalUrl=url=>opened.push(url)
    r.controller={runJavaScript:async cmd=>cmd==='window.getViewerState()'?'{"page":2}':
      cmd==='window.getClickedPdfLink()'?gate.promise:'null'}
    const poll=r.syncViewerState()
    await tick()
    if(change==='deactivate')r.isActive=false
    if(change==='session')r.annotationBridge.session=null
    if(change==='token')r.loadToken++
    if(change==='popup')r.popupMode='context'
    if(change==='editing')r.trEditing=true
    gate.resolve('{"type":"external","url":"https://example.test/old"}')
    await poll
    assert.deepEqual(opened,change==='none'?['https://example.test/old']:[])
  })
}
for(const stall of ['getViewerState','getClickedAnnotation','getClickedPdfLink']){
  test('PDF recovers after an unresponsive '+stall+' without processing its late result',async()=>{
    const gate=Promise.withResolvers(), delayed=[]
    const r=reader({setTimeout:fn=>{delayed.push(fn);return delayed.length-1},clearTimeout:id=>{delayed[id]=undefined}})
    let busy=true
    const opened=[]
    r.openExternalUrl=url=>opened.push(url)
    r.controller={runJavaScript:async cmd=>busy&&cmd.includes(stall)?gate.promise:
      cmd.includes('getViewerState')?'{"page":4}':'null'}
    const poll=r.syncViewerState()
    await tick()
    delayed.filter(Boolean).forEach(fn=>fn())
    await poll
    busy=false
    r.currentPage=1
    await r.syncViewerState()
    assert.equal(r.currentPage,4)
    gate.resolve('{"type":"external","url":"https://example.test/old"}')
    await tick()
    assert.deepEqual(opened,[])
    assert.equal(r.syncingSession,null)
  })
}
test('a pending old session does not take the new polling lock',async()=>{
  const gate=Promise.withResolvers()
  const r=reader()
  r.controller={runJavaScript:async()=>gate.promise}
  const stale=r.syncViewerState()
  const fresh={revision:0,saveStatus:()=>'saved',flush:async()=>{}}
  r.annotationBridge.session=fresh
  const current=r.syncViewerState()
  assert.equal(r.syncingSession,fresh)
  gate.resolve('null')
  await Promise.all([stale,current])
  assert.equal(r.syncingSession,null)
})
for(const change of ['token','detached','active','ready','path','none']){
  test('PDF delayed retry is scoped to its original incomplete transfer: '+change,async()=>{
    let timer, retried=0
    const r=reader({setTimeout:(fn,ms)=>{assert.equal(ms,1500);timer=fn;return 4}})
    r.viewerReady=false
    r.waitForViewerScript=async()=>false
    await r.sendPdfToViewer()
    r.sendPdfToViewer=()=>retried++
    if(change==='token')r.loadToken++
    if(change==='detached')r.layerRegistered=false
    if(change==='active')r.isActive=false
    if(change==='ready')r.viewerReady=true
    if(change==='path')r.pdfPath='other'
    timer()
    assert.equal(retried,change==='none'?1:0)
  })
}
test('PDF retry exhaustion exposes native recovery instead of finishing a broken transfer',async()=>{
  const r=reader()
  r.viewerReady=false
  r.transferRetryUsed=true
  r.waitForViewerScript=async()=>false
  await r.sendPdfToViewer()
  assert.equal(r.activeTransferToken,0)
  assert.equal(r.transferFailed,true)
  assert.equal(r.pdfUnavailable,true)
  assert.equal(r.webPageReady,false)
})
const readerSession=setup('reader','environment')
async function retryVersionFixture(){
  const {open,db,rows,unsaved}=readerSession()
  const {reader:r,session,window}=await open()
  const calls=[],loaded=[],writes=[]
  let active='A'
  function primary(id){
    active=id
    rows.set(1,JSON.stringify([{id,color:'red'}]))
  }
  session.attachmentId='A'
  db.queryActiveLiteratureItemById=async id=>({id,title:'paper'})
  db.queryPrimaryAttachment=async()=>({id:active,fileSize:300})
  db.queryTranslationDrafts=async()=>[]
  const save=db.savePdfAnnotationsJson
  db.savePdfAnnotationsJson=async(...args)=>{
    writes.push(args[4])
    return args[4]===active?save(...args):null
  }
  const storage={resolveReaderAttachmentPath:async file=>file.id+'.pdf'}
  const env={DBHelper:db,StorageService:storage,DOMAIN:0,TAG:'pdf',hilog:{error(){},warn(){}},
    PdfTextCache:{epoch:()=>1},PdfTranslationPolicy:{restore(){}}}
  const Retry=Function(...Object.keys(env),strip('class Retry {'+methods('async loadArticleInfo(','readablePdfSize(')+'}')+
    ';return Retry')(...Object.values(env))
  Object.assign(r,{
    layerRegistered:true,pdfUnavailable:true,transferFailed:true,viewerReady:false,isLoading:false,
    getUIContext:()=>({getHostContext:()=>({})}),readablePdfSize:()=>300,
    refreshChangedPdf:Retry.prototype.refreshChangedPdf,
    loadArticleInfo(...args){
      const load=Retry.prototype.loadArticleInfo.apply(this,args)
      calls.push(load)
      return load
    },
    async openPdf(path){
      this.pdfPath=path
      loaded.push([path,this.annotationBridge.session.attachmentId,this.annotationBridge.session.json])
    }
  })
  return {r,session,window,db,rows,primary,unsaved,writes,loaded,calls,storage}
}
test('PDF retry retains an unsaved draft under its old version and only opens fresh annotations',async()=>{
  const {r,session,window,primary,unsaved,writes,loaded,calls,rows}=await retryVersionFixture()
  window.updateAnnotationColor('a','blue')
  primary('B')
  r.retryReader()
  await calls[0]
  assert.equal(calls.length,2)
  assert.deepEqual(writes,['A'])
  assert.equal(unsaved.get(1)[0],session)
  assert.equal(unsaved.get(1)[0].attachmentId,'A')
  assert.equal(JSON.parse(session.json)[0].color,'blue')
  assert.deepEqual(loaded,[['B.pdf','B',rows.get(1)]])
  assert.notEqual(r.annotationBridge.session,session)
  assert.equal(r.pdfUnavailable,false)
})
test('same-version PDF retry still owns the existing annotation session',async()=>{
  const {r,session,calls,loaded}=await retryVersionFixture()
  r.retryReader()
  await calls[0]
  assert.equal(calls.length,1)
  assert.equal(r.annotationBridge.session,session)
  assert.deepEqual(loaded,[['A.pdf','A',session.json]])
})
test('primary change during PDF resolution is retried only once, then awaits explicit retry',async()=>{
  const {r,storage,primary,loaded,calls,rows}=await retryVersionFixture()
  let changes=0
  storage.resolveReaderAttachmentPath=async file=>{
    if(changes++<2)primary(file.id==='A'?'B':'C')
    return file.id+'.pdf'
  }
  r.retryReader()
  await calls[0]
  assert.equal(calls.length,2)
  assert.deepEqual(loaded,[])
  assert.ok(r.pdfUnavailable&&r.transferFailed&&!r.isLoading)
  r.retryReader()
  await calls[2]
  assert.deepEqual(loaded,[['C.pdf','C',rows.get(1)]])
  assert.equal(r.pdfUnavailable,false)
})
test('a superseded reader never restarts on a late PDF version check',async()=>{
  const {r,db,loaded,session,calls}=await retryVersionFixture()
  const pending=Promise.withResolvers()
  db.queryPrimaryAttachment=async()=>pending.promise
  r.retryReader()
  await tick()
  r.loadToken++
  pending.resolve({id:'B'})
  await calls[0]
  assert.equal(calls.length,1)
  assert.deepEqual(loaded,[])
  assert.equal(r.annotationBridge.session,session)
})
test('annotation popup follows resize, narrow height, hinge and pinned translation',()=>{
  const r=reader()
  Object.assign(r,{annotationPopupVisible:true,popupAnchorX:.9,popupAnchorY:.9,popupBodyHeight:170})
  for(const w of [196,280,320,360,620,720,960,1200,1440])for(const h of [84,120,145,360,720]){
    for(const expanded of [false,true])for(const anchor of [.12,.49,.52,.9]){
      const pinned=w>1050
      Object.assign(r,{readerToolbarWidth:w,readerAreaHeight:h,workspaceWidth:w,
        fold:{expanded},popupAnchorX:anchor,trPanelOpen:pinned,trLayout:'side',trWidth:360})
      r.repositionPopup()
      const right=r.annotationPopupX+r.annotationPopupWidth
      assert.ok(r.annotationPopupX>=8&&right<=w-(pinned?360:0)-8)
      assert.ok(r.annotationPopupY>=8&&r.annotationPopupY+14+Math.min(170,r.popupHeightLimit())<=h-8)
      if(expanded)assert.ok(right<=w/2-8||r.annotationPopupX>=w/2+8)
    }
  }
})
for(const late of ['same','style','new text']){
  test('translation save freezes controls and keeps a replacement draft: '+late,async()=>{
    const {PdfTranslationPolicy:d}=ai()
    const r=reader({PdfTranslationPolicy:d})
    const gate=Promise.withResolvers(),scripts=[]
    const session=r.annotationBridge.session
    session.attachmentId='A'
    Object.assign(r,{trEditing:true,trSelection:{selectionId:9,selectionPage:1,anchorKey:'a',text:'source'},
      trCanAnnotate:true,trDraft:'note',trColor:'red',trHighlight:true,trSeq:1,translationBlocked:()=>false,
      runJs:async cmd=>{scripts.push(cmd);return gate.promise},closeTranslation(){this.trEditing=false},
      showToastMessage(){},trLabel:s=>s})
    r.keepTranslationDraft()
    const key=r.translationDraftKey()
    const save=r.saveTranslationNote()
    r.editTranslationDraft('new','green',false)
    assert.equal(r.trColor,'red')
    assert.equal(r.trHighlight,true)
    assert.equal(r.trDraft,'note')
    if(late!=='same')d.retain(key,late==='style'?'note':'other','blue',false)
    session.revision++
    gate.resolve('ok')
    await save
    assert.deepEqual(scripts,['window.addTranslationNote(9,"note","red",true)'])
    assert.deepEqual(d.draft(key),late==='same'?undefined:{text:late==='style'?'note':'other',color:'blue',highlight:false})
  })
}
test('a late discard confirmation cannot remove a color-only edit',async()=>{
  const {PdfTranslationPolicy:d}=ai()
  const r=reader({PdfTranslationPolicy:d})
  const gate=Promise.withResolvers()
  r.annotationBridge.session.attachmentId='A'
  Object.assign(r,{trEditing:true,trSelection:{selectionPage:1,anchorKey:'a',text:'source'},
    trDraft:'note',trColor:'red',trHighlight:true,trSeq:1,trLabel:s=>s,
    getUIContext:()=>({getPromptAction:()=>({showDialog:()=>gate.promise})})})
  r.keepTranslationDraft()
  const leave=r.leaveTranslationNote()
  r.editTranslationDraft('note','green',true)
  gate.resolve({index:1})
  await leave
  assert.equal(r.trEditing,true)
  assert.equal(d.draft(r.translationDraftKey()).color,'green')
})
test('AI follow-up switches to a non-cancellable save when the complete answer arrives',async()=>{
  const {p,db,calls}=ai()
  const gate=Promise.withResolvers(),writes=[]
  db.appendAiMessage=async(...args)=>{writes.push(args);await gate.promise}
  const send=p.sendFollowUp()
  calls[0].resolve('answer')
  await tick()
  assert.ok(p.writingHistory&&p.finalizing)
  assert.equal(p.followUpCount,0)
  p.stopStreaming()
  assert.equal(p.stopped,false)
  gate.resolve()
  await send
  assert.equal(writes.length,1)
  assert.equal(writes[0][6],'Explain')
  assert.equal(p.followUpCount,1)
  assert.equal(p.followUps[1].interrupted,undefined)
  assert.equal(p.writingHistory,false)
  assert.equal(p.finalizing,false)
})
test('AI follow-up retains the full paper if saving the first answer failed',async()=>{
  const {p,db,calls,AiSourcePages}=ai()
  p.pages=new AiSourcePages('x'.repeat(6000)+'TAIL')
  db.appendAiMessage=async()=>{throw Error('disk busy')}
  const send=p.sendFollowUp()
  calls[0].resolve('answer')
  await send
  assert.equal(p.followUpCount,0)
  assert.equal(p.historyWriteFailed,true)
  p.input='retry'
  const second=p.sendFollowUp()
  assert.match(calls[1].messages[1].content,/TAIL/)
  calls[1].resolve('answer2')
  await second
})
test('AI follow-up rolls back both messages on a failed response insert and restores chronological pairs',async t=>{
  const {db,DBHelper:d}=fixture(t)
  const id=await d.insertAiChat(1,'paper','model','pdf:A')
  db.exec("CREATE TEMP TRIGGER reject_answer BEFORE INSERT ON ai_messages WHEN NEW.role='assistant' BEGIN SELECT RAISE(ABORT,'test'); END")
  await assert.rejects(d.appendAiMessage(id,'assistant','followup','A',123,40,'Q'))
  assert.equal(db.prepare('SELECT count(*) n FROM ai_messages').get().n,0)
  db.exec('DROP TRIGGER reject_answer')
  await d.appendAiMessage(id,'assistant','followup','A',123,40,'Q')
  const rows=db.prepare('SELECT role,content,promptTokens,completionTokens FROM ai_messages ORDER BY id').all()
  assert.deepEqual(rows.map(o=>Object.values(o)),[['user','Q',0,0],['assistant','A',123,40]])
})
test('wide notes preview always follows the visible filter and clears hidden delete targets',async()=>{
  const {p,data,calls}=notes()
  p.wide=true
  await p.loadFor(8,'browse')
  p.changeFilter(2)
  assert.equal(p.note.id,2)
  p.changeFilter(1)
  assert.equal(p.note.id,1)
  data.splice(1,1)
  p.changeFilter(2)
  await p.loadFor(8,'browse')
  assert.equal(p.note.id,0)
  assert.equal(p.hasNote,false)
  p.changeFilter(0)
  assert.equal(p.note.id,1)
  assert.deepEqual(calls,[])
})
test('a hidden active note keeps its draft and returns to the first matching note on done',async()=>{
  const {p,data,calls}=notes()
  await p.loadFor(8,'browse')
  await p.choose(2)
  p.startEditing()
  p.updateBody('Revised')
  p.changeFilter(1)
  assert.equal(p.matchesFilter(p.note),false)
  assert.equal(p.note.id,2)
  assert.equal(p.editing,true)
  assert.equal(p.editorBody(),'Revised')
  await p.leaveEditor()
  await tick()
  assert.deepEqual(calls,[['update',2,0]])
  assert.ok(data[1].content.includes('Revised'))
  assert.equal(p.note.id,1)
})
test('late note selection cannot reopen a row excluded by a newer filter',async()=>{
  const {p}=notes()
  await p.loadFor(8,'browse')
  const set=p.choose(2)
  p.changeFilter(1)
  await set
  assert.equal(p.note.id,1)
  await p.combinedView()
  assert.equal(p.filter,0)
  assert.equal(p.combined,true)
  p.changeFilter(2)
  assert.equal(p.combined,false)
  assert.equal(p.note.id,2)
})
