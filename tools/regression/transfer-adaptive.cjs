'use strict'
// node --test tools/regression/transfer-adaptive.cjs
const {test}=require('node:test')
const assert=require('node:assert/strict')
const {readFileSync}=require('node:fs')
const {join}=require('node:path')
const {stripTypeScriptTypes}=require('node:module')
const source=name=>readFileSync(join(__dirname,'../../entry/src/main/ets/services',name+'.ets'),'utf8')
  .replace(/^import \{[^}]*\} from [^\n]+/gm,'').replace(/^export /gm,'')
function load(body,env,result){
  return Function(...Object.keys(env),stripTypeScriptTypes(body)+'\nreturn '+result)(...Object.values(env))
}
function fixture(){
  const state=new Map()
  const AppStorage={get:k=>state.get(k),setOrCreate:(k,v)=>state.set(k,v)}
  const cloud=source('CloudSyncService')
  const lock=cloud.slice(cloud.indexOf('  static isSyncInProgress()'),cloud.indexOf('  private static busyMessage('))
  const CloudSyncService=load('class CloudSyncService {static syncInProgress = false; static busyMessage(){return "sync busy"}\n'+lock+'}',{},'CloudSyncService')
  const task=load(source('LibraryTransferTask'),{AppStorage,CloudSyncService,
    LibraryTransferService:{clearImportProgress(){}},I18nUtil:{getString:()=> 'Location '},$r:()=>({id:1})},'LibraryTransferTask')
  return {task,state,AppStorage,sync:CloudSyncService,snapshot:()=>state.get('transferSnapshot')}
}
const success={success:true,message:'ok',imported:3,merged:1,attachments:2,missingAttachments:0,failed:0,archivePath:''}

test('in-progress settings task survives minimization and rejects conflicting launches',async()=>{
  const {task,state,sync,snapshot}=fixture()
  let resume,dispatch
  const pending=task.run('zotero','file:///documents/a%20b.rdf',{},async progress=>{
    dispatch=progress
    progress(1)
    progress(2,3,2,4,'Article title')
    return new Promise(resolve=>resume=resolve)
  })
  const before=snapshot()
  assert.equal(before.file,'a b.rdf')
  assert.equal(before.current,'Article title')
  assert.equal(task.percent(before),75)
  assert.equal(sync.isSyncInProgress(),true)
  assert.equal(state.get('transferTaskOpen'),true)
  state.set('transferTaskOpen',false)
  let conflicts=0
  await task.run('export','new',{},async()=>{conflicts++;return success})
  await assert.rejects(sync.withLibraryTransfer({},async()=>{conflicts++;return success}),/sync busy/)
  assert.equal(conflicts,0)
  dispatch(3,4,2,4)
  assert.equal(task.percent(snapshot()),-1)
  assert.equal(before.step,2)
  resume({...success,failed:1,missingAttachments:1,pdfAttachmentReferences:3})
  await pending
  assert.equal(state.get('transferTaskOpen'),false)
  assert.equal(state.get('transferTaskVisible'),true)
  assert.equal(state.get('transferBusy'),false)
  assert.equal(state.get('transferMissingPdf'),1)
  assert.equal(state.get('transferPdfRefs'),3)
  assert.equal(sync.isSyncInProgress(),false)
  assert.equal(task.percent(snapshot()),100)
  assert.equal(snapshot().failed,1)
  assert.equal(snapshot().merged,1)
  assert.equal(snapshot().current,'')
  assert.equal(snapshot().items,3)
  assert.equal(state.get('localDataVersion'),1)
  task.show()
  assert.equal(state.get('transferTaskOpen'),true)
  dispatch(4,8)
  assert.equal(snapshot().step,3)
})
test('picker cancellation, active migration and active cloud transfer do not start archive work',async()=>{
  const {task,state,sync,snapshot}=fixture()
  let count=0
  const attempt=uri=>task.run('export',uri,{},async()=>{count++;return success})
  await attempt('')
  state.set('storageMigrating',true)
  await attempt('a')
  assert.equal(snapshot(),undefined)
  state.set('storageMigrating',false)
  sync.syncInProgress=true
  await attempt('b')
  assert.equal(count,0)
  assert.equal(sync.isSyncInProgress(),true)
  assert.equal(state.get('transferBusy'),false)
  assert.equal(task.percent(snapshot()),-1)
  assert.equal(snapshot().result,'sync busy')
})
test('failed restore releases locks, invalidates lists and cannot display a prior success',async()=>{
  const {task,state,sync,snapshot}=fixture()
  await task.run('citeora','x',{},async report=>{report(2,112,40);assert.equal(task.percent(snapshot()),-1);return success})
  await task.run('endnote','bad%.xml',{},async report=>{report(2,1,0,1);throw Error('rolled back')})
  assert.equal(sync.isSyncInProgress(),false)
  assert.equal(state.get('transferBusy'),false)
  assert.equal(snapshot().file,'bad%.xml')
  assert.equal(snapshot().success,false)
  assert.equal(snapshot().result,'rolled back')
  assert.equal(task.percent(snapshot()),-1)
  for(const key of ['localDataVersion','feedDataVersion','websiteDataVersion'])assert.equal(state.get(key),2)
})
test('unknown length, empty library and late clock ticks do not imply estimated progress',()=>{
  const {task}=fixture()
  assert.equal(task.elapsed(-1000),'00:00')
  assert.equal(task.elapsed(7265000),'121:05')
  for(const total of [-1,0])assert.equal(task.percent({step:2,total,items:5}),-1)
  assert.equal(task.percent({step:2,total:1,items:1,kind:'export'}),-1)
  assert.equal(task.percent({step:2,total:8,items:2,kind:'zotero'}),25)
})
test('minimize, resize, restore and acknowledge a failed job without re-running it',async()=>{
  const {task,state,snapshot}=fixture()
  const overlay=source('../components/TransferTaskOverlay')
  const stepStart=overlay.indexOf('  private stepDone(')
  const body=overlay.slice(overlay.indexOf('  aboutToAppear()'),overlay.indexOf('  @Builder'))+
    overlay.slice(stepStart,overlay.indexOf('  @Builder',stepStart))
  const timers=new Set()
  const Overlay=load('class Overlay { '+body+' }',{
    setInterval:cb=>{timers.add(cb);return cb},clearInterval:id=>timers.delete(id),
    $r:name=>name
  },'Overlay')
  const panel=new Overlay()
  panel.onMinimize=()=>state.set('settingsOpen',false)
  state.set('settingsOpen',true)
  let finish
  const pending=task.run('export','dest',{},async progress=>{
    progress(1,2,4)
    return new Promise(resolve=>finish=resolve)
  })
  Object.assign(panel,{ui:{control:44,toolbar:54},windowWidth:360,opened:true,visible:true,busy:true,task:snapshot()})
  panel.aboutToAppear()
  assert.equal(timers.size,1)
  const phoneHeight=panel.preferredHeight()
  panel.collapse()
  panel.trackClock()
  assert.equal(timers.size,0)
  assert.equal(panel.opened,false)
  assert.equal(panel.visible,true)
  assert.equal(state.get('settingsOpen'),false)
  panel.windowWidth=1200
  panel.ui={control:36,toolbar:48}
  assert.ok(panel.preferredHeight()<phoneHeight)
  finish({...success,success:false,message:'disk full'})
  await pending
  panel.task=snapshot()
  panel.busy=false
  assert.equal(panel.titleText(),'app.string.transfer_ui_fail')
  assert.equal(panel.stepStatus(1),'app.string.transfer_ui_failure')
  assert.equal(panel.stepStatus(2),'app.string.transfer_ui_skipped')
  panel.opened=true
  panel.trackClock()
  assert.equal(timers.size,0)
  panel.collapse()
  assert.equal(panel.visible,false)
  panel.aboutToDisappear()
})
test('a transient renderer fault cannot undo a working archive operation',async()=>{
  const {task,AppStorage,snapshot}=fixture()
  const write=AppStorage.setOrCreate
  await task.run('endnote','a.xml',{},async report=>{
    AppStorage.setOrCreate=()=>{throw Error('view unavailable')}
    try { report(1) } finally { AppStorage.setOrCreate=write }
    report(2,1,0,1)
    report(3)
    return success
  })
  assert.equal(snapshot().success,true)
  assert.equal(snapshot().step,3)
})
for(const verify of [true,false]){
  test('export phases track actual compression, writing and verification, match = '+verify,async()=>{
    const {task,snapshot}=fixture()
    const order=[]
    const service=load(source('LibraryTransferService'),{
      zlib:{CompressLevel:{},compressFile:async()=>order.push(snapshot().step)},
      StorageService:{filesMatchBySha256:async()=>{order.push(snapshot().step);return verify}},
      ServiceMsg:{format:s=>s},hilog:{error(){}}
    },'LibraryTransferService')
    service.ensureDirectory=service.removeCreatedTree=async()=>{}
    service.exportLibrary=async(...args)=>{
      args.at(-1)(1,93,42,93)
      order.push(snapshot().step)
      return {...success,attachments:42,archivePath:'stage'}
    }
    service.copyFileContents=async()=>{order.push(snapshot().step);assert.equal(task.percent(snapshot()),-1)}
    await task.run('export','dest.citeora',{},p=>service.exportLibraryFile('dest.citeora',{cacheDir:'cache'},0,true,p))
    assert.deepEqual(order,[1,2,3,4])
    assert.equal(task.percent(snapshot()),verify?100:-1)
    assert.equal(snapshot().success,verify)
    assert.equal(snapshot().items,93)
    assert.equal(snapshot().files,42)
    assert.equal(snapshot().result.includes('Location dest.citeora'),verify)
  })
}
for(const mode of ['known','unknown','partial']){
  test('copy tracks written bytes, hides unavailable totals and rejects short writes: '+mode,async()=>{
    const {task,snapshot}=fixture()
    const reads=[1048576,1048576,0],closed=[],events=[]
    const fs={
      OpenMode:{READ_ONLY:0,READ_WRITE:1,CREATE:2,TRUNC:4},
      open:async path=>({fd:path==='input'?1:2}),
      stat:async fd=>{
        assert.equal(fd,1)
        if(mode==='unknown')throw Error('stream has no size')
        return {size:2097152}
      },
      read:async()=>reads.shift(),
      write:async(fd,buffer)=>mode==='partial'?20:buffer.byteLength,
      close:async fd=>closed.push(fd)
    }
    const service=load(source('LibraryTransferService'),{fs,ServiceMsg:{format:x=>x}},'LibraryTransferService')
    service.yieldToUi=async()=>{events.push([snapshot().bytes,task.percent(snapshot())])}
    await task.run('export','file:///dest',{},async p=>{
      await service.copyFileContents('input','file:///dest',p,3)
      p(4)
      assert.equal(snapshot().bytes,0)
      return success
    })
    assert.deepEqual(closed,[1,2])
    if(mode==='partial'){
      assert.equal(snapshot().success,false)
      assert.match(snapshot().result,/lt_write_file_failed/)
      assert.deepEqual(events,[])
    } else {
      assert.equal(snapshot().success,true)
      assert.deepEqual(events[0],[1048576,mode==='known'?50:-1])
      assert.equal(events[1][1],-1)
      assert.equal(task.capacity(1048576),'1.0 MiB')
      assert.equal(task.percent(snapshot()),100)
    }
  })
}
