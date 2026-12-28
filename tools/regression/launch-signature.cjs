'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const file = path => readFileSync(join(__dirname, '../../', path))
const source = name => file('entry/src/main/ets/' + name + '.ets').toString().replaceAll('\r', '')
const index = source('pages/Index')
const ability = source('entryability/EntryAbility')

test('Appearance and the native starting window use the published Citeora icon', () => {
  const settings = source('components/StorageSettingsDialog')
  const card = settings.slice(settings.indexOf('private Details()'), settings.indexOf('this.AppearanceSection()'))
  assert.match(card, /Image\(\$r\('app\.media\.startIcon'\)\)/)
  assert.doesNotMatch(card, /Text\('Aa'\)/)
  assert.match(card, /borderRadius\(12\)/)
  assert.match(card, /阅读让知识彼此关联/)
  const module = file('entry/src/main/module.json5').toString()
  assert.match(module, /"startWindowIcon":\s*"\$media:startIcon"/)
  const icon = file('entry/src/main/resources/base/media/startIcon.png')
  assert.ok(icon.equals(file('store_assets/app_icon_216x216.png')))
})

test('launch colors match native and ArkUI backgrounds in light and dark', () => {
  for (const mode of ['base','dark']) {
    const colors = JSON.parse(file('entry/src/main/resources/' + mode + '/element/color.json').toString()).color
    const value = key => colors.find(x => x.name === key).value
    assert.match(value('start_window_background'), /^#[\da-f]{6}$/i)
    assert.notEqual(value('start_window_background'), value('page_background'))
  }
  assert.match(source('components/LaunchSignature'), /app\.color\.start_window_background/)
})

function methods(text, names, deps = {}) {
  const parts = names.split(' ').map(name => {
    const start = text.search(new RegExp('^  (?:private )?' + name + '\\(', 'm'))
    assert.notEqual(start, -1, name)
    return text.slice(start, text.indexOf('\n  }', start) + 4)
  })
  const code = stripTypeScriptTypes('class Component {' + parts.join('\n') + '}')
  return Function(...Object.keys(deps), code + '; return new Component()')(...Object.values(deps))
}

test('every cold launch plays the signature including a share, without resetting the flag on resume', () => {
  assert.match(ability, /playLaunchSignature/)
  const state = new Map()
  const ctx = methods(ability, 'onCreate onBackground', {
    DBHelper: {configureBibKeys(){}}, BibKeyService: {}, LiteratureItem: {},
    AppStorage: { setOrCreate(k,v){ state.set(k,v) } }, ConfigurationConstant:{ColorMode:{}},
    hilog: {info(){},error(){}}, DOMAIN: 0
  })
  ctx.context = {getApplicationContext:()=>({setColorMode(){}})}
  ctx.extractShareData = want => want.text
  ctx.onCreate({text:''})
  assert.equal(state.get('playLaunchSignature'),true)
  ctx.onBackground()
  assert.equal(state.get('playLaunchSignature'),true)
  state.set('playLaunchSignature',false)
  ctx.onCreate({text:'share'})
  assert.equal(state.get('playLaunchSignature'),true)
  assert.doesNotMatch(ability.slice(ability.indexOf('  onWindowStageCreate(')), /'playLaunchSignature', (?:true|this\.pending)/)
  assert.ok(ability.indexOf('windowStage.loadContent(')<ability.indexOf('Promise.all([prefs'))
})

test('touch, keyboard and back cannot skip or reach the workspace, including during the fade', () => {
  const body = index.slice(index.indexOf('  build() {'),index.indexOf('  sidebarToggle('))
  assert.ok(body.indexOf('this.workspace()') >= 0 && body.indexOf('this.workspace()') < body.indexOf('LaunchSignature('))
  const page = methods(index, 'workspaceKey onBackPress', { KeyType: {Down:1}, AppStorage:{get:()=>false} })
  page.playLaunchSignature = true
  assert.equal(page.workspaceKey({type:1, keyCode:66}), true)
  assert.equal(page.playLaunchSignature, true)
  assert.equal(page.onBackPress(),true)
  assert.equal(page.playLaunchSignature,true)
  const intro = source('components/LaunchSignature')
  assert.doesNotMatch(intro,/\.onClick\(|\.onTouch\(|跳过|tap to skip/i)
  assert.match(intro,/\.hitTestBehavior\(HitTestMode\.Block\)/)
  assert.match(index,/\.enabled\(!this.playLaunchSignature\)/)
  for (const method of ['onPendingSmartImport','onStorageInitError','onDbInitError','requestInitialStorageLocation']) {
    const i = index.indexOf('private '+method+'(')
    assert.doesNotMatch(index.slice(i,index.indexOf('\n  }',i)), /this\.playLaunchSignature = false/)
  }
})

test('deferred share and storage error are delivered once after the signature',()=>{
  const events=[]
  const p=Object.assign(methods(index,'finishLaunchSignature onPendingSmartImport onStorageInitError'),{
    playLaunchSignature:true, pendingSmartImport:'sample', storageInitError:'storage', importRequest:0,
    showToast:m=>events.push(m),openLibraryImport:data=>events.push(data)
  })
  p.onPendingSmartImport()
  p.onStorageInitError()
  assert.deepEqual(events,[])
  assert.equal(p.playLaunchSignature,true)
  p.finishLaunchSignature()
  p.finishLaunchSignature()
  assert.deepEqual(events,['storage','sample'])
  assert.equal(p.pendingSmartImport,'')
  assert.equal(p.playLaunchSignature,false)
})

test('clock drives the ink once, resize keeps progress, and late frames cannot dismiss twice', () => {
  const text = source('components/LaunchSignature')
  let draws = 0, finished = 0, created = 0, cancelled = 0
  const player = {play(){},cancel(){cancelled++}}
  const ui = {createAnimator(){created++;return player}}
  const panel = Object.assign(methods(text,'start finish releasePlayer aboutToDisappear'), {
    getUIContext:()=>ui, paint(){draws++}, onDone(){finished++}, stopped:false, inkProgress:0
  })
  panel.start()
  player.onFrame(.65)
  panel.start()
  assert.equal(created,1)
  assert.equal(panel.inkProgress,.65)
  assert.ok(draws>=2)
  panel.finish()
  panel.aboutToDisappear()
  const last=draws
  player.onFrame(1)
  player.onFinish()
  assert.equal(draws,last)
  assert.equal(finished,1)
  assert.equal(cancelled,1)
})

test('render and player failures always return to the workspace', () => {
  for (const error of ['paint','create','play']) {
    const panel=Object.assign(methods(source('components/LaunchSignature'),'start finish releasePlayer aboutToDisappear'),{
      getUIContext:()=>({ createAnimator(){ if(error==='create')throw Error();return {play(){throw Error()},cancel(){}} } }),
      paint(){ if(error==='paint')throw Error() },onDone(){panel.returned=true},inkProgress:0,stopped:false
    })
    panel.start()
    assert.equal(panel.returned,true)
  }
})

function playback(t) {
  t.mock.timers.enable({apis:['setTimeout','Date'],now:5000})
  let done=0, cancelled=0
  const frames=[]
  const player={play(){this.playing=true},pause(){this.playing=false},cancel(){cancelled++}}
  const text=source('components/LaunchSignature')
  const hooks='aboutToAppear start finish releasePlayer aboutToDisappear holdSignature armTimer visibilityChanged'
  const panel=Object.assign(methods(text,hooks),{
    inkProgress:0,stopped:false,holding:false,watchdog:-1,inBackground:false,fadingOut:false,
    onDone(){done++},paint(){frames.push(this.inkProgress)},
    getUIContext:()=>({createAnimator(opts){player.duration=opts.duration;return player}})
  })
  panel.aboutToAppear()
  return {panel,player,frames,done:()=>done,cancelled:()=>cancelled}
}

test('the final dot and t crossbar stay fully drawn for 900 ms before the 240 ms exit', t=>{
  const p=playback(t)
  p.panel.start()
  assert.equal(p.player.duration,1360)
  t.mock.timers.tick(1360)
  p.player.onFrame(.94)
  p.player.onFinish()
  assert.equal(p.done(),0)
  assert.equal(p.frames.at(-1),1)
  t.mock.timers.tick(620)
  p.player.onFrame(.7)
  p.panel.start()
  p.player.onFinish()
  assert.equal(p.frames.at(-1),1)
  t.mock.timers.tick(279)
  assert.equal(p.done(),0)
  assert.equal(p.panel.fadingOut,false)
  t.mock.timers.tick(1)
  assert.equal(p.panel.fadingOut,true)
  t.mock.timers.tick(239)
  assert.equal(p.done(),0)
  t.mock.timers.tick(1)
  assert.equal(p.done(),1)
  assert.equal(p.cancelled(),1)
  assert.match(source('components/LaunchSignature'), /\.animation\(\{ duration: 240/)
})

for (const how of ['dispose','background']) test('no orphan timer when leaving during the hold via '+how,t=>{
  const p=playback(t)
  p.panel.start()
  p.player.onFinish()
  t.mock.timers.tick(200)
  assert.equal(p.done(),0)
  if (how==='dispose') p.panel.aboutToDisappear()
  else {p.panel.inBackground=true;p.panel.visibilityChanged()}
  t.mock.timers.tick(5000)
  assert.equal(p.done(),0)
  if (how==='background') {
    p.panel.inBackground=false;p.panel.visibilityChanged()
    t.mock.timers.tick(699)
    assert.equal(p.panel.fadingOut,false)
    t.mock.timers.tick(1)
    assert.equal(p.panel.fadingOut,true)
    t.mock.timers.tick(240)
    assert.equal(p.done(),1)
  }
  assert.equal(p.cancelled(),1)
})

test('returning during writing resumes the same stroke without counting hidden time',t=>{
  const p=playback(t)
  p.panel.start()
  p.player.onFrame(.3)
  p.panel.inBackground=true;p.panel.visibilityChanged()
  assert.equal(p.player.playing,false)
  t.mock.timers.tick(9000)
  p.player.onFrame(.5)
  assert.equal(p.panel.inkProgress,.3)
  assert.equal(p.done(),0)
  p.panel.inBackground=false;p.panel.visibilityChanged()
  assert.equal(p.player.playing,true)
  p.player.onFrame(1)
  p.player.onFinish()
  t.mock.timers.tick(900)
  t.mock.timers.tick(240)
  assert.equal(p.done(),1)
})

for (const state of ['noCanvas','noAnimatorEnd']) test('startup has a bounded fallback when '+state,t=>{
  const p=playback(t)
  if(state==='noAnimatorEnd')p.panel.start()
  t.mock.timers.tick(3200)
  assert.equal(p.done(),1)
  p.panel.start()
  assert.equal(p.done(),1)
})

const Ink=Function(stripTypeScriptTypes(source('utils/SignatureInk').replace('export class', 'class'))+
  '\nreturn SignatureInk')()
function surface(width,height){
  const strokes=[],arcs=[],anchors=[],gradients=[],cx={width,height,strokes,arcs,anchors,gradients,
    clearRect(){},restore(){},save(){},beginPath(){},scale(x,y){this.zoom=x;assert.equal(x,y)},
    translate(x,y){this.offsetX=x;this.offsetY=y},moveTo(x,y){anchors.push([x,y])},
    bezierCurveTo(...segment){assert.ok(segment.every(Number.isFinite));strokes.push(segment)},
    stroke(){},arc(...a){arcs.push(a)},fill(){},fillRect(){},
    createLinearGradient(){const colors=[];gradients.push(colors);return {addColorStop(pos,color){colors.push([pos,color])}}},
    createRadialGradient(){return {addColorStop(){}}}
  }
  return cx
}
for (const [kind,width,height] of [['phone',276,102],['tablet',520,192],['desktop',546,202],
  ['folded',240,89],['unfolded',546,202],['short split screen',546,120]]) {
  test('a centered, unclipped signature in '+kind,()=>{
    const light=surface(width,height),dark=surface(width,height)
    for(const c of [light,dark]){
      Ink.draw(c,1,c===dark)
      assert.equal(c.strokes.length,19)
      assert.equal(c.anchors.length,2)
      assert.deepEqual(c.arcs[0].slice(0,3),[197,78,8.8])
      assert.ok(c.zoom>0)
      assert.ok(Math.abs(c.offsetX+310*c.zoom-width/2)<1e-6)
      assert.ok(Math.abs(c.offsetY+115*c.zoom-height/2)<1e-6)
      for(const seg of c.strokes)for(let j=0;j<6;j+=2){
        const x=c.offsetX+c.zoom*seg[j],y=c.offsetY+c.zoom*seg[j+1]
        assert.ok(x>0&&x<width&&y>0&&y<height)
      }
    }
    assert.notDeepEqual(light.gradients[0],dark.gradients[0])
  })
}

test('incremental pen reveal stays finite, starts visibly and survives a zero-size resize',()=>{
  const hidden=surface(0,0)
  Ink.draw(hidden,.5,false)
  assert.equal(hidden.strokes.length,0)
  let last=0
  for(let i=0;i<=250;i++){
    const c=surface(620,230)
    Ink.draw(c,i/250,true)
    assert.ok(c.strokes.length>=last&&c.strokes.length>0)
    last=c.strokes.length
    assert.ok(c.arcs.every(a=>a.every(Number.isFinite)))
  }
  assert.equal(last,19)
})
