'use strict'
// Wire the same storage notifications delivered by a committed cloud merge
// to the real RSS handlers and SQLite cache. Hold only the HTTP response.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const fixture=readFileSync(join(__dirname,'rss-retention-refresh.cjs'),'utf8').replaceAll('\r','')
const {setup,day,now,paper,names,tick,code,cut,load,hilog}=Function('require','__dirname',
  fixture.slice(0,fixture.indexOf("\ntest('"))+'\nreturn {setup,day,now,paper,names,tick,code,cut,load,hilog}')(require,__dirname)
function workspace(t) {
  const f=setup(t)
  const {page,db,d,RssParser}=f
  const src=code('pages/Index')
  const contexts=[],calls=[],signals=[],labels=[]
  const TabManager={getPdfTabs:()=>[],getCurrentContext:()=>({id:'feed_'+page.selectedFeedId,type:'feed'}),
    updateTabLabel:(id,label)=>labels.push([id,label]),
    setContext:(tab,keep)=>contexts.push([tab.type,keep])}
  const PreferencesUtil={setSelectedNodeId(){}}
  const WorkspaceTab={subscription:()=>({id:'subscriptions',type:'subscription'})}
  const methods=[
    cut(src,'  private onLocalDataVersionChanged(', '  private async onBibKeyVersionChanged('),
    cut(src,'  private onFeedDataVersionChanged(', '  private async loadFeedData('),
    cut(src,'  private async autoRefresh(', '  private get isLibraryView('),
    cut(src,'  private finishFeedChanges(', '  private onOpenAddFeedDialog(')
  ]
  const reactions=load('class Page {\n'+methods.join('\n')+'\n}',
    {DBHelper:d,RssParser,hilog,DOMAIN:0,TAG:'',TabManager,WorkspaceTab,PreferencesUtil},'Page.prototype')
  for(const k of Object.getOwnPropertyNames(reactions))if(k!=='constructor')page[k]=reactions[k]
  Object.assign(page,{localDataVersion:0,selectedLocalArticleId:0,activeTabId:'feed_1',rssRefreshStarted:true,
    bumpSelectedNodeVersion(){},loadLocalArticles(){},isLoadingArticles:false,feedCount:1})
  let version=1
  Object.defineProperty(page,'feedDataVersion',{get:()=>version,set:v=>{
    signals.push(v);version=v;page.onFeedDataVersionChanged()
  }})
  const broadcast=()=>{
    page.localDataVersion++
    page.onLocalDataVersionChanged()
    page.feedDataVersion++
  }
  RssParser.prototype.fetchFeed=async url=>{calls.push(url);return{articles:[paper('new-'+url)],etag:'latest',lastModified:''}}
  return {...f,contexts,calls,signals,broadcast,labels}
}
for (const overview of [true,false])test('one row query when both library and feed versions change, aggregate='+overview,async t=>{
  const {page,d,db,add,broadcast,calls}=workspace(t)
  add('old',now-day,null)
  if(overview)Object.assign(page,{activeTabType:'subscription',selectedFeedId:0,activeTabId:'subscriptions'})
  const name=overview?'queryAllFeedsArticlesPage':'queryArticlesByFeedIdPage'
  const query=d[name].bind(d)
  let loads=0
  d[name]=(...args)=>{loads++;return query(...args)}
  db.exec("UPDATE rss_articles SET isRead=1, readModifiedAt="+now)
  broadcast()
  await tick()
  assert.equal(loads,1)
  assert.deepEqual(calls,[])
  assert.equal(page.articles[0].isRead,true)
  page.localDataVersion++
  page.onLocalDataVersionChanged()
  await tick()
  assert.equal(loads,2,'standalone local change still refreshes in-library status')
})
test('cloud-added sources immediately fetch only uninitialized enabled feeds, keeping existing reads',async t=>{
  const {page,d,db,add,broadcast,calls}=workspace(t)
  add('cached',now-2*day,null)
  db.exec('UPDATE rss_feeds SET refreshIntervalMinutes=60,lastSyncTime='+(now-2*day))
  Object.assign(page,{activeTabType:'subscription',selectedFeedId:0,activeTabId:'subscriptions'})
  await d.commitArchiveSubscriptions([{url:'https://example.org/rss',title:'Remote',refreshIntervalMinutes:5,
    readRetentionDays:3,unreadRetentionDays:30}],[],[],new Map(),[])
  db.exec("INSERT INTO rss_feeds(url,title,refreshIntervalMinutes) VALUES('disabled','Disabled',0)")
  broadcast()
  await tick()
  assert.deepEqual(calls,['https://example.org/rss'])
  assert.deepEqual(names(db),['cached','new-https://example.org/rss'])
  assert.deepEqual(page.articles.map(r=>r.guid),['new-https://example.org/rss','cached'])
  broadcast()
  await tick()
  assert.equal(calls.length,1)
})
for(const behindPdf of [false,true])test('a removed source falls back to overview and preserves an active PDF, behindPdf='+behindPdf,async t=>{
  const {db,page,broadcast,contexts,calls}=workspace(t)
  if(behindPdf)Object.assign(page,{activeTabType:'pdf',activeTabId:'pdf_7',isRightOpen:true})
  db.exec('DELETE FROM rss_feeds WHERE id=1')
  broadcast()
  await tick()
  assert.deepEqual(contexts,[['subscription',true]])
  assert.deepEqual(calls,[])
  if(behindPdf){
    assert.equal(page.activeTabId,'pdf_7')
    assert.equal(page.selectedFeedId,0)
    assert.equal(page.isRightOpen,true)
  }
  assert.equal(page.feedDataVersion,2,'receiving a removal does not republish the same version')
})
test('switching cached feeds does not wait for a slow source or force a third, unselected source',async t=>{
  const {db,page,add,calls,RssParser}=workspace(t)
  db.exec("INSERT INTO rss_feeds(id,url,title) VALUES(2,'two','Two'),(3,'three','Three');UPDATE rss_feeds SET refreshIntervalMinutes=5")
  for(const i of [1,2,3])add('old-'+i,now-2*day,null,i)
  const gate=Promise.withResolvers()
  RssParser.prototype.fetchFeed=async url=>{
    calls.push(url)
    if(url==='feed')await gate.promise
    return {articles:[paper('fresh-'+url)],etag:'latest',lastModified:''}
  }
  const first=page.autoRefresh(true,1)
  await tick()
  page.selectedFeedId=2
  await page.loadFeedData(2)
  await tick()
  const visible=page.articles.map(r=>r.guid)
  const started=calls.slice()
  gate.resolve()
  await first
  await tick()
  assert.deepEqual(started,['feed','two'])
  assert.deepEqual(calls,['feed','two'])
  assert.deepEqual(visible,['fresh-two','old-2'])
})
test('opening a queued fourth feed during a busy timer pass downloads once and never waits for it',async t=>{
  const {db,page,add,calls,RssParser}=workspace(t)
  db.exec("INSERT INTO rss_feeds(id,url,title) VALUES(2,'two','Two'),(3,'three','Three'),(4,'four','Four');UPDATE rss_feeds SET refreshIntervalMinutes=5")
  for(const i of [1,2,3,4])add('old-'+i,now-2*day,null,i)
  const gate=Promise.withResolvers()
  RssParser.prototype.fetchFeed=async url=>{
    calls.push(url)
    if(url!=='four')await gate.promise
    return {articles:[paper('fresh-'+url)],etag:'latest',lastModified:''}
  }
  const timer=page.autoRefresh()
  await tick()
  page.selectedFeedId=4
  await page.loadFeedData(4)
  await tick()
  const visible=page.articles.map(r=>r.guid)
  gate.resolve()
  await timer
  await tick()
  assert.deepEqual(visible,['fresh-four','old-4'])
  assert.deepEqual(calls,['feed','two','three','four'])
})

test('a merge and repeated selection during a failed download do not multiply retries or clear a cached feed',async t=>{
  const {db,page,add,calls,broadcast,RssParser}=workspace(t)
  db.exec('UPDATE rss_feeds SET refreshIntervalMinutes=15')
  add('unread',now-day,null)
  await page.loadArticles(1)
  const gate=Promise.withResolvers()
  RssParser.prototype.fetchFeed=async url=>{calls.push(url);await gate.promise;throw Error('offline')}
  const active=page.autoRefresh()
  await tick()
  broadcast()
  page.autoRefresh(true,1)
  page.autoRefresh(true,1)
  await tick()
  gate.resolve()
  await active
  await tick()
  assert.equal(page.rssFailCount.get(1),1)
  assert.equal(page.rssRetryNotBefore.get(1), now+120000)
  assert.deepEqual(calls,['feed'])
  assert.deepEqual(page.articles.map(r=>r.guid),['unread'])
})
test('a new remote read already past the retention period expires even with no network refresh',async t=>{
  const {db,page,add,calls,broadcast}=workspace(t)
  add('old',now-5*day,null)
  add('keep',now-4*day,null)
  db.exec("UPDATE rss_feeds SET readRetentionDays=1;UPDATE rss_articles SET isRead=1,readModifiedAt="+(now-day)+" WHERE guid='old'")
  broadcast()
  await tick()
  assert.deepEqual(calls,[])
  assert.deepEqual(names(db),['keep'])
  assert.deepEqual(page.articles.map(r=>r.guid),['keep'])
})
