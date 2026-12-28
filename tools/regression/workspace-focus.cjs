'use strict'
// Run native component handlers with measured dimensions, delayed I/O and
// in-memory SQLite. No site is visited and no preferences are persisted.
const {test}=require('node:test')
const assert=require('node:assert/strict')
const {readFileSync}=require('node:fs')
const {join}=require('node:path')
const {stripTypeScriptTypes}=require('node:module')
const {DatabaseSync}=require('node:sqlite')
const source=name=>readFileSync(join(__dirname,'../../entry/src/main/ets/',name+'.ets'),'utf8').replaceAll('\r','')
const code=(file,name)=>{
  const s=source(file), i=s.search(new RegExp('^  (?:private |static |async )*'+name+'\\(','m'))
  assert.ok(i>=0,file+'.'+name)
  return s.slice(i,s.indexOf('\n  }',i)+4)
}
function panel(file,names,deps={}){
  const methods=names.split(' ').map(name=>code(file,name)).join('\n')
  return Function(...Object.keys(deps),stripTypeScriptTypes('class View {\n'+methods+'\n}')+';return new View()')(...Object.values(deps))
}
const Layout=Function(stripTypeScriptTypes(source('utils/LayoutMetrics').replaceAll('export class','class'))+
  ';return LayoutMetrics')()
const keyboard={KeyType:{Down:1},KeyCode:{KEYCODE_DPAD_LEFT:1,KEYCODE_DPAD_RIGHT:2,KEYCODE_MOVE_HOME:3,
  KEYCODE_MOVE_END:4,KEYCODE_ENTER:5,KEYCODE_SPACE:6,KEYCODE_E:7}}
function header(){
  let offset=0,timer=0
  const pending=new Map(),focus=[]
  const screen=Object.assign(panel('components/WorkspaceHeader','tabWidth sizeStrip tabOffset revealActivePdfTab tabKey aboutToDisappear',{
    ...keyboard,setTimeout(fn){pending.set(++timer,fn);return timer},clearTimeout(id){pending.delete(id)}
  }),{stripWidth:0,activeId:'pdf_3',pdfTabs:Array.from({length:6},(_,i)=>({id:'pdf_'+(i+1)})),
    tabScroller:{currentOffset:()=>({xOffset:offset}),scrollTo:obj=>{offset=obj.xOffset}},
    switchPdf(id){this.activeId=id;this.revealActivePdfTab()},
    getUIContext:()=>({getFocusController:()=>({requestFocus:id=>focus.push(id)})})})
  return {screen,focus,offset:()=>offset,flush(){for(const fn of pending.values())fn();pending.clear()}}
}
for(const [name,width,desktop] of [['small phone',320,false],['phone',360,false],['landscape',640,false],
  ['fold',760,false],['tablet',820,false],['desktop',1440,true]]){
  test(name+' fully reveals the active PDF on selection and viewport resize',()=>{
    const {screen:s,offset,flush}=header()
    const control=new Layout(width,720,0,0,desktop).control
    const context=width<440?control:width<600?Math.min(128,width*.27):174
    const available=Math.floor(width-16-control*3-15-5-context)
    for(const w of [available,100,available,305,95,640]){
      s.sizeStrip(w)
      for(const i of [2,5,0,1,3]){
        s.switchPdf(s.pdfTabs[i].id)
        flush()
        const start=i*(s.tabWidth()+3)
        assert.ok(offset()<=start)
        assert.ok(start+s.tabWidth()<=offset()+w)
      }
    }
  })
}
test('keyboard tab movement follows focus and ignores global shortcuts and cancelled reveals',()=>{
  const {screen:s,offset,flush,focus}=header()
  s.sizeStrip(150)
  const key=(keyCode,ctrl=false)=>s.tabKey(s.activeId,{type:1,keyCode,getModifierKeyState:([k])=>k==='Ctrl'&&ctrl})
  assert.equal(key(2,true),false)
  for(const [n,id] of [[2,4],[1,3],[3,1],[4,6]]){
    assert.ok(key(n))
    assert.equal(s.activeId,'pdf_'+id)
    assert.equal(focus.at(-1),'workspace_tab_pdf_'+id)
  }
  s.aboutToDisappear()
  flush()
  assert.equal(offset(),0)
})

test('short list keeps one search row and returns to normal toolbars without changing the query',()=>{
  const view=Object.assign(panel('components/LocalArticleTable','measureList setListWidth'),{searchQuery:'signal'})
  for(const [w,h,short] of [[320,182,true],[360,164,true],[760,210,true],[440,265,false],[360,610,false]]){
    view.measureList(w,h)
    assert.equal(!!view.shortPanel,short)
    assert.equal(view.searchQuery,'signal')
    if(short)assert.ok(h-new Layout(w,h).toolbar-1>=80)
  }
  view.measureList(320,175)
  view.measureList(0,0)
  assert.equal(view.shortPanel,true)
})

test('default settings detail survives shrinking, explicit back returns to the phone directory',()=>{
  const v=Object.assign(panel('components/StorageSettingsDialog','retainSection currentSection selectSection dualPane back',
    {Edge:{Top:1}}),{windowWidth:360,sectionIndex:-1,sectionScroll:{scrollEdge(){}}})
  for(const [w,expected] of [[360,-1],[820,0],[640,0],[360,0]]){
    v.windowWidth=w;v.retainSection()
    assert.equal(v.currentSection(),expected)
  }
  v.back()
  assert.equal(v.currentSection(),-1)
  v.selectSection(6)
  for (const width of [680,819,1440,325]){
    v.windowWidth=width;v.retainSection()
    assert.equal(v.currentSection(),6)
  }
})

function website(t){
  const db=new DatabaseSync(':memory:')
  t.after(()=>db.close())
  const sql=source('model/DBHelper').split('const SQL_CREATE_WEBSITES_TABLE: string = '+String.fromCharCode(96))[1].split(String.fromCharCode(96))[0]
  db.exec(sql)
  const writes={insertWebsite:async site=>db.prepare('INSERT INTO websites(name,url) VALUES (?,?)').run(site.name,site.url).lastInsertRowid}
  const callbacks=[]
  const dialog=Object.assign(panel('components/AddWebsiteDialog',
    'aboutToAppear aboutToDisappear close websiteUrl confirmAddWebsite',{
      url:{URL:{parseURL:s=>new URL(s)}},DBHelper:writes,Website:class Website{},
      hilog:{error(){}},DOMAIN:0,TAG:'',$r:k=>k
    }),{attempt:0,nameInput:' Guide ',urlInput:' HTTPS://Example.ORG/guide ',controller:{close(){callbacks.push('close')}},
      onWebsiteAdded:(id,name,url)=>callbacks.push([id,name,url])})
  dialog.aboutToAppear()
  return {dialog,writes,callbacks,db}
}
test('website double submit writes once and rejects incomplete or malformed addresses',async t=>{
  const {dialog:d,callbacks,db}=website(t)
  for(const addr of ['https://','https:///foo','https://?q=a','https://invalid host','http://example.org',
    'https://bad:100000','https://[abc','https://.','https://bad\\test']){
    assert.equal(d.websiteUrl(addr),'',addr)
  }
  assert.equal(d.websiteUrl('https://[::1]:444/a'),'https://[::1]:444/a')
  await Promise.all([d.confirmAddWebsite(),d.confirmAddWebsite()])
  assert.equal(db.prepare('SELECT COUNT(*) AS n FROM websites').get().n,1)
  assert.deepEqual(callbacks,['close',[1,'Guide','https://example.org/guide']])
})
test('a failed website save is retryable, a dismissed dialog cannot activate a late tab',async t=>{
  const {dialog:d,writes,callbacks}=website(t)
  writes.insertWebsite=async()=>-1
  await d.confirmAddWebsite()
  assert.equal(d.saving,false)
  assert.match(d.errorMsg,/save_failed/)
  const gate=Promise.withResolvers()
  writes.insertWebsite=()=>gate.promise
  const save=d.confirmAddWebsite()
  d.close()
  assert.deepEqual(callbacks,[])
  d.aboutToDisappear()
  d.aboutToAppear()
  gate.resolve(5)
  await save
  assert.deepEqual(callbacks,[])
  await d.confirmAddWebsite()
  assert.equal(callbacks.length,2)
})

function workspace(){
  const events=[]
  const db=panel('model/DBHelper','matchesLibrarySearch').constructor
  const item=id=>({id,title:'paper '+id,clone(){return item(id)}})
  db.queryActiveLiteratureItemById=async id=>item(id)
  db.queryCollectionIdsByArticleId=async()=>[2]
  const prefs={getIsRightOpen:()=>false,getSelectedLocalArticleId:()=>11,getLayoutNumber:()=>0,
    setSelectedNodeId(){},setSelectedLocalArticleId:id=>events.push('saved='+id)}
  const view=Object.assign(panel('pages/Index',
    'onActiveTabChanged restoreSelectedLocalArticle savedInScope getCurrentCollectionId clearLibrarySelection '+
    'visibleLibrarySelection findLocalArticleById onLocalSearchChange workspaceKey modalOpen handleLocalArticleClick selectSearchResult',
    {...keyboard,AppStorage:{get:()=>false},DBHelper:db,PreferencesUtil:prefs,LocalArticle:class LocalArticle{},
      ReadStatus:{Unread:0},hilog:{warn(){},error(){}},TAG:'',DOMAIN:0,setTimeout:()=>1}),{
    activeTabType:'collection',activeTabId:'col_2',libraryScope:'col_1',selectedLocalArticleId:11,
    selectedLocalArticle:item(11),localArticles:[item(11)],localSearchQuery:'',localDataVersion:0,selectionToken:0,
    localArticleRestored:true,exportIntent:0,openingPaper:0,globalPreviewId:0,selectedFeedId:0,isLibraryView:true,
    rssFilters:new Map(),rssOffsets:new Map(),rightPaneMode:'detail',isRightOpen:false,detailFloats:()=>false,
    cancelLocalSearch(){},clearArticleReadTimer(){},bumpSelectedNodeVersion(){},loadLocalArticles(){},
    exportCurrent:id=>events.push(id)
  })
  const shortcut=()=>view.workspaceKey({type:1,keyCode:7,getModifierKeyState:([k])=>k==='Ctrl'})
  return {view,events,db,prefs,shortcut,item}
}
test('Ctrl+E cannot export a prior category during loading or after switching categories',async()=>{
  const {view:v,events,shortcut,item}=workspace()
  v.onActiveTabChanged({id:'col_2',type:'collection'})
  assert.equal(v.selectedLocalArticleId,0)
  assert.equal(v.localArticles.length,0)
  assert.equal(shortcut(),false)
  v.localArticles=[item(23)]
  assert.equal(shortcut(),false)
  await v.handleLocalArticleClick(23)
  assert.equal(shortcut(),true)
  assert.deepEqual(events,[23])
})
test('filtering ignores late selection, preserves matching rows and protects off-page preview intent',async()=>{
  const {view:v,events,shortcut,item,db}=workspace()
  v.onLocalSearchChange('pApEr')
  assert.equal(shortcut(),true)
  const gate=Promise.withResolvers()
  db.queryActiveLiteratureItemById=()=>gate.promise
  const old=v.handleLocalArticleClick(11)
  v.onLocalSearchChange('missing')
  gate.resolve(item(11))
  await old
  assert.equal(v.selectedLocalArticleId,0)
  assert.equal(shortcut(),false)
  db.queryActiveLiteratureItemById=async id=>item(id)
  v.selectSearchResult(92)
  await new Promise(setImmediate)
  assert.equal(shortcut(),true)
  v.isRightOpen=false
  assert.equal(shortcut(),false)
  assert.deepEqual(events,[11,92])
})
test('the inspector restores only a matching selection and respects the desktop preference and floating mode',async()=>{
  for (const visible of [false,true])for(const floating of [false,true])for(const member of [false,true]){
    const {view:v,prefs,db}=workspace()
    Object.assign(v,{localArticleRestored:false,selectedLocalArticleId:0,detailFloats:()=>floating})
    prefs.getIsRightOpen=()=>visible
    db.queryCollectionIdsByArticleId=async()=>member?[2]:[3]
    await v.restoreSelectedLocalArticle()
    assert.equal(v.selectedLocalArticleId,member?11:0)
    assert.equal(v.isRightOpen,visible&&!floating&&member)
  }
})
test('Ctrl+E waits for the latest row selection within a category, including overlapping requests',async()=>{
  const {view:v,events,shortcut,item,db}=workspace()
  v.localArticles=[item(11),item(23),item(37)]
  const first=Promise.withResolvers(),second=Promise.withResolvers()
  db.queryActiveLiteratureItemById=id=>id===23?first.promise:second.promise
  const a=v.handleLocalArticleClick(23)
  assert.equal(shortcut(),false)
  const b=v.handleLocalArticleClick(37)
  first.resolve(item(23))
  await a
  assert.equal(v.selectedLocalArticleId,11)
  assert.equal(shortcut(),false)
  second.resolve(item(37))
  await b
  assert.equal(shortcut(),true)
  assert.deepEqual(events,[37])
})
test('failed and superseded row requests release the visible selection for shortcuts',async()=>{
  const {view:v,events,shortcut,item,db}=workspace()
  v.localArticles=[item(11),item(23)]
  db.queryActiveLiteratureItemById=async()=>{throw new Error('read failed')}
  await v.handleLocalArticleClick(23)
  assert.equal(shortcut(),true)
  const gate=Promise.withResolvers()
  db.queryActiveLiteratureItemById=()=>gate.promise
  const pending=v.handleLocalArticleClick(23)
  assert.equal(shortcut(),false)
  v.onLocalSearchChange('paper 11')
  assert.equal(shortcut(),true)
  gate.resolve(item(23))
  await pending
  assert.equal(v.selectedLocalArticleId,11)
  assert.deepEqual(events,[11,11])
})
