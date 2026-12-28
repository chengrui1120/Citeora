'use strict'
const test = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const source = name => readFileSync(join(__dirname, '../../entry/src/main/ets/components', name + '.ets'), 'utf8')
const methods = (src, start, end) => {
  const a = src.indexOf(start), b = end ? src.indexOf(end, a + 1) : src.lastIndexOf('}')
  assert.ok(a >= 0 && b > a)
  return src.slice(a, b)
}
function view(src, env) {
  return Function(...Object.keys(env), stripTypeScriptTypes('class View {' + src + '}') + '\nreturn new View()')(...Object.values(env))
}
const detail = source('LocalArticleDetail')
const note = source('AddNoteDialog')
const manual = source('LocalArticleEditDialog')
test('the note body uses remaining height and the footer keeps its control size',()=>{
  assert.match(methods(note,'      TextArea(','.onChange('),/\.layoutWeight\(1\)/)
  assert.equal((methods(note,'        Button(', '    .enabled(!this.busy)').match(/\.height\(this.ui.control\)/g)||[]).length,2)
})
test('only active detail editors handle unmodified Escape and Ctrl+S, tags have no delayed save', () => {
  const storage = {}
  const p = view(methods(detail, '  private publishEditor()', '  private stopTimer()'), {
    AppStorage: {setOrCreate(k,v) {storage[k]=v}},
    KeyType: { Down: 1 }, KeyCode: { KEYCODE_ESCAPE: 27, KEYCODE_S: 83 }
  })
  Object.assign(p, {showEditDialog:false,showNoteDialog:false,showTagDialog:false,editorCancel:0,editorSave:0})
  const key = (keyCode, mods=['Ctrl'],type=1) => p.editorKey({keyCode,type,getModifierKeyState:([m])=>mods.includes(m)})
  assert.equal(key(83),false)
  for (const name of ['showEditDialog','showNoteDialog','showTagDialog']) {
    p[name] = true
    p.publishEditor()
    assert.equal(storage.detailEditorOpen,true)
    assert.equal(key(83,[]),false)
    assert.equal(key(83,['Ctrl','Shift']),false)
    assert.equal(key(83,['Ctrl'],2),false)
    assert.equal(key(83),true)
    assert.equal(key(27,[]),true)
    if(name === 'showTagDialog') assert.equal(p.showTagDialog,false)
    p[name] = false
  }
  p.publishEditor()
  assert.equal(storage.detailEditorOpen,false)
  assert.equal(p.editorSave,2)
  assert.equal(p.editorCancel,2)
  assert.match(detail, /@StorageProp\('detailBackRequest'\) @Watch\('backEditor'\)/)
  assert.match(manual, /@Watch\('saveArticle'\) saveRequest/)
  assert.match(note, /@Watch\('saveNote'\) saveRequest/)
})
function dialog(DBHelper={}, decision=0) {
  const p = view(methods(note,'  aboutToDisappear()', '  build()') + methods(note,'  private async saveNote('),
    {DBHelper, Note:class {}, hilog:{error(){},warn(){}}, DOMAIN:0,TAG:'', $r:s=>s})
  const calls = []
  return Object.assign(p, { calls, articleId:4, editingNote:null,noteContent:'draft',busy:false,closed:false,
    getUIContext:()=>({getPromptAction:()=>({
      async showDialog(){ calls.push('confirm'); return {index:decision} }, showToast(){calls.push('error')}
    })}), onSave:()=>calls.push('saved'), onCancel:()=>calls.push('cancelled') })
}
test('dirty note requires discard consent, unmodified existing note closes directly', async()=>{
  const p=dialog()
  await p.cancel()
  assert.deepEqual(p.calls,['confirm'])
  assert.equal(p.noteContent,'draft')
  p.editingNote={content:'draft'}
  await p.cancel()
  assert.deepEqual(p.calls,['confirm','cancelled'])
  const q=dialog({},1)
  await q.cancel()
  assert.deepEqual(q.calls,['confirm','cancelled'])
})
test('concurrent key and button save commit only once, stale completions leave the new editor alone', async()=>{
  for(const stale of [false,true]) {
    let release, inserts=0
    const p=dialog({insertNote:()=>{inserts++;return new Promise(r=>release=r)}})
    const saving=p.saveNote()
    await p.cancel()
    await p.saveNote()
    if(stale)p.aboutToDisappear()
    release(11)
    await saving
    assert.equal(inserts,1)
    assert.deepEqual(p.calls,stale?[]:['saved'])
  }
})
test('empty, failed and cross-article saves never close the note editor, retry compares against original content', async()=>{
  const p=dialog({insertNote:async()=>-1,updateNote:async(row,_,content)=>{
    assert.equal(row.articleId,4);assert.equal(content,'original');assert.equal(row.content,'draft')
  }})
  p.noteContent=' '
  await p.saveNote()
  assert.deepEqual(p.calls,[])
  p.noteContent='draft'
  await p.saveNote()
  assert.equal(p.busy,false)
  assert.deepEqual(p.calls,['error'])
  p.editingNote={articleId:5, content:'original',id:2}
  await p.saveNote()
  assert.deepEqual(p.calls,['error'])
  p.editingNote.articleId=4
  await p.saveNote()
  assert.deepEqual(p.calls,['error','saved'])
})
