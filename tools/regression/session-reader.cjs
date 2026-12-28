'use strict'
// Run production reader/session logic. Only the ArkUI renderer, asynchronous
// bridge transport, and database adapter are replaced.
const test = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const read = file => readFileSync(join(__dirname, '../../entry/src/main', file), 'utf8')
const file = name => read('ets/' + name + '.ets')
const reader = file('components/PdfReaderView')
const panel = file('components/ReaderVersionPanel')
const compare = file('components/PdfVersionDialog')
const ai = file('components/AiStreamDialog')
const html = read('resources/rawfile/pdfjs/pdf_viewer.html')
const noop = () => {}
function section(text, a, b) {
  const start = text.indexOf(a), end = b ? text.indexOf(b, start + a.length) : text.length
  assert.ok(start >= 0 && end > start, a)
  return text.slice(start,end)
}
const js = stripTypeScriptTypes([
  section(reader, 'const PDF_TOOLBAR_COMPACT_WIDTH', 'interface ReaderThemePreset'),
  section(file('model/DBHelper'), 'class PdfAnnotationSnapshot', '// Bump only'),
  file('model/Attachment'), file('components/PdfTranslationPolicy'),
  section(reader, 'class ReaderAnnotationSession', '@Component'),
  section(reader, 'export async function readerReadyForReplacement'),
  'class Reader {',
  section(reader, '  private async loadPdfAnnotations(', '  private chooseAnnotationVersion('),
  section(reader, '  private async openPdf(', '  private runJs('),
  section(reader, '  private normalizeJavaScriptResult(', '  private changeZoom('),
  section(reader, '  private async finishReader(', '  private releaseViewerDocument('),
  section(reader, '  private versionPanelWidth(', '  @Builder'),
  section(reader, '  private placeTranslation(', '  private runPanelTranslate('),
  section(reader, '  private translationDraftKey(', '  private draftFailed('),
  '} class Panel {',
  section(panel, '  private entries(', '  private info('),
  '} class Compare {',
  section(compare, '  private async loadStats(', '  aboutToDisappear()'),
  '} class Assistant {',
  section(ai,'  private async prepareSource(', '  private versionLabel('),
  section(ai,'  private begin(', '  private async toggleHistory('),
  '}'
].join('\n').replace(/^export /gm, ''))
function fixture() {
  const rows = new Map()
  const saved = []
  const cache = new Map([['pdfReadPage_8',73]])
  const pages = Function(stripTypeScriptTypes('class PreferencesUtil {' +
    section(file('utils/PreferencesUtil'), '  static getPdfReadPage(', '  static getReaderZoomScale(') +
    '}')+'\nreturn PreferencesUtil')()
  pages.prefs = {getSync:(key,fallback)=>cache.get(key)??fallback}
  pages.persist = (key,value)=>cache.set(key,value)
  const prefs = {
    getPdfSidebar: (id, version) => version === 'a' ? 'thumbs' : '',
    setPdfSidebar: (...args) => saved.push(args), setPdfReadPage: pages.setPdfReadPage, getPdfReadPage: pages.getPdfReadPage
  }
  const db = {
    queryPrimaryAttachment: async id => ({id: 'a', itemId: id}),
    queryPdfAnnotationSnapshot: async () => null,
    saveTranslationDraft: async (owner, key, data) => data ? rows.set(key,data) : rows.delete(key),
    savePdfAnnotationsJson: async (owner, annotationsJson) => ({annotationsJson, modifiedTime: 1}),
    queryPdfReadingState: async () => null,
    savePdfReadingState: async (...args) => saved.push(args),
    aiSourceId: async () => 'pdf:a'
  }
  const { Session, P, ready, Reader, Panel, Compare, Assistant } = Function(
    'DBHelper', 'PreferencesUtil', 'hilog', 'DOMAIN', 'TAG', 'setTimeout',
    js + '\nreturn {Session:ReaderAnnotationSession, P:PdfTranslationPolicy, ready:readerReadyForReplacement, Reader, Panel, Compare, Assistant}'
  )(db, prefs, {info:noop, warn:noop, error:noop}, 0, '', callback => {queueMicrotask(callback);return 1})
  Session.restore = async () => new Map(rows)
  const session = Object.assign(new Session(8, null), {attachmentId: 'a'})
  const r = Object.assign(new Reader(), {loadedArticleId:8, annotationBridge:{session}, loadToken:1,
    isActive:true, viewerReady:true, layerRegistered:true, trMode:'auto', translateEnabled:true,
    totalPages:33, trLabel:x=>x, showToastMessage:noop, resumeEpoch:0, runViewerScript:noop})
  const info = {anchorKey:'2:1-2:5', selectionPage:3, selectionId:89, text:'Text', canAnnotate:true}
  return {r, rows, session, saved, prefs, db, Session, P, ready, info, Panel, Compare, Assistant}
}

test('closing a detached tab retains the last pushed mark and keeps its owner visible until recovery', async () => {
  const {r,session,Session,rows,db,ready} = fixture()
  const published = []
  Session.publish = ids => published.push([...ids])
  db.savePdfAnnotationsJson = async () => {throw Error('offline')}
  r.runJs = async () => {throw Error('detached')}
  session.accept(1,'[{"id":"first"}]')
  await r.finishReader(session, {articleId:8, currentPage:4, totalPages:12}, true)
  await session.storageWrite
  assert.deepEqual(published.at(-1), [8])
  assert.equal(rows.size,1)
  assert.equal(await ready(8),false)
  db.queryPrimaryAttachment = async () => ({id:'b'})
  assert.equal(await ready(8),true)
  Session.unsaved.clear()
  await r.loadPdfAnnotations(1)
  assert.equal(r.annotationBridge.session.attachmentId,'b')
  assert.equal(r.annotationBridge.session.json,'[]')
  assert.equal(Session.unsaved.get(8).length,1)
  db.queryPrimaryAttachment = async () => ({id:'a'})
  await r.loadPdfAnnotations(1)
  const active = r.annotationBridge.session
  assert.equal(active.json,session.json)
  assert.equal(active.needsSave(),true)
  assert.equal(rows.size,1)
  db.savePdfAnnotationsJson = async (id, annotationsJson, baseline, receipt, version) => {
    assert.equal(version,'a')
    return {annotationsJson,modifiedTime:2}
  }
  await active.flush()
  await active.storageWrite
  assert.equal(rows.size,0)
  assert.deepEqual(published.at(-1),[])
  assert.equal(await ready(8),true)
})
test('duplicate loads, unreadable snapshots and other owners cannot revive or cross-apply marks', async () => {
  const {Session,rows,session} = fixture()
  session.json='[{"id":1}]'
  session.retainDraft()
  await session.storageWrite
  rows.set('marks:invalid',JSON.stringify({article:8,version:'a',saved:'[]',content:'[{}]'}))
  rows.set('marks:foreign',JSON.stringify({article:80,version:'a',saved:'[]',content:session.json}))
  rows.set('marks:torn','{')
  Session.unsaved.clear()
  await Promise.all([Session.loadRecovery(8),Session.loadRecovery(8)])
  assert.equal(Session.unsaved.get(8).length,1)
  assert.equal(Session.unsaved.get(8)[0].json,session.json)
  assert.equal(rows.size,4)
})
test('recovery cancelled during a PDF replacement never overwrites the new primary',async () => {
  const {r,db,session,Session} = fixture()
  session.json='[{"id":"unsaved"}]'
  session.retainDraft()
  db.queryPdfAnnotationSnapshot=async () => ({modifiedTime:99,annotationsJson:'[{"id":"remote"}]'})
  let writes=0
  db.savePdfAnnotationsJson=async () => { writes++ }
  r.chooseAnnotationVersion = async () => {
    db.queryPrimaryAttachment=async () => ({id:'b'})
    return 'draft'
  }
  r.annotationBridge.session=null
  await r.loadPdfAnnotations(1)
  assert.equal(r.annotationLoadFailed,true)
  assert.equal(r.annotationBridge.session,null)
  assert.equal(writes,0)
  assert.equal(Session.unsaved.get(8)[0],session)
})
test('page, zoom, fit, layout and sidebar round trip by attachment, without inheriting a stale page',async () => {
  const {r,db,session,saved} = fixture()
  const state={id:session.id,revision:0,page:17,json:'[]',zoomScale:1.75,viewMode:'spread',fitMode:'custom',sidebarMode:'thumbs'}
  r.runJs=async () => JSON.stringify(JSON.stringify(state))
  await r.finishReader(session,{articleId:8,totalPages:29},true)
  assert.deepEqual(saved[0],[8,'a','thumbs'])
  assert.equal(saved[1][1],'a')
  db.queryPdfReadingState=async () => saved[1][0]
  r.readablePdfSize=() => 128
  await r.openPdf('a.pdf',1,128)
  assert.deepEqual([r.currentPage,r.zoomScale,r.viewMode,r.fitMode,r.sidebarMode],[17,1.75,'spread','custom','thumbs'])
  db.queryPdfReadingState=async () => null
  r.currentPage=1
  await r.openPdf('a.pdf',1,128)
  assert.equal(r.currentPage,17)
  session.attachmentId='b'
  await r.openPdf('b.pdf',1,128)
  assert.deepEqual([r.currentPage,r.sidebarMode],[1,''])
})
test('an uncertain save cannot be acknowledged by identical annotations belonging to a different PDF',async () => {
  const {session,db}=fixture()
  session.json='[{"id":"shared"}]'
  db.savePdfAnnotationsJson=async () => {throw Error('reply interrupted')}
  db.queryPdfAnnotationSnapshot=async () => {
    db.queryPrimaryAttachment=async () => ({id:'b'})
    return {modifiedTime:20,annotationsJson:session.json}
  }
  await session.flush()
  assert.equal(session.needsSave(),true)
  assert.equal(session.saveStatus(),'failed')
})
test('a page request from another attachment cannot navigate in this PDF',() => {
  const {r}=fixture()
  const scripts=[]
  r.runViewerScript=js=>scripts.push(js)
  r.pageRequest=7
  r.pageSource='pdf:b'
  r.onPageRequest()
  r.pageRequest=34
  r.pageSource='pdf:a'
  r.onPageRequest()
  assert.equal(scripts.length,0)
  r.pageRequest=-7
  r.onPageRequest()
  r.onPageRequest()
  assert.deepEqual(scripts,['window.renderPage(7)'])
})
test('version cards isolate marks, passages and chats even for identical PDF file names and timestamps',async () => {
  const {P,Panel,db,info}=fixture()
  for(const id of ['a','b']) P.retain(P.draftKey(8,id,info),id,'#123456',true)
  P.retain(P.draftKey(80,'b',info),'foreign','#123456',false)
  db.queryAttachmentsByItemId=async () => ['b','a'].map(id=>({itemId:8,id,fileName:'original.pdf',createdTime:1}))
  db.pdfVersionData=async () => ({marks:{annotationsJson:'[{"id":3}]'},reading:{currentPage:5,totalPages:9}})
  db.articleChatPage=async (id,start,sourceId) => [{id:sourceId==='pdf:a'?57:82,sourceId,articleId:id}]
  db.queryAiMessages=async chatId=>[{chatId,content:'ok'},{chatId,kind:'plan'},{chatId:82,content:'foreign'}]
  const p=Object.assign(new Panel(),{epoch:0,articleId:8,version:'a',page:9,pages:12,currentJson:'[{"id":1},{"id":2}]',
    recoveryCount:()=>0,t:v=>v})
  await p.reload()
  assert.equal(p.failed,false)
  assert.deepEqual(p.versions.map(v=>[v.file.id,v.ordinal,v.page,v.marks,v.passages.map(d=>d.text)]),
    [['a',1,9,2,['a']],['b',2,5,1,['b']]])
  assert.deepEqual(p.chats.map(c=>c.id),[57])
  await p.readChat(82)
  assert.equal(p.chat,0)
  await p.readChat(57)
  assert.deepEqual(p.messages,[{chatId:57,content:'ok'}])
  db.aiSourceId=async () => 'pdf:b'
  await p.reload()
  assert.equal(p.failed,true)
})
test('resume waits for rendering, checks original text and keys, and never consumes a different draft',async () => {
  const {r,P,info,session}=fixture()
  const key=P.draftKey(8,'a',info)
  P.retain(key,'local note','#000000',true)
  const draft=P.passages(8)[0]
  let calls=0, opened=0
  r.runJs=async () => ++calls === 1 ? 'pending' : JSON.stringify(info)
  r.consumeSelection=selection=>{r.trSelection=selection;r.trDraftSaved=true}
  r.startTranslationNote=()=>{opened++;r.trEditing=true}
  session.attachmentId='b'
  await r.resumePassage(draft)
  assert.equal(calls,0)
  session.attachmentId='a'
  await r.resumePassage(draft)
  assert.equal(r.currentPage,3)
  assert.equal(calls,2)
  assert.equal(opened,1)
  assert.equal(r.resumingDraft,false)
  r.trEditing=false
  r.runJs=async () => JSON.stringify({...info,text:'shifted'})
  await r.resumePassage(draft)
  assert.equal(opened,1)
  r.runJs=async () => {r.isActive=false;return JSON.stringify(info)}
  await r.resumePassage(draft)
  assert.equal(opened,1)
  assert.deepEqual([...P.owners()],[8])
  await P.accepted(key,'local note')
  assert.equal(P.owners().size,0)
})
test('the viewer checks session, exact DOM offsets and original text before enabling a recovered note',() => {
  const window={},node={},changes=[]
  const pagesHost={querySelector:()=>null}
  const sel={setBaseAndExtent:(...args)=>changes.push(args),removeAllRanges:()=>changes.push('clear')}
  window.getSelection=()=>sel
  window.getSelectionText=()=>JSON.stringify({anchorKey:'2:1-2:5',text:'Text',canAnnotate:true})
  Function('window','pagesHost','annotationSession','annotationsReadOnly','translationEnabled','translationBlocked',
    'selectionPointerActive','documentHandle','suppressSelectionTranslation','resetTranslationRange',
    section(html,'    window.resumeTranslationDraft =','    window.addTranslationNote =')
  )(window,pagesHost,7,false,true,()=>false,false,{},noop,noop)
  const resume=window.resumeTranslationDraft
  assert.equal(resume(8,'2:1-2:5','Text'),'busy')
  assert.equal(resume(7,'2:1-2:5','Text'),'pending')
  pagesHost.querySelector=()=>({_citeoraTextModel:{chars:[null,{node,domStart:1},null,null,{node,domEnd:5}]}})
  assert.equal(JSON.parse(resume(7,'2:1-2:5','Text')).canAnnotate,true)
  assert.deepEqual(changes[0],[node,1,node,5])
  assert.equal(resume(7,'2:1-2:5','Changed'),'stale')
  assert.equal(changes.at(-1),'clear')
})
test('AI context change while opening and invalid history choices do not start a new summary',async () => {
  const {Assistant}=fixture()
  let summaries=0
  const a=Object.assign(new Assistant(),{articleId:8,owner:8,expectedSource:'pdf:b',cancelled:()=>false,
    createAndSummarize:async()=>{summaries++}})
  await a.prepareSource()
  assert.equal(a.stale,true)
  assert.equal(a.streaming,false)
  await a.loadOrStart({id:10,articleId:80,sourceId:'pdf:a'})
  assert.equal(summaries,0)
})
test('phone, tablet, desktop and unfolded layouts reserve no unused strip between PDF and side panel',() => {
  const {r}=fixture()
  Object.assign(r,{readerAreaHeight:678,trSelection:{},trRaw:'',sidebarMode:'',trPreference:'side',trSideSize:364,
    ui:{control:44},adjustSelectionInset:noop})
  for (const [width,expanded] of [[360,false],[800,false],[1320,false],[810,true],[940,true]]) {
    r.readerToolbarWidth=width
    r.workspaceWidth=width
    r.fold={expanded}
    r.placeTranslation()
    if (width===360) assert.equal(r.trLayout,'bottom')
    else assert.equal(r.trLayout,'side')
    assert.equal(r.trPanelX+r.trWidth,width)
    if (width===360) assert.equal(r.versionPanelWidth(),width)
    else assert.ok(width-r.versionPanelWidth()>=398)
  }
})
test('toolbar controls and the menu fit at all breakpoints, including back navigation and AI',() => {
  const {r}=fixture()
  for (const control of [34,36,44]) {
    for (const assistant of [true,false]) {
      for (const back of [true,false]) {
        for (let w=240;w<=1560;w++) {
          Object.assign(r,{ui:{control},readerToolbarWidth:w,assistantEnabled:assistant,showBackButton:back})
          const unit=control+2
          const occupied=14+(back?44:0)+(assistant && w>=300?unit:0)+(w>=250?4:3)*unit+
            (w>=560?3*control+10:0)+(r.showPageControls()?219:0)+
            (r.showViewModes()?2*unit:0)+(r.showVersionsButton()?64:0)
          assert.ok(occupied<=w,'controls overflow at '+w)
          if(w>=800) assert.ok(r.showViewModes() && r.showPageControls())
          if(w>=920) assert.ok(r.showVersionsButton())
        }
      }
    }
  }
  const menu=section(reader,'  compactToolbarMenuBuilder()', '  compactToolbarMoreButton()')
  for(const name of ['reader_fit_width','reader_single_page','reader_dual_page']) {
    assert.ok(menu.includes('app.media.'+name))
    assert.ok(section(reader,'  build() {').includes('app.media.'+name)||name==='reader_fit_width'&&
      section(reader,'  build() {').includes('this.fitWidthButton()'))
  }
})
test('cold-start replacement guard and history dialog count drafts and chats per PDF',async () => {
  const {Session,session,db,Compare,rows,P,info,ready}=fixture()
  session.json='[{"id":"pending"}]'
  session.retainDraft()
  await session.storageWrite
  Session.unsaved.clear()
  Session.restore=undefined
  const key=P.draftKey(8,'a',info)
  rows.set(key,JSON.stringify({text:'note',color:'#abc123',highlight:false}))
  db.queryTranslationDrafts=async () => new Map(rows)
  assert.equal(await ready(8),false)
  db.queryPrimaryAttachment=async () => ({id:'b'})
  assert.equal(await ready(8),true)
  const previous={id:'b',itemId:8},incoming={id:'a',itemId:8}
  db.articleChatPage=async (id,start,source)=>Array(source==='pdf:a'?51:4)
  const c=Object.assign(new Compare(),{preview:{previous,incoming},t:(zh,en)=>en})
  await Promise.all([c.loadStats(previous,true),c.loadStats(incoming,false)])
  assert.equal(c.previousStats,'0 drafts · 4 AI chats')
  assert.equal(c.incomingStats,'2 drafts · 50+ AI chats')
  db.articleChatPage=async () => {throw Error('closed')}
  await c.loadStats(previous,true)
  assert.equal(c.previousStats,'0 drafts · — AI chats')
})
