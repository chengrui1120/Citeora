'use strict'
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {stripTypeScriptTypes} = require('node:module')
const fs = require('node:fs')
const path = require('node:path')
const source = name => fs.readFileSync(path.join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
const index = source('pages/Index')
function part(start, end, src = index) {
  const a = src.indexOf(start), b = src.indexOf(end, a + 1)
  assert(a >= 0 && b > a, start)
  return src.slice(a, b)
}
function load(src, name, env) {
  return Function(...Object.keys(env), stripTypeScriptTypes(src.replace(/^import .*$/gm,'').replace(/^export /gm,'')) +
    '\nreturn ' + name)(...Object.values(env))
}
const tick = () => new Promise(setImmediate)
const noop = () => {}
const hilog = {warn:noop, error:noop, info:noop}
test('batch DOI enrichment uses the captured version, skips conflicts and refreshes remaining writes',async()=>{
  const data=[1,2].map(id=>({...row(id),doi:'demo-'+id,author:'',volume:'',issue:'',pages:'',summary:'',
    publication:'',publisher:'',itemType:'journalArticle'}))
  const calls=[]
  const Page=load('class Page {'+index.slice(index.indexOf('  private async batchFillMissingAuthors()')), 'Page',{
    DBHelper:{
      queryArticlesMissingAuthorPage:async()=>data,
      saveArticleMetadata:async(before,change,strict)=>{
        calls.push([before.id,before.author,change.author,strict])
        if(before.id===1) throw Error('metadata_conflict')
      }
    },
    DoiService:{fetchMetadataByDoiEnhanced:async doi=>({...data[doi==='demo-1'?0:1],author:'remote'})},
    I18nUtil:{format:()=>''},$r:()=>({}),hilog,TAG:'',DOMAIN:0
  })
  const page=Object.assign(new Page(),{showToast:noop,localDataVersion:0,getUIContext:()=>({getHostContext:noop})})
  await page.batchFillMissingAuthors()
  assert.deepEqual(calls,[[1,'','remote',true],[2,'','remote',true]])
  assert.equal(page.localDataVersion,1)
  assert.equal(page.batchAuthorFillRunning,false)
})
function preferences() {
  const kv=new Map(), version=new Map()
  const Pref=load(source('utils/PreferencesUtil'),'PreferencesUtil',{
    AppStorage:{get:k=>version.get(k),setOrCreate:(k,v)=>version.set(k,v)},hilog,
    Sha256Compat:{hashSmallStringSync:s=>require('node:crypto').createHash('sha256').update(s).digest('hex')}
  })
  Pref.prefs={getSync:(k,d)=>kv.has(k)?kv.get(k):d,putSync:(k,v)=>kv.set(k,v),
    hasSync:k=>kv.has(k),flush:async()=>{}}
  Pref.setCloudUser('demo')
  Pref.setCloudAppPassword('example')
  return {Pref,kv,version}
}
test('connection, automatic sync, history and conflict choices follow the selected remote',()=>{
  const {Pref,kv,version}=preferences()
  kv.set('cloudAutoSyncEnabled',false)
  kv.set('cloudConflictStrategy','local')
  kv.set('cloudActivityLog','123|history')
  kv.set('cloudConnectedFlag',true)
  Pref.scopeWebDavPreferences()
  assert.equal(Pref.getCloudConnectedFlag(),false)
  Pref.setCloudLastSuccess(100,'dev')
  assert.equal(Pref.getCloudConnectedFlag(),true)
  Pref.setCloudConnectedFlag(false)
  assert.equal(Pref.getCloudConnectedFlag(),false)
  assert.equal(Pref.getCloudConflictStrategy(),'local')
  assert.equal(Pref.isCloudSyncConfigured(true),false)
  assert.equal(Pref.isCloudSyncConfigured(),true)
  Pref.setCloudRemoteDir('B')
  Pref.scopeWebDavPreferences()
  assert.equal(Pref.getCloudConflictStrategy(),'ask')
  assert.deepEqual(Pref.getCloudActivityLog(),[])
  assert.equal(Pref.getCloudAutoSyncEnabled(),true)
  Pref.setCloudConnectedFlag(true)
  Pref.setCloudConflictStrategy('cloud')
  Pref.setCloudAutoSyncEnabled(false)
  assert.equal(version.get('cloudAutoPolicyVersion'),1)
  Pref.setCloudProvider('huawei')
  assert.equal(Pref.getCloudConnectedFlag(),false)
  assert.equal(Pref.getCloudConflictStrategy(),'ask')
  assert.equal(Pref.getCloudAutoSyncEnabled(),true)
  Pref.setCloudProvider('webdav')
  Pref.setCloudRemoteDir('Citeora')
  assert.deepEqual(Pref.getCloudActivityLog(),['123|history'])
  assert.equal(Pref.getCloudConflictStrategy(),'local')
})
for(const change of ['disable','target']){
  test('automatic launch rechecks policy after an awaited probe: '+change,async()=>{
    const {Pref}=preferences()
    const gate=Promise.withResolvers(),runs=[]
    const Page=load('class Page {'+part('  private onAutoPolicyChanged()', '  private onDbInitError(')+'}', 'Page',{
      PreferencesUtil:Pref,AppStorage:{get:()=>({})},DBHelper:{hasPendingCloudSyncEvents:()=>gate.promise},
      CloudSyncService:{isSyncInProgress:()=>false,uploadArchive:()=>runs.push('upload')},
      hilog,TAG:'',DOMAIN:0,setTimeout:()=>runs.push('scheduled'),clearTimeout:()=>runs.push('cancelled')
    })
    const page=Object.assign(new Page(),{prefsReady:1,dbReady:1,autoCloudSyncTimerId:11})
    const pending=page.runAutoCloudSync()
    if(change==='disable'){
      Pref.setCloudAutoSyncEnabled(false)
      page.onAutoPolicyChanged()
    } else Pref.setCloudRemoteDir('new')
    gate.resolve(true)
    await pending
    assert.deepEqual(runs,change==='disable'?['cancelled']:[])
  })
}
test('tablet temporarily hides navigation, phone uses the window width and desktop keeps three panes',()=>{
  const LayoutMetrics=load(source('utils/LayoutMetrics'),'LayoutMetrics',{})
  const Page=load('class Page {'+part('  private drawerWidth()', '  private measureWorkspace(')+'}', 'Page',{LayoutMetrics})
  const page=Object.assign(new Page(),{leftWidth:260,rightWidth:350,activeTabType:'library',
    isLeftOpen:true,isRightOpen:true,isNarrowLayout:false})
  for(const width of [320,390,480,768,820,1024,1280]){
    page.contentAreaWidth=width
    page.isNarrowLayout=width<670
    if(width<520){assert(page.detailFloats());assert.equal(page.detailDrawerWidth(),width)}
    else {
      assert.equal(page.navigationVisible(),width>=1020)
      assert(!page.detailFloats())
      assert(page.isLeftOpen)
    }
  }
})
const row = (id, title = 'article ' + id) => ({id, title, author:'A', dateAdded:id, year:2025,
  dateModified:1, readStatus:1, deletedAt:0, clone(){return {...this}}})
function workspace(count=5) {
  const db = Array.from({length:count}, (_,i)=>row(count-i))
  const tabLabels = new Map(), closed = [], errors = [], pdf = []
  const storage = {syncLibraryStructure:async()=>true}
  const query = {
    queryLocalArticleById:async id=>db.find(x=>x.id===id)??null,
    queryActiveLiteratureItemById:async id=>db.find(x=>x.id===id&&!x.deletedAt)??null,
    queryLiteratureItemsKeysetPage:async (stamp,id,limit)=>db.filter(x=>!x.deletedAt&&(!id||id>x.id)).slice(0,limit)
  }
  const Page=load('class Page {\n'+[
    part('  private get isLibraryView()', '  private async onBibKeyVersionChanged('),
    part('  private async loadLocalArticles(', '  private loadMoreLocalArticles('),
    part('  private async handleLocalArticleUpdated(', '  private editLocalArticle('),
    part('  private editLocalArticle(', '  private async batchFillMissingAuthors('),
    part('  private async handleLocalArticleClick(', '  private async readableLocalPdf('),
    part('  private statusReadRequests:', '  private async markLocalArticleReadStatus('),
    part('  private async loadPdfInspector(', '  private drawerWidth(')
  ].join('\n')+'\n}', 'Page', {
    DBHelper:query, StorageService:storage, AppStorage:{get:()=>({})},
    TabManager:{updateTabLabel:(key,label)=>tabLabels.set(key,label),closeTab:key=>closed.push(key),getPdfTabs:()=>pdf},
    LOCAL_ARTICLE_PAGE_SIZE:200, ReadStatus:{Unread:0}, LocalArticle:class{}, $r:x=>x, hilog,TAG:'',DOMAIN:0
  })
  const page=Object.assign(new Page(),{tabRestored:true, activeTabType:'library',activeTabId:'library',
    selectedLocalArticleId:1,selectedLocalArticle:row(1,'old'),localDataVersion:1,localLoadToken:0,
    selectionToken:0,localSearchQuery:'',localArticles:db.map(x=>x.clone()),isRightOpen:true,
    showToast:text=>errors.push(text),getCurrentCollectionId:()=>0})
  return {page,db,query,tabLabels,storage,closed,errors,pdf}
}
test('a saved title reaches the list, inspector, tab and version before external projection completes',async()=>{
  const {page,storage,tabLabels,errors} = workspace()
  const gate=Promise.withResolvers()
  storage.syncLibraryStructure=()=>gate.promise
  const before=page.localArticles
  const saving=page.handleLocalArticleUpdated(1)
  await tick()
  assert.notEqual(page.localArticles,before)
  assert.equal(page.localArticles.at(-1).title,'article 1')
  assert.equal(page.selectedLocalArticle.title,'article 1')
  assert.equal(tabLabels.get('pdf_1'),'article 1')
  assert.equal(page.localDataVersion,2)
  gate.reject(Error('offline'))
  await saving
  assert.equal(errors.length,1)
  assert.equal(page.selectedLocalArticle.title,'article 1')
})
test('an older read cannot roll back a second save of the same article',async()=>{
  const {page,query,tabLabels}=workspace()
  const gate=Promise.withResolvers()
  query.queryLocalArticleById=()=>gate.promise
  const first=page.handleLocalArticleUpdated(1)
  query.queryLocalArticleById=async()=>row(1,'current')
  await page.handleLocalArticleUpdated(1)
  gate.resolve(row(1,'old'))
  await first
  assert.equal(page.selectedLocalArticle.title,'current')
  assert.equal(page.localArticles.at(-1).title,'current')
  assert.equal(tabLabels.get('pdf_1'),'current')
})
test('late read-status responses cannot revert the newest status or overwrite new metadata',async()=>{
  const {page,query}=workspace()
  const gate=Promise.withResolvers()
  query.updateLiteratureReadStatus=async()=>{}
  query.queryActiveLiteratureItemById=()=>gate.promise
  const first=page.saveLocalReadStatus(1,1,true)
  await tick()
  page.selectedLocalArticle.title='my edit'
  query.queryActiveLiteratureItemById=async()=>({...row(1),readStatus:2})
  await page.saveLocalReadStatus(1,2,false)
  gate.resolve(row(1))
  await first
  assert.equal(page.selectedLocalArticle.title,'my edit')
  assert.equal(page.selectedLocalArticle.readStatus,2)
  assert.equal(page.localArticles.at(-1).readStatus,2)
  assert.equal(page.statusReadRequests.size,0)
})
for(const active of ['library','pdf']) {
  test('cloud rename updates the open inspector and PDF tabs without changing context in '+active,async()=>{
    const {page,pdf,tabLabels,db}=workspace()
    pdf.push({articleId:1},{articleId:2})
    if(active==='pdf') Object.assign(page,{activeTabType:active,activeTabId:'pdf_1',activePdfArticleId:1})
    db[4].title='remote version'
    page.onLocalDataVersionChanged()
    await tick()
    assert.equal(page.selectedLocalArticle.title,'remote version')
    assert.equal(tabLabels.get('pdf_1'),'remote version')
    assert.equal(tabLabels.get('pdf_2'),'article 2')
    if(active==='library')assert.equal(page.localArticles.at(-1).title,'remote version')
    assert.equal(page.activeTabType,active)
    assert.equal(page.isRightOpen,true)
  })
}
for(const action of ['trash','remove']) {
  test('cloud '+action+' clears a deleted selection and closes its PDF',async()=>{
    const {page,db,closed}=workspace()
    if(action==='remove')db.pop()
    else db.at(-1).deletedAt=500
    page.onLocalDataVersionChanged()
    await tick()
    assert.equal(page.selectedLocalArticleId,0)
    assert.equal(page.isRightOpen,false)
    assert(!page.localArticles.some(x=>x.id===1))
    assert.deepEqual(closed,['pdf_1'])
  })
}
test('refresh preserves deep filtered paging and year order, including the next cursor',async()=>{
  const {page,db,query}=workspace(805)
  page.localArticles=page.localArticles.slice(0,600)
  page.localSearchQuery='article'
  page.localYearOrder=-1
  const cursors=[]
  query.searchLibraryPage=async(q,c,t,cur,n,order)=>{
    assert.deepEqual([q,c,t,n,order],['article',0,false,201,-1])
    cursors.push(cur?.id)
    return db.filter(x=>!cur||x.id<cur.id).slice(0,n)
  }
  page.onLocalDataVersionChanged()
  await tick()
  assert.equal(page.localArticles.length,600)
  assert.equal(page.localHasMore,true)
  await page.loadLocalArticles(false)
  assert.equal(page.localArticles.length,800)
  assert.deepEqual(cursors,[undefined,606,406,206])
  assert.equal(new Set(page.localArticles.map(x=>x.id)).size,800)
  assert.equal(page.selectedLocalArticle.id,1)
})
test('rows clicked during refresh resolve from the database, never from the stale list',async()=>{
  const {page,db,query}=workspace()
  const gate=Promise.withResolvers()
  query.queryLiteratureItemsKeysetPage=()=>gate.promise
  db[0].title='remote'
  page.onLocalDataVersionChanged()
  await page.handleLocalArticleClick(5)
  gate.resolve(db)
  await tick()
  assert.equal(page.selectedLocalArticle.title,'remote')
})
test('a deleted row left on screen during search cannot be selected or suppress a pending deletion',async()=>{
  const {page,db,query}=workspace()
  db.pop()
  const gate=Promise.withResolvers()
  query.queryLocalArticleById=()=>gate.promise
  page.onLocalDataVersionChanged()
  page.localLoadToken++
  page.localSearchQuery='article'
  await page.handleLocalArticleClick(1)
  gate.resolve(null)
  await tick()
  assert.equal(page.selectedLocalArticleId,0)
  assert.equal(page.isRightOpen,false)
})
test('context editing invalidates delayed selections and never marks an unread paper or edits a deleted row',async()=>{
  const {page,db,query}=workspace()
  const gate=Promise.withResolvers()
  query.queryActiveLiteratureItemById=async id=>id===1?gate.promise:db.find(row=>row.id===id)??null
  const first=page.handleLocalArticleClick(1,true)
  db[3].readStatus=0
  page.editLocalArticle(2)
  await tick()
  gate.resolve(row(1))
  await first
  assert.equal(page.selectedLocalArticleId,2)
  assert.equal(page.selectedLocalArticle.readStatus,0)
  db.shift()
  page.editLocalArticle(5)
  await tick()
  assert.equal(page.selectedLocalArticleId,2)
})
test('a slow initial PDF read cannot replace a merged article',async()=>{
  const {page,query}=workspace()
  Object.assign(page,{activeTabType:'pdf',activeTabId:'pdf_1',activePdfArticleId:1})
  const gate=Promise.withResolvers()
  query.queryLocalArticleById=()=>gate.promise
  const load=page.loadPdfInspector(1)
  query.queryLocalArticleById=async()=>row(1,'new')
  page.localDataVersion++
  page.onLocalDataVersionChanged()
  await tick()
  gate.resolve(row(1,'old'))
  await load
  assert.equal(page.selectedLocalArticle.title,'new')
})
test('collection rename updates list and workspace caption while keeping a filtered selection',async()=>{
  const {page,db,query,tabLabels}=workspace()
  Object.assign(page,{activeTabType:'collection',activeTabId:'col_3',localSearchQuery:'article',getCurrentCollectionId:()=>3})
  query.searchLibraryPage=()=>db
  query.queryCollectionById=id=>({id,name:'new caption'})
  page.onLocalDataVersionChanged()
  await tick()
  assert.equal(page.localFeedTitle,'new caption')
  assert.equal(tabLabels.get('col_3'),'new caption')
  assert.equal(page.localSearchQuery,'article')
  assert.equal(page.selectedLocalArticle.id,1)
})
test('cloud notifications refresh read-only notes without dropping editor input or failed saves',()=>{
  const src=source('components/NotesSidePanel')
  const Panel=load('class Panel {'+part('  private onLibraryChanged()', '  private onArticleChanged()',src)+'}', 'Panel',{})
  const calls=[]
  const view=Object.assign(new Panel(),{currentArticleId:8,loadFor:id=>calls.push(id)})
  for(const key of ['saveFailed','editing','pendingDirty']){
    view[key]=true
    view.onLibraryChanged()
    view[key]=false
  }
  assert.deepEqual(calls,[])
  view.onLibraryChanged()
  assert.deepEqual(calls,[8])
})
test('automatic probes wait if the user enters WebDAV settings, including while pending changes load',async()=>{
  const {Pref}=preferences()
  let editing=false
  const calls=[]
  const Page=load('class Page {'+part('  private async runAutoCloudSync(', '  private onDbInitError(')+'}', 'Page',{
    PreferencesUtil:Pref,AppStorage:{get:k=>k==='cloudEditing'?editing:{}},
    DBHelper:{hasPendingCloudSyncEvents:async()=>{editing=true;return true}},
    CloudSyncService:{isSyncInProgress:()=>false,uploadArchive:()=>calls.push('upload')},hilog,TAG:'',DOMAIN:0
  })
  const page=Object.assign(new Page(),{scheduleAutoCloudSync:delay=>calls.push(delay)})
  await page.runAutoCloudSync()
  await page.runAutoCloudSync()
  assert.deepEqual(calls,[10000,10000])
})
test('lazy rows reflect edits even for backdated records, and keep the visible paper anchored',()=>{
  const src=source('components/LocalArticleTable')
  const Table=load('class Table {'+part('  private firstVisible:', '  private onFocusSearchChanged()',src)+'}',
    'Table',{ScrollAlign:{START:0}})
  const calls=[]
  const table=Object.assign(new Table(),{firstVisible:1,displayedArticles:[row(2),row(1)],
    listScroller:{scrollToIndex:i=>calls.push(i)},updateDisplayedArticles(){this.displayedArticles.unshift(row(3))}})
  table.onArticlesChanged()
  assert.deepEqual(calls,[2])
  for(const field of ['title','author','publication','year']){
    assert.notEqual(table.visibleRowKey(row(1)),table.visibleRowKey({...row(1),[field]:2026}))
  }
})
