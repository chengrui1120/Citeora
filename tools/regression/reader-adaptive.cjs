// Node 22.13+. Exercise the local PDF.js handlers with a minimal viewer surface.
const test = require('node:test')
const assert = require('node:assert/strict')
const vm = require('node:vm')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const load = path => readFileSync(join(__dirname, '../../entry/src/main', path), 'utf8')
const html = load('resources/rawfile/pdfjs/pdf_viewer.html')
const source = load('ets/components/PdfReaderView.ets')
function part(a,b,text=html){
  const start = text.indexOf(a)
  const end = text.indexOf(b,start+a.length)
  assert.ok(start>=0 && end>start,a)
  return text.slice(start,end)
}

function viewer(){
  const events = {}
  const pen = {style:{},parentNode:{removeChild(){}}}
  const layer = {
    addEventListener(name, fn) { events[name]=fn }, dataset:{page:'1'},
    setPointerCapture(){}, getBoundingClientRect:()=>({left:0,top:0,width:100,height:100}),
    appendChild(){}
  }
  const captured = {page:1,positions:[{pageIndex:0,rects:[[1,1,20,20]]}],text:'real range'}
  const context = vm.createContext({
    window:{getSelection:()=>({removeAllRanges(){},toString:()=>captured.text})},
    annotations:[], annotationsReadOnly:false, annotationColor:'#abc123',annotationTool:'select',
    activeInkPen:null,fingerPan:null,penEraser:null,pinchGesture:null,interaction:null,
    pendingTextSelection:captured,selectionPointerActive:false,pendingAnnotationMode:null,
    isDarkTheme:false, captureTextSelection:()=>captured,clearSelectionPreviews(){},
    quickActions:{addEventListener(name,fn){events[name]=fn}},
    hideSelectionColorMenu(){},cancelAnnotationInteractionForPinch(){},updateEdgeZones(){},
    renderAllAnnotations(){},rememberHistory(){},markAnnotationsChanged(){},nextAnnotationId:()=>1,
    clamp:(n,a,b)=>Math.max(a,Math.min(b,n)),penRecentlyActive:()=>false,
    createInkSvg:()=>pen,updateInkPreview(){},viewportHost:{scrollBy(p){events.pan=p}},
    eraseInkAtPoint(){events.erased=true}
  })
  vm.runInContext([
    part('    window.setAnnotationTool =','    window.setReaderTheme ='),
    part('    function normalizedPoint(', '    // Navigate to a PDF destination'),
    part('    function applyPendingTextHighlight()', '    function bindTextSelectionEvents('),
    part("    quickActions.addEventListener('pointerdown'", "    document.addEventListener('copy'")
  ].join('\n'),context)
  context.bindAnnotationEvents(layer)
  const send = (type,id=1,device='pen',params={})=>events[type]({
    button:0,buttons:1,clientX:10,clientY:30,pointerType:device,pointerId:id,isPrimary:true,preventDefault(){},...params
  })
  return {context,send,events,api:context.window}
}

test('PDF controller parses as a complete script',()=>{
  new vm.Script(part('    pdfjsLib.GlobalWorkerOptions','  </script>'))
})
for(const mode of ['textHighlight','underline']){
  test('one-shot '+mode+' consumes one selection and stays in reading mode',()=>{
    const {context,events}=viewer()
    events.click({target:{dataset:{action:mode}}})
    assert.deepEqual(context.annotations.map(a=>a.type),[mode])
    assert.equal(context.annotationTool,'select')
    assert.equal(context.pendingTextSelection,null)
  })
}
test('read-only selections permit copy and translate, never write',()=>{
  const {context,events}=viewer()
  context.annotationsReadOnly=true
  for(const action of ['copy','translate','underline','textHighlight','note'])events.click({target:{dataset:{action}}})
  assert.equal(context.annotations.length,0)
  assert.equal(context.copyRequest,'real range')
  assert.equal(context.translateRequest,'real range')
})
test('entering continuous mode or switching a color cannot consume an old range',()=>{
  const {api,context}=viewer()
  api.setAnnotationTool('underline','#ffeebb')
  api.setToolColor('#112233')
  assert.equal(context.annotationTool,'underline')
  assert.equal(context.pendingTextSelection,null)
  assert.equal(context.annotations.length,0)
  assert.equal(context.annotationColor,'#112233')
})
test('pen-only drawing uses fingers to pan and keeps the active stroke intact on unrelated cancels',()=>{
  const {api,context,send,events}=viewer()
  api.setInkSettings(true,8,0.65)
  api.setAnnotationTool('ink')
  send('pointerdown',1,'touch')
  send('pointermove',1,'touch',{clientY:50})
  send('pointerup',1,'touch')
  assert.equal(events.pan.top,-20)
  assert.equal(context.annotations.length,0)
  send('pointerdown',3)
  send('pointercancel',1,'touch')
  send('pointerup',3,'pen',{clientX:90})
  assert.equal(context.annotations.length,1)
  assert.equal(context.annotations[0].strokeWidth,8)
  assert.equal(context.annotations[0].opacity,0.65)
  assert.equal(context.annotations[0].points[1].x,0.9)
})
test('hardware and on-screen eraser use the same stroke hit testing',()=>{
  for(const [tool,device,button,buttons] of [['ink','pen',5,32],['eraser','mouse',0,1]]){
    const {api,send,events,context}=viewer()
    api.setAnnotationTool(tool)
    send('pointerdown',1,device,{button,buttons})
    assert.equal(events.erased,true)
    assert.equal(context.interaction,null)
  }
})
test('empty new note on Close leaves no unintentional annotation, existing note remains',()=>{
  for(const isNew of [true,false]){
    const ctx=vm.createContext({
      activeNoteId:'n',noteEditorIsNew:isNew,noteEditorText:{value:''},noteEditor:{},undoStack:['[]'],
      annotations:[{id:'n',text:''}],noteEditorOriginalText:'',snapshotAnnotations:()=> '[]',
      markAnnotationsChanged(){},renderAllAnnotations(){}
    })
    vm.runInContext(part('    function annotationById(', '    function placeNoteEditor('),ctx)
    ctx.closeNoteEditor(true)
    assert.equal(ctx.annotations.length,isNew?0:1)
    assert.equal(ctx.noteEditor.hidden,true)
  }
})
test('annotation navigation resolves PDF positions in preference to historical page metadata',()=>{
  const ctx=vm.createContext({})
  vm.runInContext(part('    function markPage(', '    var markJump'),ctx)
  assert.equal(ctx.markPage({page:8,position:{pageIndex:2}}),3)
  assert.equal(ctx.markPage({positions:[{pageIndex:0},{pageIndex:3}]}),1)
  assert.equal(ctx.markPage({page:4}),4)
})
test('storage failure, pending save and concurrent changes have distinct visible states',async()=>{
  const db={savePdfAnnotationsJson:async()=>{throw Error('offline')},queryPdfAnnotationSnapshot:async()=>null}
  const Session=Function('DBHelper','PdfAnnotationSnapshot','hilog','DOMAIN','TAG',
    stripTypeScriptTypes(part('class ReaderAnnotationSession','/** The local viewer',source))+';return ReaderAnnotationSession')(
      db,class {},{error(){}},0,'test')
  const session=new Session(7,null)
  assert.equal(session.saveStatus(),'saved')
  session.json='[1]'
  assert.equal(session.saveStatus(),'pending')
  await session.flush()
  assert.equal(session.saveStatus(),'failed')
  db.savePdfAnnotationsJson=async()=>({annotationsJson:session.json})
  await session.flush()
  assert.equal(session.saveStatus(),'saved')
  session.json='[2]'
  db.savePdfAnnotationsJson=async()=>null
  await session.flush()
  assert.equal(session.saveStatus(),'conflict')
})

function searchReader(){
  const calls=[], pending=[],timers=new Map()
  let next=0
  const Reader=Function('setTimeout','clearTimeout',stripTypeScriptTypes('class Reader {\n'+
    part('  private cancelSearchRequests()', '  private onSearchFocusRequested()', source)+
    part('  private pdfSearchTimerId:', '  aboutToDisappear()', source)+
    part('  private normalizeJavaScriptResult(','  private changeZoom(',source)+'\n}')+';return Reader')(
      fn=>{timers.set(++next,fn);return next},id=>timers.delete(id))
  const reader=Object.assign(new Reader(),{
    viewerReady:true,pdfSearchActive:true,pdfSearchTotal:3,pdfSearchCurrent:1,
    controller:{runJavaScript:cmd=>{
      calls.push(cmd)
      return cmd==='window.clearFindText()' ? Promise.resolve('') :
        new Promise((resolve,reject)=>pending.push({resolve,reject}))
    }}
  })
  return {reader,calls,pending,timers}
}
test('closing PDF search cancels its delay, including a callback already dispatched',async()=>{
  const {reader,calls,timers}=searchReader()
  reader.queuePdfSearch('test')
  const late=timers.get(reader.pdfSearchTimerId)
  await reader.clearPdfSearch()
  assert.equal(timers.size,0)
  late()
  assert.deepEqual(calls,['window.clearFindText()'])
  assert.equal(reader.pdfSearchTotal,0)
})
test('late result navigation never replaces the newest hit or a closed search',async()=>{
  const {reader,pending}=searchReader()
  const next=reader.findNext(), prev=reader.findPrev()
  pending[1].resolve('{"current":1}')
  await prev
  pending[0].resolve('{"current":2}')
  await next
  assert.equal(reader.pdfSearchCurrent,1)
  const old=reader.findNext()
  await reader.clearPdfSearch()
  pending[2].resolve('{"current":3}')
  await old
  assert.equal(reader.pdfSearchCurrent,0)
})
test('a rejected older search cannot clear fresh results after changing the query',async()=>{
  const {reader,pending}=searchReader()
  const old=reader.performPdfSearch('old')
  const fresh=reader.performPdfSearch('new')
  pending[1].resolve('{"current":1,"total":8}')
  await fresh
  pending[0].reject(Error('late'))
  await old
  assert.equal(reader.pdfSearchTotal,8)
  assert.equal(reader.pdfSearchCurrent,1)
})
