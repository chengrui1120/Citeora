// Node 22.13+. Runs production action handlers without making network requests.
const test = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes: strip } = require('node:module')
const src = name => readFileSync(join(__dirname, '../../entry/src/main/ets/components/'+name+'.ets'),'utf8')
const dialog = src('CloudSyncDialog')
const overlay = src('CloudSyncOverlay')
function part(source, start, end) {
  const i = source.indexOf(start)
  const j = source.indexOf(end, i + start.length)
  assert.ok(i >= 0 && j > i, start)
  return source.slice(i,j)
}
function method(source, name) {
  const i = source.search(new RegExp('  (?:private )?(?:async )?'+name+'\\('))
  assert.ok(i>=0, name)
  return source.slice(i,source.indexOf('\n  }',i)+4)
}
const Progress = Function(strip(part(overlay,'class SyncProgress','@Component')) + '\nreturn SyncProgress')()
const cases = ['aboutToAppear','aboutToDisappear','configFilled','loadTarget','refreshLastSyncLine','accountChanged','navigate',
  'saveConfig','selectProvider','setAutomatic','logout','editPassword','loadCloudUsage','confirmResetCloud',
  'setStatus','runTest','runDownload','formatActivityEntry','syncChanged','openOrSync']
function settings(){
  const state = {
    provider:'webdav', server:'https://alpha.invalid', user:'A', password:'placeholder', dir:'Library',
    connected:false, automatic:true, strategy:'ask', records:[], reset:0, busy:false
  }
  const calls = []
  const prefs = {
    getCloudProvider:()=>state.provider,setCloudProvider:v=>state.provider=v,
    getCloudServer:()=>state.server,setCloudServer:v=>state.server=v,
    getCloudUser:()=>state.user,setCloudUser:v=>state.user=v,
    getCloudAppPassword:()=>state.password,setCloudAppPassword:v=>state.password=v,
    getCloudRemoteDir:()=>state.dir,setCloudRemoteDir:v=>state.dir=v,
    getCloudAutoSyncEnabled:()=>state.automatic,setCloudAutoSyncEnabled:v=>state.automatic=v,
    getCloudConnectedFlag:()=>state.connected,setCloudConnectedFlag:v=>state.connected=v,
    getCloudConflictStrategy:()=>state.strategy,getCloudLastSuccessAt:()=>0,
    getCloudActivityLog:()=>state.records, setCloudPullBlockedUntil(){},setCloudPushBlockedUntil(){},
    setCloudLastSuccess(){},setCloudPushedSha(){},setCloudRemoteEtag(){},
    cloudTargetPrefix:()=>state.provider==='huawei'?'huawei|':[state.server,state.user,state.dir].join('|')
  }
  const service={
    isSyncInProgress:()=>state.busy,cancelDeferredPullRetry:()=>calls.push('cancelRetry'),
    isHuaweiSyncSwitchBlocked:()=>false,syncProviderTransport:async()=>{},ensureRemoteFolder:async()=>{},
    probeCloudLibrary:async()=>({success:true,cloudHasArchive:true,message:''})
  }
  const Dialog=Function('PreferencesUtil','CloudSyncService','AppStorage','$r','I18nUtil','Edge',
    strip('class TestDialog {\n'+cases.map(name=>method(dialog,name)).join('\n')+'\n}')+'\nreturn TestDialog')(
      prefs,service,{get:key=>key==='abilityContext'?{}:0,setOrCreate(key,value){state[key]=value}},x=>({id:x}),
      {format:(ctx,id,a,b)=>a+' + '+b},{Top:0})
  const ui=Object.assign(new Dialog(),{
    provider:'webdav',busyKind:'',usageRequest:0,task:{},tr:name=>name,label:res=>res.id,
    getUIContext:()=>({showAlertDialog:op=>calls.push(op),getHostContext:()=>({})}),
    runResetCloud(){state.reset++},scroller:{scrollEdge(){}}
  })
  ui.aboutToAppear()
  return {ui,state,calls,prefs,service}
}

test('a configured WebDAV account is not a verified connection and the saved password is never placed in the field',async()=>{
  const {ui,state,service}=settings()
  assert.ok(ui.configFilled())
  assert.equal(ui.appPassword,'')
  assert.equal(ui.cloudConnected,false)
  await ui.runTest()
  assert.equal(state.connected,true)
  service.probeCloudLibrary=async()=>({success:false,message:'401'})
  await ui.runTest()
  assert.equal(ui.cloudConnected,false)
  assert.equal(state.connected,false)
})
test('target changes require a replacement, clear old credentials before publishing and preserve them on folder edits',async()=>{
  for(const [key,value] of [['server','https://other.invalid'],['user','B'],['remoteDir','Other']]){
    const {ui,state,prefs}=settings()
    const save=prefs.setCloudServer
    prefs.setCloudServer=value=>{
      if(key!=='remoteDir')assert.equal(state.password,'')
      save(value)
    }
    ui.navigate('account')
    ui[key]=value
    if(key!=='remoteDir') {
      await ui.runTest()
      assert.equal(ui.configFilled(),false)
      assert.equal(state.password,'placeholder')
      assert.notEqual(state[key],value)
      ui.editPassword('replacement')
      assert.equal(state.password,'placeholder')
    }
    await ui.runTest()
    assert.equal(state[key==='remoteDir'?'dir':key],value)
    assert.equal(state.password,key==='remoteDir'?'placeholder':'replacement')
    assert.equal(ui.configFilled(),true)
    assert.equal(ui.appPassword,'')
  }
})
test('cancelling a WebDAV draft leaves the saved destination and password unchanged and re-enables auto scheduling',async()=>{
  const {ui,state}=settings()
  ui.navigate('location')
  assert.equal(state.cloudEditing,true)
  ui.remoteDir='new'
  ui.navigate('')
  assert.equal(state.cloudEditing,false)
  assert.equal(ui.remoteDir,'Library')
  ui.navigate('account')
  ui.editPassword('new')
  ui.server=''
  await ui.runTest()
  assert.equal(state.server,'https://alpha.invalid')
  ui.aboutToDisappear()
  assert.equal(state.password,'placeholder')
  assert.equal(state.cloudEditing,false)
})
test('a late WebDAV probe cannot verify another target or update a closed settings sheet',async()=>{
  for(const closed of [true,false]) {
    const {ui,service,state}=settings()
    service.ensureRemoteFolder=async()=>{ if (closed) ui.aboutToDisappear(); else state.dir='changed' }
    let probed=false
    service.probeCloudLibrary=async()=>{probed=true;return {success:true,cloudHasArchive:true}}
    await ui.runTest()
    assert.equal(probed,false)
    assert.equal(state.connected,false)
    assert.equal(ui.busyKind,'')
  }
})
test('folder errors and probe failures apply identical authentication and throttle policy',async()=>{
  for (const folder of [true,false]) {
    for (const [message,connected,cooldown] of [
      ['Missing folder (Library) HTTP 401',false,false],
      ['认证失败（401）',false,false],
      ['坚果云正在限流此设备（HTTP 409）',true,true],
      ['Missing folder (401) HTTP 503',true,false],
      ['offline',true,false]
    ]) {
      const {ui,prefs,service,state}=settings()
      await ui.runTest()
      let pull=0,push=0
      prefs.setCloudPullBlockedUntil=value=>{pull=value}
      prefs.setCloudPushBlockedUntil=value=>{push=value}
      if (folder) service.ensureRemoteFolder=async()=>{throw new Error(message)}
      else service.probeCloudLibrary=async()=>({success:false,message})
      const before=Date.now()
      await ui.runTest()
      assert.equal(ui.isError,true)
      assert.ok(ui.statusText.endsWith(message))
      assert.equal(ui.cloudConnected,connected)
      assert.equal(state.connected,connected)
      assert.equal(ui.busyKind,'')
      assert.equal(pull,push)
      if (cooldown) assert.ok(pull>=before+600000)
      else assert.equal(pull,0)
    }
  }
})
test('a late folder error cannot disconnect or throttle a new target or write a closed sheet',async()=>{
  for (const closed of [true,false]) for (const code of [401,409]) {
    const {ui,prefs,service,state}=settings()
    await ui.runTest()
    const previous=ui.statusText
    const deadlines=[]
    prefs.setCloudPullBlockedUntil=prefs.setCloudPushBlockedUntil=value=>deadlines.push(value)
    service.ensureRemoteFolder=async()=>{
      if (closed) ui.aboutToDisappear()
      else state.dir='Other'
      throw new Error('HTTP '+code)
    }
    await ui.runTest()
    assert.equal(state.connected,true)
    assert.equal(ui.statusText,previous)
    assert.deepEqual(deadlines,[])
    assert.equal(ui.busyKind,'')
  }
})
test('an available archive does not imply the Huawei system switch is on',async()=>{
  const {ui,state,service}=settings()
  ui.selectProvider('huawei')
  service.isHuaweiSyncSwitchBlocked=()=>true
  await ui.runTest()
  assert.equal(ui.huaweiSwitchOff,true)
  assert.equal(state.connected,false)
  service.isHuaweiSyncSwitchBlocked=()=>false
  await ui.runTest()
  assert.equal(ui.huaweiSwitchOff,false)
  assert.equal(state.connected,true)
})
test('switching providers honors active work and never disconnects the other provider',()=>{
  const {ui,state}=settings()
  state.busy=true
  ui.selectProvider('huawei')
  assert.equal(ui.provider,'webdav')
  state.busy=false
  ui.selectProvider('huawei')
  assert.equal(ui.provider,'huawei')
  ui.logout()
  assert.equal(state.password,'placeholder')
  assert.equal(state.automatic,false)
  ui.selectProvider('webdav')
  ui.logout()
  assert.equal(state.password,'')
})
test('turning off automatic sync cancels deferred pulls and a target-specific load reads settings afresh',()=>{
  const {ui,calls,state}=settings()
  ui.setAutomatic(false)
  assert.equal(state.automatic,false)
  assert.ok(calls.includes('cancelRetry'))
  state.strategy='local'
  state.automatic=true
  state.records=['123|previous']
  ui.loadTarget()
  assert.equal(ui.conflictStrategy,'local')
  assert.equal(ui.autoSync,true)
  assert.equal(ui.history.length,1)
})
test('reset consent belongs to the visible provider and destination only',()=>{
  for(const provider of ['webdav','huawei']){
    const {ui,calls,state}=settings()
    if(provider==='huawei')ui.selectProvider(provider)
    ui.confirmResetCloud()
    const confirm=calls.at(-1)
    assert.equal(confirm.message.id,'app.string.cloud_ui_'+(provider==='huawei'?'hw_hint':'dav_hint'))
    confirm.primaryButton.action()
    assert.equal(state.reset,0)
    confirm.secondaryButton.action()
    assert.equal(state.reset,1)
    if(provider==='huawei')state.provider='webdav'
    else state.dir='Changed'
    confirm.secondaryButton.action()
    assert.equal(state.reset,1)
  }
})
test('restore confirmation expires on navigation and a new sync, and partially restored data refreshes on failure',async()=>{
  const {ui,service}=settings()
  ui.panel='advanced'
  const probe=ui.runDownload()
  ui.navigate('')
  await probe
  assert.equal(ui.pendingAction,'')
  ui.panel='advanced'
  await ui.runDownload()
  assert.equal(ui.pendingAction,'download')
  ui.task={started:12,ended:0}
  ui.syncChanged()
  assert.equal(ui.pendingAction,'')
  ui.task.ended=15
  await ui.runDownload()
  let refreshes=0
  ui.onRestored=()=>refreshes++
  service.downloadAndRestore=async()=>({changed:true,success:false,message:'interrupted'})
  await ui.runDownload()
  assert.equal(refreshes,1)
  assert.equal(ui.busyKind,'')
  assert.equal(ui.isError,true)
})
test('stale diagnostics cannot fill a new destination and WebDAV excludes Huawei delivery counts',async()=>{
  const {ui,state,service}=settings()
  const status={deliveredFiles:200,deliveredBytes:10,archiveReady:true,localItems:10,itemsWithoutPdf:2}
  ui.panel='advanced'
  service.getRestoreStatus=async()=>status
  const old=ui.loadCloudUsage()
  state.dir='New'
  await old
  assert.deepEqual(ui.restoreLines,[])
  await ui.loadCloudUsage()
  assert.equal(ui.restoreLines.length,2)
  assert.match(ui.restoreLines[1],/8 \/ 10/)
})
test('activity supports old text and scoped count summaries without leaking unrelated fields',()=>{
  const {ui}=settings()
  assert.match(ui.formatActivityEntry('1700000000000|Synced'),/Synced/)
  const msg=ui.formatActivityEntry('1700000000000|'+JSON.stringify({kind:'auto',imported:3,merged:1,pdfs:2,elapsed:5000,success:true,hidden:'omitted'}))
  assert.match(msg,/3 \+ 1/)
  assert.match(msg,/5.0 s/)
  assert.doesNotMatch(msg,/omitted/)
})
test('percentages require a measured denominator, failed and deferred tasks never show 100%',()=>{
  assert.equal(Progress.percent({done:164,total:200}),82)
  for(const total of [0,-1,NaN,Infinity])assert.equal(Progress.percent({done:3,total}),-1)
  for(const success of [false,true])assert.equal(Progress.percent({ended:123,success,deferred:true}),-1)
  assert.equal(Progress.percent({ended:123,success:true}),100)
  assert.equal(Progress.percent({ended:123,success:false}),-1)
  assert.deepEqual(Progress.observe(['prepare','pull','merge'],'pull'),['prepare','merge','pull'])
})
test('manual dialogs open once and remain collapsed across phase updates, auto sync starts in a tray',()=>{
  const Overlay=Function('SyncProgress',strip('class Overlay {\n'+
    ['taskChanged','openedChanged','collapse','stopTimer','hiddenTray'].map(k=>method(overlay,k)).join('\n')+
    '\n}')+'\nreturn Overlay')(Progress)
  let count=0
  const ui=Object.assign(new Overlay(),{task:{started:123,kind:'manual',step:'pull'},timer:-1,
    settingsOpen:false,transferVisible:false,transferOpen:false,onMinimize:()=>count++})
  ui.taskChanged()
  assert.equal(ui.opened,true)
  ui.collapse()
  ui.openedChanged()
  ui.task.step='merge'
  ui.taskChanged()
  assert.equal(ui.opened,false)
  assert.equal(ui.tray,true)
  assert.equal(count,1)
  assert.equal(ui.hiddenTray(),false)
  ui.settingsOpen=true
  assert.equal(ui.hiddenTray(),true)
  ui.settingsOpen=false
  ui.windowHeight=230
  ui.transferVisible=true
  assert.equal(ui.hiddenTray(),true)
  ui.transferVisible=false
  ui.opened=true
  ui.task={started:222,kind:'auto',step:'prepare'}
  ui.taskChanged()
  assert.equal(ui.opened,false)
  assert.deepEqual(ui.steps,['prepare'])
  ui.steps=[]
  ui.task={started:333,kind:'auto',step:'verify',ended:340}
  ui.opened=true
  ui.openedChanged()
  assert.equal(ui.opened,true)
  assert.deepEqual(ui.steps,['verify'])
  ui.collapse()
  ui.openedChanged()
  assert.equal(ui.hiddenTray(),true)
  assert.equal(count,1)
})
