// Offline only. Reuse the browser regression harness, including the real
// ArkTS WebView, Index and dialog handlers, with synthetic pages and storage.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const vm = require('node:vm')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const suite = readFileSync(join(__dirname,'browser.cjs'),'utf8')
const setup = Function('require','__dirname',suite.slice(0,suite.indexOf('for (const first of')) +
  '\nreturn setup')(require,__dirname)
const next = () => new Promise(resolve => setImmediate(resolve))
const pageUrl = 'https://journal.test/paper'
function deferred() {
  let resolve, reject
  const promise = new Promise((a,b)=>{resolve=a;reject=b})
  return {resolve,reject,promise}
}
const metadata = (name='Original') => ['',pageUrl,name,'10.1234/test',...Array(17).fill('')].join('~~#~~')
const result = title => ({status:'imported_with_pdf',articleId:7,article:{title},hexId:'01020304'})
function mount() {
  const f = setup()
  const {web,dialogs,dialog,env} = f
  const calls = []
  env.SmartImportService.smartImport = async (...args) => { calls.push(args); return result('OK') }
  web.webController.getUrl = () => web.currentUrl
  function open() {
    const owner = web.prepareWebsiteImport()
    assert.equal(dialogs.length,1,'open synchronously before any page or cookie lookup')
    Object.assign(dialog, dialogs[0], {importDoi:dialogs[0].website.url, controller:{close(){}}, zh:true})
    dialog.startImport()
    return owner
  }
  return {...f,open,calls}
}

test('window opens before a slow page; link discovery and session lookup overlap; double click shares one window',async()=>{
  const {open,web,dialogs,dialog,env,calls} = mount()
  const page = deferred(), link = deferred(), session = deferred(), reading = deferred(), links = deferred()
  const work = []
  web.webController.runJavaScript = () => { work.push('page'); reading.resolve(); return page.promise }
  env.CookieManager.captureCookiesFromUrl = () => { work.push('cookies'); return session.promise }
  env.PdfUrlExtractor.extractFromCurrentPage = () => { work.push('pdf'); links.resolve(); return link.promise }
  const owner = open()
  assert.equal(dialog.importState,'loading')
  assert.match(dialog.stageText,/网页/)
  assert.deepEqual(work,[])
  await web.prepareWebsiteImport()
  assert.equal(dialogs.length,1)
  await reading.promise
  page.resolve(metadata())
  await links.promise
  assert.deepEqual(work,['page','cookies','pdf'])
  assert.match(dialog.stageText,/PDF/)
  session.resolve()
  assert.equal(calls.length,0)
  link.resolve('https://journal.test/original.pdf')
  await owner
  await next()
  assert.equal(calls.length,1)
  assert.equal(JSON.parse(calls[0][3]).pdfUrl,'https://journal.test/original.pdf')
  assert.equal(dialog.importState,'preview')
})

for (const reason of ['cancel','navigate','supersede']) test('late page result after '+reason+' cannot import',async()=>{
  const {open,web,dialog,page,calls} = mount()
  const read = deferred(), started = deferred()
  web.webController.runJavaScript = () => {started.resolve();return read.promise}
  const owner = open()
  await started.promise
  if (reason==='cancel') dialog.closeImport()
  if (reason==='navigate') web.translateGeneration++
  if (reason==='supersede') page.importRequest++
  read.resolve(metadata())
  await owner
  await next()
  assert.equal(calls.length,0)
  if (reason!=='cancel') assert.match(dialog.errorMessage,/网页已切换/)
})

test('timeout before capture can retry without applying a late result from the first page attempt',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const {open,web,dialog,calls} = mount()
  const late = deferred()
  web.webController.runJavaScript = () => late.promise
  const owner = open()
  t.mock.timers.tick(0)
  await next()
  t.mock.timers.tick(5001)
  await owner
  await next()
  assert.equal(dialog.importState,'error')
  assert.match(dialog.errorMessage,/超时/)
  web.webController.runJavaScript = async()=>metadata('Retry')
  dialog.startImport()
  t.mock.timers.tick(0)
  await next()
  late.resolve(metadata('Old'))
  await next()
  assert.equal(calls.length,1)
  assert.equal(JSON.parse(calls[0][3]).title,'Retry')
  assert.equal(dialog.importState,'preview')
})

test('timeout after capture cancels only this transport and rejects stale commit on retry',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const {open,dialog,env} = mount()
  const late = deferred()
  let first, count=0, stopped=0
  env.SmartImportService.smartImport = (...args)=>{
    count++
    if (count>1) return Promise.resolve(result('New'))
    first=args.at(-1)
    first.stop=()=>stopped++
    first.stage('matching')
    return late.promise
  }
  const owner = open()
  t.mock.timers.tick(0)
  await owner
  await next()
  assert.match(dialog.stageText,/文库/)
  t.mock.timers.tick(25001)
  assert.equal(stopped,1)
  assert.equal(dialog.importState,'error')
  dialog.startImport()
  await next()
  assert.throws(()=>env.SmartImportService.checkScope(first,true),/cancelled/)
  late.resolve(result('Stale'))
  await next()
  assert.equal(dialog.previewArticle.title,'New')
  assert.equal(count,2)
})

test('SPA change after metadata lookup blocks the final database write',async()=>{
  const {open,dialog,env,web} = mount()
  const delayed=deferred()
  env.SmartImportService.smartImport=async(...args)=>{
    await delayed.promise
    env.SmartImportService.checkScope(args.at(-1),true)
    return result('Wrong page')
  }
  await open()
  await next()
  web.webController.getUrl=()=>pageUrl+'/other'
  delayed.resolve()
  await next()
  assert.match(dialog.errorMessage,/网页已切换/)
  assert.equal(dialog.importState,'error')
})

test('closing after commit detaches exactly once and cannot start a second writer',async()=>{
  const {open,env,dialog,dialogs,web} = mount()
  const delayed=deferred()
  const notifications=[]
  env.SmartImportService.smartImport=async(...args)=>{
    env.SmartImportService.checkScope(args.at(-1),true)
    await delayed.promise
    return result('Saved')
  }
  await open()
  await next()
  assert.equal(dialog.detachedOnly,true)
  dialog.onImported=id=>notifications.push(id)
  dialog.closeImport()
  await web.prepareWebsiteImport()
  assert.equal(dialogs.length,1)
  delayed.resolve()
  await next()
  assert.deepEqual(notifications,[7])
})

test('CNKI citation script uses asynchronous XHR and returns its own response without blocking',async()=>{
  const {web,env} = mount()
  const request=new env.BrowserImportRequest()
  request.url=web.currentUrl
  let asyncFlag,timeout
  class Xhr {
    open(method,url,async){asyncFlag=async}
    setRequestHeader(){}
    send(){timeout=this.timeout; this.status=200;this.responseText='synthetic';this.onloadend()}
  }
  const page={window:{},document:{querySelectorAll:()=>[]},location:{href:pageUrl,search:'?filename=sample&dbcode=test'},
    XMLHttpRequest:Xhr,setTimeout(){}}
  web.webController.runJavaScript=async script=>vm.runInNewContext(script,page)
  // Use a test-only binding for the parser. The WebView request script is real.
  const raw=readFileSync(join(__dirname,'../../entry/src/main/ets/components/WebViewBrowser.ets'),'utf8')
  const method=raw.slice(raw.indexOf('  private async captureCnki('),raw.indexOf('  private async captureWebsitePage('))
  const {stripTypeScriptTypes:strip}=require('node:module')
  const run=Function('BrowserImportRequest','CnkiParams','CnkiService',
    strip('class Source {\n'+method+'\n}\n')+'return Source.prototype.captureCnki')(
      env.BrowserImportRequest,class {},{parseRefWorks:(value,params)=>({value,fn:params.filename})})
  assert.deepEqual(await run.call(web,request,0),{value:'synthetic',fn:'sample'})
  assert.equal(asyncFlag,true)
  assert.ok(timeout>0 && timeout<=3200)
  assert.deepEqual(Object.keys(page.window),[])
})

for (const step of ['lookup','attachment']) test('finished browser transfer retains a single owner during '+step,async()=>{
  const {web,env,dialog,dialogs,created,attached}=setup()
  const stalled=deferred(), started=deferred(), busy=[]
  web.showToastMessage=message=>busy.push(message)
  web.webController.runJavaScript=async()=>['',pageUrl,'A study on a specific topic','','','Science',...Array(15).fill('')].join('~~#~~')
  if (step==='lookup') {
    env.DoiService.searchDoiByExactTitle=async()=>{started.resolve(); await stalled.promise; return ''}
  } else {
    const attach=env.DBHelper.insertAttachment
    env.DBHelper.insertAttachment=async(...args)=>{started.resolve();await stalled.promise;return attach(...args)}
  }
  web.begin()
  web.finish()
  await started.promise
  assert.equal(web.isFetchingPdf,false)
  Object.assign(dialog,dialogs[0],{controller:{close(){}}})
  dialog.startImport()
  dialog.closeImport()
  await web.prepareWebsiteImport()
  assert.equal(dialogs.length,1)
  assert.deepEqual(busy,['app.string.msg_pdf_upload_busy'])
  stalled.resolve()
  await web.saved
  assert.equal(created.length,1)
  assert.equal(attached.length,1)
})

for (const mode of ['original','new binding','new generation']) test('manual retry chooses '+mode+' after cancellation',async()=>{
  const {web,tabs,dialog,open,dialogs,env}=mount()
  const late=deferred()
  env.SmartImportService.smartImport=()=>late.promise
  tabs.setDownloadSource('A',71,'10.1234/a')
  await open()
  await next()
  assert.equal(dialogs[0].website.sourceId,71)
  assert.equal(dialog.importState,'loading')
  dialog.closeImport()
  late.resolve(result('stale'))
  if(mode==='new generation')web.translateGeneration++
  if(mode==='new binding')tabs.setDownloadSource('A',92,'10.1234/b')
  await web.prepareWebsiteImport()
  const retry=dialogs[1].website
  assert.equal(retry.sourceId,mode==='original'?71:mode==='new binding'?92:0)
  assert.equal(retry.expectedDoi,mode==='original'?'10.1234/a':mode==='new binding'?'10.1234/b':undefined)
})

test('failed browser owner can retry after the file callback settles without replaying its failed promise',async()=>{
  const {web,env,dialog,dialogs}=setup()
  env.SmartImportService.smartImport=async()=>({status:'error',articleId:0,article:{doi:''},errorMessage:'test'})
  web.begin()
  web.finish()
  await web.saved
  Object.assign(dialog,dialogs[0],{controller:{close(){}}})
  dialog.startImport()
  await next()
  assert.equal(dialog.importState,'error')
  dialog.startImport()
  assert.equal(dialogs.length,2)
  assert.equal(dialogs[1].website.pageDownload,false)
  assert.equal(dialogs[1].website.pending,null)
  await dialogs[1].website.preparation
  assert.equal(dialogs[1].website.ready,true)
})

function automaticImport(){
  const f=setup()
  const {web,dialogs,dialog}=f
  dialog.zh=true
  dialog.controller={close(){}}
  const attach=()=>{
    assert.equal(dialogs.length,1)
    Object.assign(dialog,dialogs[0])
    dialog.startImport()
    assert.equal(dialog.detachedOnly,true)
  }
  return {...f,attach}
}

test('shared IEEE lookup has a real stage and a deadline; expired lookup cannot insert when it returns',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const {web,env,dialog,attach,created}=automaticImport()
  const lookup=deferred()
  Object.assign(env.IeeeService,{
    isIeeeUrl:()=>true,extractArnumber:()=>'123',getCanonicalDocumentUrl:()=>pageUrl,
    fetchMetadataByArnumber:()=>lookup.promise
  })
  web.begin()
  await next()
  attach()
  assert.match(dialog.stageText,/IEEE/)
  t.mock.timers.tick(25001)
  await next()
  assert.equal(dialog.importState,'error')
  assert.match(dialog.errorMessage,/超时/)
  lookup.resolve(Object.assign(new env.LiteratureItem(),{doi:'10.1234/test',title:'late'}))
  await next()
  assert.equal(created.length,0)
  web.fail()
})

test('shared publication updates one item, displays a long-write notice and excludes competing retries',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const {web,env,dialog,dialogs,attach,created,attached}=automaticImport()
  const publication=deferred(),ids=[]
  env.StorageService.syncLibraryStructure=async()=>assert.fail('single article triggered a full sync')
  env.StorageService.syncImportedItem=async(_ctx,id)=>{ids.push(id);return publication.promise}
  web.begin()
  web.finish()
  await next()
  attach()
  assert.match(dialog.stageText,/本篇文献/)
  assert.deepEqual(ids,[71])
  t.mock.timers.tick(30001)
  assert.equal(dialog.slowWebsite,true)
  assert.equal(dialog.importState,'loading')
  await web.prepareWebsiteImport()
  assert.equal(dialogs.length,1)
  assert.equal(created.length,1)
  publication.resolve(true)
  await web.saved
  assert.equal(dialog.importState,'preview')
  assert.deepEqual(ids,[71,71])
  assert.equal(created.length,1)
  assert.equal(attached.length,1)
})

test('the download callback wakes an empty metadata owner before awaiting its article ID',async()=>{
  const {web,env,dialog,attach,created,attached}=automaticImport()
  let update
  web.downloadDelegate.onDownloadUpdated=fn=>{update=fn}
  web.setupDownloadDelegate()
  web.webController.runJavaScript=async()=>['',pageUrl,...Array(19).fill('')].join('~~#~~')
  web.begin()
  await next()
  attach()
  assert.match(dialog.stageText,/浏览器/)
  web.activeDownloadItem.getPercentComplete=()=>43
  update(web.activeDownloadItem)
  assert.match(dialog.stageText,/43%/)
  web.finish()
  await web.saved
  assert.equal(created.length,1)
  assert.equal(attached.length,1)
  assert.equal(dialog.importState,'preview')
})

test('a stalled download can stop after an idle interval without manufacturing a paper',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const {web,dialog,attach,created}=automaticImport()
  web.webController.runJavaScript=async()=>['',pageUrl,...Array(19).fill('')].join('~~#~~')
  web.begin()
  await next()
  attach()
  assert.match(dialog.stageText,/浏览器/)
  t.mock.timers.tick(90001)
  await next()
  assert.equal(web.isFetchingPdf,false)
  assert.equal(dialog.importState,'error')
  assert.match(dialog.errorMessage,/超时/)
  assert.equal(created.length,0)
})

test('manual import that already started writing never shows a retry or times out the writer',async t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const {open,env,dialog,web,dialogs}=mount()
  const stalled=deferred()
  env.SmartImportService.smartImport=async(...args)=>{
    const scope=args.at(-1)
    env.SmartImportService.checkScope(scope,true)
    scope.stage('syncing')
    await stalled.promise
    return result('Saved')
  }
  const owner=open()
  t.mock.timers.tick(0)
  await owner
  await next()
  assert.match(dialog.stageText,/本篇文献/)
  t.mock.timers.tick(30001)
  assert.equal(dialog.slowWebsite,true)
  assert.equal(dialog.importState,'loading')
  await web.prepareWebsiteImport()
  assert.equal(dialogs.length,1)
  stalled.resolve()
  await next()
  assert.equal(dialog.importState,'preview')
})
