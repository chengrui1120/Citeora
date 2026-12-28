'use strict'
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {stripTypeScriptTypes} = require('node:module')
const source = name => readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8').replaceAll('\r','')
const component = name => source('components/' + name)
const page = source('pages/Index')
const env = {
  Placement: { BottomRight: 'bottom-right' },
  MenuAlignType: {START:'start', END:'end'},
  AvoidanceMode: {AVOID_AROUND_TARGET:'avoid', COVER_TARGET:'cover'}
}
function load(code, name, deps) {
  return Function(...Object.keys(deps), stripTypeScriptTypes(code.replace(/^export /gm,'')) +
    '\nreturn ' + name)(...Object.values(deps))
}
function method(text, name, deps) {
  const begin = text.indexOf('  private ' + name + '(')
  assert.notEqual(begin,-1)
  const body = text.slice(begin,text.indexOf('\n  }',begin)+4)
  return load('class Controller {'+body+'}', 'new Controller()', deps)
}
const Metrics = load(source('utils/LayoutMetrics'), 'LayoutMetrics', env)

test('PC and 2-in-1 routing survives a resize even if all typography metrics match touch mode', () => {
  assert.match(page,/private desktop: boolean = deviceInfo.deviceType === '2in1' \|\| deviceInfo.deviceType === 'pc'/)
  const controller = method(page,'publishMetrics',{LayoutMetrics:Metrics})
  const ui = new Metrics(1024,768,1,0,false)
  Object.assign(controller,{contentAreaWidth:1024,windowHeight:768,desktop:true,density:1,textSize:0,ui})
  controller.publishMetrics()
  assert.equal(controller.ui.control,ui.control)
  assert.equal(controller.ui.selectAlignment,'end')
  controller.contentAreaWidth=390
  controller.publishMetrics()
  assert.equal(controller.ui.compactWindow,true)
  assert.equal(controller.ui.choiceMenuOptions.placement,'bottom-right')
  controller.desktop=false
  controller.publishMetrics()
  assert.equal(controller.ui.choiceMenuOptions,undefined)
})

for (const desktop of [true,false]) {
  test((desktop?'desktop':'touch') + ' menu defaults are independent of width, height, density and font size',()=>{
    for(const [w,h] of [[320,230],[390,844],[600,360],[760,720],[820,1024],[1024,768],[1440,900]]) {
      for(let density=0;density<=3;density++) for(let size=0;size<=2;size++){
        const ui=new Metrics(w,h,density,size,desktop)
        assert.deepEqual(ui.choiceMenuOptions,desktop?{placement:'bottom-right',showInSubWindow:false}:undefined)
        assert.equal(ui.selectAlignment,desktop?'end':'start')
        assert.equal(ui.selectAvoidance,desktop?'avoid':'cover')
      }
    }
  })
}

test('full-row menus attach to the value end while preserving the original mobile trigger and icon actions',()=>{
  const row=component('SettingsChoiceRow')
  assert.match(row,/if \(this\.ui\.desktop\)[^]*?this\.choiceContent\(\)[^]*?\.bindMenu\(this\.choiceMenu, this\.ui\.choiceMenuOptions\)[^]*?else \{[^]*?this\.choiceContent\(\)[^]*?\.bindMenu\(this\.choiceMenu\)/)
  for (const [file,names] of [['BibKeyRules',['Presets','Separators','Cases','Suffixes']],['CitationExportDialog',['FormatMenu']]]){
    for (const name of names) assert.ok(component(file).includes('.bindMenu(this.'+name+', this.ui.choiceMenuOptions)'), name)
  }
  assert.ok(component('BibKeyRules').includes('.bindMenu(this.ExtraFields)'))
  assert.ok(component('WorkspaceHeader').includes('.bindMenu(this.pdfMenuBuilder)'))
  assert.ok(component('LocalArticleTable').includes('.bindMenu(this.SortMenu)'))
})

test('all settings, search, help and translation Select controls use the device placement policy',()=>{
  for(const [file,count] of Object.entries({AiConfigDialog:2,TranslateConfigDialog:6,HelpGuideDialog:1,
    FtsSearchDialog:1,DetailTranslation:1,PdfReaderView:1})){
    const bodies=component(file).split(/^\s*Select\(/m).slice(1)
    assert.equal(bodies.length,count,file)
    for(const body of bodies){
      const chain=body.split('.onSelect(')[0]
      assert.ok(chain.includes('.menuAlign(this.ui.selectAlignment).avoidance(this.ui.selectAvoidance)'),file)
    }
  }
})

test('real AI selector applies native placement before opening without committing a selection',()=>{
  for(const desktop of [true,false]){
    const attrs={},selected=[]
    const select=new Proxy({}, {get:(_,name)=>value=>{attrs[name]=value;return select}})
    const control=method(component('AiConfigDialog'),'SettingChoice',{Select:()=>select})
    control.ui=new Metrics(1440,900,0,0,desktop)
    control.SettingChoice('接口格式',['OpenAI','Gemini'],1,'',index=>selected.push(index))
    assert.equal(attrs.width,'100%')
    assert.equal(attrs.menuAlign,desktop?'end':'start')
    assert.equal(attrs.avoidance,desktop?'avoid':'cover')
    assert.equal(attrs.value,'Gemini')
    assert.deepEqual(selected,[])
    attrs.onSelect(0)
    assert.deepEqual(selected,[0])
  }
})
