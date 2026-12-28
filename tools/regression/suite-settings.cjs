// Exercise production settings, navigation and scoped cancellation without device I/O.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const read = file => fs.readFileSync(path.join(__dirname, '../../entry/src/main/ets', file+'.ets'), 'utf8')
const settings = read('components/StorageSettingsDialog')
const sync = read('components/CloudSyncDialog')
const smart = read('components/SmartImportDialog')
const service = read('services/SmartImportService')
const help = read('components/HelpGuideDialog')
const method = (src, name) => {
  const start = src.search(new RegExp('  (?:private )?(?:static )?(?:async )?'+name+'\\('))
  assert.ok(start>=0, name)
  return src.slice(start, src.indexOf('\n  }', start)+4)
}
function controller(src, methods, deps={}, name='UI') {
  const code = 'class '+name+' {\n'+methods.map(m=>method(src,m)).join('\n')+'\n}'
  return Function(...Object.keys(deps),stripTypeScriptTypes(code)+'; return '+name)(...Object.values(deps))
}
for (const width of [320, 375, 480, 600, 679, 680, 768, 1024, 1440]) {
  test('settings navigation at '+width+'vp handles a single back and keeps the selected page when resized', () => {
    let closed=0
    const Panel = controller(settings,['dualPane','selectSection','currentSection','handleSettingsBack','back'],{Edge:{Top:0}})
    const p=Object.assign(new Panel(),{windowWidth:width,sectionIndex:-1,sectionScroll:{scrollEdge(){}},onRequestClose(){closed++}})
    assert.equal(p.currentSection(),width>=680?0:-1)
    p.selectSection(6)
    p.windowWidth=width>=680?360:1024
    assert.equal(p.currentSection(),6)
    p.windowWidth=width
    p.backRequest=1
    p.handleSettingsBack()
    p.handleSettingsBack()
    assert.equal(closed,width>=680?1:0)
    if(width<680){
      assert.equal(p.currentSection(),-1)
      p.backRequest++
      p.handleSettingsBack()
      assert.equal(closed,1)
    }
  })
}
test('help changes topic and returns to top without resetting the topic on invalid choices',()=>{
  let top=0
  const Help = controller(help,['selectTopic'],{Edge:{Top:0}})
  const h=Object.assign(new Help(),{topics:Array(7),currentPage:0,contentScroll:{scrollEdge(){top++}}})
  for(const p of [4,-1,7])h.selectTopic(p)
  assert.equal(h.currentPage,4)
  assert.equal(top,1)
})
test('short-screen welcome scrolls independently of both actions, and help and import account for fold insets',()=>{
  const welcome = settings.slice(settings.indexOf('export struct WelcomeStorageDialog'))
  assert.match(welcome,/Scroll\(\)[\s\S]*?welcome_title[\s\S]*?\.layoutWeight\(1\)\.align\(Alignment.Top\)[\s\S]*?welcome_btn_choose[\s\S]*?welcome_btn_later/)
  for(const src of [help,smart])assert.match(src,/left: this\.fold\.left, right: this\.fold\.right, top: this\.fold\.top, bottom: this\.fold\.bottom/)
})
function cloud() {
  const log=[]
  const ask=[]
  const prefs={isAppLanguageZh:()=>true,getCloudServer:()=>'cloud',getCloudUser:()=>'me',getCloudRemoteDir:()=>'old'}
  const C=controller(sync,['hasDraft','leave','handleCloudBack'],{PreferencesUtil:prefs})
  const p=Object.assign(new C(),{active:true,provider:'webdav',panel:'account',server:'cloud',user:'me',
    remoteDir:'old',appPassword:'',navigate:page=>log.push(page),onRequestClose:()=>log.push('close'),
    getUIContext:()=>({getPromptAction:()=>({showDialog:()=>new Promise(resolve=>ask.push(resolve))})})})
  return {p,log,ask}
}
for(const key of ['server','user','remoteDir','appPassword']){
  test('unsaved '+key+' prompts only once, can keep editing, then explicitly discard',async()=>{
    const {p,log,ask}=cloud()
    p[key]='draft'
    const pending=p.leave(false)
    await p.leave(true)
    assert.equal(ask.length,1)
    ask.shift()({index:0})
    await pending
    assert.deepEqual(log,[])
    assert.equal(p[key],'draft')
    const discard=p.leave(true)
    ask.shift()({index:1})
    await discard
    assert.deepEqual(log,['close'])
  })
}
test('cloud back unwinds the current page once, closes from root, and ignores stale confirmation',async()=>{
  const {p,log,ask}=cloud()
  p.backRequest=8
  p.handleCloudBack()
  p.handleCloudBack()
  p.backRequest++
  p.panel=''
  p.handleCloudBack()
  assert.deepEqual(log,['','close'])
  p.panel='location'
  p.remoteDir='draft'
  const previous=p.leave(false)
  p.active=false
  ask[0]({index:1})
  await previous
  assert.deepEqual(log,['','close'])
})
function imports(){
  const requests=[],receipts=[]
  const SmartImportService={extractDoiFromUrl:v=>v,isPublisherPage:()=>false,
    smartImportByDoi:(doi,ctx,src,exp,scope)=>new Promise((resolve,reject)=>requests.push({scope,resolve,reject}))}
  const D=controller(smart,['startImport','cancelPending','closeImport'],{
    AppStorage:{get:()=>null,setOrCreate(){}},BibtexParser:{looksLikeBibtex:()=>false},SmartImportService,$r:x=>x
  })
  const make=()=>Object.assign(new D(),{website:null,importDoi:'10.1234/test',fileRequest:0,
    controller:{close(){}},onImported:id=>receipts.push(id)})
  return {make,requests,receipts}
}
const next=()=>new Promise(resolve=>setImmediate(resolve))
for(const status of ['duplicate','imported_with_pdf']){
  test('refreshes committed '+status+' before category assignment, even if dismissed',async()=>{
    const {make,requests,receipts}=imports()
    const p=Object.assign(make(),{sourceArticleId:0,localDataVersion:17})
    p.startImport()
    requests[0].resolve({status,articleId:8,article:{}})
    await next()
    assert.equal(p.importState,'preview')
    assert.equal(p.localDataVersion,18)
    p.closeImport()
    assert.equal(p.localDataVersion,18)
    assert.deepEqual(receipts,[])
  })
}
test('cancelling a DOI import stops only that download and discards a stale response',async()=>{
  const {make,requests,receipts}=imports()
  const a=make(),b=make()
  a.startImport();b.startImport()
  const stopped=[]
  requests.forEach(({scope},n)=>scope.stop=()=>stopped.push(n))
  a.closeImport()
  assert.deepEqual(stopped,[0])
  assert.equal(requests[1].scope.cancelled,false)
  requests.forEach(({resolve},n)=>resolve({status:'imported_no_pdf',articleId:n+1,article:{}}))
  await next()
  assert.deepEqual(receipts,[2])
  assert.equal(b.importState,'preview')
  assert.notEqual(a.importState,'preview')
  assert.doesNotMatch(smart,/HttpClient\.cancelAll\(/)
})
test('superseded errors cannot overwrite a later successful import',async()=>{
  const {make,requests}=imports()
  const p=make()
  p.startImport();p.startImport()
  requests[1].resolve({status:'imported_with_pdf',articleId:2,article:{}})
  await next()
  requests[0].reject(Error('stale'))
  await next()
  assert.equal(p.importState,'preview')
  assert.equal(p.importResult.articleId,2)
})
test('after publication starts, closing only detaches and still refreshes the library',async()=>{
  const {make,requests,receipts}=imports()
  const S=controller(service,['checkScope'],{},'SmartImportService')
  const p=make()
  p.startImport()
  const q=requests[0]
  S.checkScope(q.scope,true)
  assert.equal(p.detachedOnly,true)
  p.closeImport()
  assert.equal(q.scope.cancelled,false)
  q.resolve({status:'imported_with_pdf',articleId:7,article:{}})
  await next()
  assert.deepEqual(receipts,[7])
  assert.notEqual(p.importState,'preview')
})
test('cancellation while DOI metadata is in flight skips duplicate mutation',async()=>{
  const scope={cancelled:false,committed:false,onCommit:()=>assert.fail('unexpected publication')}
  let updates=0
  const S=controller(service,['checkScope','smartImportByDoi'],{
    DBHelper:{queryLocalArticleByDoi:async()=>({id:1,filePath:''}),queryPrimaryAttachment:async()=>null,
      updateSmartImportMetadata(){updates++}},
    SmartImportResult:class {},LiteratureItem:class {},hilog:{info(){}},DOMAIN:0,TAG:'test',
    DoiService:{async fetchMetadataByDoiEnhanced(){scope.cancelled=true;return {title:'sample',link:''}}}
  },'SmartImportService')
  S.isCompositeDoi=()=>false;S.normalizeDoi=x=>x
  await assert.rejects(S.smartImportByDoi('10.1234/test',{},0,undefined,scope),/Import cancelled/)
  assert.equal(updates,0)
})
test('expanded inner displays center the divider and compressed imports retain a scrollable list',()=>{
  assert.match(settings,/\.width\(this\.fold\.expanded \? '50%'/)
  assert.match(smart,/Scroll\(\)\s*\{\s*this\.ImportPanel\(\)\s*\}[\s\S]*?this\.panelHeight = area\.height/)
  assert.match(smart,/Math\.max\(280, this\.panelHeight\)/)
})
test('reader preferences retain custom colors when switching themes, fit and layout',()=>{
  const writes=[]
  const prefs={getReaderThemeName:()=>'My theme',getReaderThemeBackground:()=>'paper',
    getReaderThemeForeground:()=>'ink',setReaderTheme:(...args)=>writes.push(args),
    setReaderFitMode:value=>writes.push(value),setReaderViewMode:value=>writes.push(value)}
  const Reader=controller(settings,['applyReaderChoice','readerIndex'],{PreferencesUtil:prefs})
  const r=new Reader()
  for(const [kind,index] of [[0,1],[0,3],[1,1],[2,1],[1,0],[2,0]]){
    r.applyReaderChoice(kind,index)
    assert.equal(r.readerIndex(kind),index)
  }
  assert.deepEqual(writes,[['snow','My theme','paper','ink'],['custom','My theme','paper','ink'],
    'custom','spread','width','continuous'])
})
function transport(){
  const requests=[],files=[],removed=[],writes=[]
  const http={RequestMethod:{GET:'GET'},createHttp(){
    const req={destroyed:0,on(_,fn){this.data=fn},destroy(){this.destroyed++},
      requestInStream(){return new Promise(resolve=>this.complete=resolve)}}
    requests.push(req)
    return req
  }}
  const filesApi={OpenMode:{READ_WRITE:1,CREATE:2,TRUNC:4},openSync(path){files.push(path);return {fd:path}},
    writeSync:fd=>writes.push(fd),closeSync(){},accessSync:path=>files.includes(path),unlinkSync:path=>removed.push(path)}
  const S=controller(service,['downloadPdf'],{
    http,fs:filesApi,Date:{now:()=>100},CookieManager:{getSystemCookiesForUrl:async()=>''},
    StorageService:{getTransientImportDirectory:()=>'/tmp'},PdfValidator:class {validateFile(){return {valid:true}}},
    USER_AGENT:'test',MAX_PDF_DOWNLOAD_BYTES:1000,hilog:{info(){},error(){}},DOMAIN:0,TAG:'test'
  },'SmartImportService')
  S.downloadSequence=0
  const start=scope=>S.downloadPdf('sample.pdf','',{},0,scope)
  return {start,requests,files,removed,writes}
}
test('simultaneous PDF downloads never share a file when one is cancelled',async()=>{
  const {start,requests,files,removed,writes}=transport()
  const a={},b={}
  const pending=[start(a),start(b)]
  await next()
  assert.equal(files.length,2)
  assert.notEqual(files[0],files[1])
  a.cancelled=true
  a.stop()
  for(const req of requests){
    req.data(new ArrayBuffer(32))
    req.complete(200)
  }
  assert.deepEqual(await Promise.all(pending),['',files[1]])
  assert.deepEqual(removed,[files[0]])
  assert.deepEqual(writes,[files[1]])
  assert.deepEqual(requests.map(q=>q.destroyed),[1,1])
  assert.equal(a.stop,undefined)
  assert.equal(b.stop,undefined)
})
test('cancel during download preparation never opens a file or starts a request',async()=>{
  const {start,requests,files}=transport()
  const scope={}
  const pending=start(scope)
  scope.cancelled=true
  scope.stop()
  assert.equal(await pending,'')
  assert.equal(requests[0].destroyed,1)
  assert.equal(requests[0].complete,undefined)
  assert.deepEqual(files,[])
})
