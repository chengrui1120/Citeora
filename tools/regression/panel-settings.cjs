'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { stripTypeScriptTypes } = require('node:module')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const read = file => readFileSync(join(__dirname, '../../entry/src/main/ets', file + '.ets'), 'utf8').replaceAll('\r','')
const settings = read('components/StorageSettingsDialog')
const row = read('components/SettingsChoiceRow')
const cloud = read('components/CloudSyncDialog')
const prefs = read('utils/PreferencesUtil')
const appearance = read('components/AppearanceOptions')
function evaluate(src, result, env = {}) {
  const body = stripTypeScriptTypes(src.replace(/^import .*$/gm, '').replace(/^export /gm, ''))
  return Function(...Object.keys(env),body + '\nreturn ' + result)(...Object.values(env))
}
function controls(src, names, env) {
  const methods = names.map(name => {
    const start = src.indexOf('  private ' + name + '(')
    assert.ok(start >= 0, name)
    return src.slice(start, src.indexOf('\n  }',start) + 4)
  })
  return evaluate('class Control {\n' + methods.join('\n') + '}', 'new Control()', env)
}
function menu(choices, current, onChoose) {
  return Object.assign(controls(row, ['choose']), {choices, current, onChoose})
}

test('the entire setting row opens a menu and selection is marked before any change', () => {
  const trigger = row.slice(row.indexOf('  build()'))
  assert.match(trigger, /focusable\(true\).*bindMenu\(this\.choiceMenu\)/)
  assert.doesNotMatch(trigger,/onClick|onChoose/)
  assert.match(row,/ForEach\(this\.choices,[^]*?MenuItem\(\{ content: choice \}\)\.selected\(this\.current === index\)\.selectIcon\(true\)/)
  assert.match(row,/onClick\(\(\) => this\.choose\(index\)\)/)
  assert.match(settings,/this\.ReaderChoice\(0,[^]*this\.ReaderChoice\(1,[^]*this\.ReaderChoice\(2,/)
  assert.match(appearance,/SettingsChoiceRow\(\{[^]*?current: density \? this\.density : this\.textSize/)
  assert.match(cloud,/SettingsChoiceRow\(\{[^]*?this\.conflictChoices\.map[^]*?this\.chooseConflict\(index\)/)
})

test('cancel, current item and invalid choices never write a preference', () => {
  for (const count of [2,3,4]) for (let i = 0; i < count; i++) {
    const changes = []
    const popup = menu(Array.from({length:count},(_,k)=>String(k)),i,k=>changes.push(k))
    assert.deepEqual(changes, [])
    for (const k of [i,-1,count,0.5,NaN,undefined]) popup.choose(k)
    assert.deepEqual(changes, [])
    const next = (i+1)%count
    popup.choose(next)
    assert.deepEqual(changes,[next])
  }
})

test('cloud conflict menu selection writes exactly once and ignores a stale editor', () => {
  const calls = []
  const ui = controls(cloud,['chooseConflict'],{PreferencesUtil:{setCloudConflictStrategy:key=>calls.push(key)}})
  const keys = ['ask','local','cloud']
  Object.assign(ui,{active:true,conflictStrategy:'ask',conflictChoices:keys.map(key=>[key])})
  for (const i of [1,2,0]) {
    const popup = menu(keys,keys.indexOf(ui.conflictStrategy),k=>ui.chooseConflict(k))
    popup.choose(i)
    popup.choose(i)
    assert.equal(ui.conflictStrategy,keys[i])
  }
  ui.active = false
  ui.chooseConflict(2)
  assert.deepEqual(calls,['local','cloud','ask'])
})

test('reader menu retains saved custom colors and allows every applicable choice', () => {
  const writes = []
  const ui = controls(settings,['readerThemes','readerIndex','applyReaderChoice'],{PreferencesUtil:{
    hasReaderCustomTheme:()=>true,getReaderThemeName:()=>'Ink',getReaderThemeBackground:()=>'bg',
    getReaderThemeForeground:()=>'fg',setReaderTheme:(...args)=>writes.push(args),
    setReaderFitMode:key=>writes.push(key),setReaderViewMode:key=>writes.push(key)
  }})
  Object.assign(ui,{t:text=>text,readerStyle:'custom',readerFit:'width',readerView:'continuous'})
  const pick = (kind,index) => {
    const list = kind===0 ? ui.readerThemes() : ['first','second']
    menu(list,ui.readerIndex(kind),n=>ui.applyReaderChoice(kind,n)).choose(index)
    assert.equal(ui.readerIndex(kind),index)
  }
  assert.equal(ui.readerThemes()[3],'Ink')
  pick(0,1);pick(0,3);pick(1,1);pick(2,1)
  assert.deepEqual(writes,[['snow','Ink','bg','fg'],['custom','Ink','bg','fg'],'custom','spread'])
})

test('language selection preserves system, English and simplified Chinese settings', () => {
  const calls = []
  const ui = controls(settings,['languageIndex','applyLanguage'],{
    PreferencesUtil:{setAppLanguage:s=>calls.push(s)},AppStorage:{get:()=>({getApplicationContext:()=>({setLanguage(){}})})},
    i18n:{System:{setAppPreferredLanguage(){},getSystemLanguage:()=>'en'}}
  })
  ui.selectedLanguage='auto'
  const ids = ['zh-Hans','en-Latn-US','auto']
  for (const id of ids) {
    const picker = menu(ids,ui.languageIndex(),n=>ui.applyLanguage(ids[n]))
    picker.choose(ids.indexOf(id))
    assert.equal(ids[ui.languageIndex()],id)
  }
  assert.deepEqual(calls,ids)
  assert.match(settings,/onChoose: \(index: number\) => this\.applyLanguage\(\['zh-Hans', 'en-Latn-US', 'auto'\]\[index\]\)/)
})

function themes() {
  const values = {}
  const palette = evaluate(read('utils/ThemePalette'),
    '({THEME_TOKENS,SCHEME_IDS,SCHEME_LABELS,SCHEME_BRAND_COLORS,SCHEME_BRAND_COLORS_DARK,applyThemeToAppStorage})',
    { AppStorage:{setOrCreate:(key,value)=>values[key]=value} })
  const store = new Map()
  const pref = evaluate(prefs,'PreferencesUtil',{SCHEME_IDS:palette.SCHEME_IDS,hilog:{warn(){}}})
  pref.prefs = {getSync:(key,fallback)=>store.get(key)??fallback,putSync:(k,v)=>store.set(k,v),flush:async()=>{}}
  return {palette,values,pref,store}
}
test('all six colors round-trip without reinterpreting retired color preferences', () => {
  const {palette,pref,store} = themes()
  assert.deepEqual(palette.SCHEME_IDS,['A','ocean','B','amber','D','C'])
  for (const id of palette.SCHEME_IDS) {
    pref.setColorScheme(id)
    assert.equal(pref.getColorScheme(),id)
  }
  for (const old of ['E','F','invalid',88]) {
    store.set('colorScheme',old)
    assert.equal(pref.getColorScheme(),'A')
    assert.equal(store.get('colorScheme'),'A')
  }
})
test('each theme fully replaces light and dark tokens without changing the original palette', () => {
  const {palette:p,values} = themes()
  for (const dark of [false,true]) {
    p.applyThemeToAppStorage('A',dark)
    const initial = {...values}
    const accents = new Set()
    for (const id of p.SCHEME_IDS) {
      assert.ok(p.SCHEME_LABELS[id] && p.SCHEME_BRAND_COLORS[id] && p.SCHEME_BRAND_COLORS_DARK[id])
      for (const key of Object.keys(values)) delete values[key]
      p.applyThemeToAppStorage(id,dark)
      for (const key of p.THEME_TOKENS) assert.match(values[key],/^#(?:[0-9A-F]{6}|[0-9A-F]{8})$/i)
      accents.add(values.themeBrandPrimary)
    }
    assert.equal(accents.size,6)
    p.applyThemeToAppStorage('A',dark)
    assert.deepEqual(values,initial)
  }
})
test('theme thumbnails keep the system, light and dark mode codes and notify the host', () => {
  const {palette,pref} = themes()
  const notifications = []
  const ui = controls(settings,['applyThemeMode'],{
    PreferencesUtil:pref,AppStorage:{get:()=>undefined},DEFAULT_SCHEME_ID:'A',resolveIsDark:i=>i===0,
    applyThemeToAppStorage:palette.applyThemeToAppStorage
  })
  ui.onThemeModeChange=i=>notifications.push(i)
  for (const [mode,name] of [[2,'auto'],[1,'light'],[0,'dark']]) {
    ui.applyThemeMode(mode);ui.applyThemeMode(mode)
    assert.equal(pref.getColorMode(),name)
    assert.equal(ui.selectedThemeMode,mode)
  }
  assert.deepEqual(notifications,[2,1,0])
  assert.match(settings,/modeChoice\(2,.*follow_system[^]*?modeChoice\(1,.*theme_light[^]*?modeChoice\(0,.*theme_dark/)
})
