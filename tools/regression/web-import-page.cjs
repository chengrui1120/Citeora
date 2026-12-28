'use strict'
// Same browser, tab, importer, dialog and service as the existing import tests.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes} = require('node:module')
const latency = readFileSync(join(__dirname, 'web-import-latency.cjs'),'utf8')
const {mount, setup, next, pageUrl, deferred, metadata, result} = Function('require','__dirname',
  latency.slice(0,latency.indexOf("test('window opens")) +
  '\nreturn {mount,setup,next,pageUrl,deferred,metadata,result}')(require,__dirname)
const component = readFileSync(join(__dirname,'../../entry/src/main/ets/components/WebViewBrowser.ets'),'utf8')
const history = component.slice(component.indexOf('.onRefreshAccessedHistory('),component.indexOf('.onPageBegin('))
const visited = Function('BrowserTabManager', stripTypeScriptTypes('function visit(event) '+
  history.slice(history.indexOf('=> {')+3,history.lastIndexOf('})')+1))+'\nreturn visit')
const href = url=>metadata().replace(pageUrl,url)

function view(url=pageUrl) {
  const f=mount()
  f.web.currentUrl=url
  f.tabs.tabs[0].url=url
  f.page.browserCurrentUrl=url
  f.web.webController.getUrl=()=>url
  f.web.webController.runJavaScript=async()=>href(url)
  f.web.updateNavigationState=()=>{}
  f.web.refreshPageTitle=()=>{}
  f.web.initMessagePorts=async()=>{}
  f.visit=next=>visited(f.tabs).call(f.web,{url:next})
  return f
}

for(const signal of ['end','history']) for(const placeholder of ['about:blank','']) {
  test(signal+': a late placeholder cannot replace the active IEEE article during a PDF fetch ('+placeholder+')',async()=>{
    const url='https://ieeexplore.ieee.org/document/12345678'
    const f=view(url), {web,dialog,env}=f
    const waiting=deferred()
    let writes=0
    env.SmartImportService.smartImport=async(...args)=>{
      const scope=args.at(-1)
      scope.stage('pdf')
      await waiting.promise
      env.SmartImportService.checkScope(scope,true)
      writes++
      return result('Correct document')
    }
    await f.open()
    if(signal==='end')web.endPage({url:placeholder})
    else f.visit(placeholder)
    waiting.resolve()
    await next()
    assert.equal(web.currentUrl,url)
    assert.equal(f.page.browserCurrentUrl,url)
    assert.equal(writes,1)
    assert.equal(dialog.importState,'preview')
  })
}

test('recover a stale about:blank address from the active controller and the same article DOM',async()=>{
  const f=view()
  f.web.currentUrl=f.page.browserCurrentUrl='about:blank'
  f.tabs.pageChanged('A','about:blank')
  await f.open()
  await next()
  assert.equal(f.dialog.importState,'preview')
  assert.equal(f.calls[0][0],pageUrl)
})

for(const [original,reported] of [
  [pageUrl+'?id=7&utm_source=x',pageUrl+'?id=7'],
  [pageUrl,'https://JOURNAL.test:443/paper'],
  ['https://journal.test','https://journal.test/'],
  [pageUrl+'#',pageUrl],
  [pageUrl+'?paper=A%2Fb',pageUrl+'?paper=A%2fb']
])test('same article keeps its library owner: '+reported, async()=>{
  const f=view(original)
  f.tabs.setDownloadSource('A',71,'10.1234/test')
  f.web.webController.getUrl=()=>reported
  await f.open()
  await next()
  assert.equal(f.calls.length,1)
  assert.equal(f.calls[0][2],71)
  assert.equal(f.calls[0][6],'10.1234/test')
  assert.equal(f.dialog.importState,'done')
})

test('same-document history update during link extraction keeps one dialog and its binding',async()=>{
  const f=view(pageUrl+'?id=5&utm_source=test')
  f.tabs.setDownloadSource('A',71)
  f.env.PdfUrlExtractor.extractFromCurrentPage=async()=>{
    f.visit(pageUrl+'?id=5')
    f.web.webController.getUrl=()=>pageUrl+'?id=5'
    return pageUrl+'.pdf'
  }
  await f.open()
  await next()
  assert.equal(f.calls.length,1)
  assert.equal(f.calls[0][2],71)
  assert.equal(f.dialogs.length,1)
})

for(const [a,b] of [[pageUrl,pageUrl+'/other'], [pageUrl+'?id=7',pageUrl+'?id=8'],
  [pageUrl+'#/one',pageUrl+'#/two'],[pageUrl+'?x=%2F',pageUrl+'?x=/'],
  [pageUrl,pageUrl.replace('https:','http:')],[pageUrl,'https://other.test/paper'],
  [pageUrl,'https://journal.test:444/paper'],[pageUrl,pageUrl+'/'],[pageUrl,pageUrl+'?token=abc']]){
  test('never import another article after a delayed DOM response: '+b,async()=>{
    const f=view(a)
    const wait=deferred(),started=deferred()
    f.web.webController.runJavaScript=()=>{started.resolve();return wait.promise}
    const opening=f.open()
    await started.promise
    f.web.webController.getUrl=()=>b
    wait.resolve(href(b))
    await opening
    await next()
    assert.equal(f.calls.length,0)
    assert.match(f.dialog.errorMessage,/网页已切换/)
  })
}

test('article A to B to A during link capture rejects the unrelated PDF',async()=>{
  const f=view()
  f.env.PdfUrlExtractor.extractFromCurrentPage=async()=>{
    f.visit(pageUrl+'/other')
    f.visit(pageUrl)
    return 'https://journal.test/other.pdf'
  }
  await f.open()
  await next()
  assert.equal(f.calls.length,0)
  assert.match(f.dialog.errorMessage,/网页已切换/)
})

for(const mode of ['empty','throws','blank']){
  test('cannot confirm controller address: keep binding and allow safe retry after '+mode,async()=>{
    const f=view()
    f.tabs.setDownloadSource('A',71,'10.1234/test')
    f.web.webController.getUrl=()=>{if(mode==='throws')throw Error('busy');return mode==='blank'?'about:blank':''}
    await f.open()
    await next()
    assert.equal(f.calls.length,0)
    assert.equal(f.dialog.websiteExpired,false)
    assert.match(f.dialog.errorMessage,/无法确认.*重试/)
    assert.equal(f.dialog.website.sourceId,0)
    f.web.webController.getUrl=()=>pageUrl
    f.dialog.startImport()
    await new Promise(resolve=>setTimeout(resolve,15))
    assert.equal(f.calls.length,1)
    assert.equal(f.calls[0][2],71)
  })
}

for(const at of ['first check','while generating the file id']){
  test('a committed paper does not launch a download on a different live page: '+at,async()=>{
    const f=view()
    const {env,web,page}=f
    let address=pageUrl
    web.webController.getUrl=()=>address
    env.SmartImportService.needsWebViewFallback=()=>true
    env.StorageService.generateHexId=async()=>{address=pageUrl+'/new';return '11223344'}
    env.SmartImportService.smartImport=async(...args)=>{
      env.SmartImportService.checkScope(args.at(-1),true)
      if(at==='first check')address=pageUrl+'/new'
      return {status:'imported_no_pdf',articleId:88,article:{doi:'10.1234/test'},hexId:'',fallbackPdfUrl:pageUrl+'.pdf'}
    }
    await f.open()
    await next()
    assert.equal(f.dialog.importState,'preview')
    assert.equal(page.fetchPdfTrigger,undefined)
  })
}

function transfer(limit=10000){
  const source=readFileSync(join(__dirname,'../../entry/src/main/ets/services/SmartImportService.ets'),'utf8')
  const start=source.indexOf('  static async downloadPdf(')
  const method=source.slice(start,source.indexOf('\n  }',start)+4)
  const requests=[],files=[],removed=[],writes=[]
  const env={
    http:{RequestMethod:{GET:0},createHttp(){
      const http={destroyed:0,on(name,cb){
        if(name==='dataReceive')this.data=cb
        if(name==='dataReceiveProgress')this.progress=cb
      },destroy(){this.destroyed++},
        requestInStream(url,opts){this.opts=opts;return new Promise(resolve=>this.complete=resolve)}}
      requests.push(http)
      return http
    }},
    fs:{OpenMode:{READ_WRITE:1,CREATE:2,TRUNC:4},openSync(path){files.push(path);return {fd:path}},
      closeSync(){},writeSync:(fd,data)=>{writes.push(fd);return data.byteLength},
      accessSync:path=>files.includes(path),unlinkSync:path=>removed.push(path)},
    CookieManager:{getSystemCookiesForUrl:async()=>''},
    StorageService:{getTransientImportDirectory:()=>'/tmp'},
    PdfValidator:class {validateFile(){return {valid:true}}},
    USER_AGENT:'test',MAX_PDF_DOWNLOAD_BYTES:limit,hilog:{info(){},warn(){},error(){}},DOMAIN:0,TAG:'test'
  }
  const S=Function(...Object.keys(env),stripTypeScriptTypes('class SmartImportService {\n'+method+'\n}')+
    '\nreturn SmartImportService')(...Object.values(env))
  S.downloadSequence=0
  const scope={current:()=>true,committed:false,cancelled:false,stage:()=>{}}
  return {scope,env,S,requests,files,removed,writes,start:(usePage=true,owner=scope)=>S.downloadPdf(
    'https://ieeexplore.ieee.org/sample.pdf','https://ieeexplore.ieee.org/document/12345678',{},0,owner,usePage)}
}

test('a silent native transfer yields to the verified browser before the dialog times out',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const f=transfer()
  let path
  const pending=f.start().then(value=>path=value)
  await next()
  t.mock.timers.tick(15000)
  await next()
  assert.equal(path,'')
  await pending
  assert.equal(f.requests.length,1)
  assert.equal(f.requests[0].destroyed,1)
  assert.deepEqual(f.removed,f.files)
  f.requests[0].data(new ArrayBuffer(400))
  f.requests[0].complete(200)
  await next()
  assert.equal(f.writes.length,0)
})

for(const interactive of [true,false]) test('a slow but active PDF download is kept, browser fallback='+interactive,async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const f=transfer()
  const pending=f.start(interactive)
  await next()
  f.requests[0].data(new ArrayBuffer(512))
  t.mock.timers.tick(20000)
  await next()
  assert.equal(f.requests[0].destroyed,0)
  f.requests[0].complete(200)
  assert.equal(await pending,f.files[0])
  assert.deepEqual(f.removed,[])
})

test('a paste-only download without a browser is not abandoned after the first-byte grace period',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const f=transfer(), pending=f.start(false)
  await next()
  t.mock.timers.tick(20000)
  await next()
  assert.equal(f.requests[0].destroyed,0)
  f.requests[0].data(new ArrayBuffer(512))
  f.requests[0].complete(200)
  assert.equal(await pending,f.files[0])
})

test('the IEEE download delegate starts on the original page without navigating away',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const url='https://ieeexplore.ieee.org/document/12345678'
  const pdf='https://ieeexplore.ieee.org/stampPDF/getPDF.jsp?tp=&arnumber=12345678&ref='
  const {web,tabs}=view(url),loaded=[],downloads=[]
  web.webController.loadUrl=u=>loaded.push(u)
  web.webController.startDownload=u=>downloads.push(u)
  web.fetchPdfTrigger=tabs.queuePdf('A',url,41,pdf,'12345678')
  web.onFetchPdfTriggered()
  assert.deepEqual(loaded,[])
  assert.deepEqual(downloads,[pdf])
  assert.equal(web.downloadArticleId,41)
  assert.equal(web.urlBeforePdfFetch,'')
})

for(const frameURL of ['https://ads.test/embed/side',pageUrl+'?frame=1','about:blank']){
  test('subframe history never replaces the article or invalidates a pending download: '+frameURL,async()=>{
    const f=view()
    const {web,tabs,env}=f
    const hold=deferred()
    let saves=0
    env.SmartImportService.smartImport=async(...args)=>{
      const scope=args.at(-1)
      scope.stage('pdf')
      await hold.promise
      env.SmartImportService.checkScope(scope,true)
      saves++
      return result('Actual article')
    }
    await f.open()
    const queued=tabs.queuePdf('A',pageUrl,71,pageUrl+'.pdf','12345678')
    visited(tabs).call(web,{url:frameURL,isMainFrame:false,isRefreshed:false})
    hold.resolve()
    await next()
    assert.equal(web.currentUrl,pageUrl)
    assert.equal(f.page.browserCurrentUrl,pageUrl)
    assert.equal(tabs.takePdf('A',pageUrl,queued).articleId,71)
    assert.equal(saves,1)
  })
}

test('verified main-frame history still expires a pending paper',async()=>{
  const f=view()
  const file=deferred(), started=deferred()
  f.env.PdfUrlExtractor.extractFromCurrentPage=()=>{started.resolve();return file.promise}
  const open=f.open()
  await started.promise
  visited(f.tabs).call(f.web,{url:pageUrl+'/new',isMainFrame:true,isRefreshed:false})
  file.resolve(pageUrl+'.pdf')
  await open
  await next()
  assert.equal(f.calls.length,0)
  assert.equal(f.web.currentUrl,pageUrl+'/new')
  assert.equal(f.dialog.websiteExpired,true)
})

test('active article download is not cut at 60 or 90 seconds, total size is displayed, idle cancellation remains',async t=>{
  t.mock.timers.enable({apis:['setTimeout','Date'],now:1000000})
  const f=view()
  const net=transfer()
  const {dialog,env}=f
  env.SmartImportService.smartImport=async(...args)=>{
    const scope=args.at(-1)
    scope.stage('pdf')
    await net.start(true,scope)
    return result('late')
  }
  const opening=f.open()
  t.mock.timers.tick(0)
  await opening
  await next()
  const request=net.requests[0]
  assert.equal(request.opts.readTimeout,0)
  assert.ok(request.opts.connectTimeout>0)
  request.progress({totalSize:8192,receiveSize:1024})
  for(let i=1;i<=4;i++){
    request.data(new ArrayBuffer(1024))
    t.mock.timers.tick(35000)
    await next()
    assert.equal(dialog.importState,'loading')
    assert.equal(request.destroyed,0)
    assert.ok(dialog.stageText.includes(i+' KB') && dialog.stageText.includes('8 KB'))
  }
  // Progress events with no additional bytes must not keep the dialog alive.
  request.progress({totalSize:8192,receiveSize:4096})
  t.mock.timers.tick(55001)
  await next()
  assert.equal(dialog.importState,'error')
  assert.match(dialog.errorMessage,/超时/)
  assert.equal(request.destroyed,1)
  request.complete(200)
  await next()
  assert.equal(dialog.importState,'error')
  assert.deepEqual(net.removed,net.files)
})

test('a transport without a dialog deadline retains its native timeout',async()=>{
  const f=transfer()
  const done=f.start(false)
  await next()
  assert.equal(f.requests[0].opts.readTimeout,60000)
  f.requests[0].data(new ArrayBuffer(300))
  f.requests[0].complete(200)
  assert.equal(await done,f.files[0])
})

function watched(net,committed=false){
  const stages=[]
  Object.assign(net.scope,{committed,clearDeadline(){},stage:name=>stages.push(name)})
  net.stages=stages
  return net
}

for(const committed of [false,true])test('idle watchdog also owns a detached transfer after metadata commit='+committed,async t=>{
  t.mock.timers.enable({apis:['setTimeout','Date'],now:2000000})
  const net=watched(transfer(),committed)
  let outcome
  net.start(false).then(value=>outcome=value)
  await next()
  const request=net.requests[0]
  assert.equal(request.opts.readTimeout,0)
  request.data(new ArrayBuffer(1024))
  t.mock.timers.tick(80000)
  request.data(new ArrayBuffer(2048))
  t.mock.timers.tick(80000)
  await next()
  assert.equal(request.destroyed,0)
  request.progress({totalSize:8192,receiveSize:3072})
  request.data(new ArrayBuffer(0))
  t.mock.timers.tick(10001)
  await next()
  assert.equal(request.destroyed,1)
  assert.equal(outcome,'')
  assert.deepEqual(net.removed,net.files)
  request.data(new ArrayBuffer(10))
  assert.equal(net.writes.length,2)
  assert.equal(net.scope.stop,undefined)
})

for(const when of ['cookies','stream','destroy failed'])test('cancel cleans up without waiting for a native callback: '+when,async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const net=watched(transfer())
  if(when==='cookies')net.env.CookieManager.getSystemCookiesForUrl=()=>new Promise(()=>{})
  let outcome
  net.start(false).then(value=>outcome=value)
  await next()
  const request=net.requests[0]
  if(when==='destroy failed')request.destroy=()=>{throw Error('network closed')}
  net.scope.cancelled=true
  net.scope.stop()
  await next()
  assert.equal(outcome,'')
  assert.deepEqual(net.removed,net.files)
  assert.equal(net.scope.stop,undefined)
})

for(const fault of ['truncated','short write','disk size','oversize'])test('reject incomplete download even if EOF looks valid: '+fault,async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const net=watched(transfer())
  if(fault==='disk size')net.env.PdfValidator.prototype.validateFile=()=>({valid:true,details:{size:512}})
  if(fault==='short write')net.env.fs.writeSync=()=>8
  let outcome
  net.start(false).then(value=>outcome=value)
  await next()
  const request=net.requests[0]
  request.progress({totalSize:fault==='truncated'?963:0,receiveSize:616})
  request.data(new ArrayBuffer(fault==='oversize'?11000:616))
  if(!['oversize','short write'].includes(fault)) request.complete(200)
  await next()
  assert.equal(outcome,'')
  assert.equal(request.destroyed,1)
  assert.deepEqual(net.removed,net.files)
})

test('recognises a split PDF header before confirmation and reports validation separately',async t=>{
  t.mock.timers.enable({apis:['setTimeout','Date'],now:600000})
  const net=watched(transfer())
  const done=net.start()
  await next()
  const request=net.requests[0]
  request.data(new TextEncoder().encode('%P').buffer)
  assert.notEqual(net.scope.pdfHeader,true)
  request.data(new TextEncoder().encode('DF-1.7\n').buffer)
  assert.equal(net.scope.pdfHeader,true)
  t.mock.timers.tick(3000)
  request.data(new ArrayBuffer(540))
  request.complete(200)
  assert.equal(await done,net.files[0])
  assert.equal(net.scope.pdfBytes,549)
  assert.equal(net.stages.at(-1),'validating')
})

test('unknown response length and file detection are explicit on the dialog',()=>{
  const {dialog}=view()
  dialog.zh=true
  dialog.importScope={pdfBytes:2130025,pdfTotal:0}
  dialog.showWebsiteStage('pdf')
  assert.match(dialog.stageText,/识别文件格式/)
  assert.match(dialog.stageText,/总大小未知/)
  dialog.importScope.pdfHeader=true
  dialog.showWebsiteStage('pdf')
  assert.match(dialog.stageText,/下载 PDF/)
  dialog.showWebsiteStage('validating')
  assert.match(dialog.stageText,/校验/)
  dialog.websiteFailure(false,true)
  assert.match(dialog.errorMessage,/下载超时.*90 秒/)
})

for(const mode of ['address','epoch','controller','unavailable'])test('retry cannot carry a library id to a different live document: '+mode,async()=>{
  const f=view(), {web,env,tabs}=f
  const owner=new env.BrowserImportRequest()
  let submissions=0
  web.onImportClicked=async()=>{submissions++;return 71}
  await web.prepareWebsiteImport(owner)
  if(mode==='address') web.webController.getUrl=()=>pageUrl+'/b'
  if(mode==='unavailable') web.webController.getUrl=()=>''
  if(mode==='epoch') {
    tabs.pageChanged('A',pageUrl+'/b')
    tabs.pageChanged('A',pageUrl)
  }
  if(mode==='controller')web.webController={...web.webController}
  assert.equal(owner.retryPage(71),false)
  await next()
  assert.equal(submissions,1)
  assert.equal(f.calls.length,0)
})

test('recheck a bound id just before refreshing an obsolete address',async()=>{
  const f=view()
  f.web.webController.getUrl=()=>pageUrl+'/new'
  f.web.webController.runJavaScript=async()=>href(pageUrl+'/new')
  await f.web.prepareWebsiteImport(null,71,'')
  assert.equal(f.dialogs.length,0)
  assert.equal(f.calls.length,0)
})

test('a queued fallback cannot go to another live document before history catches up',()=>{
  const {web,tabs}=view()
  const urls=[]
  web.webController.loadUrl=u=>urls.push(u)
  web.webController.getUrl=()=>pageUrl+'/b'
  web.fetchPdfTrigger=tabs.queuePdf('A',pageUrl,71,pageUrl+'.pdf','11223344')
  web.onFetchPdfTriggered()
  assert.deepEqual(urls,[])
  assert.equal(tabs.takePdf('A',pageUrl,web.fetchPdfTrigger),null)
  assert.ok(!web.isFetchingPdf)
})

const ieeeRoot='https://ieeexplore.ieee.org'
const ieeePage=ieeeRoot+'/document/12345678'
const ieeeFile=ieeeRoot+'/stampPDF/getPDF.jsp?tp=&arnumber=12345678&ref='
const ieeeSource=readFileSync(join(__dirname,'../../entry/src/main/ets/services/IeeeService.ets'),'utf8')
const ieee=Function(stripTypeScriptTypes(ieeeSource.replace(/^import .*$/gm,'').replace(/^export /gm,''))+'\nreturn IeeeService')()
for(const [path,id] of [
  ['/document/12345678?utm_arnumber=4567','12345678'],
  ['/document/12345678?arnumber=4567','12345678'],
  ['/abstract/document/7654321/figures#arnumber=5','7654321'],
  ['/abstract/12345','12345'],
  ['/stamp/stamp.jsp?tp=&arnumber=12345&ref=','12345'],
  ['/stampPDF/getPDF.jsp?utm_arnumber=1&arnumber=12345&ref=','12345'],
  ['/stamp/stamp.jsp?arnumber=12345xx',''],
  ['/search?destination=/document/123',''],
  ['/search#arnumber=8',''],
  ['/document/451a','']
])test('IEEE document identity: '+path,()=>assert.equal(ieee.extractArnumber(ieeeRoot+path),id))

for(const method of ['smartImport','smartImportByDoi'])for(const fail of ['cancel','insert','allocate','save']){
  test(method+' removes only its staging copy on '+fail,async()=>{
    const {env}=setup()
    const service=env.SmartImportService
    const removed=[]
    const scope={committed:false,cancelled:false,onCommit(){},current:()=>true}
    env.fs.unlinkSync=p=>removed.push(p)
    service.constructPublisherPdfUrl=()=>pageUrl+'.pdf'
    service.downloadPdf=async()=>{
      if(fail==='cancel')scope.cancelled=true
      return '/tmp/own.pdf'
    }
    const fault=async()=>{throw Error(fail)}
    if(fail==='insert')env.DBHelper.insertLiteratureItem=fault
    if(fail==='allocate')env.StorageService.generateHexId=fault
    if(fail==='save')env.StorageService.saveFileToHexStorage=fault
    const action=method==='smartImport'?
      service.smartImport(pageUrl,{},0,JSON.stringify({sourceUrl:pageUrl,title:'article',doi:'10.1234/abc',pdfUrl:pageUrl+'.pdf'}),false,null,undefined,scope):
      service.smartImportByDoi('10.1234/abc',{},0,undefined,scope)
    await assert.rejects(action,fail==='cancel'?/cancelled/:new RegExp(fail))
    assert.deepEqual(removed,['/tmp/own.pdf'])
  })
}

function fallback(t){
  t.mock.timers.enable({apis:['setTimeout','Date'],now:1800000})
  const f=view(ieeePage)
  const {web,env,tabs}=f
  const calls=[],saved=[],callbacks={},files=new Map()
  const relative='Storage/11223344/original.pdf'
  const path='/storage/'+relative
  delete web.startIncomingDownload
  env.StorageService.ensureHexDirForImport=()=>'/storage/Storage/11223344'
  env.StorageService.resolveIncomingFilePath=p=>'/storage/'+p
  env.fs.accessSync=p=>files.has(p)
  env.fs.statSync=p=>({size:files.get(p)})
  env.PdfValidator.prototype.validateFile=()=>({valid:true})
  web.onPdfFetchComplete=(p,id,article)=>saved.push({p,id,article})
  web.downloadDelegate={
    onBeforeDownload:cb=>callbacks.begin=cb,
    onDownloadUpdated:cb=>callbacks.update=cb,
    onDownloadFinish:cb=>callbacks.finish=cb,
    onDownloadFailed:cb=>callbacks.fail=cb
  }
  web.setupDownloadDelegate()
  web.webController.startDownload=u=>calls.push(u)
  web.fetchPdfTrigger=tabs.queuePdf('A',ieeePage,71,ieeeFile,'11223344')
  web.onFetchPdfTriggered()
  const item=(url=ieeeFile,original=url)=>({
    received:0,total:-1,percent:-1,cancelled:0,started:0,
    getOriginalUrl:()=>original,getUrl:()=>url,getGuid:()=>url,
    getReceivedBytes(){return this.received}, getTotalBytes(){return this.total},
    getPercentComplete(){return this.percent},
    start(p){this.started++;files.set(p,0)},cancel(){this.cancelled++}
  })
  return {...f,calls,item,saved,callbacks,relative,path,files}
}

test('an unrelated delegate callback never takes the IEEE owner, even before the expected callback',async t=>{
  const {callbacks,web,calls,item,files,path,saved,relative}=fallback(t)
  assert.deepEqual(calls,[ieeeFile])
  const other=item(ieeeFile.replace('12345678','111'))
  callbacks.begin(other)
  assert.equal(other.cancelled,1)
  assert.equal(other.started,0)
  assert.equal(web.activeDownloadItem,null)
  assert.equal(web.downloadArticleId,71)
  const ok=item('https://cdn.test/a.pdf',ieeeFile)
  callbacks.begin(ok)
  assert.equal(ok.started,1)
  files.set(path,1200)
  ok.total=1200
  callbacks.finish(ok)
  assert.deepEqual(saved,[{p:relative,id:'11223344',article:71}])
  t.mock.timers.tick(180000)
  assert.equal(ok.cancelled,0)
})

test('a direct browser download with no known total lives on actual bytes and eventually expires',async t=>{
  const {callbacks,web,item,files,path,saved,discarded,relative}=fallback(t)
  const transfer=item()
  callbacks.begin(transfer)
  for(let i=1;i<=4;i++){
    t.mock.timers.tick(62000)
    transfer.received=2048*i
    callbacks.update(transfer)
    assert.equal(transfer.cancelled,0)
    assert.equal(web.isFetchingPdf,true)
  }
  t.mock.timers.tick(48000)
  callbacks.update(transfer)
  t.mock.timers.tick(42001)
  await next()
  assert.equal(transfer.cancelled,1)
  assert.equal(web.isFetchingPdf,false)
  assert.deepEqual(discarded,[relative])
  files.set(path,2048)
  callbacks.finish(transfer)
  assert.deepEqual(saved,[])
})

for(const state of ['truncated','tiny','network','reconfigured','collision'])test('browser partial file ownership: '+state,async t=>{
  const {callbacks,env,item,files,path,saved,discarded,relative}=fallback(t)
  if(state==='collision')files.set(path,8888)
  const download=item()
  callbacks.begin(download)
  await next()
  if(state==='collision'){
    assert.equal(download.started,0)
    assert.equal(files.get(path),8888)
    assert.deepEqual(discarded,[])
    return
  }
  if(state==='reconfigured')env.StorageService.resolveIncomingFilePath=p=>'/other/'+p
  if(state==='network'||state==='reconfigured')callbacks.fail(download)
  else {
    files.set(path,state==='tiny'?120:2048)
    if(state==='truncated')download.total=4096
    callbacks.finish(download)
  }
  assert.deepEqual(saved,[])
  assert.deepEqual(discarded,state==='reconfigured'?[]:[relative])
})

for (const status of ['size','write'])test('metadata survives a '+status+' error without starting redundant transfers',async()=>{
  const {env,created}=setup()
  const svc=env.SmartImportService
  const scope={current:()=>true,onCommit(){},committed:false,cancelled:false}
  let calls=0
  svc.downloadPdf=async()=>{calls++;scope.pdfError=status;return ''}
  env.PreferencesUtil.getProxyPrefix=()=>'https://proxy.test/'
  svc.rewriteWithProxy=()=>pageUrl+'.proxy.pdf'
  svc.fetchOaPdfUrl=async()=>pageUrl+'.oa.pdf'
  env.DBHelper.queryActiveLiteratureItemById=async()=>created[0]
  const r=await svc.smartImport(pageUrl,{},0,JSON.stringify({sourceUrl:pageUrl,title:'paper',doi:'10.1234/p',pdfUrl:pageUrl+'.pdf'}),false,null,undefined,scope)
  assert.equal(r.status,'imported_no_pdf')
  assert.equal(r.pdfError,status)
  assert.equal(calls,1)
  assert.equal(created.length,1)
  const f=view()
  f.env.SmartImportService.smartImport=async()=>r
  let again
  const p=f.open()
  f.dialog.onImported=(_id,_hex,retry)=>again=retry
  await p
  await next()
  assert.equal(again,false)
  assert.match(f.dialog.pdfStatus(false),status==='size'?/256 MB/:/写入/)
})

test('an unbounded non-PDF response yields after the HTML inspection prefix',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const net=watched(transfer(268435456))
  let outcome
  net.S.readFilePrefix=()=>new TextEncoder().encode('<html>not available</html>').buffer
  net.env.PdfValidator.extractRealPdfUrlFromHtml=()=>''
  net.start().then(v=>outcome=v)
  await next()
  const req=net.requests[0]
  req.data(new TextEncoder().encode('<!doctype html>').buffer)
  req.data(new ArrayBuffer(51000))
  await next()
  assert.equal(outcome,'')
  assert.equal(req.destroyed,1)
  assert.deepEqual(net.removed,net.files)
  assert.equal(net.scope.pdfHeader,false)
})

test('a large HTML landing page still follows the PDF link once and releases both requests',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const net=watched(transfer(268435456))
  net.S.readFilePrefix=()=>new TextEncoder().encode('<html></html>').buffer
  net.env.PdfValidator.extractRealPdfUrlFromHtml=()=>pageUrl+'.pdf'
  const done=net.start()
  await next()
  net.requests[0].data(new TextEncoder().encode('<html>'+'.'.repeat(50000)).buffer)
  await next()
  assert.equal(net.requests.length,2)
  net.requests[1].data(new TextEncoder().encode('%PDF-1.7').buffer)
  net.requests[1].data(new ArrayBuffer(1000))
  net.requests[1].complete(200)
  assert.equal(await done,net.files[1])
  assert.deepEqual(net.removed,[net.files[0]])
  assert.equal(net.scope.pdfHeader,true)
  assert.deepEqual(net.requests.map(r=>r.destroyed),[1,1])
})

test('the final receipt uses the published attachment size instead of a network counter',async()=>{
  const {env}=setup()
  const svc=env.SmartImportService
  svc.downloadPdf=async()=>'/tmp/own.pdf'
  env.fs.unlinkSync=()=>{}
  env.StorageService.saveFileToHexStorage=async(id,path,name,itemId)=>({id,itemId,fileName:name,
    relativePath:'Storage/'+id+'/'+name,fileSize:1234,mimeType:'application/pdf',isPrimary:true,createdTime:12})
  const scope={current:()=>true,onCommit(){},committed:false,cancelled:false,pdfBytes:12000987}
  const r=await svc.smartImport(pageUrl,{},0,JSON.stringify({sourceUrl:pageUrl,title:'paper',doi:'10.1234/p',pdfUrl:pageUrl+'.pdf'}),false,null,undefined,scope)
  assert.equal(r.status,'imported_with_pdf')
  assert.equal(r.pdfSize,1234)
  const {dialog}=view()
  Object.assign(dialog,{zh:true,importResult:r,importScope:scope})
  assert.match(dialog.pdfStatus(false),/PDF.*2 KB/)
  assert.doesNotMatch(dialog.pdfStatus(false),/MB|已接收/)
})

test('a page-initiated callback cannot supersede a pending manual import on the same tab',async()=>{
  const f=view()
  const pending=deferred()
  let saved=0
  f.env.SmartImportService.smartImport=async(...args)=>{
    const scope=args.at(-1)
    await pending.promise
    f.env.SmartImportService.checkScope(scope,true)
    saved++
    return result('original article')
  }
  await f.open()
  f.web.begin()
  await next()
  pending.resolve()
  await next()
  assert.equal(saved,1)
  assert.equal(f.dialogs.length,1)
  assert.equal(f.dialog.importState,'preview')
})

test('unknown-length browser transfer stays alive with byte progress when percent is unavailable',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const {env}=setup()
  const request=new env.BrowserImportRequest()
  let outcome
  const done=env.SmartImportService.waitForBrowserPdf(request).then(v=>outcome=v)
  for(let i=1;i<=3;i++){
    request.downloadBytes=2048*i
    t.mock.timers.tick(90001)
    await next()
    assert.equal(outcome,undefined)
    assert.equal(request.timedOut,false)
  }
  request.finishDownload(true)
  await done
  assert.equal(outcome,true)
})
