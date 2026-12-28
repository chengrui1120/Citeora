'use strict'
const test = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes: strip} = require('node:module')
const read = path => readFileSync(join(__dirname,path),'utf8').replaceAll('\r','')
const app = file => read('../../entry/src/main/ets/'+file+'.ets')
const index = app('pages/Index')
const tick = () => new Promise(setImmediate)
function fragment(s,a,b){
  const i=s.indexOf(a),j=s.indexOf(b,i+1)
  assert.ok(j>i&&i>=0,a)
  return s.slice(i,j)
}
const fixture=Function('require','__dirname',
  read('library.cjs').split("\ntest('")[0].replace('RssArticle:class {}','AiChat:class {},RssArticle:class {}')+
  ';return fixture')(require,__dirname)
const ai=Function('require','__dirname',read('suite-reader.cjs').split("\ntest('")[0]+';return setup')(require,__dirname)
function panel(code,env={}){
  return Function(...Object.keys(env),strip('class Panel {'+code+'}')+';return new Panel()')(...Object.values(env))
}
function history(db) {
  const source=app('components/AiHistoryDialog')
  return Object.assign(panel(fragment(source,'  aboutToAppear():','  private messageKindLabel('),
    {DBHelper:db,hilog:{warn(){},error(){}},TAG:'',DOMAIN:0}),
    {transcriptRequest:0,listRequest:0,closed:false,expandedChatId:-1,expandedMessages:[],onClosed(){}})
}
test('AI global history keeps the most recent click, collapse and close even when reads finish out of order',async()=>{
  const pending=new Map()
  const p=history({queryAiMessages:id=>new Promise(done=>pending.set(id,done))})
  const a=p.toggleExpand(1),b=p.toggleExpand(2)
  pending.get(2)([{kind:'plan'},{kind:'summary',content:'B'}])
  await b
  pending.get(1)([{kind:'summary',content:'A'}])
  await a
  assert.equal(p.expandedChatId,2)
  assert.deepEqual(p.expandedMessages.map(m=>m.content),['B'])
  const c=p.toggleExpand(3)
  await p.toggleExpand(3)
  pending.get(3)([{kind:'summary',content:'C'}])
  await c
  assert.equal(p.expandedChatId,-1)
  assert.deepEqual(p.expandedMessages,[])
  const d=p.toggleExpand(4)
  p.aboutToDisappear()
  pending.get(4)([{kind:'summary',content:'D'}])
  await d
  assert.deepEqual(p.expandedMessages,[])
})
for (const clear of [true,false]) test('AI global history rejects late results after '+(clear?'clear':'delete'),async()=>{
  const before=Promise.withResolvers(),body=Promise.withResolvers()
  let first=true
  const p=history({queryAiMessages:()=>body.promise,queryAiMessageCounts:async()=>new Map(),
    queryAiChats:async()=>{if(first){first=false;return before.promise}return []},
    clearAiChats:async()=>{},deleteAiChat:async()=>{}})
  const list=p.reload(),pending=p.toggleExpand(1)
  if(clear) await p.clearAll()
  else await p.deleteOne(1)
  before.resolve([{id:1}])
  body.resolve([{kind:'summary',content:'deleted'}])
  await Promise.all([list,pending])
  assert.equal(p.expandedChatId,-1)
  assert.deepEqual(p.rows,[])
  assert.deepEqual(p.expandedMessages,[])
})
test('AI history excludes hidden plans from counts and rejects responses after deletion',async t=>{
  const {db,DBHelper:d}=fixture(t)
  for(const clear of [false,true]){
    const id=await d.insertAiChat(1,'paper','model','pdf:a')
    await d.appendAiMessage(id,'system','plan','multiSum:1')
    await d.appendAiMessage(id,'assistant','round','done')
    assert.equal((await d.queryAiMessageCounts()).get(id),1)
    if(clear)await d.clearAiChats()
    else await d.deleteAiChat(id)
    await assert.rejects(d.appendAiMessage(id,'assistant','followup','late'),/会话已删除/)
    assert.equal(db.prepare('SELECT COUNT(*) AS n FROM ai_messages').get().n,0)
  }
})
test('AI history stays with its primary attachment even after switching away and back', async t=>{
  const {db,DBHelper:d}=fixture(t)
  db.exec("INSERT INTO local_articles(title) VALUES ('paper')")
  let active='a'
  d.queryPrimaryAttachment=async()=>({id:active})
  const source=await d.aiSourceId(1)
  const id=await d.insertAiChat(1,'paper','model',source)
  await d.appendAiMessage(id,'assistant','summary','old')
  active='b'
  const next=await d.aiSourceId(1)
  assert.notEqual(next,source)
  assert.equal(await d.queryLatestAiChatByArticle(1,next),null)
  const id2=await d.insertAiChat(1,'paper','model')
  await d.appendAiMessage(id2,'assistant','summary','new')
  assert.equal((await d.queryLatestAiChatByArticle(1,next)).id,id2)
  active='a'
  assert.equal((await d.queryLatestAiChatByArticle(1,await d.aiSourceId(1))).id,id)
  assert.deepEqual((await d.articleChatPage(1,0)).map(c=>c.sourceId),[next,source])
})
test('AI old transcript, unknown source, or replacement during follow-up cannot hit service',async()=>{
  const {p,db,calls}=ai()
  p.sourceId='pdf:a'
  db.aiSourceId=async()=>'pdf:b'
  for (const id of ['pdf:b','','pdf:a']) {
    p.activeSource=id
    await p.sendFollowUp()
    assert.equal(calls.length,0)
  }
  assert.equal(p.stale,true)
})
for(const failure of ['stop','error','empty'])test('AI retry keeps the full paper after '+failure,async()=>{
  const {p,calls,AiSourcePages}=ai()
  p.pages=new AiSourcePages('x'.repeat(6000)+'TAIL')
  const sent=p.sendFollowUp()
  if(failure==='stop')p.stopStreaming()
  if(failure==='error')calls[0].resolve(Promise.reject(new Error('offline')))
  else calls[0].resolve(failure==='empty'?'':'partial')
  await sent
  assert.equal(p.followUpCount,0)
  p.input='retry'
  const retried=p.sendFollowUp()
  assert.match(calls[1].messages[1].content,/TAIL/)
  calls[1].resolve('complete')
  await retried
  assert.equal(p.followUpCount,1)
})
for(const kind of ['prompt','order','headings'])test('AI multi-round resume rejects changed '+kind,async()=>{
  const {p,llm,calls}=ai()
  const rounds=[{title:'First',prompt:'prompt:1'},{title:'Second',prompt:'prompt:2'}]
  p.restoreFromMessages([{kind:'plan',content:'multiConcat:2:'+JSON.stringify(rounds)},
    {role:'assistant',kind:'round',content:kind==='headings'?'## Other\n\n## First\n\ntext':'## First\n\ntext'}])
  if(kind==='prompt')rounds[1].prompt='other'
  if(kind==='order')rounds.reverse()
  llm.getRoundPrompts=()=>rounds
  await p.resumeRounds()
  assert.match(p.errorMsg,/轮次设置/)
  assert.equal(calls.length,0)
})
test('short AI window collapses fixed secondary controls, keeps split when room returns',()=>{
  const {p}=ai()
  for(const [width,height,split,short] of [[345,630,false,false],[704,200,false,true],[880,570,true,false],[760,660,true,false]]) {
    p.panelWidth=width;p.panelHeight=height
    assert.equal(p.shortWindow(),short)
    assert.equal(p.split(),split)
  }
})
test('accepted draft with failed cleanup is not restored, and unrelated success does not clear its error',async()=>{
  const {PdfTranslationPolicy:d}=ai()
  const a=d.draftKey(1,'v1',{anchorKey:'A',text:'first',selectionPage:1})
  const b=d.draftKey(1,'v1',{anchorKey:'B',text:'second',selectionPage:1})
  const db=new Map()
  let fails=true
  d.persist=async(id,key,payload)=>{
    if(fails && !payload)throw Error('busy')
    if(payload)db.set(key,payload);else db.delete(key)
  }
  d.retain(a,'kept','#eee',true)
  await tick()
  assert.equal(await d.accepted(a,'kept'),false)
  const stale=new Map(db)
  d.retain(b,'second','#000',true);await tick()
  d.restore(stale)
  assert.equal(d.draft(a),undefined)
  assert.equal(d.failedFor(a),true)
  assert.equal(d.failedFor(b),false)
  fails=false
  d.retry();await tick()
  assert.equal(db.has(a),false)
  assert.equal(db.has(b),true)
  d.restore(stale)
  assert.equal(d.draft(a),undefined)
})
test('a failed deletion never retries over a new draft for the same selection',async()=>{
  const {PdfTranslationPolicy:d}=ai()
  const key=d.draftKey(1,'v1',{anchorKey:'A',text:'first',selectionPage:1})
  let disk, failed=false
  d.persist=async(id,key,payload)=>{
    if(!payload&&!failed){failed=true;throw Error('busy')}
    disk=payload
  }
  d.retain(key,'first','#fff',true)
  await tick()
  d.changed=()=>{
    if(failed){
      d.changed=undefined
      d.retain(key,'second','#ccc',false)
    }
  }
  assert.equal(await d.accepted(key,'first'),true)
  await tick()
  assert.equal(JSON.parse(disk).text,'second')
  assert.equal(d.failedFor(key),false)
})
test('RSS back dismisses the foreground drawer without closing a docked tablet detail',()=>{
  const view=panel(fragment(index,'  onBackPress():','  private exportArticlesCitation('),{AppStorage:{get:()=>false}})
  Object.assign(view,{isNarrowLayout:false,isLeftOpen:true,rssDrawer:true,topDrawerSide:'left',isRightOpen:true,
    activeTabType:'subscription',detailFloats:()=>false})
  assert.equal(view.onBackPress(),true)
  assert.equal(view.isLeftOpen,false)
  assert.equal(view.isRightOpen,true)
  assert.equal(view.onBackPress(),false)
})
for(const [width,left,fold] of [[360,260,false],[650,260,false],[720,350,false],[1000,260,false],[1024,260,true]]) {
  test('RSS menu opens the drawer on first attempt at '+width+' vp',()=>{
    const view=panel(fragment(index,'  private drawerWidth()', '  @Builder'))
    Object.assign(view,{activeTabType:'subscription',contentAreaWidth:width,fold:{expanded:fold},
      rightWidth:320,leftWidth:left,isRightOpen:true,isLeftOpen:false,isNarrowLayout:width<left+410})
    view.openNavigation()
    assert.ok(view.navigationVisible()&&view.navigationFloats()&&view.isRightOpen)
    assert.equal(view.topDrawerSide,'left')
    view.openNavigation()
    assert.equal(view.navigationVisible(),false)
  })
}
for(const key of ['showSettings','showCloudSync','rssCloudBlock','rssTransferBlock','rssDrawer','rssReadPanel']) {
 test('RSS automatic read pauses behind '+key+' and resumes only after a fresh full delay',async()=>{
    let delayed
    const writes=[]
    const view=panel(fragment(index,'  private clearArticleReadTimer(', '  private async handleArticleDoubleClick('),{
      DBHelper:{updateArticleReadStatus:async(...args)=>writes.push(args)},
      setTimeout:(f,ms)=>{assert.equal(ms,1500);delayed=f;return 1},clearTimeout:()=>{}})
    Object.assign(view,{isNarrowLayout:true,isLeftOpen:false,activeTabType:'subscription',
      articles:[{id:1,dateAdded:3,feedId:2,isRead:false,clone(){return {...this}}}],feedViewToken:1,
      feedUnreadCounts:{feed_2:1},articleReadTimerId:-1})
    view.handleArticleClick(1)
    view[key]=true;view.rssVisibilityChanged();delayed();await tick()
    assert.deepEqual(writes,[])
    view[key]=false;view.rssVisibilityChanged();delayed();await tick()
    assert.deepEqual(writes,[[1,true]])
 })
}
function feed(t,n=3){
  const f=fixture(t)
  f.db.exec("INSERT INTO rss_feeds(url,title) VALUES ('first','One'),('second','Two')")
  const add=f.db.prepare("INSERT INTO rss_articles(feedId,dateAdded,guid,title,doi,link) VALUES (?,?,?,?,?,?)")
  for(let i=1;i<=n;i++)add.run(i%2+1,i,'item'+i,'Title '+i,i===1?'10.1234/a':'','https://test/'+i)
  return f
}
test('RSS favorites do not mark hidden rows, and undo preserves later decisions',async t=>{
  const {db,DBHelper:d}=feed(t)
  await d.favoriteRss(await d.queryArticleById(1),true)
  assert.deepEqual(await d.rssCounts(0),[3,3,1])
  const plan=await d.rssReadStamps()
  const receipt=await d.applyRssReadSelection(plan,true,true)
  assert.deepEqual(receipt.map(r=>r.id),[1])
  assert.deepEqual(await d.rssCounts(0),[3,2,1])
  await d.updateArticleReadStatus(1,false)
  await d.updateArticleReadStatus(1,true)
  assert.equal((await d.applyRssReadSelection(receipt,false)).length,0)
  assert.equal((await d.queryArticleById(1)).isRead,true)
  db.exec("INSERT INTO local_articles(title,doi,link) VALUES ('x','https://doi.org/10.1234/A',''),('y','','https://test/2')")
  const page=await d.queryAllFeedsArticlesPage(0,0,10)
  assert.deepEqual(page.map(r=>r.inLibrary),[false,true,true])
  assert.deepEqual(page.map(r=>r.feedTitle),['Two','One','Two'])
})
test('RSS apply and undo are atomic across pages, skip altered identities and later arrivals',async t=>{
  const {db,DBHelper:d}=feed(t,760)
  const snapshots=await d.rssReadStamps()
  db.exec("UPDATE rss_articles SET dateAdded=70000 WHERE id=1; INSERT INTO rss_articles(feedId,dateAdded) VALUES (1,999)")
  const receipt=await d.applyRssReadSelection(snapshots,true)
  assert.equal(receipt.length,759)
  assert.deepEqual(await d.rssCounts(0),[761,2,0])
  assert.equal((await d.applyRssReadSelection(receipt,false)).length,759)
  assert.deepEqual(await d.rssCounts(0),[761,761,0])
})
test('RSS reload rebuilds through the saved scroll position instead of cutting back to page one',async t=>{
  const {page}=feed(t,550)
  Object.assign(page,{selectedFeedId:0,activeTabType:'subscription',rssFilter:1,rssLoadToken:0,rssAnchor:509})
  await page.loadAggregateArticles()
  assert.equal(page.articles[509].id,41)
  assert.equal(page.rssHasMore,false)
})
test('AI saves, appends and batch replacement guard the document within the note transaction',async t=>{
  const {db,DBHelper:d}=fixture(t)
  db.exec("INSERT INTO local_articles(title) VALUES ('paper')")
  db.exec("ALTER TABLE notes ADD COLUMN type TEXT DEFAULT 'item'")
  let id='a'
  d.queryPrimaryAttachment=async()=>({id})
  const generated=v=>'<!--AI-META:{"sourceId":"pdf:'+v+'","time":1}-->\n## AI 总结\n'+v
  const first=await d.insertNote(1,generated('a'),0,0,'item',true,'pdf:a')
  id='b'
  const old={id:first,articleId:1,content:'wrong revision',type:'item'}
  await assert.rejects(d.updateNote(old,[],generated('a'),'pdf:a'),/版本/)
  await assert.rejects(d.appendToItemNote(1,generated('a'),'pdf:a'),/版本/)
  await assert.rejects(d.insertNote(1,generated('a'),0,0,'item',true,'pdf:a'),/版本/)
  await d.appendToItemNote(1,generated('b'),'pdf:b')
  const notes=db.prepare('SELECT content FROM notes ORDER BY id').all().map(r=>r.content)
  assert.deepEqual(notes,[generated('a'),generated('b')])
  id='a'
  await d.appendToItemNote(1,generated('a'),'pdf:a')
  assert.deepEqual(db.prepare('SELECT content FROM notes ORDER BY id').all().map(r=>r.content),
    [generated('a')+'\n\n'+generated('a'),generated('b')])
})
test('RSS reading-scope preview defaults to the active favorite filter across feeds',()=>{
  const p=panel(fragment(app('components/RssReadPanel'),'  private targets(', '  private async confirm('))
  Object.assign(p,{feedId:0,currentFeed:2,filter:2,snapshot:[{feedId:2,id:1,favorite:true},
    {feedId:1,id:2,favorite:true},{feedId:2,id:3,favorite:false}]})
  assert.deepEqual(p.targets(0).map(r=>r.id),[1,2])
  assert.deepEqual(p.targets(1).map(r=>r.id),[1,3])
  assert.deepEqual(p.targets(2).map(r=>r.id),[1,2,3])
  p.feedId=1
  assert.deepEqual(p.targets(0).map(r=>r.id),[2])
})
test('canonicalized RSS imports remain linked in detail, list, and concurrent fallback, but not after owner changes',async t=>{
  const {db,DBHelper:d}=feed(t)
  db.exec("INSERT INTO local_articles(title,doi,link,dateAdded) VALUES ('paper','10.1234/other','https://doi.org/10.1234/other',20)")
  const row=await d.queryArticleById(2)
  await d.rememberRssImport(row,1)
  assert.equal(await d.rssLinkOwner(row),1)
  assert.equal((await d.queryAllFeedsArticlesPage(0,0,10)).find(r=>r.id===2).inLibrary,true)
  assert.equal((await d.queryArticlesByFeedIdPage(1,0,0,10))[0].inLibrary,true)
  assert.equal(await d.insertLocalArticle({doi:'',link:row.link},true,row),1)
  for (const change of ["deletedAt=5","dateAdded=21"]) {
    db.exec("UPDATE local_articles SET "+change)
    assert.equal((await d.queryArticleById(2)).inLibrary,false)
    assert.equal(await d.rssLinkOwner(row),0)
    db.exec("UPDATE local_articles SET deletedAt=0,dateAdded=20")
  }
  db.exec("UPDATE rss_articles SET dateAdded=33 WHERE id=2")
  await d.rememberRssImport(row,1)
  const next=await d.queryArticleById(2)
  assert.equal(next.inLibrary,false)
  assert.equal(await d.rssLinkOwner(next),0)
})
for(const status of ['duplicate','success'])test('RSS '+status+' receipt keeps classification after redirect and reload',async t=>{
  const {db,DBHelper:d}=feed(t)
  db.exec("INSERT INTO local_articles(title,link,dateAdded) VALUES ('paper','https://test/canonical',41)")
  const source=app('components/ArticleDetail')
  const detail=panel(fragment(source,'  private async refreshLibrary()', '  private openClassification(')+
    fragment(source,'  private async addToLibrary(', '  build()'),{
      DBHelper:d,AppStorage:{get:()=>({}),setOrCreate(){}},I18nUtil:{getString:()=>''},$r:()=>({}),
      SmartImportResult:class{},SmartImportService:{smartImport:async()=>({articleId:1,status})},
      ImportCollectionIndex:class{get(){return {path:'Papers / A'}}}
    })
  d.queryCollectionIdsByArticleId=async id=>{assert.equal(id,1);return [9]}
  d.queryAllCollections=async()=>[]
  Object.assign(detail,{article:await d.queryArticleById(2),libraryCheck:0,showToast(){},onImported(){}})
  await detail.addToLibrary()
  detail.article=await d.queryArticleById(2)
  await detail.refreshLibrary()
  assert.equal(detail.inLibrary,true)
  assert.equal(detail.libraryId,1)
  assert.equal(detail.libraryPaths,'Papers / A')
})
test('metadata-only RSS fallback reuses the matching DOI under the writer transaction',async t=>{
  const {db,DBHelper:d}=feed(t)
  db.exec("INSERT INTO local_articles(title,doi) VALUES ('existing','10.1234/A')")
  d.queryLiteratureItemByDoi=async doi=>db.prepare('SELECT id FROM local_articles WHERE lower(doi)=lower(?)').get(doi)
  d.insertLiteratureUnlocked=async()=>{throw Error('duplicate insertion')}
  assert.equal(await d.insertLocalArticle({doi:'10.1234/a',link:''},true),1)
  assert.equal(db.prepare('SELECT count(*) n FROM local_articles').get().n,1)
})
