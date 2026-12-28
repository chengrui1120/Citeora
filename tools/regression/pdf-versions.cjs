'use strict'
// Run real reader methods, PDF version decisions and DB transactions. The platform
// PDF search, ArkUI, preferences, files and relationalStore adapter are doubles.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const { DatabaseSync } = require('node:sqlite')
const source = name => readFileSync(join(__dirname,'../../entry/src/main/ets/'+name+'.ets'),'utf8')
function load(code, env, result) {
  const js = stripTypeScriptTypes(code.replace(/^import .*$/gm,'').replace(/^export /gm,'').replace(/^@Observed\r?$/gm,''))
  return Function(...Object.keys(env), js+'\nreturn '+result)(...Object.values(env))
}
const reader = source('components/PdfReaderView')
function methods(from,to) {
  const a=reader.indexOf('  private '+from), b=reader.indexOf('  private '+to,a+1)
  assert.ok(a>=0 && b>a,from)
  return reader.slice(a,b)
}
const Attachment=load(source('model/Attachment'),{},'Attachment')
const PdfReadingState=load(source('model/PdfReadingState'),{},'PdfReadingState')
const PdfAnnotationSnapshot=load(source('model/DBHelper').split('// Bump only')[0],{},'PdfAnnotationSnapshot')
const policy=()=>load(source('components/PdfTranslationPolicy'),{},'PdfTranslationPolicy')
const noop=()=>{}
const hilog={warn:noop,info:noop,error:noop}
function file(id) {
  return Object.assign(new Attachment(),{id,itemId:71,fileSize:256,relativePath:'Storage/'+id+'/original.pdf'})
}
async function fixture(t) {
  class RdbPredicates {
    constructor(table) { this.table=table; this.args={} }
    equalTo(key,val) { this.args[key]=val; return this }
    and() { return this }
    where() { return ' WHERE '+Object.keys(this.args).map(k=>k+'=?').join(' AND ') }
  }
  const env={hilog, AppStorage:{get:noop,setOrCreate:noop},Attachment,PdfReadingState,
    LiteratureItem:load(source('model/LiteratureItem'),{ReadStatus:{Unread:0}},'LiteratureItem'),
    relationalStore:{RdbPredicates,SecurityLevel:{},ConflictResolution:{ON_CONFLICT_REPLACE:true}}}
  const [D,...tables]=load(source('model/DBHelper'),env,
    '[DBHelper,SQL_CREATE_LOCAL_ARTICLES_TABLE,SQL_CREATE_ATTACHMENTS_TABLE,SQL_CREATE_CLOUD_SYNC_EVENTS_TABLE,'+
    'SQL_CREATE_APP_METADATA_TABLE,SQL_CREATE_PDF_READING_STATES_TABLE,SQL_CREATE_PDF_ANNOTATIONS_TABLE]')
  const db=new DatabaseSync(':memory:')
  t.after(()=>db.close())
  db.exec(tables.join(';')+'; ALTER TABLE local_articles ADD COLUMN hasPrimaryAttachment INTEGER DEFAULT 0;'+
    ' INSERT INTO local_articles(id) VALUES(71)')
  D.store={
    beginTransaction:()=>db.exec('BEGIN'),commit:()=>db.exec('COMMIT'),rollBack:()=>db.exec('ROLLBACK'),
    query:(p,columns)=>D.store.querySql('SELECT '+columns.join(',')+' FROM '+p.table+p.where(),Object.values(p.args)),
    querySql:(sql,args=[])=>{
      const rows=db.prepare(sql).all(...args)
      let row
      const value=i=>Object.values(row)[i]
      return {goToNextRow:()=>!!(row=rows.shift()),getColumnIndex:k=>Object.keys(row).indexOf(k),
        isColumnNull:i=>value(i)===null,getString:value,getLong:value,getDouble:value,close:noop}
    },
    executeSql:(sql,args=[])=>db.prepare(sql).run(...args),
    insert:(table,values,replace=false)=>db.prepare((replace?'INSERT OR REPLACE INTO ':'INSERT INTO ')+table+
      ' ('+Object.keys(values).join(',')+') VALUES ('+Object.keys(values).map(()=>'?').join(',')+')')
      .run(...Object.values(values)).lastInsertRowid,
    update:(values,p)=>db.prepare('UPDATE '+p.table+' SET '+Object.keys(values).map(k=>k+'=?').join(',')+p.where())
      .run(...Object.values(values),...Object.values(p.args)).changes
  }
  const old=file('11111111'), next=file('22222222')
  await D.insertAttachment(old,true,'')
  const json=JSON.stringify([{id:1,type:'note',page:3,x:0.2,y:0.3,text:'old note',quote:'unique quotation'}])
  const baseline=await D.savePdfAnnotationsJson(71,json,null,undefined,old.id)
  const reading=Object.assign(new PdfReadingState(),{articleId:71,currentPage:4,totalPages:16,zoomScale:1.2})
  await D.savePdfReadingState(reading,old.id)
  const plan={baseline,archive:true,migrated:'[]',invalidate:noop}
  const replace=(check=()=>true)=>D.insertAttachment(next,true,old.id,'',undefined,false,check,undefined,plan)
  return {D,db,old,next,plan,reading,json,replace}
}
test('atomic replacement isolates old marks, progress and delayed writes, restoring each version in both directions',async t=>{
  const {D,old,next,plan,reading,json,replace}=await fixture(t)
  await replace()
  assert.equal((await D.queryPrimaryAttachment(71)).id,next.id)
  assert.equal((await D.queryAttachmentById(old.id)).isPrimary,false)
  assert.deepEqual(await D.pdfVersionLabels(71),[old.id,'archived:'+old.id])
  assert.equal(await D.queryPdfReadingState(71),null)
  const fresh=await D.queryPdfAnnotationSnapshot(71)
  assert.equal(fresh.annotationsJson,'[]')
  assert.ok(fresh.modifiedTime>plan.baseline.modifiedTime)
  assert.equal(await D.savePdfAnnotationsJson(71,json,fresh,undefined,old.id),null)
  await D.savePdfReadingState(reading,old.id)
  assert.equal(await D.queryPdfReadingState(71),null)
  const revised=await D.savePdfAnnotationsJson(71,'[{"id":2}]',fresh,undefined,next.id)
  await D.savePdfReadingState({...reading,currentPage:8},next.id)
  await D.restorePdfVersion(next,old,{...plan,baseline:revised},()=>true)
  const restored=await D.queryPdfAnnotationSnapshot(71)
  assert.equal(restored.annotationsJson,json)
  assert.ok(restored.modifiedTime>revised.modifiedTime)
  assert.equal((await D.queryPdfReadingState(71)).currentPage,4)
  assert.equal((await D.queryActiveLiteratureItemById(71)).filePath,old.relativePath)
  await D.restorePdfVersion(old,next,{...plan,baseline:restored},()=>true)
  assert.equal((await D.queryPdfAnnotationSnapshot(71)).annotationsJson,revised.annotationsJson)
  assert.equal((await D.queryPdfReadingState(71)).currentPage,8)
})
for (const fail of ['late file change','changed marks','cache unavailable','sync event failure']) {
  test('version rollback on '+fail,async t=>{
    const {D,db,old,plan,replace}=await fixture(t)
    if(fail==='cache unavailable')plan.invalidate=()=>{throw Error('cache unavailable')}
    if(fail==='changed marks')await D.savePdfAnnotationsJson(71,'[]',plan.baseline)
    if(fail==='sync event failure')db.exec("CREATE TRIGGER fail BEFORE INSERT ON cloud_sync_events BEGIN SELECT RAISE(ABORT,'disk full'); END")
    const before=await D.queryPdfAnnotationSnapshot(71)
    const events=()=>db.prepare('SELECT count(*) AS n FROM cloud_sync_events').get().n
    const count=events()
    await assert.rejects(replace(()=>fail!=='late file change'))
    assert.equal((await D.queryPrimaryAttachment(71)).id,old.id)
    assert.equal((await D.queryPdfReadingState(71)).currentPage,4)
    assert.deepEqual(await D.queryPdfAnnotationSnapshot(71),before)
    assert.deepEqual(await D.pdfVersionLabels(71),[])
    assert.equal(events(),count)
  })
}
for (const cancel of [true,false]) {
  test('reviewed picker '+(cancel?'cancels staging without touching the old PDF':'preserves both PDFs and publishes the new primary'),async t=>{
    const {D,old,next,plan,json}=await fixture(t)
    const discarded=[]
    const storage={
      generateHexId:async()=>next.id,buildPdfFileName:title=>title+'.pdf',
      getFileNameFromUri:()=> 'paper%20v2.pdf',
      saveFileToHexStorage:async(id,uri,name)=>{assert.equal(name,'paper v2.pdf');return next},
      resolveIncomingFilePath:()=>'/tmp/staged',syncLibraryStructure:async()=>true,
      discardIncomingFile:path=>{discarded.push(path);return true},
      deleteAttachmentFiles:()=>assert.fail('old file was deleted')
    }
    const picker={DocumentSelectOptions:class{},DocumentViewPicker:class{async select(){return ['test.pdf']}}}
    const S=load(source('services/ManualPdfImportService'),{DBHelper:D,Attachment,StorageService:storage,picker,
      hilog,fs:{statSync:()=>({size:256,mtime:1,ctime:2,ino:12})}},'ManualPdfImportService')
    S.isValidPdfFile=()=>true
    let reviewed=false
    const result=await S.pickAndAttachToArticle(71,{},async(item,prior,incoming)=>{
      reviewed=true
      assert.equal(prior.id,old.id)
      assert.equal(incoming.id,next.id)
      assert.equal((await D.queryPrimaryAttachment(71)).id,old.id)
      return cancel?null:plan
    })
    assert.equal(result.failed,0,result.errorMessage)
    assert.equal(reviewed,true)
    assert.equal(result.cancelled,cancel)
    assert.equal((await D.queryPrimaryAttachment(71)).id,cancel?old.id:next.id)
    assert.equal((await D.queryPdfAnnotationSnapshot(71)).annotationsJson,cancel?json:'[]')
    assert.deepEqual(discarded,cancel?[next.relativePath]:[])
    assert.ok(await D.queryAttachmentById(old.id))
  })
}
test('unreviewed legacy calls cannot clear reading or annotation data',async t=>{
  const {D,old,next,json}=await fixture(t)
  await assert.rejects(D.insertAttachment(next,true,old.id),/请先确认/)
  assert.equal((await D.queryPrimaryAttachment(71)).id,old.id)
  assert.equal((await D.queryPdfAnnotationSnapshot(71)).annotationsJson,json)
})
test('restore fails closed on missing file, changed target or incomplete history',async t=>{
  const {D,db,old,next,plan,replace}=await fixture(t)
  await replace()
  plan.baseline=await D.queryPdfAnnotationSnapshot(71)
  await assert.rejects(D.restorePdfVersion(next,old,plan,()=>false))
  await assert.rejects(D.restorePdfVersion(next,{...old,fileSize:1},plan,()=>true))
  db.exec("DELETE FROM citeora_app_metadata WHERE metadataKey GLOB 'pdfVersion:*'")
  await assert.rejects(D.restorePdfVersion(next,old,plan,()=>true))
  assert.equal((await D.queryPrimaryAttachment(71)).id,next.id)
  assert.deepEqual(await D.queryPdfAnnotationSnapshot(71),plan.baseline)
})
test('only unique literal passages with valid new geometry are copied and the original remains intact',async t=>{
  const {D,old,next}=await fixture(t)
  const searches=[]
  const hit={pageIndex:7,rects:[{left:20,right:60,top:80,bottom:70}],contextString:'unique quotation'}
  class PdfDocument {
    loadDocument(){return 0}
    getPageCount(){return 20}
    getPage(){return {getWidth:()=>100,getHeight:()=>100,getRotation:()=>0,release:noop}}
    releaseDocument(){}
    async searchKey(text,cb) {
      searches.push(text)
      if(text==='unique quotation')cb([hit])
      if(text==='repeated') { cb([{...hit,contextString:text}]); cb([{...hit,contextString:text}]) }
      if(text==='different')cb([hit])
      if(text==='broken')cb([{...hit,contextString:text,rects:[{left:1,right:1,top:2,bottom:3}]}])
    }
  }
  const storage={resolveIncomingFilePath:()=>'/new'}
  const S=load(source('services/PdfVersionService'),{Attachment,DBHelper:D,PdfAnnotationSnapshot,StorageService:storage,
    canIUse:()=>true,pdfService:{PdfDocument,ParseResult:{PARSE_SUCCESS:0}},PdfTextCache:{invalidateVersion:noop}},'PdfVersionService')
  const preview=await S.preview({},'Article',old,next)
  assert.equal(preview.progress,25)
  assert.equal(preview.pages,20)
  assert.equal(preview.marks,1)
  assert.throws(()=>S.decide({},preview,1),/预览/)
  const texts=['unique quotation','repeated','different','broken','missing','abc']
  const rows=texts.map((text,i)=>({id:i+2,type:'textHighlight',text,page:1,position:{pageIndex:0,rects:[[0,0,2,2]]}}))
  preview.rows.push(...rows)
  const before=JSON.stringify(preview.rows)
  await S.match(preview)
  assert.equal(JSON.stringify(preview.rows),before)
  assert.deepEqual(searches,texts.slice(0,-1))
  assert.deepEqual(preview.moved.map(m=>m.id),[1,2])
  assert.equal(preview.moved[0].x,0.2)
  assert.equal(preview.moved[0].page,8)
  assert.deepEqual(preview.moved[1].position,{pageIndex:7,rects:[[20,70,60,80]]})
  assert.equal(S.decide({},preview,0).migrated,'[]')
  assert.equal(S.decide({},preview,2).archive,true)
  assert.deepEqual(JSON.parse(S.decide({},preview,1).migrated),preview.moved)
})
test('old extraction cannot repopulate the full-text cache after replacement',async()=>{
  let text='old',legacy='old',page=12
  const Cache=load(source('utils/PdfTextCache'),{fs:{accessSync:()=>!!text,unlinkSync:()=>{text=''},
    OpenMode:{},openSync:()=>({fd:1}),writeSync:(_,v)=>{text=v},closeSync:noop,mkdirSync:noop},
    hilog,PreferencesUtil:{removePdfTextCache:()=>{legacy=''},getPdfTextCache:()=>legacy,
      setPdfReadPage:(_,v)=>{page=v}}},'PdfTextCache')
  const old=Cache.epoch(71)
  Cache.invalidateVersion({},71)
  await Cache.write({},71,'stale',old)
  assert.equal(text+legacy,'')
  assert.equal(page,1)
  await Cache.write({},71,'new',Cache.epoch(71))
  assert.equal(text,'new')
})
test('local translation draft survives restart, can resume offline, and discard overtakes pending updates',async t=>{
  const {D,old,next}=await fixture(t)
  const saved=policy(), info={anchorKey:'span1',selectionPage:2,text:'exact passage'}
  const key=saved.draftKey(71,old.id,info)
  saved.persist=D.saveTranslationDraft
  saved.retain(key,'first','#f00',false)
  saved.retain(key,'last','#0f0',true)
  await new Promise(setImmediate)
  const P=policy()
  P.persist=D.saveTranslationDraft
  P.restore(await D.queryTranslationDrafts(71))
  assert.equal(P.draft(P.draftKey(71,next.id,info)),undefined)
  const Reader=load('class Reader {'+methods('translationDraftKey','async leaveTranslationNote')+'}',{PdfTranslationPolicy:P},'Reader')
  const r=Object.assign(new Reader(),{loadedArticleId:71,annotationBridge:{session:{attachmentId:old.id}},trSelection:info,
    trSeq:1,trBusy:true,trResult:'',trCanAnnotate:true,translationBlocked:()=>false,
    trPolicy:new P(),runViewerScript:noop,placeTranslation:noop})
  r.startTranslationNote()
  assert.equal(r.trEditing,true)
  assert.equal(r.trDraft,'last')
  assert.equal(r.trBusy,false)
  P.accepted(key,'last')
  await new Promise(setImmediate)
  assert.equal((await D.queryTranslationDrafts(71)).size,0)
})
test('selecting a known draft does not start any network request and stale translation is cleared',()=>{
  const P=policy(), info={anchorKey:'a',selectionPage:2,selectionId:1,text:'quote',canAnnotate:true,translate:true}
  P.retain(P.draftKey(71,'file',info),'draft','#ffaa33',true)
  const Reader=load('class Reader {'+methods('consumeSelection','onReaderSidebarChanged')+
    methods('translationDraftKey','async leaveTranslationNote')+'}',
    {PdfTranslationPolicy:P,PreferencesUtil:{getTranslateService:()=>'main'}},'Reader')
  const r=Object.assign(new Reader(),{loadedArticleId:71,annotationBridge:{session:{attachmentId:'file'}},
    translateEnabled:true,trMode:'auto',sidebarMode:'',trSeq:1,trResult:'stale',translationBlocked:()=>false,
    trPolicy:new P(),placeTranslation:noop,adjustSelectionInset:noop,runPanelTranslate:()=>assert.fail('unexpected network')})
  r.consumeSelection(info)
  assert.equal(r.trDraftSaved,true)
  assert.equal(r.trResult,'')
  assert.equal(r.trPanelOpen,true)
})
test('expanded fold uses physical workspace center after left navigation and avoids unusably narrow panes',()=>{
  const Reader=load('class Reader {'+methods('placeTranslation','runPanelTranslate')+'}',{PdfTranslationPolicy:policy()},'Reader')
  const r=Object.assign(new Reader(),{readerToolbarWidth:900,workspaceWidth:1200,readerInsetLeft:200,readerAreaHeight:700,
    fold:{expanded:true},trSelection:{},trRaw:'',sidebarMode:'',trPreference:'side',trSideSize:360,ui:{control:44},adjustSelectionInset:noop})
  r.placeTranslation()
  assert.equal(r.trPanelX,400)
  assert.equal(r.trWidth,500)
  r.readerInsetLeft=300
  r.placeTranslation()
  assert.equal(r.trLayout,'bottom')
})
test('scheduled search focus cannot steal focus after an editor opens',()=>{
  const events=[]
  let callback
  const Reader=load('class Reader {'+methods('focusPdfSearch','onSearchFocusRequested')+'}',
    {setTimeout:fn=>{callback=fn;return 5},clearTimeout:noop},'Reader')
  const r=Object.assign(new Reader(),{isActive:true,searchFocusTimerId:-1,
    pdfSearchInputController:{caretPosition:()=>events.push('caret')},
    getUIContext:()=>({getFocusController:()=>({requestFocus:id=>events.push(id)})})})
  r.focusPdfSearch()
  r.webEditorOpen=true
  callback()
  assert.deepEqual(events,[])
  r.webEditorOpen=false
  r.focusPdfSearch()
  callback()
  assert.deepEqual(events,['pdfSearchInput','caret'])
})
test('back closes the topmost reader layer first and preserves the note editor confirmation',()=>{
  const Reader=load('class Reader {'+methods('readerBack','onSearchFocusRequested')+'}',{},'Reader')
  const events=[]
  const r=Object.assign(new Reader(),{isActive:true,layerRegistered:true,trEditing:true,trPanelOpen:true,
    showReaderThemePicker:true,pdfSearchActive:true,leaveTranslationNote:()=>events.push('confirm'),
    closeTranslation:()=>events.push('close'),clearPdfSearch:()=>events.push('search')})
  r.readerBack()
  assert.equal(r.showReaderThemePicker,false)
  r.readerBack()
  r.trEditing=false
  r.readerBack()
  r.trPanelOpen=false
  r.readerBack()
  assert.deepEqual(events,['confirm','close','search'])
})
