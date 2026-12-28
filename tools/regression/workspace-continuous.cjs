'use strict'
const {test}=require('node:test')
const assert=require('node:assert/strict')
const {readFileSync}=require('node:fs')
const {join}=require('node:path')
const {stripTypeScriptTypes:strip}=require('node:module')
const read=file=>readFileSync(join(__dirname,file),'utf8').replaceAll('\r','')
const src=name=>read('../../entry/src/main/ets/'+name+'.ets')
const tick=()=>new Promise(done=>setImmediate(done))

// Reuse the real database and ArkUI method harnesses without registering their tests twice.
function use(name,expr,end="\ntest('",extra=''){
  const s=read(name+'.cjs')
  assert.ok(s.includes(end))
  return Function('require','__dirname',s.slice(0,s.indexOf(end))+extra+'\nreturn '+expr)(require,__dirname)
}
const cjk=use('suite-cjk','fixture'), notes=use('suite-workspace','panel'), library=use('library','fixture')
const {header,panel,Layout}=use('workspace-focus','{header,panel,Layout}','\nfor(const [name,width,desktop]')
const dragSuite=read('collection-drag.cjs')
const drag=use('collection-drag','fixture',"\ntest('",dragSuite.slice(dragSuite.indexOf('function fixture('),
  dragSuite.indexOf("\ntest('holding the grip")))
function manager(){
  const code=['model/WorkspaceTab','services/WorkspaceSessionManager'].map(name=>
    src(name).replace(/^import .*$/gm,'').replace(/^export /gm,'')).join('\n')
  const db={readCommittedImport:read=>read(),queryActiveLiteratureItemById:async id=>({id,title:'T'+id})},saved={}
  const {WorkspaceSessionManager:m,WorkspaceTab:Tab}=Function('$r','DBHelper','PreferencesUtil','hilog',
    strip(code)+'\nreturn {WorkspaceSessionManager,WorkspaceTab}')(x=>x,db,{
    setWorkspaceTabs(tabs){saved.order=tabs.map(t=>t.id)},setActiveTabId(id){saved.active=id}
  },{info(){}})
  const open=id=>m.openTab(Tab.pdf(id,'PDF '+id))
  for(const id of [1,2,3,4])open(id)
  return {m,db,open,saved,order:()=>m.getPdfTabs().map(t=>t.id)}
}
test('keep subscription, library and website roots in order, independent of the PDF strip',()=>{
  const tree=panel('components/CollectionTree','getChildren',{ROOT_MY_LIBRARY:'library',
    ROOT_SUBSCRIPTIONS:'rss',ROOT_WEBSITES:'website',TreeNode:{of:id=>id},$r:id=>id})
  assert.deepEqual(tree.getChildren(''),['rss','library','website'])
})
test('both metadata editors allow custom types, editing the old value and explicit clearing',()=>{
  const p=panel('components/PublicationPicker','editType applyCustom')
  const saved=[]
  Object.assign(p,{current:'Legacy type',query:'',onSelect:value=>saved.push(value)})
  p.editType()
  assert.equal(p.customValue,'Legacy type')
  p.customValue='  '
  p.applyCustom()
  assert.deepEqual(saved,[])
  p.query='档案原件'
  p.editType()
  p.applyCustom()
  assert.deepEqual(saved,['档案原件'])
  assert.ok(src('components/PublicationPicker').includes("this.onSelect('')"))
  for(const name of ['LocalArticleDetail','LocalArticleEditDialog']){
    const text=src('components/'+name)
    assert.match(text,/PublicationPicker\(\{[^]*?onSelect:[^]*?\('itemType', type\)/)
    assert.ok(text.includes('app.string.show_empty_fields'))
  }
})
test('author-only BibTeX can be approved explicitly, rechecked for duplicates and committed without a placeholder',async t=>{
  const {dialog,setup}=use('type-import','{dialog,setup}')
  const {D,db}=await setup(t)
  const d=dialog(D)
  const input='@article{a,author={Alice},year=2024}\n@article{b,author={Bob},doi={10.1/abc}}\n@article{c,author={Bob},doi={10.1/ABC}}'
  await d.startBibtexImport(input)
  assert.deepEqual(d.batchRecords.map(row=>row.issue),['title','title','title'])
  assert.equal(d.pendingBibtexItems.length,0)
  for(const ordinal of [1,2,3])await d.startBibtexImport(input,ordinal,true)
  assert.equal(d.batchRecords[2].duplicateOf,2)
  assert.equal(d.pendingBibtexItems.length,2)
  const changes={links:[],collectionId:1}
  await d.confirmPendingBibtex(changes)
  assert.equal(changes.created,2)
  assert.deepEqual(db.prepare('SELECT title,author FROM local_articles ORDER BY id').all().map(r=>[r.title,r.author]),
    [['','Alice'],['','Bob']])
  await d.startBibtexImport(input)
  assert.equal(d.pendingBibtexItems.length,0)
  await d.startBibtexImport(input.replace('Alice','Carol'),1,true)
  assert.equal(d.pendingBibtexItems.length,0)
})
test('sync detail button names identify the actual scope of each retry',()=>{
  const overlay=src('components/CloudSyncOverlay')
  const p=Function(strip('class Overlay {'+overlay.slice(overlay.indexOf('  private confirmed('),
    overlay.indexOf('  private fileReason('))+'}')+';return new Overlay()')()
  p.textFor=zh=>zh
  p.task={kind:'manual',files:[{}],canCheck:true,publication:'waiting'}
  assert.equal(p.retryLabel(),'检查确认')
  Object.assign(p.task,{canCheck:false,publication:'confirmed'})
  assert.equal(p.retryLabel(),'重试失败项')
  p.task.files=[]
  assert.equal(p.retryLabel(),'重新同步')
  p.task.kind='restore'
  assert.equal(p.retryLabel(),'重试恢复')
})
test('fit width and dual page keep their toolbar and compact menu icons and viewer actions',()=>{
  const text=src('components/PdfReaderView'),calls=[]
  const p=panel('components/PdfReaderView','useFitWidth changeViewMode')
  p.runViewerScript=s=>calls.push(s)
  for(const name of ['reader_fit_width','reader_dual_page']){
    const icon="\$r('app.media."+name+"')"
    assert.ok(text.includes('MenuItem({ startIcon: '+icon))
    assert.ok(text.split(icon).length>=3)
    assert.ok(read('../../entry/src/main/resources/base/media/'+name+'.svg').includes('<svg'))
  }
  p.changeViewMode('spread')
  p.useFitWidth()
  assert.equal(p.viewMode,'spread')
  assert.equal(p.fitMode,'width')
  assert.deepEqual(calls,["window.setViewMode('spread')",'window.fitWidth()'])
})
test('short landscape notes preserve a scrollable list and editor at each control size',()=>{
  const text=src('components/NotesSidePanel')
  const body=text.slice(text.indexOf('if (this.wide || !this.opened)'))
  assert.match(body,/Scroll\(\)\s*\{\s*Column\(\) \{ this.list\(\) \}/)
  const expression=body.match(/\.height\((Math.max\(this.panelHeight, this.ui.control \* 3 \+ \d+\))\)/)[1]
  const height=Function('return '+expression)
  for(const control of [34,36,44])for(const panelHeight of [172,182,220,340,710]){
    const result=height.call({ui:{control},panelHeight})
    assert.ok(result>=panelHeight)
    assert.ok(result-3*control-40-24-56>=84)
  }
})
test('mouse tab drag can cross multiple positions, rejects vertical escapes and stale orders',()=>{
  const {m,order}=manager()
  const s=panel('components/WorkspaceHeader','startTabDrag updateTabDrag tabWidth',{WorkspaceSessionManager:m})
  Object.assign(s,{pdfTabs:m.getPdfTabs(),windowWidth:1440,stripWidth:1000,ui:{toolbar:48},
    tabScroller:{currentOffset:()=>({xOffset:0}),scrollBy(){}},refresh(){this.pdfTabs=m.getPdfTabs()}})
  const start=order()
  s.startTabDrag('pdf_1');s.updateTabDrag({offsetX:710,offsetY:54},true)
  assert.deepEqual(order(),start)
  s.startTabDrag('pdf_1');s.updateTabDrag({offsetX:710,offsetY:1},true)
  assert.deepEqual(order(),['pdf_2','pdf_3','pdf_4','pdf_1'])
  s.startTabDrag('pdf_1');m.closeTab('pdf_2');s.updateTabDrag({offsetX:-650,offsetY:1},true)
  assert.deepEqual(order(),['pdf_3','pdf_4','pdf_1'])
})
test('dragging a PDF saves its order without changing focus or displacing the context',()=>{
  const {m,order,saved}=manager(),expected=order()
  assert.equal(m.movePdf('library',2,expected),false)
  for(const invalid of [-1,1.5,4,NaN]) assert.equal(m.movePdf('pdf_1',invalid,expected),false)
  assert.equal(m.movePdf('pdf_1',3,expected),true)
  assert.deepEqual(order(),['pdf_2','pdf_3','pdf_4','pdf_1'])
  assert.deepEqual(saved.order,['library',...order()])
  assert.equal(saved.active,'pdf_4')
  assert.equal(m.movePdf('pdf_3',0,expected),false)
})
test('undo close restores live documents in place and never reopens a trashed item',async()=>{
  const {m,db,order}=manager()
  db.queryActiveLiteratureItemById=async id=>id===3?null:{id,title:'new '+id}
  assert.equal(m.dismissPdfs('pdf_2','others'),3)
  assert.equal(await m.undoDismiss(),true)
  assert.deepEqual(order(),['pdf_1','pdf_2','pdf_4'])
  assert.equal(m.getActiveTab().label,'new 4')
  assert.equal(await m.undoDismiss(),false)
  assert.equal(m.dismissPdfs('','all'),3)
  assert.equal(await m.undoDismiss(),true)
  assert.deepEqual(order(),['pdf_1','pdf_2','pdf_4'])
})
test('undo checks and restores the complete batch in one serialized read',async t=>{
  const {m,db,order}=manager(),{DBHelper:b}=library(t)
  db.readCommittedImport=read=>b.readCommittedImport(read)
  const started=Promise.withResolvers(),release=Promise.withResolvers(),events=[]
  db.queryActiveLiteratureItemById=async id=>{
    events.push(id)
    if(id===2){started.resolve();await release.promise}
    return {id,title:'T'+id}
  }
  m.dismissPdfs('','all')
  const undo=m.undoDismiss()
  await started.promise
  const trash=b.runSerializedWrite(async()=>{events.push('trash');m.closeTab('pdf_1')})
  await tick()
  assert.deepEqual(events,[1,2])
  release.resolve()
  assert.equal(await undo,true)
  await trash
  assert.deepEqual(events,[1,2,3,4,'trash'])
  assert.deepEqual(order(),['pdf_2','pdf_3','pdf_4'])
})
test('a later tab operation invalidates an in-flight undo without restoring stale focus',async()=>{
  const {m,db,order,open}=manager(),gate=Promise.withResolvers()
  db.queryActiveLiteratureItemById=()=>gate.promise
  assert.equal(m.dismissPdfs('pdf_4','close'),1)
  const pending=m.undoDismiss()
  open(5)
  gate.resolve({id:4,title:'four'})
  assert.equal(await pending,false)
  assert.deepEqual(order(),['pdf_1','pdf_2','pdf_3','pdf_5'])
  assert.equal(m.getActiveTabId(),'pdf_5')
})
for(const width of [320,360,439,440,640,720,760,820,1024,1440]){
  test('tab width and reveal use the continuous viewport at '+width+' vp',()=>{
    const {screen:s,flush,offset}=header()
    s.windowWidth=width
    const unit=new Layout(width,720,0,0,width>=1024).control
    const context=width<440?unit:width<600?Math.min(128,width*.27):width<860?112:174
    const available=Math.floor(width-16-2*unit-15-4-Math.max(unit,44)-context)
    s.pdfTabs=s.pdfTabs.slice(0,3)
    s.sizeStrip(available)
    assert.ok(s.tabWidth()>0)
    if(width<440)assert.equal(s.tabWidth(),available)
    if(width>=720)assert.ok(s.tabWidth()*3+6<=available)
    for(const i of [2,0,1]){
      s.switchPdf(s.pdfTabs[i].id);flush()
      const start=i*(s.tabWidth()+3)-offset()
      assert.ok(start>=0 && start+s.tabWidth()<=available)
    }
  })
}
test('draft markers distinguish article 1 from 11 and clear on save',()=>{
  const s=panel('components/WorkspaceHeader','hasDraft')
  s.draftIds=',11,21,'
  assert.equal(s.hasDraft({articleId:1}),false)
  assert.equal(s.hasDraft({articleId:11}),true)
  s.draftIds=''
  assert.equal(s.hasDraft({articleId:11}),false)
})
test('drag review cancels, fine-tunes, commits once and undoes a multi-row move',async()=>{
  const {tree:t,writes}=drag()
  function begin(){t.beginDrag('col_1');t.endDrag('col_1',0,84,true);t.releaseHold('col_1')}
  begin()
  assert.equal(t.reviewingDrop,true)
  t.cancelDrag()
  assert.deepEqual(writes,[])
  begin()
  t.adjustDrop(1)
  assert.equal(t.dragTarget,3)
  assert.equal(writes.length,0)
  t.commitDrop();t.commitDrop()
  await tick()
  assert.equal(writes.length,1)
  assert.deepEqual(writes[0].slice(0,3),[1,0,3])
  t.undoLastMove()
  await tick()
  assert.deepEqual(t.collections.map(c=>c.id),[1,2,3,4,5,6,7,8])
})
test('an unread-count refresh preserves drop review but a parent or visible-order change cancels it',()=>{
  for(const change of ['parent','order','label']){
    const {tree:t,writes}=drag()
    t.beginDrag('col_1');t.endDrag('col_1',0,84,true)
    t.rebuildVisibleNodes()
    assert.equal(t.reviewingDrop,true)
    if(change==='parent')t.collections[3].parentId=1
    if(change==='order')t.collections.reverse()
    if(change==='label')t.collections[1].name='other'
    t.rebuildVisibleNodes()
    assert.equal(t.reviewingDrop,false)
    t.commitDrop()
    assert.equal(writes.length,0)
  }
})
test('resize while reviewing a drop invalidates the preview',()=>{
  const {tree:t,writes}=drag()
  t.beginDrag('col_1');t.endDrag('col_1',0,84,true)
  t.resizeList(260,400)
  t.commitDrop()
  assert.equal(writes.length,0)
})
for(const fts of [true,false]){
  test('technical terms are literal before count and paging, fts='+fts,async t=>{
    const {DB,add}=cjk(t)
    DB.ftsAvailable=fts
    for(let i=6;i<=90;i++)add.run(i,'实验 10% IL_6 p<5','',2025,i,0)
    add.run(91,'实验 10 IL 6 p 5','',2025,91,0)
    add.run(92,'实验 100 ILx6 p>5','',2025,92,0)
    add.run(93,'实验 10% IL_6 p<5','',2025,93,1)
    for(const term of ['实验 10%','IL_6','p<5','10% IL_6 p<5','%','_']){
      const one=await DB.searchWorkspace(term,1,0,0,1,0),two=await DB.searchWorkspace(term,1,0,0,1,80)
      assert.equal(one.total,85,term)
      assert.equal(two.rows.length,5,term)
      assert.deepEqual(one.rows.concat(two.rows).map(r=>r.id),Array.from({length:85},(_,i)=>90-i))
    }
  })
}
test('only the latest note selection resumes after a pending save',async()=>{
  const {p,DBHelper}=notes(),gate=Promise.withResolvers(),write=DBHelper.updateNote
  await p.loadFor(8,'browse')
  p.startEditing()
  p.onEditText('typed')
  DBHelper.updateNote=async(...args)=>{await gate.promise;return write(...args)}
  const a=p.choose(2),b=p.choose(3)
  gate.resolve()
  await Promise.all([a,b])
  assert.equal(p.note.id,3)
})
test('a failed earlier save does not poison a succeeding queued save',async()=>{
  const {p,DBHelper,data}=notes(),write=DBHelper.updateNote
  await p.loadFor(8,'browse')
  p.startEditing()
  await p.choose(1)
  assert.equal(p.editing,true)
  DBHelper.updateNote=async(n,...args)=>{if(n.content==='one')throw Error('offline');return write(n,...args)}
  p.onEditText('one');p.saveShortcut()
  p.onEditText('two');p.saveShortcut()
  await p.choose(3)
  assert.equal(p.note.id,3)
  assert.equal(data[0].content,'two')
  assert.equal(p.saveFailed,false)
})
test('RSS create and edit require a complete HTTP(S) address',()=>{
  const valid=Function('url',strip(src('utils/FeedAddress').replace(/^import .*$/gm,'').replace('export ',''))+
    ';return validFeedAddress')({URL:{parseURL:value=>new URL(value)}})
  for(const value of ['https://feeds.example.com/a?x=1&y=2',' http://localhost:8080/rss ','https://例子.测试/feed'])
    assert.ok(valid(value),value)
  for(const value of ['http:///feed','ftp://host','https://?q=1','https://bad host/x','file:///a','http://.','https://h:65536','https:\\host'])
    assert.equal(valid(value),false,value)
})
test('RSS settings compare the editing baseline inside SQLite and preserve newer refresh validators',async t=>{
  const {db,DBHelper:b}=library(t)
  db.exec("INSERT INTO rss_feeds(url,title,settingsAt) VALUES ('https://host/rss','original',42)")
  const row=()=>db.prepare('SELECT * FROM rss_feeds WHERE id=1').get()
  const old=row()
  db.exec("UPDATE rss_feeds SET etag='fresh',lastModified='latest' WHERE id=1")
  assert.equal(await b.updateFeed({...old,title:'mine'},old),true)
  assert.equal(row().etag,'fresh')
  assert.equal(row().lastModified,'latest')
  await assert.rejects(b.updateFeed({...old,title:'late'},old),/Feed changed/)
  assert.equal(row().title,'mine')
  const newer=row()
  db.exec("INSERT INTO feed_revisions(url,active,changedAt,resetAt) VALUES ('https://host/rss',1,120,120)")
  await assert.rejects(b.updateFeed({...newer,title:'late'},newer),/Feed changed/)
})
test('an invalid legacy RSS clock remains editable but different settings at the same clock are protected',async t=>{
  const {db,DBHelper:b}=library(t)
  const source=src('model/DBHelper')
  const Feed=Function(strip(src('model/RssFeed').replace('export ',''))+';return RssFeed')()
  const query=Function('RssFeed',strip('class DBHelper {'+source.slice(source.indexOf('  static async queryAllFeeds('),
    source.indexOf('  static async updateFeed('))+'}')+';return DBHelper')(Feed)
  Object.setPrototypeOf(query,b)
  b.queryAllFeeds=query.queryAllFeeds
  db.exec("INSERT INTO rss_feeds(url,title,settingsAt) VALUES ('https://host/rss','original',-2)")
  const old=(await b.queryAllFeeds())[0]
  assert.equal(old.settingsAt,0)
  assert.equal(await b.updateFeed({...old,title:'edited'},old),true)
  const saved=(await b.queryAllFeeds())[0]
  assert.ok(saved.settingsAt>0)
  db.exec("UPDATE rss_feeds SET refreshIntervalMinutes=180 WHERE id=1")
  await assert.rejects(b.updateFeed({...saved,title:'late'},saved),/Feed changed/)
  const final=(await b.queryAllFeeds())[0]
  assert.equal(final.refreshIntervalMinutes,180)
  assert.equal(final.title,'edited')
})
test('an old AI source cannot issue a page jump after the attachment changes',async()=>{
  let current='a'
  const p=panel('pages/Index','jumpToSource',{DBHelper:{aiSourceId:async()=>current},PreferencesUtil:{isAppLanguageZh:()=>true}})
  Object.assign(p,{aiEnabled:true,aiStreamArticleId:4,aiJumpToken:0,aiPageRequest:0,showToast(){},
    activeTabType:'library',handleLocalArticleDoubleClick(){this.activeTabType='pdf';this.activePdfArticleId=4;current='b'}})
  await p.jumpToSource(4,8,'a')
  assert.equal(p.aiPageRequest,0)
  await p.jumpToSource(4,8,'b')
  assert.equal(p.aiPageRequest,8)
  assert.equal(p.aiPageSource,'b')
})
test('reader version changes unmount before validation and never steal focus after navigation',async()=>{
  for(const interrupt of [false,true]){
    let frame
    const actions=[]
    const p=panel('pages/Index','changeReaderVersion',{TabManager:{
      switchToContext(){p.activeTabId='library';p.openingPaper++},
      isTabOpen:()=>true,switchTab:id=>actions.push(id)
    },AfterReaderClose:class {constructor(fn){frame=fn}}})
    Object.assign(p,{activeTabType:'pdf',activeTabId:'pdf_1',activePdfArticleId:1,openingPaper:2,
      getUIContext:()=>({postFrameCallback(){}}),restorePdf:async()=>actions.push('restore')})
    const request=p.changeReaderVersion(1,{itemId:1},{itemId:1})
    assert.deepEqual(actions,[])
    if(interrupt)p.openingPaper++
    frame()
    await request
    assert.deepEqual(actions,interrupt?[]:['restore','pdf_1'])
    assert.equal(p.versionReturnPending,false)
  }
})
