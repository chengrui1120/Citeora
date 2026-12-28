'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')

const source = file => readFileSync(join(__dirname, '../../entry/src/main/ets', file + '.ets'), 'utf8')
function excerpt(src, from, to) {
  const start = src.indexOf(from)
  const end = src.indexOf(to, start + from.length)
  assert.ok(start >= 0 && end > start, from)
  return src.slice(start, end)
}
function load(src, name, env = {}) {
  const js = stripTypeScriptTypes(src.replace(/^import .*$/gm, '').replace(/^export /gm, ''))
  return Function(...Object.keys(env), js + '\nreturn ' + name)(...Object.values(env))
}
const Index = load(source('model/ImportCollectionIndex'), 'ImportCollectionIndex')
const Collection = load(source('model/Collection'), 'Collection')
function fixture(empty = false) {
  const cats = empty ? [] : [[1,'A',0],[2,'same',1],[3,'B',0],[4,'same',3],[5,'C',0]]
    .map(([id,name,parentId])=>({id,name,parentId,sortOrder:id}))
  const inserts=[], batches=[], history=[], messages=[], scrolls=[], frames=[]
  const db = {
    queryAllCollections: async () => cats.slice(),
    queryCollectionIdsByArticleId: async id => { assert.equal(id,71);return empty ? [] : [1] },
    queryCollectionsByParentId: async id => cats.filter(c=>c.parentId===id),
    insertCollection: async (...args) => {inserts.push(args);return 80},
    addArticleToCollections: async (id,ids) => {batches.push([id,ids]);return ids}
  }
  const storage={syncLibraryStructure:async()=>true}
  const prefs={getRecentImportCollections:()=>[2,4,99],rememberImportCollection:id=>history.push(id)}
  const s=source('components/AddToCollectionsDialog')
  const Picker=load(excerpt(s,'class ListFrame','@CustomDialog')+
    'class Picker {'+excerpt(s,'  aboutToAppear()', '  @Builder')+'}', 'Picker', {
      FrameCallback: class {}, ScrollAlign:{CENTER:1}, ImportCollectionIndex:Index, Collection,
      AppStorage:{get:()=>({})}, DBHelper:db, PreferencesUtil:prefs, StorageService:storage,
      I18nUtil:{format:(_,id,count)=>id+count},$r:id=>({id}),hilog:{warn(){}}
    })
  const scroller={offset:0,currentOffset(){return {yOffset:this.offset}},
    scrollTo:({yOffset})=>scrolls.push(['offset',yOffset]),scrollToIndex:pos=>scrolls.push(['index',pos])}
  const d=Object.assign(new Picker(), {
    articleId:71, query:'', creating:false, reviewing:false, pending:[], existing:[], expanded:[], parentId:0,
    searchOffset:0, frame:0, savedExpanded:[], localDataVersion:0, scroller, closes:0,
    controller:{close(){d.closes++}},
    getUIContext:()=>({postFrameCallback:f=>frames.push(f),getHostContext:()=>({}),
      getPromptAction:()=>({showToast:({message})=>messages.push(message)})})
  })
  return {d,db,storage,prefs,inserts,batches,history,messages,cats,scrolls,scroller,
    paint:()=>frames.splice(0).forEach(f=>f.onIdle(1))}
}

test('picker distinguishes paths, locks memberships and reviews selected items in collapsed branches',async()=>{
  const {d}=fixture()
  await d.load()
  assert.deepEqual(d.recent.map(r=>d.recentLabel(r)),['A / same','B / same'])
  d.choose(1)
  assert.deepEqual(d.pending,[])
  d.search('same')
  d.choose(2); d.choose(4)
  assert.deepEqual(d.pending,[2,4])
  assert.equal(d.summary(),'A / same、B / same')
  d.switchReview()
  assert.deepEqual(d.rows.map(r=>r.id),[2,4])
  d.search('B same')
  assert.deepEqual(d.rows.map(r=>r.id),[4])
  d.choose(4); d.choose(2)
  assert.equal(d.reviewing,false)
  assert.deepEqual(d.rows.map(r=>r.id),[1,3,5])
})

test('parent selection is separate from pending additions and cancel restores both scroll positions',async()=>{
  const {d,scroller,paint,scrolls}=fixture()
  await d.load()
  d.toggle(1);d.choose(2);scroller.offset=120;d.search('same');scroller.offset=25
  d.beginCreation();d.search('A');d.choose(1)
  assert.equal(d.parentId,1)
  d.cancel();paint()
  assert.deepEqual(d.pending,[2])
  assert.deepEqual(d.expanded,[1])
  assert.equal(d.query,'same')
  assert.deepEqual(scrolls,[['offset',25]])
  d.search('');paint()
  assert.deepEqual(scrolls.at(-1),['offset',120])
  d.search('pending');d.aboutToDisappear();paint()
  assert.equal(scrolls.length,2)
})

test('creating a child keeps earlier choices, appends once, and waits for explicit confirmation',async()=>{
  const {d,batches,inserts,history,scrolls,paint}=fixture()
  await d.load()
  d.choose(5);d.beginCreation();d.choose(1)
  d.newName='same'
  await d.createCategory()
  assert.equal(inserts.length,0)
  d.newName=' new '
  await Promise.all([d.createCategory(),d.createCategory(),d.confirm()]);paint()
  assert.deepEqual(inserts,[['new',1,3]])
  assert.deepEqual(d.pending,[5,80])
  assert.equal(d.rows[scrolls.at(-1)[1]-1].id,80)
  assert.deepEqual(batches,[])
  await Promise.all([d.confirm(),d.confirm()])
  assert.deepEqual(batches,[[71,[5,80]]])
  assert.deepEqual(history,[5,80])
  assert.equal(d.closes,1)
})

test('empty library creates a root, keeps it selected after sync failure and cannot repeat insert',async()=>{
  const {d,inserts,storage,history,batches,messages}=fixture(true)
  await d.load()
  assert.equal(d.creating,true)
  d.newName='  ';await d.createCategory()
  assert.equal(inserts.length,0)
  d.newName='First'
  storage.syncLibraryStructure=async()=>{throw Error('offline')}
  await d.createCategory(); await d.createCategory()
  assert.deepEqual(inserts,[['First',0,0]])
  assert.deepEqual(d.pending,[80])
  assert.equal(d.error.id,'app.string.msg_category_saved_sync_failed')
  await d.confirm();await d.confirm()
  assert.deepEqual(history,[])
  assert.equal(messages[0].id,'app.string.library_added_not_synced')
  assert.equal(batches.length,1)
  assert.equal(d.closes,1)
})

test('failed load retries and failed commit drops a vanished target without falsely reporting success',async()=>{
  const {d,db,history,cats,batches}=fixture()
  const read=db.queryAllCollections
  db.queryAllCollections=async()=>{throw Error('read')}
  await d.load()
  assert.equal(d.failed,true)
  db.queryAllCollections=read
  await d.load()
  d.choose(4);d.choose(5);d.switchReview()
  const write=db.addArticleToCollections
  db.addArticleToCollections=async()=>{cats.pop();throw Error('stale')}
  await d.confirm()
  assert.equal(d.closes,0)
  assert.deepEqual(d.pending,[4])
  assert.deepEqual(history,[])
  assert.equal(d.busy,false)
  db.addArticleToCollections=write
  await d.confirm()
  assert.deepEqual(batches,[[71,[4]]])
})

test('already-linked concurrent targets and unavailable history cannot cause duplicate submission',async()=>{
  const {d,db,prefs,messages}=fixture()
  await d.load()
  d.choose(3);d.choose(5)
  db.addArticleToCollections=async()=>[5]
  prefs.rememberImportCollection=id=>{assert.equal(id,5);throw Error('unavailable')}
  await d.confirm()
  assert.equal(d.closes,1)
  assert.deepEqual(messages,['app.string.library_added1'])
})

const table=source('components/LocalArticleTable')
const Table=load('class Table {'+
  excerpt(table,'  private updateDisplayedArticles()', '  @Builder')+
  excerpt(table,'  private setListWidth(', '  build()')+
  excerpt(table,'  private setSortField(', '  private getContextReadLabel(')+'}', 'Table')

test('library widths switch cards, narrow table and full columns without resetting on zero-size transitions',()=>{
  const t=new Table()
  for(const [w,c,n] of [[320,true,true],[409,true,true],[410,false,true],[479,false,true],[480,false,false],
    [1024,false,false],[0,false,false],[360,true,true]]){
    t.setListWidth(w)
    assert.deepEqual([t.compact,t.narrowTable],[c,n])
  }
})

test('UI year sorting keeps missing years last in either direction and resets pagination for other sorts',()=>{
  const orders=[]
  const t=Object.assign(new Table(),{articles:[[1,2025,'c'],[2,0,'b'],[3,2021,'a'],[4,2025,'d']]
    .map(([id,year,title])=>({id,year,title,dateAdded:id})),displayedArticles:[],sortField:'dateAdded',
    searchQuery:'',listScroller:{scrollToIndex(){}},articleSource:{reloadData(){}},onYearOrderChange:o=>orders.push(o)})
  for(const [field,ids] of [['year',[4,1,3,2]],['year',[3,4,1,2]],['title',[3,2,1,4]],['dateAdded',[4,3,2,1]]]){
    t.setSortField(field)
    assert.deepEqual(t.displayedArticles.map(a=>a.id),ids)
  }
  assert.deepEqual(orders,[-1,1,0])
})

test('ordinary click selects details, double click opens the PDF, and trash never opens a PDF',()=>{
  const events=[]
  const Row=load('class Row {'+excerpt(table,'  private openDetails()', '\n}\n')+'}', 'Row',{Date:{now:()=>1000}})
  const r=Object.assign(new Row(),{article:{id:7},onArticleClick:id=>events.push('detail'+id),
    onArticleDoubleClick:id=>events.push('open'+id)})
  r.openDetails();r.openDetails()
  r.isTrashView=true
  r.openDetails();r.openDetails()
  assert.deepEqual(events,['detail7','open7','detail7','detail7'])
})
