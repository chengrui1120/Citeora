'use strict'

const {test} = require('node:test')
const assert = require('node:assert/strict')
const {stripTypeScriptTypes} = require('node:module')
const {DatabaseSync} = require('node:sqlite')
const source = file => require('node:fs').readFileSync(require('node:path').join(__dirname, '../../entry/src/main/ets/', file+'.ets'),'utf8')
const methods = (src, start, end) => {
  const a = src.indexOf(start), b = src.indexOf(end, a+1)
  assert.ok(a>=0 && b>a, start)
  return src.slice(a,b)
}
function load(name, body, deps={}) {
  return Function(...Object.keys(deps), stripTypeScriptTypes('class '+name+' {'+body+'}')+'\nreturn '+name)(...Object.values(deps))
}

function fixture(t) {
  const src=source('model/DBHelper'), db=new DatabaseSync(':memory:')
  t.after(()=>db.close())
  db.exec('CREATE TABLE local_articles(id INTEGER PRIMARY KEY, title TEXT, author TEXT, summary TEXT, publication TEXT, '+
    'doi TEXT, keywords TEXT, dateModified INTEGER, dateAdded INTEGER, year INTEGER, deletedAt INTEGER);'+
    'CREATE TABLE collection_articles(collectionId INTEGER,articleId INTEGER);')
  for(const key of ['SQL_CREATE_FTS_TABLE','SQL_FTS_INSERT_TRIGGER']) db.exec(src.split('const '+key+': string = ' + '\x60')[1].split('\x60')[0])
  const DB = load('DBHelper',methods(src,'  static matchesLibrarySearch(', '  static async searchLiteratureItems('))
  Object.assign(DB, {store:db,ftsAvailable:true,ITEM_COLUMNS:['id','title','dateAdded','year','deletedAt','summary'],
    safeQuerySql:async(sql,args)=>db.prepare(sql).get(...args),safeGoToNextRow:r=>!!r,safeClose:()=>{},safeGetLong:(r,k)=>r[k],
    queryLiteratureItemsFromSql: async(sql,args)=>db.prepare(sql).all(...args)})
  const add=db.prepare('INSERT INTO local_articles VALUES(?,?,?,?,?,?,?,?,?,?,?)')
  for(let i=1;i<=620;i++) {
    const title=i===1?'Aardvark':i%2?'Zebra':'zebra'
    add.run(i,title,'Wong',i%3?'Optical instrument':'Optics','Venue','','key',i,Math.ceil(i/5),i%5===0?0:i%2?2022:2015,0)
    if(i%4===1) db.prepare('INSERT INTO collection_articles VALUES(?,?)').run(8,i)
  }
  add.run(621,'100%_ signal','Wong','Only in abstract','Venue','','',621,100,2023,0)
  add.run(622,'zebra','Wong','Optical instrument','Venue','','',622,100,2023,10)
  add.run(623,'a','Wong','Optical instrument','Venue','','',623,100,2023,10)
  return {db,DB}
}

for(const [order,sql] of [[2,'title COLLATE NOCASE ASC,id ASC'],[-2,'title COLLATE NOCASE DESC,id DESC'],[3,'dateAdded ASC,id ASC']]){
  test('global sort keyset and real Index paging agree beyond 500 rows: '+sql,async t=>{
    const {db,DB}=fixture(t)
    const src=source('pages/Index')
    const Page=load('Page',methods(src,'  private async loadLocalArticles(', '  private loadMoreLocalArticles('),
      {DBHelper:DB,LOCAL_ARTICLE_PAGE_SIZE:200,$r:r=>r})
    const page=Object.assign(new Page(),{localYearOrder:order,localLoadToken:0,activeTabType:'library',activeTabId:'library',
      localSearchQuery:'',getCurrentCollectionId:()=>0,localArticles:[]})
    const expected=db.prepare('SELECT id FROM local_articles WHERE deletedAt=0 ORDER BY '+sql).all().map(r=>r.id)
    await page.loadLocalArticles()
    assert.deepEqual(page.localArticles.map(r=>r.id),expected.slice(0,200))
    for(let i=0;i<3;i++)await page.loadLocalArticles(false)
    assert.deepEqual(page.localArticles.map(r=>r.id),expected)
    await page.loadLocalArticles(true,true)
    assert.deepEqual(page.localArticles.map(r=>r.id),expected)
    const child=await DB.searchLibraryPage('Wong',8,false,null,500,order)
    assert.deepEqual(child.map(r=>r.id),expected.filter(id=>id%4===1&&id<=620))
  })
}

test('trash title and deletion date sorts use stable cursors',async t=>{
  const {DB}=fixture(t)
  for(const [order,ids] of [[2,[623,622]],[-2,[622,623]],[3,[622,623]]]){
    const a=await DB.searchLibraryPage('',0,true,null,1,order)
    const b=await DB.searchLibraryPage('',0,true,a[0],1,order)
    assert.deepEqual([a[0].id,b[0].id],ids)
  }
})

test('title and date directions use distinct page reloads and restore on category switches',()=>{
  const src=source('components/LocalArticleTable')
  const List=load('List',methods(src,'  private restoreOrder(', '  private firstVisible')+
    methods(src,'  private setSortField(', '  private getContextReadLabel('))
  const orders=[]
  const view=Object.assign(new List(),{onOrderChange:o=>orders.push(o),displayedArticles:[],updateDisplayedArticles(){}})
  for(const field of ['title','title','dateAdded','dateAdded','year','year'])view.setSortField(field)
  assert.deepEqual(orders,[2,-2,0,3,-1,1])
  for(const [code,field,ascending] of [[2,'title',true],[-2,'title',false],[3,'dateAdded',true],[0,'dateAdded',false]]){
    view.initialYearOrder=code
    view.restoreOrder()
    assert.deepEqual([view.sortField,view.sortAscending],[field,ascending])
  }
  const page=source('pages/Index')
  assert.ok(page.includes("getLayoutNumber('libraryOrder.' + nodeId"))
  assert.ok(page.includes("setLayoutNumber('libraryOrder.' + nodeId"))
})

test('real FTS5 filters apply before rank and page boundaries',async t=>{
  const {DB}=fixture(t)
  const rows=[]
  for(let offset=0;offset<620;offset+=80){
    const page=await DB.searchWorkspace('opt',2,0,0,1,offset)
    assert.equal(page.total,620)
    rows.push(...page.rows)
  }
  assert.equal(new Set(rows.map(r=>r.id)).size,620)
  assert.equal(rows[0].year,2022)
  assert.equal(rows.at(-1).year,0)
  const prefix=await DB.searchWorkspace('instr opt',2,1,8,0,0)
  assert.ok(prefix.total>80)
  assert.ok(prefix.rows.every(r=>r.id%4===1&&r.year===2022&&r.summary==='Optical instrument'))
  assert.equal((await DB.searchWorkspace('opt',1,0,0,0,0)).total,0)
  assert.equal((await DB.searchWorkspace('zebra',1,0,8,3,0)).total,154)
  assert.equal((await DB.searchWorkspace('',0,2,-1,2,0)).total,248)
  assert.equal((await DB.searchWorkspace('',0,0,0,0,0)).total,0)
})

test('literal fallback handles unavailable FTS and special characters without returning trash',async t=>{
  const {DB}=fixture(t)
  DB.ftsAvailable=false
  assert.equal((await DB.searchWorkspace('%_',1,0,0,0,0)).rows[0].id,621)
  assert.equal((await DB.searchWorkspace('ONG',0,0,0,0,0)).total,621)
  assert.equal((await DB.searchWorkspace("x' OR 1=1 --",0,0,0,0,0)).total,0)
})

test('cleared debounced search, switched filters and dismissed dialogs cannot restore stale hits',async()=>{
  const src=source('components/FtsSearchDialog')
  const queue=[],calls=[]
  const View=load('View',methods(src,'  private narrow(', '  @Builder'),{
    setTimeout:fn=>queue.push(fn),clearTimeout:()=>{},
    DBHelper:{searchWorkspace:()=>new Promise(r=>calls.push(r)), queryCollectionIdsByArticleId:async()=>[]}})
  const d=Object.assign(new View(),{generation:0,treeVersion:0,selection:0,period:0,field:0,order:0,category:0,
    controller:{close(){}},widthVp:360,zh:true})
  d.onQueryChange('test')
  d.onQueryChange('')
  queue.shift()()
  assert.equal(calls.length,0)
  d.onQueryChange('first')
  queue.shift()()
  d.period=1
  d.refresh()
  calls[1]({rows:[{id:2}],total:1})
  await Promise.resolve()
  calls[0]({rows:[{id:1}],total:1})
  await Promise.resolve()
  assert.equal(d.results[0].id,2)
  d.onQueryChange('third')
  queue.shift()()
  d.dismiss()
  calls[2]({rows:[{id:3}],total:1})
  await Promise.resolve()
  assert.deepEqual(d.results,[])
})

test('folded search uses one safe pane, the expanded device shares the width, desktop shows the tree',()=>{
  const src=source('components/FtsSearchDialog')
  const View=load('View',methods(src,'  private narrow(', '  @Builder'))
  const view=Object.assign(new View(),{fold:{expanded:false}})
  for(const [expanded,width,narrow,sidebar] of [[false,330,true,false],[true,780,false,false],
    [true,1000,false,false],[false,850,false,false],[false,1024,false,true]]) {
    view.fold.expanded=expanded
    view.widthVp=width
    assert.deepEqual([view.narrow(),view.facets()],[narrow,sidebar])
  }
  assert.ok(src.includes("this.fold.expanded ? '49%'"))
  assert.ok(src.includes('top: this.fold.top'))
  assert.ok(source('components/WebViewBrowser').includes('left: this.fullSize ? this.fold.left : 0'))
})

test('list-only shortcuts ignore editors and modified keys, use current selection and confirm before trash',async()=>{
  const src=source('components/LocalArticleTable')
  const KeyCode={KEYCODE_DPAD_UP:1,KEYCODE_DPAD_DOWN:2,KEYCODE_ENTER:3,KEYCODE_FORWARD_DEL:4,KEYCODE_DEL:5}
  const View=load('View',methods(src,'  private async confirmKeyboardDelete(', '  private setListWidth('),
    {KeyCode,KeyType:{Down:1},ScrollAlign:{CENTER:1},$r:r=>r})
  const events=[],pending=[]
  const v=Object.assign(new View(),{listScroller:{scrollToIndex(){}},displayedArticles:[{id:1,title:'One'},{id:2,title:'Two'}],
    firstVisible:0,selectedArticleId:1,onArticleClick:id=>events.push('select'+id),
    onArticleDoubleClick:id=>events.push('open'+id),onDeleteArticle:id=>events.push('trash'+id),
    getUIContext:()=>({getPromptAction:()=>({showDialog:()=>new Promise(r=>pending.push(r))})})})
  const key=(keyCode,ctrl=false)=>v.listKey({type:1,keyCode,getModifierKeyState:()=>ctrl})
  v.inputFocused=true
  for(const k of [1,2,3,4,5]) assert.equal(key(k),false)
  v.inputFocused=false
  assert.equal(key(2,true),false)
  assert.equal(key(2),true)
  assert.equal(key(3),false)
  v.selectedArticleId=2
  assert.equal(key(3),true)
  assert.equal(key(4),true)
  assert.equal(key(4),false)
  pending.shift()({index:0})
  await Promise.resolve()
  key(4)
  v.selectedArticleId=1
  pending.shift()({index:1})
  await Promise.resolve()
  assert.deepEqual(events,['select2','open2'])
  v.selectedArticleId=2
  key(4)
  pending.shift()({index:1})
  await Promise.resolve()
  assert.deepEqual(events,['select2','open2','trash2'])
  v.isTrashView=true
  assert.equal(key(4),false)
})

test('browser menu clamps both axes, respects tab/navigation and drops late JS callbacks',async()=>{
  const src=source('components/WebViewBrowser')
  const Menu=load('Menu',methods(src,'  private openBrowserContextMenu(', '  private onMenuTranslateSelection('))
  const calls=[]
  const menu=Object.assign(new Menu(),{isActive:true,menuRequest:0,translateGeneration:0,webAreaWidth:320,webAreaHeight:400,
    menuWidth:220,menuHeight:172,pageTranslationState:'none',translateEnabled:false,
    webController:{runJavaScript:()=>new Promise(r=>calls.push(r))}})
  menu.openBrowserContextMenu(0,0)
  menu.openBrowserContextMenu(318,399)
  assert.ok(menu.ctxMenuX+220<=320&&menu.ctxMenuY+172<=400)
  calls[1]('new')
  await Promise.resolve()
  assert.equal(menu.ctxSelectionText,'new')
  menu.closeBrowserContextMenu()
  calls[0]('old')
  await Promise.resolve()
  assert.equal(menu.ctxMenuVisible,false)
  menu.openBrowserContextMenu(24,55)
  menu.translateGeneration++
  calls[2]('stale')
  await Promise.resolve()
  assert.equal(menu.ctxSelectionText,'')
  menu.webAreaHeight=220
  menu.menuHeight=180
  menu.positionBrowserMenu()
  assert.ok(menu.ctxMenuY>=0&&menu.ctxMenuY+180<=220)
})

for(const dialog of ['AddFeedDialog','EditFeedDialog']){
  test(dialog+' keeps footer outside scrolling form and avoids fold insets',()=>{
    const src=source('components/'+dialog)
    const body=methods(src,'  private feedForm()', '  private async confirm')
    assert.ok(body.indexOf('Scroll()') < body.indexOf('TextInput('))
    assert.ok(body.indexOf('scrollBar(BarState.Auto)') < body.indexOf("Button($r('app.string.btn_cancel'))"))
    assert.ok(body.includes('top: this.fold.top')&&body.includes('right: this.fold.right'))
  })
}
