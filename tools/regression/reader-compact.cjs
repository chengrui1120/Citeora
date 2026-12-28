'use strict'
const test = require('node:test')
const assert = require('node:assert/strict')
const { stripTypeScriptTypes } = require('node:module')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const src = path => readFileSync(join(__dirname, '../../entry/src/main', path), 'utf8')
const reader = src('ets/components/PdfReaderView.ets')
const index = src('ets/pages/Index.ets')
const viewer = src('resources/rawfile/pdfjs/pdf_viewer.html')
function get(text, start, end) {
  const i = text.indexOf(start)
  const j = text.indexOf(end, i + start.length)
  assert.ok(i >= 0 && j > i, start)
  return text.slice(i,j)
}
function model(text, methods, prefix = '') {
  const body = methods.split(' ').map(key => get(text,'  private '+key+'(', '\n  }') + '\n  }').join('\n')
  const storage = new Map()
  const code = stripTypeScriptTypes(prefix + '\nclass State {\n' + body + '\n}')
  const Page = Function('AppStorage',code + '\nreturn State')({
    setOrCreate:(k,v) => storage.set(k,v), get:k => storage.get(k)
  })
  return Object.assign(new Page(), { storage })
}
test('compact reader fits 240–1800 vp, including side-by-side readers and large touch targets', () => {
  const r = model(reader, 'toolbarSpace showPageControls showViewModes showVersionsButton readingBudget shortPageButton annotationLabel readingExtra toolSlots readerBarHeight',
    get(reader,'const PDF_TOOLBAR_COMPACT_WIDTH','interface ReaderThemePreset'))
  for (const control of [34,36,44]) for (const assistantEnabled of [true,false]) for (const showBackButton of [true,false]) {
    const unit = control + 2
    Object.assign(r, { ui:{control,desktop:true,toolbar:48}, assistantEnabled, showBackButton })
    for (let w = 240; w <= 1800; w++) {
      r.readerToolbarWidth = w
      const spare = r.readingExtra()
      const sidebar = spare >= unit ? unit : 0
      const history = spare >= 3*unit ? 2*unit : 0
      const zoom = spare >= 3*unit+166 ? 56 : 0
      const occupied = 14 + (showBackButton?40:0) + (assistantEnabled && w>=300?unit:0) +
        3*unit + (r.shortPageButton()?82:0) + (r.showPageControls()?210:0) +
        (w>=560 ? 3*unit+4 : 0) + (r.showViewModes()?2*unit:w>=440?unit:0) +
        (w>=720 && r.showVersionsButton()?64:0) + (r.annotationLabel()?88:unit) + sidebar + history + zoom
      assert.ok(occupied<=w, 'reading width '+w+' used '+occupied)
      assert.ok(r.toolSlots()>=1)
      const tools = Math.min(r.toolSlots(),6) + (r.toolSlots()>=8?2:0)
      assert.ok(16+46+64+unit+tools*unit<=w, 'annotation width '+w)
      assert.ok(!(r.showPageControls() && r.shortPageButton()))
    }
    assert.ok(r.readerBarHeight()>=control && r.readerBarHeight()<=48)
    r.ui.desktop=false
    assert.equal(r.readerBarHeight(),48)
  }
})

test('annotation replaces the reading row, leaving the same Web component mounted', () => {
  const layout=reader.slice(reader.lastIndexOf('  build() {'))
  assert.equal(layout.match(/this\.annotationDock\(\)/g).length,1)
  assert.equal(layout.match(/\bWeb\(\{/g).length,1)
  const tools=get(layout,'if (this.jumpOpen)', 'if (this.annotationsReadOnly)')
  assert.match(tools,/this\.annotationDock\(\)\s*\} else if \(!this\.focusMode \|\| this\.pdfSearchActive\)/)
  assert.ok(tools.includes('this.annotateAction()'))
  const more=get(reader,'  compactToolbarMenuBuilder()', '  compactToolbarMoreButton()')
  for(const key of ['pdf_highlight','pdf_undo','pdf_redo','reader_adapt_jump','reader_adapt_eraser',
    'pdf_sidebar','pdf_dual_scroll','pdf_single_scroll','pdf_fit_width','pdf_area_annotation','pdf_ink']) {
    assert.ok(more.includes('app.string.'+key),key)
  }
})

function sample() {
  const r=model(reader,'applyReaderFocus readerShortcut publishLayer readerBack selectAnnotationTool jumpChanged openJump')
  const sent=[]
  Object.assign(r, {
    sent,isActive:true,layerRegistered:true,viewerReady:true,focusMode:false,annotationMode:'select',
    toolCommand:0,sidebarMode:'marks',currentPage:37,highlightColor:'#ffe944',
    runViewerScript:s=>sent.push(s), pauseForAnnotation(){}, dismissReaderPopup(){this.popupMode=''},
    sendInkSettings(){}, clearPdfSearch(){}, onFocusMode:v=>{r.focusMode=v;r.applyReaderFocus()},
    trLabel:z=>z,showToastMessage(){},closeTranslation(){this.trPanelOpen=false}
  })
  return r
}
test('focus keeps per-document sidebar state and closes only the top layer on Back', () => {
  const r=sample()
  r.readerShortcut('highlight')
  assert.equal(r.annotationMode,'highlight')
  r.readerShortcut('focus')
  assert.ok(r.focusMode)
  assert.equal(r.annotationMode,'select')
  assert.equal(r.currentPage,37)
  assert.equal(r.sidebarMode,'marks')
  assert.equal(r.sent.at(-1),'window.setReaderFocus(true)')
  assert.equal(r.storage.get('pdfReaderLayerOpen'),true)
  r.pdfSearchActive=true
  r.readerBack()
  assert.equal(r.pdfSearchActive,false)
  assert.ok(r.focusMode)
  r.readerBack()
  assert.equal(r.sent.at(-1),'window.setReaderFocus(false)')
  assert.equal(r.sidebarMode,'marks')
  const page = model(index,'navigationVisible')
  Object.assign(page,{activeTabType:'pdf',isLeftOpen:true,isRightOpen:true,rssNeedsDrawer:()=>false})
  for (const pdfFocused of [false,true,false]) {
    page.pdfFocused=pdfFocused
    assert.equal(page.navigationVisible(),!pdfFocused)
    assert.ok(page.isLeftOpen&&page.isRightOpen)
  }
})

test('shortcuts cannot replace note, translation, page input, inactive or read-only states', () => {
  for(const field of ['webEditorOpen','trEditing','isEditingPage','pdfSearchActive','versionsOpen','annotationsReadOnly']) {
    const r=sample()
    r[field]=true
    r.readerShortcut('ink')
    assert.equal(r.annotationMode,'select',field)
    assert.deepEqual(r.sent,[])
  }
  const r=sample()
  r.openJump()
  assert.ok(r.jumpOpen)
  assert.equal(r.pageInput,'37')
  r.isEditingPage=true
  r.readerBack()
  r.jumpChanged()
  assert.equal(r.jumpOpen,false)
  assert.equal(r.isEditingPage,false)
  r.readerShortcut('ink')
  assert.equal(r.annotationMode,'ink')
  r.readerBack()
  assert.equal(r.annotationMode,'select')
  r.isActive=false
  r.readerShortcut('highlight')
  assert.equal(r.annotationMode,'select')
})

test('viewer shortcuts respect the editor, IME, modifiers and the current annotation session', () => {
  const calls=[]
  const win={CiteoraAnnotations:{shortcut:(id,action)=>calls.push([id,action])}}
  const handler=get(viewer,'/* Reader keyboard shortcuts.',"      if (key === 'Delete'")
  let key
  Function('window','document','documentHandle','annotationSession','annotationsReadOnly',
    handler+'\n});')(win,{addEventListener:(name,fn)=>{key=fn}}, {},14,false)
  for (const extra of [{repeat:true},{isComposing:true},{metaKey:true},{altKey:true},{ctrlKey:true},{target:{closest:()=>true}}]) {
    key({key:'h',...extra})
  }
  assert.deepEqual(calls,[])
  for(const k of ['h','u','n','a','p','t','e','v','f']) key({key:k,preventDefault(){}})
  assert.deepEqual(calls.map(c=>c[1]),['highlight','underline','note','area','ink','text','eraser','select','focus'])
  assert.ok(calls.every(c=>c[0]===14))
})
