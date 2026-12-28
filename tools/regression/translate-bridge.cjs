// Exercise the viewer's actual JS handlers, selection polling and annotation journal.
const test = require('node:test')
const assert = require('node:assert/strict')
const vm = require('node:vm')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const html = readFileSync(join(__dirname, '../../entry/src/main/resources/rawfile/pdfjs/pdf_viewer.html'), 'utf8')
const controller = new vm.Script(html.split('<script>').pop().split('</script>')[0])

function viewer() {
  function element(opts = {}) {
    const events = {}
    return Object.assign({
      style:{setProperty(){}}, classList:{toggle(){},remove(){}}, hidden:true,
      addEventListener(name, fn) { (events[name] ??= []).push(fn) },
      send(name, event) { for(const cb of events[name] || []) cb(event) },
      querySelectorAll:()=>[], contains:()=>false
    }, opts)
  }
  const nodes = {}
  const document = element({documentElement:element(),getElementById:id=>nodes[id]??=element()})
  const page = element({clientWidth:400,clientHeight:800,getBoundingClientRect:()=>({top:0})})
  const text = element({nodeType:1,closest:s=>s==='.text-layer'?text:null})
  const range = {left:44,top:480,right:308,bottom:502,width:264,height:22}
  const sel = {
    anchorNode:text, focusNode:text, anchorOffset:5, focusOffset:30, rangeCount:1, isCollapsed:false,
    getRangeAt:()=>({getBoundingClientRect:()=>range}),
    raw:'Selection for translation', toString(){return this.raw},
    removeAllRanges(){this.rangeCount=0;this.isCollapsed=true}
  }
  const buttons = ['copy','translate','note','underline','textHighlight'].map(action=>({dataset:{action}}))
  const menu = document.getElementById('selection-actions')
  Object.assign(menu, {
    querySelector:()=>buttons[1],querySelectorAll:()=>buttons,
    getBoundingClientRect:()=>({top:420,bottom:466,left:12,right:324,width:312,height:46})
  })
  Object.assign(document.getElementById('pages'), {contains:e=>e===text,querySelector:()=>page})
  const viewport = document.getElementById('viewport')
  Object.assign(viewport, {clientHeight:600,scrollTop:0,scrollBy({top}){this.scrollTop+=top}})
  const original = [{id:'n',page:1,x:0.3,y:0.4,type:'note',text:'existing'}]
  const writes = []
  const capture = () => ({
    page:3,text:sel.raw,anchor:{pageIndex:2,offset:4},head:{pageIndex:3,offset:7},
    ranges:[{page:3,rects:[range]}],
    positions:[{pageIndex:2,rects:[[10,20,30,40]]},{pageIndex:3,rects:[[50,60,70,80]]}]
  })
  const api = element({
    document, Node:{ELEMENT_NODE:1}, pdfjsLib:{GlobalWorkerOptions:{}},
    innerWidth:400,innerHeight:600,getSelection:()=>sel,matchMedia:()=>({matches:false}),
    CiteoraPdfSelection:{captureSelection:capture}, CiteoraAnnotations:{changed(...args){writes.push(args)}},
    cancelAnimationFrame(){},requestAnimationFrame(){return 1},setTimeout,clearTimeout
  })
  api.window = api
  controller.runInNewContext(api)
  api.documentHandle = {numPages:9}
  api.loadAnnotations(original.slice(),7,11,false)
  api.setTranslationEnabled(true)
  const click = action=>menu.send('click',{target:buttons.find(x=>x.dataset.action===action)})
  const poll = ()=>JSON.parse(api.getSelectionText())
  const save = (id,highlight=true,note='译文')=>api.addTranslationNote(id,note,'#FFAA44',highlight)
  return {api,menu,buttons,click,poll,sel,save,viewport,writes,original,document,text,capture}
}

test('translation availability updates the visible toolbar immediately and rejects disabled requests',()=>{
  const {api,buttons,click,poll,capture} = viewer()
  api.showSelectionActions(capture())
  assert.equal(buttons[1].hidden,false)
  assert.equal(poll().menuRect.bottom,466)
  click('translate')
  api.setTranslationEnabled(false)
  assert.equal(buttons[1].hidden,true)
  assert.equal(poll().translate,false)
  api.showSelectionActions(capture())
  assert.equal(buttons[0].hidden,false)
  api.setTranslationEnabled(true)
  assert.equal(buttons[1].hidden,false)
  click('translate')
  assert.equal(poll().translate,true)
  assert.equal(poll().translate,false)
})

test('copy is consumed once, suppresses this range only and explicit translation can override it',()=>{
  const {click,poll,sel,document} = viewer()
  const id=poll().selectionId
  click('copy')
  assert.equal(poll().copy,sel.raw)
  assert.equal(poll().copy,'')
  assert.equal(poll().copied,true)
  assert.equal(poll().suppress,true)
  click('translate')
  assert.equal(poll().translate,true)
  assert.equal(poll().copied,false)
  let copied
  document.send('copy',{clipboardData:{setData:(_,value)=>copied=value},preventDefault(){}})
  assert.equal(copied,sel.raw)
  assert.equal(poll().suppress,true)
  sel.removeAllRanges()
  document.send('selectionchange')
  sel.rangeCount=1;sel.isCollapsed=false
  assert.notEqual(poll().selectionId,id)
  assert.equal(poll().suppress,false)
})

test('drag, cancel, annotation mode, editor and annotation context menu take precedence',()=>{
  const {api,poll,document,click,text,save} = viewer()
  document.send('pointerdown',{button:0,target:text})
  api.selectionPointerActive=true
  assert.equal(poll().pointerActive,true)
  assert.equal(poll().canAnnotate,false)
  document.send('pointercancel')
  assert.equal(poll().suppress,true)
  click('translate')
  api.activeNoteId='n'
  const blocked=poll()
  assert.equal(blocked.translate,false)
  assert.equal(blocked.blocked,true)
  assert.equal(save(blocked.selectionId),'busy')
  api.activeNoteId=''
  api.editingAnnotationId='n'
  assert.equal(poll().blocked,true)
  api.editingAnnotationId=''
  api.annotationContextMenu.hidden=false
  assert.equal(poll().blocked,true)
  api.annotationContextMenu.hidden=true
  for(const tool of ['ink','note','highlight','underline','eraser']){
    api.annotationTool=tool
    assert.equal(poll().blocked,true)
  }
  api.annotationTool='select'
  assert.equal(poll().suppress,true)
})

test('short words work, non-PDF selection is excluded, long text never splits a surrogate pair',()=>{
  const {sel,click,poll,save} = viewer()
  sel.raw='AI'
  click('translate')
  assert.equal(poll().translate,true)
  sel.anchorOffset++
  sel.raw='x'.repeat(2999)+'😀!'
  click('translate')
  const info=poll()
  assert.equal(info.translate,true)
  assert.equal(info.truncated,true)
  assert.equal(info.text,'x'.repeat(2999))
  assert.equal(info.canAnnotate,false)
  assert.equal(save(info.selectionId),'stale')
  sel.anchorNode={nodeType:1,closest:()=>null}
  assert.equal(poll().text,'')
})

test('translate and annotate guards include selection identity, not just the selected text',()=>{
  const {sel,click,poll,save,api} = viewer()
  const id=poll().selectionId
  click('translate')
  sel.anchorOffset++
  assert.equal(poll().translate,false)
  assert.equal(save(id),'stale')
  const current=poll().selectionId
  api.annotationSession++
  assert.equal(save(current),'stale')
  api.annotationSession--
  api.documentHandle={}
  assert.equal(save(current),'stale')
  assert.equal(api.annotationRevision,11)
})

test('an old menu cannot act on a new range, and a one-shot highlight consumes its anchor',()=>{
  const {api,click,sel,capture,poll,save}=viewer()
  api.showSelectionActions(capture())
  sel.focusOffset++
  click('underline')
  assert.equal(api.annotationRevision,11)
  const id=poll().selectionId
  api.showSelectionActions(capture())
  click('textHighlight')
  assert.equal(api.annotationRevision,12)
  assert.equal(save(id),'stale')
  assert.equal(api.annotationRevision,12)
})

test('context menu suppression persists until an explicit command or a different range',()=>{
  const {api,poll,click,capture,document,text}=viewer()
  api.showSelectionActions(capture())
  document.send('contextmenu',{target:text,preventDefault(){}})
  assert.equal(poll().suppress,true)
  assert.equal(poll().copied,false)
  click('translate')
  const explicit=poll()
  assert.equal(explicit.suppress,false)
  assert.equal(explicit.translate,true)
})

test('read-only, blank and disabled saves leave the journal untouched',()=>{
  const {api,save,poll,writes} = viewer()
  const id=poll().selectionId
  assert.equal(save(id,false,'  '),'empty')
  api.annotationsReadOnly=true
  assert.equal(save(id),'readonly')
  assert.equal(poll().canAnnotate,false)
  api.annotationsReadOnly=false
  api.setTranslationEnabled(false)
  assert.equal(save(id),'stale')
  assert.equal(writes.length,0)
  assert.equal(api.undoAnnotation(),'empty')
})

for(const highlight of [true,false]){
  test('native editor blur preserves source, atomic undo and reload with highlight '+highlight,()=>{
    const {api,save,poll,sel,writes,original} = viewer()
    const info=poll()
    assert.equal(info.selectionPage,3)
    sel.removeAllRanges()
    assert.equal(poll().text,'')
    assert.equal(save(info.selectionId,highlight),'ok')
    assert.equal(save(info.selectionId,highlight),'stale')
    assert.equal(writes.length,1)
    const [session,rev,json]=writes[0]
    assert.equal(session,7)
    assert.equal(rev,12)
    const items=JSON.parse(json)
    assert.equal(items.length,highlight?3:2)
    const note=items.at(-1)
    assert.equal(note.page,3)
    assert.equal(note.text,'译文')
    assert.equal(note.quote,sel.raw)
    assert.equal(note.selection.head.pageIndex,3)
    assert.equal(note.x,308/400)
    assert.equal(note.color,'#ffaa44')
    if(highlight)assert.equal(items[1].positions.length,2)
    assert.equal(api.undoAnnotation(),'ok')
    assert.deepEqual(JSON.parse(api.exportAnnotations()),original)
    assert.equal(api.redoAnnotation(),'ok')
    assert.equal(api.exportAnnotations(),json)
    api.loadAnnotations(items,8,0,false)
    assert.equal(api.exportAnnotations(),json)
  })
}

test('phone panel reveals the selection, respects stale ids and releases the extra end padding',()=>{
  const {api,poll,viewport,save,sel} = viewer()
  const id=poll().selectionId
  api.revealTranslationSelection(id+1,.45)
  assert.equal(viewport.scrollTop,0)
  api.revealTranslationSelection(id,.45)
  assert.equal(viewport.scrollTop,184)
  assert.equal(viewport.style.paddingBottom,'288px')
  sel.removeAllRanges()
  poll()
  api.revealTranslationSelection(id,0)
  assert.equal(viewport.style.paddingBottom,'')
  assert.equal(save(id),'ok')
})
