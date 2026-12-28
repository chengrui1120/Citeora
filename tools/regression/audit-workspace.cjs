'use strict'
const test = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes: strip} = require('node:module')
const read = file => readFileSync(join(__dirname, file),'utf8').replaceAll('\r','')
const src = name => read('../../entry/src/main/ets/'+name+'.ets')
const index = src('pages/Index')
function extract(s,a,b) {
  const i=s.indexOf(a), j=s.indexOf(b,i+1)
  assert.ok(i>=0 && j>i,a)
  return s.slice(i,j)
}
function panel(body,env={}) {
  return Function(...Object.keys(env),strip('class View {\n'+body+'\n}')+';return new View()')(...Object.values(env))
}
function setup(name,expr) {
  const suite=read(name+'.cjs')
  return Function('require','__dirname',suite.slice(0,suite.indexOf("\ntest('"))+'\nreturn '+expr)(require,__dirname)
}
const tick=()=>new Promise(r=>setImmediate(r))
const ai=setup('suite-reader','setup')
const cjk=setup('suite-cjk','fixture')
const fixture=setup('library','fixture')
const article=()=>Object.assign({id:3,feedId:2,isRead:false,dateAdded:20,clone(){return {...this}}})
function page(){
  const writes=[],timers=new Map()
  const view=panel(extract(index,'  private clearArticleReadTimer(', '  private async handleArticleDoubleClick(')+
    extract(index,'  private markSingleArticleRead(', '  private viewArticleOnline('),{
    setTimeout:(f,ms)=>{assert.equal(ms,1500);timers.set(1,f);return 1},clearTimeout:id=>timers.delete(id),
    DBHelper:{updateArticleReadStatus:async(...args)=>writes.push(args)}
  })
  Object.assign(view,{isNarrowLayout:true,isLeftOpen:true,activeTabType:'subscription',articles:[article()],
    feedUnreadCounts:{feed_2:2},articleReadTimerId:-1,feedViewToken:1})
  return {view,writes,timers}
}
test('compact RSS tap opens detail and only counts a visible article once',async()=>{
  const {view,writes,timers}=page()
  view.handleArticleClick(3)
  assert.equal(view.isRightOpen,true)
  assert.equal(view.isLeftOpen,false)
  assert.equal(view.rightPaneMode,'detail')
  timers.get(1)()
  await tick()
  assert.equal(view.selectedArticle.isRead,true)
  assert.equal(view.feedUnreadCounts.feed_2,1)
  view.markSingleArticleRead(3)
  await tick()
  assert.equal(view.feedUnreadCounts.feed_2,2)
  assert.deepEqual(writes,[[3,true],[3,false]])
})
for(const change of [{isRightOpen:false},{rssInBackground:true},{selectedArticleId:4},{feedViewToken:2},
  {activeTabType:'library'},{rightPaneMode:'notes'},{articles:[]}]) {
  test('RSS deferred read rejects '+JSON.stringify(change),async()=>{
    const {view,writes,timers}=page()
    view.handleArticleClick(3)
    Object.assign(view,change)
    timers.get(1)()
    await tick()
    assert.deepEqual(writes,[])
  })
}
test('RSS favorites filter precedes pagination and retention honors saved articles',async t=>{
  const {db,DBHelper:d}=fixture(t)
  db.exec("INSERT INTO rss_feeds(url,title) VALUES ('a','first'),('b','second')")
  const add=db.prepare('INSERT INTO rss_articles(feedId,title,guid,isRead,dateAdded) VALUES (?,?,?,?,1)')
  for(let i=1;i<=210;i++)add.run(i===2?2:1,'Title '+i,'guid-'+i,i%2)
  const target=await d.queryArticleById(1)
  assert.equal(target.isFavorite,false)
  await d.favoriteRss(target,true)
  await d.favoriteRss(await d.queryArticleById(2),true)
  assert.deepEqual((await d.queryAllFeedsArticlesPage(0,0,1,2)).map(x=>x.id),[2])
  assert.deepEqual((await d.queryAllFeedsArticlesPage(1,2,1,2)).map(x=>x.id),[1])
  assert.deepEqual((await d.queryArticlesByFeedIdPage(1,0,0,2,1)).map(x=>x.id),[210,208])
  assert.deepEqual((await d.queryArticlesByFeedIdPage(1,0,0,2,2)).map(x=>x.id),[1])
  await d.cleanupExpiredArticles(1,30,3)
  assert.equal((await d.queryArticleById(1)).isFavorite,true)
  assert.equal(await d.queryArticleById(3),null)
  await d.favoriteRss(target,false)
  assert.equal((await d.queryArticleById(1)).isFavorite,false)
  await assert.rejects(d.favoriteRss({...target,dateAdded:2},true),/rss_stale/)
})
test('AI interrupted multi-round chat resumes at the first missing round and waits for fold',async()=>{
  const {p,llm,records}=ai()
  const msgs=[{role:'system',kind:'plan',content:'multiSum:2'},
    {role:'assistant',kind:'round',content:'## One\n\nFirst'}]
  p.restoreFromMessages(msgs)
  assert.ok(p.incomplete)
  const prompts=[]
  Object.assign(llm,{getRoundPrompts:()=>[{title:'One'},{title:'Two'}],
    buildRoundMessages:(a,b,round)=>{prompts.push(round.title);return []},
    buildRoundFoldMessages:()=>[],chatStream:async()=>records.length?'Folded':'Second'})
  await p.resumeRounds()
  assert.deepEqual(prompts,['Two'])
  assert.deepEqual(records.map(x=>x[2]),['round','fold'])
  assert.equal(p.incomplete,false)
  assert.match(p.streamText,/First[\s\S]+Second[\s\S]+Folded/)
  p.restoreFromMessages([...msgs,{role:'assistant',kind:'round',content:'## Two\n\nSecond'}])
  assert.equal(p.incomplete,true)
  p.restoreFromMessages([{...msgs[0],content:'multiConcat:1'},msgs[1]])
  assert.equal(p.incomplete,false)
})
test('aborted follow-up never becomes part of a subsequent prompt',async()=>{
  const {p,calls}=ai()
  p.restoreFromMessages([{role:'assistant',kind:'summary',content:'Done'},
    {role:'user',kind:'followup',content:'orphan'},{role:'user',kind:'followup',content:'valid'},
    {role:'assistant',kind:'followup',content:'answer'}])
  p.input='new question'
  const sending=p.sendFollowUp()
  await tick()
  assert.ok(!calls[0].messages.some(m=>m.content==='orphan'))
  assert.deepEqual(calls[0].messages.slice(-3).map(m=>m.content),['valid','answer','new question'])
  calls[0].resolve('OK')
  await sending
})
test('workspace multi-token matches span fields with or without FTS',async t=>{
  const {DB,add}=cjk(t)
  add.run(6,'Deep Neural Learning','',2020,4,0)
  add.run(7,'Study','Natural Language',2023,5,0)
  for(const fts of [true,false]){
    DB.ftsAvailable=fts
    for(const [q,id] of [['Deep Learning',6],['Natural Study',7]]) {
      assert.deepEqual((await DB.searchWorkspace(q,0,0,0,0,0)).rows.map(r=>r.id),[id])
    }
  }
})

// Reuse the real library SQLite adapter. Supply the platform classes used by the new queries.
const support=read('library.cjs').split("\ntest('")[0]
  .replace("load(source('model/DBHelper'),", "load(source('model/Tag')+'\\n'+source('model/DBHelper'),")
  .replace('RssArticle:class {}','AiChat:class {}, RssArticle:class {}')
const library=Function('require','__dirname',support+';return fixture')(require,__dirname)
function tags(t) {
  const {db,DBHelper:d}=library(t)
  db.exec("INSERT INTO local_articles(title,dateAdded) VALUES ('A',10),('B',20);"+
    "INSERT INTO tags(name) VALUES ('old'),('other');INSERT INTO article_tags(articleId,tagId) VALUES (1,1),(2,1)")
  d.queryAllTags=d.tagChoices
  return {db,d}
}
test('tag creation, shared rename and removal respect the initiating item and concurrent links',async t=>{
  const {db,d}=tags(t)
  const original=await d.tagChoices()
  assert.equal(original[0].count,2)
  const next=original.map(tag=>tag.clone())
  next[0].name='shared'
  next.push(Object.assign(next[0].clone(),{name:'new',id:-1}))
  db.exec('INSERT INTO article_tags(articleId,tagId) VALUES(1,2)')
  const mapping=await d.saveArticleTagSelection(1,10,original,next,[1],[-1])
  assert.equal(mapping.get(-1),3)
  assert.deepEqual(db.prepare('SELECT tagId FROM article_tags WHERE articleId=1 ORDER BY tagId').all().map(x=>x.tagId),[2,3])
  assert.equal(db.prepare('SELECT name FROM tags JOIN article_tags ON tags.id=tagId WHERE articleId=2').get().name,'shared')
  assert.deepEqual(db.prepare('SELECT itemId FROM cloud_sync_events ORDER BY itemId').all().map(e=>e.itemId),[1,2])
  await assert.rejects(d.saveArticleTagSelection(1,10,original,next,[1],[]),/tag_conflict/)
  await assert.rejects(d.saveArticleTagSelection(1,20,original,next,[1],[]),/tag_owner/)
})
test('conflicting tag creation rolls back a preceding rename and unlink',async t=>{
  const {db,d}=tags(t)
  const original=await d.tagChoices()
  const next=original.map(x=>x.clone())
  next[0].name='rename'
  next.push(Object.assign(next[0].clone(),{name:' OTHER ',id:-2}))
  await assert.rejects(d.saveArticleTagSelection(1,10,original,next,[1],[-2]),/tag_conflict/)
  assert.deepEqual((await d.tagChoices()).map(x=>[x.name,x.count]),[['old',2],['other',0]])
})
test('article history excludes empty chats and is deterministic across page boundaries',async t=>{
  const {db,DBHelper:d}=library(t)
  for(let i=1;i<=54;i++){
    db.prepare("INSERT INTO ai_chats(articleId,title,model,createdAt,updatedAt) VALUES (?,'chat','m',1,1)").run(i===53?2:1)
    if(i<54)await d.appendAiMessage(i,'system','plan','multiSum:2')
  }
  db.exec('UPDATE ai_chats SET updatedAt=10')
  assert.equal((await d.articleChatPage(1,0)).length,51)
  assert.deepEqual((await d.articleChatPage(1,50)).map(x=>x.id),[2,1])
  assert.equal((await d.queryLatestAiChatByArticle(1)).id,52)
})
test('late cloud PDF does not steal focus and deleted rows never open',async()=>{
  let resolve
  const wait=new Promise(cb=>resolve=cb),events=[]
  const db={queryLocalArticleById:async id=>({id,title:'paper'+id,link:'url'+id,readStatus:1,deletedAt:id===3?1:0}),
    queryPrimaryAttachment:async()=>null}
  const b=panel(extract(index,'  private async handleLocalArticleDoubleClick(', '  private statusReadRequests:'),{
    DBHelper:db,AppStorage:{get:()=>({})},PreferencesUtil:{isCloudSyncConfigured:()=>true},
    CloudSyncService:{isSyncInProgress:()=>false,ensureItemPdfReady:async a=>a.id===1?wait:'path'},
    hilog:{info(){},warn(){}},DOMAIN:1,TAG:'',TabManager:{openTab:t=>events.push(t)},
    WorkspaceTab:{pdf:id=>id},ReadStatus:{Unread:0},$r:()=>''})
  Object.assign(b,{showToast(){},readableLocalPdf:async()=>false,localDataVersion:0})
  const older=b.handleLocalArticleDoubleClick(1)
  await tick()
  await b.handleLocalArticleDoubleClick(2)
  resolve('path')
  await older
  await b.handleLocalArticleDoubleClick(3)
  assert.deepEqual(events,[2])
})
test('off-page export flushes the current draft and rechecks ownership before presenting',async()=>{
  let row={id:98,title:'old',dateAdded:2}
  const draft={flush:async()=>{row={...row,title:'fresh'};return true}}
  const v=panel(extract(index,'  private async exportCurrent(', '  private exportArticlesCitation('),{
    DBHelper:{queryActiveLiteratureItemById:async()=>row},MetadataDraft:{open:()=>draft},$r:()=>''})
  Object.assign(v,{citationRequest:0,exportIntent:0,showToast(){},localArticles:[]})
  await v.exportCurrent(98)
  assert.equal(v.citationArticles[0].title,'fresh')
  v.showCitationDialog=false
  draft.flush=async()=>{row={...row,dateAdded:3};return true}
  await v.exportCurrent(98)
  assert.equal(v.showCitationDialog,false)
})
test('recently read order is stable when page data differs from creation order',()=>{
  const list=src('components/LocalArticleTable')
  const v=panel(extract(list,'  private restoreOrder()', '  private firstVisible:')+extract(list,'  private updateDisplayedArticles()', '  @Builder'))
  Object.assign(v,{articles:[{id:1,dateAdded:10,lastReadTime:80},{id:2,dateAdded:50,lastReadTime:60}],
    recentlyRead:true,initialYearOrder:-4,databaseTitleOrder:false,searchQuery:'',articleSource:{reloadData(){}}})
  v.restoreOrder()
  assert.deepEqual(v.displayedArticles.map(x=>x.id),[1,2])
})

test('a failed AI history write cannot leave a misleading later completion marker',async()=>{
  const {p,db}=ai()
  let attempts=0
  db.appendAiMessage=async()=>{ attempts++;throw Error('disk full') }
  await p.persistMessage('assistant','round','part',null)
  await p.persistMessage('assistant','fold','full',null)
  assert.ok(p.historyWriteFailed)
  assert.equal(attempts,1)
})
for(const [device,width,expanded] of [['phone',360,false],['tablet',800,false],['PC',1440,false],['fold',760,true]]) {
  test(device+' RSS leaves the story readable with navigation and detail open',()=>{
    const view=panel(extract(index,'  private drawerWidth()', '  @Builder'))
    Object.assign(view,{activeTabType:'subscription',contentAreaWidth:width,fold:{expanded},
      rightWidth:370,leftWidth:265,isRightOpen:true,isLeftOpen:true,isNarrowLayout:width<640})
    if(width<640){
      assert.ok(view.detailFloats())
      assert.equal(view.detailDrawerWidth(),width)
    } else {
      assert.equal(view.detailFloats(),false)
      assert.ok(width-view.inspectorWidth()-(view.navigationVisible()?view.leftWidth:0)>=320)
      if(expanded)assert.equal(view.inspectorWidth(),width/2)
    }
  })
}
