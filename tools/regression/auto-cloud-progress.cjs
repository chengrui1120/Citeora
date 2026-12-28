'use strict'
// Exercise the production progress model and the overlay's non-rendering methods.
// No device, cloud endpoint, stored account or application database is involved.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes: strip } = require('node:module')
const source = name => readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
const overlay = source('components/CloudSyncOverlay')
const service = source('services/CloudSyncService')
const start = service.indexOf('class CloudTaskSnapshot')
const Snapshot = Function(strip(service.slice(start, service.indexOf('\n}',start)+2)) + '\nreturn CloudTaskSnapshot')()
const Progress = Function(strip(overlay.slice(overlay.indexOf('class SyncProgress'),overlay.indexOf('@Component'))) +
  '\nreturn SyncProgress')()
const methods = ['taskChanged','openedChanged','stopTimer','collapse','titleText','color','progressSummary',
  'showResult','showReview','stepStatus','stepResult','textFor','retryLabel','confirmed','splitReview','pinProgress',
  'phaseTime']
const panelCode = methods.map(name=>{
  const at = overlay.indexOf('private '+name+'(')
  assert.ok(at>=0,name)
  return overlay.slice(at,overlay.indexOf('\n  }',at)+4)
})
function view(fields={},zh=true) {
  const task = Object.assign(new Snapshot(), {kind:'auto',provider:'huawei',started:1,autoSteps:['prepare']},fields)
  const Panel = Function('SyncProgress','PreferencesUtil','$r','CloudSyncFeedback',
    strip('class Panel {\n'+panelCode.join('\n')+'\n}')+'\nreturn Panel')(
    Progress,{isAppLanguageZh:()=>zh},id=>id,{title:()=> 'connection issue'})
  return Object.assign(new Panel(),{task,timer:-1,opened:true,details:false,steps:[],stepTimes:[],
    success:'green',error:'red',warning:'amber',accent:'blue',fold:{expanded:false}})
}

// Use the actual service publisher, including its JSON snapshot boundary.
const serviceJS = strip(service.replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm, '').replace(/^export /gm, ''))
function publisher(deleted=2) {
  const storage = new Map([['cloudTaskSnapshot', null]])
  const prefs = { getCloudProvider:()=> 'huawei', cloudTargetPrefix:()=> 'huawei|test',
    appendCloudActivityLog:()=>{}, addCloudPdfPulledTotal:()=>{} }
  const sync = Function('AppStorage','PreferencesUtil',serviceJS+'\nreturn CloudSyncService')(
    {has:key=>storage.has(key), get:key=>storage.get(key), setOrCreate:(key,value)=>storage.set(key,value)}, prefs)
  sync.beginTask('auto',[],{deleted})
  return {sync, latest:()=>storage.get('cloudTaskSnapshot')}
}

test('no change stays a short check and creates no transfer or deletion receipt',()=>{
  const {sync, latest}=publisher(0)
  sync.phase('pull')
  sync.phase('verify')
  sync.finishTask({success:true,deferred:false,message:'Up to date'})
  const panel=view(latest())
  panel.taskChanged()
  assert.deepEqual(Progress.plan(panel.task),['prepare','pull','verify'])
  assert.equal(Progress.changes(panel.task,true),'')
  assert.equal(Progress.measured(panel.task),0)
  assert.equal(Progress.percent(panel.task),100)
  assert.equal(panel.showResult(),true)
  assert.equal(panel.stepStatus('pull'),'done')
})

test('background download requests remain pending until files are received',()=>{
  const {sync, latest}=publisher(0)
  sync.phase('pdfDownload',0,1)
  sync.activeTask.downloadRequests=1
  sync.phase('pdfDownload',1,1)
  sync.phase('verify')
  sync.finishTask({success:true,deferred:true,message:'Pending'})
  const panel=view(latest())
  panel.taskChanged()
  assert.equal(Progress.percent(panel.task),-1)
  assert.equal(Progress.changes(panel.task,true),'')
  assert.equal(panel.stepStatus('pdfDownload'),'waiting')
  assert.match(panel.stepResult('pdfDownload'),/待接收/)
  assert.doesNotMatch(panel.titleText(),/确认|已下载|已接收/)
})

test('running and reopening an incremental report uses the phases published, including repeated pulls',()=>{
  const {sync,latest}=publisher()
  const first=latest()
  sync.phase('pull')
  sync.phase('merge')
  sync.phase('pull')
  sync.phase('pdfDownload',0,1,'paper')
  sync.notifyPulledPdfs(2)
  sync.phase('pdfDownload',1,1)
  sync.finishTask({success:true,deferred:false,message:''})
  const panel=view(latest())
  panel.taskChanged()
  assert.deepEqual(first.autoSteps,['prepare'])
  assert.deepEqual(Progress.plan(panel.task),['prepare','pull','merge','pdfDownload'])
  assert.equal(panel.stepStatus('merge'),'done')
  assert.equal(panel.phaseTime('pdfDownload'),'')
  assert.equal(Progress.percent(panel.task),100)
  assert.match(Progress.changes(panel.task,true),/接收 2 份 PDF.*本机删除记录 2 条/)
  assert.doesNotMatch(Progress.changes(panel.task,true),/上传|提交/)
})

test('a confirmation wait with no new write does not claim that the library was submitted',()=>{
  const {sync,latest}=publisher()
  sync.phase('pull')
  sync.publication({cloudItemCount:322},'waiting')
  sync.phase('verify')
  sync.finishTask({success:false,deferred:true,message:''})
  const panel=view(latest())
  panel.taskChanged()
  assert.match(panel.titleText(),/等待云端确认/)
  assert.doesNotMatch(panel.titleText(),/已提交|已上传|已确认/)
  assert.equal(Progress.measured(panel.task),0)
  assert.equal(Progress.percent(panel.task),-1)
  assert.equal(panel.stepStatus('verify'),'waiting')
  panel.task.publication='unconfirmed'
  panel.task.canCheck=true
  panel.task.deferred=false
  assert.equal(panel.stepStatus('verify'),'error')
})

for(const provider of ['huawei','webdav']) {
  test(provider+' only shows observed incremental phases, without a guessed total',()=>{
    const panel=view({provider})
    panel.taskChanged()
    assert.equal(panel.opened,false)
    assert.deepEqual(Progress.plan(panel.task),['prepare'])
    panel.task.step='pull'
    panel.task.autoSteps.push('pull')
    panel.taskChanged()
    assert.deepEqual(Progress.plan(panel.task),['prepare','pull'])
    assert.doesNotMatch(panel.titleText(),/\d+\s*\/\s*\d+|上传/)
    panel.opened=true
    panel.openedChanged()
    panel.task.step='verify'
    panel.task.autoSteps.push('verify')
    panel.taskChanged()
    assert.equal(panel.opened,true)
    assert.deepEqual(Progress.plan(panel.task),['prepare','pull','verify'])
    assert.equal(panel.stepStatus('pull'),'done')
    assert.equal(panel.stepStatus('verify'),'current')
  })
}

for(const zh of [true,false]) {
  test('checking one changed attachment does not claim a transfer, zh='+zh,()=>{
    const panel=view({autoSteps:['prepare','pdfUpload'],step:'pdfUpload',substep:'inspect',done:0,total:1},zh)
    panel.taskChanged()
    assert.doesNotMatch(panel.titleText(),/上传|upload|提交|submit|\d+\s*\/\s*\d+/i)
    assert.doesNotMatch(Progress.activity(panel.task,zh),/上传|upload|提交|submit/i)
    assert.match(panel.progressSummary(),/1/)
    assert.equal(Progress.percent(panel.task),0)
    for(const substep of ['pack','submit']) {
      panel.task.substep=substep
      assert.match(panel.progressSummary(),substep==='pack'?/打包|pack/i:/提交|submit/i)
      assert.doesNotMatch(panel.progressSummary(),/已上传|已提交|submitted|uploaded/i)
    }
  })

  test('a reopened report lists real counts and differentiates local actions from cloud receipts, zh='+zh,()=>{
    const panel=view({step:'verify',autoSteps:['prepare','pdfUpload','zipVerify','verify'],
      ended:4,success:false,publication:'waiting',canCheck:true,items:322,marks:567,autoDeletes:2,
      autoUploads:1,autoDownloads:3,queuedZips:1,uploadedZips:0},zh)
    panel.taskChanged()
    assert.equal(panel.showResult(),true)
    assert.equal(panel.stepStatus('prepare'),'done')
    assert.equal(panel.stepStatus('pdfUpload'),'waiting')
    assert.equal(panel.stepStatus('verify'),'waiting')
    assert.match(panel.retryLabel(),/检查确认|Check again/)
    assert.equal(Progress.percent(panel.task),-1)
    assert.equal(Progress.measured(panel.task),0)
    const report=Progress.changes(panel.task,zh)
    assert.match(report,/提交.*1|Submitted 1/)
    assert.match(report,/接收.*3|Received 3/)
    assert.match(report,/本机.*删除.*2|2 local deletion/)
    assert.doesNotMatch(report,/322|567|已上云|已上传|已确认|uploaded|verified/i)
    panel.details=true
    assert.equal(panel.showResult(),false)
    assert.equal(panel.stepResult('pdfUpload'),zh?'待确认':'Awaiting confirmation')
    panel.opened=false
    assert.equal(panel.progressSummary(),report)
  })
}

test('download-only pass can show its receipt and details without inventing a publication',()=>{
  const panel=view({autoSteps:['prepare','pdfDownload'],step:'pdfDownload',ended:5,success:true,autoDownloads:1})
  panel.taskChanged()
  assert.equal(panel.showResult(),true)
  assert.equal(panel.stepStatus('pdfDownload'),'done')
  assert.equal(Progress.percent(panel.task),100)
  assert.match(Progress.changes(panel.task,true),/接收.*1/)
  assert.doesNotMatch(Progress.changes(panel.task,true),/删除|提交|上传/)
  panel.details=true
  assert.equal(panel.showResult(),false)
})

for(const fields of [{publication:'waiting'},{publication:'unconfirmed'},{downloadRequests:1},{canCheck:true},
  {deferred:true},{partialQueues:['pdfDownload']},{files:[{atStep:'pdfUpload'}]},
  {fileSyncFailure:{step:'pull'}},{conflicts:[{identity:'one'}]},{queuedZips:1,uploadedZips:0},
  {pdfChecked:2,pdfConfirmed:1}]) {
  test('unresolved auto work never gets a green 100% receipt: '+Object.keys(fields)[0],()=>{
    const panel=view({autoSteps:['prepare','pdfDownload','verify'],step:'verify',ended:5,success:true,...fields})
    panel.taskChanged()
    assert.equal(Progress.percent(panel.task),-1)
    assert.notEqual(panel.color(),panel.success)
    assert.notEqual(panel.titleText(),'app.string.cloud_ui_complete')
    if(fields.downloadRequests)assert.doesNotMatch(panel.titleText(),/已确认/)
    if(fields.conflicts)assert.equal(panel.showReview(),true)
  })
}

test('auto report with a checked receipt does not re-count the full catalog as changed',()=>{
  const panel=view({step:'verify',autoSteps:['prepare','pull','verify'],ended:9,success:true,
    items:322,collections:30,tags:15,marks:81,publication:'confirmed',pdfChecked:2,pdfConfirmed:2})
  assert.equal(Progress.measured(panel.task),2)
  assert.equal(Progress.confirmed(panel.task),2)
  assert.equal(Progress.changes(panel.task,true),'')
  assert.equal(Progress.percent(panel.task),100)
})

test('manual, legacy automatic, restore, confirmation and file retry retain their plans and receipts',()=>{
  const manual=['prepare','pull','merge','pdfSweep','export','push','pdfUpload','zipVerify','pdfDownload','verify']
  for(const [kind,steps] of [['manual',manual],['auto',manual],['restore',manual.slice(0,3)],
      ['attachment',['prepare','pdfDownload']],['confirmation',['prepare','verify']]]) {
    const panel=view({kind,autoSteps:kind==='auto'?[]:['prepare'],items:5,pdfChecked:1,retryDownloads:true})
    assert.deepEqual(Progress.plan(panel.task),steps)
    assert.equal(Progress.measured(panel.task),6)
    assert.match(panel.titleText(),/第 1\/\d+ 步/)
  }
  const historical=view().task
  delete historical.autoSteps
  assert.deepEqual(Progress.plan(historical),manual)
})

for(const [width,height,expanded,split] of [[310,530,false,false],[375,770,false,false],
  [720,1040,false,true],[640,760,true,true],[1400,850,false,true],[700,240,true,true]]) {
  test('automatic result respects existing available-space controls at '+width+'x'+height,()=>{
    const panel=Object.assign(view({step:'pull',autoSteps:['prepare','pull']}),
      {windowWidth:width,windowHeight:height,fold:{expanded}})
    assert.equal(panel.pinProgress(),width>=320 && height>=600)
    panel.task.ended=5
    panel.task.success=true
    assert.equal(panel.pinProgress(),false)
    assert.equal(panel.showResult(),true)
    assert.equal(panel.splitReview(),split)
  })
}

// Exercise the actual history writer, five-entry preference store and reader.
const dialog = source('components/CloudSyncDialog')
const formatterAt = dialog.indexOf('private formatActivityEntry(')
assert.ok(formatterAt>=0)
const formatter = dialog.slice(formatterAt,dialog.indexOf('\n  }',formatterAt)+4)
const preferencesJS = strip(source('utils/PreferencesUtil')
  .replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,'').replace(/^export /gm,''))
const Feedback = Function(strip(source('model/CloudSyncFailure').replace(/^export /gm,''))+
  '\nreturn CloudSyncFeedback')()
function historyBook(zh) {
  const kv=new Map()
  const prefs=Function(preferencesJS+'\nreturn PreferencesUtil')()
  prefs.prefs={getSync:(k,d)=>kv.get(k)??d,putSync:(k,v)=>kv.set(k,v),flush:async()=>{}}
  prefs.getCloudProvider=()=> 'huawei'
  prefs.isAppLanguageZh=()=>zh
  const sync=Function('AppStorage','PreferencesUtil','CloudSyncFeedback',serviceJS+'\nreturn CloudSyncService')(
    {has:()=>false,get:()=>0,setOrCreate:()=>{}},prefs,Feedback)
  const strings=JSON.parse(readFileSync(join(__dirname,'../../entry/src/main/resources',
    zh?'zh_CN':'en_US','element/string.json'),'utf8')).string
  const lookup=id=>strings.find(s=>s.name===id.replace('app.string.','')).value
  const Panel=Function('PreferencesUtil','CloudTaskSnapshot','SyncProgress','CloudSyncFeedback','I18nUtil','$r',
    strip('class Panel {\n'+formatter+'\n}')+'\nreturn Panel')(
    prefs,Snapshot,Progress,Feedback,{format:(_ctx,id,...values)=>lookup(id).replace(/%s/g,()=>values.shift())},id=>({id}))
  const panel=Object.assign(new Panel(),{label:r=>lookup(r.id),getUIContext:()=>({getHostContext:()=>null})})
  const format=line=>panel.formatActivityEntry(line)
  const entry=fields=>format('1700000000000|'+JSON.stringify({kind:'auto',success:true,elapsed:1000,...fields}))
  return {prefs,sync,format,entry}
}

for(const zh of [true,false]){
  test('latest five real automatic reports keep actual actions without recounting the catalog, zh='+zh,()=>{
    const {prefs,sync,format}=historyBook(zh)
    for(let n=1;n<=7;n++){
      sync.beginTask('auto',[],{deleted:2})
      sync.phase('pdfUpload',1,1,'private title','submit')
      sync.activeTask.autoUploads=1
      sync.activeTask.imported=n
      sync.activeTask.merged=322
      sync.notifyPulledPdfs(3)
      sync.verifiedFiles(4)
      sync.publication({cloudItemCount:322},'confirmed')
      sync.phase('verify')
      sync.finishTask({success:true,deferred:false,message:'private details'})
    }
    const entries=prefs.getCloudActivityLog()
    assert.equal(entries.length,5)
    entries.forEach((line,index)=>{
      assert.doesNotMatch(line,/private/)
      const text=format(line)
      assert.match(text,zh?new RegExp('新增.*?'+(7-index)+' 篇'):new RegExp('Added '+(7-index)+' references'))
      assert.match(text,zh?/已提交 1 个附件包/:/Submitted 1 package/)
      assert.match(text,zh?/已接收 3 份 PDF/:/Received 3 PDFs/)
      assert.match(text,zh?/本机删除记录 2 条/:/2 local deletions/)
      assert.match(text,zh?/核验.*?4 份 PDF/:/Verified 4 PDFs/)
      assert.match(text,zh?/文库已确认/:/Library confirmed/)
      assert.doesNotMatch(text,/322|已上传|已上云|uploaded|autoUploads/i)
    })
  })

  test('unconfirmed reports distinguish submitted packages, background requests and received files, zh='+zh,()=>{
    const {entry}=historyBook(zh)
    const text=entry({success:false,deferred:true,retryAttempt:2,publication:'waiting',
      autoUploads:1,autoDownloads:0,autoDeletes:0,pdfConfirmed:0,downloadRequests:4,merged:322})
    assert.match(text,zh?/已提交 1 个附件包/:/Submitted 1 package/)
    assert.match(text,zh?/待确认|等待.*确认/:/awaiting confirmation/i)
    assert.match(text,zh?/第 2 次自动重试/:/Automatic retry 2/)
    assert.match(text,zh?/后台下载请求 4/:/Background requests 4/)
    assert.doesNotMatch(text,/已确认|已上传|已下载|已接收|已核验|322|uploaded|confirmed|received|verified/i)
    const failure=entry({success:false,publication:'unconfirmed',autoUploads:0,autoDownloads:0,autoDeletes:0,
      fileSyncFailure:{step:'pdfUpload',state:5,error:7},zipIssues:{content:1}})
    assert.match(failure,zh?/文库未获确认/:/Library not confirmed/)
    assert.match(failure,zh?/设备温度过高/:/Device temperature too high/)
    assert.match(failure,zh?/内容与核验前不同/:/Cloud package contents changed/)
    assert.doesNotMatch(failure,/上传|提交|upload|submit/i)
  })

  test('quiet or download-only reports omit zeroes, while old records keep their original counts, zh='+zh,()=>{
    const {entry,format}=historyBook(zh)
    const empty={autoUploads:0,autoDownloads:0,autoDeletes:0,pdfConfirmed:0,publication:''}
    const quiet=entry(empty)
    assert.doesNotMatch(quiet,/新增|合并|上传|接收|删除|PDF|added|merged|upload|deletion/i)
    assert.match(quiet,/1\.0 s/)
    const download=entry({...empty,autoDownloads:1})
    assert.match(download,zh?/已接收 1 份 PDF/:/Received 1 PDF\b/)
    assert.doesNotMatch(download,/上传|提交|核验|已确认|删除|upload|submit|verified|confirmed|deletion/i)
    for(const kind of ['auto','manual','restore','attachment']){
      assert.match(entry({kind,imported:13,merged:42,pdfs:37}),/13.*42.*37/)
    }
    assert.doesNotMatch(entry({kind:'confirmation',imported:13,merged:42,pdfs:37}),/13.*42.*37/)
    assert.match(format('1700000000000|Legacy report'),/Legacy report/)
  })
}
