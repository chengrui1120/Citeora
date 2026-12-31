'use strict'
// Execute the dialog event handlers with a test clock. Use the same SQLite
// adapter as the library suite for end-to-end commits, without a live feed.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const read = file => readFileSync(join(__dirname, file), 'utf8').replaceAll('\r', '')
const suite = read('library.cjs')
const cut = (s, start, end) => {
  const a = s.indexOf(start), b = s.indexOf(end, a + start.length)
  assert.ok(a >= 0 && b > a, start)
  return s.slice(a, b)
}
const { load, source, rssSyncPage } = Function('require', '__dirname',
  suite.slice(0, suite.indexOf("\ntest('")) + cut(suite, '\nfunction rssSyncPage(', '\nfunction rssSyncResponse(') +
  '\nreturn {load,source,rssSyncPage}')(require, __dirname)
const code = file => source(file).replaceAll('\r', '')
const dialog = code('components/FeedManagerDialog')
const page = code('pages/Index')
const tree = code('components/CollectionTree')
const validFeedAddress = load(source('utils/FeedAddress'), { url: {URL: {parseURL: s => new URL(s)}} }, 'validFeedAddress')
const RssFeed = load(source('model/RssFeed'), {}, 'RssFeed')
const RssArticle = load(source('model/RssArticle').replace('@Observed',''), {}, 'RssArticle')
const model = load(source('model/FeedManagement').replaceAll('@Observed',''), {RssFeed, validFeedAddress},
  '({FeedDraft,FeedManagementPlan,FeedOrder})')
const Field = { None: 0, Frequency: 1, Position: 2, Unread: 3, Read: 4 }
const event = (dy, dx=0) => ({offsetY:dy, offsetX:dx, fingerList:[{localY:34+dy}]})
const ids = rows => rows.map(r=>r.id)
const feeds = n => Array.from({length:n},(_,i)=>Object.assign(new RssFeed(),
  {id:i+1,title:'Feed '+(i+1),url:'https://example.test/'+(i+1)}))

class Scroller {
  y=0
  bottom=2000
  currentOffset(){ return {yOffset:this.y} }
  scrollBy(x,dy){ this.y=Math.max(0,Math.min(this.bottom,this.y+dy)) }
  scrollTo({yOffset}){ this.y=yOffset }
  scrollEdge(){ this.y=0 }
  isAtEnd(){ return this.y===this.bottom }
}
function make(db, parser, desktop=false) {
  const timers=new Map(), waits=[], closed=[], commits=[], notices=[]
  const ui={desktop,body:desktop?14:15,control:desktop?36:44}
  const env={...model,Field,Scroller,RssFeed,DBHelper:db,RssParser:parser,Edge:{Top:0},
    PreferencesUtil:{isAppLanguageZh:()=>true},$r:x=>x,
    setTimeout:f=>waits.push(f),setInterval:f=>{timers.set(1,f);return 1},clearInterval:id=>timers.delete(id)}
  const body=cut(dialog,'  @State rows:','  @Builder\n  private heading(').replaceAll('@State ','')
  const Manager=load(cut(dialog,'function frequency(', 'enum Field')+'class Manager {\n'+body+'\n}',env,'Manager')
  const m=Object.assign(new Manager(),{ui,controller:{close:()=>closed.push(1)},
    onSaved:(plan,id)=>commits.push([plan,id]),getUIContext:()=>({
      getPromptAction:()=>({showDialog:async opts=>{notices.push(opts);return {index:1}}}),
      getFocusController:()=>({requestFocus(){}})
    })})
  return {m,closed,commits,timers,notices,flush(){while(waits.length)waits.shift()()}}
}
function sql(t){
  const {db,DBHelper:d,RssParser:parser}=rssSyncPage(t)
  db.exec("update rss_feeds set url='https://example.test/'||id,title='Feed '||id")
  const downloads=[]
  parser.prototype.fetchSubscription=async url=>{
    downloads.push(url)
    return {feedTitle:'From feed',feedDescription:'Description',feedLink:'https://example.test/',etag:'http-tag',
      lastModified:'',articles:[Object.assign(new RssArticle(),{title:'Article',guid:'new-1'})]}
  }
  return {...make(d,parser),db,d,parser,downloads}
}

test('phone fields survive navigation and a long reorder, saving one mixed plan to SQLite',async t=>{
  const {m,d,db,closed,downloads,commits}=sql(t)
  m.initialId=()=>2
  await m.load()
  assert.equal(m.active.id,2)
  assert.equal(m.changed(),false)
  m.choose(m.rows[1])
  m.active.title='  Signals  '
  m.pick(Field.Frequency,125)
  m.pick(Field.Read,365)
  m.back()
  assert.equal(m.editing,false)
  m.choose(m.rows[0])
  m.pick(Field.Unread,17)
  m.back()
  m.add()
  m.active.url='https://example.test/four'
  m.pick(Field.Position,1)
  m.back()
  assert.deepEqual(ids(m.rows),[-1,1,2,3])
  m.choose(m.rows[2])
  assert.equal(m.active.title,'  Signals  ')
  m.back()
  assert.equal((await d.queryAllFeeds())[1].title,'Feed 2')
  await Promise.all([m.save(),m.save()])
  assert.equal(commits.length,1)
  assert.equal(closed.length,1)
  assert.deepEqual(downloads,['https://example.test/four'])
  const saved=await d.queryAllFeeds(true)
  assert.deepEqual(ids(saved),[4,1,2,3])
  assert.deepEqual([saved[0].title,saved[1].unreadRetentionDays,saved[2].title,saved[2].refreshIntervalMinutes,
    saved[2].readRetentionDays],['From feed',17,'Signals',125,365])
  assert.ok(db.prepare('select contentFingerprint from rss_articles where feedId=4').get().contentFingerprint)
})

test('new and changed URLs must validate before any cache can be replaced',async t=>{
  const {m,db,downloads,notices,closed,d,parser}=sql(t)
  db.exec("insert into rss_articles(feedId,title,isRead) values(2,'Local',1)")
  await m.load()
  m.choose(m.rows[1])
  for (const url of ['http://','javascript:bad','https://wrong host','  https://example.test/1 ']){
    m.active.url=url
    m.back()
    await m.save()
    assert.equal(m.active.id,2)
    assert.equal(m.editing,true)
    assert.ok(m.error)
  }
  assert.deepEqual(downloads,[])
  assert.equal(notices.length,0)
  m.active.url='https://example.test/replaced'
  const fetch=parser.prototype.fetchSubscription
  parser.prototype.fetchSubscription=async()=>{throw Error('bad response')}
  await m.save()
  assert.equal(notices.length,1)
  assert.equal(closed.length,0)
  assert.match(m.error,/RSS/)
  assert.equal(m.active.url,'https://example.test/replaced')
  assert.equal(db.prepare('select title from rss_articles where feedId=2').get().title,'Local')
  parser.prototype.fetchSubscription=fetch
  await m.save()
  assert.equal((await d.queryAllFeeds())[1].url,'https://example.test/replaced')
  assert.equal(db.prepare('select title from rss_articles where feedId=2').get().title,'Article')
  assert.equal(closed.length,1)
})

test('cancel while checking a source invalidates late responses and keeps all drafts retryable',async t=>{
  const {m,d,parser,closed}=sql(t)
  const gate=Promise.withResolvers()
  const fetch=parser.prototype.fetchSubscription
  parser.prototype.fetchSubscription=()=>gate.promise
  await m.load()
  m.add()
  m.active.url='https://example.test/new'
  const first=m.save()
  assert.match(m.progress,/1\/1/)
  m.back()
  assert.equal(m.busy,false)
  assert.ok(m.changed())
  m.active.url='https://example.test/later'
  parser.prototype.fetchSubscription=fetch
  await m.save()
  gate.resolve(await fetch('https://example.test/new'))
  await first
  assert.equal(closed.length,1)
  assert.deepEqual((await d.queryAllFeeds()).slice(3).map(f=>f.url),['https://example.test/later'])
})

test('discard, unsubscribe and reload require confirmation before dropping pending work',async t=>{
  const {m,d,closed}=sql(t)
  await m.load()
  m.choose(m.rows[0])
  m.active.title='Pending'
  const confirm=m.confirm.bind(m)
  m.confirm=async()=>false
  await m.remove()
  await m.cancel()
  assert.equal(m.rows.length,3)
  assert.equal(closed.length,0)
  await d.updateFeed({...m.original[0],title:'Changed elsewhere'},m.original[0])
  await m.save()
  assert.equal(m.conflict,true)
  await m.reload()
  assert.equal(m.active.title,'Pending')
  m.confirm=confirm
  await m.reload()
  assert.equal(m.active.title,'Changed elsewhere')
  await m.remove()
  assert.deepEqual(ids(m.rows),[2,3])
  assert.deepEqual(ids(await d.queryAllFeeds()),[1,2,3])
  await m.save()
  assert.deepEqual(ids(await d.queryAllFeeds()),[2,3])
})

test('old loads are ignored after a newer result, dismissal or retry',async()=>{
  const pending=Promise.withResolvers()
  const db={queryAllFeeds:()=>pending.promise}
  const {m}=make(db)
  const opening=m.load()
  db.queryAllFeeds=async()=>feeds(3)
  await m.load()
  pending.resolve(feeds(10))
  await opening
  assert.deepEqual(ids(m.rows),[1,2,3])
  db.queryAllFeeds=async()=>{throw Error('offline')}
  await m.load()
  assert.ok(m.error && m.conflict)
  assert.equal(m.busy,false)
  db.queryAllFeeds=async()=>feeds(1)
  await m.reload()
  assert.deepEqual(ids(m.rows),[1])
  const last=m.load()
  m.aboutToDisappear()
  await last
  assert.equal(m.disposed,true)
})

for (const [device,width,height,desktop] of [
  ['phone',300,426,false],['foldable',238,440,false],['tablet',281,446,false],['desktop',279,422,true],
  ['split window',245,182,true]
]) test(device+' drag passes multiple rows, scrolls both ways and cancels on resize',async()=>{
  const {m,flush,timers}=make({queryAllFeeds:async()=>feeds(42)},null,desktop)
  await m.load()
  m.resizeList({width,height})
  flush()
  const h=m.rowHeight()
  m.list.bottom=m.rows.length*h-height
  const row=m.rows[0]
  m.begin(row,event(6))
  m.drag(row,event(height-38))
  assert.equal(timers.size,1)
  for(let i=0;i<40;i++) timers.get(1)?.()
  assert.ok(m.target>=7)
  const target=m.target
  m.drop(row,event(height-38))
  assert.equal(m.rows[target].id,1)
  assert.equal(timers.size,0)
  flush()
  const start=(target+.5)*h-m.list.y
  m.begin(row,event(-6))
  m.drag(row,event(4-start))
  for(let i=0;i<60;i++) timers.get(1)?.()
  m.drop(row,event(4-start))
  assert.deepEqual(ids(m.rows),ids(feeds(42)))
  m.begin(row,event(7))
  m.drop(row,event(h,500))
  assert.equal(m.changed(),false)
  m.begin(row,event(10))
  m.drag(row,event(height-36))
  m.resizeList({width:width+1,height})
  assert.equal(m.from,-1)
  assert.equal(timers.size,0)
  assert.equal(m.changed(),false)
  m.begin(row,event(10))
  m.drag(row,event(height-36))
  m.aboutToDisappear()
  assert.equal(timers.size,0)
  assert.equal(m.target,-1)
})

test('empty desktop can add its first feed, cancel a blank draft and remove the last feed',async t=>{
  const {m,d,db,closed,commits}=sql(t)
  db.exec('delete from rss_feeds')
  m.resizePanel(720)
  await m.load()
  assert.equal(m.active.id,0)
  assert.equal(m.changed(),false)
  m.details.scrollEdge=()=>assert.fail('scroller has no form attached')
  m.add()
  await m.remove()
  assert.equal(m.changed(),false)
  m.add()
  m.active.url='https://example.test/one'
  await m.save()
  assert.equal(closed.length,1)
  assert.ok(commits[0][1]>0)
  assert.equal((await d.queryAllFeeds(true)).length,1)
  await m.load()
  await m.remove()
  await m.save()
  assert.deepEqual(await d.queryAllFeeds(true),[])
  await m.load()
  await m.save()
  assert.equal(commits.length,2)
})

test('custom interval, retention and position use integer ranges and do not discard other fields',async()=>{
  const {m}=make({queryAllFeeds:async()=>feeds(26)})
  await m.load()
  m.choose(m.rows[3])
  for (const [key,min,max] of [[Field.Frequency,5,1440],[Field.Position,1,26],[Field.Read,1,365],[Field.Unread,1,365]]){
    m.custom=key
    for (const bad of ['-1','',String(min-1),String(max+1),'6.2','1e2','NaN',' 10 ']){
      m.digits=bad
      assert.equal(m.numberValid(),false)
    }
    for (const valid of [min,max]){
      m.digits=String(valid)
      assert.equal(m.numberValid(),true)
    }
    m.pick(key,max)
    assert.equal(m.value(key),max)
    assert.equal(m.custom,Field.None)
  }
  assert.equal(m.rows[25].id,4)
  assert.equal(m.active.refreshIntervalMinutes,1440)
  assert.equal(m.active.readRetentionDays,365)
  m.custom=Field.Frequency
  m.back()
  assert.equal(m.custom,Field.None)
  assert.equal(m.editing,true)
  m.active.title=' '
  await m.save()
  assert.match(m.error,/名称/)
})

test('the position menu is complete for short lists and keeps custom values for older subscriptions',()=>{
  const Option=load(cut(dialog,'function frequency(', 'enum Field')+'class Option {\n'+
    cut(dialog,'  private text(value:', '  @Builder\n  private options()')+'}',{Field},'Option')
  const option=Object.assign(new Option(),{kind:Field.Position,value:6,total:10,zh:true})
  assert.deepEqual(option.values(),[1,2,3,4,5,6,7,8,9,10])
  option.total=72
  assert.deepEqual(option.values(),[1,5,6,7,72])
  option.kind=Field.Frequency
  option.value=115
  assert.ok(option.values().includes(115))
  assert.equal(option.text(option.value),'每 115 分钟')
  option.kind=Field.Read
  option.zh=false
  assert.equal(option.text(1),'1 day')
  assert.equal(option.text(45),'45 days')
})

test('desktop handle responds to bare arrow, Home and End keys while Escape cancels a drag',async()=>{
  const {m}=make({queryAllFeeds:async()=>feeds(7)},null,true)
  await m.load()
  const KeyCode={KEYCODE_DPAD_UP:1,KEYCODE_DPAD_DOWN:2,KEYCODE_MOVE_HOME:3,KEYCODE_MOVE_END:4,KEYCODE_ESCAPE:5}
  const Row=load('class Row {\n'+cut(dialog,'  private gripKey(', '  @Builder\n  private actions()')+'}',
    {KeyCode,KeyType:{Down:1}},'Row')
  const draft=m.rows[3]
  const row=Object.assign(new Row(),{onCancel:()=>m.resetDrag(),total:m.rows.length,onMove:n=>m.move(draft,n,true)})
  const press=(keyCode,ctrl=false,type=1)=>{
    row.index=m.indexOf(draft.id)
    row.dragging=m.from>=0
    return row.gripKey({keyCode,type,getModifierKeyState:keys=>ctrl&&keys.includes('Ctrl')})
  }
  assert.equal(press(1,true),false)
  assert.equal(press(1,false,0),false)
  for (const [key,expected] of [[1,2],[2,3],[3,0],[1,0],[4,6],[2,6]]){
    assert.equal(press(key),true)
    assert.equal(m.indexOf(draft.id),expected)
  }
  m.from=6
  assert.equal(press(1),false)
  assert.equal(press(5),true)
  assert.equal(m.from,-1)
})

test('folding or entering a split window during a drag stops edge scrolling and preserves details',async()=>{
  const {m,flush,timers}=make({queryAllFeeds:async()=>feeds(17)})
  await m.load()
  m.resizePanel(622)
  m.resizeList({width:240,height:408})
  m.choose(m.rows[0])
  m.active.title='New title'
  flush()
  m.begin(m.active,event(9))
  m.drag(m.active,event(366))
  assert.equal(timers.size,1)
  m.resizePanel(318)
  assert.equal(m.compact,true)
  assert.equal(m.narrow,true)
  assert.equal(m.editing,true)
  assert.equal(timers.size,0)
  assert.equal(m.from,-1)
  m.drop(m.active,event(300))
  assert.equal(m.rows[0].title,'New title')
  m.back()
  m.resizePanel(560)
  assert.equal(m.compact,false)
  assert.equal(m.narrow,true)
  m.resizePanel(720)
  assert.equal(m.narrow,false)
  assert.equal(m.active.title,'New title')
})

// Inject only the HTTP response and the platform's SAX-style events. The
// application decides which XML structures qualify as a subscription.
function sampleParser(){
  const xml={EventType:{START_TAG:1,END_TAG:2,TEXT:3,CDSECT:4,ENTITY_REFERENCE:5}}
  let response
  const Parser=load(source('services/RssParser'),{xml,RssArticle,hilog:{info(){}},HttpError:class extends Error{},
    HttpClient:{getConditionalText:async()=>response}},'RssParser')
  Parser.prototype.parseXml=function(doc){
    for(const token of doc.match(/<!\[CDATA\[.*?\]\]>|<[^>]+>|&amp;|[^<&]+/g)){
      const kind=token.startsWith('<![CDATA[')?4:token==='&amp;'?5:token.startsWith('</')?2:token.startsWith('<')?1:3
      this.handleToken(kind,{getName:()=>token.slice(kind===2?2:1,-1).split(' ')[0],
        getText:()=>kind===5?'&':kind===4?token.slice(9,-3):token})
    }
    this.finishItem()
  }
  return {Parser,reply(body,status=200){response={body,status,headers:{etag:'e','last-modified':'stamp'}}}}
}

test('subscription validation checks the outer document, including when an XML page contains RSS elements',async()=>{
  const {Parser,reply}=sampleParser()
  const p=new Parser()
  const check=(body,status)=>{
    reply(body,status)
    return p.fetchSubscription('https://example.test/feed')
  }
  for(const root of ['rss','RDF','rdf:RDF']){
    const result=await check('<'+root+'><channel><title>A</title><image><title>Photo</title></image></channel></'+root+'>')
    assert.equal(result.feedTitle,'A')
    assert.equal(result.articles.length,0)
  }
  await check('<feed><title>A</title></feed>')
  for(const valid of ['<rss><channel><item><title>A</title></item></channel></rss>',
    '<RDF><item><title>A</title></item></RDF>', '<feed><entry><title>A</title></entry></feed>']){
    assert.equal((await check(valid)).articles[0].title,'A')
  }
  for(const invalid of ['<html><rss><channel><title>A</title></channel></rss></html>',
    '<html><feed><entry><title>A</title></entry></feed></html>',
    '<RDF><Description><title>Metadata</title></Description></RDF>',
    '<rss><channel><title>  </title></channel></rss>', '<feed><image><title>Photo</title></image></feed>',
    '<rss><title>A</title></rss>', '<!-- no root -->']){
    await assert.rejects(check(invalid),/Invalid/)
  }
  await assert.rejects(check('<feed><title>A</title></feed>',304),/Invalid/)
})

function workspace(){
  const selected=[],saved=[],ui=[],active=[],watched=[]
  const PreferencesUtil={
    setWorkspaceTabs:tabs=>saved.push(tabs.map(row=>row.id)),setActiveTabId:()=>{},
    setSelectedFeedId:id=>watched.push(id),setSelectedNodeId:node=>selected.push(node)
  }
  const $r=id=>({id})
  const WorkspaceTab=load(source('model/WorkspaceTab'),{$r},'WorkspaceTab')
  const hilog={info(){}}
  const TabManager=load(source('services/WorkspaceSessionManager'),{PreferencesUtil,WorkspaceTab,hilog},'WorkspaceSessionManager')
  const AppStorage={get:()=>({})}
  const I18nUtil={getString:(_,id)=>id}
  const methods=[cut(page,'  private feedsSaved(', '  private onOpenAddFeedDialog('),
    cut(page,'  private onActiveTabChanged(', '  private bumpSelectedNodeVersion('),
    cut(page,'  private onSelectedFeedIdChanged(', '  private onLeftOpenChanged('),
    cut(page,'  private isAggregateFeedView()', '  /** Aggregate counterpart')].join('\n')
  const Page=load('class Page {\n'+methods+'\n}',{PreferencesUtil,TabManager,WorkspaceTab,AppStorage,I18nUtil,$r,
    RssArticle,hilog,DOMAIN:0,TAG:''},'Page')
  const p=Object.assign(new Page(),{feedDataVersion:5,selectedFeedId:2,activeTabType:'feed',feedCount:3,
    rssOffsets:new Map(),cancelLocalSearch(){},clearArticleReadTimer(){},loadPdfInspector(){},
    bumpSelectedNodeVersion:()=>{},selectedFeedTitle:'Second',requestUi:name=>ui.push(name)})
  TabManager.tabs=[WorkspaceTab.feed(2,'Second'),WorkspaceTab.pdf(22,'Paper'),WorkspaceTab.pdf(9,'Other')]
  TabManager.activeTabId='feed_2'
  TabManager.setCallbacks(()=>{},()=>active.push(TabManager.getActiveTabId()))
  return {p,TabManager,WorkspaceTab,active,selected,saved,watched,ui}
}

test('pure sorting publishes only the sidebar order and a rename updates the open feed without navigation',()=>{
  const {p,TabManager,active,saved,ui}=workspace()
  p.selectedArticleId=107
  p.rssAnchor=232
  const original=feeds(3), rows=original.map(f=>new model.FeedDraft(f)).reverse()
  p.feedsSaved(new model.FeedManagementPlan(original,rows,[]),0)
  assert.deepEqual(ui,['feedOrderVersion'])
  assert.equal(p.feedDataVersion,5)
  assert.deepEqual([p.selectedFeedId,p.selectedArticleId,p.rssAnchor],[2,107,232])
  assert.equal(saved.length,0)
  rows[1].title='Renamed'
  p.feedsSaved(new model.FeedManagementPlan(original,rows,[]),0)
  assert.equal(p.feedDataVersion,6)
  assert.equal(p.selectedFeedTitle,'Renamed')
  assert.equal(TabManager.getCurrentContext().label,'Renamed')
  assert.equal(TabManager.getActiveTabId(),'feed_2')
  assert.equal(active.length,0)
})

test('removing a feed behind two PDFs keeps the active PDF, its inspector and the PDF tab order',()=>{
  const {p,TabManager,active,selected,watched}=workspace()
  TabManager.activeTabId='pdf_9'
  p.activeTabType='pdf'
  p.isRightOpen=true
  p.finishFeedChanges([2])
  p.onSelectedFeedIdChanged()
  assert.deepEqual(TabManager.getTabs().map(t=>t.id),['subscriptions','pdf_22','pdf_9'])
  assert.equal(TabManager.getActiveTabId(),'pdf_9')
  assert.equal(p.isRightOpen,true)
  assert.deepEqual(active,[])
  assert.deepEqual(watched,[0])
  assert.deepEqual(selected,['root_subscriptions'])
  p.onActiveTabChanged(TabManager.getTabs()[1])
  assert.deepEqual(selected,['root_subscriptions','root_subscriptions'])
  assert.equal(p.isRightOpen,true)
})

test('unsubscribing switches to the aggregate only if the active source disappeared',()=>{
  const {p,TabManager,active}=workspace()
  p.finishFeedChanges([1])
  assert.equal(TabManager.getActiveTabId(),'feed_2')
  p.finishFeedChanges([2,3])
  assert.equal(TabManager.getActiveTabId(),'subscriptions')
  assert.deepEqual(active,['subscriptions'])
  p.feedCount=0
  p.activeTabType='subscription'
  p.selectedFeedId=0
  p.feedsSaved({dataChanged:true,edits:[{id:-1}],order:[-1],removed:[]},80)
  assert.equal(p.feedCount,1)
  assert.equal(p.newlyAddedFeedId,80)
  assert.equal(p.selectedFeedTitle,'app.string.nav_all_subscriptions')
})

test('sidebar publishes the new order even when independent unread counts cannot be loaded',async()=>{
  const order=feeds(3).reverse(),published=[]
  const db={async queryAllFeeds(sort){assert.equal(sort,true);return order},async queryAllUnreadCounts(){throw Error('busy')}}
  const Sidebar=load('class Sidebar {\n'+cut(tree,'  private async loadFeeds()', '  private async loadCollections(')+'\n}',
    {DBHelper:db,AppStorage:{setOrCreate(){}},hilog:{error(){}},DOMAIN:0,TAG:''},'Sidebar')
  const view=Object.assign(new Sidebar(),{feedLoadToken:0,rssReadVersion:0,feedUnreadCounts:{feed_1:4},
    rebuildVisibleNodes(){published.push(ids(this.feeds))}})
  await view.loadFeeds()
  assert.deepEqual(published,[[3,2,1]])
  assert.equal(view.feedUnreadCounts.feed_1,4)
})

test('context editing targets the clicked row on a phone and cannot redirect to another edited feed',async()=>{
  const {m}=make({queryAllFeeds:async()=>feeds(3)})
  m.initialId=()=>3
  const Sidebar=load('class Sidebar {\n'+cut(tree,'  private showEditFeed(', '  private confirmDeleteWebsite(')+'\n}',{},'Sidebar')
  const nav=Object.assign(new Sidebar(),{onManageFeeds:id=>{m.editId=()=>id}})
  nav.showEditFeed(2)
  await m.load()
  assert.equal(m.active.id,2)
  assert.equal(m.editing,true)
  m.back()
  assert.equal(m.editing,false)
  m.loaded=false
  nav.showEditFeed(4)
  await m.load()
  assert.equal(m.editing,false)
  assert.equal(m.active.id,0)
  assert.match(m.error,/移除/)
  assert.equal(m.changed(),false)
  for (const width of [320,559,560,620,720]) {
    m.resizePanel(width)
    assert.equal(m.active.id,0)
    assert.equal(m.editing,false)
  }
  m.choose(m.rows[2])
  assert.equal(m.active.id,3)
  assert.equal(m.error,'')
})

test('drag bounds use the actual grip contact coordinate instead of the handle center',async()=>{
  const {m,flush}=make({queryAllFeeds:async()=>feeds(8)})
  await m.load()
  m.resizeList({width:300,height:440})
  flush()
  const row=m.active
  const start=x=>m.begin(row,{...event(6),fingerList:[{localX:x,localY:40}]})
  start(4)
  m.drop(row,event(144,-22))
  assert.equal(m.indexOf(row.id),0)
  start(42)
  m.drop(row,event(144,-37))
  assert.equal(m.indexOf(row.id),2)
})

test('quick add and management share the same validation, validators, newest-first order and unread count',async t=>{
  const {db,DBHelper:d}=rssSyncPage(t)
  const {Parser,reply}=sampleParser()
  const {m}=make(d,Parser)
  const src=code('components/AddFeedDialog')
  const QuickAdd=load('class QuickAdd {\n'+cut(src,'  private async confirmAdd(', 'export { AddFeedDialog'),
    {DBHelper:d,RssParser:Parser,RssFeed,$r:k=>({id:k}),I18nUtil:{format:(_ctx,_key,v)=>v,getString:(_,v)=>v}},'QuickAdd')
  const added=[]
  const quick=Object.assign(new QuickAdd(),{urlInput:'https://example.test/quick',nameInput:'Quick',getUIContext:()=>({getHostContext(){}}),
    unreadRetentionDays:30,readRetentionDays:3,refreshIntervalMinutes:60,controller:{close(){}},onFeedAdded:id=>added.push(id)})
  reply('<html><title>Not a feed</title></html>')
  await quick.confirmAdd()
  assert.match(quick.errorMsg,/Invalid/)
  assert.deepEqual(added,[])
  const body=['Newest','Table of Contents','Older','Back Cover'].map((name,i)=>
    '<item><title>'+name+'</title><guid>'+i+'</guid></item>').join('')
  reply('<rss><channel><title>Sample</title>'+body+'</channel></rss>')
  await quick.confirmAdd()
  assert.equal(added.length,1)
  await m.load()
  m.add()
  m.active.url='https://example.test/manage'
  await m.save()
  const rows=(await d.queryAllFeeds()).slice(3)
  assert.equal(rows.length,2)
  for (const feed of rows) {
    assert.deepEqual([feed.etag,feed.lastModified],['e','stamp'])
    const articles=db.prepare('SELECT title FROM rss_articles WHERE feedId=? ORDER BY dateAdded DESC, id DESC').all(feed.id)
    assert.deepEqual(articles.map(a=>a.title),['Newest','Older'])
    assert.equal((await d.queryAllUnreadCounts())['feed_'+feed.id],2)
  }
})

test('an RDF metadata page cannot replace a live feed or clear existing read history',async t=>{
  const {db,DBHelper:d}=rssSyncPage(t)
  const {Parser,reply}=sampleParser()
  const {m,closed}=make(d,Parser)
  db.exec("INSERT INTO rss_articles(feedId,title,isRead) VALUES(1,'Original',1)")
  await m.load()
  m.active.url='https://example.test/metadata'
  reply('<RDF><Description><title>Metadata</title></Description></RDF>')
  await m.save()
  assert.match(m.error,/RSS/)
  assert.equal(closed.length,0)
  assert.equal(db.prepare('SELECT isRead FROM rss_articles WHERE feedId=1').get().isRead,1)
  assert.equal((await d.queryAllFeeds())[0].url,'feed')
})

test('Atom markup and split entities keep readable feed and article titles without changing old fragment keys',async()=>{
  const {Parser,reply}=sampleParser()
  const p=new Parser()
  reply('<feed><title type="xhtml"><div>Research <b>&amp;</b> Design</div></title></feed>')
  const empty=await p.fetchSubscription('https://example.test/atom')
  assert.equal(empty.feedTitle,'Research & Design')
  assert.deepEqual(empty.articles,[])
  reply('<feed><title>Research &amp; <![CDATA[Education]]></title>'+
    '<entry><title type="xhtml"><div>Computing <b>with</b> light</div></title>'+
    '<source><title>Not the publication</title></source></entry>'+
    '<entry><title>A &amp; B</title></entry></feed>')
  const result=await p.fetchSubscription('https://example.test/atom')
  assert.equal(result.feedTitle,'Research & Education')
  assert.deepEqual(result.articles.map(a=>a.title),['Computing with light','A & B'])
  const batch=Parser.articlesForInsert(result.articles)
  assert.equal(batch[0].contentFingerprint,Parser.generateFingerprint('A&B','',''))
  assert.equal(batch[1].contentFingerprint,Parser.generateFingerprint('Computing with light','',''))
  reply('<feed><title>Valid title</title><entry><summary>Unusable</summary></entry></feed>')
  await assert.rejects(p.fetchSubscription('https://example.test/broken'),/Invalid/)
})

test('feed manager and quick add keep white button labels legible across light and dark palettes',()=>{
  const schemes=load(source('utils/ThemePalette'),{},'SCHEME_MAP')
  const brightness=color=>{
    const [r,g,b]=color.slice(1).match(/../g).map(x=>parseInt(x,16)/255)
      .map(x=>x<=0.04045?x/12.92:((x+0.055)/1.055)**2.4)
    return .2126*r+.7152*g+.0722*b
  }
  for(const [name,scheme] of Object.entries(schemes)) {
    for(const [mode,palette] of Object.entries(scheme)) {
      const a=brightness(palette.themeFontOnBrand), b=brightness(palette.themeBrandFill)
      assert.ok((Math.max(a,b)+.05)/(Math.min(a,b)+.05)>=4.5,name+' '+mode)
    }
  }
  assert.match(dialog,/@StorageProp\('themeBrandFill'\) fill:/)
  assert.match(dialog,/backgroundColor\(this\.fill\)\.enabled\(this\.loaded/)
  assert.match(code('components/AddFeedDialog'),/backgroundColor\(this\.brandFill\)\s*\.fontColor\(this\.fontOnBrand\)/)
})
