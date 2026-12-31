'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const file = name => readFileSync(join(__dirname, '../../entry/src/main',name),'utf8').replaceAll('\r','')
const src = name => file('ets/'+name+'.ets')
const load = (body, name, env={}) => Function(...Object.keys(env),stripTypeScriptTypes(
  body.replace(/^import .*$/gm,'').replace(/^export /gm,''))+'\nreturn '+name)(...Object.values(env))
const {LayoutMetrics:L, FoldInsets} = load(src('utils/LayoutMetrics'), '({LayoutMetrics,FoldInsets})')
const view = src('pages/Index')
const slice = (s,a,b) => {const i=s.indexOf(a),j=s.indexOf(b,i+1);assert.ok(i>=0&&j>i,a);return s.slice(i,j)}
function device(type='phone'){
  const prefs=new Map(),published=new Map(),requests=[],attempts=[]
  const hooks = {async flush(){},async apply(n){},mode:8,physical:0,fold:false}
  const storage = {setOrCreate:(k,v)=>published.set(k,v),get:k=>published.get(k)}
  const ui={getWindowName:()=> 'MainWindow'}
  const window = {
    Orientation:{PORTRAIT:1,LANDSCAPE:2,PORTRAIT_INVERTED:3,LANDSCAPE_INVERTED:4,AUTO_ROTATION:5,AUTO_ROTATION_RESTRICTED:8},
    findWindow:name=>{
      assert.equal(name,'MainWindow')
      return {getPreferredOrientation:()=>hooks.mode,getWindowProperties:()=>({displayId:7}),
        async setPreferredOrientation(mode){attempts.push(mode);await hooks.apply(mode);hooks.mode=mode;requests.push(mode)}}
    }
  }
  const display={Orientation:{PORTRAIT:0,LANDSCAPE:1,PORTRAIT_INVERTED:2,LANDSCAPE_INVERTED:3},
    isFoldable:()=>hooks.fold,getDisplayByIdSync:id=>{assert.equal(id,7);return {orientation:hooks.physical}}}
  const PreferencesUtil=load(src('utils/PreferencesUtil'),'PreferencesUtil',{AppStorage:storage,hilog:{warn(){}}})
  PreferencesUtil.prefs={getSync:(k,f)=>prefs.get(k)??f,putSync:(k,v)=>prefs.set(k,v),flush:()=>hooks.flush()}
  const policy=load(src('utils/DisplayPolicy'),'DisplayPolicy',{window,display,LayoutMetrics:L,deviceInfo:{deviceType:type},
    PreferencesUtil,AppStorage:storage})
  const fold=load(src('utils/FoldMonitor'),'FoldMonitor',{display,LayoutMetrics:L,FoldInsets,AppStorage:storage})
  return {policy,prefs,published,hooks,ui,requests,attempts,fold,PreferencesUtil}
}
test('system rotation default uses the control panel switch, explicit auto preserves sensor mode',async()=>{
  const {policy:p,prefs,published,ui,requests}=device()
  assert.match(file('module.json5'),/"orientation":\s*"auto_rotation_restricted"/)
  assert.equal(p.orientation(0),8)
  assert.equal(await p.apply(ui,1),true)
  assert.equal(prefs.get('layout.screenDirection'),1)
  assert.equal(published.get('screenDirection'),1)
  assert.equal(await p.apply(ui,0),true)
  assert.deepEqual(requests,[5,8])
  assert.equal(prefs.get('layout.screenDirection'),0)
})
for(let physical=0;physical<4;physical++)test('lock, relaunch, and explicit orientation '+physical,async()=>{
  const {policy:p,ui,hooks,prefs,requests}=device('tablet')
  hooks.physical=physical
  assert.equal(await p.apply(ui,2),true)
  const saved=prefs.get('layout.screenDirection')
  assert.equal(p.choice(saved),2)
  assert.equal(p.fixedIndex(saved),physical)
  hooks.mode=8;hooks.physical=(physical+1)%4
  assert.equal(await p.apply(ui),true)
  assert.equal(await p.apply(ui),true)
  assert.deepEqual(requests,[physical+1,physical+1])
  assert.equal(await p.apply(ui,physical+3),true)
  assert.equal(p.choice(prefs.get('layout.screenDirection')),physical+3)
  assert.equal(await p.apply(ui,2),true)
  assert.equal(requests.at(-1),hooks.physical+1)
})
test('unavailable screen or rejected rotation never replaces a working preference',async()=>{
  const {policy:p,ui,hooks,prefs,published,requests}=device()
  assert.equal(await p.apply(ui,3),true)
  hooks.physical=91
  assert.equal(await p.apply(ui,2),false)
  assert.equal(await p.apply({getWindowName:()=>undefined},4),false)
  hooks.apply=async()=>{throw Error('refused')}
  assert.equal(await p.apply(ui,4),false)
  assert.deepEqual(requests,[1])
  assert.equal(prefs.get('layout.screenDirection'),3)
  assert.equal(published.get('screenDirectionFailed'),true)
  hooks.apply=async()=>{}
  assert.equal(await p.apply(ui,4),true)
  assert.equal(published.get('screenDirectionFailed'),false)
})
test('the settings retry action uses the failed choice and then restores the saved orientation',async()=>{
  const {policy,ui,prefs,hooks}=device()
  const body=slice(src('components/DisplaySettings'),'  private async choose(', '  build()')
  const settings=load('class Settings {'+body+'}','new Settings()',{DisplayPolicy:policy})
  settings.getUIContext=()=>ui
  hooks.apply=async()=>{throw Error('unavailable')}
  await settings.choose(6,false)
  assert.equal(settings.retryDirection,6)
  assert.equal(prefs.has('layout.screenDirection'),false)
  hooks.apply=async()=>{}
  await settings.choose(settings.retryDirection,false)
  assert.equal(settings.retryDirection,-1)
  assert.equal(prefs.get('layout.screenDirection'),6)
  hooks.mode=1
  await settings.choose(settings.retryDirection,false)
  assert.equal(hooks.mode,4)
})
test('failed preferences flush restores the old window direction and local setting',async()=>{
  const {policy:p,prefs,hooks,published,requests,ui}=device()
  await p.chooseLayout(1);await p.apply(ui,3)
  hooks.flush=async()=>{throw Error('disk')}
  assert.equal(await p.apply(ui,4),false)
  assert.equal(await p.chooseLayout(4),false)
  assert.deepEqual(requests,[1,2,1])
  assert.equal(prefs.get('layout.screenDirection'),3)
  assert.equal(prefs.get('layout.deviceLayout'),1)
  assert.equal(published.get('deviceLayout'),1)
  assert.equal(published.get('screenDirection'),3)
})
test('a restore request during rotation cannot overtake or undo a newer selection',async()=>{
  const {policy:p,ui,prefs,hooks,requests}=device()
  const gate=Promise.withResolvers()
  hooks.apply=async()=>gate.promise
  const changes=[p.apply(ui,3),p.apply(ui,6),p.apply(ui)]
  gate.resolve()
  assert.deepEqual(await Promise.all(changes),[true,true,true])
  assert.deepEqual(requests,[1,4])
  assert.equal(prefs.get('layout.screenDirection'),6)
})
test('invalid persisted values fall back to automatic and cannot force a display mode',async()=>{
  const {policy:p,ui,requests,prefs}=device()
  for(const x of [-2,2.1,7,9,14,NaN,Infinity,'phone']){
    assert.equal(L.layoutChoice(x),0)
    assert.equal(p.normalize(x),0)
    assert.equal(await p.chooseLayout(x),false)
    assert.equal(await p.apply(ui,x),false)
  }
  assert.equal(p.normalize(2),0)
  assert.deepEqual(requests,[])
  assert.equal(prefs.size,0)
})
for(const [type,id] of [['phone',1],['tablet',2],['pc',4],['2in1',4]])test('hardware and layout stay independent on '+type,async()=>{
  const {policy:p,ui,prefs,hooks,requests}=device(type)
  assert.equal(p.hardware(),id)
  await p.chooseLayout(id===4?1:4)
  assert.equal(p.hardware(),id)
  assert.equal(await p.apply(ui,4),id!==4)
  if(id===4)assert.deepEqual(requests,[])
  hooks.fold=true
  assert.equal(p.hardware(),id===4?4:3)
  assert.equal(await p.chooseLayout(0),true)
  assert.equal(prefs.get('layout.deviceLayout'),0)
  assert.ok([...prefs.keys()].every(k=>k.startsWith('layout.')))
})
test('manual layout transitions retain width safeguards, actual fold padding and the prior sidebar preference',()=>{
  const {fold,published}=device()
  const methods=slice(view,'  private drawerWidth(', '  @Builder\n  paneHandle(')
  const p=load('class Page {'+methods+'}','new Page()',{
    LayoutMetrics:L, FoldMonitor:fold,PreferencesUtil:{getIsLeftOpen:()=>true}})
  Object.assign(p,{ui:new L(),desktop:true,deviceLayout:0,prefsInitialized:true,
    contentAreaWidth:0,windowHeight:0,density:0,textSize:0,isLeftOpen:true,isRightOpen:false,
    leftWidth:260,rightWidth:330,activeTabType:'library',fold:new FoldInsets()})
  p.measureWorkspace({width:1180,height:810})
  assert.equal(p.ui.desktop,true)
  const change=n=>{p.deviceLayout=n;p.onDeviceLayoutChanged()}
  change(1)
  assert.equal(p.ui.desktop,false)
  assert.ok(p.ui.compactWindow&&p.isNarrowLayout&&p.detailFloats()&&!p.isLeftOpen)
  change(2)
  assert.ok(!p.ui.compactWindow&&!p.ui.desktop&&p.isLeftOpen&&!p.isNarrowLayout)
  change(3)
  assert.deepEqual({...published.get('foldInsets')},{expanded:true,top:0,bottom:0,left:0,right:0})
  p.measureWorkspace({width:355,height:850})
  assert.equal(published.get('foldInsets').expanded,false)
  change(4)
  assert.ok(p.isNarrowLayout&&p.ui.desktop&&p.ui.compactWindow)
  const real=Object.assign(new FoldInsets(),{bottom:410})
  fold.measured=real
  p.measureWorkspace({width:810,height:600})
  change(3)
  assert.deepEqual(published.get('foldInsets'),real)
  change(0)
  assert.equal(published.get('foldInsets'),real)
  assert.equal(p.ui.desktop,true)
  assert.equal(new L(375,700,0,0,false,4).control,44)
})
test('phone overrides switch library and subscription rows even if the area size stays unchanged',()=>{
  const article=src('components/ArticleTable')
  const lib=src('components/LocalArticleTable')
  const list=load('class List { '+slice(lib,'  private setListWidth(', '  build()')+' }','new List()')
  list.measureList(1080,500)
  assert.equal(list.compact,false)
  list.deviceLayout=1
  list.onListDeviceChanged()
  assert.equal(list.compact,true)
  list.deviceLayout=0
  list.onListDeviceChanged()
  assert.equal(list.compact,false)
  list.measureList(368,670)
  list.deviceLayout=4
  list.onListDeviceChanged()
  assert.equal(list.compact,true)
  const rss=load('class Rss { '+slice(article,'  private setArticleWidth(', '  build()')+' }','new Rss()')
  rss.setArticleWidth(1050)
  assert.equal(rss.stacked,false)
  rss.deviceLayout=1
  rss.onArticleDeviceChanged()
  assert.equal(rss.stacked,true)
  rss.deviceLayout=2
  rss.onArticleDeviceChanged()
  assert.equal(rss.stacked,false)
  rss.setArticleWidth(411)
  assert.equal(rss.stacked,true)
})
test('appearance exposes both native selection menus without changing the real storage capabilities',()=>{
  const display=src('components/DisplaySettings')
  assert.equal(display.match(/SettingsChoiceRow\(\{/g).length,2)
  for (const title of ['系统识别','手机','折叠屏','平板','电脑','跟随系统','锁定当前方向','自动旋转','反向横屏','反向竖屏']){
    assert.ok(display.includes(title),title)
  }
  const settings=src('components/StorageSettingsDialog')
  assert.match(settings,/DisplaySettings\(\)/)
  assert.match(settings,/isPcDevice: boolean = deviceInfo\.deviceType/)
  assert.ok(view.includes("getLayoutNumber('deviceLayout', 0)"))
  assert.ok(view.includes("getLayoutNumber('screenDirection', 0)"))
  assert.ok(view.includes("@Watch('onDeviceLayoutChanged')"))
})
