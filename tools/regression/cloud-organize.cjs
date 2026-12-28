'use strict'
// Exercise the real JSONL encoder/decoder, merge planner and SQL transaction.
// Only the HarmonyOS transport and database platform boundaries are simulated.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { DatabaseSync } = require('node:sqlite')
const { randomUUID } = require('node:crypto')

const code = name => readFileSync(join(__dirname,name+'.cjs'),'utf8')
const platform = code('transfer').split('const sha = bytes')[0]
  .replace("source('model/LiteratureItem')", "source('model/Collection'), source('model/CloudOrganization'), source('model/LiteratureItem')")
  .replace("source('model/DBHelper')", "(source('model/Collection')+'\\n'+source('model/CloudOrganization')+'\\n'+source('model/DBHelper'))")
  .replace('util: { TextEncoder:', 'util: { generateRandomUUID: uuid, TextEncoder:')
  .replace('PreferencesUtil: { getCloudConflictStrategy:', 'PreferencesUtil: { isAppLanguageZh:()=>true, getCloudConflictStrategy:')
const transferFixture = Function('require','__dirname','uuid',platform+'\nreturn fixture')(require,__dirname,()=>randomUUID())
const {fixture:cloudFixture,context} = Function('require','__dirname',code('cloud-refresh').split("for (const kind of")[0]+
  '\nreturn {fixture,context}')(require,__dirname)
const schema = readFileSync(join(__dirname,'../../entry/src/main/ets/model/DBHelper.ets'),'utf8')
function peer(t, offset=0) {
  const f = transferFixture()
  const sql = new DatabaseSync(':memory:')
  t.after(()=>sql.close())
  for(const table of ['COLLECTIONS','TAGS','ARTICLE_TAGS','COLLECTION_ARTICLES','APP_METADATA']) {
    sql.exec(schema.split('const SQL_CREATE_'+table+'_TABLE: string = `')[1].split('`')[0])
  }
  sql.exec('ALTER TABLE collections ADD COLUMN dateModified INTEGER DEFAULT 0')
  const run = (query,...args)=>sql.prepare(query).run(...args)
  const all = (query,...args)=>sql.prepare(query).all(...args)
  const db = f.db
  const store = db.store
  const previous = store.executeSql
  Object.assign(store,{
    beginTransaction:()=>sql.exec('BEGIN'),commit:()=>sql.exec('COMMIT'),rollBack:()=>sql.exec('ROLLBACK'),
    executeSql(query,args){
      if(/(INTO|FROM|UPDATE) (collections|tags|collection_articles|article_tags)\b/.test(query) ||
        query.includes('citeora_app_metadata') && (String(args[0]).startsWith('org.')||query.includes('org.serial'))) {
        return run(query,...args)
      }
      return previous(query,args)
    },
    querySql(query,args=[]) {
      const rows = all(query,...args)
      let index = -1
      return {goToNextRow:()=>++index < rows.length, close(){},getString:i=>Object.values(rows[index])[i],
        isColumnNull:i=>Object.values(rows[index])[i]==null}
    }
  })
  const hint = db.archiveHint
  Object.assign(db,{
    queryAllCollections:()=>all('SELECT id,name,parentId,sortOrder,dateAdded FROM collections ORDER BY sortOrder,name'),
    insertCollection:(name,parentId=0,sortOrder=0,dateAdded=1)=>
      run('INSERT INTO collections(name,parentId,sortOrder,dateAdded) VALUES (?,?,?,?)',name,parentId,sortOrder,dateAdded).lastInsertRowid,
    deleteCollection:id=>run('DELETE FROM collections WHERE id=?',id),
    queryCollectionIdsByArticleId:id=>all('SELECT collectionId FROM collection_articles WHERE articleId=? ORDER BY collectionId',id).map(r=>r.collectionId),
    queryTagsByArticleId:id=>all('SELECT id,name FROM tags JOIN article_tags ON tags.id=tagId WHERE articleId=? ORDER BY name',id),
    queryActiveLiteratureItemById:id=>f.rows.get(id)?.clone()??null,
    archiveHint:key=>key.startsWith('org.') ? all('SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey=?',key)[0]?.metadataValue??'' : hint(key),
    addArticleToCollection:(articleId,group)=>run('INSERT OR IGNORE INTO collection_articles VALUES (?,?)',group,articleId)
  })
  if (offset) {
    run("INSERT INTO collections(id,name) VALUES (?,'temp')",offset)
    run('DELETE FROM collections')
  }
  const st=f.transfer
  st.uniqueArchivePath=()=>'archive'
  st.ensureDirectory=st.writeText=st.removeCreatedTree=()=>{}
  return Object.assign(f,{run,all,save:async(cloud=true)=>{
    f.state.output=''
    const result=await st.exportLibrary('root',{},0,false,undefined,undefined,cloud)
    assert.ok(result.success,result.message)
    return {text:f.state.output,hash:result.contentSha}
  },receive:async(archive,decisions=[],backup=false,expected=true)=>{
    const lines=archive.text.trim().split('\n')
    st.readJsonlRecords=async(_,handle)=>{for(const [i,line] of lines.entries())await handle(line,i+1)}
    const result=await st.importJsonlArchive('library.jsonl','root',{},true,backup,undefined,undefined,undefined,
      backup?undefined:decisions)
    assert.equal(result.success,expected,result.message)
    if(expected && !backup)assert.equal(result.contentSha,archive.hash,'published and received digests must agree')
    return result
  }})
}

test('cloud JSONL preserves collection identity through rename, reparent, order and a stale replay',async t=>{
  const a=peer(t),b=peer(t,40)
  a.db.insertCollection('Parent')
  a.db.insertCollection('Group',1,2)
  a.db.insertCollection('Parent 2',0,1)
  const old=await a.save()
  const first=await b.receive(old)
  assert.equal(first.organizationChanges,3)
  const id=b.db.queryAllCollections().find(x=>x.name==='Group').id
  assert.ok(id>40)
  const parent=b.db.queryAllCollections().find(x=>x.name==='Parent 2').id
  assert.equal((await b.save()).hash,old.hash)
  a.run("UPDATE collections SET parentId=3, name='Moved',sortOrder=10 WHERE id=2")
  const remote=await a.save()
  assert.notEqual(remote.hash,old.hash)
  assert.equal((await b.receive(remote)).organizationChanges,1)
  assert.equal((await b.receive(old)).organizationChanges,0)
  const current=b.db.queryAllCollections()
  assert.equal(current.length,3)
  assert.deepEqual({...current.find(x=>x.id===id)},{id,name:'Moved',parentId:parent,sortOrder:10,dateAdded:1})
  assert.equal((await b.save()).hash,remote.hash)
})

test('on both replicas a removed membership or tag stays removed, re-adding works, unrelated edits survive',async t=>{
  const a=peer(t),b=peer(t,30)
  a.add({doi:'10.10/a'})
  a.db.insertCollection('Group')
  a.run('INSERT INTO collection_articles VALUES (1,1)')
  a.run("INSERT INTO tags(name) VALUES ('Old')")
  a.run('INSERT INTO article_tags VALUES (1,1)')
  const first=await a.save()
  await b.receive(first)
  assert.deepEqual(b.db.queryCollectionIdsByArticleId(1),[31])
  assert.equal(b.db.queryTagsByArticleId(1)[0].name,'Old')
  b.run('DELETE FROM collection_articles')
  b.run('DELETE FROM article_tags')
  const removed=await b.save()
  a.run("INSERT INTO tags(name) VALUES ('Unrelated')")
  a.run('INSERT INTO article_tags VALUES (1,2)')
  await a.receive(removed)
  await a.receive(first)
  assert.deepEqual(a.db.queryCollectionIdsByArticleId(1),[])
  assert.deepEqual(a.db.queryTagsByArticleId(1).map(x=>x.name),['Unrelated'])
  a.run('INSERT INTO collection_articles VALUES (1,1)')
  a.run('INSERT INTO article_tags VALUES (1,1)')
  const restored=await a.save()
  await b.receive(restored)
  await b.receive(removed)
  assert.deepEqual(b.db.queryCollectionIdsByArticleId(1),[31])
  assert.deepEqual(b.db.queryTagsByArticleId(1).map(x=>x.name),['Old','Unrelated'])
  assert.equal((await b.save()).hash,restored.hash)
})

for (const cloud of [true,false]) test('concurrent edits require the exact reviewed versions, choose cloud='+cloud,async t=>{
  const a=peer(t),b=peer(t)
  a.db.insertCollection('Group')
  await b.receive(await a.save())
  a.run("UPDATE collections SET name='A'")
  b.run("UPDATE collections SET name='B'")
  const original=await a.save()
  const [dispute]=(await b.receive(original)).organizationConflicts
  assert.ok(dispute)
  assert.match(dispute.local,/B/)
  assert.match(dispute.remote,/A/)
  a.run("UPDATE collections SET name='AA'")
  const latest=await a.save()
  const still=(await b.receive(latest,[{identity:dispute.identity,cloud}])).organizationConflicts
  assert.equal(still.length,1)
  const ok=await b.receive(latest,[{identity:still[0].identity,cloud}])
  assert.equal(ok.organizationConflicts.length,0)
  assert.equal(b.db.queryAllCollections()[0].name,cloud?'AA':'B')
  await a.receive(await b.save())
  assert.equal(a.db.queryAllCollections()[0].name,cloud?'AA':'B')
  assert.equal((await a.save()).hash,(await b.save()).hash)
})

test('cycles abort the full merge and preserve the local tree',async t=>{
  const a=peer(t),b=peer(t)
  a.db.insertCollection('A')
  a.db.insertCollection('B')
  await b.receive(await a.save())
  a.run('UPDATE collections SET parentId=1 WHERE id=2')
  b.run('UPDATE collections SET parentId=2 WHERE id=1')
  const tree=b.db.queryAllCollections()
  await b.receive(await a.save(),[],false,false)
  assert.deepEqual(b.db.queryAllCollections(),tree)
})

test('committed organization changes and receipts roll back together on failure',async t=>{
  const a=peer(t),b=peer(t)
  a.db.insertCollection('Group')
  await b.receive(await a.save())
  a.run("UPDATE collections SET name='Moved'")
  const archive=await a.save()
  const history=await b.db.organizationHistory()
  b.run("CREATE TRIGGER reject_serial BEFORE INSERT ON citeora_app_metadata WHEN NEW.metadataKey='org.serial' BEGIN SELECT RAISE(ABORT,'fail'); END")
  await b.receive(archive,[],false,false)
  assert.deepEqual(await b.db.organizationHistory(),history)
  assert.equal(b.db.queryAllCollections()[0].name,'Group')
  b.run('DROP TRIGGER reject_serial')
  await b.receive(archive)
  assert.equal(b.db.queryAllCollections()[0].name,'Moved')
})

test('a local backup and older cloud JSONL have additive semantics and never rebind local IDs',async t=>{
  const a=peer(t),b=peer(t)
  a.db.insertCollection('Group')
  await b.receive(await a.save())
  a.run("UPDATE collections SET name='Moved'")
  const prior=await b.db.organizationHistory()
  await b.receive(await a.save(),[],true)
  assert.deepEqual(b.db.queryAllCollections().map(x=>x.name),['Group','Moved'])
  assert.deepEqual(await b.db.organizationHistory(),prior)
  const legacy=await a.save(false)
  assert.doesNotMatch(legacy.text,/organizationVersion|placement|membershipHistory/)
  await b.receive(legacy)
  assert.deepEqual(await b.db.organizationHistory(),prior)
})

test('actual sync pauses before PUT and acknowledgements, re-pulls, and retries decisions on the same target',async()=>{
  const f=cloudFixture()
  let puts=0,acks=0,pulls=0
  f.prefs.isAppLanguageZh=()=>true
  f.prefs.setCloudRemoteEtag=x=>{f.prefs.etag=x}
  f.db.completeCloudSyncEventsCreatedBefore=()=>acks++
  f.sync.putGuarded=async()=>{++puts;return f.response}
  const conflict={identity:'reviewed',subject:'Private'}
  f.transfer.importLibraryFile=async(...args)=>{
    ++pulls
    const choices=args.at(-2)
    assert.ok(Array.isArray(choices))
    return {...f.local,organizationConflicts:choices[0]?.identity===conflict.identity?[]:[conflict],organizationChanges:2}
  }
  const paused=await f.sync.uploadArchive(context,()=>{})
  assert.equal(paused.success,false)
  assert.equal(acks+puts,0)
  assert.equal(f.prefs.etag,'')
  assert.equal(f.snapshots.at(-1).conflicts.length,1)
  assert.equal(f.snapshots.at(-1).arranged,2)
  assert.doesNotMatch(JSON.stringify(f.logs),/Private|reviewed/)
  f.prefs.getCloudRemoteEtag=()=>f.response.headers.etag
  const resolved=await f.sync.uploadArchive(context,()=>{},true,false,[{identity:conflict.identity,cloud:true}])
  assert.ok(resolved.success,resolved.message)
  assert.equal(pulls,2)
  assert.equal(puts,1)
  assert.equal(acks,1)
})

test('an old peer cannot bring back previously observed links deleted before the next local upload',async t=>{
  const a=peer(t),b=peer(t)
  a.add({doi:'10.10/paper'})
  a.db.insertCollection('Group')
  a.run('INSERT INTO collection_articles VALUES (1,1)')
  a.run("INSERT INTO tags(name) VALUES ('Tag')")
  a.run('INSERT INTO article_tags VALUES (1,1)')
  await b.receive(await a.save())
  b.run('DELETE FROM collection_articles')
  b.run('DELETE FROM article_tags')
  const old=await a.save(false)
  await b.receive(old)
  assert.deepEqual(b.db.queryCollectionIdsByArticleId(1),[])
  assert.deepEqual(b.db.queryTagsByArticleId(1),[])
  await b.save()
  await b.receive(old)
  assert.deepEqual(b.db.queryCollectionIdsByArticleId(1),[])
  assert.deepEqual(b.db.queryTagsByArticleId(1),[])
})

test('the projected folder and tag snapshot is rejected if local membership edits race the commit',async t=>{
  const a=peer(t),b=peer(t)
  a.add({doi:'10.10/late-edit'})
  a.db.insertCollection('Group')
  a.run('INSERT INTO collection_articles VALUES (1,1)')
  await b.receive(await a.save())
  const before=await b.db.organizationHistory()
  a.run('DELETE FROM collection_articles')
  a.run("UPDATE collections SET name='Moved'")
  a.run("INSERT INTO tags(name) VALUES ('Cloud')")
  a.run('INSERT INTO article_tags VALUES (1,1)')
  let projection
  let rolledBack=false
  b.storage.syncLibraryStructure=async(...args)=>{
    if(args[5]){
      projection=args[5]
      b.run("INSERT INTO tags(name) VALUES ('Late edit')")
      b.run('INSERT INTO article_tags VALUES (1,1)')
    }else rolledBack=true
    return true
  }
  await b.receive(await a.save(),[],false,false)
  assert.equal(projection.moved.get(1).name,'Moved')
  assert.deepEqual(projection.links[0].groups,[])
  assert.deepEqual(projection.links[0].tags,['Cloud'])
  assert.equal(rolledBack,true)
  assert.equal(b.db.queryAllCollections()[0].name,'Group')
  assert.deepEqual(b.db.queryCollectionIdsByArticleId(1),[1])
  assert.deepEqual(b.db.queryTagsByArticleId(1).map(x=>x.name),['Late edit'])
  assert.deepEqual(await b.db.organizationHistory(),before)
})

test('an unrelated new replica cannot silently remove a previously unknown local tag',async t=>{
  const a=peer(t),b=peer(t)
  for(const p of [a,b]){
    p.add({doi:'10.10/tag'})
    p.run("INSERT INTO tags(name) VALUES ('Task')")
    p.run('INSERT INTO article_tags VALUES (1,1)')
  }
  await a.save()
  a.run('DELETE FROM article_tags')
  const crossed=await a.save()
  const [dispute]=(await b.receive(crossed)).organizationConflicts
  assert.match(dispute.title,/标签/)
  assert.match(dispute.local,/保留标签 · Task/)
  assert.match(dispute.remote,/移除标签 · Task/)
  assert.equal(b.db.queryTagsByArticleId(1).length,1)
  await b.receive(crossed,[{identity:dispute.identity,cloud:true}])
  assert.equal(b.db.queryTagsByArticleId(1).length,0)
})

test('corrupt placement / association entries fail without publishing their receipts',async t=>{
  const a=peer(t),b=peer(t)
  a.db.insertCollection('Group')
  a.add({doi:'10.10/guard'})
  a.run('INSERT INTO collection_articles VALUES (1,1)')
  const clean=await a.save()
  for(const change of ['parent','membership','clock']){
    const records=clean.text.trim().split('\n').map(line=>JSON.parse(line))
    const folder=records.find(x=>x.recordType==='collection')
    if(change==='parent')folder.collection.name='Faked'
    if(change==='clock')folder.placement.clock=['broken']
    if(change==='membership')records.find(x=>x.recordType==='item').item.membershipHistory[0].value='0'
    await b.receive({text:records.map(x=>JSON.stringify(x)).join('\n')},[],false,false)
    assert.deepEqual(await b.db.organizationHistory(),new Map())
    assert.deepEqual(b.db.queryAllCollections(),[])
  }
})

test('the reviewed archive vanishing never turns a conflict retry into a create-only upload',async()=>{
  const f=cloudFixture()
  f.prefs.isAppLanguageZh=()=>true
  f.sync.pullArchiveWithFallback=async()=>null
  let puts=0
  f.sync.putGuarded=async()=>{puts++;return f.response}
  const result=await f.sync.uploadArchive(context,()=>{},true,false,[{identity:'old version',cloud:true}])
  assert.equal(result.success,false)
  assert.equal(puts,0)
  assert.match(result.message,/暂停上传/)
})

test('restore conflict retry reuses download-only mode and cannot upload library metadata',async()=>{
  const f=cloudFixture()
  f.prefs.isAppLanguageZh=()=>true
  let calls=0
  f.transfer.importLibraryFile=async(...args)=>{
    calls++
    const decisions=args.at(-2)
    return {...f.local,organizationChanges:1,organizationConflicts:decisions.length?[]:[{identity:'version'}]}
  }
  const first=await f.sync.downloadAndRestore(context)
  assert.equal(first.success,false)
  assert.equal(f.snapshots.at(-1).conflicts.length,1)
  const result=await f.sync.downloadAndRestore(context,[{identity:'version',cloud:true}])
  assert.equal(calls,2)
  assert.equal(result.success,true)
  assert.equal(result.changed,true)
  assert.equal(f.snapshots.at(-1).kind,'restore')
})
