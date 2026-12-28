// Exercise the production reader state machine and manager. Only the transport,
// preference store, clock, and platform UI are replaced with in-memory doubles.
const {test}=require('node:test')
const assert=require('node:assert/strict')
const fs=require('node:fs')
const path=require('node:path')
const {stripTypeScriptTypes:ts}=require('node:module')
const load=file=>fs.readFileSync(path.join(__dirname,'../../entry/src/main/ets',file+'.ets'),'utf8')
const pdf=load('components/PdfReaderView').replaceAll('\r\n','\n')
const slice=(str,a,b)=>{
  const start=str.indexOf(a),end=str.indexOf(b,start+a.length)
  assert.ok(start>=0&&end>start,a)
  return str.slice(start,end)
}
const policy=load('components/PdfTranslationPolicy').replaceAll('export ','')
const readerCode=ts(policy+'\nclass Reader {\n'+[
  slice(pdf,'  private translationSettingsChanged()', '  private async loadPdfAnnotations('),
  slice(pdf,'  private normalizeJavaScriptResult(', '  private changeZoom('),
  slice(pdf,'  private toggleSidebar()', '  private selectAnnotationTool('),
  slice(pdf,'  private trLabel(', '  private trServiceIndex('),
  slice(pdf,'  private changeTranslationSize(', '  @Builder\n  private trAction('),
  slice(pdf,'  private releaseViewerDocument()', '  private runViewerScript('),
].join('\n')+'}\n')
const defaults={setReaderSidebarMode(){},getPdfTranslationMode:()=> 'auto',getPdfTranslationDelay:()=>800,
  getPdfTranslationMinLength:()=>8,getPdfTranslationWords:()=>false,getPdfTranslationDisplay:()=> 'auto',
  getTranslateService:()=> 'main',getTranslateSourceLang:()=> 'auto',getTranslateTargetLang:()=> 'zh-CN',
  getTranslateFallbackServiceIds:()=>['backup','backup','main']}
const factory=Function('TranslateManager','PreferencesUtil','Date','hilog','DOMAIN','TAG','pasteboard',
  readerCode+';return { Reader, PdfTranslationPolicy }')
const sample={text:'Translation example',selectionPage:2,page:2,selectionId:1,canAnnotate:true,
  viewportW:800,viewportH:700,rect:{top:150,bottom:215,left:100,right:640},menuRect:{top:95,bottom:145,left:100,right:400}}
const tick=()=>new Promise(resolve=>setImmediate(resolve))
function environment(width=800,height=700){
  const calls=[],scripts=[],copied=[],notices=[]
  let now=100,frame=sample
  const {Reader,PdfTranslationPolicy}=factory({translate:(raw,opts)=>new Promise((resolve,reject)=>calls.push({raw,opts,resolve,reject}))},
    defaults,{now:()=>now},{warn(...args){throw Error(args.join(' '))}},1,'test',
    {createData:(_,v)=>v,getSystemPasteboard:()=>({setData:async v=>copied.push(v)})})
  const r=Object.assign(new Reader(),{annotationBridge:{session:null},isActive:true,viewerReady:true,
    trPolicy:new PdfTranslationPolicy(),trSeq:0,trInset:0,trZh:true,trSideSize:360,ui:{control:44},loadToken:1,
    annotationMode:'select',popupMode:'',sidebarMode:'',readerToolbarWidth:width,readerAreaHeight:height,
    highlightColor:'#ffd400',translateEnabled:true,runViewerScript:x=>scripts.push(x),
    runJs:async()=>JSON.stringify(frame),showToastMessage:v=>notices.push(v)})
  r.translationSettingsChanged()
  async function poll(fields={},dt=900){frame={...sample,...fields};now+=dt;await r.pollSelection()}
  return {r,calls,poll,copied,scripts,notices,Policy:PdfTranslationPolicy}
}
for(const action of ['copy','copied','suppress','blocked','annotationMode','popupMode','showAnnotationColorPicker','showReaderThemePicker','annotationPopupVisible']){
  test('same range stays suppressed after '+action,async()=>{
    const {r,poll,calls,copied}=environment()
    await poll()
    const frame={}
    if(['copy','copied','suppress','blocked'].includes(action))frame[action]=action==='copy'?sample.text:true
    else r[action]=action==='annotationMode'?'highlight':action==='popupMode'?'annotation':true
    await poll(frame)
    if(action==='copy')assert.deepEqual(copied,[sample.text])
    if(!Object.hasOwn(frame,action))r[action]=action==='annotationMode'?'select':action==='popupMode'?'':false
    await poll()
    assert.equal(calls.length,0)
    await poll({selectionId:2})
    await poll({selectionId:2})
    assert.equal(calls.length,1)
  })
}
test('release starts a fresh delay even after a long stationary drag, same text can be selected twice',async()=>{
  const {poll,calls}=environment()
  await poll({pointerActive:true})
  await poll({pointerActive:true},3000)
  await poll()
  await poll({},799)
  assert.equal(calls.length,0)
  await poll({},1)
  await poll()
  assert.equal(calls.length,1)
  await poll({text:'',selectionId:2})
  await poll({selectionId:3})
  await poll({selectionId:3})
  assert.equal(calls.length,2)
})
test('manual mode, short words, opt-in single words, blocked manual and off',async()=>{
  const {r,poll,calls}=environment()
  r.trMode='manual'
  await poll();await poll()
  r.popupMode='annotation';await poll({translate:true})
  r.popupMode='';await poll({text:'AI',translate:true})
  assert.equal(calls.length,1)
  r.trMode='auto'
  r.trWords=true
  await poll({text:'AI',selectionId:3})
  await poll({text:'AI',selectionId:3})
  assert.equal(calls.length,2)
  r.translateEnabled=false
  r.translationSettingsChanged()
  await poll({translate:true})
  assert.equal(calls.length,2)
  assert.equal(r.trPanelOpen,false)
})
for(const change of ['new selection','dismiss','tool','new article','inactive','settings']){
  test('late callbacks ignored on '+change,async()=>{
    const {r,calls,poll}=environment()
    await poll({translate:true})
    const pending=calls[0]
    pending.opts.onPartial('first')
    assert.equal(r.trResult,'first')
    if(change==='new selection')await poll({selectionId:2,text:'Another selection'})
    if(change==='dismiss')r.closeTranslation()
    if(change==='tool')r.pauseForAnnotation()
    if(change==='new article'){r.loadToken++;r.releaseViewerDocument()}
    if(change==='inactive')r.isActive=false
    if(change==='settings')r.translationSettingsChanged()
    assert.equal(pending.opts.isCurrent(),false)
    pending.opts.onPartial('stale')
    pending.resolve('stale');await tick()
    assert.notEqual(r.trResult,'stale')
    if(change!=='inactive')assert.equal(r.trPanelOpen,false)
  })
}
test('tool switches during an outstanding bridge read block both manual and automatic translation',async()=>{
  const {r,poll,calls}=environment()
  r.toolCommand=1
  const read=poll({translate:true})
  r.toolCommand+=2
  await read
  await poll()
  await poll()
  assert.equal(calls.length,0)
  await poll({selectionId:2,translate:true})
  assert.equal(calls.length,1)
})
test('retry bypasses cache and service changes invalidate previous responses',async()=>{
  const {r,calls,poll}=environment()
  await poll({translate:true})
  r.runPanelTranslate('backup',true)
  assert.equal(calls[1].opts.force,true)
  calls[1].resolve('new')
  calls[0].reject(Error('old'));await tick()
  assert.equal(r.trResult,'new')
  assert.equal(r.trError,'')
})
test('compact sheet sizes, selection reveal, fold and window changes do not request again',async()=>{
  const {r,poll,calls,scripts}=environment(360)
  await poll({translate:true})
  assert.equal(r.trLayout,'bottom')
  assert.equal(r.trWidth,360)
  assert.ok(scripts.some(x=>x.includes('revealTranslationSelection(1,0.42)')))
  r.changeTranslationSize(-1)
  assert.equal(r.trHeight,560)
  r.changeTranslationSize(1);r.changeTranslationSize(1)
  assert.equal(r.trHeight,52)
  r.changeTranslationSize(-1)
  r.readerToolbarWidth=800;r.placeTranslation()
  assert.equal(r.trLayout,'float')
  assert.ok(r.trPanelY>sample.rect.bottom)
  assert.ok(scripts.at(-1).includes('(1,0)'))
  r.readerToolbarWidth=1100;r.placeTranslation()
  assert.equal(r.trLayout,'side')
  assert.equal(r.trWidth,360)
  assert.equal(calls.length,1)
})
test('placement matrix stays in bounds for phone, tablet, desktop and split screens',async()=>{
  const {r,poll}=environment()
  await poll({translate:true})
  for(const width of [280,320,360,540,600,720,740,768,960,1000,1440]){
    for(const height of [180,340,480,720,1200]){
      for(const preference of ['auto','bottom','side','float']){
        for(const sidebar of ['','outline','marks']){
          await poll({translate:true})
          Object.assign(r,{readerToolbarWidth:width,readerAreaHeight:height,trPreference:preference,sidebarMode:sidebar})
          r.placeTranslation()
          if(sidebar && width < 720) assert.equal(r.trPanelOpen,false)
          else {
            assert.equal(r.trPanelOpen,true)
            if(sidebar && r.trLayout==='bottom'){
              assert.ok(r.trWidth<=width-320)
              assert.equal(r.trPanelX,sidebar==='marks'?0:320)
            }
          }
          assert.ok(r.trPanelX>=0&&r.trPanelX+r.trWidth<=width)
          assert.ok(r.trPanelY>=0&&r.trPanelY+r.trHeight<=height)
          if(r.trLayout==='side')assert.ok(width-r.trWidth-(sidebar?320:0)>=400)
          if(r.trLayout==='float'){
            for(const box of [sample.rect,sample.menuRect])assert.ok(
              r.trPanelX>=box.right*width/800||r.trPanelX+r.trWidth<=box.left*width/800||
              r.trPanelY>=box.bottom*height/700||r.trPanelY+r.trHeight<=box.top*height/700)
          }
        }
      }
    }
  }
})
test('phone marks sheet and translation take turns, never overlay the editor',async()=>{
  const {r,poll,calls}=environment(360)
  r.sidebarMode='marks'
  await poll();await poll()
  assert.equal(calls.length,0)
  await poll({translate:true})
  assert.equal(r.sidebarMode,'')
  assert.equal(r.trPanelOpen,true)
  r.sidebarMode='marks';r.onReaderSidebarChanged()
  assert.equal(r.trPanelOpen,false)
})
test('pinned translation survives annotation with original context and cannot be written to new selection',async()=>{
  const {r,poll,calls}=environment(1280)
  await poll({translate:true})
  calls[0].resolve('done');await tick()
  await poll({blocked:true})
  assert.equal(r.trResult,'done')
  assert.equal(r.trCanAnnotate,false)
  r.startTranslationNote()
  assert.equal(r.trEditing,false)
})
test('a new translation note keeps its original id through editor focus and saves exactly once', async()=>{
  const {r,poll,calls,notices}=environment(360)
  await poll({translate:true})
  calls[0].resolve('译文');await tick()
  r.startTranslationNote()
  assert.equal(r.trDraft,'译文')
  r.trDraft='new "quoted" text'
  r.trHighlight=true
  await poll({text:'',selectionId:2})
  const session={revision:3,flush:async()=>{},saveStatus:()=> 'saved'}
  r.annotationBridge.session=session
  let commands=0
  r.runJs=async script=>{
    assert.equal(script,'window.addTranslationNote(1,'+JSON.stringify(r.trDraft)+',"#ffd400",true)')
    commands++;session.revision++;return '"ok"'
  }
  await Promise.all([r.saveTranslationNote(),r.saveTranslationNote()])
  assert.equal(commands,1)
  assert.equal(r.saveStatus,'saved')
  assert.equal(r.trPanelOpen,false)
  assert.deepEqual(notices,['批注已保存'])
})
test('read-only, truncated, blank and changed selections never write',async()=>{
  for(const mode of ['readOnly','truncated','blank','changed']){
    const {r,poll,calls}=environment()
    r.annotationsReadOnly=mode==='readOnly'
    await poll({translate:true,truncated:mode==='truncated'})
    calls[0].resolve('translated');await tick()
    r.startTranslationNote()
    if(mode==='blank')r.trDraft='  '
    if(mode==='changed')await poll({selectionId:6,text:'new selection'})
    let writes=0
    r.annotationBridge.session={revision:0}
    r.runJs=()=>{writes++}
    await r.saveTranslationNote()
    assert.equal(writes,0)
  }
})
for(const status of ['failed','conflict','pending']){
  test('annotation '+status+' never reports a successful save',async()=>{
    const {r,poll,calls,notices}=environment()
    await poll({translate:true})
    calls[0].resolve('translated');await tick()
    r.startTranslationNote()
    const session={revision:0,flush:async()=>{},saveStatus:()=>status}
    r.annotationBridge.session=session
    r.runJs=async()=>{session.revision++;return 'ok'}
    await r.saveTranslationNote()
    assert.equal(r.saveStatus,status)
    assert.ok(!notices.includes('批注已保存'))
  })
}
