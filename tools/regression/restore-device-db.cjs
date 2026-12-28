'use strict'
// Exercise the ArkTS reader import against two connections. A SELECT on the
// second connection sees only committed rows, even when the writer has an ID.
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {DatabaseSync} = require('node:sqlite')
const {readFileSync, mkdtempSync, rmSync} = require('node:fs')
const {join} = require('node:path')
const {tmpdir} = require('node:os')
const {stripTypeScriptTypes} = require('node:module')
const source = name => readFileSync(join(__dirname,'../../entry/src/main/ets',name+'.ets'), 'utf8')
  .replace(/^import \{[^}]*\} from [^\n]+/gm,'').replace(/^import .*$/gm,'').replace(/^export /gm,'')
const dbCode = stripTypeScriptTypes(source('model/PdfReadingState')+'\n'+source('model/DBHelper'))
const serviceCode = stripTypeScriptTypes(source('services/LibraryTransferService'))
const makeState = (page, time=100) => ({articleId:2,currentPage:page,totalPages:72,lastReadTime:time,
  zoomScale:1.35,viewMode:'continuous',fitMode:'width'})

function scenario(t) {
  const dir = mkdtempSync(join(tmpdir(),'citeora-reading-'))
  const path = join(dir,'test.sqlite')
  const writer = new DatabaseSync(path)
  writer.exec('PRAGMA journal_mode=WAL')
  const reader = new DatabaseSync(path,{readOnly:true})
  t.after(()=>{reader.close(); writer.close(); rmSync(dir,{recursive:true,force:true})})
  class RdbPredicates {
    constructor(table) { this.table = table }
    equalTo(k,v) { this[k]=v; return this }
  }
  const D = Function('relationalStore','hilog',dbCode+'\nreturn DBHelper')(
    {RdbPredicates,SecurityLevel:{},ConflictResolution:{ON_CONFLICT_REPLACE:1}},{error(){}})
  const S = Function('DBHelper',serviceCode+'\nreturn LibraryTransferService')(D)
  const table = source('model/DBHelper').match(/CREATE TABLE IF NOT EXISTS pdf_reading_states \([^)]*\)/)[0]
  writer.exec(table)
  const events=[]
  D.store = {
    beginTransaction() { writer.exec('BEGIN IMMEDIATE');events.push('begin') },
    commit() { writer.exec('COMMIT');events.push('commit') },
    rollBack() { writer.exec('ROLLBACK');events.push('rollback') },
    insert(table,values,method) {
      assert.equal(table,'pdf_reading_states')
      assert.equal(method,1)
      events.push('insert')
      return writer.prepare('INSERT OR REPLACE INTO pdf_reading_states ('+Object.keys(values).join(',')+
        ') VALUES (?,?,?,?,?,?,?)').run(...Object.values(values)).lastInsertRowid
    },
    delete(where) {
      assert.equal(where.table,'pdf_reading_states')
      return writer.prepare('DELETE FROM pdf_reading_states WHERE articleId=?').run(where.articleId).changes
    },
    query(where,cols) {
      assert.equal(where.table,'pdf_reading_states')
      const row = reader.prepare('SELECT * FROM pdf_reading_states WHERE articleId=?').get(where.articleId)
      events.push('read')
      const field = i=>row[cols[i]]
      return {goToNextRow:()=>!!row,close(){},getColumnIndex:k=>cols.indexOf(k),
        isColumnNull:i=>field(i)===null,getLong:field,getDouble:field,getString:field}
    }
  }
  D.queryAttachmentsByItemId=async()=>[]
  return {D,S,events,writer,reader}
}

test('a new legacy position is read after commit on a separate connection, including its local row ID', async t=>{
  const {D,S,events}=scenario(t)
  const snapshot={}
  const input={...makeState(19),articleId:501,id:877}
  await S.importReadingData({readingState:input},2,snapshot,'',true)
  assert.deepEqual(events,['read','begin','read','insert','commit','read'])
  assert.equal(snapshot.readingBefore,null)
  assert.deepEqual({...snapshot.readingAfter},{id:1,...makeState(19)})
  await D.replaceImportedReadingState(2,snapshot.readingAfter,null)
  assert.equal(await D.queryPdfReadingState(2),null)
})

test('position replacement returns the committed revision for rollback and preserves a later local edit',async t=>{
  const {D,S,writer}=scenario(t)
  await D.replaceImportedReadingState(2,null,makeState(3),'')
  const snapshot={}
  await S.importReadingData({readingState:makeState(12,101)},2,snapshot,'')
  assert.equal(snapshot.readingBefore.currentPage,3)
  assert.equal(snapshot.readingAfter.currentPage,12)
  assert.notEqual(snapshot.readingBefore.id,snapshot.readingAfter.id)
  await D.replaceImportedReadingState(2,snapshot.readingAfter,snapshot.readingBefore)
  assert.equal((await D.queryPdfReadingState(2)).currentPage,3)
  await S.importReadingData({readingState:makeState(12,101)},2,snapshot,'')
  writer.exec('UPDATE pdf_reading_states SET currentPage=23')
  assert.equal(await D.replaceImportedReadingState(2,snapshot.readingAfter,snapshot.readingBefore),null)
  assert.equal((await D.queryPdfReadingState(2)).currentPage,23)
})

test('a queued reader save cannot enter between commit and the import receipt',async t=>{
  const {D,S,events}=scenario(t)
  const query=D.store.query
  let concurrent
  D.store.query=async(...args)=>{
    if(events.at(-1)==='commit' && !concurrent) {
      concurrent=D.readCommittedImport(async()=>events.push('later edit'))
      await new Promise(resolve=>setImmediate(resolve))
    }
    return query(...args)
  }
  await S.importReadingData({readingState:makeState(4)},2,{},'')
  await concurrent
  assert.deepEqual(events.slice(-3),['commit','read','later edit'])
})

test('a true change between the initial read and import is not overwritten',async t=>{
  const {D,S,writer}=scenario(t)
  const begin=D.store.beginTransaction
  D.store.beginTransaction=()=>{
    writer.exec('INSERT INTO pdf_reading_states(articleId,currentPage) VALUES (2,31)')
    begin()
  }
  await assert.rejects(S.importReadingData({readingState:makeState(4)},2,{},''),/阅读位置已变化/)
  assert.equal((await D.queryPdfReadingState(2)).currentPage,31)
})

test('wrong PDF, wrong owner, rejected inserts and failed commits cannot report a saved position',async t=>{
  const {D,S}=scenario(t)
  await assert.rejects(S.importReadingData({readingState:makeState(7)},2,{},'old'),/PDF 版本已变化/)
  await assert.rejects(D.replaceImportedReadingState(2,null,{...makeState(7),articleId:5},''),/不匹配/)
  const insert=D.store.insert
  D.store.insert=()=>-1
  await assert.rejects(S.importReadingData({readingState:makeState(7)},2,{},''),/写入阅读进度失败/)
  D.store.insert=insert
  D.store.commit=()=>{throw Error('commit failed')}
  await assert.rejects(S.importReadingData({readingState:makeState(7)},2,{},''),/commit failed/)
  assert.equal(await D.queryPdfReadingState(2),null)
})

for (const keepLocal of [false,true]) {
  test('RSS read marks use the inserted destination ID before it is visible, preserveLocal='+keepLocal,async t=>{
    const {D,events}=scenario(t)
    const inserts=[],updates=[],applied=[]
    D.mergeFeedRevisionsUnlocked=async()=>new Set(['blocked'])
    D.queryAllFeeds=async()=>[{url:'old',id:12},{url:'old',id:13}]
    D.store.insert=(table,values)=>{
      assert.equal(table,'rss_feeds')
      inserts.push(values.url)
      return 91
    }
    D.store.update=(values,where)=>{updates.push(where.id);return 1}
    D.applyFeedReadsUnlocked=async(id,change)=>applied.push([id,change.feedUrl])
    const feeds=['old','new','new','blocked'].map((url,i)=>({url,id:800+i,settingsAt:200-i}))
    const states=['new','old','blocked'].map(feedUrl=>({feedUrl,addedKeys:['key'],removedKeys:[]}))
    await D.commitArchiveSubscriptions(feeds,[],states,...Array(13).fill(undefined),keepLocal)
    assert.deepEqual(inserts,['new'])
    assert.deepEqual(updates,keepLocal?[]:[12,13])
    assert.deepEqual(applied,keepLocal?[[91,'new']]:[[91,'new'],[12,'old'],[13,'old']])
    assert.deepEqual(events,['begin','commit'])
  })
}

for (const edited of [false,true]) {
  test('committed reading state with a failed receipt read rolls back only its own change, later edit='+edited,async t=>{
    const {D,S,events,writer}=scenario(t)
    await D.replaceImportedReadingState(2,null,makeState(3),'')
    const snapshot={itemId:2,itemBefore:null,itemAfter:null,annotationsAfter:null,
      addedCollectionIds:[],addedTagIds:[],createdNotes:[],readingAfter:null}
    const query=D.store.query
    D.store.query=(...args)=>{
      if (events.at(-1)==='commit') throw Error('receipt read failed')
      return query(...args)
    }
    events.length=0
    await assert.rejects(S.importReadingData({readingState:{...makeState(10,200),zoomScale:0}},
      2,snapshot,''),/receipt read failed/)
    D.store.query=query
    assert.equal(snapshot.readingAfter.currentPage,10)
    assert.equal(snapshot.readingAfter.zoomScale,1)
    if(edited) writer.exec('UPDATE pdf_reading_states SET currentPage=25')
    assert.equal(await S.restoreMergedItemSnapshot(snapshot),true)
    assert.equal((await D.queryPdfReadingState(2)).currentPage,edited?25:3)
  })
}

test('a stale RSS reader cannot undo the network reset of a re-subscribed feed',async t=>{
  const fixture=Function('require','__dirname',readFileSync(join(__dirname,'library.cjs'),'utf8')
    .split("test('library finds item 201")[0]+'\nreturn fixture')(require,__dirname)
  const {db,DBHelper:D}=fixture(t)
  db.exec("INSERT INTO feed_revisions(url,changedAt,active,resetAt) VALUES ('feed',100,1,0);"+
    "INSERT INTO rss_feeds(url,title,etag,lastModified,lastSyncTime,notModifiedStreak,settingsAt) "+
    "VALUES('feed','old','old','yesterday',3,2,150)")
  const before=db.prepare('SELECT * FROM rss_feeds').get()
  D.queryAllFeeds=async()=>[{...before}]
  await D.commitArchiveSubscriptions([{...before,title:'new',settingsAt:301}],[],[],new Map(),
    [{url:'feed',changedAt:300,active:true,resetAt:200}])
  const now=db.prepare('SELECT * FROM rss_feeds').get()
  assert.deepEqual([now.title,now.etag,now.lastModified,now.lastSyncTime,now.notModifiedStreak,now.settingsAt],
    ['new','','',0,0,301])
})

for (const readerEdit of [false,true]) {
  test('undo consecutive merges only to the last external reader revision, intervening edit='+readerEdit,async t=>{
    const {D,S,writer}=scenario(t)
    await D.replaceImportedReadingState(2,null,makeState(3),'')
    const snapshots=[]
    for (const page of [10,17,21]) {
      const snap={itemId:2,itemBefore:null,itemAfter:null,annotationsAfter:null,readingAfter:null,
        addedCollectionIds:[],addedTagIds:[],createdNotes:[]}
      await S.importReadingData({readingState:makeState(page,100+page)},2,snap,'')
      snapshots.push(snap)
      if(page===10 && readerEdit) writer.exec('UPDATE pdf_reading_states SET currentPage=11')
    }
    S.combineReadingRollbacks(snapshots)
    for(const snap of snapshots.reverse()) assert.equal(await S.restoreMergedItemSnapshot(snap),true)
    assert.equal((await D.queryPdfReadingState(2)).currentPage,readerEdit?11:3)
  })
}

for (const conflict of [false,true]) {
  test('archive origins reserve aliases and restore out-of-order receipts with a separate reader, conflict='+conflict,async t=>{
    const {D,writer,reader}=scenario(t)
    const a='22222222-3333-4444-5555-666666666666', b='99999999-8888-7777-6666-555555555555'
    const c='11111111-2222-3333-4444-555555555555', d='22222222-3333-4444-5555-777777777777'
    const hash='d'.repeat(64), key='artifactOwner:'+hash, first='artifactFirst:'+hash
    writer.exec(`CREATE TABLE local_articles(id INTEGER PRIMARY KEY,doi TEXT);
      INSERT INTO local_articles VALUES(1,NULL),(2,''),(3,'10.1234/test');
      CREATE TABLE item_sync_keys(itemId INTEGER PRIMARY KEY,syncKey TEXT UNIQUE);
      CREATE TABLE citeora_app_metadata(metadataKey TEXT PRIMARY KEY,metadataValue TEXT)`)
    if(conflict) writer.prepare('INSERT INTO citeora_app_metadata VALUES(?,?)').run(key,c)
    D.store.executeSql=(sql,args)=>writer.prepare(sql).run(...args)
    D.queryLiteratureItemById=id=>reader.prepare('SELECT * FROM local_articles WHERE id=?').get(id)
    D.itemSyncOrigin=id=>reader.prepare('SELECT syncKey FROM item_sync_keys WHERE itemId=?').get(id)?.syncKey??''
    D.archiveHint=name=>reader.prepare('SELECT metadataValue FROM citeora_app_metadata WHERE metadataKey=?').get(name)?.metadataValue??''
    D.itemBySyncOrigin=origin=>reader.prepare('SELECT itemId FROM item_sync_keys WHERE syncKey=?').get(origin)?.itemId??Number(D.archiveHint('archiveOrigin:'+origin))
    const replay=new Map([[first,'verified:'+hash],['artifactInitial:'+a,hash],[key,a]])
    await D.commitArchiveSubscriptions([],[],[],...Array(8).fill(undefined),replay,
      new Map([[1,a],[2,c],[3,d],[4,a]]),new Map([[1,[b,c]],[2,[b]]]))
    assert.deepEqual([a,b,c,d].map(D.itemBySyncOrigin),[1,1,2,0])
    assert.equal(D.archiveHint('archiveOrigin:'+c),'')
    assert.equal(D.archiveHint(key),conflict?c:a)
    assert.equal(D.archiveHint(first),conflict?'':'verified:'+hash)
    if(!conflict) assert.equal(D.archiveHint('artifactInitial:'+a),hash)
  })
}
