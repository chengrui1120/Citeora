// Exercise the shipped viewer without a browser. Count page work, not elapsed time.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const vm = require('node:vm')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const source = name => readFileSync(join(__dirname, '../../entry/src/main/resources/rawfile/pdfjs', name), 'utf8')
const html = source('pdf_viewer.html')
const selection = Function('window', source('pdf_selection_engine.js') + '\nreturn window.CiteoraPdfSelection')({})
function part(from, to) {
  const a = html.indexOf('    ' + from)
  const b = html.indexOf('    ' + to, a + 1)
  assert.ok(a >= 0 && b > a, from)
  return html.slice(a, b)
}
const viewer = [
  part('function markAnnotationsChanged(', 'var undoStack'),
  part('function snapshotAnnotations()', 'function closeNoteEditor('),
  part('function updateShellToolState(', 'function clearSelectionPreviews('),
  part('function releaseDistantPages(', 'function observePageShells('),
  part('window.setAnnotationTool =', 'window.setReaderTheme ='),
  part('var originalLegacySnapshot', 'function translationAnchor('),
  part('window.findAnnotationAtPoint =', 'window.captureCurrentSelection ='),
  part('window.selectAnnotationById =', 'window.setSelectionColor =')
].join('\n')

function element() {
  return {
    style: {}, dataset: {}, children: [], events: {}, clears: 0,
    addEventListener(k, fn) { (this.events[k] ??= []).push(fn) },
    removeEventListener(k, fn) { this.events[k] = this.events[k].filter(f => f !== fn) },
    setPointerCapture() {},
    appendChild(child) { this.children.push(child) },
    set innerHTML(_) { this.clears++; this.children = [] },
    querySelector() { return null },
    getBoundingClientRect() { return { left:10, top:10, width:20, height:10, right:30, bottom:20 } }
  }
}
function fixture(pages = 4) {
  const rectangles = { convertToPdfPoint:(x,y)=>[x,y], convertToViewportPoint:(x,y)=>[x,y] }
  const shells = Array.from({length: pages}, (_, i) => {
    const layer = element()
    const shell = {
      layer, dataset:{page:String(i + 1)}, clientWidth:100, clientHeight:100,
      querySelector: q => q === '.annotation-layer' ? layer : element(),
      getBoundingClientRect: () => ({left:0,top:i * 4000, bottom:i * 4000 + 100,width:100,height:100})
    }
    if (i < 3) {
      shell.dataset.renderedEpoch = '2'
      shell._citeoraTextModel = {viewport:rectangles}
    }
    return shell
  })
  const changes = []
  const window = {matchMedia:()=>({matches:false}), CiteoraAnnotations:{
    changed:(session,rev,data)=>changes.push({session,rev,data:JSON.parse(data)}), selectionCleared(){}
  }}
  const context = vm.createContext({
    window, pagesHost:{
      querySelectorAll:q => q === '.page-shell' ? shells :
        shells.filter(s=>s.dataset.renderedEpoch || s.dataset.annotationMounted),
      querySelector:q=>shells[Number(q.match(/data-page="(\d+)"/)[1])-1]
    }, document:{createElement:element}, documentHandle:{}, renderEpoch:2,
    viewportHost:{clientHeight:300,getBoundingClientRect:()=>({top:0,bottom:300})},
    pageTextModel:p=>p._citeoraTextModel, CiteoraPdfSelection:selection,
    annotationTool:'select', activeNoteId:'', editingAnnotationId:'', contextMenuAnnotationId:'',
    sidebarMode:'', colorWithAlpha:color=>color, clamp:(v,a,b)=>Math.min(b,Math.max(a,v)),
    hideSelectionColorMenu(){},cancelAnnotationInteractionForPinch(){},updateEdgeZones(){}
  })
  vm.runInContext(viewer, context)
  return {context, api:window, shells, layers:shells.map(s=>s.layer), changes}
}
const area = (id,page) => ({type:'area',id,page,x:.1,y:.1,w:.2,h:.1,color:'red'})
const point = pageIndex => ({pageIndex, rects:[[10,10,30,20]]})

test('one local edit avoids rebuilding other pages and switching tools preserves the nodes', () => {
  const {context,api,shells,layers,changes} = fixture(500)
  const list = Array.from({length:800}, (_,i)=>area(i,i%500+1))
  api.loadAnnotations(list, 2, 0)
  const other = layers[1].children[0]
  assert.equal(layers[0].children.length,2)
  assert.equal(layers[499].clears,0)
  const index = context.annotationForPage(1)
  api.setAnnotationTool('area','#ffff00')
  assert.equal(layers[0].clears,1)
  assert.match(shells[1].className,/tool-area/)
  let snapshots = 0
  const snapshot = context.snapshotAnnotations
  context.snapshotAnnotations = () => { snapshots++; return snapshot() }
  api.updateAnnotationColor(0,'blue')
  api.updateAnnotationStyle(0,'strokeWidth',4)
  assert.equal(snapshots,3) // initial undo plus both actual bridge exports
  assert.equal(changes.length,2)
  assert.equal(changes[1].data[0].strokeWidth,4)
  assert.equal(context.annotationForPage(1),index)
  assert.equal(layers[1].children[0],other)
  assert.equal(layers[0].clears,3)
  assert.ok(layers.slice(3).every(l=>l.clears===0))
  api.undoAnnotation()
  assert.equal(context.annotationById(0).color,'blue')
  assert.equal(context.annotationById(0).strokeWidth,undefined)
})

test('multi-page positions deduplicate per page and survive removal, undo, redo and reload', () => {
  const {context,api,layers} = fixture()
  api.loadAnnotations([{type:'underline',id:0,page:2,positions:[point(0),point(0),point(2)]}],1,0)
  assert.deepEqual(layers.map(l=>l.children.length),[1,0,1,0])
  api.updateAnnotationColor(0,'#123456')
  assert.deepEqual(layers.map(l=>l.clears),[2,1,2,0])
  assert.equal(JSON.parse(api.findAnnotationAtPoint(1,15,12)).annotationId,0)
  api.deleteAnnotationById(0)
  assert.equal(api.findAnnotationAtPoint(1,15,12),'null')
  api.undoAnnotation()
  assert.equal(context.annotationForPage(3)[0].color,'#123456')
  api.redoAnnotation()
  assert.equal(context.annotationById(0),null)
  api.loadAnnotations([area('x"]',2)],2,0)
  assert.equal(JSON.parse(api.findAnnotationAtPoint(2,15,12)).annotationId,'x"]')
  context.annotations.push(area(0,3))
  context.markAnnotationsChanged()
  context.renderAllAnnotations(context.annotations[1])
  assert.equal(context.annotationById(0).page,3)
  assert.equal(layers[2].children.length,1)
})

test('recycled annotations stay unmounted until a new model is ready and legacy geometry survives', () => {
  const {context,api,shells,layers} = fixture()
  const legacy = {type:'textHighlight',id:'a',page:2,rects:[{x:.1,y:.1,w:.2,h:.1}]}
  const raw = JSON.stringify([legacy])
  api.loadAnnotations([legacy],1,0)
  assert.equal(api.exportAnnotations(),raw)
  context.releaseDistantPages(2)
  assert.equal(layers[1].children.length,0)
  api.updateAnnotationColor('a','blue')
  assert.equal(layers[1].children.length,0)
  shells[1]._citeoraTextModel = shells[0]._citeoraTextModel
  context.renderAnnotations(shells[1])
  assert.equal(layers[1].children[0].style.backgroundColor,'blue')
  api.undoAnnotation()
  assert.equal(api.exportAnnotations(),raw)
})

test('area drag moves the same element, commits once and ignores callbacks after undo', () => {
  const {api,layers,changes} = fixture()
  api.loadAnnotations([area(0,1)],3,0)
  api.selectAnnotationById(0)
  const layer = layers[0], node = layer.children[0]
  const event = {pointerId:1,button:0,clientX:10,clientY:10,target:{classList:{contains:()=>false}},
    preventDefault(){},stopPropagation(){},stopImmediatePropagation(){}}
  node.events.pointerdown[0](event)
  for (let i=1;i<=10;i++) layer.events.pointermove[0]({...event,clientX:10+i})
  assert.equal(layer.children[0],node)
  assert.equal(node.style.left,'20%')
  assert.equal(changes.length,0)
  layer.events.lostpointercapture[0](event)
  assert.equal(changes.length,1)
  assert.equal(changes[0].data[0].x,.2)
  node.events.pointerdown[0](event)
  api.undoAnnotation()
  layer.events.pointermove[0]({...event,clientX:60})
  layer.events.pointerup[0](event)
  assert.equal(changes.length,2)
  assert.equal(JSON.parse(api.exportAnnotations())[0].x,.1)
  assert.equal(api.undoAnnotation(),'empty')
})
