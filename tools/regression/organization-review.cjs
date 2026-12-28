'use strict'
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes} = require('node:module')
const read = file => readFileSync(join(__dirname, file),'utf8').replaceAll('\r','')
const source = file => read('../../entry/src/main/ets/'+file+'.ets')
const platform = read('cloud-organize.cjs').split("test('cloud JSONL")[0]
  .replace('executeSql(query,args){','executeSql(query,args=[]){')
  .replace("deleteCollection:id=>run('DELETE FROM collections WHERE id=?',id),",`
    countUnfiledUnlocked:()=>0,
    queryCollectionTreeIds:id=>all('WITH RECURSIVE tree(id) AS (SELECT id FROM collections WHERE id=? UNION ALL SELECT c.id FROM collections c JOIN tree t ON c.parentId=t.id) SELECT id FROM tree',id).map(row=>row.id),
    queryArticleIdsForCollections:ids=>all('SELECT DISTINCT articleId FROM collection_articles WHERE collectionId IN ('+ids.join(',')+')').map(row=>row.articleId),
    touchCollectionMembersUnlocked:()=>{}, notifyCommittedImport:()=>{},notifyLibraryChangedForSync:()=>{},`)
const {peer,cloudFixture,context} = Function('require','__dirname',platform+
  '\nreturn {peer,cloudFixture,context}')(require,__dirname)
const browser = read('browser.cjs')
const sqlite = Function('require','__dirname',browser.slice(0,browser.indexOf('for (const first of'))+
  browser.slice(browser.indexOf('function sqlite(t)'),browser.indexOf("test('attachment, path and flag"))+
  '\nreturn sqlite')(require,__dirname)
const linked = replica => replica.db.queryTagsByArticleId(1).map(x=>x.name)
const folders = replica => replica.db.queryAllCollections().map(x=>x.name)
const bind = (dispute,cloud,order) => [{identity:dispute.identity,cloud,order}]

for(const cloud of [true,false])for(const remove of [true,false])test('a tag rename vs '+(remove?'unlink':'rename')+' respects cloud='+cloud, async t=>{
  const a=peer(t),b=peer(t,14)
  a.add({doi:'10.10/conflict'})
  a.run("INSERT INTO tags(name) VALUES ('Original')")
  a.run('INSERT INTO article_tags VALUES (1,1)')
  await b.receive(await a.save())
  a.run("UPDATE tags SET name='Alpha'")
  b.run(remove?'DELETE FROM article_tags':"UPDATE tags SET name='alpha'")
  const remote=await a.save()
  const pending=await b.receive(remote)
  assert.equal(pending.organizationConflicts.length,1)
  const conflict=pending.organizationConflicts[0]
  assert.match(conflict.remote,/Alpha/)
  assert.deepEqual(linked(b),remove?[]:['alpha'])
  const answer=await b.receive(remote,bind(conflict,cloud))
  assert.equal(answer.organizationConflicts.length,0)
  const expected=cloud?['Alpha']:remove?[]:['alpha']
  assert.deepEqual(linked(b),expected)
  const accepted=await b.save()
  assert.equal((await a.receive(accepted)).organizationConflicts.length,0)
  assert.deepEqual(linked(a),expected)
  assert.equal((await a.save()).hash,accepted.hash)
  await b.receive(remote)
  assert.deepEqual(linked(b),expected)
})

for(const pick of ['local','remote','manual'])test('sibling order is decided as a single permutation: '+pick,async t=>{
  const a=peer(t), b=peer(t,10)
  for(const [n,name] of ['Zeta','Beta','Alpha'].entries())a.db.insertCollection(name,0,n)
  await b.receive(await a.save())
  a.run("UPDATE collections SET sortOrder=CASE name WHEN 'Alpha' THEN 1 WHEN 'Beta' THEN 2 ELSE 0 END")
  b.run("UPDATE collections SET sortOrder=CASE name WHEN 'Beta' THEN 0 WHEN 'Zeta' THEN 1 ELSE 2 END")
  const local=folders(b)
  const remote=folders(a)
  const incoming=await a.save()
  const pending=await b.receive(incoming)
  assert.equal(pending.organizationConflicts.length,1)
  assert.deepEqual(folders(b),local)
  const conflict=pending.organizationConflicts[0]
  assert.deepEqual(conflict.localOrder,local)
  assert.deepEqual(conflict.remoteOrder,remote)
  const keys=pick==='manual'?conflict.orderKeys.slice().reverse():undefined
  const target=pick==='manual'?local.slice().reverse():pick==='remote'?remote:local
  const ok=await b.receive(incoming,bind(conflict,pick==='remote',keys))
  assert.equal(ok.organizationConflicts.length,0)
  assert.deepEqual(folders(b),target)
  assert.deepEqual(b.db.queryAllCollections().map(r=>r.sortOrder),[0,1,2])
  const resolved=await b.save()
  await a.receive(resolved)
  assert.deepEqual(folders(a),target)
  assert.equal((await a.save()).hash,resolved.hash)
})

test('ancestor changes invalidate a decision even if the leaf clocks did not change',async t=>{
  const a=peer(t),b=peer(t)
  a.db.insertCollection('Parent')
  a.db.insertCollection('Folder',1)
  await b.receive(await a.save())
  a.run("UPDATE collections SET name='Cloud' WHERE id=2")
  b.run("UPDATE collections SET name='Local' WHERE id=2")
  const [review]=(await b.receive(await a.save())).organizationConflicts
  assert.match(review.remote,/Parent/)
  a.run("UPDATE collections SET name='Moved parent' WHERE id=1")
  const [revised]=(await b.receive(await a.save(),bind(review,true))).organizationConflicts
  assert.notEqual(revised.identity, review.identity)
  assert.match(revised.remote,/Moved parent/)
  assert.ok(folders(b).includes('Local'))
})

test('auto sync does not reset a foreground review for the active cloud account',async()=>{
  const f=cloudFixture()
  const review={ended:1,conflicts:[{identity:'draft'}],target:f.prefs.cloudTargetPrefix()}
  f.values.set('cloudTaskSnapshot',review)
  f.values.set('cloudTaskOpen',true)
  const result=await f.sync.uploadArchive(context,()=>{},false)
  assert.equal(result.deferred,true)
  assert.equal(f.values.get('cloudTaskSnapshot'),review)
  assert.deepEqual(f.events,[])
  f.values.set('cloudTaskOpen',false)
  assert.equal((await f.sync.uploadArchive(context,()=>{},false)).success,true)
})

function category(t) {
  const {D,db} = sqlite(t)
  D.queryAllCollections=async()=>db.prepare('SELECT * FROM collections').all()
  D.queryCollectionById=async id=>db.prepare('SELECT * FROM collections WHERE id=?').get(id)
  const text=source('components/CollectionTree')
  const section=text.slice(text.indexOf('  private renameCollection('),text.indexOf('  private showToast('))
  const Tree = Function('DBHelper','TabManager',stripTypeScriptTypes('class Tree {'+section+'}')+'\nreturn Tree')(D,{updateTabLabel(){},closeTab(){}})
  const ui=Object.assign(new Tree(), {localDataVersion:0,renameFailures:[],parseColId:s=>Number(s.substring(4)),
    loadCollections:async()=>{ui.collections=await D.queryAllCollections()},syncLibraryFolders:async()=>true})
  return {ui,D,db}
}
test('clearing a real New Category never deletes its articles or descendants',async t=>{
  const {ui,D,db}=category(t)
  const id=await D.insertCollection('New Category',0)
  const child=await D.insertCollection('Study',id)
  await D.addArticleToCollection(71,child)
  await ui.loadCollections()
  ui.renameCollection(id)
  ui.editingInput=' '
  await ui.confirmInlineEdit()
  assert.equal((await D.queryCollectionById(child)).parentId,id)
  assert.equal((await D.queryCollectionById(id)).name,'New Category')
  assert.equal(db.prepare('SELECT count(*) AS n FROM collection_articles').get().n,1)
})

test('empty draft cleanup is revalidated under the writer lock',async t=>{
  const {D}=category(t)
  const id=await D.insertCollection('New Category',0,0,1234)
  const empty=await D.insertCollection('New Category',0,1,1235)
  assert.equal(await D.discardCollectionDraft(empty,0,1235),true)
  const before=await D.collectionDeletionPreview(id)
  await D.addArticleToCollection(71,id)
  assert.equal(await D.discardCollectionDraft(id,0,1234),false)
  await assert.rejects(D.deleteCollection(id,before.stamp),/changed after preview/)
  const after=await D.collectionDeletionPreview(id)
  assert.equal(after.articleCount,1)
  await D.insertCollection('Study',id)
  await assert.rejects(D.deleteCollection(id,after.stamp),/changed after preview/)
  assert.equal((await D.collectionDeletionPreview(id)).ids.length,2)
})

test('failed rename can be retried without reverting a concurrent reorder',async t=>{
  const {D,db,ui}=category(t)
  const id=await D.insertCollection('Old',0,1)
  await ui.loadCollections()
  db.exec("CREATE TRIGGER busy BEFORE UPDATE ON collections BEGIN SELECT RAISE(ABORT,'busy'); END")
  ui.renameCollection(id)
  ui.editingInput='After'
  await ui.confirmInlineEdit()
  assert.equal(ui.confirmInlineEditGuard,false)
  assert.equal(ui.pendingRenameNodeId,'')
  assert.equal(ui.renameFailures[0].draft,'After')
  assert.equal((await D.queryCollectionById(id)).name,'Old')
  db.exec('DROP TRIGGER busy; UPDATE collections SET sortOrder=4')
  ui.renameCollection(id)
  assert.equal(ui.editingInput,'After')
  await ui.confirmInlineEdit()
  assert.equal(ui.renameFailures.length,0)
  assert.equal((await D.queryCollectionById(id)).name,'After')
  assert.equal((await D.queryCollectionById(id)).sortOrder,4)
  await assert.rejects(D.renameCollection(id,'Old','Wrong'),/changed/)
})

for(const cloud of [true,false])test('delete review includes new descendants and keeps papers; cloud='+cloud,async t=>{
  const a=peer(t), b=peer(t,40)
  a.db.insertCollection('Parent')
  a.db.insertCollection('Sub',1)
  a.add({doi:'10.10/keep'})
  a.run('INSERT INTO collection_articles VALUES (2,1)')
  const original=await a.save()
  await b.receive(original)
  const consent=await a.db.collectionDeletionPreview(1)
  await a.db.deleteCollection(1,consent.stamp)
  const current=await a.save()
  assert.match(current.text,/retiredCollections/)
  await a.receive(original)
  assert.deepEqual(folders(a),[])
  const [review]=(await b.receive(current)).organizationConflicts
  assert.equal(review.affected,1)
  assert.equal(review.children,1)
  assert.deepEqual(b.db.queryCollectionIdsByArticleId(1),[42])
  const local=b.db.insertCollection('New child',41)
  const [newReview]=(await b.receive(current,bind(review,cloud))).organizationConflicts
  assert.equal(newReview.children,2)
  assert.equal(b.db.queryAllCollections().length,3)
  const ok=await b.receive(current,bind(newReview,cloud))
  assert.equal(ok.organizationConflicts.length,0)
  assert.equal(b.db.queryAllCollections().length,cloud?0:3)
  assert.ok(await b.db.queryActiveLiteratureItemById(1))
  assert.deepEqual(b.db.queryCollectionIdsByArticleId(1),cloud?[]:[42])
  const selected=await b.save()
  const back=await a.receive(selected)
  assert.equal(back.organizationConflicts.length,0)
  assert.equal(a.db.queryAllCollections().length,cloud?0:3)
  assert.equal(a.db.queryCollectionIdsByArticleId(1).length,cloud?0:1)
  await b.receive(current)
  assert.equal(b.db.queryAllCollections().length,cloud?0:3)
  assert.deepEqual(b.db.queryCollectionIdsByArticleId(1),cloud?[]:[42])
})

for(const cloud of [true,false])test('local deletion vs remote rename and new child: '+cloud,async t=>{
  const a=peer(t),b=peer(t)
  a.db.insertCollection('Parent')
  a.add({doi:'10.10/revive'})
  a.run('INSERT INTO collection_articles VALUES (1,1)')
  await b.receive(await a.save())
  const preview=await a.db.collectionDeletionPreview(1)
  await a.db.deleteCollection(1,preview.stamp)
  b.run("UPDATE collections SET name='Changed'")
  b.db.insertCollection('Child',1)
  b.run('INSERT INTO collection_articles VALUES (2,1)')
  const remote=await b.save()
  const [review]=(await a.receive(remote)).organizationConflicts
  assert.match(review.subject,/Changed/)
  assert.equal(review.children,1)
  assert.deepEqual(folders(a),[])
  const resolution=await a.receive(remote,bind(review,cloud))
  assert.equal(resolution.organizationConflicts.length,0)
  assert.equal(folders(a).length,cloud?2:0)
  assert.equal(a.db.queryCollectionIdsByArticleId(1).length,cloud?2:0)
  assert.ok(await a.db.queryActiveLiteratureItemById(1))
  assert.equal((await a.receive(remote)).organizationConflicts.length,0)
})

test('joining two concurrent inserts yields distinct positions without changing the shared parent',async t=>{
  const a=peer(t),b=peer(t)
  a.db.insertCollection('Base',0,0)
  await b.receive(await a.save())
  a.db.insertCollection('Recent',1,0)
  b.db.insertCollection('Local',1,0)
  await b.receive(await a.save())
  const positions=b.db.queryAllCollections().filter(row=>row.parentId===1).map(row=>row.sortOrder)
  assert.deepEqual(positions,[0,1])
  await a.receive(await b.save())
  assert.deepEqual(folders(a),folders(b))
})

test('deferred tag edits require discard confirmation without losing the draft',()=>{
  const text=source('components/TagSelectorDialog')
  const methods=text.slice(text.indexOf('  private hasChanges('),text.indexOf('  private wide('))
  const Picker=Function(stripTypeScriptTypes('class Picker {'+methods+'}')+';return Picker')()
  const events=[]
  const old={id:1,name:'A',color:0}
  const ui=Object.assign(new Picker(),{tags:[old],base:[old],selected:[],before:[1],
    getUIContext:()=>({showAlertDialog:d=>events.push(d)}),controller:{close:()=>events.push('closed')}})
  ui.cancel()
  ui.cancel()
  assert.equal(events.length,1)
  events[0].primaryButton.action()
  assert.deepEqual(ui.selected,[])
  ui.cancel()
  events[1].secondaryButton.action()
  assert.equal(events[2],'closed')
})

test('dragging the review handle persists the chosen order on retry',async()=>{
  const text=source('components/CloudSyncOverlay')
  const methods=text.slice(text.indexOf('  private selectReview('),text.indexOf('  @Builder\n  private totals()'))
  let saved
  const Overlay=Function('PreferencesUtil','CloudSyncService',stripTypeScriptTypes('class Overlay {'+methods+'}')+';return Overlay')(
    {cloudTargetPrefix:()=> 'target'},{isSyncInProgress:()=>false,uploadArchive:async(...args)=>{saved=args.at(-1)}})
  const entry={identity:'version',orderKeys:['a','b','c'],remoteKeys:['c','b','a']}
  const ui=Object.assign(new Overlay(),{task:{ended:1,target:'target',conflicts:[entry]},focused:0,votes:[2],
    orders:new Map(),getUIContext:()=>({getHostContext:()=>({})})})
  ui.editOrder()
  ui.reorder(0,2)
  assert.deepEqual(ui.draftOrder,['b','a','c'])
  await ui.retry()
  assert.deepEqual(saved,[{identity:'version',cloud:false,order:['b','a','c']}])
})

test('multi-paper label edits share one origin but keep per-item choices',async t=>{
  const a=peer(t),b=peer(t)
  a.add({doi:'10.10/one'})
  a.add({doi:'10.10/two'})
  a.run("INSERT INTO tags(name) VALUES ('Reading')")
  a.run('INSERT INTO article_tags VALUES (1,1),(2,1)')
  await b.receive(await a.save())
  a.run("UPDATE tags SET name='Read'")
  b.run("UPDATE tags SET name='read'")
  const remote=await a.save()
  const pending=(await b.receive(remote)).organizationConflicts
  assert.equal(pending.length,2)
  assert.ok(pending[0].tagOrigin)
  assert.equal(pending[0].tagOrigin,pending[1].tagOrigin)
  assert.notEqual(pending[0].identity,pending[1].identity)
  await b.receive(remote,pending.map(({identity})=>({identity,cloud:true})))
  assert.deepEqual(b.all('SELECT name FROM tags').map(r=>r.name),['Read'])
  assert.deepEqual(b.all('SELECT * FROM article_tags').map(r=>r.articleId).sort(),[1,2])
})

test('one shared tag cannot be resolved to two case variants even on a stale mixed retry',async t=>{
  const a=peer(t),b=peer(t)
  a.add({doi:'10.10/tag1'})
  a.add({doi:'10.10/tag2'})
  a.run("INSERT INTO tags(name) VALUES ('Original')")
  a.run('INSERT INTO article_tags VALUES (1,1),(2,1)')
  await b.receive(await a.save())
  a.run("UPDATE tags SET name='Alpha'")
  b.run("UPDATE tags SET name='alpha'")
  const remote=await a.save()
  const {organizationConflicts:pending}=await b.receive(remote)
  assert.ok(pending.every(c=>c.globalRename))
  await b.receive(remote,pending.map((c,i)=>({identity:c.identity,cloud:i===0})),false,false)
  assert.deepEqual(b.all('SELECT name FROM tags').map(r=>r.name),['alpha'])
  const text=source('components/CloudSyncOverlay')
  const methods=text.slice(text.indexOf('  private chooseSide('),text.indexOf('  private editOrder('))
  const Overlay=Function(stripTypeScriptTypes('class Overlay {'+methods+'}')+';return Overlay')()
  const ui=Object.assign(new Overlay(),{task:{conflicts:pending},focused:1,votes:[]})
  ui.chooseSide(2)
  assert.deepEqual(ui.votes,[2,2])
})

for (const extra of [false,true]) for (const reverse of [false,true]) {
  test('rename follows a concurrent link, local-only item='+extra+', reverse='+reverse,async t=>{
    const a=peer(t),b=peer(t)
    a.add({doi:'10.10/one'})
    if(!extra)a.add({doi:'10.10/two'})
    a.run("INSERT INTO tags(name) VALUES ('Original')")
    a.run('INSERT INTO article_tags VALUES (1,1)')
    await b.receive(await a.save())
    if(extra)b.add({doi:'10.10/two'})
    const other=b.all('SELECT articleId FROM article_tags')[0].articleId===1?2:1
    b.run('INSERT INTO article_tags VALUES (?,1)',other)
    a.run("UPDATE tags SET name='Latest'")
    const sender=reverse?b:a
    const receiver=reverse?a:b
    const initial=await sender.save()
    assert.deepEqual((await receiver.receive(initial)).organizationConflicts,[])
    const answer=await receiver.save()
    assert.deepEqual((await sender.receive(answer)).organizationConflicts,[])
    assert.equal((await sender.save()).hash,answer.hash)
    await receiver.receive(initial)
    for(const p of [a,b]){
      assert.deepEqual(p.all('SELECT name FROM tags').map(tag=>tag.name),['Latest'])
      assert.deepEqual(p.all('SELECT articleId FROM article_tags ORDER BY articleId').map(link=>link.articleId),[1,2])
      assert.equal(p.all("SELECT * FROM citeora_app_metadata WHERE metadataKey LIKE 'org.tag.%'").length,1)
    }
  })
}

test('a late local link cancels the projected rename and is retained on retry',async t=>{
  const a=peer(t),b=peer(t)
  a.add({doi:'10.10/one'})
  a.run("INSERT INTO tags(name) VALUES ('Original')")
  a.run('INSERT INTO article_tags VALUES (1,1)')
  await b.receive(await a.save())
  b.add({doi:'10.10/two'})
  a.run("UPDATE tags SET name='Latest'")
  const archive=await a.save()
  const commit=b.db.commitArchiveSubscriptions
  b.db.commitArchiveSubscriptions=async(...args)=>{
    b.run('INSERT INTO article_tags VALUES (2,1)')
    return commit(...args)
  }
  await b.receive(archive,[],false,false)
  assert.deepEqual(b.all('SELECT name FROM tags').map(tag=>tag.name),['Original'])
  assert.equal(b.all('SELECT * FROM article_tags').length,2)
  b.db.commitArchiveSubscriptions=commit
  await b.receive(archive)
  assert.deepEqual(b.all('SELECT name FROM tags').map(tag=>tag.name),['Latest'])
  assert.equal(b.all('SELECT * FROM article_tags').length,2)
})

for(const detached of [1,2])for(const keep of [true,false]) {
  test('shared rename sets the final name, detached paper='+detached+', keep='+keep,async t=>{
    const a=peer(t),b=peer(t)
    a.add({doi:'10.10/one'})
    a.add({doi:'10.10/two'})
    a.run("INSERT INTO tags(name) VALUES ('Original')")
    a.run('INSERT INTO article_tags VALUES (1,1),(2,1)')
    await b.receive(await a.save())
    a.run("UPDATE tags SET name='Latest'")
    b.run("UPDATE tags SET name='Local'")
    b.run('DELETE FROM article_tags WHERE articleId=?',detached)
    const remote=await a.save()
    const review=(await b.receive(remote)).organizationConflicts
    assert.equal(review.length,2)
    assert.equal(review.filter(entry=>entry.globalRename).length,1)
    const votes=review.map(entry=>({identity:entry.identity,cloud:!entry.globalRename&&keep}))
    assert.deepEqual((await b.receive(remote,votes)).organizationConflicts,[])
    const resolved=await b.save()
    assert.deepEqual((await a.receive(resolved)).organizationConflicts,[])
    assert.equal((await a.save()).hash,resolved.hash)
    for(const p of [a,b]){
      assert.deepEqual(p.all('SELECT name FROM tags').map(r=>r.name),['Local'])
      assert.equal(p.all('SELECT * FROM article_tags').length,keep?2:1)
    }
  })
}
