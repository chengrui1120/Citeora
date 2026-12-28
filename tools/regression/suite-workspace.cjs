'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const source = name => readFileSync(join(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
const part = (src, start, end) => {
  const a = src.indexOf(start), b = src.indexOf(end, a + 1)
  assert.ok(a >= 0 && b > a, start)
  return src.slice(a,b)
}
function load(code, result, env = {}) {
  const js = stripTypeScriptTypes(code.replace(/^import .*$/gm, '').replace(/^export /gm, ''))
  return Function(...Object.keys(env), js + '\nreturn ' + result)(...Object.values(env))
}
const src = source('components/NotesSidePanel')
const Note = load(source('model/Note'), 'Note')
const index = source('pages/Index')
function panel() {
  const calls = [], decisions = []
  const data = ['## Test\nFirst note', '<!--AI-META:{}-->\n## AI 总结\nExample', 'Last document'].map((content,j) =>
    Object.assign(new Note(), {articleId:8,id:j+1,content,dateModified:20-j}))
  const DBHelper = {
    queryNotesByArticleId: async () => data.map(n=>n.clone()),
    updateNote: async (n, rows, expected) => {
      calls.push(['update',n.id,rows.length])
      const row=data.find(x=>x.id===n.id)
      if (expected !== undefined) assert.equal(expected,row.content)
      row.content=n.content
      if(rows.length)data.splice(1)
    },
    deleteNote: async id => {calls.push(['delete',id]); data.splice(data.findIndex(x=>x.id===id),1)},
    insertNote: async (articleId,content) => {
      calls.push(['insert',articleId]);data.push(Object.assign(new Note(),{articleId,id:7,content}));return 7
    }
  }
  const view=load(part(src,'class PendingNote','@Component')+'class View {'+
    part(src,'  aboutToAppear()', '  @Builder')+part(src,'  private label(', '  @Builder')+'}', 'View',
    {DBHelper,Note,$r:id=>id,DOMAIN:0,TAG:'',hilog:{error(){}},AUTOSAVE_DELAY_MS:2000,
     PreferencesUtil:{isAppLanguageZh:()=>true},canIUse:()=>false})
  const p=Object.assign(new view(),{currentArticleId:8,loadedArticleId:-1,loadVersion:0,
    saveTimerId:-1,noteWrites:Promise.resolve(),note:new Note(),filter:0,
    getUIContext:()=>({getPromptAction:()=>({showDialog:async()=>({index:decisions.shift()})})})})
  return {p,calls,data,decisions,DBHelper}
}
test('a queued edit arriving during selection invalidates the switch even when its write fails',async()=>{
  const {p,DBHelper,data}=panel()
  await p.loadFor(8,'browse')
  p.startEditing()
  const blocker=Promise.withResolvers()
  const update=DBHelper.updateNote
  DBHelper.updateNote=async(n,...args)=>{
    if(n.content.endsWith('first'))await blocker.promise
    else throw new Error('offline')
    return update(n,...args)
  }
  p.updateBody('first')
  const request=p.choose(2)
  p.updateBody('second')
  p.saveShortcut()
  blocker.resolve()
  await request
  await p.noteWrites
  assert.equal(p.note.id,1)
  assert.equal(p.saveFailed,true)
  DBHelper.updateNote=update
  await p.settle()
  assert.equal(data[0].content,'## Test\nsecond')
  assert.equal(data[1].content,'<!--AI-META:{}-->\n## AI 总结\nExample')
})
test('undoing formatting never rolls ordinary typing back to an old snapshot',async()=>{
  const {p,data}=panel()
  await p.loadFor(8,'browse')
  p.startEditing()
  p.end=5
  p.formatText('**','**')
  p.updateBody(p.editorBody()+' NEW')
  p.formatText('','')
  await p.settle()
  assert.equal(data[0].content,'## Test\n**First** note NEW')
})
test('disabled AI and turning off AI during a lookup both prevent assistant startup',async()=>{
  const hit=[]
  const pending=Promise.withResolvers()
  const View=load('class P {'+part(index,'  private async runAiSummaryForArticle(', '  private async uploadPdfToCollection(')+'}', 'P',
    {DBHelper:{queryLiteratureItemById:()=>{hit.push('lookup');return pending.promise}},
      LlmService:{isConfigured:()=>true},$r:v=>v})
  const p=Object.assign(new View(),{aiEnabled:false,showToast(){},aiStreamController:{open:()=>hit.push('open')}})
  await p.runAiSummaryForArticle(2)
  assert.deepEqual(hit,[])
  p.aiEnabled=true
  const req=p.runAiSummaryForArticle(2)
  p.aiEnabled=false
  pending.resolve({title:'A',summary:'B'})
  await req
  assert.deepEqual(hit,['lookup'])
  assert.equal(p.aiSummaryRunning,false)
  assert.ok(index.includes('assistantEnabled: this.aiEnabled'))
})
test('short and keyboard-constrained PDF popups always leave a visible strip of the document',()=>{
  const P=load(source('components/PdfTranslationPolicy'),'PdfTranslationPolicy')
  for(const h of [96,120,144,160,180,186,206,300,400]){
    for(const control of [34,36,44])for(const edit of [true,false]){
      const sheet=P.sheetHeight(h,control,edit,false)
      assert.ok(sheet>0&&sheet<h)
      assert.ok(h-sheet>=Math.min(36,h*.22))
    }
  }
})
test('Back returns from a phone preview without clearing the query or the list',()=>{
  const View=load('class V {'+part(source('components/FtsSearchDialog'),'  private backFromPreview()', '  private handleKey(')+'}', 'V')
  const p=Object.assign(new View(),{peek:true,narrow:()=>true,closed:false,searchQuery:'翻译',index:42})
  assert.equal(p.backFromPreview(),true)
  assert.equal(p.backFromPreview(),false)
  assert.equal(p.searchQuery,'翻译')
  assert.equal(p.index,42)
})
test('opening, filtering, reading together and closing do not write notes',async()=>{
  const {p,calls,data}=panel()
  p.aboutToAppear()
  await new Promise(setImmediate)
  assert.equal(p.rows.length,3)
  p.filter=2
  assert.deepEqual(p.filtered().map(n=>n.id),[2])
  p.filter=1
  assert.deepEqual(p.filtered().map(n=>n.id),[1,3])
  await p.combinedView()
  assert.ok(p.combined)
  await p.leaveEditor()
  await new Promise(setImmediate)
  p.onLibraryChanged()
  await new Promise(setImmediate)
  p.aboutToDisappear()
  assert.equal(data.length,3)
  assert.deepEqual(calls,[])
})
test('editing one AI note keeps metadata, Markdown heading, and separate rows',async()=>{
  const {p,calls,data}=panel()
  await p.loadFor(8,'browse')
  await p.choose(2)
  p.startEditing()
  assert.equal(p.editorBody(),'Example')
  p.updateBody('Revised')
  await p.settle()
  assert.deepEqual(calls,[['update',2,0]])
  assert.equal(data[1].content,'<!--AI-META:{}-->\n## AI 总结\nRevised')
  assert.equal(data[0].content,'## Test\nFirst note')
})
test('new notes get distinct ids and rapid changes remain with their document',async()=>{
  const {p,calls,data}=panel()
  await p.loadFor(8,'browse')
  await p.choose(0)
  p.heading='Review'
  p.updateBody('My own text')
  await p.choose(1)
  assert.equal(data[3].content,'# Review\nMy own text')
  assert.equal(p.note.id,1)
  assert.deepEqual(calls,[['insert',8]])
})
for(const choice of [0,1])test('permanent merge is gated by confirmation '+choice,async()=>{
  const {p,calls,data,decisions}=panel()
  await p.loadFor(8,'browse')
  await p.combinedView()
  decisions.push(choice)
  await p.confirmChange(true)
  assert.deepEqual(calls,choice?[['update',1,3]]:[])
  assert.equal(data.length,choice?1:3)
})
test('snapshot changed after preview blocks merge',async()=>{
  const {p,calls,data,decisions}=panel()
  await p.loadFor(8,'browse')
  await p.combinedView()
  data[1].content='cloud change'
  decisions.push(1)
  await p.confirmChange(true)
  assert.equal(p.loadFailed,true)
  assert.deepEqual(calls,[])
})
for(const choice of [0,1])test('delete confirmation affects only the selected note '+choice,async()=>{
  const {p,calls,data,decisions}=panel()
  await p.loadFor(8,'browse')
  await p.choose(2)
  decisions.push(choice)
  await p.confirmChange(false)
  await p.noteWrites
  assert.deepEqual(calls,choice?[['delete',2]]:[])
  assert.deepEqual(data.map(n=>n.id),choice?[1,3]:[1,2,3])
})
test('late delete confirmation cannot affect a new selection', async()=>{
  const {p,calls,decisions}=panel()
  await p.loadFor(8,'browse')
  await p.choose(1)
  decisions.push(1)
  const pending=p.confirmChange(false)
  p.currentArticleId=9
  await pending
  assert.deepEqual(calls,[])
})
for(const [flag,request] of [['showSettings','settingsBackRequest'],['showCloudSync','cloudBackRequest'],
  ['cloudTaskOpen','cloudTaskBack'],['transferTaskOpen','transferTaskBack']]){
  test('Back dispatches only to the top layer '+flag,()=>{
    const state=new Map([[flag,true]])
    const View=load('class V {'+part(index,'  private requestUi(', '  private exportArticlesCitation(')+'}', 'V',
      {AppStorage:{get:k=>state.get(k),setOrCreate:(k,v)=>state.set(k,v)}})
    const p=Object.assign(new View(),{showSettings:true,[flag]:true})
    assert.equal(p.onBackPress(),true)
    assert.equal(p.showSettings,true)
    assert.equal(state.get(request),1)
    assert.equal(state.size,2)
  })
}
test('back respects the foreground drawer and tablet docking',()=>{
  const Page=load('class P {'+part(index,'  onBackPress():','  private exportArticlesCitation(')+'}','P',
    {AppStorage:{get:()=>false}})
  const p=Object.assign(new Page(),{isNarrowLayout:true,isLeftOpen:true,isRightOpen:true,topDrawerSide:'left',detailFloats:()=>true})
  assert.equal(p.onBackPress(),true)
  assert.equal(p.isLeftOpen,false)
  assert.equal(p.isRightOpen,true)
  assert.equal(p.onBackPress(),true)
  assert.equal(p.isRightOpen,false)
  assert.equal(p.onBackPress(),false)
})
test('expanded fold is centered, external windows and a docked keyboard do not double count insets',()=>{
  const FoldInsets=load(source('utils/LayoutMetrics'),'FoldInsets')
  const listeners=new Map()
  const events={on:(key,cb)=>listeners.set(key,cb),off:key=>listeners.delete(key)}
  const rect={left:0,top:0,width:1600,height:1600}
  let state=1, saved, crease={left:790,top:0,width:20,height:1600}
  const display={...events,FoldStatus:{FOLD_STATUS_EXPANDED:1,FOLD_STATUS_HALF_FOLDED:3},
    isFoldable:()=>true,getFoldStatus:()=>state,getDefaultDisplaySync:()=>({id:1,densityPixels:2}),
    getCurrentFoldCreaseRegion:()=>({displayId:1,creaseRects:[crease]})}
  const monitor=load(source('utils/FoldMonitor'),'FoldMonitor',{display,FoldInsets,AppStorage:{setOrCreate:(k,v)=>{saved=v}}})
  monitor.start({getMainWindowSync:()=>({...events,getWindowProperties:()=>({displayId:1,windowRect:rect})})})
  assert.equal(saved.expanded,true)
  rect.left=1000
  listeners.get('windowRectChange')()
  assert.equal(saved.expanded,false)
  rect.left=0
  state=3
  crease={left:0,top:790,width:1600,height:20}
  listeners.get('foldStatusChange')()
  assert.equal(saved.bottom,413)
  listeners.get('keyboardHeightChange')(500)
  assert.equal(saved.bottom,163)
  listeners.get('keyboardHeightChange')(900)
  assert.equal(saved.bottom,0)
  monitor.stop()
  assert.equal(listeners.size,0)
})
