'use strict'
// node --test tools/regression/reader-load.cjs
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes: strip} = require('node:module')
const read = path => readFileSync(join(__dirname, '../../entry/src/main', path), 'utf8').replaceAll('\r','')
const html = read('resources/rawfile/pdfjs/pdf_viewer.html')
const source = read('ets/components/PdfReaderView.ets')
function part(s, from, to) {
  const a = s.indexOf(from), b = s.indexOf(to, a+1)
  assert.ok(a >= 0 && b > a, from)
  return s.slice(a,b)
}
const noop = () => {}
function evaluate(src, env) {
  return Function(...Object.keys(env), src)(...Object.values(env))
}
function fixture() {
  const stat = {isFile:()=>true, size:740000, ino:12n, mtimeNs:10000000000000001n, ctimeNs:42n, mtime:2, ctime:1}
  const row = {id:'p1',itemId:12,fileSize:stat.size,fileName:'paper.pdf',isPrimary:true,createdTime:9,promotionDigest:'test'}
  const bytes = Buffer.alloc(stat.size).map((_,i)=>i%251)
  const state = {reads:0,closes:0,position:0,external:false,epoch:2,errors:[],calls:[],timers:[],parsed:[]}
  const fs = {
    OpenMode:{READ_ONLY:0},
    statSync:()=>stat, lstatSync:()=>stat,
    openSync:()=>{state.position=0;return {fd:9}},
    closeSync:()=>{state.closes++},
    async read(fd,buffer) {
      state.reads++
      const n = bytes.copy(Buffer.from(buffer),0,state.position,state.position+(state.short?64*1024:buffer.byteLength))
      state.position+=n
      return n
    }
  }
  const env = {fs,StorageService:{isExternalStorage:()=>state.external},
    PdfTextCache:{epoch:()=>state.epoch,matches:async(_,id,epoch,stamp)=>stamp===state.stamp},
    util:{Base64Helper:class {async encodeToString(b){return Buffer.from(b).toString('base64')}}},
    hilog:{info:noop,warn:noop,error:(_,__,msg)=>state.errors.push(msg)},DOMAIN:0,TAG:'test',
    I18nUtil:{getString:()=>''},$r:()=>({id:0}),
    setTimeout:(fn,ms)=>{state.timers.push(ms);if(ms<1000)queueMicrotask(fn);return 1},clearTimeout:noop}
  const {Reader,Cache} = evaluate(strip(
    part(source,'const PDF_TRANSFER_CHUNK_SIZE:', 'const PDF_TOOLBAR_COMPACT_WIDTH:')+
    'class Reader {'+part(source,'  private async sendPdfToViewer(', '  private async pollTextCache(')+'}\n')+
    'return {Reader,Cache:ReaderPdfChunks}',env)
  const path = '/app/Storage/p1/paper.pdf'
  const key = () => Cache.identity(row,12,2,path,'/app',stat.size,9)
  async function open(opts={}) {
    const bridge = {session:{id:27,json:'[]',readOnly:false,revision:1,cacheEpoch:2,attachmentId:'p1',saveStatus:()=> 'saved'}}
    const reader = Object.assign(new Reader(),{activeTransferToken:0,transferSequence:0,loadToken:1,
      isActive:true,layerRegistered:true,loadedArticleId:12,pdfPath:path,pdfFileSize:stat.size,
      transferAttachment:row,annotationBridge:bridge,transferRetryTimer:-1,transferRetryUsed:false,
      waitForViewerScript:async()=>true,getUIContext:()=>({getHostContext:()=>({filesDir:'/app'})}),
      normalizeJavaScriptResult:x=>x,readerThemeScript:()=> 'void 0',activeReaderTheme:noop,
      viewMode:'continuous',zoomScale:1,fitMode:'width',currentPage:2,sidebarMode:'',highlightColor:'#fff',
      updateTranslationEntry:noop,restorePanel:noop,pollTextCache:noop,
      controller:{runJavaScript:async code=>state.calls.push(code)}})
    const scope = {window:{configureReader:noop,setViewerMessages:noop,setSelectionColor:noop,
      setAnnotationTool:noop,loadAnnotations:noop},location:{href:'viewer'}}
    const page = scope.window
    const bytesIn = evaluate('let transferBytes,transferOffset,transferChunkIndex,currentPage,annotationTool,'+
      'selectedAnnotationId,pendingTextSelection,selectionPointerActive,interaction;\n'+
      part(html,'    window.beginPdfTransfer =','    window.finishPdfTransfer =')+
      'return ()=>transferBytes',{...scope,releasePdfResources:noop,searchState:{},viewerMessages:{},
        hideSelectionColorMenu:noop,statusHost:{style:{}},cancelSelectionFrame:noop,clearSelectionPreviews:noop})
    page.getSelection=()=>null
    page.finishPdfTransfer=signal=>{
      state.parsed.push(Buffer.from(bytesIn()))
      page.__pdfReady=!opts.fail
      page.documentHandle={numPages:opts.count??42}
      page.currentPage=Math.min(reader.currentPage,page.documentHandle.numPages)
      page.__pdfParseError=opts.fail?'parse error':null
      if(!opts.noProxy)bridge.onDocumentReady(27,signal)
    }
    if(opts.batchFailure){
      page.appendPdfChunkBatch=(i,parts)=>{
        if(opts.batchFailure==='partial')page.appendPdfChunk(i,parts[0])
        throw Error('bridge rejected batch')
      }
    }
    reader.runJs=async script=>{
      state.calls.push(script)
      const out=evaluate('return eval(code)',{...scope,code:script})
      if(opts.replace&&script.includes('appendPdfChunkBatch'))stat.ino++
      if(opts.cancel&&script.includes('appendPdfChunkBatch'))reader.loadToken++
      return out
    }
    await reader.sendPdfToViewer()
    return reader
  }
  return {Cache,key,row,stat,fs,state,open,bytes}
}

test('jump supersedes queued fit/zoom at the requested page and avoids walking unloaded placeholders',async()=>{
  const window={IntersectionObserver:class{}}
  const repainted=[],nearby=[]
  const pagesHost={querySelector(selector){return {page:Number(selector.match(/"(\d+)"/)[1]),scrollIntoView:noop}}}
  const controls=evaluate('let currentPage=7, pendingZoomAnchor={page:7}, documentRenderTimer=1,scrollTimer=0;'+
    part(html,'    function ensureNearbyPagesRendered(', '    function releaseDistantPages(')+
    part(html,'    window.renderPage = async function', '    window.setZoom = function')+
    'return {anchor:()=>pendingZoomAnchor,paint:()=>currentPage}',
    {window,documentHandle:{numPages:12},pagesHost,clamp:x=>x,showPageIndicator:noop,
     renderEpoch:5,priorityEpoch:-1,viewMode:'spread',updateSidebarHighlights:noop,
     renderDocument:async()=>repainted.push(controls.paint()),
     renderPageShell:async s=>nearby.push(s.page)})
  assert.equal(await window.renderPage(1),'1')
  assert.equal(controls.anchor(),null)
  assert.deepEqual(repainted,[1])
  assert.deepEqual(nearby,[])
  assert.doesNotMatch(part(html,'#viewport {','#pages {'),/scroll-behavior:\s*smooth/)
})

test('visible pages skip the idle queue while offscreen prefetch is cancelled on exit, drag and document change',async()=>{
  const pages=[1,2,3].map(i=>({i,dataset:{}})),timers=[],callbacks=[],painted=[]
  class Observer {
    constructor(callback){callbacks.push(callback)}
    observe(){}
    disconnect(){}
  }
  const env={window:{IntersectionObserver:Observer},IntersectionObserver:Observer,viewportHost:{},
    pagesHost:{querySelectorAll:()=>pages},documentHandle:{},setTimeout:fn=>timers.push(fn),
    clearTimeout:noop,renderPageShell:async shell=>painted.push(shell.i)}
  const reader=evaluate('let pageObserver,prefetchObserver,prefetchTimer,renderEpoch=7,selectionPointerActive=false,'+
    'interaction=null,pinchGesture=null,documentRenderTimer=0;'+part(html,'    function disconnectPageObserver()', '    function ensureNearbyPagesRendered(')+
    part(html,'    function observePageShells(', '    function scheduleDocumentRender(')+
    'observePageShells(7);return {change:()=>{renderEpoch++;disconnectPageObserver()}}',env)
  callbacks[1](pages.map(target=>({target,isIntersecting:true})))
  callbacks[0]([{target:pages[0],isIntersecting:true}])
  assert.deepEqual(painted,[1])
  callbacks[1](pages.slice(0,2).map(target=>({target,isIntersecting:false})))
  env.pagesHost._finishAreaDrag=noop
  timers.shift()()
  assert.deepEqual(painted,[1])
  env.pagesHost._finishAreaDrag=null
  timers.shift()()
  await new Promise(setImmediate)
  assert.deepEqual(painted,[1,3])
  callbacks[1]([{target:pages[1],isIntersecting:true}])
  reader.change()
  timers.shift()()
  assert.deepEqual(painted,[1,3])
})

test('first frame reports actual page count and clamped reading position before a periodic state poll',async()=>{
  const {open}=fixture()
  for(const [count,expected] of [[42,2],[1,1]]){
    const reader=await open({count})
    assert.ok(reader.viewerReady)
    assert.equal(reader.totalPages,count)
    assert.equal(reader.currentPage,expected)
    assert.equal(reader.pageInput,String(expected))
  }
})

test('real native chunk loop and viewer decoder preserve bytes, batch calls and reuse a completed PDF',async()=>{
  const {open,state,bytes,Cache,key}=fixture()
  assert.ok((await open()).viewerReady,state.errors.join())
  assert.deepEqual(state.parsed[0],bytes)
  const reads=state.reads
  assert.ok(reads>1)
  assert.ok(state.calls.filter(s=>s.includes('appendPdfChunk')).length<reads)
  assert.ok(!state.timers.includes(500))
  const hit=Cache.acquire(12,key())
  hit.textStamp='verified'
  state.stamp='verified'
  state.calls=[]
  assert.ok((await open({noProxy:true})).viewerReady)
  assert.equal(state.reads,reads)
  assert.deepEqual(state.parsed[1],bytes)
  assert.equal(state.closes,2)
  assert.ok(state.timers.includes(500))
  assert.ok(!state.calls.includes('window.beginTextExtraction()'))
  state.stamp='replaced'
  await open()
  assert.ok(state.calls.includes('window.beginTextExtraction()'))
})
for (const batchFailure of ['full','partial']) test('resumes single-chunk writes at the actual viewer cursor: '+batchFailure,async()=>{
  const {open,state,bytes}=fixture()
  assert.ok((await open({batchFailure})).viewerReady,state.errors.join())
  assert.deepEqual(state.parsed[0],bytes)
  assert.ok(state.calls.some(s=>s.includes('pdfTransferCursor')))
})
test('partial file reads preserve bytes without seeding the fixed-size cache',async()=>{
  const {state,open,bytes}=fixture()
  state.short=true
  assert.ok((await open()).viewerReady,state.errors.join())
  assert.deepEqual(state.parsed[0],bytes)
  const reads=state.reads
  state.short=false
  await open()
  assert.ok(state.reads>reads)
})
for(const reason of ['replace','fail','cancel'])test('a failed or superseded transfer is never reusable: '+reason,async()=>{
  const {open,state,Cache,bytes}=fixture()
  const result=await open({[reason]:true})
  assert.ok(!result.viewerReady)
  assert.equal(Cache.entries.size,0)
  assert.equal(state.closes,1)
  if(reason!=='fail')assert.equal(state.parsed.length,0)
  assert.ok((await open()).viewerReady,state.errors.join())
  assert.deepEqual(state.parsed.at(-1),bytes)
})
test('file type lookup failure falls back to reading the PDF without a cached key',async()=>{
  const {open,state,stat,Cache,key,bytes}=fixture()
  stat.isFile=()=>{throw Error('stat provider closed')}
  assert.equal(key(),'')
  assert.ok((await open()).viewerReady,state.errors.join())
  assert.deepEqual(state.parsed[0],bytes)
  assert.equal(Cache.entries.size,0)
})
test('only stable canonical private primary sources can be cached',()=>{
  const {Cache,row,key,stat,state,fs}=fixture()
  const old=key()
  assert.ok(old)
  row.promotionDigest='changed'
  assert.notEqual(key(),old)
  row.promotionDigest='test'
  stat.mtimeNs++
  assert.notEqual(key(),old)
  stat.mtimeNs--
  stat.ctimeNs++
  assert.notEqual(key(),old)
  stat.ctimeNs--
  assert.equal(key(),old)
  state.external=true
  assert.equal(key(),'')
  state.external=false;state.epoch++
  assert.equal(key(),'')
  state.epoch--
  for(const change of [{isPrimary:false},{id:'missing'},{itemId:0},{fileName:'legacy.pdf'},{fileSize:stat.size-1}]){
    assert.equal(Cache.identity({...row,...change},12,2,'/app/Storage/p1/paper.pdf','/app',stat.size,9),'')
  }
  fs.statSync=()=>({...stat,ino:99n})
  assert.equal(key(),'')
  fs.statSync=()=>stat
  row.fileSize=stat.size=20*1024*1024
  assert.equal(key(),'')
})
test('cache evicts least recently reused owners and bounds encoded size independently',()=>{
  const {Cache}=fixture()
  const put=(i,n=3)=>{const x=Cache.acquire(i,'key');x.add('x'.repeat(n));x.publish();return x}
  const one=put(1);put(2);put(3)
  assert.equal(Cache.acquire(1,'key'),one)
  put(4)
  assert.equal(Cache.acquire(2,'key').parts.length,0)
  assert.equal(Cache.acquire(1,'key'),one)
  assert.equal(Cache.acquire(1,'new').parts.length,0)
  put(5,11*1024*1024);put(6,11*1024*1024);put(7,11*1024*1024)
  assert.equal(Cache.acquire(5,'key').parts.length,0)
  assert.equal(Cache.entries.size,2)
})

function viewer(opts={}){
  const timers=[],events=[],painted=[],pages=[]
  const window={__pdfReady:false,matchMedia:()=>({matches:false}),
    CiteoraAnnotations:{documentReady:(...args)=>events.push(args)}}
  const statusHost={style:{display:'flex'}}
  const doc={numPages:4,getPage:async i=>({getViewport:()=>({}),getTextContent:async()=>{
    pages.push(i);return {items:[{str:'p'+i}]}
  }})}
  const env={window,statusHost,console:{warn:noop},viewerMessages:{},pdfjsLib:{getDocument:()=>({promise:Promise.resolve(doc)})},
    updateEdgeZones:noop,showPageIndicator:noop,searchState:{active:false},clamp:x=>x,closeNoteEditor:noop,
    hideSelectionColorMenu:noop,cancelSelectionFrame:noop,clearSelectionPreviews:noop,disconnectPageObserver:noop,
    makePageShell:n=>({dataset:{page:String(n)},isConnected:true,scrollIntoView:noop}),
    document:{createDocumentFragment:()=>({items:[],appendChild(s){this.items.push(s)}})},
    pagesHost:{appendChild(fragment){this.items=fragment.items},querySelector(q){return this.items.find(s=>q.includes('"'+s.dataset.page+'"'))}},
    viewportHost:{style:{}},effectiveScale:async()=>1,sizePagePlaceholder:noop,observePageShells:()=>events.push('prefetch'),
    renderPageShellCore:async shell=>{
      const page=Number(shell.dataset.page)
      painted.push(page)
      if(page===opts.reject)throw Error('canvas failure')
      shell._canvasReady()
      if(opts.layers)await opts.layers.promise
    },setTimeout:fn=>timers.push(fn),viewMode:opts.spread?'spread':'continuous'}
  const api=evaluate('let renderEpoch=0,transferGeneration=1,transferOffset=1,transferBytes=new Uint8Array(1),'+
    'currentPage=2,pendingZoomAnchor=null,pinchTransitionOverlay=null,annotationSession=77,firstDraw=null,priorityEpoch=-1;\n'+
    part(html,'    function renderPageShell(shell','    function sizePagePlaceholder(')+
    part(html,'    function renderDocument()','    function releasePdfResources(')+
    part(html,'    window.finishPdfTransfer =','    window.configureReader =')+
    'return {cancel:()=>transferGeneration++,resize:renderDocument}',env)
  return {window,events,timers,painted,statusHost,pages,...api}
}
test('only visible pages paint first and readiness waits for interactive layers even after resize',async()=>{
  const layers=Promise.withResolvers()
  const {window,events,timers,painted,statusHost,resize}=viewer({layers,spread:true})
  const pending=window.finishPdfTransfer(9)
  await new Promise(setImmediate)
  assert.deepEqual(painted,[2,1])
  assert.equal(statusHost.style.display,'none')
  assert.equal(window.__pdfReady,false)
  assert.deepEqual(events,[])
  const resized=resize()
  layers.resolve()
  await Promise.all([resized,pending])
  assert.equal(window.__pdfReady,true)
  assert.deepEqual(events,[[77,9]])
  timers.forEach(fn=>fn())
  assert.deepEqual(events,[[77,9],'prefetch'])
})
for(const page of [1,2])test('first spread canvas error never becomes a successful ready flag: '+page,async()=>{
  const {window,statusHost,events}=viewer({reject:page,spread:true})
  await window.finishPdfTransfer(1)
  assert.equal(window.__pdfReady,false)
  assert.ok(window.__pdfParseError)
  assert.equal(statusHost.style.display,'flex')
  assert.deepEqual(events,[[77,1]])
})
test('a superseded document does not send readiness or publish its text',async()=>{
  const layers=Promise.withResolvers()
  const {window,cancel,events}=viewer({layers})
  const pending=window.finishPdfTransfer(2)
  await new Promise(setImmediate)
  cancel();layers.resolve()
  await pending
  assert.equal(window.__pdfReady,false)
  assert.deepEqual(events,[])
})
test('text extraction yields to first paint and stops after document replacement',async()=>{
  const {window,timers,pages,cancel}=viewer()
  await window.finishPdfTransfer(1)
  timers.shift()()
  const pending=window.beginTextExtraction()
  assert.deepEqual(pages,[])
  timers.shift()()
  await new Promise(setImmediate)
  assert.deepEqual(pages,[1,2])
  cancel();timers.shift()()
  await pending
  assert.deepEqual(pages,[1,2])
  assert.equal(window.__textReady,false)
})

test('warm text check rejects a missing or replaced file and a switch during asynchronous stat',async()=>{
  const source=read('ets/utils/PdfTextCache.ets').replace(/^import .*$/gm,'').replace(/^export /gm,'')
  const file={ino:4n,size:20,mtimeNs:123456789000000000n,ctimeNs:9999n}
  const fs={statSync:()=>file,stat:async()=>file,openSync:()=>({fd:12}),writeSync:noop,closeSync:noop,
    OpenMode:{},accessSync:()=>false,mkdirSync:noop}
  const cache=evaluate(strip(source)+'\nreturn PdfTextCache',{fs,hilog:{warn:noop,error:noop},
    PreferencesUtil:{removePdfTextCache:noop,setPdfReadPage:noop,getPdfTextCache:()=>''}})
  const ctx={cacheDir:'sandbox'}
  const stamp=cache.writeStamped(ctx,71,'sample',0)
  assert.ok(stamp)
  assert.equal(await cache.matches(ctx,71,0,stamp),true)
  file.mtimeNs++
  assert.equal(await cache.matches(ctx,71,0,stamp),false)
  file.mtimeNs--
  fs.stat=async()=>{throw Error('deleted')}
  assert.equal(await cache.matches(ctx,71,0,stamp),false)
  const stat=Promise.withResolvers()
  fs.stat=()=>stat.promise
  const pending=cache.matches(ctx,71,0,stamp)
  cache.invalidateVersion(ctx,71)
  stat.resolve(file)
  assert.equal(await pending,false)
  assert.equal(cache.writeStamped(ctx,71,'late extraction',0),'')
})
