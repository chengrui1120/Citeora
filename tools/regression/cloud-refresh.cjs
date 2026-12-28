'use strict'
// Run the production sync pipeline with in-memory provider and UI boundaries.
const {test}=require('node:test')
const assert=require('node:assert/strict')
const {readFileSync}=require('node:fs')
const {join}=require('node:path')
const {stripTypeScriptTypes}=require('node:module')
const {DatabaseSync}=require('node:sqlite')
const read=name=>readFileSync(join(__dirname,'../../entry/src/main/ets',name+'.ets'),'utf8')
const source=stripTypeScriptTypes(read('services/CloudSyncService')
  .replace(/^import [\s\S]*? from '[^'\r\n]+'\s*$/gm,'').replace(/^export /gm,''))
const noop=()=>{}
const context={cacheDir:'/cache',filesDir:'/local',cloudFileDir:'/huawei'}
function fixture() {
  const values=new Map([['cloudTaskSnapshot',{}]]), snapshots=[],events=[],logs=[]
  const ui={has:k=>values.has(k),get:k=>values.get(k),setOrCreate(k,v){
    values.set(k,v)
    if(k==='cloudTaskSnapshot')snapshots.push(v)
    if(k==='localDataVersion')events.push('library')
  }}
  const local={success:true,imported:0,merged:0,attachments:0,message:'merge',contentSha:'remote'}
  const response={ok:true,headers:{etag:'A'},body:new ArrayBuffer(10)}
  const prefs={
    getCloudProvider:()=> 'webdav',cloudTargetPrefix:()=> 'dav|one|',getCloudRemoteDir:()=> '',
    getCloudRemoteEtag:()=>'',getCloudPushBlockedUntil:()=>0,getCloudLastSuccessAt:()=>0,
    setCloudLastForcedPullAt:noop,isCloudSyncConfigured:()=>false,
    getCloudPdfPulledTotal:()=>4, addCloudPdfPulledTotal:noop,
    setCloudPushedSha:noop,setCloudRemoteEtag:noop,setCloudLastSync:noop,setCloudLastPushAt:noop,
    setCloudLastSuccess:noop,setCloudConnectedFlag:v=>{prefs.connected=v},
    appendCloudActivityLog:text=>logs.push(JSON.parse(text))
  }
  const transfer={
    importLibraryFile:async()=>{events.push('commit');return local},
    exportLibraryFile:async()=>({success:true,contentSha:'updated',annotationRevisions:new Map()})
  }
  const db={promoteAllReadSnapshots:async()=>events.push('promote'),completeCloudSyncEventsCreatedBefore:noop,
    queryAllLiteratureItems:()=>[],queryLiteratureItemsWithoutPdf:()=>[]}
  const storage={resolveAttachmentPath:a=>a.fileName}
  const client={head:async()=>response}
  const fs={stat:async()=>({size:10,isFile:()=>true})}
  const env={AppStorage:ui,PreferencesUtil:prefs,DBHelper:db,StorageService:storage,
    LibraryTransferService:transfer,WebDavClient:class{static isStrongEtag(){return false}},
    WebDavResponse:class{headers={}},HuaweiCloudClient:class{},fs,
    hilog:{info:noop,warn:noop,error:noop},I18nUtil:{getString:(_,id)=>id},$r:id=>({id})}
  const sync=Function(...Object.keys(env),source+'\nreturn CloudSyncService')(...Object.values(env))
  Object.assign(sync,{clientFromConfig:()=>client,syncProviderTransport:noop,ensureRemoteFolder:noop,
    ensureDirectory:noop,removeTreeSafe:noop,removeItemZipStagingDirs:noop,clearCloudConflictFlags:noop,
    pullArchiveWithFallback:async()=>response,putGuarded:async()=>response,readAllBytes:()=>response.body,
    isHuaweiSyncSwitchBlocked:()=>false,downloadArchiveTo:async()=>true,deviceName:()=> 'test'})
  return {sync,local,values,ui,events,snapshots,db,prefs,logs,transfer,fs,client,response}
}

for (const kind of ['auto','manual','restore']) {
  test(kind+': collection-only import invalidates the library before post-commit work',async()=>{
    const f=fixture()
    const result=kind==='restore'?await f.sync.downloadAndRestore(context):
      await f.sync.uploadArchive(context,noop,kind==='manual')
    assert.equal(result.success,true,result.message)
    assert.deepEqual(f.events.slice(0,3),['commit','library','promote'])
    for(const key of ['feedDataVersion','websiteDataVersion','localDataVersion'])assert.equal(f.values.get(key),1)
    assert.equal(f.logs.length,1)
    assert.equal(f.logs[0].kind,kind)
    assert.equal(f.prefs.connected,true)
    assert.ok(f.snapshots.at(-1).ended)
    assert.equal(f.snapshots.at(-1).success,true)
    assert.equal(f.snapshots[0].step,'prepare')
    assert.equal(f.snapshots[0].ended,0)
    assert.ok(f.snapshots.some(x=>x.step==='merge'))
    assert.equal(f.sync.isSyncInProgress(),false)
  })
}
test('a conflict re-pull invalidates a second committed revision and records both batches',async()=>{
  const f=fixture()
  let writes=0
  f.sync.putGuarded=async()=>++writes===1?{ok:false,status:412}:f.response
  Object.assign(f.local,{imported:1,merged:2})
  const result=await f.sync.uploadArchive(context,noop,false)
  assert.equal(result.success,true,result.message)
  assert.equal(writes,2)
  assert.deepEqual(f.events,['commit','library','promote','commit','library','promote'])
  assert.equal(f.logs[0].imported,2)
  assert.equal(f.logs[0].merged,4)
  assert.equal(f.logs.length,1)
})
for(const failure of ['partial','throw','promote']) {
  test('failed cloud restore still refreshes visible data: '+failure,async()=>{
    const f=fixture()
    if(failure==='promote')f.db.promoteAllReadSnapshots=async()=>{throw Error('private-title')}
    if(failure==='throw')f.transfer.importLibraryFile=async()=>{throw Error('private-title')}
    if(failure==='partial')Object.assign(f.local,{success:false,message:'private-title',imported:1})
    const result=await f.sync.downloadAndRestore(context)
    assert.equal(result.success,false)
    assert.equal(f.values.get('localDataVersion'),1)
    assert.equal(f.logs.length,1)
    assert.equal(f.logs[0].success,false)
    assert.ok(!JSON.stringify(f.logs).includes('private-title'))
    assert.equal(f.snapshots.at(-1).success,false)
    assert.ok(f.snapshots.at(-1).ended)
    assert.equal(f.sync.isSyncInProgress(),false)
  })
}
test('observer failure does not abort commits or block sibling refresh notifications',async()=>{
  const f=fixture(),write=f.ui.setOrCreate
  f.ui.setOrCreate=(k,v)=>{if(k==='localDataVersion'||k==='cloudTaskSnapshot')throw Error('closed view');write(k,v)}
  assert.equal((await f.sync.downloadAndRestore(context)).success,true)
  assert.equal(f.values.get('feedDataVersion'),1)
  assert.equal(f.values.get('websiteDataVersion'),1)
  assert.equal(f.sync.isSyncInProgress(),false)
})
test('metadata staging reports processed records without claiming uncommitted imports',async()=>{
  const f=fixture()
  f.transfer.importLibraryFile=async(...args)=>{
    args.at(-1)(2,2,0,4,'Incoming')
    assert.equal(f.snapshots.at(-1).done,2)
    assert.equal(f.snapshots.at(-1).imported,0)
    assert.equal(f.snapshots.at(-1).current,'Incoming')
    assert.equal(f.values.has('localDataVersion'),false)
    return {...f.local,imported:3,merged:1}
  }
  f.transfer.exportLibraryFile=async(...args)=>{
    args.at(-1)(1,1,0,-1,'Outgoing')
    assert.equal(f.snapshots.at(-1).imported,3)
    assert.equal(f.snapshots.at(-1).current,'Outgoing')
    assert.equal(f.values.get('localDataVersion'),1)
    return {success:true,contentSha:'updated',annotationRevisions:new Map()}
  }
  const result=await f.sync.uploadArchive(context,noop,false)
  assert.equal(result.success,true,result.message)
  assert.equal(f.logs[0].imported,3)
})
test('PDF checks expose the current candidate, distinguish misses, and log no filenames',async()=>{
  const f=fixture()
  f.db.queryLiteratureItemsWithoutPdf=()=>[{id:1,title:'Private Title'},{id:2,title:'Another title'}]
  f.sync.identityKeyFor=async item=>String(item.id)
  f.sync.fetchItemZip=async(_c,_client,item)=>({success:true,attachments:item.id===2?2:0})
  const result=await f.sync.uploadArchive(context,noop,false)
  assert.equal(result.success,true,result.message)
  assert.ok(f.snapshots.some(x=>x.step==='pdfDownload'&&x.current==='Private Title'&&x.total===2&&x.done===0))
  assert.ok(f.snapshots.some(x=>x.step==='pdfDownload'&&x.done===2&&x.total===2))
  assert.equal(f.snapshots.at(-1).pdfs,2)
  assert.ok(!JSON.stringify(f.logs).includes('Private Title'))
})
test('unauthorized provider invalidates its connection without claiming a successful import',async()=>{
  const f=fixture()
  f.prefs.connected=true
  f.sync.pullArchiveWithFallback=async()=>({ok:false,headers:{},bodyText:'',status:401})
  const result=await f.sync.uploadArchive(context,noop,false)
  assert.equal(result.success,false)
  assert.equal(f.prefs.connected,false)
  assert.equal(f.values.has('localDataVersion'),false)
})
test('WebDAV diagnostics check every primary PDF and never read the Huawei mount',async t=>{
  const f=fixture()
  const sqlite=new DatabaseSync(':memory:')
  t.after(()=>sqlite.close())
  sqlite.exec('CREATE TABLE local_articles(id INTEGER PRIMARY KEY, deletedAt INTEGER);'+
    'CREATE TABLE attachments(id TEXT PRIMARY KEY, itemId INTEGER, fileName TEXT,relativePath TEXT,fileSize INTEGER,'+
    'mimeType TEXT,isPrimary INTEGER, createdTime INTEGER,promotionDigest TEXT);'+
    'WITH RECURSIVE seq(n) AS (VALUES (1) UNION ALL SELECT n+1 FROM seq WHERE n<710) '+
    'INSERT INTO local_articles SELECT n, n>705 FROM seq;')
  const insert=sqlite.prepare("INSERT INTO attachments VALUES(?,?,?,'',1,'application/pdf',?,0,'')")
  for (const [id,name,primary] of [[1,'valid',1],[2,'secondary',0],[3,'missing',1],[4,'empty',1],
    [5,'folder',1],[702,'valid',1],[706,'deleted',1]]) insert.run('a'+id,id,name,primary)
  const body=read('model/DBHelper')
  const method=body.slice(body.indexOf('  static async queryLocalPdfStatusPage('),body.indexOf('  static async queryPrimaryAttachment('))
  const db=Function(stripTypeScriptTypes('class DBHelper {'+method+'}')+'\nreturn DBHelper')()
  let queries=0,closed=0
  Object.assign(db,{store:{},safeQuerySql(sql,args){queries++;return {rows:sqlite.prepare(sql).all(...args)}},
    safeGoToNextRow:r=>Boolean(r.row=r.rows.shift()),safeGetLong:(r,k)=>r.row[k],
    safeGetString:(r,k)=>r.row[k]||'',readAttachmentFromRow:r=>r.row,safeClose:()=>closed++})
  f.db.queryLocalPdfStatusPage=db.queryLocalPdfStatusPage
  let cloudScans=0
  f.sync.getCloudUsage=()=>{cloudScans++;throw Error('Huawei probe')}
  f.fs.stat=async path=>{if(path==='missing')throw Error('lost');return {size:path==='empty'?0:5,isFile:()=>path!=='folder'}}
  const result=await f.sync.getRestoreStatus(context)
  assert.equal(cloudScans,0)
  assert.equal(result.localItems,705)
  assert.equal(result.itemsWithoutPdf,703)
  assert.equal(result.pdfsPulled,4)
  assert.equal(queries,4)
  assert.equal(closed,queries)
})
test('Huawei delivery ignores empty placeholders and separates control files from visible mirrors',async()=>{
  const f=fixture()
  f.prefs.getCloudProvider=()=> 'huawei'
  f.db.queryLocalPdfStatusPage=async()=>new Map()
  const root=context.cloudFileDir+'/Citeora'
  const dirs=new Map([[root,['.citeora-sync','attachments','article.pdf','placeholder']],
    [root+'/.citeora-sync',['library.citeora']],[root+'/attachments',['a.zip']]])
  f.fs.listFile=async path=>dirs.get(path)||[]
  f.fs.stat=async path=>({size:path.endsWith('placeholder')?0:1,isDirectory:()=>dirs.has(path)})
  const r=await f.sync.getRestoreStatus(context)
  assert.equal(r.deliveredFiles,3)
  assert.equal(r.archiveReady,true)
  assert.equal(r.mirrorFilesReady,1)
  assert.equal(r.deliveredBytes,3)
})
