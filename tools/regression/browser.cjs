'use strict'
// Run the ArkTS download delegate, dialog and import handlers with in-memory
// substitutes for the WebView, database, metadata lookup and file storage.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const { DatabaseSync } = require('node:sqlite')
const source = name => readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
function load(code, env, result) {
  return Function(...Object.keys(env), stripTypeScriptTypes(
    code.replace(/^import .*$/gm,'').replace(/^export /gm, '').replace(/^@Observed\r?$/gm,'')
  ) + '\nreturn ' + result)(...Object.values(env))
}
function part(file, start, end) {
  const text = source(file)
  const i = text.indexOf(start), j = text.indexOf(end,i+1)
  assert.ok(i >= 0 && j > i, start)
  return text.slice(i,j)
}
const noop = () => {}
const next = () => new Promise(resolve => setImmediate(resolve))
const pageUrl = 'https://journal.test/paper'
const importDoi=load(source('model/DBHelper'),{relationalStore:{SecurityLevel:{}}},'DBHelper.importDoi')
function setup(bridgeOverrides={}) {
  const bag = {abilityContext:{}, smartImportWebViewPdfUrl:'https://old.test/stale.pdf',
    smartImportBrowserMetadata:'{"title":"stale"}', fetchPdfUrl:'https://old.test/other.pdf'}
  const created = [], attached = [], discarded = [], dialogs = []
  const env = {
    AppStorage:{get:k=>bag[k],setOrCreate:(k,v)=>{bag[k]=v}},
    CookieManager:{captureCookiesFromUrl:async()=>{}}, PreferencesUtil:{setBrowserTabs:noop,setBrowserActiveTabId:noop},
    hilog:{info:noop,warn:noop,error:noop}, ReadStatus:{Unread:0},
    fs:{statSync:()=>({size:1234}),accessSync:()=>true}, $r:x=>x,
    ArxivService:{isArxivUrl:()=>false},IeeeService:{isIeeeUrl:()=>false,extractArnumber:()=>''},
    DoiService:{fetchMetadataByDoiEnhanced:async()=>null, searchDoiByExactTitle:async()=>''}, BibtexParser:{looksLikeBibtex:()=>false},
    HtmlMetaParser:{decodeHtmlEntities:s=>s}, HtmlMetaResult:load(source('services/HtmlMetaParser'),{},'HtmlMetaResult'), Attachment:class{},
    PdfValidator:class {
      validateFile(){return {valid:false,details:{headerPreview:'<!DOCTYPE html>',isHtml:true}}}
      static extractRealPdfUrlFromHtml(){return ''}
    },PDF_REPAIR_MAX_BYTES:0, HTML_INSPECTION_MAX_BYTES:1024,
    StorageService:{generateHexId:async()=> '11223344',ensureHexDirForImport:()=>'/tmp/unused',
      buildPdfFileName:()=> 'original.pdf',resolveAttachmentPath:()=>'/mock',syncLibraryStructure:async()=>true,hasPdfEnvelope:()=>false,
      filesMatchBySha256:async()=>true,
      isExternalStorageAvailable:()=>true,checkExternalStorageHealth:()=>true,isAttachmentPublished:async()=>true,
      mayContainEditedPdf:p=>env.StorageService.hasPdfEnvelope(p),
      resolveIncomingFilePath:p=>p, discardIncomingFile:p=>discarded.push(p)},
    DBHelper:{queryPrimaryAttachment:async()=>null,queryAttachmentById:async()=>null,queryLocalArticleByDoi:async()=>null,isCurrentDownload:async()=>true,
      queryLocalArticleById:async()=>({}), queryActiveLiteratureItemById:async()=>({title:'test'}),
      insertLiteratureItem:async item=>{created.push(item);return 71},insertAttachment:async(a,touch,previous,doi,retire,empty,check,owner)=>{
        if(owner){created.push(owner);a.itemId=71}
        attached.push(a)
      },
      updateLocalArticleFilePath:async()=>{}},
    DialogAlignment:{Center:0}, CustomDialogController:class{open(){}},
    SmartImportDialog:opts=>dialogs.push(opts),PdfUrlExtractor:{extractFromCurrentPage:async()=>''}
  }
  env.LiteratureItem = load(source('model/LiteratureItem'),env,'LiteratureItem')
  env.DBHelper.importDoi=importDoi
  const ManualPdfImportService=load(source('services/ManualPdfImportService'),env,'ManualPdfImportService')
  env.PdfExtractor = load(source('services/PdfExtractor'),env,'PdfExtractor')
  env.PdfFetchBridge = load(source('services/PdfFetchBridge'),{...env,...bridgeOverrides},'PdfFetchBridge')
  const tabs = env.BrowserTabManager = load(source('services/BrowserTabManager'),env,'BrowserTabManager')
  tabs.activeTabId='A'
  tabs.tabs=[{id:'A',url:pageUrl,alive:true}]
  Object.assign(env,load(source('services/SmartImportService'),{...env,ManualPdfImportService},'({BrowserImportRequest,SmartImportResult,SmartImportService})'))
  env.SmartImportService.fetchHtmlAndExtractMeta=async()=>new env.HtmlMetaResult()
  Object.assign(env,{DOMAIN:0,TAG:''})
  const make = code => new (load('class Test {\n'+code+'\n}',env,'Test'))()
  const webPart=(start,end)=>part('components/WebViewBrowser',start,end)
  const page = Object.assign(make(part('pages/Index','  private handleSmartImported(', '  private async openContainingFolder(')),
    {browserCurrentUrl:pageUrl,activeTabType:'websites',getCurrentCollectionId:()=>1,importRequest:0,localDataVersion:0,showToast:noop})
  const container = Object.assign(make(part('components/BrowserView','  private handleTabUrlChanged(', '  private handleStartSubmit(')),
    {onActiveTabUrlChanged:u=>page.browserCurrentUrl=u})
  const dialog = Object.assign(make(part('components/SmartImportDialog','  private startImport()', '  private async startBibtexImport(')+
    part('components/SmartImportDialog','  private onPdfStatusChanged()', '  build()')),
    {sourceArticleId:0,importDoi:pageUrl,importResult:new env.SmartImportResult()})
  const metadata=['',pageUrl,'Live page','10.1234/test','A','Journal','2020',...Array(14).fill('')].join('~~#~~')
  let begin,finish,fail
  const failure = webPart('.onErrorReceive((event:', '.onHttpErrorReceive(')
  const end = webPart('.onPageEnd((event:', '.onErrorReceive((event:')
  const web = Object.assign(make('receiveError(event) '+failure.slice(failure.indexOf('=> {')+3,failure.lastIndexOf('})')+1)+'\n'+
    'endPage(event) '+end.slice(end.indexOf('=> {')+3,end.lastIndexOf('})')+1)+'\n'+
    webPart('  private completePdfFetch(', '  /** Navigate back')+
    webPart('  private onNcpssdDownloadTrigger(', '  private async startIncomingDownload(')+
    webPart('  private async startIncomingDownload(', '  private handleBrowserContextMenu(')),
    {isActive:true,currentUrl:pageUrl,browserTabId:'A',translateGeneration:1,activeDownloadItem:null,downloadDelegateRegistered:true,
      webController:{runJavaScript:async()=>metadata,loadUrl:noop},normalizeNavigableUrl:s=>s,
      startIncomingDownload:async()=>{web.downloadHexId='11223344'}, navigateBackAfterPdfFetch:noop,
      readFilePrefix:()=>new ArrayBuffer(0),
      downloadDelegate:{onBeforeDownload:f=>begin=f,onDownloadUpdated:noop,onDownloadFinish:f=>finish=f,onDownloadFailed:f=>fail=f},
      onImportClicked:req=>page.handleWebsiteImport(req),onPdfFetchError:noop,onUrlChanged:url=>container.handleTabUrlChanged('A',url),
      onPdfFetchComplete:(...args)=>{web.saved=page.handlePdfFetchComplete(...args)}})
  web.setupDownloadDelegate()
  web.begin=(url=pageUrl+'.pdf')=>begin({getUrl:()=>url,getGuid:()=>url,cancel:noop})
  web.html=()=>finish(web.activeDownloadItem)
  web.fail=()=>fail(web.activeDownloadItem)
  web.finish=()=>web.completePdfFetch('Storage/11223344/original.pdf','11223344')
  return {env,bag,tabs,web,container,page,dialog,created,attached,discarded,dialogs}
}

for (const first of ['PDF','metadata']) {
  test('page download and dialog share one article when '+first+' finishes first',async()=>{
    const {web,dialogs,dialog,attached,discarded,created,bag}=setup()
    web.begin()
    if (first==='PDF') web.finish()
    await next()
    assert.equal(dialogs.length,1)
    Object.assign(dialog,dialogs[0])
    dialog.startImport()
    await next()
    if (first==='metadata') web.finish()
    await web.saved
    assert.equal(dialog.importResult.articleId,71)
    assert.deepEqual(created.map(a=>a.title),['Live page'])
    assert.deepEqual(attached.map(a=>[a.itemId,a.id]),[[71,'11223344']])
    assert.deepEqual(discarded,[])
    assert.equal(bag.browserPdfStatus,'71:11223344')
  })
}

test('navigation expires library source, including future same-URL tab lookup',()=>{
  const {tabs,container,page}=setup()
  tabs.setDownloadSource('A',7)
  container.handleTabUrlChanged('A',pageUrl)
  assert.equal(tabs.takeDownloadSource('A'),7)
  tabs.setDownloadSource('A',7)
  container.handleTabUrlChanged('A',pageUrl+'/next')
  assert.equal(page.browserCurrentUrl,pageUrl+'/next')
  assert.equal(tabs.takeDownloadSource('A'),0)
  assert.equal(tabs.findTabIndexByUrl(pageUrl),-1)
  assert.equal(tabs.findTabIndexByUrl(pageUrl+'/next'),0)
  assert.equal(tabs.tabs[0].url,pageUrl)
})

test('a claimed library download stays bound during redirects and cannot create a second article',async()=>{
  const {tabs,web,container,attached,dialogs}=setup()
  tabs.setDownloadSource('A',41)
  web.begin()
  container.handleTabUrlChanged('A',pageUrl+'/redirect')
  web.finish()
  await web.saved
  assert.deepEqual(dialogs,[])
  assert.equal(attached[0].itemId,41)
})

test('new page uses its own native fallback and ignores stale global PDF URLs',async()=>{
  const {tabs,web,dialog,dialogs,env,page}=setup()
  const url='https://journal.test/new.pdf'
  env.DBHelper.queryLocalArticleById=async()=>({doi:'10.1234/changed'})
  env.SmartImportService.smartImport=async()=>({status:'imported_no_pdf',articleId:88,article:{doi:'10.1234/a'},hexId:'',fallbackPdfUrl:url})
  env.SmartImportService.needsWebViewFallback=()=>true
  await web.prepareWebsiteImport()
  Object.assign(dialog,dialogs[0])
  dialog.startImport()
  await next()
  const task=tabs.takePdf('A',pageUrl,page.fetchPdfTrigger)
  assert.equal(task.pdfUrl,url)
  assert.equal(task.articleId,88)
  assert.equal(task.expectedDoi,'10.1234/a')
  assert.equal(tabs.takePdf('A',pageUrl,page.fetchPdfTrigger),null)
})

test('failed attachment insert does not mark the dialog successful', async()=>{
  const {env,bag,tabs,web,dialog}=setup()
  env.DBHelper.insertAttachment=async()=>{throw Error('disk full')}
  tabs.setDownloadSource('A',4)
  web.begin()
  web.finish()
  await web.saved
  assert.equal(bag.browserPdfStatus,'4:')
  dialog.importResult={articleId:4,status:'imported_no_pdf'}
  for(const status of ['5:abcd1234',bag.browserPdfStatus]) {
    dialog.browserPdfStatus=status
    dialog.onPdfStatusChanged()
    assert.equal(dialog.importResult.status,'imported_no_pdf')
  }
})

test('stale or wrong-tab fallback triggers cannot claim a PDF for another page',()=>{
  const {web,tabs,container}=setup()
  const queued=tabs.queuePdf('A',pageUrl,42,'https://journal.test/new.pdf','01020304')
  assert.equal(tabs.takePdf('B',pageUrl,queued),null)
  assert.equal(tabs.takePdf('A',pageUrl,queued-1),null)
  container.handleTabUrlChanged('A',pageUrl+'/elsewhere')
  web.fetchPdfTrigger=queued
  web.onFetchPdfTriggered()
  assert.equal(tabs.takePdf('A',pageUrl,queued),null)
  assert.ok(!web.isFetchingPdf)
})

test('a failed NCPSSD click cannot capture an unrelated download',async()=>{
  const {web,tabs}=setup()
  web.currentUrl='https://ncpssd.test/paper'
  web.webController.runJavaScript=async()=> 'nobutton'
  web.fetchPdfTrigger=tabs.queuePdf('A',web.currentUrl,54,'','')
  web.onFetchPdfTriggered()
  await next()
  assert.equal(tabs.takeDownloadSource('A'),0)
})

test('an external refresh failure after metadata commit retains the browser attachment owner',async()=>{
  const {web,attached,env,discarded}=setup()
  let syncCount=0
  env.StorageService.syncLibraryStructure=async()=>{
    if (++syncCount===1) throw Error('temporarily unavailable')
    return true
  }
  web.begin()
  web.finish()
  await web.saved
  assert.equal(attached[0].itemId,71)
  assert.equal(syncCount,2)
  assert.deepEqual(discarded,[])
})

test('failed top-level fallback releases pending ownership before a later download',async()=>{
  const {tabs,web,env,attached}=setup()
  web.fetchPdfTrigger=tabs.queuePdf('A',pageUrl,41,'https://blocked.test/request','11223344')
  web.onFetchPdfTriggered()
  const fail=main=>web.receiveError({request:{isMainFrame:()=>main},error:{getErrorCode:()=>-6}})
  fail(false)
  assert.equal(web.downloadArticleId,41)
  fail(true)
  assert.equal(web.isFetchingPdf,false)
  assert.equal(web.isAwaitingPdfRedirect,false)
  assert.equal(web.downloadArticleId,0)
  web.currentUrl=pageUrl+'/other'
  web.onUrlChanged(web.currentUrl)
  web.webController.runJavaScript=async()=>['',web.currentUrl,'B','10.1234/B',...Array(17).fill('')].join('~~#~~')
  web.begin(web.currentUrl+'.pdf')
  web.finish()
  await web.saved
  assert.equal(attached[0].itemId,71)
})

test('finished file survives tab eviction while page metadata is still returning',async()=>{
  const {web,dialogs,attached,discarded}=setup()
  const pageJs=web.webController.runJavaScript
  let release
  const pending=new Promise(r=>{release=r})
  web.webController.runJavaScript=async()=>{await pending;return pageJs()}
  web.begin()
  web.finish()
  web.disposed=true
  web.translateGeneration++
  web.onImportClicked=null
  release()
  await web.saved
  assert.deepEqual(attached.map(a=>a.itemId),[71])
  assert.deepEqual(discarded,[])
  assert.deepEqual(dialogs,[])
})

test('late dialog replays only its own successful attachment even after another status',async()=>{
  const {web,dialog,dialogs,bag}=setup()
  web.begin()
  web.finish()
  await web.saved
  Object.assign(dialog,dialogs[0])
  dialog.browserPdfStatus=bag.browserPdfStatus
  dialog.onPdfStatusChanged()
  dialog.browserPdfStatus='88:87654321'
  dialog.startImport()
  await next()
  assert.equal(dialog.importResult.status,'imported_with_pdf')
  assert.equal(dialog.importResult.hexId,'11223344')
})

test('closed WebView rejecting JavaScript retains the validated PDF under the captured page title',async()=>{
  const {web,created,attached,discarded}=setup()
  web.pageTitle='Captured article'
  web.webController.runJavaScript=async()=>{throw Error('controller detached')}
  web.begin()
  web.finish()
  web.disposed=true
  web.translateGeneration++
  await web.saved
  assert.deepEqual(created.map(a=>[a.title,a.link]),[['Captured article',pageUrl]])
  assert.equal(attached[0].itemId,71)
  assert.deepEqual(discarded,[])
})

test('tracking redirect preserves library source but a changed article identifier expires it',()=>{
  const {tabs,container}=setup()
  tabs.tabs[0].url=pageUrl+'?id=7&utm_source=index'
  tabs.setDownloadSource('A',7)
  container.handleTabUrlChanged('A',pageUrl+'?id=7')
  assert.equal(tabs.takeDownloadSource('A'),7)
  tabs.setDownloadSource('A',7)
  container.handleTabUrlChanged('A',pageUrl+'?id=8')
  assert.equal(tabs.takeDownloadSource('A'),0)
})

test('DOM navigation before ArkWeb history callback cannot import B into library article A',async()=>{
  const {tabs,web,dialogs}=setup()
  tabs.setDownloadSource('A',41)
  web.webController.runJavaScript=async()=>['',pageUrl+'/next','B','10.1234/B',...Array(17).fill('')].join('~~#~~')
  await web.prepareWebsiteImport()
  assert.equal(dialogs[0].website.url,pageUrl+'/next')
  assert.equal(dialogs[0].website.sourceId,0)
})

for (const failure of ['port unavailable','JS error','extractor rejection']) {
  test('HTML fallback releases A before B after '+failure,async()=>{
    const {env,tabs,web,attached,bag}=setup()
    tabs.setDownloadSource('A',41)
    web.h5PortReady=failure!=='port unavailable'
    if(failure==='JS error') web.webController.runJavaScript=(_js,cb)=>cb(Error('detached'))
    if(failure==='extractor rejection') env.PdfExtractor.extractPdfViaMessagePort=async()=>{throw Error('unavailable')}
    web.begin()
    web.html()
    await next()
    assert.equal(web.isFetchingPdf,false)
    assert.equal(web.downloadArticleId,0)
    assert.equal(web.pdfFetchBridge,null)
    assert.equal(bag.browserPdfStatus,'41:')
    tabs.setDownloadSource('A',42)
    web.begin(pageUrl+'/B.pdf')
    web.finish()
    await web.saved
    assert.deepEqual(attached.map(a=>a.itemId),[42])
  })
}

test('a cancelled HTML retry cannot complete or fail the next download with the same file id',async()=>{
  const {env,web,tabs,attached}=setup()
  let release
  env.PdfExtractor.extractPdfViaMessagePort=()=>new Promise(r=>{release=r})
  tabs.setDownloadSource('A',41)
  web.begin()
  web.html()
  web.cancelPdfNavigation()
  tabs.setDownloadSource('A',42)
  web.begin(pageUrl+'/B.pdf')
  release('Storage/11223344/original.pdf')
  await next()
  assert.equal(web.downloadArticleId,42)
  assert.equal(attached.length,0)
  web.finish()
  await web.saved
  assert.deepEqual(attached.map(a=>a.itemId),[42])
})

test('the bridge still publishes once through its own completion promise',async()=>{
  const {web,tabs,attached}=setup()
  tabs.setDownloadSource('A',41)
  web.h5PortReady=true
  web.webController.runJavaScript=(_js,cb)=>cb(null,'')
  web.begin()
  web.html()
  web.pdfFetchBridge.onTransferComplete('Storage/11223344/original.pdf','11223344')
  await next()
  await web.saved
  assert.deepEqual(attached.map(a=>a.itemId),[41])
  assert.equal(web.pdfFetchBridge,null)
})

test('a bridge that never sees the first byte times out and releases the source',async()=>{
  let check
  const {web,tabs}=setup({setInterval:f=>{check=f;return 1},clearInterval:noop})
  web.h5PortReady=true
  web.webController.runJavaScript=(_js,cb)=>cb(null,'')
  tabs.setDownloadSource('A',41)
  web.begin()
  web.html()
  web.pdfFetchBridge.lastChunkTime-=31000
  check()
  await next()
  assert.equal(web.pdfFetchBridge,null)
  assert.equal(web.downloadArticleId,0)
  assert.equal(web.isFetchingPdf,false)
})

test('an old file-id lookup cannot start its delegate or overwrite a newer download',async()=>{
  const {web,tabs,env}=setup()
  let release
  env.StorageService.generateHexId=()=>new Promise(r=>{release=r})
  delete web.startIncomingDownload
  tabs.setDownloadSource('A',41)
  web.begin()
  const old=web.activeDownloadItem
  let started=false
  old.start=()=>started=true
  web.fail()
  web.startIncomingDownload=async()=>{web.downloadHexId='77777777'}
  tabs.setDownloadSource('A',42)
  web.begin(pageUrl+'/new')
  release('11111111')
  await next()
  assert.equal(started,false)
  assert.equal(web.downloadHexId,'77777777')
  assert.equal(web.downloadArticleId,42)
})

for(const order of ['metadata','PDF']) {
  test('empty citation fields preserve a completed download, first result = '+order,async()=>{
    const {web,created,attached,discarded}=setup()
    web.pageTitle='Captured article'
    web.webController.runJavaScript=async()=>['',pageUrl,...Array(19).fill('')].join('~~#~~')
    web.begin()
    if(order==='metadata') await next()
    assert.equal(created.length,0)
    web.finish()
    web.disposed=true
    web.translateGeneration++
    await web.saved
    assert.deepEqual(created.map(a=>[a.title,a.link]),[['Captured article',pageUrl]])
    assert.deepEqual(attached.map(a=>a.itemId),[71])
    assert.deepEqual(discarded,[])
  })
}

test('no minimal article is created for a failed download without metadata',async()=>{
  const {web,created,attached}=setup()
  web.webController.runJavaScript=async()=>['',pageUrl,...Array(19).fill('')].join('~~#~~')
  web.begin()
  const req=web.downloadOwner
  await next()
  web.fail()
  assert.equal(await req.owner,0)
  assert.deepEqual(created,[])
  assert.deepEqual(attached,[])
})

for(const success of [false,true])test('browser direct PDF with no metadata waits for completion, success='+success,async()=>{
  const {web,tabs,page,created,attached}=setup()
  const url=pageUrl+'.pdf'
  web.currentUrl=page.browserCurrentUrl=tabs.tabs[0].url=url
  web.webController.runJavaScript=async()=>['',url,...Array(19).fill('')].join('~~#~~')
  web.begin(url)
  const req=web.downloadOwner
  await next()
  assert.equal(created.length,0)
  if(success){web.finish();await web.saved}else web.fail()
  assert.equal(await req.owner,success?71:0)
  assert.equal(created.length,success?1:0)
  assert.equal(attached.length,success?1:0)
})

for(const phase of ['missing','insert','event','sync','ok']){
  test('browser URL-only download commits the article and PDF together: '+phase,async t=>{
    const {D,db,env,web,tabs,page,dialog,dialogs,bag}=sqlite(t)
    const url=pageUrl+'.pdf'
    env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
    web.currentUrl=page.browserCurrentUrl=tabs.tabs[0].url=url
    web.webController.runJavaScript=async()=>['',url,...Array(19).fill('')].join('~~#~~')
    web.begin(url)
    const req=web.downloadOwner
    await next()
    if(phase==='insert')env.DBHelper.insertAttachment=async()=>{throw Error('busy')}
    if(phase==='event')db.exec("CREATE TRIGGER broken BEFORE INSERT ON cloud_sync_events WHEN NEW.attachmentId!='' BEGIN SELECT RAISE(ABORT,'busy'); END")
    if(phase==='sync')env.StorageService.syncLibraryStructure=async()=>false
    web.finish()
    if(phase==='missing')env.StorageService.resolveIncomingFilePath=()=>''
    await web.saved
    Object.assign(dialog,dialogs[0],{importDoi:url})
    dialog.startImport()
    await next()
    const committed=phase==='ok'||phase==='sync'
    assert.equal(await req.owner,committed?72:0)
    assert.equal(dialog.importResult.status,phase==='ok'?'imported_with_pdf':'error')
    assert.equal(db.prepare('SELECT count(*) n FROM local_articles WHERE id>71').get().n,committed?1:0)
    assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,committed?2:0)
    assert.equal((await D.queryPrimaryAttachment(72))?.id,committed?'11223344':undefined)
    assert.equal(bag.browserPdfStatus,phase==='ok'?'72:11223344':phase==='sync'?'72:':undefined)
  })
}

for(const mode of ['normal','denied','replaced','occupied']){
  test('browser title rename preserves validated bytes and existing files: '+mode,async t=>{
    const {D,env,save,bag,discarded}=sqlite(t)
    const old='Storage/11111111/original.pdf',renamed='Storage/11111111/Readable.pdf'
    const files=new Map([[old,10]])
    if(mode==='occupied')files.set(renamed,30)
    env.StorageService.buildPdfFileName=()=> 'Readable.pdf'
    env.StorageService.resolveIncomingFilePath=p=>files.has(p)?p:''
    env.fs.statSync=p=>({size:1234,mtime:10,ctime:10,ino:files.get(p)})
    env.fs.renameSync=(p,q)=>{
      if(mode==='denied')throw Error('denied')
      files.set(q,mode==='replaced'?20:files.get(p))
      files.delete(p)
    }
    await save('11111111')
    const primary=await D.queryPrimaryAttachment(71)
    if(mode==='replaced'){
      assert.equal(primary,null)
      assert.equal((await D.queryActiveLiteratureItemById(72)).filePath,renamed)
      assert.equal(files.get(renamed),20)
      assert.equal(bag.browserPdfStatus,'71:')
    }else{
      assert.equal(primary.relativePath,mode==='normal'?renamed:old)
      assert.equal(files.get(primary.relativePath),10)
      assert.equal(bag.browserPdfStatus,'71:11111111')
      if(mode==='occupied')assert.equal(files.get(renamed),30)
    }
    assert.deepEqual(discarded,[])
  })
}

for(const order of ['dialog','PDF']) {
  test('publication retry repairs a metadata error when first result = '+order,async()=>{
    const {env,web,dialogs,dialog,bag}=setup()
    let count=0
    env.StorageService.syncLibraryStructure=async()=>++count>1
    web.begin()
    await next()
    Object.assign(dialog,dialogs[0])
    if(order==='dialog') {
      dialog.startImport()
      await next()
      assert.equal(dialog.importState,'error')
      dialog.browserPdfStatus='71:87654321'
      dialog.onPdfStatusChanged()
      assert.equal(dialog.importState,'error')
    }
    web.finish()
    await web.saved
    if(order==='dialog') {
      dialog.browserPdfStatus=bag.browserPdfStatus
      dialog.onPdfStatusChanged()
    } else {
      dialog.browserPdfStatus='88:11111111'
      dialog.startImport()
      await next()
    }
    assert.equal(dialog.importState,'preview')
    assert.equal(dialog.importResult.status,'imported_with_pdf')
    assert.equal(dialog.importResult.hexId,'11223344')
    assert.equal(dialog.errorMessage,'')
  })
}

test('two failed publication attempts keep the error visible',async()=>{
  const {env,web,dialogs,dialog,bag}=setup()
  env.StorageService.syncLibraryStructure=async()=>false
  web.begin()
  web.finish()
  await web.saved
  Object.assign(dialog,dialogs[0])
  dialog.startImport()
  await next()
  dialog.browserPdfStatus=bag.browserPdfStatus
  dialog.onPdfStatusChanged()
  assert.equal(dialog.importState,'error')
  assert.equal(dialog.importResult.status,'error')
})

function sqlite(t) {
  const f=setup()
  const db=new DatabaseSync(':memory:')
  t.after(()=>db.close())
  class RdbPredicates {
    constructor(table){this.table=table;this.filters={}}
    equalTo(k,v){this.filters[k]=v;return this}
    and(){return this}
    beginWrap(){return this}
    or(){return this}
    isNull(k){this.nullable=k;return this}
    endWrap(){return this}
  }
  const {D,schema}=load(source('model/DBHelper'),{
    relationalStore:{RdbPredicates,SecurityLevel:{},ConflictResolution:{}},
    hilog:f.env.hilog,Attachment:f.env.Attachment,AppStorage:f.env.AppStorage,LiteratureItem:f.env.LiteratureItem
  },'({D:DBHelper,schema:[SQL_CREATE_ATTACHMENTS_TABLE,SQL_CREATE_CLOUD_SYNC_EVENTS_TABLE,SQL_CREATE_LOCAL_ARTICLES_TABLE,'+
    'SQL_CREATE_CLOUD_SYNC_OBJECTS_TABLE,SQL_CREATE_CLOUD_SYNC_TOMBSTONES_TABLE,SQL_CREATE_COLLECTION_ARTICLES_TABLE,SQL_CREATE_COLLECTIONS_TABLE,'+
    'SQL_CREATE_NOTES_TABLE,SQL_CREATE_NOTE_REVISIONS_TABLE,SQL_CREATE_AI_CHATS_TABLE,SQL_CREATE_AI_MESSAGES_TABLE,SQL_CREATE_PDF_READING_STATES_TABLE,'+
    'SQL_CREATE_PDF_ANNOTATIONS_TABLE,SQL_CREATE_TAGS_TABLE,SQL_CREATE_ARTICLE_TAGS_TABLE,'+
    'SQL_CREATE_ITEM_SYNC_KEYS_TABLE,SQL_CREATE_APP_METADATA_TABLE,SQL_CREATE_EXTERNAL_MANAGED_PATHS_TABLE]})')
  db.exec(schema.join(';')+'; ALTER TABLE local_articles ADD COLUMN hasPrimaryAttachment INTEGER DEFAULT 0; '+
    'ALTER TABLE collections ADD COLUMN dateModified INTEGER DEFAULT 0; INSERT INTO collections(id) VALUES(1),(2);'+
    'INSERT INTO local_articles(id) VALUES(71)')
  D.store={
    beginTransaction:()=>db.exec('BEGIN'),commit:()=>db.exec('COMMIT'),rollBack:()=>db.exec('ROLLBACK'),
    query:(p,columns)=>D.store.querySql('SELECT '+columns.join(',')+' FROM '+p.table+
      ' WHERE '+Object.keys(p.filters).map(k=>k+'=?').join(' AND '),Object.values(p.filters)),
    delete:p=>db.prepare('DELETE FROM '+p.table+' WHERE '+Object.keys(p.filters).map(k=>k+'=?').join(' AND '))
      .run(...Object.values(p.filters)).changes,
    querySql:(sql,args=[])=>{
      const data=db.prepare(sql).all(...args)
      let row
      return {goToNextRow:()=>!!(row=data.shift()),getColumnIndex:k=>Object.keys(row).indexOf(k),
        isColumnNull:i=>Object.values(row)[i]===null,getString:i=>Object.values(row)[i],getLong:i=>Object.values(row)[i],close:noop}
    },
    executeSql:(sql,args=[])=>db.prepare(sql).run(...args),
    insert:(table,values)=>db.prepare('INSERT INTO '+table+' ('+Object.keys(values).join(',')+') VALUES ('+
      Object.keys(values).map(()=>'?').join(',')+')').run(...Object.values(values)).lastInsertRowid,
    update:(values,p)=>db.prepare('UPDATE '+p.table+' SET '+Object.keys(values).map(k=>k+'=?').join(',')+
      ' WHERE '+Object.keys(p.filters).map(k=>k===p.nullable?'('+k+'=? OR '+k+' IS NULL)':k+'=?')
        .join(' AND ')).run(...Object.values(values),...Object.values(p.filters)).changes
  }
  Object.assign(f.env.DBHelper,{insertAttachment:D.insertAttachment,queryPrimaryAttachment:D.queryPrimaryAttachment,
    queryAttachmentById:D.queryAttachmentById,retainFailedImportFile:D.retainFailedImportFile,
    clearRecoveryFragment:D.clearRecoveryFragment,
    queryActiveLiteratureItemById:D.queryActiveLiteratureItemById,isCurrentDownload:D.isCurrentDownload,
    updateSmartImportMetadata:D.updateSmartImportMetadata,deleteAttachment:D.deleteAttachment,importDoi:D.importDoi})
  const save=id=>f.page.handlePdfFetchComplete('Storage/'+id+'/original.pdf',id,71)
  return {...f,D,db,save}
}

test('attachment, path and flag roll back with a failed sync-event insert',async t=>{
  const {db,save,discarded}=sqlite(t)
  db.exec("CREATE TRIGGER fail BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'disk full'); END")
  await save('11111111')
  assert.equal(db.prepare('SELECT count(*) AS n FROM attachments').get().n,0)
  const row=db.prepare('SELECT * FROM local_articles').get()
  assert.equal(row.hasPrimaryAttachment,0)
  assert.equal(row.filePath,'')
  assert.equal(discarded.length,1)
})

test('simultaneous completions publish one matching primary, path and durable event',async t=>{
  const {D,db,save,discarded}=sqlite(t)
  D.notifyCloudChange=()=>{throw Error('UI detached')}
  await Promise.all([save('11111111'),save('22222222')])
  const rows=db.prepare('SELECT * FROM attachments WHERE isPrimary=1').all()
  assert.equal(rows.length,1)
  assert.equal(db.prepare('SELECT filePath FROM local_articles').get().filePath,rows[0].relativePath)
  assert.deepEqual(db.prepare('SELECT attachmentId FROM cloud_sync_events').all().map(r=>r.attachmentId),[rows[0].id])
  assert.equal(discarded.length,1)
  assert.notEqual(discarded[0],rows[0].relativePath)
})

test('picker replacement checks the previous id and preserves secondary attachments',async t=>{
  const {D,db,save}=sqlite(t)
  await save('11111111')
  const primary=await D.queryPrimaryAttachment(71)
  const later=id=>({...primary,id,relativePath:'Storage/'+id+'/original.pdf'})
  await D.insertAttachment({...later('22222222'),isPrimary:false},false)
  await D.insertAttachment(later('33333333'),true,primary.id)
  await assert.rejects(D.insertAttachment(later('44444444'),true,primary.id))
  assert.deepEqual(db.prepare('SELECT id,isPrimary FROM attachments ORDER BY id').all().map(a=>[a.id,a.isPrimary]),
    [['11111111',0],['22222222',0],['33333333',1]])
  assert.equal(db.prepare('SELECT filePath FROM local_articles').get().filePath,later('33333333').relativePath)
})

test('metadata enrichment cannot erase a concurrent primary file, flags or reading state',async t=>{
  const {D,env,db,save,web,discarded}=sqlite(t)
  D.notifyCloudChange=()=>{throw Error('component detached')}
  const original=new env.LiteratureItem()
  original.id=71
  original.filePath='old/missing.pdf'
  env.StorageService.resolveLegacyFilePath=()=>''
  env.DBHelper.queryLocalArticleByDoi=async()=>original
  let race=true
  env.DBHelper.queryPrimaryAttachment=async id=>{
    const snapshot=await D.queryPrimaryAttachment(id)
    if(race) {
      race=false
      await save('11111111')
      db.exec('UPDATE local_articles SET readStatus=2, isStarred=1')
    }
    return snapshot
  }
  web.begin()
  web.finish()
  await web.saved
  const row=db.prepare('SELECT * FROM local_articles').get()
  assert.equal(row.title,'Live page')
  assert.equal(row.filePath,'Storage/11111111/original.pdf')
  assert.equal(row.hasPrimaryAttachment,1)
  assert.equal(row.readStatus,2)
  assert.equal(row.isStarred,1)
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  assert.deepEqual(discarded,['Storage/11223344/original.pdf'])
})

test('metadata clears only the observed missing path, never a refreshed primary with the same path',async t=>{
  const {D,env,db,save}=sqlite(t)
  const item=new env.LiteratureItem()
  item.id=71
  db.exec("UPDATE local_articles SET filePath='old.pdf',hasPrimaryAttachment=1")
  await D.updateSmartImportMetadata(item,'old.pdf')
  const read=()=>db.prepare('SELECT filePath,hasPrimaryAttachment FROM local_articles').get()
  assert.equal(read().filePath,'')
  assert.equal(read().hasPrimaryAttachment,0)
  await save('11111111')
  const current=read().filePath
  await D.updateSmartImportMetadata(item,current)
  assert.equal(read().filePath,current)
  assert.equal(read().hasPrimaryAttachment,1)
})

test('deleting an attachment and publishing another keep the cached flag and tombstone consistent',async t=>{
  const {D,db,save}=sqlite(t)
  await save('11111111')
  db.exec("INSERT INTO cloud_sync_objects(objectKey,itemId,attachmentId,remotePath) VALUES('item',71,'11111111','remote')")
  const primary=await D.queryPrimaryAttachment(71)
  const newer={...primary,id:'22222222',relativePath:'Storage/22222222/original.pdf'}
  await Promise.all([D.deleteAttachment(primary.id),D.insertAttachment(newer,true,'')])
  const row=db.prepare('SELECT * FROM local_articles').get()
  assert.equal(row.filePath,newer.relativePath)
  assert.equal(row.hasPrimaryAttachment,1)
  assert.equal(db.prepare('SELECT attachmentId FROM cloud_sync_tombstones').get().attachmentId,primary.id)
  assert.equal(db.prepare("SELECT count(*) AS n FROM cloud_sync_events WHERE operation='delete'").get().n,1)
  await D.deleteAttachment(newer.id,false)
  assert.equal(db.prepare('SELECT hasPrimaryAttachment AS n FROM local_articles').get().n,0)
  assert.equal(db.prepare("SELECT count(*) AS n FROM cloud_sync_events WHERE operation='delete'").get().n,1)
})

test('a closed page with just a journal name never claims another paper by Crossref rank',async()=>{
  const {env,web,created,attached}=setup()
  let queries=0
  env.DoiService.searchDoiByQuery=env.DoiService.searchDoiByExactTitle=async()=>{queries++;return '10.1234/wrong'}
  env.DBHelper.queryLocalArticleByDoi=async()=>Object.assign(new env.LiteratureItem(),{id:42})
  web.pageTitle='Captured article'
  web.webController.runJavaScript=async()=>['',pageUrl,'','','','Science',...Array(15).fill('')].join('~~#~~')
  web.begin()
  await next()
  web.finish()
  web.disposed=true
  await web.saved
  assert.equal(queries,0)
  assert.deepEqual(created.map(r=>[r.title,r.doi,r.link]),[['Captured article','',pageUrl]])
  assert.deepEqual(attached.map(a=>a.itemId),[71])
})

test('title-only lookup still accepts an exact article title',async()=>{
  const {env,web,created}=setup()
  const title='A study on a specific topic'
  env.DoiService.searchDoiByExactTitle=async name=>name===title?'10.1234/exact':''
  web.webController.runJavaScript=async()=>['',pageUrl,title,'','','Science',...Array(15).fill('')].join('~~#~~')
  web.begin()
  web.finish()
  await web.saved
  assert.deepEqual(created.map(r=>[r.title,r.doi]),[[title,'10.1234/exact']])
})

for(const published of [true,false]){
  test('a competing primary in the incoming folder requires a new publication receipt, success='+published,async()=>{
    const {env,web,dialogs,dialog,bag}=setup()
    let tries=0
    env.StorageService.syncLibraryStructure=async()=>++tries>1 && published
    env.StorageService.resolveAttachmentPath=()=> '/store/.citeora-incoming/11111111/file.pdf'
    env.DBHelper.queryPrimaryAttachment=async()=>({id:'11111111',itemId:71})
    env.DBHelper.queryActiveLiteratureItemById=async()=>({id:71,title:'Live page',doi:'10.1234/test'})
    web.begin()
    web.finish()
    await web.saved
    Object.assign(dialog,dialogs[0])
    dialog.startImport()
    await next()
    assert.equal(tries,2)
    assert.equal(bag.browserPdfStatus,published?'71:11111111':'71:')
    assert.equal(dialog.importResult.status,published?'imported_with_pdf':'error')
  })
}

test('successful library refresh alone cannot publish an incoming PDF omitted from the managed index',async()=>{
  const {web,env,bag}=setup()
  const Storage=load('class StorageService {'+part('services/StorageService',
    '  static async isAttachmentPublished(', '  /** Resolve an attachment only')+'}',
    {DBHelper:env.DBHelper,fs:env.fs},'StorageService')
  env.StorageService.isAttachmentPublished=Storage.isAttachmentPublished
  env.DBHelper.queryPrimaryAttachment=async()=>({id:'11111111',itemId:71,fileSize:1234})
  Object.assign(Storage,{isExternalStorage:()=>true,externalPermissionHealthy:true,
    findManagedExternalAttachmentPath:()=>''})
  env.StorageService.resolveAttachmentPath=()=> '/store/.citeora-incoming/11111111/file.pdf'
  web.begin()
  web.finish()
  await web.saved
  assert.equal(bag.browserPdfStatus,'71:')
  Storage.findManagedExternalAttachmentPath=()=>'/library/item/file.pdf'
  assert.equal(await Storage.isAttachmentPublished(71,'11111111'),true)
  assert.equal(await Storage.isAttachmentPublished(71,'11223344'),false)
  env.fs.statSync=()=>({size:213})
  assert.equal(await Storage.isAttachmentPublished(71,'11111111'),false)
  Storage.isExternalStorage=()=>false
  Storage.resolveAttachmentPath=(_,ctx)=>ctx.filesDir+'/paper.pdf'
  assert.equal(await Storage.isAttachmentPublished(71,'11111111'),false)
  assert.equal(await Storage.isAttachmentPublished(71,'11111111',{filesDir:'/private'}),false)
  env.fs.statSync=p=>({size:p==='/private/paper.pdf'?1234:0})
  assert.equal(await Storage.isAttachmentPublished(71,'11111111',{filesDir:'/private'}),true)
})

test('lookup failure with a duplicate DOI does not overwrite a curated record or create an edit',async t=>{
  const {D,db,save,env}=sqlite(t)
  await save('11111111')
  db.exec("UPDATE local_articles SET title='Real Title',author='Jane',year=2020,doi='10.1234/study',"+
    "link='https://journal.test/study',itemType='book',dateModified=10")
  env.DBHelper.queryLocalArticleByDoi=()=>D.queryActiveLiteratureItemById(71)
  const result=await env.SmartImportService.smartImport('10.1234/study',{})
  assert.equal(result.status,'duplicate')
  for(const row of [result.article,await D.queryActiveLiteratureItemById(71)]){
    assert.deepEqual([row.title,row.author,row.year,row.itemType,row.dateModified],
      ['Real Title','Jane',2020,'book',10])
  }
  assert.equal(db.prepare("SELECT count(*) n FROM cloud_sync_events WHERE operation='update'").get().n,0)
})

test('enrichment upgrades a placeholder but preserves concurrent manual edits',async t=>{
  const {D,db,env}=sqlite(t)
  db.exec("UPDATE local_articles SET title='10.1234/test',doi='10.1234/test',author='manual',dateModified=4")
  const item=Object.assign(new env.LiteratureItem(),{id:71,title:'Actual title',doi:'10.1234/test',
    year:2022,author:'retrieved',volume:'6'})
  const changed=await D.updateSmartImportMetadata(item)
  assert.deepEqual([changed.title,changed.author,changed.year,changed.volume],['Actual title','manual',2022,'6'])
  db.exec("UPDATE local_articles SET title='Curated'")
  assert.equal((await D.updateSmartImportMetadata(item)).title,'Curated')
})

for(const method of ['smartImport','smartImportByDoi']){
  test(method+' leaves an inaccessible PDF and its path intact after network failure',async t=>{
    const {D,db,save,env}=sqlite(t)
    await save('11111111')
    db.exec("UPDATE local_articles SET doi='10.1234/study',title='Curated',author='Jane',year=2020")
    env.DBHelper.queryLocalArticleByDoi=()=>D.queryActiveLiteratureItemById(71)
    Object.assign(env.StorageService,{resolveAttachmentPath:()=>'',resolveLegacyFilePath:()=>'',
      isExternalStorageAvailable:()=>false,syncLibraryStructure:async()=>false})
    env.SmartImportService.fetchOaPdfUrl=async()=>''
    env.SmartImportService.constructPublisherPdfUrl=()=>''
    env.SmartImportService.downloadPdf=async()=>''
    const result=await env.SmartImportService[method]('10.1234/study',{})
    assert.equal(result.status,'error')
    const row=await D.queryActiveLiteratureItemById(71)
    assert.deepEqual([row.title,row.author,row.year,row.hasPrimaryAttachment,row.filePath],
      ['Curated','Jane',2020,true,'Storage/11111111/original.pdf'])
    assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
    assert.equal(db.prepare("SELECT count(*) n FROM cloud_sync_events WHERE operation='delete'").get().n,0)
  })
}

test('a missing primary is retired only after a successful replacement',async t=>{
  const {D,db,save,env}=sqlite(t)
  await save('11111111')
  env.StorageService.resolveAttachmentPath=a=>a.id==='11111111'?'':'/new'
  env.StorageService.isExternalStorageAvailable=()=>false
  await save('22222222')
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  env.StorageService.isExternalStorageAvailable=()=>true
  db.exec("CREATE TRIGGER fail BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'disk full'); END")
  await save('33333333')
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  db.exec("DROP TRIGGER fail")
  await save('44444444')
  assert.equal((await D.queryPrimaryAttachment(71)).id,'44444444')
  assert.equal(db.prepare('SELECT count(*) n FROM attachments').get().n,1)
})

test('redirect fallback waits for the fresh document to receive its own message port',async()=>{
  const {web,env,attached}=setup()
  let ack
  Object.assign(web,{messagePorts:[],messagePortGeneration:1,isAwaitingPdfRedirect:true,
    isFetchingPdf:true,downloadHexId:'11223344',downloadArticleId:71,h5PortReady:true})
  Object.assign(web.webController,{
    startDownload(){throw Error('use JS')},runJavaScript:async()=>'listener_set',
    createWebMessagePorts:()=>[{close:noop},{onMessageEvent:f=>{ack=f},close:noop}],
    postMessage:noop
  })
  let called=false
  env.PdfExtractor.extractPdfViaMessagePort=async(...args)=>{
    assert.equal(args.at(-1),true)
    called=true
    return 'Storage/11223344/original.pdf'
  }
  web.endPage({url:'https://journal.test/article.pdf'})
  await next()
  assert.equal(web.h5PortReady,false)
  assert.equal(called,false)
  ack('__citeora_ready__')
  await next()
  await web.saved
  assert.equal(called,true)
  assert.deepEqual(attached.map(a=>a.itemId),[71])
})

test('a failed delete event rolls back attachment, flag and tombstone',async t=>{
  const {D,db,save}=sqlite(t)
  await save('11111111')
  db.exec("INSERT INTO cloud_sync_objects(objectKey,itemId,attachmentId,remotePath) VALUES('item',71,'11111111','remote')")
  db.exec("CREATE TRIGGER fail BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'disk full'); END")
  await assert.rejects(D.deleteAttachment('11111111'))
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  assert.equal(db.prepare('SELECT hasPrimaryAttachment AS n FROM local_articles').get().n,1)
  assert.equal(db.prepare('SELECT count(*) AS n FROM cloud_sync_tombstones').get().n,0)
})

test('exact-title lookup distinguishes scripts, canonical accents and ambiguous matches',async()=>{
  let results=[]
  const Doi=load(source('services/DoiService'),{
    HttpClient:{getText:async()=>JSON.stringify({message:{items:results}})},
    hilog:{info:noop},HttpError:Error
  },'DoiService')
  const make=(title,id)=>({title:[title],DOI:'10.1234/'+id})
  const one='Neural Networks: \u5b9e\u9a8c\u4e00', two='Neural Networks: \u5b9e\u9a8c\u4e8c'
  results=[make(one,'one'),make(two,'two')]
  assert.equal(await Doi.searchDoiByExactTitle(two),'10.1234/two')
  results.push(make(two,'third'))
  assert.equal(await Doi.searchDoiByExactTitle(two),'')
  results=[make('Neural Networks: \u00c9tude','study')]
  assert.equal(await Doi.searchDoiByExactTitle('Neural   Networks: E\u0301tude'),'10.1234/study')
  assert.equal(await Doi.searchDoiByExactTitle('Neural Networks: Etude'),'')
})

test('a DOI change while waiting for metadata rejects late fields before download',async t=>{
  const {env,db,D}=sqlite(t)
  db.exec("UPDATE local_articles SET title='A',doi='10.1234/a'")
  env.DBHelper.queryLocalArticleByDoi=()=>D.queryActiveLiteratureItemById(71)
  env.DoiService.fetchMetadataByDoiEnhanced=async()=>{
    db.exec("UPDATE local_articles SET title='B',doi='10.1234/b'")
    return Object.assign(new env.LiteratureItem(),{title:'A',author:'A',year:2025})
  }
  await assert.rejects(env.SmartImportService.smartImportByDoi('10.1234/a',{}),/DOI changed/)
  const row=await D.queryActiveLiteratureItemById(71)
  assert.deepEqual([row.doi,row.title,row.author,row.year,row.link],['10.1234/b','B','',0,''])
  assert.equal(await D.queryPrimaryAttachment(71),null)
})

test('a DOI change during native download cannot commit bytes or retry against the changed owner',async t=>{
  const {env,db,D,discarded}=sqlite(t)
  db.exec("UPDATE local_articles SET title='A',doi='10.1234/a'")
  env.DBHelper.queryLocalArticleByDoi=()=>D.queryActiveLiteratureItemById(71)
  env.SmartImportService.constructPublisherPdfUrl=()=>'https://journal.test/a.pdf'
  env.SmartImportService.downloadPdf=async()=>{
    db.exec("UPDATE local_articles SET title='B',doi='10.1234/b'")
    return '/mock/download'
  }
  env.StorageService.saveFileToHexStorage=async(id,path,name,itemId)=>({id,itemId,fileName:name,
    relativePath:'Storage/'+id+'/'+name,fileSize:1234,mimeType:'application/pdf',isPrimary:true,createdTime:12})
  env.fs.unlinkSync=noop
  await assert.rejects(env.SmartImportService.smartImportByDoi('10.1234/a',{}),/DOI changed/)
  assert.equal(await D.queryPrimaryAttachment(71),null)
  assert.deepEqual(discarded,['Storage/11223344/original.pdf'])
})

test('browser completion revalidates the DOI captured at metadata handoff',async t=>{
  const {page,db,D,discarded}=sqlite(t)
  db.exec("UPDATE local_articles SET doi='10.1234/b'")
  await page.handlePdfFetchComplete('Storage/11111111/original.pdf','11111111',71,{expectedDoi:'10.1234/a'})
  assert.equal(await D.queryPrimaryAttachment(71),null)
  assert.deepEqual(discarded,['Storage/11111111/original.pdf'])
})

test('a failed retirement event rolls back the entire replacement and leaves a retryable primary',async t=>{
  const {db,D,save,env,discarded}=sqlite(t)
  await save('11111111')
  env.StorageService.resolveAttachmentPath=a=>a.id==='11111111'?'':'/new'
  db.exec("INSERT INTO cloud_sync_objects(objectKey,itemId,attachmentId,remotePath) VALUES('item',71,'11111111','remote');"+
    "CREATE TRIGGER fail BEFORE INSERT ON cloud_sync_events WHEN NEW.operation='delete' BEGIN SELECT RAISE(ABORT,'disk full'); END")
  await save('22222222')
  assert.deepEqual(db.prepare('SELECT id FROM attachments').all().map(r=>r.id),['11111111'])
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  assert.equal(db.prepare('SELECT count(*) AS n FROM cloud_sync_tombstones').get().n,0)
  assert.deepEqual(discarded,['Storage/22222222/original.pdf'])
  db.exec('DROP TRIGGER fail')
  await save('33333333')
  assert.deepEqual(db.prepare('SELECT id FROM attachments').all().map(r=>r.id),['33333333'])
  assert.equal((await D.queryPrimaryAttachment(71)).id,'33333333')
  assert.equal(db.prepare('SELECT attachmentId FROM cloud_sync_tombstones').get().attachmentId,'11111111')
})

for(const size of [0,32,234])test(size+'-byte external managed file cannot hide a newly staged replacement with the same name',async t=>{
  const {env,db,D,save,discarded}=sqlite(t)
  await save('11111111')
  const direct='/store/item/original.pdf', staged='/store/.citeora-incoming/22222222/original.pdf'
  const Storage=load('class StorageService {'+part('services/StorageService',
    '  private static isSafeManagedRelativePath(', '  // An external folder can contain')+part('services/StorageService',
    '  private static readableWrapper(', '  /** Remove one verified import')+'}',
    {fs:env.fs,PreferencesUtil:{getStorageUri:()=>'/store'},INCOMING_DIR:'.citeora-incoming',
      TRASH_DIR:'.citeora-trash',STORAGE_DIR:'Storage',METADATA_FILE:'metadata.json'},'StorageService')
  Object.assign(Storage,{isExternalStorage:()=>true,externalPermissionHealthy:true,
    findManagedExternalAttachmentPath:()=>direct,normalizeFolderUri:x=>x,uriToPath:x=>x,hasPdfEnvelope:()=>false})
  env.StorageService.resolveIncomingFilePath=()=>staged
  env.StorageService.resolveAttachmentPath=Storage.resolveExternalAttachmentPath
  env.fs.accessSync=path=>path===staged||path===direct
  env.fs.statSync=path=>{
    if(!env.fs.accessSync(path))throw Object.assign(Error('missing'),{code:13900002})
    return {size:path===staged?34567:size}
  }
  await save('22222222')
  const primary=await D.queryPrimaryAttachment(71)
  assert.equal(primary.id,'22222222')
  assert.equal(primary.fileSize,34567)
  assert.equal(Storage.resolveExternalAttachmentPath(primary),staged)
  assert.deepEqual(discarded,[])
  assert.equal(db.prepare('SELECT count(*) n FROM attachments').get().n,1)
})

for(const after of [true,false]){
  test('known duplicate reuses the pending publication receipt, dialog after retry='+after,async t=>{
    const {env,db,D,save,web,dialogs,dialog,bag}=sqlite(t)
    await save('11111111')
    assert.equal(bag.browserPdfStatus,'71:11111111')
    db.exec("UPDATE local_articles SET doi='10.1234/test'")
    env.DBHelper.queryLocalArticleByDoi=()=>D.queryActiveLiteratureItemById(71)
    let calls=0
    env.StorageService.syncLibraryStructure=async()=>++calls>1
    web.begin()
    await next()
    const start=async()=>{Object.assign(dialog,dialogs[0]);dialog.startImport();await next()}
    if(!after)await start()
    assert.equal(bag.browserPdfStatus,'71:pending')
    web.finish()
    await web.saved
    assert.equal(bag.browserPdfStatus,'71:11111111')
    if(after)await start()
    else {dialog.browserPdfStatus=bag.browserPdfStatus;dialog.onPdfStatusChanged()}
    assert.equal(calls,2)
    assert.equal(dialog.importResult.status,'imported_with_pdf')
    assert.equal(dialog.importState,'preview')
  })
}

for(const mode of ['direct','fallback','ncpssd']){
  test(mode+' cannot attach an old PDF after a DOI edit',async t=>{
    const {db,D,web,tabs,discarded}=sqlite(t)
    db.exec("UPDATE local_articles SET doi='10.1234/a'")
    if(mode==='direct')tabs.setDownloadSource('A',71,'10.1234/a')
    else {
      if(mode==='ncpssd')web.currentUrl='https://ncpssd.test/paper'
      web.fetchPdfTrigger=tabs.queuePdf('A',web.currentUrl,71,mode==='ncpssd'?'':pageUrl+'.pdf','11223344','10.1234/a')
      web.onFetchPdfTriggered()
    }
    web.begin()
    db.exec("UPDATE local_articles SET doi='10.1234/b'")
    web.finish()
    await web.saved
    assert.equal(await D.queryPrimaryAttachment(71),null)
    assert.deepEqual(discarded,['Storage/11223344/original.pdf'])
  })
}

for(const size of [1,32,100,101]){
  test('damage check agrees at '+size+' bytes',async t=>{
    const {env,D,save}=sqlite(t)
    // A genuine 101-byte file remains usable. A 101-byte fragment of
    // a longer file is covered independently by the truncation cases.
    env.fs.statSync=()=>({size:Math.max(101,size)})
    await save('11111111')
    env.fs.statSync=p=>({size:p==='/mock'?size:10240})
    await save('22222222')
    assert.equal((await D.queryPrimaryAttachment(71)).id,size>100?'11111111':'22222222')
  })
}

for(const external of [false,true]){
  test('permission failure never retires an old '+(external?'external':'sandbox')+' PDF',async t=>{
    const {env,D,db,save}=sqlite(t)
    env.DBHelper.retainFailedImportFile=D.retainFailedImportFile
    await save('11111111')
    db.exec("INSERT INTO cloud_sync_objects(objectKey,itemId,attachmentId,remotePath) VALUES('item',71,'11111111','remote')")
    const Storage=load('class StorageService {'+
      part('services/StorageService','  private static getManagedItemDirectories(', '  private static managedDirectoryBelongsToItem(')+
      part('services/StorageService','  static resolveAttachmentPath(', '  /** Remove one verified import')+'}',
      {fs:env.fs,PreferencesUtil:{getStorageUri:()=>'/store',getExternalViewRoot:()=>'/store'},
      STORAGE_DIR:'Storage',TRASH_DIR:'trash',INCOMING_DIR:'.citeora-incoming',METADATA_FILE:'metadata.json'},'StorageService')
    Object.assign(Storage,{isExternalStorage:()=>external,externalPermissionHealthy:true,
      getManagedItemDirectories:()=>['11111111'],isSafeManagedRelativePath:()=>true,normalizeFolderUri:x=>x,uriToPath:x=>x})
    env.StorageService.resolveAttachmentPath=Storage.resolveAttachmentPath
    env.fs.accessSync=p=>{if(p.includes('11111111'))throw Object.assign(Error('permission'),{code:13900012});return true}
    await save('22222222')
    assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
    assert.equal((await D.queryPrimaryAttachment(72)).id,'22222222')
    assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_tombstones').get().n,0)
    env.fs.accessSync=p=>{if(p.includes('11111111'))throw Object.assign(Error('missing'),{code:13900002});return true}
    await save('33333333')
    assert.equal((await D.queryPrimaryAttachment(71)).id,'33333333')
  })
}

test('DOI lookup matches historical mixed case and URL prefixes but excludes trash',async t=>{
  const {db,D}=sqlite(t)
  for(const doi of ['10.1234/UPPER',' HTTPS://doi.org/10.1234/Upper ','doi: 10.1234/Upper']){
    db.prepare('UPDATE local_articles SET doi=?').run(doi)
    assert.equal((await D.queryLocalArticleByDoi('10.1234/upper'))?.id,71)
  }
  db.exec('UPDATE local_articles SET deletedAt=10')
  assert.equal(await D.queryLocalArticleByDoi('10.1234/upper'),null)
})

test('simultaneous page imports of one DOI reuse a single article and create event',async t=>{
  const {env,D,db}=sqlite(t)
  Object.assign(env.DBHelper,{insertLiteratureItem:D.insertLiteratureItem})
  const run=()=>env.SmartImportService.smartImport(pageUrl,{},0,JSON.stringify({sourceUrl:pageUrl,
    title:'Test',doi:'10.1234/test'}),true)
  const results=await Promise.all([run(),run()])
  assert.ok(results[0].articleId>0)
  assert.equal(results[0].articleId,results[1].articleId)
  assert.equal(results.filter(x=>x.createdNewItem).length,1)
  assert.equal(db.prepare("SELECT count(*) n FROM local_articles WHERE doi='10.1234/test'").get().n,1)
  assert.equal(db.prepare("SELECT count(*) n FROM cloud_sync_events WHERE operation='create'").get().n,1)
})

test('normalized DOI agrees across archive, browser completion, and interactive lookup',async t=>{
  const {db,D,page}=sqlite(t)
  db.exec('CREATE INDEX test_doi ON local_articles('+D.doiColumn()+')')
  for(const raw of ['doi:   10.1234/UPPER',' \tdoi:\tHTTP://dx.doi.org/10.1234/Upper ','DOI:\u00a010.1234/upper']){
    db.prepare('UPDATE local_articles SET doi=?').run(raw)
    const probe={title:'',author:'',link:'',doi:'10.1234/upper'}
    assert.equal((await D.queryLocalArticleByDoi(probe.doi)).id,71)
    assert.equal(await D.findLiteratureItemIdByIdentity(probe),71)
    assert.equal(D.importDoi(raw),probe.doi)
  }
  await page.handlePdfFetchComplete('Storage/11111111/original.pdf','11111111',71,
    {expectedDoi:'https://doi.org/10.1234/UPPER'})
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
})

test('a targeted metadata update cannot take ownership of another article DOI',async t=>{
  const {db,D,env}=sqlite(t)
  db.exec("INSERT INTO local_articles(id,doi) VALUES(72,'doi:   10.1234/TEST')")
  Object.assign(env.DBHelper,{queryLocalArticleById:D.queryLocalArticleById,queryLocalArticleByDoi:D.queryLocalArticleByDoi})
  await assert.rejects(env.SmartImportService.smartImportByDoi('10.1234/test',{},71),/DOI/)
  assert.equal((await D.queryLiteratureItemById(71)).doi,'')
  assert.equal((await D.queryLocalArticleByDoi('10.1234/test')).id,72)
  assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,0)
})

test('two native DOI downloads report the same committed primary, and discard the other file',async t=>{
  const {env,db,D,discarded}=sqlite(t)
  env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
  let hex=0
  env.SmartImportService.constructPublisherPdfUrl=()=>'https://journal.test/a.pdf'
  env.SmartImportService.downloadPdf=async()=>'/mock/download'
  env.StorageService.generateHexId=()=>String(++hex).repeat(8)
  env.StorageService.saveFileToHexStorage=async(id,path,name,itemId)=>({id,itemId,fileName:name,
    relativePath:'Storage/'+id+'/'+name,fileSize:1234,mimeType:'application/pdf',isPrimary:true,createdTime:12})
  env.fs.unlinkSync=noop
  const run=()=>env.SmartImportService.smartImportByDoi('10.1234/test',{})
  const results=await Promise.all([run(),run()])
  const primary=await D.queryPrimaryAttachment(results[0].articleId)
  assert.equal(db.prepare('SELECT count(*) n FROM attachments').get().n,1)
  assert.equal(discarded.length,1)
  for (const r of results) {
    assert.equal(r.status,'imported_with_pdf')
    assert.equal(r.hexId,primary.id)
    assert.equal(r.articleId,primary.itemId)
  }
})

function confirmationFixture(t){
  const f=sqlite(t)
  const {D,env}=f
  const Dialog=load(part('components/SmartImportDialog','class ImportConfirmationChanges','@CustomDialog')+
    'class Dialog {'+part('components/SmartImportDialog','  private async confirmPendingBibtex(', '  private async loadCollections(')+
    part('components/SmartImportDialog','  private async confirmImport()', '  private getDoneStatusText(')+'}',{...env,DBHelper:D},'Dialog')
  const make=(id,items=[])=>Object.assign(new Dialog(),{pendingBibtexItems:items,selectedCollectionId:id,
    importResult:new env.SmartImportResult(),onImported:noop,controller:{close:noop}})
  const bib=()=>Object.assign(new env.LiteratureItem(),{title:'Test',doi:'10.1234/test'})
  return {...f,make,bib}
}

test('failed creator publication preserves another confirmation, its PDF and user note',async t=>{
  const {db,D,env,make,page}=confirmationFixture(t)
  env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
  const run=()=>env.SmartImportService.smartImport(pageUrl,{},0,JSON.stringify({sourceUrl:pageUrl,title:'Test',doi:'10.1234/test'}),true)
  const results=await Promise.all([run(),run()])
  const creator=make(1),second=make(2)
  creator.importResult=results.find(r=>r.createdNewItem)
  second.importResult=results.find(r=>!r.createdNewItem)
  const id=creator.importResult.articleId
  assert.equal(id,second.importResult.articleId)
  await second.confirmImport()
  await page.handlePdfFetchComplete('Storage/11111111/original.pdf','11111111',id)
  db.prepare("INSERT INTO notes(articleId,content) VALUES(?,'user')").run(id)
  env.StorageService.syncLibraryStructure=async()=>false
  await creator.confirmImport()
  assert.equal(creator.hasCategoryError,true)
  assert.ok(await D.queryActiveLiteratureItemById(id))
  assert.equal((await D.queryPrimaryAttachment(id)).id,'11111111')
  assert.equal(db.prepare('SELECT content FROM notes WHERE articleId=?').get(id).content,'user')
  assert.deepEqual(db.prepare('SELECT collectionId FROM collection_articles WHERE articleId=?').all(id).map(x=>x.collectionId),[2])
  env.StorageService.syncLibraryStructure=async()=>true
  await creator.confirmImport()
  assert.equal(db.prepare('SELECT count(*) n FROM collection_articles WHERE articleId=?').get(id).n,2)
})

test('two overlapping BibTeX saves recheck the DOI inside the write transaction',async t=>{
  const {make,db,bib}=confirmationFixture(t)
  const a=make(1,[bib()]),b=make(2,[bib()])
  const submit=view=>view.confirmPendingBibtex({collectionId:view.selectedCollectionId,links:[]})
  const ids=await Promise.all([submit(a),submit(b)])
  assert.equal(ids[0],ids[1])
  assert.equal(db.prepare('SELECT count(*) n FROM collection_articles').get().n,2)
  assert.equal(db.prepare("SELECT count(*) n FROM local_articles WHERE doi='10.1234/test'").get().n,1)
})

test('BibTeX rollback removes an unchanged insert but preserves an intervening edit',async t=>{
  for(const edited of [true,false]){
    const {make,db,bib,env}=confirmationFixture(t)
    const a=make(1,[bib()])
    env.StorageService.syncLibraryStructure=async()=>{
      if(edited)db.exec("INSERT INTO notes(articleId,content) VALUES(72,'private')")
      return false
    }
    await a.confirmImport()
    assert.equal(a.hasCategoryError,true)
    assert.equal(db.prepare('SELECT count(*) n FROM local_articles WHERE id=72').get().n,Number(edited))
    assert.equal(db.prepare('SELECT count(*) n FROM notes WHERE articleId=72').get().n,Number(edited))
    assert.equal(db.prepare('SELECT count(*) n FROM collection_articles').get().n,0)
    if(!edited)assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,0)
  }
})

test('web metadata uses an explicit DOI before title lookup, including prefixed values',async t=>{
  const {env,db,D}=sqlite(t)
  db.exec("UPDATE local_articles SET doi='10.1234/right',title='Right'")
  Object.assign(env.DBHelper,{queryLocalArticleByDoi:D.queryLocalArticleByDoi,insertLiteratureItem:D.insertLiteratureItem})
  let searches=0
  env.DoiService.searchDoiByExactTitle=async()=>{ searches++;return '10.1234/wrong' }
  for(const doi of ['doi:    10.1234/right',' HTTPS://doi.org/10.1234/RIGHT','doi: \t http://dx.doi.org/10.1234/Right']){
    const result=await env.SmartImportService.smartImport(pageUrl,{},0,JSON.stringify({sourceUrl:pageUrl,
      title:'Right',doi}),true)
    assert.equal(result.articleId,71)
    assert.equal(result.article.doi,'10.1234/right')
  }
  assert.equal(searches,0)
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
})

test('browser download race reports the committed attachment to both callers',async t=>{
  const {page,db,bag,D,discarded}=sqlite(t)
  db.exec("UPDATE local_articles SET doi='10.1234/a'")
  const requests=[{expectedDoi:'doi: 10.1234/A'},{expectedDoi:'10.1234/a'}]
  await Promise.all(requests.map((req,i)=>{
    const id=String(i+1).repeat(8)
    return page.handlePdfFetchComplete('Storage/'+id+'/original.pdf',id,71,req)
  }))
  const primary=await D.queryPrimaryAttachment(71)
  assert.deepEqual(requests.map(r=>r.savedHexId),[primary.id,primary.id])
  assert.equal(bag.browserPdfStatus,'71:'+primary.id)
  assert.equal(discarded.length,1)
  assert.notEqual(discarded[0],primary.relativePath)
})

test('a bound manual website import must not publish after the library DOI changes',async t=>{
  const {web,tabs,dialogs,dialog,env,db,D}=sqlite(t)
  db.exec("UPDATE local_articles SET doi='10.1234/b'")
  tabs.setDownloadSource('A',71,'10.1234/a')
  env.DBHelper.queryLocalArticleById=D.queryLocalArticleById
  web.webController.runJavaScript=async()=>['',pageUrl,'Stale','','Old author','Journal','2020',...Array(14).fill('')].join('~~#~~')
  await web.prepareWebsiteImport()
  Object.assign(dialog,dialogs[0])
  dialog.sourceArticleId=dialog.website.sourceId
  assert.equal(dialog.website.expectedDoi,'10.1234/a')
  dialog.startImport()
  await next()
  assert.equal(dialog.importState,'error')
  const row=await D.queryActiveLiteratureItemById(71)
  assert.deepEqual([row.doi,row.title,row.author],['10.1234/b','',''])
  assert.equal(await D.queryPrimaryAttachment(71),null)
})

test('an already downloaded PDF cannot mask a conflicting DOI in targeted import',async t=>{
  const {db,env,D,save}=sqlite(t)
  await save('11111111')
  db.exec("INSERT INTO local_articles(id,doi) VALUES(72,'10.1234/elsewhere')")
  env.DBHelper.queryLocalArticleByDoi=D.queryLocalArticleByDoi
  await assert.rejects(env.SmartImportService.smartImportByDoi('10.1234/elsewhere',{},71),/DOI/)
  await assert.rejects(env.SmartImportService.smartImportByDoi('10.1234/test',{},71,'10.1234/a'),/DOI/)
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
})

test('BibTeX confirmation ignores trash and links the new active article only',async t=>{
  const {db,make,bib}=confirmationFixture(t)
  db.exec("UPDATE local_articles SET doi='10.1234/test', deletedAt=100")
  const view=make(1,[bib()])
  let confirmed=0
  view.onImported=id=>confirmed=id
  await view.confirmImport()
  assert.equal(confirmed,72)
  assert.equal(db.prepare('SELECT articleId FROM collection_articles').get().articleId,72)
  assert.equal(db.prepare('SELECT deletedAt FROM local_articles WHERE id=71').get().deletedAt,100)
})

test('changing an article DOI before category confirmation cannot create a stale link',async t=>{
  const {db,D}=sqlite(t)
  db.exec("UPDATE local_articles SET doi='10.1234/b'")
  await assert.rejects(D.addArticleToCollection(71,1,true,'10.1234/a'),/DOI/)
  await assert.rejects(D.addArticleToCollection(90,1),/missing/)
  assert.equal(db.prepare('SELECT count(*) n FROM collection_articles').get().n,0)
})

test('membership changes and their publication events roll back together',async t=>{
  const {db,D}=sqlite(t)
  db.exec("UPDATE local_articles SET dateModified=45; CREATE TRIGGER busy BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'busy'); END")
  await assert.rejects(D.addArticleToCollection(71,1),/busy/)
  assert.equal(db.prepare('SELECT count(*) n FROM collection_articles').get().n,0)
  assert.equal(db.prepare('SELECT dateModified FROM local_articles').get().dateModified,45)
  await D.addArticleToCollection(71,1,false)
  await assert.rejects(D.removeArticleFromCollection(71,1),/busy/)
  assert.equal(db.prepare('SELECT count(*) n FROM collection_articles').get().n,1)
  assert.equal(db.prepare('SELECT dateModified FROM local_articles').get().dateModified,45)
})

test('failed BibTeX batch cannot erase an identical article reused by a website preview',async t=>{
  for(const immediate of [true,false]){
    const {db,D,make,bib,env}=confirmationFixture(t)
    const view=make(1,[bib(),Object.assign(bib(),{doi:'10.1234/other'})])
    const web=make(2)
    env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
    if(immediate)env.DBHelper.queryLocalArticleByDoi=D.queryLocalArticleByDoi
    let before
    const save=D.saveBibtexItem
    D.saveBibtexItem=async (row,collection)=>{
      if(row.doi==='10.1234/other'){
        before=await D.queryActiveLiteratureItemById(72)
        web.importResult=await env.SmartImportService.smartImport(pageUrl,{},0,JSON.stringify({
          sourceUrl:pageUrl,title:'Test',doi:'10.1234/test'}),true)
        assert.deepEqual(await D.queryActiveLiteratureItemById(72),before)
      }
      return save(row,collection)
    }
    view.pendingBibtexItems[0].link=pageUrl
    db.exec("CREATE TRIGGER busy BEFORE INSERT ON local_articles WHEN NEW.doi='10.1234/other' BEGIN SELECT RAISE(ABORT,'busy'); END")
    await view.confirmImport()
    assert.equal(view.hasCategoryError,true)
    assert.equal(web.importResult.articleId,72)
    const after=await D.queryActiveLiteratureItemById(72)
    assert.ok(after.dateModified>=before.dateModified) // undoing the category is itself a move
    assert.deepEqual({...after,dateModified:before.dateModified},{...before})
    assert.match(view.categoryError,/busy/)
    await web.confirmImport()
    assert.deepEqual(db.prepare('SELECT articleId,collectionId FROM collection_articles').all().map(a=>[a.articleId,a.collectionId]),[[72,2]])
    assert.equal(D.provisionalBibtex.size,0)
  }
})

test('initial web metadata fallback also stores a clean DOI when the provider is offline',async t=>{
  const {env,D,db}=sqlite(t)
  env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
  const result=await env.SmartImportService.smartImport(pageUrl,{},0,JSON.stringify({sourceUrl:pageUrl,
      title:'Right',doi:'DOI:   https://doi.org/10.1234/Right'}),true)
  assert.equal(db.prepare('SELECT doi FROM local_articles WHERE id=?').get(result.articleId).doi,'10.1234/right')
})

test('international DOI case folding is consistent across archive and interactive matching',async t=>{
  const {db,D}=sqlite(t)
  db.prepare("UPDATE local_articles SET doi=?").run('doi: 10.1234/\u00c4')
  const doi='10.1234/\u00e4'
  assert.equal((await D.queryLocalArticleByDoi(doi)).id,71)
  assert.equal(await D.findLiteratureItemIdByIdentity({title:'',author:'',link:'',doi}),71)
})

test('BibTeX cannot collapse two DOIs into a third, unidentified article',async t=>{
  const {db,make,bib}=confirmationFixture(t)
  db.exec("UPDATE local_articles SET title='Test',author='John',year=2024")
  const item=doi=>Object.assign(bib(),{doi,author:'John',year:2024})
  const view=make(1,[item('10.1234/first'),item('10.1234/second'),item('doi: 10.1234/FIRST')])
  await view.confirmImport()
  assert.deepEqual(db.prepare('SELECT doi FROM local_articles ORDER BY id').all().map(a=>a.doi),
    ['','10.1234/first','10.1234/second'])
  assert.deepEqual(db.prepare('SELECT articleId FROM collection_articles ORDER BY articleId').all().map(a=>a.articleId),[72,73])
})

test('offline publisher pages and the dialog prefer the embedded DOI over a route suffix',async t=>{
  const {db,D,env,dialog,save}=sqlite(t)
  db.exec("UPDATE local_articles SET doi='10.1234/right',title='Right'")
  await save('11111111')
  Object.assign(env.DBHelper,{queryLocalArticleByDoi:D.queryLocalArticleByDoi,insertLiteratureItem:D.insertLiteratureItem})
  for(const suffix of ['/full','.pdf']){
    const url=pageUrl+'/10.1234/right'+suffix
    const metadata=JSON.stringify({sourceUrl:url,doi:'doi: 10.1234/right',title:'Right'})
    const result=await env.SmartImportService.smartImport(url,{},0,metadata,true)
    assert.equal(result.articleId,71)
    Object.assign(dialog,{importDoi:url,website:{url,metadata,pending:null}})
    dialog.startImport()
    await next()
    assert.equal(dialog.importState,'preview')
    assert.equal(dialog.importResult.articleId,71)
    assert.equal(env.SmartImportService.extractDoiFromUrl('10.1234/right'+suffix),'10.1234/right'+suffix)
  }
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
})

for(const method of ['smartImport','smartImportByDoi']){
  test(method+' invalidates a duplicate receipt if the DOI changes during publication',async t=>{
    const {db,D,env,save}=sqlite(t)
    db.exec("UPDATE local_articles SET doi='10.1234/paper'")
    await save('11111111')
    env.DBHelper.queryLocalArticleByDoi=D.queryLocalArticleByDoi
    env.StorageService.syncLibraryStructure=async()=>{
      db.exec("UPDATE local_articles SET doi='10.1234/other'")
      return true
    }
    const result=await env.SmartImportService[method]('10.1234/paper',{},71)
    assert.equal(result.status,'error')
    assert.equal(result.hexId,'')
    assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  })
}

for(const change of ['trash','replace','doi']){
  test('a browser download has no success receipt after publication races with '+change,async t=>{
    const {db,D,env,page,bag}=sqlite(t)
    db.exec("UPDATE local_articles SET doi='10.1234/paper'")
    env.StorageService.syncLibraryStructure=async()=>{
      if(change==='trash')db.exec('UPDATE local_articles SET deletedAt=1')
      if(change==='doi')db.exec("UPDATE local_articles SET doi='10.1234/other'")
      if(change==='replace'){
        const a=await D.queryPrimaryAttachment(71)
        await D.insertAttachment({...a,id:'33333333',relativePath:'Storage/33333333/original.pdf'},true,a.id)
      }
      return true
    }
    const request={expectedDoi:'10.1234/paper'}
    await page.handlePdfFetchComplete('Storage/11111111/original.pdf','11111111',71,request)
    assert.equal(request.savedHexId,'')
    assert.equal(bag.browserPdfStatus,'71:')
    assert.equal((await D.queryPrimaryAttachment(71)).id,change==='replace'?'33333333':'11111111')
  })
}

for(const source of ['web','existing BibTeX','new BibTeX']){
  test('failed '+source+' publication preserves a user-recreated category membership',async t=>{
    const {D,db,make,bib,env}=confirmationFixture(t)
    const id=source==='new BibTeX'?72:71
    if(id===71)db.exec("UPDATE local_articles SET doi='10.1234/test'")
    const view=make(2,source==='web'?[]:[bib()])
    if(source==='web')Object.assign(view.importResult,{articleId:id,article:bib()})
    let edited=false
    env.StorageService.syncLibraryStructure=async()=>{
      await D.removeArticleFromCollection(id,2)
      await D.addArticleToCollection(id,2)
      edited=true
      return false
    }
    await view.confirmImport()
    assert.ok(edited)
    assert.equal(view.hasCategoryError,true)
    assert.deepEqual(db.prepare('SELECT articleId FROM collection_articles WHERE collectionId=2').all().map(r=>r.articleId),[id])
    assert.ok(await D.queryActiveLiteratureItemById(id))
    assert.equal(D.pendingLinks.size,0)
  })
}

test('category add and remove advance the sync watermark across a clock rollback',async t=>{
  const {D,db}=sqlite(t)
  const future=5000000000000
  db.prepare('UPDATE local_articles SET dateModified=?').run(future)
  await D.addArticleToCollection(71,2)
  assert.deepEqual((await D.queryLiteratureItemsModifiedSince(future)).map(a=>a.dateModified),[future+1])
  await D.removeArticleFromCollection(71,2)
  assert.deepEqual((await D.queryLiteratureItemsModifiedSince(future+1)).map(a=>a.dateModified),[future+2])
  const events=db.prepare("SELECT createdAt,revision FROM cloud_sync_events WHERE operation='move' ORDER BY id").all()
  assert.deepEqual(events.map(r=>r.revision),[future+1,future+2])
  const started=Date.now()
  assert.ok(events.every(e=>e.createdAt>0 && e.createdAt<=started))
  assert.ok(await D.hasPendingCloudSyncEvents())
  await D.completeCloudSyncEventsCreatedBefore(started)
  assert.equal(await D.hasPendingCloudSyncEvents(),false)
  assert.equal(await D.hasPendingCloudSyncEventForItem(71,'',true),false)
})

test('rename and delete keep the watermark of nested category members monotonic',async t=>{
  const {D,db}=sqlite(t)
  db.exec("UPDATE collections SET name='Parent' WHERE id=2; INSERT INTO collections(id,parentId,name) VALUES(3,2,'Child');"+
    "UPDATE local_articles SET dateModified=5000000000000")
  await D.addArticleToCollection(71,3)
  await D.updateCollection({id:2,parentId:0,name:'Renamed',sortOrder:1})
  assert.deepEqual((await D.queryLiteratureItemsModifiedSince(5000000000001)).map(a=>a.dateModified),[5000000000002])
  await D.deleteCollection(2)
  assert.deepEqual((await D.queryLiteratureItemsModifiedSince(5000000000002)).map(a=>a.dateModified),[5000000000003])
  await D.completeCloudSyncEventsCreatedBefore(Date.now())
  assert.equal(await D.hasPendingCloudSyncEvents(),false)
})

test('invalid embedded identifiers cannot supersede the DOI in the URL',async t=>{
  const {db,D,env,save}=sqlite(t)
  db.exec("UPDATE local_articles SET title='Right',doi='10.1234/right'")
  await save('11111111')
  Object.assign(env.DBHelper,{queryLocalArticleByDoi:D.queryLocalArticleByDoi,insertLiteratureItem:D.insertLiteratureItem})
  const url=pageUrl+'/10.1234/right'
  for(const doi of ['10.1234/right (PDF)','10.1234/right; 10.1234/related','10.1234/right,10.1234/related','10.bad/wrong']){
    const result=await env.SmartImportService.smartImport(url,{},0,JSON.stringify({title:'Right',sourceUrl:url,doi}),true)
    assert.equal(result.articleId,71,doi)
    assert.equal(result.status,'duplicate')
  }
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
})

test('pasted publisher routes resolve native HTML DOI before matching duplicates',async t=>{
  const {db,D,env,dialog,save}=sqlite(t)
  db.exec("UPDATE local_articles SET title='Right',doi='10.1234/right'")
  await save('11111111')
  Object.assign(env.DBHelper,{queryLocalArticleByDoi:D.queryLocalArticleByDoi,insertLiteratureItem:D.insertLiteratureItem})
  const url=pageUrl+'/10.1234/right/full'
  env.SmartImportService.fetchHtmlAndExtractMeta=async()=>Object.assign(new env.HtmlMetaResult(),{title:'Right',doi:'10.1234/right'})
  const result=await env.SmartImportService.smartImport(url,{},0,'',true)
  assert.equal(result.articleId,71)
  dialog.importDoi=url
  dialog.website=null
  dialog.startImport()
  await next()
  assert.equal(dialog.importResult.articleId,71)
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
})

for(const method of ['smartImport','smartImportByDoi']){
  test(method+' revalidates the legacy path and file during duplicate publication',async t=>{
    const {db,D,env}=sqlite(t)
    env.DBHelper.queryLocalArticleByDoi=D.queryLocalArticleByDoi
    env.StorageService.resolveLegacyFilePath=(p,context,primaryId,skipIncoming,itemId)=>{
      assert.equal(itemId,71)
      assert.equal(primaryId,'')
      return p
    }
    for(const action of ['unchanged','cleared','missing','truncated']){
      db.exec("UPDATE local_articles SET doi='10.1234/paper',filePath='old.pdf'")
      let size=1234
      env.fs.statSync=()=>({size})
      env.StorageService.syncLibraryStructure=async()=>{
        if(action==='cleared') db.exec("UPDATE local_articles SET filePath=''")
        if(action==='missing') size=0
        if(action==='truncated') size=234
        return true
      }
      const result=await env.SmartImportService[method]('10.1234/paper',{},71)
      assert.equal(result.status,action==='unchanged'?'duplicate':'error',action)
    }
  })
}

function manualFiles(env) {
  const dir='/private/Storage/11223344'
  const active=dir+'/original.pdf'
  const files=new Map()
  Object.assign(env.StorageService,{
    ensureHexDirForImport:()=>dir,
    resolveAttachmentPath:()=>files.has(active)?active:'',
    resolveIncomingFilePath:()=>files.has(active)?active:'',
    filesMatchBySha256:(a,b)=>files.has(a)&&files.get(a)===files.get(b),
    saveFileToHexStorage:async(id,p,fileName,itemId)=>{
      files.set(active,'selected bytes')
      return {id,itemId,fileName,mimeType:'application/pdf',relativePath:'Storage/'+id+'/'+fileName,
        isPrimary:true,createdTime:12,fileSize:1234}
    },
    deleteItemFiles:async()=>files.delete(active)
  })
  Object.assign(env.fs,{
    accessSync:p=>files.has(p),copyFile:async(a,b)=>files.set(b,files.get(a)),unlink:async p=>files.delete(p),
    moveFile:async(a,b,mode)=>{
      assert.equal(mode,1)
      assert.ok(files.has(a)&&!files.has(b))
      files.set(b,files.get(a))
      files.delete(a)
    }
  })
  return {files,active}
}

for(const scenario of ['unchanged','new-note','new-relink','duplicate-relink','duplicate-unchanged']){
  test('manual PDF import rollback preserves concurrent edits: '+scenario,async t=>{
    const {D,db,env,save}=sqlite(t)
    const duplicate=scenario.startsWith('duplicate')
    if(duplicate) await save('11111111')
    const {DOMAIN,TAG,...deps}=env
    const Service=load(source('services/ManualPdfImportService'),{...deps,DBHelper:D},'ManualPdfImportService')
    D.queryCollectionById=async id=>({id})
    db.exec("ALTER TABLE notes ADD COLUMN type TEXT DEFAULT 'item'")
    Service.isValidPdfFile=()=>true
    Service.titleFromUri=()=> 'Picked'
    Service.findDuplicatePdf=async()=>duplicate?{attachment:await D.queryPrimaryAttachment(71)}:null
    const cleaned=[]
    const {files,active}=manualFiles(env)
    env.StorageService.deleteItemFiles=async id=>{cleaned.push(id);return files.delete(active)}
    const target=duplicate?71:72
    let published=false
    env.StorageService.syncLibraryStructure=async()=>{
      if(scenario.endsWith('relink')){
        await D.removeArticleFromCollection(target,2)
        await D.addArticleToCollection(target,2)
      }
      if(scenario==='new-note') await D.insertNote(target,'user text')
      published=true
      return false
    }
    const result=await Service.importUris(['/source.pdf'],2,{filesDir:'/private'})
    assert.ok(published,result.errorMessage)
    assert.ok(result.syncFailed)
    const kept=scenario==='new-note'||scenario.endsWith('relink')
    assert.deepEqual(cleaned,scenario==='unchanged'?[target]:[])
    assert.equal(files.size,Number(!duplicate&&kept))
    assert.equal(db.prepare('SELECT count(*) n FROM collection_articles WHERE articleId=?').get(target).n,kept?1:0)
    assert.equal(!!await D.queryActiveLiteratureItemById(target),duplicate||kept)
    assert.equal(!!await D.queryPrimaryAttachment(target),duplicate||kept)
    assert.equal(D.pendingLinks.size,0)
    if(scenario==='new-note') assert.equal(db.prepare('SELECT content FROM notes').get().content,'user text')
  })
}

test('pasted publisher pages reject multiple DOI values with resolver and doi: prefixes',async t=>{
  const {db,D,env,save}=sqlite(t)
  db.exec("UPDATE local_articles SET title='Right',doi='10.1234/right'")
  await save('11111111')
  Object.assign(env.DBHelper,{queryLocalArticleByDoi:D.queryLocalArticleByDoi,insertLiteratureItem:D.insertLiteratureItem})
  const url=pageUrl+'/10.1234/right'
  for(const suffix of [';https://doi.org/10.1234/right',',doi:10.1234/right','|https://dx.doi.org/10.1234/right',
    '，10.1234/right','；doi:10.1234/right','、https://doi.org/10.1234/right',';doi:https://doi.org/10.1234/right']){
    const doi='10.1234/other'+suffix
    env.SmartImportService.fetchHtmlAndExtractMeta=async()=>Object.assign(new env.HtmlMetaResult(),{title:'Right',doi})
    for (const metadata of ['',JSON.stringify({title:'Right',sourceUrl:url,doi})]){
      const result=await env.SmartImportService.smartImport(url,{},0,metadata,true)
      assert.equal(result.articleId,71,doi)
      assert.equal(result.status,'duplicate')
    }
  }
  assert.equal(env.SmartImportService.metadataDoi('10.1234/test;2-3'),'10.1234/test;2-3')
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
})

test('a PDF hint in query or fragment cannot disable publisher metadata lookup',async t=>{
  const {db,D,env,save}=sqlite(t)
  db.exec("UPDATE local_articles SET title='Right',doi='10.1234/right'")
  await save('11111111')
  Object.assign(env.DBHelper,{queryLocalArticleByDoi:D.queryLocalArticleByDoi,insertLiteratureItem:D.insertLiteratureItem})
  const service=env.SmartImportService
  let fetches=0
  service.fetchHtmlAndExtractMeta=async()=>{fetches++;return Object.assign(new env.HtmlMetaResult(),{title:'Right',doi:'10.1234/right'})}
  for (const suffix of ['?ret=foo.pdf','#foo.pdf','?ret=/pdf/foo','?file=2024.pdf']){
    const result=await service.smartImport(pageUrl+'/10.1234/right/full'+suffix,{},0,'',true)
    assert.equal(result.articleId,71)
    assert.equal(result.status,'duplicate')
  }
  assert.equal(fetches,4)
  assert.equal(service.looksLikePdfUrl(pageUrl+'.pdf?sig=X'),true)
  assert.equal(service.looksLikePdfUrl('https://ieeexplore.ieee.org/stamp/stamp.jsp?arnumber=42'),true)
})

test('download URL ignores nested return parameters and accepts escaped filenames',async t=>{
  const {db,D,env,save}=sqlite(t)
  db.exec("UPDATE local_articles SET title='Right',doi='10.1234/right'")
  await save('11111111')
  Object.assign(env.DBHelper,{queryLocalArticleByDoi:D.queryLocalArticleByDoi,insertLiteratureItem:D.insertLiteratureItem})
  const service=env.SmartImportService
  let fetches=0
  service.fetchHtmlAndExtractMeta=async()=>{fetches++;return Object.assign(new env.HtmlMetaResult(),{title:'Right',doi:'10.1234/right'})}
  const base='https://example.com/download?'
  env.PreferencesUtil.getProxyPrefix=()=>''
  service.downloadPdf=async()=>''
  const params=['return=/next?file=2024.pdf','return=%2Fnext%3Ffile%3D2024.pdf','file=%zz.pdf',
    'file=%2Fviewer%3Fsrc%3D2024.pdf','file=%2Fnext%3Ftarget%3D2024.pdf','path=view%3Fattachment%3D2024.pdf',
    'name=viewer%3Fdownload%3D2024.pdf','file=%2Fview%3Fsettings%26download%3D2024.pdf',
    'file=%2Fviewer%23src%3D2024.pdf','path=%2Fnext%23target%3D2024.pdf','file=viewer%23src%3D2024.pdf',
    'name=report%3Ftitle%3D2024.pdf']
  for(const param of params){
    const result=await service.smartImport(base+param,{},0,'',false)
    assert.equal(result.articleId,71)
    assert.equal(result.status,'duplicate')
  }
  assert.equal(fetches,params.length)
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
  assert.equal(service.looksLikePdfUrl(base+'file=2024%2Epdf&token=x'),true)
  assert.equal(service.looksLikePdfUrl(base+'file=https%3A%2F%2Fjournal.test%2F2024.pdf'),true)
  assert.equal(service.looksLikePdfUrl(base+'file=thesis%20draft.PDF'),true)
  assert.equal(service.looksLikePdfUrl(base+'file=2024.pdf&token=123'),true)
})

for(const success of [true,false])test('ambiguous escaped filenames need a verified PDF, success='+success,async t=>{
  const {db,D,env}=sqlite(t)
  const {files}=manualFiles(env)
  files.set('/mock/download','PDF')
  env.fs.unlinkSync=p=>files.delete(p)
  env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
  env.PreferencesUtil.getProxyPrefix=()=>''
  const downloads=[]
  const url='https://example.com/download?file=report%3Ftitle%3D2024.pdf&token=abc'
  env.SmartImportService.downloadPdf=async p=>{downloads.push(p);return success?'/mock/download':''}
  const result=await env.SmartImportService.smartImport(url,{filesDir:'/private'})
  assert.deepEqual(downloads,[url])
  assert.equal(result.status,success?'imported_with_pdf':'error')
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,success?2:1)
  if(success)assert.equal((await D.queryPrimaryAttachment(result.articleId)).id,'11223344')
})

for(const suffix of ['paper%23src%3D2024.pdf','paper%23download%3D2024.pdf']){
  test('literal escaped hash in a filename downloads only after empty metadata: '+suffix,async t=>{
    const {db,D,env}=sqlite(t)
    const {files}=manualFiles(env)
    files.set('/mock/download','PDF')
    env.fs.unlinkSync=p=>files.delete(p)
    env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
    const calls=[]
    const url='https://example.com/download?file='+suffix
    env.SmartImportService.fetchHtmlAndExtractMeta=async()=>{calls.push('meta');return new env.HtmlMetaResult()}
    env.SmartImportService.downloadPdf=async p=>{calls.push(p);return '/mock/download'}
    const result=await env.SmartImportService.smartImport(url,{filesDir:'/private'})
    assert.equal(calls[0],'meta')
    assert.equal(calls.at(-1),url)
    assert.equal(result.status,'imported_with_pdf')
    assert.equal(result.createdNewItem,true)
    assert.equal((await D.queryPrimaryAttachment(result.articleId)).id,'11223344')
    assert.deepEqual(db.prepare('SELECT itemId FROM cloud_sync_events').all().map(row=>row.itemId),[72,72])
  })
}

for(const name of ['report%3Ftitle%3D2024.pdf','paper.pdf','paper%232024.pdf']){
for(const phase of ['download','copy','last write']){
  test('failed filename-only import never leaves a placeholder or event at '+phase+' '+name,async t=>{
    const {db,D,env}=sqlite(t)
    const {files,active}=manualFiles(env)
    files.set('/mock/download','PDF')
    env.fs.unlinkSync=p=>files.delete(p)
    env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
    env.SmartImportService.downloadPdf=async()=>{
      if(phase==='download')files.delete('/mock/download')
      return '/mock/download'
    }
    if(phase==='copy')env.StorageService.saveFileToHexStorage=async()=>null
    const execute=D.store.executeSql
    D.store.executeSql=(sql,args)=>{
      const result=execute(sql,args)
      if(phase==='last write'&&sql.startsWith('INSERT INTO cloud_sync_events')&&args[2])files.delete(active)
      return result
    }
    const result=await env.SmartImportService.smartImport(
      'https://example.com/download?file='+name,{filesDir:'/private'})
    assert.equal(result.status,'error')
    assert.equal(result.articleId,0)
    assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
    assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,0)
    assert.equal(db.prepare('SELECT count(*) n FROM attachments').get().n,0)
    assert.equal(files.size,0)
  })
}
}

for(const scheme of ['HTTPS','Https','HTTP'])test('temporary direct download lost with scheme '+scheme,async t=>{
  const {env,D,db}=sqlite(t)
  const {files}=manualFiles(env)
  env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
  env.SmartImportService.downloadPdf=async()=>'/mock/missing'
  const result=await env.SmartImportService.smartImport(scheme+'://example.com/paper.pdf',{filesDir:'/private'})
  assert.equal(result.status,'error')
  assert.equal(result.articleId,0)
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
  assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,0)
  assert.equal(files.size,0)
})

test('a busy URL-only import refreshes the dialog with the recovery owner',async t=>{
  const {D,db,env,dialog,page}=sqlite(t)
  const {files}=manualFiles(env)
  files.set('/mock/download','PDF')
  env.fs.unlinkSync=p=>files.delete(p)
  env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
  let busy=true
  const execute=D.store.executeSql
  D.store.executeSql=(sql,args)=>{
    if(busy&&sql.startsWith('INSERT INTO cloud_sync_events')&&args[2]){
      busy=false
      throw Error('busy')
    }
    return execute(sql,args)
  }
  env.StorageService.discardIncomingFile=()=>false
  env.SmartImportService.downloadPdf=async()=>'/mock/download'
  Object.assign(dialog,{website:null,importDoi:'https://example.com/download?file=report%3Ftitle%3D2024.pdf',
    onImported:(id)=>page.handleSmartImported(id)})
  dialog.startImport()
  await next()
  await next()
  assert.equal(dialog.importState,'error')
  assert.equal(dialog.importResult.articleId,72)
  assert.equal((await D.queryPrimaryAttachment(72)).id,'11223344')
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,2)
  assert.equal(page.localDataVersion,1)
})

test('literal plus signs followed by decimal paths are not a second DOI',async t=>{
  for(const input of ['10.1234/value+10.2/table','10.1234/data+10.0/2025','10.1234/value+10.1234/table',
    '10.1234/path%2fvalue+10.1234/table']){
    const {db,D,env}=sqlite(t)
    env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
    const s=env.SmartImportService
    s.constructPublisherPdfUrl=()=>''
    s.fetchOaPdfUrl=async()=>''
    assert.equal(s.metadataDoi(input),input)
    assert.equal((await s.smartImportByDoi(input,{})).status,'imported_no_pdf')
    assert.equal(db.prepare('SELECT doi FROM local_articles WHERE id=72').get().doi,input)
  }
})

test('manual composite DOIs are rejected before metadata lookup or insertion',async t=>{
  const {db,D,env}=sqlite(t)
  db.exec("UPDATE local_articles SET title='Right',doi='10.1234/right'")
  Object.assign(env.DBHelper,{queryLocalArticleByDoi:D.queryLocalArticleByDoi,insertLiteratureItem:D.insertLiteratureItem})
  const s=env.SmartImportService
  let fetched=0
  env.DoiService.fetchMetadataByDoiEnhanced=async()=>{fetched++;return null}
  for(const prefix of ['','doi: ','https://doi.org/','https://dx.doi.org/']){
    for(const suffix of ['；10.5678/wrong','， doi:10.5678/wrong','、https://doi.org/10.5678/wrong',' 10.5678/wrong',
      '；<https://doi.org/10.5678/wrong>','%EF%BC%9B10.5678/wrong','%3B%5Bdoi%3A10.5678%2Fwrong%5D',
      '; doi: <https://doi.org/10.5678/wrong>','%253B10.5678%252Fwrong',
      '；＜https://doi.org/10.5678/wrong＞','；《10.5678/wrong》',';{10.5678/wrong}','%3B+10.5678%2Fwrong',
      ';[2]https://doi.org/10.5678/wrong',';[2]10.5678/wrong',';DOI=10.5678/wrong',
      '；【２】doi＝10.5678/wrong','%3B%5B2%5Ddoi%3D10.5678%2Fwrong','%3B+%5B2%5Ddoi%3D10.5678%2Fwrong',
      ';2)https://doi.org/10.5678/wrong',';[2].https://doi.org/10.5678/wrong',';2.10.5678/wrong',
      '%3B+%5B2%5D+DOI+%3D+10.5678%2Fwrong','+%5B2%5D+DOI%3D+10.5678%2Fwrong',
      '+[2]+DOI=+10.5678/wrong','+https://doi.org/10.5678/wrong','+doi:10.5678/wrong',
      '+[2]+10.5678/wrong','+2)+10.5678/wrong','+<https://doi.org/10.5678/wrong>',
      '+%3C10.5678%2Fwrong%3E','+%5B10.5678%2Fwrong%5D','+%2810.5678%2Fwrong%29',
      '+%253C10.5678%252Fwrong%253E','+【10.5678/wrong】','+<10.5678/wrong>',
      '+DOI+10.5678/wrong','+【２】+10.5678/wrong','+%3Chttps%3A%2F%2Fdoi.org%2F10.5678%2Fwrong%3E',
      '+https%3A%2F%2Fdoi.org%2F10.5678%2Fwrong']){
      const input=prefix+'10.1234/right'+suffix
      assert.equal(s.extractDoiFromUrl(input),'',input)
      for(const method of ['smartImport','smartImportByDoi']){
        const result=await s[method](input,{})
        assert.equal(result.status,'error',input)
        assert.match(result.errorMessage,/DOI/)
      }
    }
    assert.equal(s.metadataDoi(prefix+'10.1234/test;2-3'),'10.1234/test;2-3')
    assert.equal(s.metadataDoi(prefix+'10.1234/test;[2]appendix'),'10.1234/test;[2]appendix')
    assert.equal(s.metadataDoi(prefix+'10.1234/c++archive'),'10.1234/c++archive')
  }
  assert.equal(fetched,0)
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
})

for(const name of ['2024.pdf','paper%232024.pdf','paper%3F2024%2Epdf','paper%232024%26A.pdf','paper%23A%3D1.pdf'])
test('download endpoint with a PDF filename parameter reaches direct download '+name,async t=>{
  const {D,env}=sqlite(t)
  env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
  const downloads=[]
  const url='https://example.com/download?file='+name+'&token=abc'
  const {files}=manualFiles(env)
  files.set('/mock/download','selected bytes')
  env.fs.unlinkSync=path=>files.delete(path)
  env.SmartImportService.downloadPdf=async input=>{downloads.push(input);return '/mock/download'}
  const result=await env.SmartImportService.smartImport(url,{filesDir:'/private'})
  assert.deepEqual(downloads,[url])
  assert.equal(result.status,'imported_with_pdf')
  assert.equal((await D.queryPrimaryAttachment(result.articleId)).fileSize,1234)
})

for(const method of ['smartImport','smartImportByDoi']){
  test(method+' validates the sandbox bytes again after publication',async t=>{
    const {db,D,env,save}=sqlite(t)
    db.exec("UPDATE local_articles SET title='Right',doi='10.1234/right'")
    await save('11111111')
    env.DBHelper.queryLocalArticleByDoi=D.queryLocalArticleByDoi
    const storage=load('class StorageService {'+part('services/StorageService',
      '  static async isAttachmentPublished(', '  /** Resolve an attachment only')+'}',
      {DBHelper:D,fs:env.fs},'StorageService')
    env.StorageService.isAttachmentPublished=storage.isAttachmentPublished
    const ctx={filesDir:'/private'}
    Object.assign(storage,{isExternalStorage:()=>false,resolveAttachmentPath:(_,context)=>context===ctx?'/private/paper.pdf':''})
    for(const size of [1234,0,234,-1]){
      db.exec('UPDATE attachments SET fileSize=1234')
      env.fs.statSync=()=>({size:1234})
      env.StorageService.syncLibraryStructure=async()=>{
        if(size===234)db.exec('UPDATE attachments SET fileSize=234')
        env.fs.statSync=()=>{if(size<0)throw Error('missing');return {size}}
        return true
      }
      const result=await env.SmartImportService[method]('10.1234/right',ctx,71)
      assert.equal(result.status,size===1234?'duplicate':'error',String(size))
      if(size!==1234)assert.equal(result.hexId,'')
    }
  })
}

test('download interrupted after staging never claims a broken primary on failed cleanup',async t=>{
  for(const size of [0,32,100]){
    const {D,db,env,save,bag,page}=sqlite(t)
    env.fs.statSync=p=>({size})
    env.StorageService.discardIncomingFile=()=>false
    const msgs=[]
    page.showToast=m=>msgs.push(m)
    await save('aaaa0001')
    const row=await D.queryActiveLiteratureItemById(71)
    assert.equal(await D.queryPrimaryAttachment(71),null)
    assert.equal(row.hasPrimaryAttachment,false)
    assert.equal(row.filePath,'')
    assert.equal((await D.queryActiveLiteratureItemById(72)).filePath,'Storage/aaaa0001/original.pdf')
    assert.equal(await D.queryPrimaryAttachment(72),null)
    assert.equal(bag.browserPdfStatus,'71:')
    assert.match(msgs[0],/待恢复/)
  }
})

function recoveryReads(env,read){
  Object.assign(env.fs,{OpenMode:{READ_ONLY:0},openSync:path=>({fd:{path,offset:0}}),closeSync:noop,
    readSync(fd,buf){
      const bytes=read(fd.path)
      const chunk=bytes.subarray(fd.offset,fd.offset+buf.byteLength)
      new Uint8Array(buf).set(chunk)
      fd.offset+=chunk.length
      return chunk.length
    }})
}

test('retries reuse identical recoveries but separate changed files with unique identities',async t=>{
  const {D,db,env,save,discarded}=sqlite(t)
  recoveryReads(env,path=>Buffer.alloc(1234,path.includes('55555555')?'c':'b'))
  await save('11111111')
  db.prepare('UPDATE attachments SET promotionDigest=?').run('a'.repeat(64))
  env.StorageService.resolveAttachmentPath=row=>row.id==='11111111'?'/mock':row.relativePath
  env.fs.statSync=p=>({size:p==='/mock'?234:1234})
  env.StorageService.sha256File=async path=>(path.includes('55555555')?'c':'b').repeat(64)
  await Promise.all(['22222222','33333333'].map(save))
  await save('44444444')
  await save('55555555')
  const rows=db.prepare('SELECT * FROM local_articles WHERE id>71').all()
  assert.equal(rows.length,2)
  assert.equal(new Set(rows.map(r=>r.title)).size,2)
  assert.equal(discarded.length,2)
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  assert.equal((await D.queryPrimaryAttachment(73)).id,'55555555')
})

for(const locked of [false,true])test('initial download truncation while queued, undeletable='+locked,async t=>{
  const {D,db,env,save,bag,discarded}=sqlite(t)
  let release,size=1234,reads=0
  env.fs.statSync=()=>{reads++;return {size}}
  if(locked)env.StorageService.discardIncomingFile=()=>false
  D.writeQueue=new Promise(resolve=>release=resolve)
  const pending=save('11111111')
  await next()
  assert.ok(reads>=2)
  size=0
  release()
  await pending
  assert.equal(bag.browserPdfStatus,'71:')
  assert.equal(await D.queryPrimaryAttachment(71),null)
  assert.equal((await D.queryActiveLiteratureItemById(71)).filePath,'')
  assert.equal(db.prepare('SELECT count(*) n FROM attachments').get().n,0)
  if(locked)assert.equal((await D.queryActiveLiteratureItemById(72)).filePath,'Storage/11111111/original.pdf')
  else assert.deepEqual(discarded,['Storage/11111111/original.pdf'])
})

for(const phase of ['retry','retain'])test('undeletable recovery rechecks the staged length at '+phase,async t=>{
  const {D,db,env,save}=sqlite(t)
  let size=1234,attempts=0
  env.fs.statSync=()=>({size})
  env.StorageService.discardIncomingFile=()=>false
  env.DBHelper.insertAttachment=async(...args)=>{
    if(++attempts===1 || phase==='retain')throw Error('busy')
    size=32
    return D.insertAttachment(...args)
  }
  env.DBHelper.retainFailedImportFile=async(...args)=>{
    if(phase==='retain')size=32
    return D.retainFailedImportFile(...args)
  }
  await save('11111111')
  assert.equal(attempts,2)
  assert.equal((await D.queryActiveLiteratureItemById(71)).filePath,'')
  assert.equal(db.prepare('SELECT count(*) n FROM attachments').get().n,0)
  assert.equal((await D.queryActiveLiteratureItemById(72)).filePath,'Storage/11111111/original.pdf')
})

test('observed truncation cannot be undone by subsequent permission loss during recovery',async t=>{
  const {D,db,env,save,bag}=sqlite(t)
  let release,size=1234,denied=false
  env.fs.statSync=()=>{if(!size)denied=true;return {size}}
  env.StorageService.resolveIncomingFilePath=p=>{if(denied)throw Error('denied');return p}
  env.StorageService.discardIncomingFile=()=>false
  D.writeQueue=new Promise(resolve=>release=resolve)
  const pending=save('11111111')
  await next()
  size=0
  release()
  await pending
  assert.ok(denied)
  assert.equal(bag.browserPdfStatus,'71:')
  assert.equal(db.prepare('SELECT count(*) n FROM attachments').get().n,0)
  assert.equal((await D.queryActiveLiteratureItemById(71)).filePath,'')
  assert.equal((await D.queryActiveLiteratureItemById(72)).filePath,'Storage/11111111/original.pdf')
})

test('an undeletable same-size edit cannot bypass timestamp validation by retrying',async t=>{
  const {D,db,env,save,bag}=sqlite(t)
  let release,stamp=10
  env.fs.statSync=()=>({size:1234,mtime:stamp,ctime:stamp})
  env.StorageService.discardIncomingFile=()=>false
  D.writeQueue=new Promise(resolve=>release=resolve)
  const pending=save('11111111')
  await next()
  stamp=20
  release()
  await pending
  assert.equal(bag.browserPdfStatus,'71:')
  assert.equal(db.prepare('SELECT count(*) n FROM attachments').get().n,0)
  assert.equal((await D.queryActiveLiteratureItemById(71)).filePath,'')
  assert.equal((await D.queryActiveLiteratureItemById(72)).fileType,'pdf-fragment-known')
})

for(const picker of [false,true])test('an early write failure cannot register a changed copy on retry, picker='+picker,async t=>{
  const f=picker?manualRollbackFixture(t):sqlite(t)
  const {env,D,db}=f
  let stamp=10
  env.fs.statSync=()=>({size:1234,mtime:stamp,ctime:stamp})
  env.StorageService.discardIncomingFile=()=>false
  const insert=D.insertAttachment
  const target=picker?D:env.DBHelper
  target.insertAttachment=async(...args)=>{
    if(stamp===10){
      stamp=20
      throw Error('busy')
    }
    return insert(...args)
  }
  if(picker)await f.Service.pickAndAttachToArticle(71,{filesDir:'/private'})
  else await f.save('11111111')
  assert.equal(stamp,20)
  assert.equal(db.prepare('SELECT count(*) n FROM attachments').get().n,0)
  assert.equal((await D.queryActiveLiteratureItemById(71)).filePath,'')
  assert.equal((await D.queryActiveLiteratureItemById(72)).fileType,'pdf-fragment-known')
})

for(const picker of [false,true])test('recovery checks the original stamp across the owner query, picker='+picker,async t=>{
  const f=picker?manualRollbackFixture(t):sqlite(t)
  const {env,D,db}=f
  let stamp=10
  env.fs.statSync=()=>({size:1234,mtime:stamp,ctime:stamp})
  env.StorageService.discardIncomingFile=()=>false
  const insert=D.insertAttachment,query=D.queryAttachmentById
  const target=picker?D:env.DBHelper
  let calls=0
  target.insertAttachment=async(...args)=>{
    if(!calls++)throw Error('busy')
    return insert(...args)
  }
  target.queryAttachmentById=async id=>{
    if(calls===1)stamp=20
    return query(id)
  }
  if(picker)await f.Service.pickAndAttachToArticle(71,{filesDir:'/private'})
  else await f.save('11111111')
  assert.equal(stamp,20)
  assert.equal(db.prepare('SELECT count(*) n FROM attachments').get().n,0)
  assert.equal((await D.queryActiveLiteratureItemById(71)).filePath,'')
  assert.equal((await D.queryActiveLiteratureItemById(72)).fileType,'pdf-fragment-known')
})

for(const picker of [false,true])for(const phase of ['insert','lookup']){
  test('same timestamps with a different inode preserve the unregistered copy: '+phase+' picker='+picker,async t=>{
    const f=picker?manualRollbackFixture(t):sqlite(t)
    const {env,D,db}=f
    let ino=10,discarded=0
    env.fs.statSync=()=>({size:1234,mtime:10,ctime:10,ino})
    env.StorageService.discardIncomingFile=()=>{discarded++;return true}
    const insert=D.insertAttachment,query=D.queryAttachmentById
    const target=picker?D:env.DBHelper
    let calls=0
    target.insertAttachment=async(...args)=>{
      if(!calls++){
        if(phase==='insert')ino=20
        throw Error('busy')
      }
      return insert(...args)
    }
    target.queryAttachmentById=async id=>{
      if(calls===1&&phase==='lookup')ino=20
      return query(id)
    }
    if(picker)await f.Service.pickAndAttachToArticle(71,{filesDir:'/private'})
    else await f.save('11111111')
    assert.equal(ino,20)
    assert.equal(discarded,0)
    assert.equal(await D.queryPrimaryAttachment(71),null)
    assert.equal((await D.queryActiveLiteratureItemById(72)).fileType,'pdf-fragment-known')
  })
}

test('permission failures share verified recoveries and retry publishing the folder',async t=>{
  const {D,db,env,save,page,discarded}=sqlite(t)
  recoveryReads(env,path=>Buffer.alloc(1234,path.includes('55555555')?'c':'b'))
  await save('11111111')
  env.StorageService.resolveAttachmentPath=(row,c,strict)=>{
    if(row.id!=='11111111')return row.relativePath
    if(strict)throw Error('permission')
    return ''
  }
  env.StorageService.sha256File=async p=>(p.includes('55555555')?'c':'b').repeat(64)
  let sync=0
  env.StorageService.syncLibraryStructure=async()=>++sync>1
  const msgs=[]
  page.showToast=m=>msgs.push(m)
  await save('22222222')
  await Promise.all(['33333333','44444444'].map(save))
  await save('55555555')
  assert.equal(sync,4)
  assert.match(msgs[0],/未同步/)
  assert.match(msgs[1],/权限/)
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,3)
  assert.equal(discarded.length,2)
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  assert.equal((await D.queryPrimaryAttachment(72)).id,'22222222')
  assert.equal((await D.queryPrimaryAttachment(73)).id,'55555555')
})

for(const removed of [true,false])test('recovery rechecks the older copy after hashing incoming bytes, removed='+removed,async t=>{
  const {D,env,save,discarded}=sqlite(t)
  await save('11111111')
  let changed=false
  env.StorageService.resolveAttachmentPath=(row,c,strict)=>{
    if(row.id==='11111111'){
      if(strict)throw Error('permission')
      return ''
    }
    return removed&&changed&&row.id==='22222222'?'':row.relativePath
  }
  env.StorageService.sha256File=async(p,fresh)=>{
    assert.ok(fresh)
    if(p.includes('33333333'))changed=true
    return (!removed&&changed&&p.includes('22222222')?'d':'b').repeat(64)
  }
  await save('22222222')
  await save('33333333')
  assert.ok(changed)
  assert.deepEqual(discarded,[])
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  assert.equal((await D.queryPrimaryAttachment(73)).id,'33333333')
})

test('recovery keeps incoming bytes changed during the other hash despite unchanged timestamps',async t=>{
  const {D,env,save,discarded}=sqlite(t)
  await save('11111111')
  let incoming='b'
  recoveryReads(env,path=>Buffer.alloc(1234,path.includes('33333333')?incoming:'b'))
  env.fs.statSync=()=>({size:1234,mtime:10,ctime:10})
  env.StorageService.resolveAttachmentPath=(row,c,strict)=>{
    if(row.id!=='11111111')return row.relativePath
    if(strict)throw Error('denied')
    return ''
  }
  env.StorageService.sha256File=async(p,fresh)=>{
    assert.equal(fresh,true)
    if(p.includes('22222222'))incoming='c'
    return (p.includes('33333333')?incoming:'b').repeat(64)
  }
  await save('22222222')
  await save('33333333')
  assert.equal(incoming,'c')
  assert.deepEqual(discarded,[])
  assert.equal((await D.queryPrimaryAttachment(72)).id,'22222222')
  assert.equal((await D.queryPrimaryAttachment(73)).id,'33333333')
})

for(const mode of ['old changed','incoming changed','short read','unchanged','old inode','incoming inode']){
  test('final recovery comparison protects both files across hash completion: '+mode,async t=>{
    const {D,env,save,discarded}=sqlite(t)
    await save('11111111')
    const size=256*1024+7
    const bytes=Buffer.alloc(size,0x42)
    const other=Buffer.from(bytes)
    other[size-1]=0x43
    let inode=10
    const selected=mode==='old inode'?'22222222':'33333333'
    env.fs.statSync=path=>({size,mtime:10,ctime:10,ino:path.includes(selected)?inode:30})
    env.StorageService.resolveAttachmentPath=(row,c,strict)=>{
      if(row.id!=='11111111')return row.relativePath
      if(strict)throw Error('permission')
      return ''
    }
    let replaced=false
    env.StorageService.sha256File=async path=>{
      if(path.includes('22222222'))replaced=true
      return 'b'.repeat(64)
    }
    recoveryReads(env,path=>{
      if(!replaced)return bytes
      // A replacement changes the inode at the path. The open descriptor
      // still reads the original contents, even on the next block.
      if(mode.endsWith('inode')&&path.includes(selected))inode=20
      if(mode==='short read')return bytes.subarray(0,size-1)
      if(mode==='old changed'&&path.includes('22222222'))return other
      if(mode==='incoming changed'&&path.includes('33333333'))return other
      return bytes
    })
    await save('22222222')
    await save('33333333')
    assert.ok(replaced)
    assert.equal((await D.queryPrimaryAttachment(72)).id,'22222222')
    if(mode.endsWith('inode'))assert.equal(inode,20)
    if(mode==='unchanged'){
      assert.equal(await D.queryPrimaryAttachment(73),null)
      assert.deepEqual(discarded,['Storage/33333333/original.pdf'])
    }else{
      assert.deepEqual(discarded,[])
      if(mode==='incoming inode'){
        assert.equal(await D.queryPrimaryAttachment(73),null)
        assert.equal((await D.queryActiveLiteratureItemById(73)).fileType,'pdf-fragment-known')
      }else assert.equal((await D.queryPrimaryAttachment(73)).id,'33333333')
    }
  })
}

test('automatic acquisition does not replace a potentially edited PDF without a strict envelope',async t=>{
  const {D,env,save}=sqlite(t)
  await save('11111111')
  env.fs.statSync=p=>({size:p==='/mock'?234:1234})
  env.StorageService.mayContainEditedPdf=p=>p==='/mock'
  await save('22222222')
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
})

test('fresh bytes are checked when the download enters the primary swap transaction',async t=>{
  const {D,db,env,save,bag}=sqlite(t)
  await save('11111111')
  db.prepare('UPDATE attachments SET promotionDigest=?').run('a'.repeat(64))
  env.fs.statSync=p=>({size:p==='/mock'?234:1234,mtime:10,ctime:10})
  let actual='a'
  env.StorageService.sha256File=async(p,fresh)=>{assert.equal(fresh,true);return actual.repeat(64)}
  env.DBHelper.insertAttachment=async(...args)=>{actual='b';return D.insertAttachment(...args)}
  await save('22222222')
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  assert.equal(bag.browserPdfStatus,'71:')
})

test('a provider restoring the original during final hashing cancels its replacement',async t=>{
  const {D,db,env,save,bag}=sqlite(t)
  await save('11111111')
  db.prepare('UPDATE attachments SET promotionDigest=?').run('a'.repeat(64))
  let originalSize=234,reads=0
  env.fs.statSync=p=>({size:p==='/mock'?originalSize:1234,mtime:10,ctime:10})
  env.StorageService.sha256File=async()=>{
    if(++reads===2)originalSize=1234
    return 'a'.repeat(64)
  }
  await save('22222222')
  assert.equal(originalSize,1234)
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  assert.equal(bag.browserPdfStatus,'71:')
})

test('trusted bytes swapped during the last cloud event roll back the entire repair',async t=>{
  const {D,db,env,save,bag}=sqlite(t)
  await save('11111111')
  db.prepare('UPDATE attachments SET promotionDigest=?').run('a'.repeat(64))
  env.fs.statSync=p=>({size:p==='/mock'?234:1234,mtime:10,ctime:10})
  let actual='a'
  env.StorageService.sha256File=async(p,fresh)=>{assert.equal(fresh,true);return actual.repeat(64)}
  const execute=D.store.executeSql
  D.store.executeSql=(sql,args)=>{
    const result=execute(sql,args)
    if(sql.startsWith('INSERT INTO cloud_sync_events')&&args[3]==='create')actual='b'
    return result
  }
  await save('22222222')
  assert.equal(actual,'b')
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  assert.equal(bag.browserPdfStatus,'71:')
  assert.deepEqual(db.prepare('SELECT attachmentId FROM cloud_sync_events').all().map(row=>row.attachmentId),['11111111'])
})

for(const valid of [false,true])test('large browser download requires a valid PDF to replace a primary, valid='+valid,async t=>{
  const {D,env,tabs,web,bag,save}=sqlite(t)
  await save('11111111')
  const size=17*1024*1024
  env.StorageService.resolveAttachmentPath=a=>a.id==='11111111'?'/mock':a.relativePath
  let position=0
  Object.assign(env.fs,{statSync:p=>({size:p==='/mock'?234:size}),OpenMode:{READ_ONLY:0},WhenceType:{SEEK_SET:0},
    openSync:()=>({fd:5}),closeSync:noop,lseek(fd,n){position=n},readSync(fd,buf){
      if(!position)new Uint8Array(buf).set(Buffer.from('%PDF-1.7\n'))
      else if(valid)new Uint8Array(buf).set(Buffer.from('startxref\n234\n%%EOF\n'),buf.byteLength-20)
      position+=buf.byteLength
      return buf.byteLength
    }})
  const PV=load(source('services/PdfValidator'),{fs:env.fs,hilog:env.hilog,ServiceMsg:{format:s=>s}},'PdfValidator')
  const checks=[]
  env.PdfValidator.prototype.validateFile=p=>{
    const result=new PV().validateFile(p)
    checks.push(result.valid)
    return result
  }
  const errors=[],warnings=[]
  web.onPdfFetchError=e=>errors.push(e)
  web.showToastMessage=m=>warnings.push(m)
  tabs.setDownloadSource('A',71)
  web.begin()
  await next()
  web.html()
  await web.saved
  await next()
  assert.deepEqual(checks,[valid])
  assert.equal(bag.browserPdfStatus,valid?'71:11223344':'71:')
  assert.equal((await D.queryPrimaryAttachment(71)).id,valid?'11223344':'11111111')
  assert.equal(errors.length,valid?0:1)
  if(!valid){
    assert.equal((await D.queryActiveLiteratureItemById(72)).filePath,'Storage/11223344/original.pdf')
    assert.equal((await D.queryActiveLiteratureItemById(72)).fileType,'pdf-fragment-known')
    assert.equal(await D.queryPrimaryAttachment(72),null)
    assert.match(warnings[0],/待恢复/)
    assert.equal(bag.localDataVersion,1)
  }
})

for(const marked of [true,false]){
  test('migration and DOI repair do not promote a damaged 17 MiB recovery, marked='+marked,async t=>{
    for(const method of ['smartImport','smartImportByDoi']){
      const {D,env,db}=sqlite(t)
      const path='Storage/aaaaaaaa/original.pdf'
      const context={filesDir:'/private'}
      db.prepare('UPDATE local_articles SET title=?,filePath=?,fileType=?').run(
        marked?'Retitled':'待恢复 - original.pdf [aaaaaaaa]',path,marked?'pdf-fragment':'pdf')
      const {files}=manualFiles(env)
      files.set(path,'damaged')
      files.set('/mock/download','PDF')
      let offset=0
      Object.assign(env.fs,{OpenMode:{READ_ONLY:0},WhenceType:{SEEK_SET:0},openSync:()=>({fd:5}),
        closeSync:noop,lseek(fd,n){offset=n},readSync(fd,buf){
          if(!offset)new Uint8Array(buf).set(Buffer.from('%PDF-1.7\n'))
          offset+=buf.byteLength
          return buf.byteLength
        }})
      env.fs.statSync=p=>({size:p===path?17*1024*1024:1234})
      env.fs.unlinkSync=p=>files.delete(p)
      env.StorageService.resolveLegacyFilePath=p=>p
      env.StorageService.getFileNameFromUri=()=> 'original.pdf'
      let done=false
      const prefs={isMigrationV2Done:()=>done,setMigrationV2DoneAndWait:async value=>done=value}
      const manual=load(source('services/ManualPdfImportService'),{fs:env.fs,hilog:env.hilog},'ManualPdfImportService')
      const M=load(source('services/MigrationService'),{fs:env.fs,hilog:env.hilog,DBHelper:D,StorageService:env.StorageService,
        ManualPdfImportService:manual,PreferencesUtil:prefs},'MigrationService')
      assert.equal(await M.needsMigration(),true)
      assert.equal(await M.runMigration(context),0)
      assert.equal(await M.needsMigration(),false)
      assert.equal((await D.queryActiveLiteratureItemById(71)).fileType,'pdf-fragment')
      db.exec("UPDATE local_articles SET title='Retitled after migration'")
      assert.equal(await D.queryPrimaryAttachment(71),null)
      assert.equal((await D.queryActiveLiteratureItemById(71)).filePath,path)
      assert.ok(files.has(path))
      env.SmartImportService.constructPublisherPdfUrl=()=>pageUrl+'.pdf'
      env.SmartImportService.downloadPdf=async()=>'/mock/download'
      const result=await env.SmartImportService[method]('10.1234/article',context,71)
      assert.equal(result.status,'imported_with_pdf')
      assert.equal(result.article.fileType,'pdf')
      assert.equal((await D.queryPrimaryAttachment(71)).id,'11223344')
      assert.equal((await D.queryActiveLiteratureItemById(71)).fileType,'pdf')
    }
  })
}

function legacyPdfBytes(mode){
  if(['marked','renamed damage','valid','short read'].includes(mode)){
    const pdf=Buffer.alloc(1024,0x20)
    pdf.write('%PDF-1.7')
    if(mode!=='renamed damage')pdf.write('startxref\n234\n%%EOF\n',pdf.length-20)
    return pdf
  }
  let text='%PDF-1.7\n'
  const offsets=[0]
  for(const body of ['<< /Type /Catalog /Pages 2 0 R >>','<< /Type /Pages /Count 1 /Kids [3 0 R] >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << >> >>']){
    offsets.push(text.length)
    text+=(offsets.length-1)+' 0 obj\n'+body+'\nendobj\n'
  }
  const offset=text.length
  if(mode==='restore stream'){
    const stream=Buffer.alloc(5*7)
    for(const [i,n] of [...offsets,offset].entries()){
      stream[i*7]=i?1:0
      stream.writeUInt32BE(n,i*7+1)
      stream.writeUInt16BE(i?0:65535,i*7+5)
    }
    text+='4 0 obj\n<< /Type /XRef /Size 5 /W [1 4 2] /Root 1 0 R /Length 35 >>\nstream\n'+
      stream.toString('latin1')+'\nendstream\nendobj\n'
  }else{
    text+='xref\n0 4\n0000000000 65535 f \n'+offsets.slice(1).map(n=>String(n).padStart(10,'0')+
      ' 00000 n \n').join('')+'trailer\n<< /Size 4 /Root 1 0 R >>\n'
  }
  text+='startxref\n'+(mode==='bad offset'?offset+1:offset)+'\n%%EOF\n'
  text+=mode==='spaces'?' '.repeat(4500):'% edited\n'.repeat(540)
  return Buffer.from(text,'latin1')
}

function incrementalDownload(){
  const first=legacyPdfBytes('restore table').subarray(0,1246)
  const revision='1 0 obj\n<< /Type /Catalog /Pages 2 0 R /Updated true >>\nendobj\n'
  const xref='xref\n1 1\n'+String(first.length).padStart(10,'0')+' 00000 n \ntrailer\n<< /Prev '+first.indexOf('xref')+
    ' /Root 1 0 R /Size 4 >>\nstartxref\n'+(first.length+revision.length)+'\n%%EOF\n'
  return {first,full:Buffer.concat([first,Buffer.from(revision+xref)])}
}

for(const change of ['none','after validation','during validation']){
  test('browser download preserves its validated identity while awaiting the owner: '+change,async t=>{
    const {D,env,tabs,web,bag,discarded}=sqlite(t)
    let bytes=incrementalDownload().full,ino=10
    const replace=()=>{bytes=Buffer.alloc(bytes.length,0);ino=22}
    recoveryReads(env,()=>bytes)
    env.fs.statSync=()=>({size:bytes.length,mtime:10,ctime:10,ino})
    env.fs.WhenceType={SEEK_SET:0}
    env.fs.lseek=(fd,n)=>fd.offset=n
    const PV=load(source('services/PdfValidator'),{fs:env.fs,hilog:env.hilog,ServiceMsg:{format:s=>s}},'PdfValidator')
    const checks=[]
    env.PdfValidator.prototype.validateFile=p=>{
      const result=new PV().validateFile(p)
      checks.push(result.valid)
      if(change==='during validation')replace()
      return result
    }
    tabs.setDownloadSource('A',71)
    web.begin()
    await next()
    web.html()
    if(change==='after validation')replace()
    await web.saved
    assert.deepEqual(checks,[true])
    assert.equal(new PV().validateFile('path').valid,change==='none')
    assert.equal((await D.queryPrimaryAttachment(71))?.id,change==='none'?'11223344':undefined)
    assert.equal(bag.browserPdfStatus,change==='none'?'71:11223344':'71:')
    assert.deepEqual(discarded,[])
    if(change!=='none')assert.equal((await D.queryActiveLiteratureItemById(72)).fileType,'pdf-fragment-known')
  })
}

for(const mode of ['marked','renamed damage','valid','short read','spaces','comments',
  'restore table','restore stream','bad offset']){
  test('legacy recovery handling on double click, tab restore and migration: '+mode,async t=>{
    const {D,db,env}=sqlite(t)
    const marked=mode==='marked'||mode.startsWith('restore')||mode==='bad offset'
    const valid=mode.startsWith('restore')||['valid','spaces','comments'].includes(mode)
    const path='Storage/aaaaaaaa/original.pdf'
    db.prepare('UPDATE local_articles SET title=?,filePath=?,fileType=?').run(
      'Retitled',path,marked?'pdf-fragment':'pdf')
    const manual=load(source('services/ManualPdfImportService'),
      {fs:env.fs,hilog:env.hilog,StorageService:env.StorageService,DBHelper:D},'ManualPdfImportService')
    const pdf=legacyPdfBytes(mode)
    recoveryReads(env,()=>pdf)
    const readPdf=env.fs.readSync
    Object.assign(env.fs,{WhenceType:{SEEK_SET:0},
      stat:async()=>({size:pdf.length}),statSync:()=>({size:pdf.length}),
      lseek(fd,n){fd.offset=n},readSync:(fd,buf)=>readPdf(fd,buf)-(mode==='short read'?1:0)})
    env.StorageService.sha256File=async()=>require('node:crypto').createHash('sha256').update(pdf).digest('hex')
    env.DBHelper.queryLocalArticleById=D.queryActiveLiteratureItemById
    env.StorageService.resolveLegacyFilePath=p=>p
    const storage=load(part('services/StorageService','const MAX_PDF_REVISIONS','class FileHashCacheEntry')+
      'class StorageService {'+part('services/StorageService','  static hasPdfEnvelope(',
      '  private static wrapperAvailable(')+'}',{fs:env.fs,hilog:env.hilog},'StorageService')
    env.StorageService.hasPdfEnvelope=storage.hasPdfEnvelope
    env.PreferencesUtil.isCloudSyncConfigured=()=>false
    const opened=[],read=[]
    const deps={...env,ManualPdfImportService:manual,TabManager:{openTab:id=>opened.push(id)},WorkspaceTab:{pdf:id=>id}}
    const Page=load('class Page {'+part('pages/Index','  private async readableLocalPdf(',
      '  private async saveLocalReadStatus(')+'}',deps,'Page')
    const page=Object.assign(new Page(),{showToast:noop,saveLocalReadStatus:id=>read.push(id)})
    await page.handleLocalArticleDoubleClick(71)
    assert.deepEqual(opened,valid?[71]:[])
    assert.deepEqual(read,valid?[71]:[])
    if(marked&&valid){
      assert.equal((await D.queryActiveLiteratureItemById(71)).fileType,'pdf')
      db.exec("UPDATE local_articles SET fileType='pdf-fragment'")
    }
    const Reader=load('class Reader {'+part('components/PdfReaderView','  private async loadArticleInfo(',
      '  private async openPdf(')+'}',deps,'Reader')
    const reader=Object.assign(new Reader(),{loadToken:1,loadedArticleId:71,pdfPath:'',
      getUIContext:()=>({getHostContext:()=>({})}),openPdf:p=>{reader.pdfPath=p}})
    await reader.loadArticleInfo(1)
    assert.equal(reader.pdfPath,valid?path:'')
    if(marked&&valid){
      assert.equal((await D.queryActiveLiteratureItemById(71)).fileType,'pdf')
      db.exec("UPDATE local_articles SET fileType='pdf-fragment'")
    }
    let done=false
    const prefs={isMigrationV2Done:()=>done,setMigrationV2DoneAndWait:async yes=>done=yes}
    env.StorageService.getFileNameFromUri=()=> 'original.pdf'
    env.StorageService.saveFileToHexStorage=async(id,p,name,itemId)=>({id,itemId,fileName:name,
      relativePath:'Storage/'+id+'/'+name,fileSize:pdf.length,isPrimary:true,mimeType:'application/pdf',createdTime:12})
    const M=load(source('services/MigrationService'),{fs:env.fs,hilog:env.hilog,DBHelper:D,StorageService:env.StorageService,
      ManualPdfImportService:manual,PreferencesUtil:prefs},'MigrationService')
    assert.equal(await M.runMigration({}),valid?1:0)
    assert.equal(done,mode!=='short read')
    assert.equal((await D.queryActiveLiteratureItemById(71)).fileType,
      valid||mode==='short read'?'pdf':'pdf-fragment')
  })
}

for(const phase of ['before commit','during commit','after commit','changed owner','bad copy','none',
  'in-place before commit','in-place during commit','in-place after commit','destination edit','short read']){
  test('migration checks identity through the write and before removing the legacy source: '+phase,async t=>{
    const {D,db,env}=sqlite(t)
    env.StorageService.isExternalStorage=()=>false
    const path='Storage/aaaaaaaa/original.pdf',dest='Storage/11223344/original.pdf'
    db.prepare("UPDATE local_articles SET title=?,filePath=?,fileType='pdf-fragment'").run('Renamed',path)
    const old=legacyPdfBytes('restore table')
    const changed=Buffer.from(old.toString().replace('612 792','695 793'))
    const files=new Map([[path,old]])
    recoveryReads(env,p=>files.get(p))
    env.fs.statSync=p=>({size:files.get(p).length,ctime:10,mtime:10,
      ino:!phase.startsWith('in-place')&&phase!=='destination edit'&&files.get(p)===changed?22:11})
    env.fs.unlinkSync=p=>files.delete(p)
    env.fs.unlink=async p=>files.delete(p)
    env.fs.WhenceType={SEEK_SET:0}
    env.fs.lseek=(fd,n)=>fd.offset=n
    Object.assign(env.StorageService,{
      hasPdfEnvelope:()=>true,resolveLegacyFilePath:p=>files.has(p)?p:'',
      resolveIncomingFilePath:p=>files.has(p)?p:'',discardIncomingFile:p=>files.delete(p),
      getFileNameFromUri:()=> 'original.pdf',
      filesMatchBySha256:async(p,q)=>files.get(p).equals(files.get(q)),
      sha256File:async(p,fresh)=>{
        assert.equal(fresh,true)
        return require('node:crypto').createHash('sha256').update(files.get(p)).digest('hex')
      },
      saveFileToHexStorage:async(id,p,name,itemId)=>{
        files.set(dest,phase==='bad copy'?changed:files.get(p))
        return {id,itemId,fileName:name,relativePath:dest,fileSize:old.length,isPrimary:true,mimeType:'application/pdf',createdTime:12}
      }
    })
    const manual=load(source('services/ManualPdfImportService'),
      {fs:env.fs,hilog:env.hilog,StorageService:env.StorageService,DBHelper:D},'ManualPdfImportService')
    let done=false
    const prefs={isMigrationV2Done:()=>done,setMigrationV2DoneAndWait:async yes=>done=yes}
    const M=load(source('services/MigrationService'),{fs:env.fs,hilog:env.hilog,DBHelper:D,
      StorageService:env.StorageService,ManualPdfImportService:manual,PreferencesUtil:prefs},'MigrationService')
    const commit=D.commitMigratedAttachment,update=D.store.update
    D.store.update=(values,p)=>{
      const result=update(values,p)
      if(phase.endsWith('during commit')&&values.hasPrimaryAttachment)files.set(path,changed)
      if(phase==='destination edit'&&values.hasPrimaryAttachment)files.set(dest,changed)
      return result
    }
    D.commitMigratedAttachment=async(...args)=>{
      if(phase.endsWith('before commit'))files.set(path,changed)
      if(phase==='short read'){
        const read=env.fs.readSync
        env.fs.readSync=(fd,buf)=>read(fd,buf)-1
      }
      if(phase==='changed owner')db.exec("UPDATE local_articles SET filePath='replacement.pdf'")
      await commit(...args)
      if(phase.endsWith('after commit'))files.set(path,changed)
    }
    const ok=phase==='none'||phase.endsWith('after commit')
    assert.equal(await M.runMigration({filesDir:'/private'}),ok?1:0)
    assert.equal(done,ok)
    assert.equal((await D.queryPrimaryAttachment(71))?.id,ok?'11223344':undefined)
    assert.equal((await D.queryActiveLiteratureItemById(71)).filePath,ok?'':phase==='changed owner'?'replacement.pdf':path)
    assert.equal(files.get(path),phase==='none'?undefined:phase.endsWith('commit')?changed:old)
    assert.equal(files.get(dest),ok?old:phase==='destination edit'?changed:undefined)
  })
}

for(const mode of ['null','empty','null damaged','type changed','shared','relative alias','external alias','file URI',
  'trash','existing attachment','later owner','second copy failed']){
  test('migration respects nullable file types and every remaining source reference: '+mode,async t=>{
    const {D,db,env}=sqlite(t)
    env.StorageService.isExternalStorage=()=>mode==='external alias'
    const relative='Storage/aaaaaaaa/shared file.pdf'
    const path=mode==='external alias'?'/data/.citeora-incoming/aaaaaaaa/shared file.pdf':'/private/'+relative
    const uri='file://'+encodeURI(path)
    const data=legacyPdfBytes('restore table')
    const files=new Map([[path,data]])
    const dual=['shared','relative alias','external alias','file URI','second copy failed'].includes(mode)
    db.prepare("UPDATE local_articles SET title='First',filePath=?,fileType=?").run(
      mode.endsWith('alias')?path:relative,mode==='empty'?'':mode.startsWith('null')||mode==='type changed'?null:'pdf')
    const addOwner=()=>db.prepare('INSERT INTO local_articles(id,title,filePath,fileType,deletedAt) VALUES(72,?,?,?,?)')
      .run('Second',mode==='file URI'?uri:relative,'pdf',mode==='trash'?20:0)
    if(dual||mode==='trash')addOwner()
    if(mode==='existing attachment'){
      db.exec("INSERT INTO local_articles(id,title) VALUES(72,'Second')")
      db.prepare('INSERT INTO attachments(id,itemId,fileName,relativePath,fileSize,isPrimary,createdTime) VALUES(?,?,?,?,?,?,?)')
        .run('aaaaaaaa',72,'shared file.pdf',relative,data.length,1,1)
    }
    recoveryReads(env,p=>files.get(p))
    env.fs.WhenceType={SEEK_SET:0}
    env.fs.lseek=(fd,n)=>fd.offset=n
    env.fs.statSync=p=>({size:files.get(p).length,ctime:10,mtime:10,ino:p===path?11:22})
    const removed=[]
    env.fs.unlinkSync=p=>{
      removed.push([p,db.prepare('SELECT count(*) n FROM attachments').get().n])
      return files.delete(p)
    }
    env.fs.unlink=async p=>env.fs.unlinkSync(p)
    let counter=0
    Object.assign(env.StorageService,{
      hasPdfEnvelope:()=>mode!=='null damaged',
      uriToPath:p=>decodeURI(p.substring(7)),
      resolveLegacyFilePath:p=>files.has(path)&&[path,relative,uri].includes(p)?path:'',
      resolveIncomingFilePath:p=>files.has(p)?p:'',discardIncomingFile:p=>files.delete(p),
      getFileNameFromUri:()=> 'shared file.pdf',
      generateHexId:async()=>String(++counter).padStart(8,'0'),
      sha256File:async p=>require('node:crypto').createHash('sha256').update(files.get(p)).digest('hex'),
      saveFileToHexStorage:async(id,p,name,itemId)=>{
        if(mode==='second copy failed'&&itemId===72)return null
        const dest='Storage/'+id+'/'+name
        files.set(dest,Buffer.from(files.get(p)))
        return {id,itemId,fileName:name,relativePath:dest,fileSize:data.length,isPrimary:true,mimeType:'application/pdf',createdTime:12}
      }
    })
    const manual=load(source('services/ManualPdfImportService'),
      {fs:env.fs,hilog:env.hilog,StorageService:env.StorageService,DBHelper:D},'ManualPdfImportService')
    let done=false
    const prefs={isMigrationV2Done:()=>done,setMigrationV2DoneAndWait:async yes=>done=yes}
    const M=load(source('services/MigrationService'),{fs:env.fs,hilog:env.hilog,DBHelper:D,
      StorageService:env.StorageService,ManualPdfImportService:manual,PreferencesUtil:prefs},'MigrationService')
    const commit=D.commitMigratedAttachment
    D.commitMigratedAttachment=async(...args)=>{
      if(mode==='type changed')db.exec("UPDATE local_articles SET fileType='pdf-fragment-known' WHERE id=71")
      await commit(...args)
      if(mode==='later owner'&&args[1].id===71)addOwner()
    }
    const failed=mode==='type changed'||mode==='second copy failed'
    const migrated=mode==='type changed'||mode==='null damaged'?0:
      (dual&&mode!=='second copy failed')||mode==='later owner'?2:1
    assert.equal(await M.runMigration({filesDir:'/private'}),migrated)
    assert.equal(done,!failed)
    if(migrated){
      assert.equal((await D.queryActiveLiteratureItemById(71)).filePath,'')
      assert.deepEqual(files.get((await D.queryPrimaryAttachment(71)).relativePath),data)
    }else{
      assert.equal((await D.queryActiveLiteratureItemById(71)).fileType,
        mode==='type changed'?'pdf-fragment-known':'pdf-fragment')
    }
    if(migrated===2)assert.deepEqual(files.get((await D.queryPrimaryAttachment(72)).relativePath),data)
    if(['shared','relative alias','file URI','null','empty','later owner'].includes(mode)){
      assert.deepEqual(removed,[[path,migrated]])
      assert.equal(files.has(path),false)
    }else{
      assert.deepEqual(removed,[])
      assert.equal(files.get(path),data)
    }
  })
}

for(const mode of ['new truncated','old short','known long']){
  test('a valid earlier revision never proves a known truncated download is complete: '+mode,async t=>{
    const {D,db,env,save}=sqlite(t)
    const {first,full}=incrementalDownload()
    let bytes=full
    recoveryReads(env,()=>bytes)
    env.fs.statSync=()=>({size:bytes.length,mtime:10,ctime:10,ino:11})
    env.fs.WhenceType={SEEK_SET:0}
    env.fs.lseek=(fd,n)=>fd.offset=n
    env.StorageService.hasPdfEnvelope=()=>true
    env.StorageService.discardIncomingFile=()=>false
    env.StorageService.resolveLegacyFilePath=p=>p
    let release
    D.writeQueue=new Promise(resolve=>release=resolve)
    const pending=save('11111111')
    await next()
    bytes=mode==='known long'?legacyPdfBytes('restore table'):first
    release()
    await pending
    assert.equal((await D.queryActiveLiteratureItemById(72)).fileType,'pdf-fragment-known')
    if(mode==='old short')db.exec("UPDATE local_articles SET fileType='pdf-fragment' WHERE id=72")
    const manual=load(source('services/ManualPdfImportService'),
      {fs:env.fs,hilog:env.hilog,StorageService:env.StorageService,DBHelper:D},'ManualPdfImportService')
    const row=await D.queryActiveLiteratureItemById(72)
    assert.equal(await manual.isUnverifiedRecovery(row,row.filePath),true)
    let done=false
    const prefs={isMigrationV2Done:()=>done,setMigrationV2DoneAndWait:async yes=>done=yes}
    const M=load(source('services/MigrationService'),{fs:env.fs,hilog:env.hilog,DBHelper:D,
      StorageService:env.StorageService,ManualPdfImportService:manual,PreferencesUtil:prefs},'MigrationService')
    assert.equal(await M.runMigration({}),0)
    assert.equal(done,true)
    assert.equal(await D.queryPrimaryAttachment(72),null)
    assert.equal((await D.queryActiveLiteratureItemById(72)).fileType,row.fileType)
  })
}

for(const change of ['inode','owner path','short xref read','none']){
  test('a previously marked recovery rechecks xref and ownership before clearing the marker: '+change,async t=>{
    const {D,db,env}=sqlite(t)
    const path='Storage/aaaaaaaa/original.pdf'
    db.prepare("UPDATE local_articles SET title=?,filePath=?,fileType='pdf-fragment'").run('Renamed',path)
    const pdf=legacyPdfBytes('restore table')
    let ino=4
    recoveryReads(env,()=>pdf)
    env.fs.statSync=()=>({size:pdf.length,ctime:2,mtime:2,ino})
    env.fs.WhenceType={SEEK_SET:0}
    env.fs.lseek=(fd,n)=>{fd.offset=n}
    const read=env.fs.readSync
    env.fs.readSync=(fd,buf)=>{
      const xref=fd.offset===pdf.indexOf('xref')
      return read(fd,buf)-(xref&&change==='short xref read'?1:0)
    }
    env.StorageService.hasPdfEnvelope=()=>true
    const service=load(source('services/ManualPdfImportService'),
      {fs:env.fs,hilog:env.hilog,StorageService:env.StorageService,DBHelper:D},'ManualPdfImportService')
    const item=await D.queryActiveLiteratureItemById(71)
    let release
    D.writeQueue=new Promise(resolve=>release=resolve)
    const checking=service.isUnverifiedRecovery(item,path)
    if(change==='short xref read'){
      release()
      await assert.rejects(checking,/xref/)
    }else{
      await next()
      if(change==='inode')ino=5
      if(change==='owner path')db.exec("UPDATE local_articles SET filePath='replacement.pdf'")
      release()
      assert.equal(await checking,change!=='none')
    }
    const row=await D.queryActiveLiteratureItemById(71)
    assert.equal(row.fileType,change==='none'?'pdf':'pdf-fragment')
    assert.equal(row.filePath,change==='owner path'?'replacement.pdf':path)
    assert.equal(await D.queryPrimaryAttachment(71),null)
  })
}

test('automatic acquisition respects a compacted PDF with intact envelope during the swap',async t=>{
  const {D,env,save}=sqlite(t)
  await save('11111111')
  env.fs.statSync=p=>({size:p==='/mock'?234:1234})
  let compacted=false
  env.StorageService.hasPdfEnvelope=path=>path==='/mock'&&compacted
  env.DBHelper.insertAttachment=async(...args)=>{compacted=true;return D.insertAttachment(...args)}
  await save('22222222')
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  assert.ok(env.SmartImportService.hasCompletePdf('/mock',await D.queryPrimaryAttachment(71)))
})

test('DOI dialog refreshes the library and publishes a committed recovery even when it warns',async t=>{
  const {D,env,dialog,page}=sqlite(t)
  const {files}=manualFiles(env)
  files.set('/mock/download','PDF')
  env.fs.unlinkSync=p=>files.delete(p)
  env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
  env.DBHelper.insertAttachment=async()=>{throw Error('busy')}
  env.StorageService.discardIncomingFile=()=>false
  env.SmartImportService.constructPublisherPdfUrl=()=>pageUrl+'.pdf'
  env.SmartImportService.downloadPdf=async()=>'/mock/download'
  let sync=0
  env.StorageService.syncLibraryStructure=async()=>{sync++;return true}
  Object.assign(dialog,{website:null,importDoi:'10.1234/abc',onImported:(id)=>page.handleSmartImported(id)})
  dialog.startImport()
  await next()
  await next()
  assert.equal(dialog.importState,'error')
  assert.match(dialog.errorMessage,/保留/)
  assert.equal((await D.queryPrimaryAttachment(72)).id,'11223344')
  assert.equal(page.localDataVersion,1)
  assert.equal(sync,1)
})

test('a late staging truncation rolls the picker replacement and cloud event back together',async t=>{
  const {D,db,env,Service,active}=manualRollbackFixture(t)
  await D.insertAttachment({id:'11111111',itemId:71,fileName:'original.pdf',fileSize:1234,
    relativePath:'Storage/11111111/original.pdf',mimeType:'application/pdf',isPrimary:true,createdTime:12},true,'')
  let size=1234
  env.fs.statSync=p=>({size:p===active?size:1234})
  const execute=D.store.executeSql
  D.store.executeSql=(sql,args)=>{
    const result=execute(sql,args)
    if(sql.startsWith('INSERT INTO cloud_sync_events'))size=0
    return result
  }
  const result=await Service.pickAndAttachToArticle(71,{filesDir:'/private'})
  assert.equal(size,0)
  assert.equal(result.failed,1)
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  assert.equal((await D.queryActiveLiteratureItemById(71)).filePath,'Storage/11111111/original.pdf')
  assert.deepEqual(db.prepare('SELECT attachmentId FROM cloud_sync_events').all().map(row=>row.attachmentId),['11111111'])
})

test('manual replacement aborts after a DOI change and preserves the previous primary',async t=>{
  for(const locked of [false,true]){
    const {D,db,env,Service}=manualRollbackFixture(t)
    db.exec("UPDATE local_articles SET title='Paper A',doi='10.1234/abc' WHERE id=71")
    await D.insertAttachment({id:'11111111',itemId:71,fileName:'original.pdf',fileSize:1234,
      relativePath:'Storage/11111111/original.pdf',mimeType:'application/pdf',isPrimary:true,createdTime:12,
      promotionDigest:'a'.repeat(64)},true,'')
    const copy=env.StorageService.saveFileToHexStorage
    env.StorageService.saveFileToHexStorage=async(...args)=>{
      const attachment=await copy(...args)
      db.exec("UPDATE local_articles SET title='Paper B',doi='10.5555/xyz' WHERE id=71")
      return attachment
    }
    const deleted=[]
    env.StorageService.deleteAttachmentFiles=async row=>{deleted.push(row.id);return true}
    env.StorageService.discardIncomingFile=()=>!locked
    const res=await Service.pickAndAttachToArticle(71,{filesDir:'/private'})
    assert.equal(res.imported,0)
    assert.equal(res.failed,1)
    assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
    assert.equal(!!await D.queryPrimaryAttachment(72),locked)
    assert.deepEqual(deleted,[])
  }
})

test('browser attacher replaces a truncated PDF only with a full download',async t=>{
  const {env,D,save,discarded,bag}=sqlite(t)
  await save('11111111')
  env.fs.statSync=p=>({size:p==='/mock'?234:345})
  await save('22222222')
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
  assert.equal(bag.browserPdfStatus,'71:')
  env.fs.statSync=p=>({size:p==='/mock'?234:1234})
  await save('33333333')
  assert.equal((await D.queryPrimaryAttachment(71)).id,'33333333')
  assert.equal(bag.browserPdfStatus,'71:33333333')
  assert.deepEqual(discarded,['Storage/22222222/original.pdf'])
})

test('nested return URLs are not direct PDF filenames',()=>{
  const {env}=setup()
  for(const name of ['page?file=2024.pdf','page%3Ffile%3D2024.pdf','https%3A%2F%2Fexample.org%2Fa%23paper.pdf']){
    assert.equal(env.SmartImportService.looksLikePdfUrl('https://journal.test/download?file='+name),false)
  }
})

for(const oldSize of [0,32,234]){
  test('browser preserves trusted primary and recovers a different download, bytes='+oldSize,async t=>{
    const {db,D,env,save,bag,discarded,page}=sqlite(t)
    await save('11111111')
    db.prepare('UPDATE attachments SET promotionDigest=?').run('a'.repeat(64))
    env.fs.statSync=p=>({size:p==='/mock'?oldSize:1234})
    env.StorageService.sha256File=async()=> 'b'.repeat(64)
    const warnings=[]
    page.showToast=s=>warnings.push(s)
    await save('22222222')
    const original=await D.queryPrimaryAttachment(71)
    assert.equal(original.id,'11111111')
    assert.equal(original.promotionDigest,'a'.repeat(64))
    assert.equal((await D.queryPrimaryAttachment(72)).id,'22222222')
    assert.equal(bag.browserPdfStatus,'71:')
    assert.match(warnings[0],/待恢复/)
    assert.deepEqual(discarded,[])
    env.StorageService.sha256File=async()=> 'a'.repeat(64)
    await save('33333333')
    const restored=await D.queryPrimaryAttachment(71)
    assert.equal(restored.id,'33333333')
    assert.equal(restored.promotionDigest,original.promotionDigest)
    assert.equal(bag.browserPdfStatus,'71:33333333')
  })
}

test('automatic repair enforces the recorded size for absent and tiny files',async t=>{
  const {D,env,save}=sqlite(t)
  await save('11111111')
  env.fs.statSync=p=>({size:p==='/mock'?32:345})
  await save('22222222')
  env.StorageService.resolveAttachmentPath=()=>''
  await save('33333333')
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
})

test('repair rechecks the digest inside the database transaction',async t=>{
  const {D,db,env,save}=sqlite(t)
  await save('11111111')
  db.prepare('UPDATE attachments SET promotionDigest=?').run('a'.repeat(64))
  env.fs.statSync=p=>({size:p==='/mock'?234:1234})
  env.StorageService.sha256File=async()=>{
    db.prepare('UPDATE attachments SET promotionDigest=?').run('b'.repeat(64))
    return 'a'.repeat(64)
  }
  await save('22222222')
  const original=await D.queryPrimaryAttachment(71)
  assert.equal(original.id,'11111111')
  assert.equal(original.promotionDigest,'b'.repeat(64))
})

test('web fallback retries truncated files and skips complete ones',async()=>{
  const {env,tabs,page}=setup()
  const origin={tabId:'A',url:pageUrl,pdfUrl:pageUrl+'.pdf'}
  env.DBHelper.queryPrimaryAttachment=async()=>({fileSize:1234})
  env.SmartImportService.needsWebViewFallback=()=>true
  await page.checkWebViewFallback(71,page.importRequest,origin)
  assert.equal(page.fetchPdfTrigger,undefined)
  env.fs.statSync=()=>({size:234})
  await page.checkWebViewFallback(71,page.importRequest,origin)
  assert.equal(tabs.takePdf('A',pageUrl,page.fetchPdfTrigger).articleId,71)
})

for(const method of ['smartImport','smartImportByDoi']){
  test(method+' leaves a discoverable file and explicit warning after both insert and cleanup fail',async t=>{
    const {D,env}=sqlite(t)
    const {files,active}=manualFiles(env)
    files.set('/mock/download','PDF')
    env.fs.unlinkSync=p=>files.delete(p)
    env.DBHelper.insertLiteratureItem=D.insertLiteratureItem
    env.DBHelper.insertAttachment=async()=>{throw Error('busy')}
    env.StorageService.discardIncomingFile=()=>false
    const service=env.SmartImportService
    const url='https://example.com/download?file=2024.pdf'
    service.constructPublisherPdfUrl=()=>url
    service.downloadPdf=async()=>'/mock/download'
    const result=await service[method](method==='smartImport'?url:'10.1234/abc',{filesDir:'/private'})
    assert.equal(result.status,'error')
    assert.match(result.errorMessage,/保留/)
    assert.equal(result.fallbackPdfUrl,'')
    assert.equal(result.articleId,72)
    assert.equal((await D.queryPrimaryAttachment(72)).id,'11223344')
    assert.equal((await D.queryActiveLiteratureItemById(72)).filePath,'Storage/11223344/original.pdf')
    assert.ok(files.has(active))
    assert.ok(!files.has('/mock/download'))
  })
}

test('undeletable download never attaches to a concurrently changed DOI',async t=>{
  const {db,D,env}=sqlite(t)
  db.exec("UPDATE local_articles SET title='A',doi='10.1234/a'")
  env.DBHelper.queryLocalArticleByDoi=D.queryLocalArticleByDoi
  const {files}=manualFiles(env)
  files.set('/mock/download','PDF')
  env.StorageService.discardIncomingFile=()=>false
  env.SmartImportService.constructPublisherPdfUrl=()=>pageUrl+'.pdf'
  env.SmartImportService.downloadPdf=async()=>{
    db.exec("UPDATE local_articles SET doi='10.1234/b'")
    return '/mock/download'
  }
  const result=await env.SmartImportService.smartImportByDoi('10.1234/a',{})
  assert.match(result.errorMessage,/待恢复/)
  assert.equal(await D.queryPrimaryAttachment(71),null)
  assert.equal((await D.queryPrimaryAttachment(72)).id,'11223344')
})

test('picker replacement refreshes and warns when deleting the old row fails after commit',async t=>{
  const {D,env,Service}=manualRollbackFixture(t)
  await D.insertAttachment({id:'11111111',itemId:71,fileName:'original.pdf',fileSize:1234,
    relativePath:'Storage/11111111/original.pdf',mimeType:'application/pdf',isPrimary:true,createdTime:12,
    promotionDigest:'a'.repeat(64)},true,'')
  D.deleteAttachment=async()=>{throw Error('busy')}
  env.StorageService.buildPdfFileName=title=>title.startsWith('11223344')?'11223344 - original.pdf':'original.pdf'
  const messages=[]
  let result, syncs=0
  env.StorageService.syncLibraryStructure=async()=>{syncs++;return true}
  const Page=load('class Page {'+part('pages/Index','  private async uploadPdfToCollection(', '  private handlePdfDrop(')+'}',
    {...env,ManualPdfImportService:{pickAndAttachToArticle:async(...a)=>result=await Service.pickAndAttachToArticle(...a)}},'Page')
  const p=Object.assign(new Page(),{localDataVersion:0,showToast:msg=>messages.push(msg)})
  await p.attachPdfToArticle(71)
  assert.equal(result.imported,1)
  assert.equal(result.failed,0)
  assert.equal(result.firstArticleId,71)
  assert.equal(syncs,1)
  assert.equal(p.localDataVersion,1)
  assert.match(messages[0],/新 PDF 已保存.*清理失败/)
  const primary=await D.queryPrimaryAttachment(71)
  assert.equal(primary.id,'11223344')
  assert.notEqual(primary.fileName,(await D.queryAttachmentById('11111111')).fileName)
})

test('RSS import surfaces recovery warnings and rejects composite DOIs without losing ordinary fallback',async()=>{
  const {env,bag}=setup()
  const rows=[], messages=[]
  const Detail=load('class ArticleDetail {'+part('components/ArticleDetail','  private async addToLibrary(', '  build()')+'}',
    {...env,LocalArticle:class{},I18nUtil:{getString:()=> 'added'}},'ArticleDetail')
  const article={doi:'10.1234/abc；<https://doi.org/10.5678/wrong>',title:'Source',link:pageUrl}
  const view=Object.assign(new Detail(),{article,showToast:message=>messages.push(message),onImported:noop})
  env.DBHelper.insertLocalArticle=async entry=>rows.push(entry)
  await view.addToLibrary()
  assert.match(messages.pop(),/DOI/)
  assert.equal(rows.length,0)
  article.doi='10.1234/abc'
  env.SmartImportService.smartImportByDoi=async()=>({articleId:72,status:'error',errorMessage:'待恢复'})
  await view.addToLibrary()
  assert.equal(messages.pop(),'待恢复')
  assert.equal(rows.length,0)
  assert.equal(bag.localDataVersion,1)
  env.SmartImportService.smartImportByDoi=async()=>{
    view.article={...article,doi:'10.1234/changed'}
    throw Error('offline')
  }
  await view.addToLibrary()
  assert.equal(rows.length,1)
  assert.equal(rows[0].doi,article.doi)
  assert.equal(messages.pop(),'added')
  assert.equal(bag.localDataVersion,2)
})

function manualRollbackFixture(t){
  const {D,db,env}=sqlite(t)
  const {DOMAIN,TAG,...deps}=env
  const picker={DocumentSelectOptions:class{},DocumentViewPicker:class{async select(){return ['/source.pdf']}}}
  const Service=load(source('services/ManualPdfImportService'),{...deps,DBHelper:D,picker},'ManualPdfImportService')
  D.queryCollectionById=async id=>({id})
  db.exec("ALTER TABLE notes ADD COLUMN type TEXT DEFAULT 'item'")
  Service.isValidPdfFile=()=>true
  Service.titleFromUri=()=> 'Picked'
  Service.findDuplicatePdf=async()=>null
  const {files,active}=manualFiles(env)
  const run=()=>Service.importUris(['/source.pdf'],2,{filesDir:'/private'})
  return {D,db,env,files,active,Service,run}
}

for(const existing of [false,true])test('permissions lost after picker copy retain the owner, existing='+existing,async t=>{
  const {D,env,files,active,Service,run}=manualRollbackFixture(t)
  const {DOMAIN,TAG,...deps}=env
  const Storage=load(source('services/StorageService'),{fs:env.fs,hilog:env.hilog},'StorageService')
  Storage.isExternalStorage=()=>false
  env.StorageService.resolveIncomingFilePath=Storage.resolveIncomingFilePath
  env.StorageService.discardIncomingFile=Storage.discardIncomingFile
  env.fs.accessSync=()=>{throw Object.assign(Error('no access'),{code:13900012})}
  D.insertAttachment=async()=>{throw Error('busy')}
  const result=existing?await Service.pickAndAttachToArticle(71,{filesDir:'/private'}):await run()
  assert.equal(result.failed,1)
  assert.match(result.recoveryMessage,/权限/)
  assert.equal(files.get(active),'selected bytes')
  assert.equal((await D.queryPrimaryAttachment(existing?71:72)).id,'11223344')
})

test('recovery retains a legacy owner if even the attachment table rejects new writes',async t=>{
  const {D,db,env,files,active,run}=manualRollbackFixture(t)
  db.exec("CREATE TRIGGER blocked BEFORE INSERT ON attachments BEGIN SELECT RAISE(ABORT,'busy'); END")
  env.StorageService.discardIncomingFile=()=>false
  const result=await run()
  assert.equal(result.failed,1)
  assert.match(result.recoveryMessage,/文件路径/)
  assert.equal(files.get(active),'selected bytes')
  assert.equal((await D.queryActiveLiteratureItemById(72)).filePath,'Storage/11223344/original.pdf')
  assert.equal(await D.queryPrimaryAttachment(72),null)
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,2)
})

test('picker recovery updates list and displays warning even when imported count is zero',async t=>{
  const {D,env,Service}=manualRollbackFixture(t)
  await D.insertAttachment({id:'11111111',itemId:71,fileName:'original.pdf',fileSize:1234,
    relativePath:'Storage/11111111/original.pdf',mimeType:'application/pdf',isPrimary:true,createdTime:12},true,'')
  env.StorageService.discardIncomingFile=()=>false
  D.insertAttachment=async()=>{throw Error('busy')}
  const messages=[]
  const Page=load('class Page {'+part('pages/Index','  private async uploadPdfToCollection(', '  private handlePdfDrop(')+'}',
    {...env,ManualPdfImportService:Service},'Page')
  const p=Object.assign(new Page(),{localDataVersion:0,showToast:msg=>messages.push(msg)})
  await p.attachPdfToArticle(71)
  assert.match(messages[0],/待恢复/)
  assert.equal(p.localDataVersion,1)
  assert.equal((await D.queryPrimaryAttachment(72)).id,'11223344')
  assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
})

test('mixed picker result keeps both partial-success counts and a recovery warning',async()=>{
  const {env}=setup()
  const result={imported:2,failed:1,recoveryMessage:'recovery'}
  const Page=load('class Page {'+part('pages/Index','  private async uploadPdfToCollection(', '  private handlePdfDrop(')+'}',
    {...env,ManualPdfImportService:{pickAndImport:async()=>result},I18nUtil:{format:(_,id,n,m)=>n+' / '+m}},'Page')
  const messages=[]
  const p=Object.assign(new Page(),{localDataVersion:0,showToast:msg=>messages.push(msg),
    getUIContext:()=>({getHostContext:()=>({})})})
  await p.uploadPdfToCollection(1)
  assert.equal(p.localDataVersion,1)
  assert.deepEqual(messages,['2 / 1\nrecovery'])
})

test('manual import rolls back the file and new row if collection link commit fails',async t=>{
  const {D,db,files,run}=manualRollbackFixture(t)
  const commit=D.store.commit
  D.store.commit=()=>{
    if(db.prepare('SELECT count(*) n FROM collection_articles').get().n)throw Error('link commit failed')
    return commit()
  }
  const result=await run()
  assert.equal(result.failed,1)
  assert.equal(result.imported,0)
  assert.equal(files.size,0)
  assert.equal(await D.queryActiveLiteratureItemById(72),null)
  assert.equal(await D.queryPrimaryAttachment(72),null)
  assert.equal(D.pendingLinks.size,0)
})

test('a failed category commit never publishes or invalidates rollback ownership',async t=>{
  const {D,db}=sqlite(t)
  const createdItem=await D.queryActiveLiteratureItemById(71)
  const link={id:71,created:true,linked:false,createdItem}
  const commit=D.store.commit
  const revision=createdItem.dateModified
  D.store.commit=()=>{throw Error('failed commit')}
  await assert.rejects(D.addArticleToCollection(71,2,true,undefined,link))
  assert.equal(createdItem.dateModified,revision)
  assert.equal(link.linked,false)
  assert.equal(D.pendingLinks.size,0)
  D.store.commit=commit
  await D.addArticleToCollection(71,2,true,undefined,link)
  assert.equal(createdItem.dateModified,(await D.queryActiveLiteratureItemById(71)).dateModified)
  D.store.commit=()=>{throw Error('failed commit')}
  await assert.rejects(D.removeArticleFromCollection(71,2,true,link))
  assert.equal(link.linked,true)
  assert.equal(D.pendingLinks.get('71:2'),link)
  D.store.commit=commit
  await D.removeArticleFromCollection(71,2,true,link)
  assert.equal(db.prepare('SELECT count(*) n FROM collection_articles').get().n,0)
  assert.equal(D.pendingLinks.size,0)
})

test('category insertion and moves recheck parents inside the queued transaction',async t=>{
  const {D,db}=sqlite(t)
  const root=await D.insertCollection('Root',0)
  const child=await D.insertCollection('Child',root)
  await assert.rejects(D.updateCollection({id:root,parentId:child,name:'Cycle',sortOrder:1}),/Invalid collection parent/)
  const removed=D.deleteCollection(2)
  await assert.rejects(D.insertCollection('Orphan',2),/Missing collection/)
  await removed
  await assert.rejects(D.updateCollection({id:child,parentId:2,name:'Moved',sortOrder:1}),/Missing collection/)
  assert.equal(db.prepare('SELECT parentId FROM collections WHERE id=?').get(child).parentId,root)
  assert.equal(db.prepare("SELECT count(*) n FROM collections WHERE name='Orphan'").get().n,0)
})

test('a failed directory removal after deleting the PDF never leaves a phantom filePath',async t=>{
  const {D,env,files,active,run}=manualRollbackFixture(t)
  D.insertAttachment=async()=>{throw Error('busy')}
  env.StorageService.discardIncomingFile=()=>{files.delete(active);return false}
  const result=await run()
  assert.equal(result.failed,1)
  assert.equal(files.size,0)
  assert.equal(await D.queryActiveLiteratureItemById(72),null)
})

for(const mode of ['retry','fallback','old primary','deleted file']){
  test('failed picker registration on existing literature keeps only real files: '+mode,async t=>{
    const {D,env,files,active,Service}=manualRollbackFixture(t)
    if(mode==='old primary'){
      await D.insertAttachment({id:'11111111',itemId:71,fileName:'original.pdf',fileSize:1234,
        relativePath:'Storage/11111111/original.pdf',mimeType:'application/pdf',isPrimary:true,createdTime:12},true,'')
    }
    const insert=D.insertAttachment
    let attempts=0
    D.insertAttachment=async(...args)=>{
      if(++attempts===1||mode==='fallback')throw Error('busy')
      return insert(...args)
    }
    env.StorageService.discardIncomingFile=()=>{if(mode==='deleted file')files.delete(active);return false}
    const result=await Service.pickAndAttachToArticle(71,{filesDir:'/private'})
    assert.equal(result.failed,1)
    const original=await D.queryActiveLiteratureItemById(71)
    const recovery=await D.queryActiveLiteratureItemById(72)
    if(mode==='old primary'){
      assert.equal((await D.queryPrimaryAttachment(71)).id,'11111111')
      assert.equal(original.filePath,'Storage/11111111/original.pdf')
      assert.match(result.errorMessage,/待恢复/)
      assert.equal(recovery.filePath,'Storage/11223344/original.pdf')
      assert.equal((await D.queryPrimaryAttachment(72)).id,'11223344')
      assert.equal((await D.queryAttachmentsByItemId(72)).length,1)
      assert.equal(recovery.hasPrimaryAttachment,true)
    }else{
      assert.equal(original.filePath,mode==='deleted file'?'':'Storage/11223344/original.pdf')
      assert.equal(!!await D.queryPrimaryAttachment(71),mode!=='deleted file')
      assert.equal(recovery,null)
    }
    assert.equal(files.has(active),mode!=='deleted file')
  })
}

test('failed registration and failed file cleanup keep an owner even if the retry fails',async t=>{
  for(const persistent of [false,true]){
    const {D,env,files,active,run}=manualRollbackFixture(t)
    const insert=D.insertAttachment
    let attempts=0
    D.insertAttachment=async(...args)=>{
      if(++attempts===1||persistent)throw Error('busy')
      return insert(...args)
    }
    env.StorageService.discardIncomingFile=()=>false
    const result=await run()
    assert.equal(result.failed,1)
    assert.equal(files.get(active),'selected bytes')
    assert.equal((await D.queryActiveLiteratureItemById(72)).filePath,'Storage/11223344/original.pdf')
    assert.equal((await D.queryPrimaryAttachment(72)).id,'11223344')
    assert.equal(attempts,2)
  }
})

for (const stage of ['delete','commit','partial cleanup','backup']){
  test('manual import keeps the registered PDF if rollback fails at '+stage,async t=>{
    const {D,db,env,files,active,run}=manualRollbackFixture(t)
    env.StorageService.syncLibraryStructure=async()=>{
      if(stage==='delete')db.exec("CREATE TRIGGER busy BEFORE DELETE ON local_articles BEGIN SELECT RAISE(ABORT,'busy'); END")
      if(stage==='commit')D.store.commit=()=>{throw Error('failed commit')}
      if(stage==='partial cleanup')env.StorageService.deleteItemFiles=async()=>{files.delete(active);return false}
      if(stage==='backup')env.StorageService.filesMatchBySha256=async()=>false
      return false
    }
    const result=await run()
    assert.ok(result.syncFailed)
    assert.equal(result.imported,1)
    assert.ok(await D.queryActiveLiteratureItemById(72))
    assert.equal((await D.queryPrimaryAttachment(72)).id,'11223344')
    assert.deepEqual([...files],[[active,'selected bytes']])
  })
}

test('deleting a category during a manual import prevents links to the old id',async t=>{
  for(const duplicate of [true,false]){
    const {D,db,files,Service,run}=manualRollbackFixture(t)
    Service.findDuplicatePdf=async()=>{
      await D.deleteCollection(2)
      return duplicate?{attachment:{itemId:71}}:null
    }
    const result=await run()
    assert.equal(result.failed,1)
    assert.equal(result.imported,0)
    assert.equal(files.size,0)
    assert.equal(db.prepare('SELECT COUNT(*) n FROM collection_articles').get().n,0)
    assert.equal(db.prepare('SELECT COUNT(*) n FROM local_articles').get().n,1)
  }
})

test('rename and delete include a category member queued immediately before the write',async t=>{
  for(const action of ['rename','delete']){
    const {D,db}=sqlite(t)
    db.exec("UPDATE local_articles SET dateModified=5000000000000")
    const run=D.runTransaction
    D.runTransaction=async(...args)=>{
      D.runTransaction=run
      await D.addArticleToCollection(71,2)
      await D.completeCloudSyncEventsCreatedBefore(Date.now())
      return run(...args)
    }
    if(action==='delete')assert.equal(await D.deleteCollection(2),1)
    else await D.updateCollection({id:2,parentId:0,name:'Renamed',sortOrder:1})
    assert.equal((await D.queryActiveLiteratureItemById(71)).dateModified,5000000000002)
    assert.equal(await D.hasPendingCloudSyncEvents(),true)
  }
})

test('multi-category add records one revision and one notification for new memberships only',async t=>{
  const {D,db}=sqlite(t)
  db.exec('INSERT INTO collections(id,parentId) VALUES(3,1);UPDATE local_articles SET dateModified=5000000000000')
  const link={id:71,created:false,linked:false}
  await D.addArticleToCollection(71,1,false,undefined,link)
  let notifications=0
  D.notifyCloudChange=()=>notifications++
  const targets=[3,1,2,3]
  const write=D.addArticleToCollections(71,targets)
  targets.length=0
  assert.deepEqual(await write,[3,2])
  assert.deepEqual(await D.addArticleToCollections(71,[1,2,3]),[])
  assert.deepEqual(await D.addArticleToCollections(71,[]),[])
  assert.equal(D.pendingLinks.get('71:1'),link)
  assert.equal(notifications,1)
  assert.equal((await D.queryActiveLiteratureItemById(71)).dateModified,5000000000001)
  assert.deepEqual(db.prepare('SELECT operation,revision FROM cloud_sync_events').all()
    .map(r=>[r.operation,r.revision]),[['move',5000000000001]])
  assert.deepEqual(db.prepare('SELECT collectionId FROM collection_articles ORDER BY collectionId').all()
    .map(r=>r.collectionId),[1,2,3])
})

test('multi-category add rolls back all changes on an invalid destination, event error or commit failure',async t=>{
  const {D,db}=sqlite(t)
  db.exec('UPDATE local_articles SET dateModified=50')
  let notifications=0
  D.notifyCloudChange=()=>notifications++
  await assert.rejects(D.addArticleToCollections(71,[1,99]),/Missing collection/)
  for(const id of [0,-1,NaN,1.5,Number.MAX_SAFE_INTEGER+1]){
    await assert.rejects(D.addArticleToCollections(71,[1,id]),/Invalid collection/)
  }
  db.exec("CREATE TRIGGER busy BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'busy'); END")
  await assert.rejects(D.addArticleToCollections(71,[1,2]),/busy/)
  db.exec('DROP TRIGGER busy')
  D.store.commit=()=>{throw Error('commit failed')}
  await assert.rejects(D.addArticleToCollections(71,[1,2]),/commit failed/)
  assert.equal(db.prepare('SELECT count(*) n FROM collection_articles').get().n,0)
  assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,0)
  assert.equal((await D.queryActiveLiteratureItemById(71)).dateModified,50)
  assert.equal(notifications,0)
})

test('multi-category add cannot link a deleted or missing article',async t=>{
  const {D,db}=sqlite(t)
  db.exec('UPDATE local_articles SET deletedAt=55')
  await assert.rejects(D.addArticleToCollections(71,[1,2]),/Missing article/)
  await assert.rejects(D.addArticleToCollections(91,[1,2]),/Missing article/)
  assert.equal(db.prepare('SELECT count(*) n FROM collection_articles').get().n,0)
  assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,0)
})

test('concurrent multi-category confirmations are serialized and stale import rollback cannot remove a recreated link',async t=>{
  const {D,db}=sqlite(t)
  const link={id:71,created:false,linked:false}
  await D.addArticleToCollection(71,1,false,undefined,link)
  await D.removeArticleFromCollection(71,1,false)
  assert.deepEqual(await Promise.all([
    D.addArticleToCollections(71,[1,2]),D.addArticleToCollections(71,[2,1])
  ]),[[1,2],[]])
  await D.removeArticleFromCollection(71,1,true,link)
  assert.equal(db.prepare('SELECT count(*) n FROM collection_articles').get().n,2)
  assert.equal(db.prepare('SELECT count(*) n FROM cloud_sync_events').get().n,1)
})
