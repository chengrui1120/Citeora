'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const read = name => readFileSync(join(__dirname, '../../entry/src/main', name), 'utf8')
const source = name => read('ets/' + name + '.ets')
function load(code, result, env = {}) {
  const js = stripTypeScriptTypes(code.replace(/^import .*$/gm, '').replace(/^export /gm, ''))
  return Function(...Object.keys(env), js + '\nreturn ' + result)(...Object.values(env))
}
const { LayoutMetrics: Layout, FoldInsets } = load(source('utils/LayoutMetrics'), '{LayoutMetrics,FoldInsets}')
const src = source('pages/Index')
function pageMethods(start, end, env) {
  const a=src.indexOf(start), b=src.indexOf(end,a+1)
  assert.ok(a>=0 && b>a)
  const Page=load('class Page {'+src.slice(a,b)+'}', 'Page',env)
  return new Page()
}
for(const late of ['resolved','rejected','empty']) {
  test('a stale category export cannot replace a newer selection: '+late,async()=>{
    const first=Promise.withResolvers()
    const page=pageMethods('  private exportArticlesCitation(', '  private findLocalArticleById(', {
      DBHelper:{queryLiteratureItemsByCollectionIdKeysetPage:()=>first.promise},
      MAX_INTERACTIVE_CITATION_EXPORT_ITEMS:5000
    })
    page.citationRequest=0
    page.findLocalArticleById=id=>({id})
    const pending=page.exportCollectionCitations(7)
    page.exportArticlesCitation([2])
    assert.equal(page.showCitationDialog,true)
    page.showCitationDialog=false
    if(late==='rejected') first.reject(new Error('stale request'))
    else first.resolve(late==='empty'?[]:[{id:1,dateAdded:12}])
    await pending
    assert.deepEqual(page.citationArticles,[{id:2}])
    assert.equal(page.showCitationDialog,false)
  })
}
test('latest category export wins even when a prior page is still loading',async()=>{
  const first=Promise.withResolvers()
  const page=pageMethods('  private exportArticlesCitation(', '  private findLocalArticleById(', {
    DBHelper:{queryLiteratureItemsByCollectionIdKeysetPage:id=>id===7?first.promise:[{id:8,dateAdded:3}]},
    MAX_INTERACTIVE_CITATION_EXPORT_ITEMS:5000
  })
  page.citationRequest=0
  const pending=page.exportCollectionCitations(7)
  await page.exportCollectionCitations(8)
  first.resolve([{id:7,dateAdded:10}])
  await pending
  assert.equal(page.showCitationDialog,true)
  assert.equal(page.citationArticles[0].id,8)
})
for(const opened of [true,false]){
  test('manual transfer during an automatic sync probe keeps deferred retries, opened='+opened,async()=>{
    let locked=false
    const attempts=[]
    const page=pageMethods('  private async runAutoCloudSync(', '  private onDbInitError(',{
      PreferencesUtil:{isCloudSyncConfigured:()=>true,getCloudPushBlockedUntil:()=>0,
        getCloudRemoteEtag:()=>'v1',cloudTargetPrefix:()=>1},
      DBHelper:{hasPendingCloudSyncEvents:async()=>{locked=!opened;return !opened}},
      AppStorage:{get:()=>({})},hilog:{info(){},warn(){}},TAG:'',DOMAIN:0,
      CloudSyncService:{isSyncInProgress:()=>locked,hasRemoteLibraryChanged:async()=>{locked=true;return true},
        uploadArchive:async()=>{attempts.push('upload');return {success:false,message:'busy'}},
        cancelDeferredPullRetry:()=>attempts.push('cancel')}
    })
    page.scheduleAutoCloudSync=(delay,mode)=>attempts.push([delay,mode])
    await page.runAutoCloudSync(opened)
    assert.deepEqual(attempts,[[10000,opened]])
  })
}
const methods = src.slice(src.indexOf('  private drawerWidth('), src.indexOf('  @Builder\n  paneHandle('.replace(
  '\n', src.includes('\r\n') ? '\r\n' : '\n')))
function workspace(left = true) {
  const Workspace = load('class Workspace {' + methods + '}', 'Workspace',
    { LayoutMetrics: Layout, PreferencesUtil: { getIsLeftOpen: () => left } })
  return Object.assign(new Workspace(), { ui: new Layout(), isLeftOpen: left, isRightOpen: false,
    leftWidth: 260, rightWidth: 320, contentAreaWidth: 0, windowHeight: 0, isNarrowLayout: false,
    activeTabType: 'library', prefsInitialized: true, density: 0, textSize: 0, desktop: false })
}
for (const [width, height] of [[280,610],[320,480],[390,844],[568,320],[600,860],[768,1024],
  [840,620],[1024,768],[1280,800],[1440,900],[1920,1080]]) {
  test('workspace fits ' + width + '×' + height, () => {
    const p = workspace()
    p.measureWorkspace({width,height})
    const w = Layout.dialogWidth(width), h = Layout.dialogHeight(width,height)
    assert.ok(w <= width && h <= height && w > 0 && h > 0)
    assert.ok(p.drawerWidth() <= width && p.detailDrawerWidth() <= width)
    assert.equal(p.detailDrawerX() + p.detailDrawerWidth(), width)
    if (width < 600) {
      assert.equal(w, width)
      assert.ok(p.detailFloats() && !p.isLeftOpen)
    } else assert.ok(w < width && w <= 960 && h <= 660)
    if (width >= 1280) assert.deepEqual([w,h], [960,660])
    if (!p.detailFloats()) assert.ok(width - (p.isLeftOpen ? p.leftWidth : 0) - p.rightWidth >= 410)
  })
}
test('fold and expand preserve wide sidebar preference and allow height-only resize', () => {
  for (const left of [true,false]) {
    const p = workspace(left)
    p.measureWorkspace({width:1280,height:800})
    p.isRightOpen = true
    p.measureWorkspace({width:360,height:800})
    assert.equal(p.isLeftOpen,false)
    assert.equal(p.isRightOpen,false)
    p.isRightOpen = true
    p.measureWorkspace({width:360,height:398})
    assert.equal(p.windowHeight,398)
    assert.equal(p.isRightOpen,true)
    p.measureWorkspace({width:0,height:0})
    assert.equal(p.contentAreaWidth,360)
    p.measureWorkspace({width:1280,height:800})
    assert.equal(p.isLeftOpen,left)
  }
})
test('reader reserves more space than list, hidden sidebars do not consume space', () => {
  const p = workspace()
  p.measureWorkspace({width:1024,height:768})
  assert.equal(p.detailFloats(),false)
  p.activeTabType='pdf'
  assert.equal(p.detailFloats(),true)
  p.isLeftOpen=false
  assert.equal(p.detailFloats(),false)
})
test('persisted and dragged sidebar widths are clamped', () => {
  for (const [left, low, high, def] of [[true,224,380,260],[false,288,460,320]]) {
    for (const bad of [0, -1, NaN, Infinity]) assert.equal(Layout.sidebar(bad,left),def)
    assert.equal(Layout.sidebar(1,left),low)
    assert.equal(Layout.sidebar(4000,left),high)
    assert.equal(Layout.sidebar(303.5,left),304)
  }
})
test('density, font size and window size are independent; touch targets stay large', () => {
  for(const width of [320,600,840,1366]) {
    for(const density of [0,1,2,3]) {
      const smaller=new Layout(width,800,density,1)
      const larger=new Layout(width,800,density,2)
      assert.ok(larger.body > smaller.body && smaller.caption >= 12)
      assert.equal(larger.rowPadding,smaller.rowPadding)
      assert.ok(larger.control>=44 && larger.toolbar>=larger.control)
    }
  }
  assert.ok(new Layout(1280,800,1).tableRow>new Layout(1280,800,3).tableRow)
  assert.equal(new Layout(1280,800,0,0,true).control,36)
  assert.equal(new Layout(1280,800,1,0,true).control,44)
})
test('search entry keeps usable width beside a large result count and all three buttons', () => {
  for (const width of [280,320,359,360,390,600,720,1024,1440]) {
    for (const control of [34,36,44]) {
      const row = Layout.searchRow(width,control)
      assert.ok(row+16+(width>=360?control:0)<=width)
      assert.ok(row*0.76 - control*3 - 16 >= 52)
    }
  }
})
test('fold geometry uses physical pixels, ignores external and unusable creases', () => {
  assert.equal(FoldInsets.fromRect(1800,1600,880,0,40,1600,2).right,468)
  assert.equal(FoldInsets.fromRect(1800,1600,0,600,1800,40,2).top,328)
  assert.equal(FoldInsets.fromRect(1800,1600,600,0,20,1600,2).left,318)
  assert.equal(FoldInsets.fromRect(1800,1600,0,900,1800,20,2).bottom,358)
  for (const args of [[600,480,0,230,600,20,2],[800,800,820,0,20,800,1],
    [800,800,0,300,800,20,0],[800,800,-40,0,10,800,1]]) {
    assert.deepEqual(FoldInsets.fromRect(...args),new FoldInsets())
  }
})
test('fold monitor removes exact listeners and clears previously active half-fold padding', () => {
  const listeners=new Map()
  const events={on:(k,f)=>listeners.set(k,f),off:(k,f)=>{assert.equal(listeners.get(k),f);listeners.delete(k)}}
  let fold=3, screen=1, value
  const display={...events,isFoldable:()=>true,getFoldStatus:()=>fold,FoldStatus:{FOLD_STATUS_HALF_FOLDED:3},
    getDefaultDisplaySync:()=>({id:1,densityPixels:2}),
    getCurrentFoldCreaseRegion:()=>({displayId:1,creaseRects:[{left:0,top:900,width:1800,height:20}]})}
  const win={...events,getWindowProperties:()=>({displayId:screen,windowRect:{left:0,top:100,width:1800,height:1500}})}
  const monitor=load(source('utils/FoldMonitor'),'FoldMonitor',{display,FoldInsets,
    AppStorage:{setOrCreate:(k,v)=>{assert.equal(k,'foldInsets');value=v}}})
  monitor.start({getMainWindowSync:()=>win})
  assert.equal(value.bottom,358)
  screen=2;listeners.get('windowRectChange')()
  assert.deepEqual(value,new FoldInsets())
  screen=1;fold=1;listeners.get('foldStatusChange')()
  assert.deepEqual(value,new FoldInsets())
  monitor.stop()
  assert.equal(listeners.size,0)
})
test('adaptive strings exist once in all three resource sets', () => {
  const ids=new Set()
  for(const name of ['AppearanceOptions','TransferTaskOverlay','PdfReaderView','CitationExportDialog','BibKeyRules','BibKeyField']) {
    for (const [,key] of source('components/'+name).matchAll(/app\.string\.((?:ui_|transfer_ui_|reader_adapt_|export_ui_)\w+)/g)) ids.add(key)
  }
  assert.ok(ids.size>50)
  for (const lang of ['base','zh_CN','en_US']) {
    const entries=JSON.parse(read('resources/'+lang+'/element/string.json')).string
    for (const id of ids) assert.equal(entries.filter(x=>x.name===id && x.value.trim()).length,1,lang+' '+id)
  }
})
