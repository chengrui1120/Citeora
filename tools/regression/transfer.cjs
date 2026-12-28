// Run with Node 22.13+ using node --test tools/regression/transfer.cjs.
// Execute the ArkTS service and its actual hash implementation in memory.
// HarmonyOS file, database and platform boundaries are simulated.
const assert = require('node:assert/strict')
const { test } = require('node:test')
const { stripTypeScriptTypes } = require('node:module')
const { readFileSync } = require('node:fs')
const { resolve } = require('node:path')
const { createHash } = require('node:crypto')
const dbSource = stripTypeScriptTypes(source('utils/Sha256Compat')+'\n'+source('model/DBHelper').replace(/^import .*$/gm, ''))

function database() {
  class RdbPredicates {
    constructor(table) { this.table = table }
    and() { return this }
    equalTo(key, value) { this[key] = value; return this }
  }
  const relationalStore = { RdbPredicates, SecurityLevel: {}, ConflictResolution: {} }
  return Function('relationalStore', 'hilog', 'util', dbSource +
    '\nreturn {DBHelper, PdfAnnotationSnapshot, SQL_CREATE_CLOUD_SYNC_OBJECTS_TABLE}')(relationalStore, { info() {}, warn() {}, error() {} },
      {generateRandomUUID:()=>require('node:crypto').randomUUID(),TextEncoder:class {encodeInto(s){return Buffer.from(s)}}})
}

function source(name) {
  return readFileSync(resolve(__dirname, '../../entry/src/main/ets', name + '.ets'), 'utf8')
    .replace(/^import \{[^}]*\} from [^\n]+/gm, '')
    .replace(/^@Observed|^export /gm, '')
}

const service = stripTypeScriptTypes([
  source('model/LiteratureItem'), source('model/Note'), source('utils/ServiceMsg'),
  source('utils/Sha256Compat'), source('services/LibraryTransferService')
].join('\n'))

function fixture(files = new Map()) {
  const rows = new Map()
  const notes = new Map()
  const attachments = []
  const state = { strategy: 'ask', pending: false, sync: true, reading: null, now: 100, annotations: '[]' }
  const extraAnnotations = new Map()
  const deletes = new Map()
  const origins = new Map()
  const oldOrigins = new Map()
  const owners = new Map()
  const scoped = new Set()
  const collisions = new Set()
  const { DBHelper: db, PdfAnnotationSnapshot } = database()
  db.migrationReservedPaths=(id,owner)=>new Set([...rows.values()]
    .filter(r=>r.id!==owner&&r.filePath?.replaceAll('\\','/').toLowerCase().includes(id.toLowerCase()+'/'))
    .map(r=>r.filePath))
  const store = {
    executeSql(sql,args) {
      if(sql.startsWith('INSERT OR REPLACE INTO citeora_app_metadata')&&/^legacy(Source|Copy):/.test(args[0])){
        owners.set(args[0],args[1])
        return
      }
      if(sql.startsWith('INSERT OR IGNORE INTO citeora_app_metadata')&&args[0].startsWith('legacySeen:')){
        owners.set(args[0],'1')
        return
      }
      if(sql.includes('citeora_app_metadata')&&/^artifact(Owner|First):/.test(args[0])){
        if(!owners.has(args[0]))owners.set(args[0],args[1])
        return
      }
      if(sql.includes('citeora_app_metadata')&&args[0]?.startsWith?.('artifactCollision:')){
        collisions.add(Number(args[0].split(':')[1]))
        return
      }
      if(sql.includes('citeora_app_metadata')&&args[0]?.startsWith?.('artifactScope:')){
        scoped.add(Number(args[0].slice(14)))
        return
      }
      if(sql.includes('INSERT OR IGNORE INTO citeora_app_metadata')&&args[0].startsWith('archiveOrigin:')){
        oldOrigins.set(args[0].slice(14),Number(args[1]))
        return
      }
      if(sql.includes('INSERT OR REPLACE INTO item_sync_keys')||sql.includes('INSERT OR IGNORE INTO item_sync_keys')){
        const [origin,id]=args
        if(rows.has(id)&&(!origins.has(id)||sql.includes('REPLACE'))&&![...origins.values()].includes(origin))origins.set(id,origin)
        return
      }
      if (sql.startsWith("UPDATE cloud_sync_events SET status='completed'")) { state.pending = false; return }
      assert.match(sql,/(INSERT INTO|DELETE FROM) cloud_sync_events/)
    },
    beginTransaction() {}, commit() {}, rollBack() {},
    update(values, where) {
      if (where.table==='attachments') {
        const row=attachments.find(a=>a.id===where.id)
        if(!row||Object.keys(where).some(key=>key!=='table'&&
          (key==='isPrimary'?Number(row[key]):row[key])!==where[key]))return 0
        Object.assign(row,values)
        return 1
      }
      const row = rows.get(where.id)
      if (!row) return 0
      Object.assign(row, values)
      row.isStarred = !!row.isStarred
      row.hasPrimaryAttachment = !!row.hasPrimaryAttachment
      return 1
    },
    insert(table, values) {
      if (table === 'cloud_sync_events') return 1
      if (table === 'pdf_reading_states') {
        state.reading = { articleId: values.articleId, lastReadTime: values.lastReadTime }
        if(values.currentPage!==undefined)state.reading={...values}
        return 1
      }
      assert.equal(table, 'pdf_annotations')
      if (values.articleId !== 1) {
        extraAnnotations.set(values.articleId, { annotationsJson: values.annotationsJson, modifiedTime: values.modifiedTime })
        return 1
      }
      state.annotations = values.annotationsJson
      state.revision = values.modifiedTime
      return 1
    },
    delete(where) {
      if (where.table === 'pdf_reading_states') { state.reading = null; return 1 }
      assert.equal(where.table, 'pdf_annotations')
      if (where.articleId !== 1) return Number(extraAnnotations.delete(where.articleId))
      state.annotations = '[]'
      state.revision = undefined
      return 1
    }
  }
  Object.assign(db, {
    store, recordCloudSyncEvent() {},
    readCommittedImport: read => read(), prepareImport() {},
    queryLiteratureItemById: id => rows.get(id)?.clone() ?? null,
    queryLiteratureItemsKeysetPage: (date, id, size) => [...rows.values()]
      .filter(row => !row.deletedAt && (!id || row.id < id)).sort((a, b) => b.id - a.id).slice(0, size),
    findLiteratureItemIdByIdentity: row => [...rows.values()].find(x => x.doi === row.doi)?.id ?? 0,
    queryAllCollections: () => [], queryCollectionIdsByArticleId: () => [],
    queryTagsByArticleId: () => [], queryNotesByArticleId: id => [...notes.values()].filter(n=>n.articleId===id),
    insertNote: (articleId, content, dateAdded, dateModified, type) => {
      const id=notes.size+7
      notes.set(id,{id,articleId,content,dateAdded,dateModified,type})
      return id
    },
    deleteUnchangedImportedNote: n => Object.keys(n).every(k=>notes.get(n.id)?.[k]===n[k]) && notes.delete(n.id),
    deleteNote: id => notes.delete(id),
    queryPdfAnnotationSnapshot: id => id !== 1 ? extraAnnotations.get(id) ?? null : state.revision === undefined ? null : {
      annotationsJson: state.annotations, modifiedTime: state.revision
    },
    queryPdfReadingState: () => state.reading,
    queryAttachmentsByItemId: id => attachments.filter(a => a.itemId === id),
    queryAttachmentById: id => attachments.find(a => a.id === id) ?? null,
    insertAttachment: a => { attachments.push(a); if (a.isPrimary) rows.get(a.itemId).hasPrimaryAttachment = true },
    deleteAttachment: id => attachments.splice(attachments.findIndex(a => a.id === id), 1),
    hasPendingCloudSyncEventForItem: () => state.pending,
    pendingRestoreBoundary: () => state.pending ? 1 : 0,
    insertLocalArticle: row => { row.id = rows.size + 1; rows.set(row.id, row); return row.id },
    permanentlyDeleteLiteratureItem: async (id,_,expected,cleanup) => {
      if (expected && JSON.stringify(rows.get(id)) !== JSON.stringify(expected)) return false
      if (cleanup && !await cleanup()) return false
      for (let i=attachments.length-1;i>=0;i--) if (attachments[i].itemId===id) attachments.splice(i,1)
      return rows.delete(id)
    },
    queryTrashedLiteratureItems: () => [...rows.values()].filter(row => row.deletedAt),
    itemSyncOrigin: id=>origins.get(id)??'',
    hasLocalItemHistory: id=>origins.has(id),
    hasArticleChat: ()=>false,
    hasArtifactScope: id=>scoped.has(id),
    artifactCollisions: ()=>collisions,
    artifactAddressConflict: (id,hash)=>{
      const owner=owners.get('artifactOwner:'+hash)
      return !!owner && db.itemBySyncOrigin(owner)!==id
    },
    archiveHint: key=>owners.get(key)??'',
    legacyReceiptValues: prefix=>new Map([...owners].filter(([key])=>key.startsWith(prefix))
      .map(([key,value])=>[key.slice(prefix.length),value])),
    rememberArtifactCollision:(a,b)=>{collisions.add(a);collisions.add(b)},
    reserveArtifactScope: id=>scoped.add(id),
    priorSparseAddresses: ()=>[],
    rememberSparseStart: ()=>{},
    citationPeers: ()=>[...rows.values()],
    itemSyncAliases: ()=>{
      const aliases=new Map()
      for(const [key,id] of oldOrigins)aliases.set(id,[...(aliases.get(id)??[]),key])
      return aliases
    },
    itemBySyncOrigin: origin=>[...origins].find(([id,value])=>value===origin)?.[0]??oldOrigins.get(origin)??0,
    queryRetiredFeeds:()=>[],queryNoteRevisions:()=>[],
    queryRemoteDeletes:()=>[...deletes.values()],
    rememberRemoteDeletesUnlocked:changes=>{
      for(const [key,value] of changes??[]) {
        if(JSON.parse(value).deletedAt<0) deletes.delete(key)
        else deletes.set(key,value)
      }
    },
    queryAllFeeds: () => [], queryAllWebsites: () => []
  })
  const storage = {
    resumeImportFiles() {}, privateImportStamp:()=>'', protectFailedImport:()=>true,
    beginImportFile:()=>'', finishImportFile() {},
    syncLibraryStructure: () => state.sync, isExternalStorage: () => false,
    sha256File: path => sha(files.get(path)),
    unlinkVerifiedRepair(path,size,digest) {
      if(files.get(path).length!==size || size && sha(files.get(path))!==digest)throw Error('file changed')
      files.delete(path)
    },
    verifyPdfRevision: ()=>true,
    hasPdfEnvelope: path => /%PDF-[\s\S]*%%EOF\s*$/.test(String(files.get(path))),
    mayContainEditedPdf: path => storage.hasPdfEnvelope(path),
    resolveAttachmentPath: a => a.path,
    saveFileToHexStorage: (id, path, fileName, itemId) => ({ id, path, fileName, itemId }),
    deleteAttachmentFiles: () => true
  }
  const env = {
    DBHelper: db, PdfAnnotationSnapshot, RssFeed: class {}, Attachment: class {}, StorageService: storage, ReadStatus: { Unread: 0 },
    zlib: { CompressLevel: {}, compressFile: () => { state.compressing = true; throw Error('cannot compress') } },
    Date: class extends Date { static now() { return state.now } },
    hilog: { info() {}, warn() {}, error() {} }, canIUse: () => false,
    PreferencesUtil: { getCloudConflictStrategy: () => state.strategy, getAppLanguage: () => 'zh-Hans' },
    util: { TextEncoder: class { encodeInto(text) { return Buffer.from(text) } } },
    fs: {
      OpenMode: {}, stat: path => {
        if(files.get(path)===undefined) throw Object.assign(Error('missing'),{code:13900002})
        return {size:files.get(path).length}
      }, access: path => files.has(path),
      readText:path=>files.get(path), open: () => ({ fd: 1 }), close() {},
      copyFile: (src,dst) => files.set(dst,files.get(src)), unlink: path=>files.delete(path),
      moveFile: (src,dst,mode) => {
        assert.equal(mode,1)
        if(files.get(src)===undefined||files.get(dst)!==undefined) throw Error('cannot move file')
        files.set(dst,files.get(src))
        files.delete(src)
      },
      write: (fd, bytes) => { state.output += Buffer.from(bytes).toString(); return bytes.byteLength }
    }
  }
  const { transfer, Item } = Function(...Object.keys(env), service +
    '\nreturn { transfer: LibraryTransferService, Item: LiteratureItem }')(...Object.values(env))
  const make = values => Object.assign(new Item(), {
    title: '同名文献', year: 2020, author: 'A, B', dateModified: 10, dateAdded: 1
  }, values)
  const add = values => db.insertLocalArticle(make(values))
  const restore = async (records, count = 0, end = true, decideType = undefined) => {
    const lines = [{ recordType: 'header', kind: 'citeora-library', schemaVersion: 2 }, ...records]
    if (end) lines.push({ recordType: 'end', itemCount: records.filter(r => r.recordType === 'item').length,
      attachmentCount: count })
    transfer.readJsonlRecords = async (_, handle) => {
      for (const [i, line] of lines.entries()) await handle(JSON.stringify(line), i + 1)
    }
    return transfer.importJsonlArchive('library.jsonl', 'root', {}, false, !!decideType, decideType)
  }
  const backup = (withFiles=false) => {
    state.output = ''
    transfer.uniqueArchivePath = () => 'archive'
    transfer.ensureDirectory = () => {}
    transfer.writeText = () => {}
    transfer.removeCreatedTree = () => {}
    return transfer.exportLibrary('root', {}, 0, withFiles)
  }
  const replay = async (cloudMerge=true) => {
    const lines = state.output.trim().split('\n')
    transfer.readJsonlRecords = async (_, handle) => {
      for (const [i, line] of lines.entries()) await handle(line, i + 1)
    }
    return transfer.importJsonlArchive('library.jsonl', 'root', {}, cloudMerge)
  }
  return { db, rows, notes, files, attachments, make, add, state, restore, backup, replay, storage, transfer }
}

const sha = bytes => createHash('sha256').update(bytes).digest('hex')
const item = (row, fields) => ({ recordType: 'item', item: { item: row, ...fields } })
const deletion = data => ({ recordType: 'tombstone', tombstones: [
  { title: '同名文献', key: 'meta:同名文献|2020|a', deletedAt: 30, ...data }
] })

function libraryFixture(name,t) {
  const code=readFileSync(resolve(__dirname,'library.cjs'),'utf8').replace("const { test } = require('node:test')","const test=()=>{}")
    .replace("load(source('model/DBHelper'),", "load(source('model/Attachment')+'\\n'+source('model/DBHelper'),")
  return Function('require','__dirname',code+'\nreturn '+name)(require,__dirname)(t)
}

function makePdf(label,pad,indirect=false){
    let raw='%PDF-1.4\n%'+('X'.repeat(pad))+'\n',offsets=[]
    const body='BT /F1 14 Tf 50 50 Td ('+label+') Tj ET'
    for(const s of ['<< /Type /Catalog /Pages 2 0 R >>','<< /Type /Pages /Kids [3 0 R] /Count 1 >>','<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>','<< /Length '+body.length+' >>\nstream\n'+body+'\nendstream','<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>']){
      offsets.push(raw.length);raw+=offsets.length+' 0 obj\n'+s+'\nendobj\n'
    }
    if(indirect){
      const before=raw.length
      raw=raw.replace('/Length '+body.length+' >>','/Length 6 0 R >>')
      offsets[4]+=raw.length-before
      offsets.push(raw.length)
      raw+='6 0 obj\n'+body.length+'\nendobj\n'
    }
    const pos=raw.length,size=offsets.length+1
    return raw+'xref\n0 '+size+'\n0000000000 65535 f \n'+offsets.map(n=>(''+n).padStart(10,'0')+' 00000 n \n').join('')+'trailer\n<< /Size '+size+' /Root 1 0 R >>\nstartxref\n'+pos+'\n%%EOF\n'
}

for(const padding of [0,4100,'comment','inline','tight','nul'])test('valid compacted PDF survives both pinned and unpinned ZIP repair, padding '+padding,async t=>{
  const {st,docs}=libraryFixture('storageMigration',t)
  const pdfjs=require(resolve(__dirname,'../../entry/src/main/resources/rawfile/pdfjs/pdf.min.js'))
  pdfjs.GlobalWorkerOptions.workerSrc=resolve(__dirname,'../../entry/src/main/resources/rawfile/pdfjs/pdf.worker.min.js')
  const orig=makePdf("backup",typeof padding==='string'?6000:100+padding)
  const edited=typeof padding==='string'?makePdf('edited',0).trimEnd()+
    ({comment:'\n',inline:' ',tight:'',nul:'\n\x00'})[padding]+'% saved by local editor\r\n':makePdf('edited',0)+' '.repeat(padding)
  for(const bytes of [orig,edited]){
   const doc=await pdfjs.getDocument({data:new Uint8Array(Buffer.from(bytes)),useSystemFonts:true}).promise
   assert.equal(doc.numPages,1)
   assert.equal((await (await doc.getPage(1)).getTextContent()).items[0].str,bytes===orig?'backup':'edited')
   await doc.destroy()
  }
  for(const pin of [true,false]){
   const f=fixture()
   for(const key of ['hasPdfEnvelope','mayContainEditedPdf']){
     f.storage[key]=p=>{docs.set(p,f.files.get(p));return st[key](p)}
   }
   f.add({doi:'10/repair'})
   const local={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:orig.length,path:'local/main.pdf',promotionDigest:pin?sha(orig):''}
   f.attachments.push(local)
   f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
   f.files.set(local.path,edited)
   f.files.set('root/main.pdf',orig)
   f.storage.generateHexId=()=>'aaaaabbb'; f.storage.saveFileToHexStorage=(id,src,name,itemId)=>{f.files.set('local/'+name,f.files.get(src));return {id,itemId,fileName:name,path:'local/'+name,fileSize:orig.length}}
   const entry=item(f.make({doi:'10/repair'}),{attachments:[{attachment:local,relativePath:'main.pdf',sha256:sha(orig)}]})
   const result=await f.restore([entry],1)
   assert.ok(result.success,result.message)
   assert.equal(f.files.get(local.path),edited)
   assert.ok([...f.files.values()].includes(orig))
   await assert.rejects(f.transfer.restoreVerifiedPdf(f.rows.get(1),local,'root/main.pdf',sha(orig),local.path,{}),/changed during repair/)
  }
})

for(const delayed of [false,true,'reassigned','late reassignment','mode change','held edit','placeholder edit','early switch','committed edit','unavailable','before install','false access','occupied path','published false access','move acknowledged late','rollback acknowledged late'])test('repair rollback protects concurrent publication, '+delayed,async t=>{
  const {st,row,dir,inc,marker,ctx,docs,index}=libraryFixture('storageMigration',t)
  const f=fixture(),payload='a'.repeat(320),hash=sha(payload),alternate=dir+'/main.pdf'
  const mirror=()=>{docs.clear();for(const [k,v] of f.files)docs.set(k,v)}
  f.add({doi:'10/repair'})
  if(delayed==='held edit') row.fileSize=3
  row.promotionDigest=hash
  f.attachments.push(row)
  f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
  f.files.set('root/main.pdf',payload)
  f.files.set(inc,'bad')
  mirror()
  f.storage.isExternalStorage=()=>true
  f.storage.ensureHexDirForImport=id=>st.ensureHexDirForImport(id,ctx)
  f.storage.resolveAttachmentPath=a=>{mirror();return st.resolveAttachmentPath(a,ctx)}
  f.storage.ownsAttachmentDirectory=(dir,r)=>{mirror();return st.ownsAttachmentDirectory(dir,r)}
  f.storage.unlinkVerifiedRepair=(p,size,digest)=>{
    mirror()
    st.unlinkVerifiedRepair(p,size,digest)
    if(!docs.has(p))f.files.delete(p)
  }
  await index()
  const digest=f.storage.sha256File
  if(delayed==='move acknowledged late'){
    const remove=f.files.delete.bind(f.files)
    f.files.delete=p=>{const ok=remove(p);if(p===inc)throw Error('offline');return ok}
    await assert.rejects(f.transfer.restoreVerifiedPdf(f.rows.get(1),row,'root/main.pdf',hash,inc,ctx,[]),/\.empty/)
    assert.ok([...f.files].some(([p,v])=>p.endsWith('.empty')&&v==='bad'))
    assert.ok([...f.files].some(([p,v])=>p.includes('.citeora-repair-')&&v===payload))
    return
  }
  if(delayed==='published false access'||delayed==='rollback acknowledged late'){
    const repairs=[]
    await f.transfer.restoreVerifiedPdf(f.rows.get(1),row,'root/main.pdf',hash,inc,ctx,repairs)
    f.files.set(dir+'/metadata.json',marker)
    f.files.set(alternate,payload)
    if(delayed==='rollback acknowledged late'){
      const remove=f.files.delete.bind(f.files)
      f.files.delete=p=>{const ok=remove(p);if(p===inc)throw Error('offline');return ok}
      await assert.rejects(f.transfer.finishRepairs(repairs,false,ctx,new Map([[inc,alternate]])),e=>{
        const held=[...f.files.keys()].find(p=>p.startsWith(inc+'.rollback-'))
        return !!held&&e.message.includes(held)&&e.message.includes(repairs[0].backup)
      })
      assert.equal(f.files.get(alternate),payload)
      return
    }
    const has=f.files.has.bind(f.files)
    f.files.has=p=>p!==inc&&has(p)
    assert.equal(await f.transfer.finishRepairs(repairs,false,ctx,new Map([[inc,alternate]])),'')
    assert.equal(has(inc),false)
    assert.equal(f.files.get(alternate),'bad')
    return
  }
  const reassigned=['reassigned','late reassignment','mode change'].includes(delayed)
  const resize=f.db.correctRepairedSize
  const edit='U'.repeat(320)
  let edited=false
  f.db.correctRepairedSize=async(...args)=>{
    const held=[...f.files.keys()].find(p=>p.startsWith(inc+'.rollback-'))
    if(delayed==='held edit' && held && !edited){f.files.set(held,edit);edited=true}
    return resize.call(f.db,...args)
  }
  const otherOwner=JSON.stringify({item:{id:99},attachments:[{...row,itemId:99}]})
  const metadata=inc.replace('main.pdf','metadata.json')
  f.storage.sha256File=p=>{
    const value=digest(p)
    if(delayed==='before install' && p.includes('.citeora-repair-')){
      f.storage.isExternalStorage=()=>false
    }else if(delayed==='early switch' && p.endsWith('.empty')){
      f.files.set(metadata,otherOwner)
      f.storage.isExternalStorage=()=>false
    }else if(['committed edit','unavailable','false access'].includes(delayed) && p.endsWith('.empty')){
      f.files.set(p,edit)
    }else if(delayed==='occupied path'&&p.endsWith('.empty')){
      f.files.set(inc,edit)
    }else if(delayed==='placeholder edit'||delayed==='held edit'){
      const backup=[...f.files.keys()].find(k=>k.endsWith('.empty'))
      if(delayed==='placeholder edit'&&backup&&p===inc&&f.files.get(inc)===payload){
        f.files.set(backup,edit)
        edited=true
      }
    }else if(reassigned){
      if(delayed!=='late reassignment'?p===inc&&f.files.get(inc)===payload:p.startsWith(inc+'.rollback-')){
        f.files.set(metadata,otherOwner)
        if(delayed==='mode change') f.storage.isExternalStorage=()=>false
      }
    }else if(delayed?(p==='root/main.pdf'&&f.files.get(inc)===payload):p.endsWith('.empty')){
      f.files.set(dir+'/metadata.json',marker)
      f.files.set(alternate,payload)
    }
    return value
  }
  if(['early switch','committed edit','unavailable','before install','occupied path','false access'].includes(delayed)){
    const repairs=[]
    const run=()=>f.transfer.restoreVerifiedPdf(f.rows.get(1),row,'root/main.pdf',hash,inc,ctx,repairs)
    if(delayed==='occupied path'){
      await assert.rejects(run,/\.empty/)
      assert.equal(f.files.get(inc),edit)
      assert.ok([...f.files].some(([p,v])=>p.endsWith('.empty')&&v==='bad'))
    }else if(delayed==='before install'){
      for(let i=0;i<2;i++){
        f.storage.isExternalStorage=()=>true
        await assert.rejects(run)
        assert.equal(f.files.get(inc),'bad')
        assert.ok(![...f.files.keys()].some(path=>path.includes('.citeora-repair-')))
      }
    }else if(delayed==='early switch'){
      await assert.rejects(run,/\.empty/)
      assert.equal(f.files.has(inc),false)
      assert.equal(f.files.get(metadata),otherOwner)
      assert.ok([...f.files].some(([p,v])=>p.endsWith('.empty')&&v==='bad'))
    }else{
      await run()
      if(delayed==='unavailable'||delayed==='false access'){
        const has=f.files.has.bind(f.files)
        f.files.has=p=>{if(p!==repairs[0].backup)return has(p);if(delayed==='false access')return false;throw Error('offline')}
      }
      const notice=await f.transfer.finishRepairs(repairs,true,ctx)
      assert.ok(notice.includes(repairs[0].backup))
      assert.equal(f.files.get(repairs[0].backup),edit)
      assert.equal(f.files.get(inc),payload)
    }
    return
  }
  if(delayed){
    f.storage.isExternalStorageAvailable=()=>true
    const record=item(f.make({doi:'10/repair'}),{attachments:[
      {attachment:{...row,fileSize:320},relativePath:'main.pdf',sha256:hash},
      {attachment:{...row,isPrimary:false,id:'66668888',fileName:'second.pdf'},relativePath:'absent.pdf',sha256:hash}]})
    assert.equal((await f.restore([record],2)).success,false)
  }else{
    await assert.rejects(f.transfer.restoreVerifiedPdf(f.rows.get(1),row,'root/main.pdf',hash,inc,ctx),/changed during repair/)
  }
  if(delayed==='held edit'||delayed==='placeholder edit'){
    assert.ok(edited)
    assert.ok([...f.files.values()].includes(edit))
    if(delayed==='placeholder edit')assert.equal(f.files.get(inc),payload)
  }else if(delayed==='late reassignment'){
    assert.equal(f.files.get(metadata),otherOwner)
    assert.equal(f.files.has(inc),false)
    assert.ok([...f.files].some(([path,data])=>path.startsWith(inc+'.rollback-')&&data===payload))
  }else if(reassigned){
    assert.equal(f.files.get(metadata),otherOwner)
    assert.equal(f.files.get(inc),payload)
  }else{
    assert.equal(f.files.get(alternate),payload)
    assert.equal(f.files.get(inc),'bad')
  }
})

for(const role of ['primary','supplement'])test('unresolved '+role+' with stale size cannot rule out duplicate bytes',async()=>{
  const f=fixture(),bytes='s'.repeat(205)
  f.add({doi:'10/locked'})
  const local={id:'11112222',itemId:1,isPrimary:role==='primary',fileName:'old.pdf',fileSize:303,path:'local/old.pdf',promotionDigest:''}
  f.attachments.push(local)
  f.files.set(local.path,bytes)
  f.files.set('root/sup.pdf',bytes)
  f.storage.generateHexId=()=> '22223333'
  f.storage.resolveAttachmentPath=a=>{if(a.id===local.id)throw Error('locked');return a.path}
  const record=item(f.make({doi:'10/locked'}),{attachments:[
    {attachment:{...local,id:'bbbb3333',fileName:'new.pdf',isPrimary:false,fileSize:205},relativePath:'sup.pdf',sha256:sha(bytes)}]})
  const result=await f.restore([record],1)
  assert.equal(result.success,false)
  assert.deepEqual(f.attachments,[local])
})

for(const pin of [true,false])test('long PDF histories accept new revisions and reject rollback hidden in comments, pinned '+pin,async t=>{
  const {docs,restart,initial,original,b,append}=libraryFixture('revisionHistory',t)
  const f=fixture()
  f.db.store.executeSql=b.store.executeSql.bind(b.store)
  f.db.store.querySql=b.store.querySql.bind(b.store)
  f.add({doi:'10/history'})
  const row={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:original.length,
    promotionDigest:pin?sha(original):'',path:'local/main.pdf',clone(){return {...this}}}
  f.attachments.push(row)
  f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
  async function save(bytes){
    const st=restart()
    f.files.set(row.path,bytes)
    f.storage.sha256File=(p,fresh)=>{docs.set(p,f.files.get(p));return st.sha256File(p,fresh)}
    f.storage.verifyPdfRevision=st.verifyPdfRevision
    return f.backup(true)
  }
  assert.equal((await save(original)).attachments,1)
  assert.equal((await save((initial+'% %%EOF\n').padEnd(original.length))).failed,1)
  let large=original
  for(let i=0;i<127;i++)large=append(large)
  assert.equal((await save(large)).attachments,1)
  assert.equal((await save(original.padEnd(large.length))).failed,1)
  assert.equal((await save(initial.padEnd(large.length))).failed,1)
  assert.equal(row.promotionDigest,pin?sha(large):'')
})

for(const scenario of ['no prior','prior','pin','trim','missing end'])test('revision history follows successful backup only, '+scenario,async t=>{
  const {docs,restart,initial,original,b}=libraryFixture('revisionHistory',t)
  const f=fixture()
  f.db.store.executeSql=b.store.executeSql.bind(b.store)
  f.db.store.querySql=b.store.querySql.bind(b.store)
  f.add({doi:'10/history'})
  const base=['no prior','missing end'].includes(scenario)?initial:scenario==='trim'?initial+'% copy of %%EOF\n':original
  const row={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:base.length,
    promotionDigest:'',path:'local/main.pdf',clone(){return {...this}}}
  f.attachments.push(row)
  f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
  function open(bytes){
    const st=restart()
    f.files.set(row.path,bytes)
    f.storage.sha256File=(p,fresh)=>{docs.set(p,f.files.get(p));return st.sha256File(p,fresh)}
    f.storage.verifyPdfRevision=st.verifyPdfRevision
  }
  open(base)
  assert.equal((await f.backup(true)).attachments,1)
  if(scenario==='missing end'){
    open(initial.replace('%%EOF','xxxxx'))
    assert.equal((await f.backup(true)).failed,1)
    return
  }
  if(scenario==='pin'){
    const edit=initial.padEnd(original.length)
    open(edit)
    f.files.set('root/main.pdf',edit)
    const rec=item(f.make({doi:'10/history'}),{attachments:[{attachment:{...row,promotionDigest:sha(edit)},
      relativePath:'main.pdf',sha256:sha(edit)}]})
    assert.equal((await f.restore([rec],1)).success,false)
    assert.equal(row.promotionDigest,'')
    assert.equal((await f.backup(true)).failed,1)
    return
  }
  if(scenario!=='trim'){
    open(scenario==='prior'?original.replace('X','Q'):original)
    await f.transfer.buildSingleItemArchiveJson(1,{},'',new Map(),new Map())
  }
  open(initial)
  assert.equal((await f.backup(true)).attachments,scenario==='prior'?0:1)
})

for(const order of ['weak first','DOI first','failed split','single link'])
test('linked archive batches retain note ownership and one DOI, '+order,async t=>{
  const f=fixture(),{db,DBHelper:b}=libraryFixture('fixture',t)
  const doi='10.1000/a'
  f.add({link:'A',doi,dateModified:100})
  f.db.findLiteratureItemIdByIdentity=(...args)=>{
    db.exec("DELETE FROM local_articles")
    for(const row of f.rows.values())db.prepare("INSERT INTO local_articles(id,title,link,year,author,deletedAt,dateModified,doi,publication,pages) VALUES(?,?,?,?,?,?,?,?,?,?)")
      .run(row.id,row.title,row.link,row.year,row.author,row.deletedAt||0,row.dateModified,row.doi??'',row.publication??'',row.pages??'')
    return b.findLiteratureItemIdByIdentity(...args)
  }
  const execute=f.db.store.executeSql
  f.db.store.executeSql=(sql,args)=>sql.includes('citeora_app_metadata')?db.prepare(sql).run(...args):execute(sql,args)
  async function restore(group,success=true){
    const records=[...group].map(link=>item(f.make({link,doi:link==='B'?doi:'',dateModified:20}),
      {notes:[{type:'note',content:link,dateAdded:8,dateModified:8}]}))
    const result=await f.restore(records)
    assert.equal(result.success,success,result.message)
  }
  if(order==='single link'){
    await restore('A')
    await restore('A')
    assert.equal(f.rows.size,1)
    assert.equal(f.rows.get(1).doi,doi)
    assert.equal(f.notes.size,1)
    return
  }
  if(order==='DOI first')await restore('B')
  await restore('AC')
  if(order==='failed split'){
    const insert=f.db.insertLocalArticle
    f.db.insertLocalArticle=()=>{throw Error('interrupted')}
    await restore('B',false)
    f.db.insertLocalArticle=insert
    assert.equal(f.rows.get(1).doi,doi)
    assert.equal(f.notes.size,2)
  }
  if(order!=='DOI first')await restore('B')
  for(const group of ['BCA','AC','B']){
    await restore(group)
    assert.equal(f.rows.size,3)
    assert.equal([...f.rows.values()].filter(r=>r.doi===doi).length,1)
    for(const row of f.rows.values()){
      const notes=[...f.notes.values()].filter(n=>n.articleId===row.id)
      assert.deepEqual(notes.map(n=>n.content),[row.doi?'B':row.link])
    }
  }
})

function historyBackup(t,pin=false) {
  const {docs,restart,initial,original,b}=libraryFixture('revisionHistory',t)
  const {docs:probeDocs,st:probe}=libraryFixture('storageMigration',t)
  const f=fixture()
  f.db.store.executeSql=b.store.executeSql.bind(b.store)
  f.db.store.querySql=b.store.querySql.bind(b.store)
  f.add({doi:'10/history'})
  const row={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:original.length,
    promotionDigest:pin?sha(original):'',path:'local/main.pdf',clone(){return {...this}}}
  f.attachments.push(row)
  f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
  f.storage.hasPdfEnvelope=p=>{probeDocs.set(p,f.files.get(p));return probe.hasPdfEnvelope(p)}
  function open(bytes){
    const st=restart()
    f.files.set(row.path,bytes)
    f.storage.sha256File=(p,fresh)=>{docs.set(p,f.files.get(p));return st.sha256File(p,fresh)}
    f.storage.verifyPdfRevision=st.verifyPdfRevision
  }
  return {f,row,initial,original,open}
}

function rebuildClassicIndex(s){
 const raw=s.slice(0,s.indexOf('xref\n')),arr=[...raw.matchAll(/(\d+) 0 obj\b/g)]
 return raw+'xref\n0 '+(arr.length+1)+'\n0000000000 65535 f \n'+arr.map(m=>String(m.index).padStart(10,'0')+' 00000 n \n').join('')+'trailer\n<< /Size '+(arr.length+1)+' /Root 1 0 R >>\nstartxref\n'+raw.length+'\n%%EOF\n'
}

function hybrid(classic=false,bad=0,compressed=false,invalid=false,indirect=false,extra='',options=''){
  let a='%PDF-1.6\n'
  const value='1 0 << /Type /Catalog /Pages '+(invalid?9:2)+' 0 R '+extra+'>>'
  const stored=compressed==='stored'||Buffer.isBuffer(compressed)
  const container=Buffer.isBuffer(compressed)?compressed.toString('latin1'):
    stored?require('node:zlib').deflateSync(Buffer.from(value),{level:0}).toString('latin1'):
    compressed?require('node:zlib').deflateSync(Buffer.from(value)).toString('hex')+'>':value
  const filter=(stored?'/Filter /FlateDecode ':compressed?'/Filter [/ASCIIHexDecode /FlateDecode] ':'')+options
  const offsets=[0,0]
  const length=indirect?'5 0 R':container.length
  for(const s of ['<< /Type /Pages /Kids [3 0 R] /Count 1 >>','<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] >>','<< /Type /ObjStm /N 1 /First 4 '+filter+'/Length '+length+' >>\nstream\n'+container+'\nendstream',...(indirect?[String(container.length)]:[])]){
    const num=offsets.length;offsets.push(a.length);a+=num+' 0 obj\n'+s+'\nendobj\n'
  }
  const pos=a.length;offsets.push(pos)
  const rows=offsets.map((n,i)=>i===1?'020004000'+bad:i?'01'+n.toString(16).padStart(4,'0')+'0000':'000000ffff')
  const payload=(classic?rows[1]:rows.join(''))+'>'
  a+=(offsets.length-1)+' 0 obj\n<< /Type /XRef /Size '+offsets.length+' '+(classic?'/Index [1 1]':'/Root 1 0 R')+' /Filter /ASCIIHexDecode /W [1 2 2] /Length '+payload.length+' >>\nstream\n'+payload+'\nendstream\nendobj\n'
  const xref=a.length
  if(classic)a+='xref\n0 1\n0000000000 65535 f \n2 4\n'+offsets.slice(2).map(n=>(''+n).padStart(10,'0')+' 00000 n \n').join('')+'trailer\n<< /Size 6 /Root 1 0 R /XRefStm '+pos+' >>\n'
  return a+'startxref\n'+(classic?xref:pos)+'\n%%EOF\n'
}

test('indirect stream lengths retain binary CR bytes and ignore terminators inside object strings',async t=>{
  const buf=require('node:zlib').deflateSync(Buffer.from('BT /F1 14 Tf 50 50 Td (data 58) Tj ET  '))
  assert.equal(buf.at(-1),13)
  const {docs,restart}=libraryFixture('revisionHistory',t,37)
  for(const end of ['\n','\r\n']){
    const source=rebuildClassicIndex(makePdf('first',0)
      .replace('/Length 35','/Filter /FlateDecode /Length 6 0 R')
      .replace(/stream\n.*\nendstream/,()=>'stream\n'+buf.toString('latin1')+end+'endstream')
      .replace('xref\n','6 0 obj\n'+buf.length+'\nendobj\nxref\n'))
    const bytes=Buffer.from(source,'latin1'),st=restart()
    docs.set('/work',bytes)
    const digest=await st.sha256File('/work',true)
    assert.ok(await st.verifyPdfRevision({id:'aa',isPrimary:true,itemId:1,fileSize:bytes.length,promotionDigest:''},
      '/work',bytes.length,digest))
  }
  const {f,open,original}=historyBackup(t,true)
  for(const source of [original,hybrid(false,0,false,false,true,'/Lang (foo endstream endobj text) ')]){
    open(source)
    assert.equal((await f.backup(true)).attachments,1)
  }
})

test('stored DEFLATE blocks protect literal stream delimiters even across short binary reads',async t=>{
  const {docs,restart}=libraryFixture('revisionHistory',t,5)
  const text='BT /F1 14 Tf 50 50 Td (foo endstream endobj text) Tj ET'
  const buf=require('node:zlib').deflateSync(Buffer.from(text),{level:0})
  const page=rebuildClassicIndex(makePdf('first',0)
    .replace('/Length 35','/Filter /FlateDecode /Length 6 0 R')
    .replace(/stream\n.*\nendstream/,()=>'stream\n'+buf.toString('latin1')+'\nendstream')
    .replace('xref\n','6 0 obj\n'+buf.length+'\nendobj\nxref\n'))
  for(const src of [page,hybrid(false,0,'stored',false,true,'/Lang (foo endstream endobj text) ')]){
    const bytes=Buffer.from(src,'latin1'),st=restart()
    docs.set('/work',bytes)
    const digest=await st.sha256File('/work',true)
    assert.ok(await st.verifyPdfRevision({id:'aa',isPrimary:true,itemId:1,fileSize:bytes.length,promotionDigest:''},
      '/work',bytes.length,digest))
  }
})

test('mixed DEFLATE blocks protect literal delimiters in both indirect page and object streams',async t=>{
  const z=require('node:zlib'),{docs,restart,probeBuffers}=libraryFixture('revisionHistory',t,5)
  async function mixed(prefix,suffix){
    const stream=z.createDeflate({level:6}),chunks=[]
    stream.on('data',part=>chunks.push(part))
    await new Promise((resolve,reject)=>{
      stream.on('error',reject);stream.on('end',resolve)
      stream.write(prefix)
      stream.params(0,z.constants.Z_DEFAULT_STRATEGY,()=>stream.end(suffix))
    })
    const buf=Buffer.concat(chunks)
    assert.ok(buf.includes('endstream endobj'))
    assert.equal(z.inflateSync(buf).toString(),prefix+suffix)
    return buf
  }
  const buf=await mixed('q Q '.repeat(60),'BT (foo endstream endobj text) Tj ET')
  const page=rebuildClassicIndex(makePdf('first',0)
    .replace('/Length 35','/Filter /FlateDecode /Length 6 0 R')
    .replace(/stream\n.*\nendstream/,()=>'stream\n'+buf.toString('latin1')+'\nendstream')
    .replace('xref\n','6 0 obj\n'+buf.length+'\nendobj\nxref\n'))
  const obj=await mixed('1 0 << /Type /Catalog /Pages 2 0 R /Lang ('+'a'.repeat(256),
    'foo endstream endobj text endstream endobj text endstream endobj text) >>')
  for(const src of [page,hybrid(false,0,obj,false,true)]){
    probeBuffers.clear()
    const bytes=Buffer.from(src,'latin1'),st=restart()
    docs.set('/work',bytes)
    const digest=await st.sha256File('/work',true)
    assert.ok(await st.verifyPdfRevision({id:'aa',isPrimary:true,itemId:1,fileSize:bytes.length,promotionDigest:''},
      '/work',bytes.length,digest))
    assert.deepEqual([...probeBuffers].map(x=>x.byteLength),[65536])
  }
})

test('filter chains preserve order and apply the predictor to the correct decoded bytes',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0),body=base.match(/\nstream\n(.*?)\nendstream/)[1]
  const hex=v=>Buffer.from(v).toString('hex')+'>',flate=v=>require('node:zlib').deflateSync(Buffer.from(v))
  const pack=(data,ref,extra='')=>rebuildClassicIndex(base.replace(body,data)
    .replace('/Length 35','/Filter 6 0 R '+extra+' /Length '+data.length)
    .replace('xref\n','6 0 obj\n'+ref+'\nendobj\nxref\n'))
  const chain='[/ASCIIHexDecode /FlateDecode]'
  const parms=p=>'/DecodeParms [null << /Predictor '+p+' /Columns '+body.length+' >>]'
  const packed=bits=>{
    const raw=Buffer.from(hex(body)+' ')
    const mask=(1<<bits)-1
    const samples=raw.length*8/bits
    const binary=[...raw].map(x=>x.toString(2).padStart(8,'0')).join('')
    let encoded='',previous=0
    for(let i=0;i<binary.length;i+=bits){
      const sample=parseInt(binary.slice(i,i+bits),2)
      encoded+=((sample-previous)&mask).toString(2).padStart(bits,'0')
      previous=sample
    }
    const bytes=Buffer.from(encoded.match(/.{8}/g).map(s=>parseInt(s,2)))
    return pack(hex(flate(bytes)),'[/ASCIIHexDecode /FlateDecode /ASCIIHexDecode]',
      '/DecodeParms [null << /Predictor 2 /Columns '+samples+' /BitsPerComponent '+bits+' >> null]')
  }
  for(const valid of [pack(body,'null'),pack(hex(hex(body)),'[/ASCIIHexDecode /ASCIIHexDecode]'),
    ...[1,2,4,16].map(packed),
    pack(hex(flate(hex(body))),'[/ASCIIHexDecode /FlateDecode /ASCIIHexDecode]'),
    pack(hex(flate('\0'+body)),chain,parms(12)),pack(hex(flate(body)),chain,parms(2))]){
    open(valid)
    assert.equal((await f.backup(true)).attachments,1)
  }
  const pin=row.promotionDigest
  for(const invalid of [pack(hex(flate(body)),chain,parms(42)),pack(hex(flate(body)),chain,parms(12)),
    pack(hex(flate('\x05'+body)),chain,parms(12)),pack(hex(flate(body)),chain,'/DecodeParms [null 7 0 R]')]){
    open(invalid)
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,pin)
  }
})

test('equivalent DecodeParms revisions, null defaults and typed parameter dictionaries retain readable PDFs',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0),body=base.match(/\nstream\n(.*?)\nendstream/)[1]
  const data=require('node:zlib').deflateSync(Buffer.from(body)).toString('hex')+'>'
  const src=rebuildClassicIndex(base.replace(body,data)
    .replace('/Length 35','/Filter [/ASCIIHexDecode /FlateDecode] /Length '+data.length+' /DecodeParms [null 6 0 R]')
    .replace('xref\n','6 0 obj\n<< /Predictor 1 >>\nendobj\nxref\n'))
  const edited=p=>{
    const raw=src+'6 0 obj\n<< '+p+' >>\nendobj\n'
    return raw+'xref\n6 1\n'+String(src.length).padStart(10,'0')+
      ' 00000 n \ntrailer\n<< /Size 7 /Root 1 0 R /Prev '+src.indexOf('xref\n')+' >>\nstartxref\n'+raw.length+'\n%%EOF\n'
  }
  for(const pdf of [src,edited('/Predictor 1 /Columns 5'),edited('/Predictor null'),edited('/Type /Other /Predictor 1')]){
    open(pdf)
    assert.equal((await f.backup(true)).attachments,1)
  }
  const pin=row.promotionDigest
  open(edited('/Type /Other /Predictor 42'))
  assert.equal((await f.backup(true)).failed,1)
  assert.equal(row.promotionDigest,pin)
})

test('parameter arrays bind effective per-filter values across incremental revisions',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  const base=makePdf('first',0),body=base.match(/\nstream\n(.*?)\nendstream/)[1]
  const data=require('node:zlib').deflateSync(Buffer.from(body)).toString('hex')+'>'
  const document=(params,array)=>rebuildClassicIndex(base.replace(body,data)
    .replace('/Length 35','/Filter [/ASCIIHexDecode /FlateDecode] /Length '+data.length+
      ' /DecodeParms '+(array?'6 0 R':'[null 6 0 R]'))
    .replace('xref\n','6 0 obj\n'+params+'\nendobj\nxref\n'))
  const update=(src,params)=>{
    const raw=src+'6 0 obj\n'+params+'\nendobj\n'
    return raw+'xref\n6 1\n'+String(src.length).padStart(10,'0')+
      ' 00000 n \ntrailer\n<< /Size 7 /Root 1 0 R /Prev '+src.indexOf('xref\n')+' >>\nstartxref\n'+raw.length+'\n%%EOF\n'
  }
  const single=document('<< /Predictor 1 >>',false),array=document('[null << /Predictor 1 >>]',true)
  for(const pdf of [original,document('<< /Type /Other /Columns 5 >>',false),single,
    update(single,'null'),update(single,'<< /EarlyChange 1 >>'),array,
    update(array,'[null << /Columns 5 /Predictor 1 >>]'),
    update(array,'[null << /Extra << /Predictor 42 >> /Predictor 1 >>]'),
    update(array,'[<< /Extra [ << /X (>>]) >> << /Predictor 42 >> ] >> << /Predictor 1 >>]')]){
    open(pdf)
    assert.equal((await f.backup(true)).attachments,1)
  }
  const pin=row.promotionDigest,size=row.fileSize
  for(const bad of ['[null << /Predictor 42 >>]','[null 9 0 R]','[null << /Predictor 2 >>]',
    '[null << /Extra << /X 1 >> /Predictor 12 /Columns 25 >>]',
    '[<< /Extra [ << /X 1 >> << /Predictor 1 >> ] >> << /Predictor 2 >>]',
    '[null /Unknown]']){
    open(update(array,bad))
    assert.equal((await f.backup(true)).failed,1,bad)
    assert.equal(row.promotionDigest,pin)
    assert.equal(row.fileSize,size)
  }
})

test('inline parameter arrays keep nested dictionaries confined to a single filter',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0),body=base.match(/\nstream\n(.*?)\nendstream/)[1]
  const data=require('node:zlib').deflateSync(Buffer.from(body)).toString('hex')+'>'
  const document=pred=>rebuildClassicIndex(base.replace(body,data).replace('/Length 35',
    '/Filter [/ASCIIHexDecode /FlateDecode] /Length '+data.length+
    ' /DecodeParms [null << /Extra << /X [1 << /Predictor 42 >>] >> /Predictor '+pred+' /Columns 25 >>]'))
  open(document(1))
  assert.equal((await f.backup(true)).attachments,1)
  const pin=row.promotionDigest
  open(document(12))
  assert.equal((await f.backup(true)).failed,1)
  assert.equal(row.promotionDigest,pin)
})

for(const filters of ['/Filter [/ASCIIHexDecode /FlateDecode]','/F [/AHx /Fl]']){
  test('page stream verification follows the reader’s /DP precedence: '+filters,async t=>{
    const {f,row,open,original}=historyBackup(t,true)
    open(original)
    assert.equal((await f.backup(true)).attachments,1)
    const base=makePdf('first',0),body=base.match(/\nstream\n(.*?)\nendstream/)[1]
    const data=require('node:zlib').deflateSync(Buffer.from(body)).toString('hex')+'>'
    const options=n=>'[null << /Extra << /X 1 >> /Predictor '+n+' /Columns 25 >>]'
    const document=(params,indirect='')=>rebuildClassicIndex(base.replace(body,data)
      .replace('/Length 35',filters+' /Length '+data.length+' '+params)
      .replace('xref\n',indirect?'6 0 obj\n'+indirect+'\nendobj\nxref\n':'xref\n'))
    const good=document('/DP 6 0 R',options(1))
    for(const pdf of [document('/DecodeParms '+options(12)+' /DP '+options(1)),good]){
      open(pdf)
      assert.equal((await f.backup(true)).attachments,1)
    }
    const pin=row.promotionDigest,size=row.fileSize
    const raw=good+'6 0 obj\n'+options(12)+'\nendobj\n'
    const revision=raw+'xref\n6 1\n'+String(good.length).padStart(10,'0')+
      ' 00000 n \ntrailer\n<< /Size 7 /Root 1 0 R /Prev '+good.indexOf('xref\n')+' >>\nstartxref\n'+raw.length+'\n%%EOF\n'
    for(const pdf of [document('/DP '+options(12)),document('/DP '+options(12)+' /DecodeParms '+options(1)),revision]){
      open(pdf)
      assert.equal((await f.backup(true)).failed,1)
      assert.equal(row.promotionDigest,pin)
      assert.equal(row.fileSize,size)
    }
  })
}

test('indirect page filter shape changes compare effective options across revisions',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0),body=base.match(/\nstream\n(.*?)\nendstream/)[1]
  const data=require('node:zlib').deflateSync(Buffer.from(body)).toString('latin1')
  const change=(from,to,params,member='')=>{
    const extra=member?'7 0 obj\n'+member+'\nendobj\n':''
    const first=rebuildClassicIndex(base.replace(body,()=>data)
      .replace('/Length 35','/Filter 6 0 R '+params+' /Length '+data.length)
      .replace('xref\n','6 0 obj\n'+from+'\nendobj\n'+extra+'xref\n'))
    const raw=first+'6 0 obj\n'+to+'\nendobj\n'
    const edited=raw+'xref\n6 1\n'+String(first.length).padStart(10,'0')+
      ' 00000 n \ntrailer\n<< /Size '+(extra?8:7)+' /Root 1 0 R /Prev '+first.indexOf('xref\n')+' >>\nstartxref\n'+raw.length+'\n%%EOF\n'
    return [Buffer.from(first,'latin1'),Buffer.from(edited,'latin1')]
  }
  for(const [to,member,valid] of [['[7 0 R]','/Fl',true],['[7 0 R]','[/FlateDecode]',false],
    ['[/FlateDecode 7 0 R]','null',false],['[7 0 R /FlateDecode]','null',false],
    ['[[/FlateDecode]]','',false],['[/Fl ateDecode]','',false]]){
    const [first,edited]=change('/FlateDecode',to,'',member)
    open(first)
    assert.equal((await f.backup(true)).attachments,1)
    const pin=row.promotionDigest,size=row.fileSize
    open(edited)
    const result=await f.backup(true)
    assert.equal(valid?result.attachments:result.failed,1,to+' '+member)
    if(!valid){
      assert.equal(row.promotionDigest,pin)
      assert.equal(row.fileSize,size)
    }
  }
  for(const [from,to] of [['/FlateDecode','[/FlateDecode]'],['[/Fl]','/FlateDecode']]){
    for(const options of ['', '/DP null','/DecodeParms << /Predictor 1 >>','/DP [<< /Predictor 1 >>]']){
      for(const doc of change(from,to,options)){
        open(doc)
        assert.equal((await f.backup(true)).attachments,1,from+' '+options)
      }
    }
    const invalid='<< /Predictor 12 /Columns 25 >>'
    const [first,edited]=change(from,to,'/DP '+(to.startsWith('[')?'['+invalid+']':invalid))
    open(first)
    assert.equal((await f.backup(true)).attachments,1)
    const pin=row.promotionDigest
    open(edited)
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,pin)
  }
})

test('indirect predictor dictionaries and integer values cannot change behind an unchanged stream',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0),body=base.match(/\nstream\n(.*?)\nendstream/)[1]
  const data=require('node:zlib').deflateSync(Buffer.from('\0'+body)).toString('hex')+'>'
  const valid=rebuildClassicIndex(base.replace(body,data)
    .replace('/Length 35','/Filter [/ASCIIHexDecode /FlateDecode] /Length '+data.length+' /DecodeParms [null 6 0 R]')
    .replace('xref\n','6 0 obj\n<< /Predictor 7 0 R /Columns '+body.length+' >>\nendobj\n7 0 obj\n12\nendobj\nxref\n'))
  open(valid)
  assert.equal((await f.backup(true)).attachments,1)
  const pin=row.promotionDigest
  const changed=valid+'7 0 obj\n42\nendobj\n'
  open(changed+'xref\n7 1\n'+String(valid.length).padStart(10,'0')+
    ' 00000 n \ntrailer\n<< /Size 8 /Root 1 0 R /Prev '+valid.indexOf('xref\n')+' >>\nstartxref\n'+changed.length+'\n%%EOF\n')
  assert.equal((await f.backup(true)).failed,1)
  assert.equal(row.promotionDigest,pin)
})

test('page filter references resolve names and arrays before promoting a new PDF',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0)
  const body=base.match(/\nstream\n(.*?)\nendstream/)[1]
  const encoded=require('node:zlib').deflateSync(Buffer.from(body)).toString('hex')+'>'
  for(const [filter,ref] of [['6 0 R','[/ASCIIHexDecode /FlateDecode]'],['[/ASCIIHexDecode 6 0 R]','/FlateDecode'],
    ['6 0 R','/ASCIIHexDecode']]){
    const pack=data=>rebuildClassicIndex(base.replace(body,data)
      .replace('/Length 35','/Filter '+filter+' /Length '+data.length)
      .replace('xref\n','6 0 obj\n'+ref+'\nendobj\nxref\n'))
    open(pack(ref==='/ASCIIHexDecode'?Buffer.from(body).toString('hex')+'>':encoded))
    assert.equal((await f.backup(true)).attachments,1)
    const pin=row.promotionDigest
    open(pack('garbage'))
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,pin)
  }
})

test('valid RunLength and LZW page streams remain readable while truncations lose promotion',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0),body=base.match(/\nstream\n(.*?)\nendstream/)[1]
  const literal=Buffer.from(body)
  const bits=[256,...literal,257].map(n=>n.toString(2).padStart(9,'0')).join('')+'0000000'
  const lzw=Buffer.from(bits.match(/.{8}/g).map(s=>parseInt(s,2)))
  for(const [filter,bytes] of [['LZWDecode',lzw],['RunLengthDecode',Buffer.from([literal.length-1,...literal,128])]]){
    const pack=data=>{
      const encoded=data.toString('hex')+'>'
      return rebuildClassicIndex(base.replace(body,encoded)
        .replace('/Length 35','/Filter [/ASCIIHexDecode /'+filter+'] /Length '+encoded.length))
    }
    open(pack(bytes))
    assert.equal((await f.backup(true)).attachments,1)
    const pin=row.promotionDigest
    open(pack(bytes.subarray(0,-1)))
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,pin)
  }
})

test('a fictitious hybrid cross-reference pointer cannot inherit a previous page tree',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const pin=row.promotionDigest,raw=original+'6 0 obj\n(hi)\nendobj\n'
  for(const pointer of [0,123,999999]){
    open(raw+'xref\n6 1\n'+String(original.length).padStart(10,'0')+' 00000 n \ntrailer\n<< /Size 7 /Root 1 0 R /XRefStm '+
      pointer+' >>\nstartxref\n'+raw.length+'\n%%EOF\n')
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,pin)
  }
})

test('object streams can reference a later length object and must match its value',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  for(const compressed of [false,true]){
    const bytes=hybrid(false,0,compressed,false,true)
    open(bytes)
    assert.equal((await f.backup(true)).attachments,1)
    const pin=row.promotionDigest
    for(const broken of [bytes.replace('/Length 5 0 R','/Length 7 0 R'),
      bytes.replace(/5 0 obj\n(\d+)/,(_,digits)=>'5 0 obj\n'+'9'.repeat(digits.length))]){
      open(broken)
      assert.equal((await f.backup(true)).failed,1)
      assert.equal(row.promotionDigest,pin)
    }
  }
})

test('resource dictionaries and indirect font dictionaries cannot release an active font',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  for(const indirect of [true,false]){
    const base=rebuildClassicIndex(makePdf('first',0)
      .replace('/Resources << /Font << /F1 5 0 R >> >>',indirect?'/Resources 6 0 R':'/Resources << /Font 6 0 R >>')
      .replace('xref\n','6 0 obj\n'+(indirect?'<< /Font << /F1 5 0 R >> >>':'<< /F1 5 0 R >>')+'\nendobj\nxref\n'))
    open(base)
    assert.equal((await f.backup(true)).attachments,1)
    const pin=row.promotionDigest
    open(base+'xref\n0 1\n0000000005 65535 f \n5 1\n0000000000 00001 f \ntrailer\n<< /Size 7 /Root 1 0 R /Prev '+
      base.indexOf('xref\n')+' >>\nstartxref\n'+base.length+'\n%%EOF\n')
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,pin)
  }
})

test('names inside PDF arrays cannot provide catalog, page tree or page content keys',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0)
  open(base)
  assert.equal((await f.backup(true)).attachments,1)
  const pin=row.promotionDigest
  for(const [a,b] of [['/Pages 2 0 R','/Foo [/Pages 2 0 R]'],['/Pages 2 0 R','/Other /Pages 2 0 R'],
    ['/Kids [3 0 R]','/Foo [/Kids [3 0 R]]'],['/Count 1','/Foo [/Count 1]'],
    ['/Contents 4 0 R','/Colors [/Contents 4 0 R] /Contents 8 0 R']]){
    open(rebuildClassicIndex(base.replace(a,b)))
    assert.equal((await f.backup(true)).failed,1,b)
    assert.equal(row.promotionDigest,pin)
  }
})

test('page content streams must decode before accepting the next PDF digest',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0)
  for(const indirect of [true,false]){
    const body=base.split('\nstream\n')[1].split('\nendstream')[0]
    const encoded=require('node:zlib').deflateSync(Buffer.from(body)).toString('hex')+'>'
    const bytes=rebuildClassicIndex(base.replace(body,encoded)
      .replace('/Length '+body.length,'/Filter [/ASCIIHexDecode /FlateDecode] /Length '+(indirect?'6 0 R':encoded.length))
      .replace('xref\n',indirect?'6 0 obj\n'+encoded.length+'\nendobj\nxref\n':'xref\n'))
    open(bytes)
    assert.equal((await f.backup(true)).attachments,1)
    const pin=row.promotionDigest
    for(const broken of [bytes.replace(encoded,'1234'+encoded.slice(4)),bytes.replace(encoded,encoded.slice(0,-5)+'xxxx>'),
      rebuildClassicIndex(base.replace('/Length','/Filter /FlateDecode /Length'))]){
      open(broken)
      assert.equal((await f.backup(true)).failed,1)
      assert.equal(row.promotionDigest,pin)
    }
  }
})

test('compression slots resolve the actual catalog in regular and hybrid PDF indexes',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  for(const classic of [true,false])for(const compressed of [false,true]){
    const valid=hybrid(classic,0,compressed)
    open(valid)
    assert.equal((await f.backup(true)).attachments,1)
    const good=row.promotionDigest
    for(const broken of [hybrid(classic,0,compressed,true),hybrid(classic,1,compressed),
      valid.replace('/First 4','/First 9')]){
      open(broken)
      assert.equal((await f.backup(true)).failed,1)
      assert.equal(row.promotionDigest,good)
    }
  }
})

test('page trees require arrays of pages and contents require streams, including indirect arrays',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0)
  const viaArrays=rebuildClassicIndex(base.replace('/Kids [3 0 R]','/Kids 6 0 R')
    .replace('/Contents 4','/Contents 7').replace('/Count 1','/Count 8 0 R')
    .replace('xref\n','6 0 obj\n[3 0 R]\nendobj\n7 0 obj\n[4 0 R]\nendobj\n8 0 obj\n1\nendobj\nxref\n'))
  for(const valid of [base,viaArrays]){
    open(valid)
    assert.equal((await f.backup(true)).attachments,1)
  }
  const good=row.promotionDigest
  for(const broken of [viaArrays.replace('[3 0 R]','[4 0 R]'),viaArrays.replace('[4 0 R]','[3 0 R]'),
    base.replace('/Kids [3 0 R]','/Kids  3 0 R '),base.replace('/Kids','/Fail'),
    base.replace('/Kids [3 0 R] /Count 1','/Kids [     ] /Count 0'),
    ...[3,5].map(n=>base.replace('/Contents 4','/Contents '+n))]){
    open(broken)
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,good)
  }
})

test('PDF name escapes, nested literals, long catalogs and free-only incremental updates',async t=>{
  const {f,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0)
  const names=Array.from({length:1600},(_,i)=>'('+String(i).padStart(6,'0')+') [3 0 R /Fit]').join(' ')
  const extra=rebuildClassicIndex(base.replace('xref\n','6 0 obj\n(Old title)\nendobj\nxref\n'))
  const release=extra+'xref\n0 1\n0000000006 65535 f \n6 1\n0000000000 00001 f \ntrailer\n<< /Size 7 /Root 1 0 R /Prev '+
    extra.indexOf('xref\n')+' >>\nstartxref\n'+extra.length+'\n%%EOF\n'
  const pdfjs=require(resolve(__dirname,'../../entry/src/main/resources/rawfile/pdfjs/pdf.min.js'))
  pdfjs.GlobalWorkerOptions.workerSrc=resolve(__dirname,'../../entry/src/main/resources/rawfile/pdfjs/pdf.worker.min.js')
  for(const bytes of [rebuildClassicIndex(base.replace('/Catalog','/Cata#6Cog').replace('/Pages 2','/Pa#67es 2')
    .replace('/Kids [3 0 R]','/Kids [3 +0 R]')),rebuildClassicIndex(base.replace('/Catalog','/Catalog /Foo (x (a) >>\n% text)')),
    rebuildClassicIndex(base.replace('/Pages 2','/Names << /Dests << /Names [ '+names+' ] >> >> /Pages 2')),release]){
    const doc=await pdfjs.getDocument({data:new Uint8Array(Buffer.from(bytes)),useSystemFonts:true}).promise
    try {assert.equal((await (await doc.getPage(1)).getTextContent()).items[0].str,'first')}
    finally {await doc.destroy()}
    open(bytes)
    assert.equal((await f.backup(true)).attachments,1)
  }
  for(const id of [4,5]){
    open(release.replace('6 1\n0000000000',id+' 1\n0000000000'))
    assert.equal((await f.backup(true)).failed,1)
  }
})

test('real PDF indexes accept compact delimiters but never confirm missing tables or empty xref streams',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0)
  const body='BT /F1 14 Tf 50 50 Td (final) Tj ET'
  const prefix=base+'4 0 obj\n<< /Length '+body.length+' >>\nstream\n'+body+'\nendstream\nendobj\n'
  const edit=prefix+'xref\n4 1\n'+String(base.length).padStart(10,'0')+' 00000 n \ntrailer\n<< /Size 6 /Root 1 0 R /Prev '+
    base.split('startxref\n')[1].split('\n')[0]+' >>\nstartxref\n'+prefix.length+'\n%%EOF\n'
  const pdfjs=require(resolve(__dirname,'../../entry/src/main/resources/rawfile/pdfjs/pdf.min.js'))
  pdfjs.GlobalWorkerOptions.workerSrc=resolve(__dirname,'../../entry/src/main/resources/rawfile/pdfjs/pdf.worker.min.js')
  for(const valid of [makePdf("first\n>>stream\nsecond",0,true),
    base.replace('/Root 1 0 R','/Root 1 0\nR'),
    base.replace('Helvetica >>\nendobj\nxref','Helvetica >> endobj xref'),'\n'+base,'xyz'+base,
    base.replace('xref\n0 6\n','xref 0 6 '),base.replace('xref\n0 6\n','xref\n0 6%ok\n'),
    base.replace('xref\n0 6\n','xref\n0 %comment\n6\n'),
    base.replace('/Size 6 /Root','/Size 6 %/Title (>>) \n/Root'),
    base.replace('1 0 obj','1 0\nobj'),base.replace('1 0 obj','1\n0\nobj'),
    base.replace('/Root 1 0 R','/Info << /Type /Foo >>\n /Root 1 0 R'),
    base.replace('00000 n \ntrailer','00000 n%\ntrailer'),
    edit.replace('endobj\nxref\n4','endobj xref\n4'),edit.replace('xref\n4','xref%comment\n4'),
    edit.replace('%%EOF\n4 0 obj','%%EOF\n4\n0 obj'),edit]){
    const doc=await pdfjs.getDocument({data:new Uint8Array(Buffer.from(valid)),useSystemFonts:true}).promise
    try {
      assert.equal((await (await doc.getPage(1)).getTextContent()).items[0].str,
        valid.includes('>>stream')?'first >>stream second':valid.includes('(final)')?'final':'first')
    } finally {await doc.destroy()}
    open(valid)
    assert.equal((await f.backup(true)).attachments,1)
  }
  const tail='startxref\n'+base.length+'\n%%EOF\n'
  for(const invalid of [base.slice(0,200)+'\nstartxref\n1\n%%EOF\n',
    base.slice(0,200)+'\n%%EOF\n',
    base.replace('/Root 1 0 R','/Root null'),
    ...[2,3,4,5].map(n=>base.replace('/Root 1','/Root '+n)),
    base.replace('/Root 1 0 R','/Root 1 0 R /Root null'),
    base.replace('/Size 6','/Size 1'),
    base.replace('0000000011 00000 n','0000000000 00000 f'),
    base.replace('/Pages 2 0 R','/Pages 8 0 R'),
    ...[2,4,8].map(n=>base.replace('/Kids [3','/Kids ['+n)),
    base.replace('/Contents 4','/Contents 8'),
    base.replace('/Count 1','/Count 0'),
    base.replace('/Root 1 0 R','/Info << /Root 1 0 R >>'),
    base.replace('/Root 1 0 R','/Root 99 0 R'),
    base+'xref\n1 1\n0000000105 00000 n \ntrailer\n<< /Size 6 /Root 1 0 R >>\n'+tail,
    ...[0,999999].map(prev=>base+'xref\n0 1\n0000000000 65535 f \ntrailer\n<< /Size 1 /Prev '+prev+' >>\n'+tail),
    base+'6 0 obj\n<< /Type /XRef /Size 7 /W [1 2 1] /Length 1 /Filter /FlateDecode >>\nstream\nA\nendstream\nendobj\n'+tail,
    base+'6 0 obj\n<< /Type /XRef /Size 7 /W [1 2 1] /Index [6 1] /Length 4 >>\nstream\nABCD\nendstream\nendobj\n'+tail,
    base+'xref\n0 1\n0000000000 65535 f \ntrailer\n<< /Size 1 >>\n'+tail,
    base+'xref\n0 1\n9999999999 00000 n \ntrailer\n<< /Size 6 /Root 1 0 R >>\n'+tail,
    base+'xref\n1 1\n0000000001 00000 n \ntrailer\n<< /Size 6 /Root 1 0 R >>\n'+tail,
    base+'xref\n0 1\n0000000011 00000 n \ntrailer\n<< /Size 6 /Root 1 0 R >>\n'+tail,
    base+'6 0 obj\n<< /Type /XRef /Size 7 /W [1 2 1] >>\nstream\n\nendstream\nendobj\n'+tail,
    base+'6 0 obj\n<< /Type /XRef /Size 7 /W [1 2 1] /Length 1 >>\nstream\nA\nendstream\nendobj\n'+tail,
    base.slice(0,200)+'\nstartxref 1 %%EOF\n',
    base+'xref\n0 1\n0000000000 65535 f \n'+tail,
    base+'6 0 obj\n<< /Type /XRef /Length 0 >>\nstream\n\nendstream\nendobj\n'+tail,
    base+'6 0 obj\n<< /Type /XRef /Size 7 /W [1 2 1] /Length 0 >>\nstream\n\nendstream\nendobj\n'+tail]){
    open(invalid)
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,sha(edit))
    assert.equal(row.fileSize,edit.length)
    await assert.rejects(f.transfer.buildSingleItemArchiveJson(1,{}))
  }
})

for(const pinned of [false,true])test('single attachment mirror confirmation invalidates a delayed full export, pinned '+pinned,async t=>{
  const {f,row,open,original,initial}=historyBackup(t,pinned)
  const current=initial.padEnd(original.length),pending=new Map(),sizes=new Map(),mirror=new Map()
  if(pinned)row.promotionDigest=sha(current)
  open(current)
  assert.equal((await f.backup(true)).attachments,1)
  open(original)
  assert.equal((await f.transfer.exportLibrary('other',{},0,true,pending,sizes)).attachments,1)
  open(current)
  await f.transfer.buildSingleItemArchiveJson(1,{},row.id,mirror,new Map(),new Map())
  assert.equal(mirror.size,1)
  await f.db.refreshBackupDigests(mirror)
  await assert.rejects(f.db.refreshBackupDigests(pending,sizes),/history changed/)
  if(pinned)assert.equal(row.promotionDigest,sha(current))
  open(current)
  assert.equal((await f.backup(true)).attachments,1)
})

for(const spaces of [64,4076,4080,4082,4096,9000])test('compacted inline PDF with long offset padding '+spaces,async t=>{
  const {f,open}=historyBackup(t,true)
  open(makePdf('original',spaces+500))
  assert.equal((await f.backup(true)).attachments,1)
  for(const gap of [' \n','\x00\n','']){
    const editor=makePdf('edited',0).replace('startxref\n','startxref\n'+gap).replace('\n%%EOF',' '.repeat(spaces)+'%%EOF')
    open(editor)
    assert.equal((await f.backup(true)).attachments,1)
  }
})

for(const indirect of [true,false])test('complete embedded PDF with adjacent endstream, indirect='+indirect,async t=>{
  const {f,open,initial,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const body=original.trimEnd()
  const start=initial+'6 0 obj\n<< /Length '+(indirect?'7 0 R':body.length)+' >>stream\r\n'
  const content=start+body+'endstream\nendobj\n7 0 obj\n'+body.length+'\nendobj\n'
  const entry=String(initial.length).padStart(10,'0')+' 00000 n \n'
  open(content+'xref\n6 1\n'+entry+'trailer\n<< /Size 8 /Root 1 0 R /Prev '+initial.indexOf('xref\n')+' >>\nstartxref\n'+content.length+'\n%%EOF\n')
  assert.equal((await f.backup(true)).attachments,1)
})

for(const pin of [true,false])test('first backup needs a PDF header and an index, pinned '+pin,async t=>{
  const {f,row,open,original}=historyBackup(t,pin)
  const previous=row.promotionDigest
  for(const sample of ['0'.repeat(original.length),'z'.repeat(original.length+40)+'\n%%EOF\n',
    original.replace('%PDF-','xxxx-')]){
    open(sample)
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,previous)
    assert.equal(row.fileSize,original.length)
    await assert.rejects(f.transfer.buildSingleItemArchiveJson(1,{}))
  }
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
})

for(const change of ['none','staged','published','replacement','busy','before move','after move','after restore','collision']){
  test('large PDF retirement isolates the verified duplicate on coarse storage: '+change,async t=>{
    const {st,row,b,fs,docs,inc,dest}=await libraryFixture('migrationWithPrivateAlias',t)
    const size=row.fileSize=256*1024+5
    const bytes='T'.repeat(size),edit='U'+bytes.slice(1)
    docs.set(inc,bytes)
    docs.set(dest,bytes)
    const stat=fs.statSync,compare=st.filesMatchBySha256,move=fs.moveFileSync
    fs.statSync=p=>({...stat(p),ctime:9,mtime:9,ino:p===dest?1:2})
    const locks=[]
    fs.openSync=p=>({fd:{path:p,offset:0},tryLock:exclusive=>locks.push([p,exclusive])})
    let reads=0,isolated=''
    fs.moveFileSync=(p,q,mode)=>{
      if(p===inc){
        isolated=q
        if(change==='before move')throw Error('offline')
        if(change==='collision')docs.set(q,edit)
      }
      move(p,q,mode)
      if((change==='after move'&&p===inc)||(change==='after restore'&&q===inc))throw Error('offline')
    }
    fs.read=async(fd,buf)=>{
      const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,fd.offset)
      fd.offset+=count
      if(++reads===7){
        if(change==='staged')docs.set(inc,edit)
        if(change==='published')docs.set(dest,edit)
      }
      return count
    }
    st.filesMatchBySha256=async(p,q)=>{
      const result=await compare(p,q)
      if(p.startsWith(inc+'.citeora-recovery-')){
        isolated=p
        if(change==='busy'||change==='after restore')throw Error('offline')
        if(change==='replacement')docs.set(inc,edit)
      }
      return result
    }
    assert.equal(await st.removeExternalStagingAttachmentCopy(row),change==='none')
    assert.equal(reads,8)
    if(change==='none')assert.deepEqual(locks,[[dest,false],[isolated,false]])
    assert.ok(isolated)
    assert.equal(docs.get(dest),change==='published'?edit:bytes)
    const retained=['replacement','after move'].includes(change)
    assert.equal(docs.get(inc),['none','after move'].includes(change)?undefined:['replacement','staged'].includes(change)?edit:bytes)
    assert.equal(docs.get(isolated),retained?bytes:change==='collision'?edit:undefined)
    assert.equal(await b.retainedMigrationPath(isolated),retained)
  })
}

for(const change of ['lost publication','restart','trash','retained edit','other owner','changed pin','conflict','unregistered','ambiguous']){
  test('large PDF recovery requires a unique owned duplicate after an uncertain move: '+change,async t=>{
    const {st,row,b,fs,docs,inc,dest,ctx,local,restart}=await libraryFixture('migrationWithPrivateAlias',t)
    const size=row.fileSize=256*1024+5
    row.createdTime=1
    await b.store.executeSql('UPDATE attachments SET fileSize=? WHERE id=?',[size,row.id])
    const bytes='T'.repeat(size),edit='U'+bytes.slice(1)
    const path=change==='trash'?inc.replace('.citeora-incoming','.citeora-trash'):inc
    docs.delete(local)
    docs.set(path,bytes)
    docs.set(dest,bytes)
    const move=fs.moveFileSync
    let saved=''
    fs.moveFileSync=(p,q,mode)=>{
      move(p,q,mode)
      if(p===path){
        saved=q
        if(change==='lost publication')docs.delete(dest)
        throw Error('offline')
      }
      if(change==='lost publication')throw Error('offline again after restore')
    }
    const open=fs.openSync
    fs.openSync=(p,mode)=>p.includes('metadata.json')?open(p,mode):{fd:{path:p,offset:0}}
    fs.read=async(fd,buf)=>{
      const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,fd.offset)
      fd.offset+=count
      return count
    }
    assert.equal(await (change==='trash'?st.removeExternalTrashAttachmentCopy(row):st.removeExternalStagingAttachmentCopy(row)),false)
    assert.ok(saved)
    if(change!=='lost publication'){
      assert.equal(docs.get(saved),bytes)
      assert.ok((await b.migrationReservedPaths(row.id)).has(saved))
      docs.delete(dest)
      if(change==='retained edit')docs.set(saved,edit)
      if(change==='other owner')await b.store.executeSql('UPDATE attachments SET itemId=2 WHERE id=?',[row.id])
      if(change==='changed pin')row.promotionDigest=sha(edit)
      if(change==='unregistered')await b.releaseMigrationFallback(saved)
      if(change==='ambiguous'){
        const second=saved+'1'
        docs.set(second,bytes)
        await b.retainMigrationFallback(second,row,sha(bytes))
      }
      const next=restart()
      if(change==='conflict'){
        const hash=next.sha256File
        next.sha256File=p=>{const value=hash(p);docs.set(path,edit);return value}
      }
      if(change==='restart'){
        fs.moveFileSync=move
        assert.ok(await next.syncLibraryStructure(ctx))
        assert.equal(restart().resolveAttachmentPath(row,ctx),dest)
        assert.equal(docs.get(dest),bytes)
        assert.equal(docs.has(saved),false)
        assert.equal(await b.retainedMigrationPath(saved),false)
        return
      }
      if(change==='trash'){
        assert.equal(await next.restoreRetainedDuplicate(row),path)
      }else{
        assert.equal(await next.restoreRetainedDuplicate(row),'')
        assert.equal(docs.get(path),change==='conflict'?edit:undefined)
        assert.equal(docs.get(saved),change==='retained edit'?edit:bytes)
        return
      }
    }
    assert.equal(docs.get(path),bytes)
    assert.equal(restart().resolveAttachmentPath(row,ctx),path)
    // Immediate restoration cannot retire the only verified receipt.
    // Keep it across a failed publish and retire it only after commit.
    assert.equal(docs.get(saved),bytes)
    assert.equal(await b.retainedMigrationPath(saved),true)
    fs.moveFileSync=move
    const copy=fs.copyFile
    let interrupted=false
    fs.copyFile=async(p,q)=>{
      if(p===path&&q.includes('.citeora-publish-')){
        interrupted=true
        throw Error('publish interrupted')
      }
      return copy(p,q)
    }
    assert.equal(await restart().syncLibraryStructure(ctx),false)
    assert.ok(interrupted)
    assert.equal(docs.has(dest),false)
    assert.equal(docs.get(saved),bytes)
    assert.equal(await b.retainedMigrationPath(saved),true)
    fs.copyFile=copy
    // Both sides of the directory-index commit must be retryable even
    // when the next resolver sees the newly installed managed PDF.
    const replace=b.replaceExternalManagedPaths
    let indexed=false
    b.replaceExternalManagedPaths=async(...args)=>{
      if(change==='trash')await replace(...args)
      indexed=true
      throw Error('directory commit interrupted')
    }
    assert.equal(await restart().syncLibraryStructure(ctx),false)
    assert.ok(indexed)
    assert.equal(docs.get(dest),bytes)
    assert.equal(docs.get(saved),bytes)
    assert.equal(await b.retainedMigrationPath(saved),true)
    b.replaceExternalManagedPaths=replace
    assert.ok(await restart().syncLibraryStructure(ctx))
    assert.equal(restart().resolveAttachmentPath(row,ctx),dest)
    assert.equal(docs.get(dest),bytes)
    assert.equal(docs.has(path),false)
    assert.equal(docs.has(saved),false)
    assert.equal(await b.retainedMigrationPath(saved),false)
  })
}

test('long PDF names fit byte-limited migration paths and keep rollback ownership',async t=>{
  const {st,row,fs,docs,inc,dest,root}=await libraryFixture('migrationWithPrivateAlias',t)
  row.fileName='文'.repeat(78)+'.pdf'
  row.relativePath=row.relativePath.replace('main.pdf',row.fileName)
  const size=row.fileSize=256*1024+5
  const bytes='T'.repeat(size),published=dest.replace('main.pdf',row.fileName),incoming=inc.replace('main.pdf',row.fileName)
  docs.set(incoming,bytes)
  docs.set(published,bytes)
  docs.set(dest.replace('main.pdf','metadata.json'),JSON.stringify({item:{id:1},attachments:[row],notes:[]}))
  const move=fs.moveFileSync
  fs.moveFileSync=(p,q,mode)=>{
    if(Buffer.byteLength(q.split('/').pop())>255)throw Error('ENAMETOOLONG')
    move(p,q,mode)
  }
  fs.openSync=p=>({fd:{path:p,offset:0}})
  fs.read=async(fd,buf)=>{
    const count=Buffer.from(docs.get(fd.path)).copy(Buffer.from(buf),0,fd.offset)
    fd.offset+=count
    return count
  }
  assert.ok(await st.removeExternalStagingAttachmentCopy(row))
  assert.equal(docs.has(incoming),false)
  assert.equal(docs.get(published),bytes)
  const journal='/private/.citeora-recovery/test.json'
  const temporary=st.uniqueMigrationPath(published,'.citeora-rollback-')
  fs.moveFileSync(published,temporary,1)
  const intent={root,path:published,temporary,row,digest:sha(bytes)}
  docs.set(journal,JSON.stringify({...intent,temporary:temporary.replace('/.', '/.wrong')}))
  assert.equal(await st.settleHeldFile(journal,root,false),false)
  docs.set(journal,JSON.stringify(intent))
  assert.ok(await st.settleHeldFile(journal,root,false))
  assert.equal(docs.get(published),bytes)
  assert.equal(docs.has(journal),false)
})

test('page decode parameters follow reader container semantics for single-filter arrays',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const base=makePdf('first',0),body=base.match(/\nstream\n(.*?)\nendstream/)[1]
  const data=require('node:zlib').deflateSync(Buffer.from(body)).toString('latin1')
  const options='<< /Predictor 12 /Columns 25 >>'
  const document=(filters,params)=>Buffer.from(rebuildClassicIndex(base.replace(body,()=>data)
    .replace('/Length 35','/F '+filters+' /DP '+params+' /Length '+data.length)),'latin1')
  for(const pdf of [document('/Fl','['+options+']'),document('[/Fl]',options)]){
    open(pdf)
    assert.equal((await f.backup(true)).attachments,1)
  }
  const pin=row.promotionDigest
  for(const pdf of [document('/Fl',options),document('[/Fl]','['+options+']')]){
    open(pdf)
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,pin)
  }
})

test('compressed object streams accept abbreviated filters and verify their predictor',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const chain='/Filter [/ASCIIHexDecode /FlateDecode]'
  const source=hybrid(false,0,true)
  for(const names of ['/F [/AHx /Fl]','/Filter [/AHx /Fl]','/F [/AHx /Fl] /DP [null <<>>]']){
    open(source.replace(chain,names.padEnd(chain.length)))
    assert.equal((await f.backup(true)).attachments,1)
  }
  const pin=row.promotionDigest
  open(hybrid(false,0,true,false,false,'','/DP [null << /Predictor 12 /Columns 25 >>] ')
    .replace(chain,'/F [/AHx /Fl]'.padEnd(chain.length)))
  assert.equal((await f.backup(true)).failed,1)
  assert.equal(row.promotionDigest,pin)
})

test('real XRef streams support comments, signed lengths, predictors and ASCII85, reject damaged data',async t=>{
  const {f,open,row,original}=historyBackup(t,true)
  const pdfjs=require(resolve(__dirname,'../../entry/src/main/resources/rawfile/pdfjs/pdf.min.js'))
  pdfjs.GlobalWorkerOptions.workerSrc=resolve(__dirname,'../../entry/src/main/resources/rawfile/pdfjs/pdf.worker.min.js')
  const base=makePdf('first',0)
  const prefix=base.slice(0,base.indexOf('xref\n')).replace('%PDF-1.4','%PDF-1.5')
  const offsets=[0,...[1,2,3,4,5].map(x=>base.indexOf(x+' 0 obj\n')),prefix.length]
  const hex=offsets.map((n,i)=>i?'01'+n.toString(16).padStart(4,'0')+'0000':'000000ffff').join('')
  const compressed=require('node:zlib').deflateSync(Buffer.from(hex,'hex')).toString('hex')
  function make(raw,flate){
    const filter=flate?'[/ASCIIHexDecode /FlateDecode]':'/ASCIIHexDecode'
    return prefix+'6 0 obj\n<< /Type /XRef /Size 7 /Root 1 0 R /W [1 2 2] /Index [0 7] /Filter '+filter+
      ' /Length '+(raw.length+1)+' >>\nstream\n'+raw+'>\nendstream\nendobj\nstartxref\n'+prefix.length+'\n%%EOF\n'
  }
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  const plain=make(hex,false)
  function ascii85(data,flate){
    let ascii=''
    for(let i=0;i<data.length;i+=4){
      const b=Buffer.alloc(4)
      data.copy(b,0,i,i+4)
      let v=b.readUInt32BE(),out=''
      if(!v&&i+4<=data.length){ascii+='z';continue}
      for(let k=0;k<5;k++){out=String.fromCharCode(v%85+33)+out;v=Math.floor(v/85)}
      ascii+=out.slice(0,Math.min(5,data.length-i+1))
    }
    return make(ascii+'~',flate).replace('/ASCIIHexDecode','/ASCII85Decode')
  }
  const raw=Buffer.from(hex,'hex'),zip=require('node:zlib').deflateSync
  const predicted=Buffer.alloc(42)
  for(let i=0;i<raw.length;i++){
    const row=Math.floor(i/5)
    predicted[row*6]=2
    predicted[row*6+1+i%5]=raw[i]-(raw[i-5]||0)
  }
  const png=make(zip(predicted).toString('hex'),true)
    .replace('] /Length','] /DecodeParms [null << /Predictor 12 /Columns 5 >>] /Length')
  for(const bytes of [plain,plain.replace('/Length 71 >>','/Length 71 % len\n>>'),
    plain.replace('/Root 1 0 R','/Root 1 0\nR'),ascii85(raw,false),ascii85(zip(raw),true),png,
    plain.replace('/Size 7 ','/Size %comment\n7 '),plain.replace('/W [1 2','/W [1 %comment\n2'),
    plain.replace('/Index [0 7]','/Index [0 %comment\n7]'),plain.replace('/Length 71','/Length +71'),
    make(compressed,true),
    make(compressed,true).replace('] /Length','] /DecodeParms [null << /Extra << /Predictor 42 >> /Predictor 1 >>] /Length'),
    make(compressed,true).replace('] /Length','] /DecodeParms [null << /Predictor 12 /Columns 25 >>] /DP [null << /Predictor 1 >>] /Length'),
    png.replace('/Filter [/ASCIIHexDecode /FlateDecode] /DecodeParms','/F [/AHx /Fl] /DP')]){
    const doc=await pdfjs.getDocument({data:new Uint8Array(Buffer.from(bytes)),useSystemFonts:true}).promise
    try {assert.equal((await (await doc.getPage(1)).getTextContent()).items[0].str,'first')}
    finally {await doc.destroy()}
    open(bytes)
    assert.equal((await f.backup(true)).attachments,1)
  }
  const good=row.promotionDigest
  for(const broken of [png.replace('/Predictor 12','/Extra << /Predictor 12 >> /Predictor 42'),
    png.replace('/DecodeParms','/DP').replace('/Columns 5','/Columns 8'),
    plain.replace('/Root 1','/Root 6'),plain.replace('/Root 1','/Root 9'),
    plain.replace('/Root 1 0 R','/Info << /Root 1 0 R >>'),plain.replace('01000b0000','01ffff0000'),
    plain.replace('01000b0000','0200050000'),make('0'.repeat(70),false),
    ascii85(raw,false).replace('~>','!!'),make(zip(Buffer.alloc(35)).toString('hex'),true)]){
    open(broken)
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,good)
  }
  for(const payload of ['41',compressed.slice(0,-4),compressed.slice(0,-2)+(compressed.endsWith('00')?'ff':'00'),
    require('node:zlib').deflateSync(Buffer.alloc(34)).toString('hex')]){
    open(make(payload,true))
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,good)
  }
})

test('incremental cross-reference streams use the object offset across dictionary boundaries',async t=>{
  const {f,open,initial}=historyBackup(t)
  open(initial)
  assert.equal((await f.backup(true)).attachments,1)
  let bytes=initial
  for(const name of ['/Type /XRef','/Type\n/XRef','/Title ('+'x'.repeat(250)+') /Type/XRef']){
    const dict='6 0 obj\n<< '+name+' /Filter /ASCIIHexDecode /Length 9 /W [1 2 1] /Index [6 1] /Size 7 >>'
    const prev=bytes.split('startxref\n').at(-1).split('\n')[0]
    const tail='\nstream\n01'+bytes.length.toString(16).padStart(4,'0')+'00>\nendstream\nendobj\nstartxref\n'
    for(const root of ['','/Root 1 0 R ']){
      open(bytes+dict.replace('/Size',root+'/Size')+tail+bytes.length+'\n%%EOF\n')
      assert.equal((await f.backup(true)).failed,1)
    }
    const part=dict.replace('/Size','/Root 1 0 R /Prev '+prev+' /Size')+tail
    open(bytes+part+(bytes.length+1)+'\n%%EOF\n')
    assert.equal((await f.backup(true)).failed,1)
    bytes+=part+bytes.length+'\n%%EOF\n'
    open(bytes)
    assert.equal((await f.backup(true)).attachments,1)
  }
})

test('indirect binary images and a long page tree survive both PDF probes',async t=>{
  const {f,open}=historyBackup(t,true)
  open(makePdf('original',8000))
  assert.equal((await f.backup(true)).attachments,1)
  const pages=Array.from({length:60},(_,i)=>i+5)
  let raw='%PDF-1.6\n'
  const offsets=[]
  function add(data){offsets.push(raw.length);raw+=offsets.length+' 0 obj\n'+data+'\nendobj\n'}
  add('<< /Type /Catalog /Pages 2 0 R >>')
  add('<< /Type /Pages /Count 60 /Kids ['+pages.map(id=>id+' 0 R').join(' ')+'] >>')
  add('<< /Type /XObject /Subtype /Image /ColorSpace /DeviceGray /BitsPerComponent 8 '+
    '/Width 1 /Height 1 /Length 4 0 R >>\nstream\n(\nendstream')
  add('1')
  for(const id of pages)add('<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>')
  const bytes=raw+'xref\n0 65\n0000000000 65535 f \n'+offsets.map(n=>String(n).padStart(10,'0')+' 00000 n \n').join('')+
    'trailer\n<< /Size 65 /Root 1 0 R >>\nstartxref\n'+raw.length+'\n%%EOF\n'
  open(bytes)
  assert.equal((await f.backup(true)).attachments,1)
})

test('unfiltered page content checks an indirect length including optional CRLF',async t=>{
  const {f,row,open,original}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  for(const end of ['\n','\r\n','']){
    const pdf=rebuildClassicIndex(makePdf('first',0,true).replace('ET\nendstream','ET'+end+'endstream'))
    open(pdf)
    assert.equal((await f.backup(true)).attachments,1)
    const pin=row.promotionDigest
    open(pdf.replace('6 0 obj\n35','6 0 obj\n55'))
    assert.equal((await f.backup(true)).failed,1)
    assert.equal(row.promotionDigest,pin)
  }
})

test('indirect length stream may contain a literal line named stream',async t=>{
  const {f,open,original,initial}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  for(const sample of ['stream','<<\n>>stream','<< /Kind >>stream','<<\n>>\nstream',
    '9 0 obj\n<<\n>>stream','9 0 obj\n<< /Kind >>stream','9 0 obj\n<<\n>>\nstream']){
    open(makePdf('a\n'+sample+'\nb',0,true))
    assert.equal((await f.backup(true)).attachments,1,sample)
  }
})

test('a stream opener straddling a long dictionary never exposes an embedded trailer',async t=>{
  const {f,open,original,initial}=historyBackup(t,true)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  for(const length of [255,256,257,258,260,263,264,1024]){
    const start=initial+'6 0 obj\n'+'<< /Length 100000 /Title ('.padEnd(length-10,'a')+') >>stream'
    const nested=start+'\n%PDF-1.6\n'
    open(nested+'xref\n0 1\n0000000000 65535 f \ntrailer\n<< /Size 1 >>\nstartxref\n'+nested.length+'\n%%EOF\n')
    assert.equal((await f.backup(true)).failed,1,'dictionary length '+length)
  }
})

for(const intermediate of [false,true])test('same bytes confirmed again supersede older pending export, intermediate='+intermediate,async t=>{
  const {f,open,original,initial}=historyBackup(t)
  const pins=new Map(),sizes=new Map(),current=initial.padEnd(original.length)
  open(current)
  assert.equal((await f.backup(true)).attachments,1)
  open(original)
  await f.transfer.buildSingleItemArchiveJson(1,{},'',pins,new Map(),sizes)
  if(intermediate){
    open(current.replace('X','Q'))
    assert.equal((await f.backup(true)).attachments,1)
  }
  open(current)
  assert.equal((await f.backup(true)).attachments,1)
  await assert.rejects(f.db.refreshBackupDigests(pins,sizes),/history changed/)
  open(current)
  assert.equal((await f.backup(true)).attachments,1)
})

test('a same-position single revision edit invalidates an older pending confirmation',async t=>{
  const {f,open,original,initial}=historyBackup(t)
  const pins=new Map(),sizes=new Map(),current=initial.padEnd(original.length)
  open(current.replace('X','Q'))
  assert.equal((await f.backup(true)).attachments,1)
  open(original)
  await f.transfer.buildSingleItemArchiveJson(1,{},'',pins,new Map(),sizes)
  open(current)
  assert.equal((await f.backup(true)).attachments,1)
  await assert.rejects(f.db.refreshBackupDigests(pins,sizes),/history changed/)
  open(current)
  assert.equal((await f.backup(true)).attachments,1)
})

test('late backup confirmation cannot roll back a same-size revision history',async t=>{
  const {f,row,open,original,initial}=historyBackup(t)
  const pins=new Map(),sizes=new Map()
  open(initial.padEnd(original.length))
  await f.transfer.buildSingleItemArchiveJson(1,{},'',pins,new Map(),sizes)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  await assert.rejects(f.db.refreshBackupDigests(pins,sizes),/history changed/)
  open(initial.padEnd(original.length))
  assert.equal((await f.backup(true)).failed,1)
  assert.equal(row.promotionDigest,'')
})

test('on-demand mirror repair checks unpinned history before replacing a placeholder',async t=>{
  const {f,row,open,original,initial}=historyBackup(t)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
  open('bad')
  const repair=async bytes=>{
    f.files.set('remote/main.pdf',bytes)
    await f.transfer.restoreVerifiedPdf(f.rows.get(1),row,'remote/main.pdf',sha(bytes),row.path,{})
  }
  await assert.rejects(repair(initial.padEnd(original.length)),/Unconfirmed PDF/)
  const fragment=initial+'5 0 obj\n<< /Length 200 >>\nstream\nstartxref\n1\n%%EOF% note'
  assert.ok(fragment.length<=original.length)
  await assert.rejects(repair(fragment.padEnd(original.length)),/Unconfirmed PDF/)
  assert.equal(f.files.get(row.path),'bad')
  await repair(original)
  assert.equal(f.files.get(row.path),original)
})

for(const pin of [true,false])test('partial incremental writes and false stream endings preserve confirmed PDF, pinned '+pin,async t=>{
  const {f,row,open,original,initial}=historyBackup(t,pin)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  for(const broken of [original+'5 0 obj\n<< /Length 200 >>\nstream\ncut',
    initial+'startxref\n1\n%%EOF\n',
    initial+'startxref\n'+initial.length+'\n%%EOF\n',
    initial+'not an xref\nstartxref\n'+initial.length+'\n%%EOF\n',
    initial+'xref\n0 1\nstartxref\n'+initial.length+'\n%%EOF\n',
    initial+'6 0 obj\n<< /Type /XRef >>\nendobj\nstartxref\n'+initial.length+'\n%%EOF\n',
    initial+'5 0 obj\n<< /Length 200 >>\nstream\nstartxref\n1\n%%EOF% note\n',
    initial+'5 0 obj\n<< /Length 200 >>stream\nstartxref\n1\n%%EOF% note\n',
    initial+'5 0 obj\n<< /Length 9999 >>\nstream\n'+original+'startxref\n1\n%%EOF\n',
    initial+'5 0 obj\n<< /Length 200 >>\nstream\n%%EOF% note\n',
    original+'startxref\n89\n%%EOFbogus']){
    open(broken)
    assert.equal((await f.backup(true)).failed,1)
    await assert.rejects(f.transfer.buildSingleItemArchiveJson(1,{}))
    assert.equal(row.fileSize,original.length)
    assert.equal(row.promotionDigest,pin?sha(original):'')
  }
  const compacted=makePdf('short',0).replace('\n%%EOF',' %%EOF% editor')
  open(makePdf('full',500))
  assert.equal((await f.backup(true)).attachments,1)
  open(compacted)
  assert.equal((await f.backup(true)).attachments,1)
  assert.equal(row.fileSize,compacted.length)
})

for(const scenario of ['newer weak','confirmed','resolver','tracking','first import','blank DOI','blank fields','no DOI','numeric','multiple URLs','no identifiers','retired URL','retired URL replay'])test('archive link protection '+scenario,async t=>{
  const f=fixture(),{db,DBHelper:b}=libraryFixture('fixture',t)
  const doi='10.1000/a',link='https://journal.test/article'
  if(!['first import','multiple URLs','no identifiers','retired URL','retired URL replay'].includes(scenario)) f.add({link,doi:scenario==='no DOI'?'':doi,dateModified:100,summary:'local abstract',publication:'journal',itemType:'book',isStarred:true})
  f.db.findLiteratureItemIdByIdentity=(...args)=>{
    db.exec("DELETE FROM local_articles")
    for(const row of f.rows.values())db.prepare("INSERT INTO local_articles(id,title,link,year,author,deletedAt,dateModified,doi,publication,pages) VALUES(?,?,?,?,?,?,?,?,?,?)")
      .run(row.id,row.title,row.link,row.year,row.author,row.deletedAt||0,row.dateModified,row.doi??'',row.publication??'',row.pages??'')
    return b.findLiteratureItemIdByIdentity(...args)
  }
  const execute=f.db.store.executeSql
  f.db.store.executeSql=(sql,args)=>sql.includes('citeora_app_metadata')?db.prepare(sql).run(...args):execute(sql,args)
  async function restore(url,id,dateModified,content){
    const result=await f.restore([item(f.make({link:url,doi:id,dateModified}),
      {notes:[{type:'note',content,dateAdded:8,dateModified:8}]})])
    assert.ok(result.success,result.message)
  }
  if(scenario==='no identifiers'){
    f.add({link:'',doi:'',dateModified:100,summary:'local abstract',publication:'journal',itemType:'book',isStarred:true})
    const r=await f.restore([item({title:'同名文献',year:2020,author:'A, B',dateModified:110})])
    assert.ok(r.success,r.message)
    const row=f.rows.get(1)
    assert.deepEqual([f.rows.size,row.summary,row.publication,row.itemType,row.isStarred,row.dateModified],
      [1,'local abstract','journal','book',true,110])
    return
  }
  if(scenario==='retired URL'){
    const next='https://journal.test/new'
    const owner=f.make({link:link+'/issue',doi:doi+'issue',publication:'Journal',pages:'421',dateModified:100})
    const weak={...owner,doi:'',dateModified:50}
    for(const record of [owner,weak,{...owner,link:next+'/issue',dateModified:110}])
      assert.ok((await f.restore([item(record)])).success)
    const prefix='archiveReplay:'
    const key=db.prepare("SELECT metadataKey FROM citeora_app_metadata WHERE metadataKey LIKE 'archiveReplay:%'").get().metadataKey
    db.prepare('UPDATE citeora_app_metadata SET metadataKey=? WHERE metadataKey=?')
      .run(prefix+JSON.stringify(JSON.parse(key.slice(prefix.length)).slice(0,5)),key)
    assert.ok((await f.restore([item(weak)])).success)
    assert.equal(f.rows.size,1)
    const other={...weak,link:next+'/issue',pages:'999',summary:'different article'}
    assert.ok((await f.restore([item(other),item({...other,pages:'888'})])).success)
    assert.equal(f.rows.size,3)
    assert.notEqual(f.rows.get(1).summary,other.summary)
    return
  }
  if(scenario==='retired URL replay'){
    const next='https://journal.test/new'
    await restore(link,doi,100,'exact')
    await restore(link,'',50,'same note')
    await restore(next,doi,110,'exact2')
    await restore(link,'',50,'same note')
    assert.equal(f.rows.size,1)
    assert.equal(f.rows.get(1).link,next)
    assert.equal(f.rows.get(1).doi,doi)
    assert.equal(f.notes.size,3)
    await restore(link,'',120,'independent revision')
    assert.equal(f.rows.size,2)
    for(const sparse of [true,false]){
      const old=link+'/reuse/'+sparse,other=next+'/reuse/'+sparse,d=doi+'reuse'+sparse
      await restore(old,d,100,'first citation')
      const weak=f.make({link:old,doi:'',dateModified:50})
      if(sparse)for(const field of ['dateAdded','dateModified','year','author'])delete weak[field]
      assert.ok((await f.restore([item(weak)])).success)
      await restore(other,d,110,'moved citation')
      const before=f.rows.size
      assert.ok((await f.restore([item(weak)])).success)
      assert.equal(f.rows.size,before)
      const changed={...weak,publication:'Another journal',volume:'21',pages:'993',summary:'unrelated'}
      assert.ok((await f.restore([item(changed,{notes:[{type:'note',content:'independent '+sparse,dateAdded:8,dateModified:8}]})])).success)
      assert.equal(f.rows.size,before+1)
      const original=[...f.rows.values()].find(x=>x.doi===d)
      assert.equal(original.link,other)
      assert.notEqual(original.summary,'unrelated')
      assert.notEqual([...f.notes.values()].find(n=>n.content==='independent '+sparse).articleId,original.id)
    }
    for(const missing of ['author','year','title','dateModified','none']){
      const address=link+'/'+missing, id=doi+missing, updated=next+'/'+missing
      await restore(address,id,100,'exact')
      const weak=f.make({link:address,doi:'',dateModified:50})
      delete weak[missing]
      const replay=()=>f.restore([item(weak,{notes:[{type:'note',content:'note '+missing,dateAdded:8,dateModified:8}]})])
      assert.ok((await replay()).success)
      const revision=f.make({link:updated,doi:id.toUpperCase(),dateModified:110,title:'updated '+missing})
      assert.ok((await f.restore([item(revision)])).success)
      const counts=[f.rows.size,f.notes.size]
      assert.ok((await replay()).success)
      assert.deepEqual([f.rows.size,f.notes.size],counts,missing)
      assert.equal([...f.rows.values()].find(x=>x.link===updated).title,revision.title)
    }
    return
  }
  if(scenario==='multiple URLs'){
    const next='https://journal.test/second',last='https://journal.test/third'
    await restore(link,doi,100,'exact')
    await restore(next,doi,110,'exact2')
    await restore(link,doi,100,'exact')
    await restore(next,'',50,'weak')
    await restore(last,doi,120,'exact3')
    await restore(link,doi,100,'exact')
    assert.equal(f.rows.size,1)
    assert.equal(f.rows.get(1).link,last)
    assert.equal(f.rows.get(1).doi,doi)
    assert.equal(f.notes.size,4)
    return
  }
  if(scenario==='no DOI'||scenario==='numeric'){
    const incoming={link,doi:'',dateModified:110}
    if(scenario==='numeric')Object.assign(incoming,{volume:12,issue:1,pages:341,isStarred:false})
    const r=await f.restore([item(incoming)])
    assert.ok(r.success,r.message)
    const row=f.rows.get(1)
    assert.equal(row.summary,'local abstract')
    assert.equal(row.publication,'journal')
    assert.equal(row.itemType,'book')
    assert.equal(row.isStarred,scenario==='no DOI')
    if(scenario==='numeric')assert.deepEqual([row.volume,row.issue,row.pages],['12','1','341'])
    if(scenario==='no DOI'){
      const clear=f.make({link,doi:'',dateModified:120,itemType:'book',isStarred:false,summary:'',publication:'journal'})
      assert.ok((await f.restore([item(clear)])).success)
      assert.equal(f.rows.get(1).summary,'')
      assert.equal(f.rows.get(1).isStarred,false)
    }
    return
  }
  if(scenario.startsWith('blank')){
    const incoming=f.make({link,doi:scenario==='blank DOI'?' ':'',dateModified:110,summary:'  ',publication:'\t'})
    delete incoming.itemType
    delete incoming.isStarred
    assert.ok((await f.restore([item(incoming)])).success)
    const row=f.rows.get(1)
    assert.equal(row.doi,doi)
    assert.equal(row.summary,'local abstract')
    assert.equal(row.publication,'journal')
    assert.equal(row.itemType,'book')
    assert.equal(row.isStarred,true)
    return
  }
  if(scenario==='first import')await restore(link,doi,100,'exact')
  await restore(link,'',scenario==='newer weak'?110:50,'weak')
  if(scenario==='newer weak'){
    assert.equal(f.rows.get(1).publication,'journal')
    assert.equal(f.rows.get(1).summary,'local abstract')
  }else{
    if(scenario==='confirmed'){
      await restore(link,doi,110,'exact')
      await restore(link,'',50,'weak')
    }
    const updated=scenario==='tracking'?'https://doi.org/'+doi+'?utm_source=news':
      scenario==='resolver'?'https://doi.org/'+doi:'https://journal.test/new-address'
    await restore(updated,doi,120,'changed')
    await restore(updated,doi,120,'changed')
    assert.equal(f.rows.get(1).link,updated)
    if(scenario==='first import')await restore(link,doi,100,'exact')
  }
  assert.equal(f.rows.size,1)
  assert.equal(f.rows.get(1).doi,doi)
  assert.equal(f.notes.size,scenario==='newer weak'?1:['confirmed','first import'].includes(scenario)?3:2)
})

for(const mode of ['unlinked','mixed DOI','local DOI','reserved DOI'])
test('linked siblings restore separately in every order and on replay, '+mode,async t=>{
  const {db,DBHelper:b}=libraryFixture('fixture',t)
  async function scenario(seed,links,v1=false,separate=false) {
    const f=fixture()
    db.exec("DELETE FROM citeora_app_metadata WHERE metadataKey LIKE 'archiveLink:%'")
    const execute=f.db.store.executeSql
    f.db.store.executeSql=(sql,args)=>sql.includes('citeora_app_metadata')?
      db.prepare(sql).run(...args):execute(sql,args)

    if(mode==='local DOI'||mode==='reserved DOI')f.add({link:'A',doi:'10.1000/a',dateModified:100})
    for(const s of seed)f.add(s)
    f.db.findLiteratureItemIdByIdentity=(...args)=>{
      db.exec("DELETE FROM local_articles")
      for(const row of f.rows.values())db.prepare("INSERT INTO local_articles(id,title,link,year,author,deletedAt,dateModified,doi) VALUES(?,?,?,?,?,?,?,?)").run(row.id,row.title,row.link,row.year,row.author,row.deletedAt||0,row.dateModified,row.doi??'')
      return b.findLiteratureItemIdByIdentity(...args)
    }
    const g=fixture()
    for (const link of [...links].reverse()) g.add({link,dateModified:link?20:50,
      doi:((mode==='mixed DOI'&&link==='A')||(mode==='reserved DOI'&&link==='B'))?'10.1000/a':''})
    for (const row of g.rows.values())g.notes.set(row.id,{id:row.id,articleId:row.id,type:"note",content:row.link||"NoLink",dateAdded:8,dateModified:8})
    await g.backup(true)
    const records = g.state.output.trim().split('\n').map(l=>JSON.parse(l)).filter(x=>x.recordType==='item')

    if(v1){
      f.storage.isExternalStorageAvailable=()=>true
      f.transfer.readMetadataText=p=>f.files.get(p)
      f.files.set('root/library.json',JSON.stringify({kind:'citeora-library',schemaVersion:1,
        items:records.map(x=>x.item),collections:[]}))
    }
    for(let i=0;i<2;i++){
      const restoreSeparately=async()=>{
        let last
        for(const rec of records) {
          last=await f.restore([rec])
          assert.ok(last.success,last.message)
        }
        return last
      }
      const result=v1?await f.transfer.importLibrary('root',{},false,true):
        separate || (i && (mode==='reserved DOI'||mode==='local DOI')) ? await restoreSeparately() : await f.restore(records)
      assert.ok(result.success,result.message)
      assert.equal(f.rows.size,3)
      const active=[...f.rows.values()].filter(r=>!r.deletedAt)
      if(mode==='reserved DOI'){
        for(const row of active)assert.deepEqual([...f.notes.values()].filter(n=>n.articleId===row.id).map(n=>n.content),
          [row.doi?'B':row.link||'NoLink'])
        assert.equal(active.filter(r=>r.doi==='10.1000/a').length,1)
        continue
      }
      assert.deepEqual(active.map(r=>r.link).sort(),['','A','B'])
      if(mode!=='unlinked')assert.equal(active.find(r=>r.link==='A').doi,'10.1000/a')
      for(const row of active)assert.deepEqual([...f.notes.values()].filter(n=>n.articleId===row.id).map(n=>n.content),[row.link||'NoLink'])
    }
  }
  for(const links of [['A','B',''],['A','','B'],['','A','B']]){
    for(const order of [links,links.map(s=>s==='A'?'B':s==='B'?'A':'')]){
      await scenario([{deletedAt:30,link:''}],order)
      await scenario([],order)
      await scenario([],order,true)
      if(mode==='reserved DOI'||mode==='local DOI')await scenario([],order,false,true)
    }
  }
})

for(const pin of [true,false])test('compare revision contents independently of stored size, pinned '+pin,async t=>{
  const {docs,restart,initial,original,b}=libraryFixture('revisionHistory',t)
  const f=fixture()
  f.db.store.executeSql=b.store.executeSql.bind(b.store)
  f.db.store.querySql=b.store.querySql.bind(b.store)
  f.add({doi:'10/history'})
  const row={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:original.length,
    promotionDigest:pin?sha(original):'',path:'local/main.pdf',clone(){return {...this}}}
  f.attachments.push(row)
  async function backup(bytes){
    const st=restart()
    f.files.set(row.path,bytes)
    f.storage.sha256File=(p,fresh)=>{docs.set(p,f.files.get(p));return st.sha256File(p,fresh)}
    f.storage.verifyPdfRevision=st.verifyPdfRevision
    f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
    return f.backup(true)
  }
  assert.equal((await backup(original)).attachments,1)
  assert.equal((await backup(initial.padEnd(original.length))).failed,1)
  assert.equal((await backup(initial)).failed,1)
  const edited=initial.replace('X','Y')
  assert.equal((await backup(edited)).attachments,1)
  assert.equal(row.promotionDigest,pin?sha(edited):'')
})

test('a PDF ending exactly at an earlier revision cannot supersede a confirmed backup across restarts',async t=>{
  const {docs,restart,initial,original,edited,b}=libraryFixture('revisionHistory',t)
  const f=fixture()
  f.db.store.executeSql=b.store.executeSql.bind(b.store)
  f.db.store.querySql=b.store.querySql.bind(b.store)
  f.add({doi:'10/history'})
  const row={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:original.length,
    promotionDigest:sha(original),path:'local/main.pdf',clone(){return {...this}}}
  f.attachments.push(row)
  function open(bytes){
    const st=restart()
    f.files.set(row.path,bytes)
    f.storage.sha256File=(p,fresh)=>{
      docs.set(p,f.files.get(p))
      return st.sha256File(p,fresh)
    }
    f.storage.verifyPdfRevision=st.verifyPdfRevision
    f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
  }
  open(initial)
  assert.equal((await f.backup(true)).failed,1)
  open(original)
  assert.equal((await f.backup(true)).attachments,1)
  for(const previous of [initial,initial+' '.repeat(5),initial.padEnd(original.length),initial.padEnd(original.length+23)]){
    open(previous)
    const result=await f.backup(true)
    assert.equal(result.failed,1)
    assert.equal(result.attachments,0)
    await assert.rejects(f.transfer.buildSingleItemArchiveJson(1,{}),/Unconfirmed PDF revision/)
    assert.equal(row.promotionDigest,sha(original))
    assert.equal(row.fileSize,original.length)
  }
  row.fileSize=edited.length
  open(initial)
  assert.equal((await f.backup(true)).failed,1)
  open(edited)
  assert.equal((await f.backup(true)).attachments,1)
  assert.equal(row.promotionDigest,sha(edited))
})

test('incremental PDF truncated during the last update cannot advance backup size or pin',async t=>{
  const {st,docs}=libraryFixture('storageMigration',t)
  const f=fixture(),original='%PDF-1.6\n'+'x'.repeat(320)+'\n%%EOF\n4 0 obj\n<< /Length 200 >>\nstream\n'+'y'.repeat(200)+'\nendstream\nendobj\n%%EOF\n'
  const local={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:original.length,
    path:'local/main.pdf',promotionDigest:sha(original),clone(){return {...this}}}
  f.add({doi:'10/incremental'})
  f.attachments.push(local)
  f.files.set(local.path,original.slice(0,-95))
  f.storage.hasPdfEnvelope=p=>{docs.set(p,f.files.get(p));return st.hasPdfEnvelope(p)}
  f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
  const backup=await f.backup(true)
  assert.equal(backup.failed,1)
  assert.equal(backup.attachments,0)
  assert.equal(local.fileSize,original.length)
  assert.equal(local.promotionDigest,sha(original))
  await assert.rejects(f.transfer.buildSingleItemArchiveJson(1,{}),/Incomplete PDF/)
})

for(const recorded of [254,721])test('verified pinned backup survives size-only sync and compensates on failure, '+recorded,async()=>{
  const f=fixture(), content='T'.repeat(480)
  f.add({doi:'10/repair'})
  const local={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:recorded,path:'local/main.pdf',
    promotionDigest:sha(content)}
  f.attachments.push(local)
  f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
  f.db.correctRepairedSize=(row,prev,next)=>{assert.equal(local.fileSize,prev);local.fileSize=next}
  f.storage.resolveAttachmentPath=a=>f.files.has(a.path)?a.path:''
  f.storage.ensureHexDirForImport=()=>'local'
  f.files.set('root/main.pdf',content)
  const record=item(f.make({doi:'10/repair'}),{attachments:[
    {attachment:{...local,fileSize:content.length},relativePath:'main.pdf',sha256:sha(content)}]})
  assert.equal((await f.restore([record],1,false)).success,false)
  assert.equal(local.fileSize,recorded)
  assert.ok(!f.files.has(local.path))
  assert.ok((await f.restore([record],1)).success)
  assert.equal(local.fileSize,content.length)
  assert.equal(f.files.get(local.path),content)
  assert.equal(f.attachments.length,1)
})

for (const strategy of ['ask', 'cloud']) {
  test('failed import restores overwritten fields and dependent data with ' + strategy, async () => {
    const f = fixture()
    f.state.pending = true
    f.state.strategy = strategy
    f.add({ doi: '10/x', title: 'old', filePath: 'old.pdf', hasPrimaryAttachment: true, readStatus: 2 })
    const original = f.rows.get(1).clone()
    if (strategy === 'cloud') f.state.reading = { articleId: 1, lastReadTime: 1 }
    const before = f.state.reading
    const result = await f.restore([item(f.make({
      doi: '10/x', title: 'new', dateModified: strategy === 'ask' ? 20 : 5
    }), { notes: [{ content: 'new' }], annotationsJson: '[{"id":"a"}]', readingState: { lastReadTime: 3 } })], 0, false)
    assert.equal(result.success, false)
    assert.match(result.message, /未完整写入/)
    assert.deepEqual([...f.rows.values()], [original])
    assert.equal(f.notes.size, 0)
    assert.equal(f.state.annotations, '[]')
    assert.deepEqual(f.state.reading, before)
  })
}

test('legacy deletion requires an independent identifier and ignores a row with blank year and author', async () => {
  const f = fixture()
  f.add({ year: 0, author: '' })
  f.add({ link: 'unique' })
  assert.equal((await f.restore([deletion()])).success, true)
  assert.equal(f.rows.get(2).deletedAt, 0)
  assert.equal((await f.restore([deletion({ link: 'unique' })])).success, true)
  assert.equal(f.rows.get(1).deletedAt, 0)
  assert.equal(f.rows.get(2).deletedAt, 0)
  assert.equal((await f.restore([deletion({ link: 'unique', author: 'A, B', year: 2020 })])).success, true)
  assert.equal(f.rows.get(2).deletedAt, 30)
})

test('first-author-only legacy key cannot delete a different coauthor; full keys retain both deletions', async () => {
  const f = fixture()
  f.add({ author: 'A, C' })
  assert.equal((await f.restore([deletion()])).success, true)
  assert.equal(f.rows.get(1).deletedAt, 0)
  f.add({ author: 'A, B' })
  assert.equal((await f.restore([deletion({ author: 'A, C', year: 2020 }),
    deletion({ author: 'A, B', year: 2020, deletedAt: 31 })])).success, true)
  assert.deepEqual([...f.rows.values()].map(row => row.deletedAt), [30, 31])
})

test('same title and first author cannot alias a second incoming article in the import cache', async () => {
  const f = fixture()
  f.db.findLiteratureItemIdByIdentity = incoming =>
    [...f.rows.values()].find(row => row.title === incoming.title && row.year === incoming.year &&
      row.author === incoming.author)?.id ?? 0
  const result = await f.restore([item(f.make({author:'A, B'})), item(f.make({author:'A, C'}))])
  assert.equal(result.success,true)
  assert.deepEqual([...f.rows.values()].map(row => row.author),['A, B','A, C'])
})

test('new tombstone fields survive a backup and a failed restore can undo a deletion', async () => {
  const f = fixture()
  f.add({ deletedAt: 30 })
  const result = await f.backup()
  assert.equal(result.success, true, result.message)
  const record = JSON.parse(f.state.output.split('\n')[1])
  assert.equal(record.tombstones[0].author, 'A, B')
  assert.equal(record.tombstones[0].year, 2020)
  f.rows.get(1).deletedAt = 0
  f.state.sync = false
  assert.equal((await f.restore([record])).success, false)
  assert.equal(f.rows.get(1).deletedAt, 0)
  f.state.sync = true
  assert.equal((await f.restore([record])).success, true)
  assert.equal(f.rows.get(1).deletedAt, 30)
})

test('ambiguous, newer, different DOI and conflicting full-author rows remain active', async () => {
  for (const [first, second, marker] of [
    [{}, {}, {}], [{ dateModified: 31 }, null, {}], [{ doi: '10/other' }, null, {}],
    [{}, null, { author: 'A, C', year: 2020 }], [{}, null, { link: 'different' }]
  ]) {
    const f = fixture()
    f.add(first)
    if (second) f.add(second)
    assert.equal((await f.restore([deletion({ author: 'A, B', year: 2020, ...marker })])).success, true)
    assert.ok([...f.rows.values()].every(row => !row.deletedAt))
  }
})

test('missing, checksum-mismatched or miscounted PDF never passes as a complete restore', async () => {
  for (const failure of ['missing', 'checksum', 'count']) {
    const f = fixture()
    if (failure !== 'missing') f.files.set('root/paper.pdf', failure === 'checksum' ? 'bad'.repeat(101) : 'pdf'.repeat(101))
    const record = item(f.make({}), { attachments: [{
      attachment: { id: 'abcd1234', fileName: 'paper.pdf' }, relativePath: 'paper.pdf', sha256: sha('pdf'.repeat(101))
    }] })
    const result = await f.restore([record], failure === 'count' ? 2 : 1)
    assert.equal(result.success, false)
    assert.match(result.message, failure === 'count' ? /附件计数/ : /附件缺失/)
    assert.equal(f.rows.size, 0)
    assert.equal(f.attachments.length, 0)
  }
})

test('valid attachment is verified and repeated import counts references, not new files', async () => {
  const f = fixture()
  f.files.set('root/paper.pdf', 'pdf'.repeat(101))
  const record = item(f.make({}), { attachments: [{
    attachment: { id: 'abcd1234', fileName: 'paper.pdf' }, relativePath: 'paper.pdf', sha256: sha('pdf'.repeat(101))
  }] })
  assert.equal((await f.restore([record], 1)).success, true)
  const replay = await f.restore([record], 1)
  assert.equal(replay.success, true, replay.message)
  assert.equal(replay.attachments, 0)
  assert.equal(f.attachments.length, 1)
})

test('metadata digest ignores export time, includes non-ASCII content and detects edits', async () => {
  const f = fixture()
  f.add({})
  const first = await f.backup()
  assert.equal(first.success, true, first.message)
  const [header, entry, end] = f.state.output.trim().split('\n').map(line=>JSON.parse(line))
  assert.equal(entry.item.item.dateAdded,1)
  header.exportedAt = 0
  entry.item.sourceId = entry.item.item.id = entry.item.item.dateAdded = 0
  const logical = [JSON.stringify(header),JSON.stringify(end),sha(JSON.stringify(entry.item))].join('\n')
  assert.equal(first.contentSha,sha(logical+'\n'))
  const replay = await f.replay()
  assert.equal(replay.success, true, replay.message)
  assert.equal(replay.contentSha, first.contentSha)
  f.state.now = 200
  assert.equal((await f.backup()).contentSha, first.contentSha)
  assert.match(f.state.output, /"exportedAt":200/)
  f.rows.get(1).title = '已修改'
  assert.notEqual((await f.backup()).contentSha, first.contentSha)
})

test('rollback never overwrites concurrent edits, even with identical dateModified', async () => {
  for (const incoming of [10, 20]) {
    const f = fixture()
    f.add({ title: 'original' })
    f.db.queryAttachmentsByItemId = () => {
      f.rows.get(1).title = 'local change while importing'
      return []
    }
    const result = await f.restore([item(f.make({ dateModified: incoming }))], 0, false)
    assert.equal(result.success, false)
    assert.equal(f.rows.get(1).title, 'local change while importing')
    assert.equal(f.rows.get(1).dateModified, incoming)
  }
})

test('edits after initial lookup prevent an obsolete merge even before rollback', async () => {
  const f = fixture()
  f.add({ title: 'original' })
  f.db.hasPendingCloudSyncEventForItem = () => {
    f.rows.get(1).title = 'user edit'
    return false
  }
  const result = await f.restore([item(f.make({ dateModified: 20 }))])
  assert.equal(result.success, false)
  assert.equal(f.rows.get(1).title, 'user edit')
})

test('feed, site and read-state writes commit together only after validation and external finalization', async () => {
  const records = [
    { recordType: 'feed', feed: { url: 'feed' } },
    { recordType: 'website', website: { url: 'website' } },
    { recordType: 'readstate', feedUrl: 'feed', addedKeys: ['a'], removedKeys: ['b'] }
  ]
  for (const mode of ['invalid', 'external', 'mid-write', 'ok']) {
    const f = fixture()
    f.state.sync = mode !== 'external'
    const writes = []
    let transactions = 0
    Object.assign(f.db.store, {
      beginTransaction() { transactions++ },
      rollBack() { writes.length = 0 },
      insert(table) { writes.push(table); return 1 }
    })
    f.db.queryAllFeeds = () => writes.includes('rss_feeds') ? [{ id: 2, url: 'feed' }] : []
    // Neither article has a disputed GUID in this transaction fixture.
    f.db.blocksBareRssGuidUnlocked = () => false
    f.db.queryArticleIdByKey = (id, key) => key === 'a' ? 9 : 10
    f.db.executeSqlUnlocked = (_, args) => {
      if (mode === 'mid-write' && args[1] === 10) throw Error('read status write failed')
      writes.push(args)
    }
    const result = await f.restore(records, mode === 'invalid' ? 1 : 0)
    assert.equal(result.success, mode === 'ok', result.message)
    assert.equal(transactions, ['ok', 'mid-write'].includes(mode) ? 1 : 0)
    assert.deepEqual(writes, mode === 'ok' ? ['rss_feeds', 'websites', [1, 9], [0, 10]] : [])
  }
})

test('annotations use independent revisions, including clear, stale replay and double encoding', async () => {
  const f = fixture()
  f.add({ dateModified: 1000 })
  const apply = async (annotationsJson, annotationsModifiedTime) => {
    const result = await f.restore([item(f.make({}), { annotationsJson, annotationsModifiedTime })])
    assert.equal(result.success, true, result.message)
  }
  await apply(JSON.stringify('[{"id":1}]'), undefined)
  assert.equal(f.state.annotations, '[{"id":1}]')
  await apply('[{"id":2}]', 20)
  assert.equal(f.state.annotations, '[{"id":2}]')
  await apply('[]', undefined)
  await apply('not json', 30)
  assert.equal(f.state.annotations, '[{"id":2}]')
  await apply(JSON.stringify('[]'), 40)
  await apply('[{"id":3}]', 30)
  await apply('[{"id":4}]', undefined)
  assert.equal(f.state.annotations, '[]')
  assert.equal(f.state.revision, 40)
  assert.equal((await f.backup()).success, true)
  const record = JSON.parse(f.state.output.split('\n')[1])
  assert.equal(record.item.annotationsModifiedTime, 40)
  assert.equal(record.item.annotationsJson, '[]')
})

test('unsent local annotations survive conflict unless cloud preference and newer revision agree', async () => {
  for (const strategy of ['ask', 'local', 'cloud']) {
    const f = fixture()
    f.add({})
    Object.assign(f.state, { annotations: '[{"id":1}]', revision: 10, strategy, pending: true })
    const incoming = item(f.make({ dateModified: 30 }), { annotationsJson: '[]', annotationsModifiedTime: 20 })
    assert.equal((await f.restore([incoming])).success, true)
    assert.equal(f.state.annotations, strategy === 'cloud' ? '[]' : '[{"id":1}]')
    if (strategy === 'ask') assert.deepEqual(await f.db.queryPdfAnnotationSnapshot(2), { annotationsJson: '[]', modifiedTime: 20 })
  }
})

test('legacy pending edits remain recoverable independent of parent modification order and DOI', async () => {
  for (const dateModified of [5, 40]) {
    const f = fixture()
    f.add({ dateModified: 30, doi: '10.1234/test' })
    Object.assign(f.state, { annotations: '[{"id":"local"}]', revision: 10 })
    f.db.hasPendingCloudSyncEventForItem = (id, operation) => id === 1 && (!operation || operation === 'metadata')
    const incoming = item(f.make({ dateModified, doi: '10.1234/test' }), { annotationsJson: '[]', annotationsModifiedTime: 20 })
    assert.equal((await f.restore([incoming])).success, true)
    assert.equal(f.state.annotations, '[]')
    assert.equal(f.rows.size, 2)
    const copy = f.rows.get(2)
    assert.equal(copy.doi, '')
    assert.match(copy.summary, /10\.1234\/test/)
    assert.equal(copy.dateModified, 30)
    assert.deepEqual(await f.db.queryPdfAnnotationSnapshot(2), { annotationsJson: '[{"id":"local"}]', modifiedTime: 10 })
    const exported = await f.backup()
    assert.deepEqual([...exported.annotationRevisions], [[2, 10], [1, 20]])
    assert.equal((await f.restore([incoming])).success, true)
    assert.equal(f.rows.size, 2)
  }
})

test('ask keeps metadata and annotations paired across replays of a different title at the same DOI', async () => {
  for (const parentPending of [true, false]) {
    const f = fixture()
    f.add({ doi: '10.1234/example', dateModified: 10, title: 'Local', summary: 'local' })
    Object.assign(f.state, { annotations: '[{"id":1}]', revision: 10, strategy: 'ask' })
    f.db.hasPendingCloudSyncEventForItem = (id, operation, parentOnly) =>
      id === 1 && (parentOnly ? parentPending : operation === 'annotation')
    const incoming = item(f.make({ doi: '10.1234/example', dateModified: 30, title: 'Remote', summary: 'remote' }),
      { annotationsJson: '[{"id":2}]', annotationsModifiedTime: 20 })
    for (let i = 0; i < 2; i++) {
      assert.equal((await f.restore([incoming])).success, true)
      assert.equal(f.rows.size, 2)
      assert.equal(f.rows.get(1).title, 'Local')
      assert.equal(f.rows.get(1).summary, 'local')
      assert.deepEqual(await f.db.queryPdfAnnotationSnapshot(1), { annotationsJson: '[{"id":1}]', modifiedTime: 21 })
      assert.equal(f.rows.get(1).dateModified, 31)
      assert.match(f.rows.get(2).title, /^Remote \(Conflict copy /)
      assert.match(f.rows.get(2).summary, /^remote\nDOI: 10.1234\/example$/)
      assert.deepEqual(await f.db.queryPdfAnnotationSnapshot(2), {annotationsJson: '[{"id":2}]', modifiedTime: 20})
    }
  }
})

test('a pending ZIP upload after metadata publication does not resurrect annotations as a conflict copy', async () => {
  for (const strategy of ['ask', 'local', 'cloud']) {
    const f = fixture()
    f.add({ dateModified: 10 })
    Object.assign(f.state, { annotations: '[{"id":1}]', revision: 10, strategy })
    f.db.hasPendingCloudSyncEventForItem = (id, operation, parentOnly) =>
      id === 1 && !parentOnly && (!operation || operation === 'create')
    const incoming = item(f.make({ dateModified: 30, summary: 'published' }),
      { annotationsJson: '[]', annotationsModifiedTime: 20 })
    assert.equal((await f.restore([incoming])).success, true)
    assert.equal(f.rows.size, 1)
    assert.equal(f.rows.get(1).summary, 'published')
    assert.deepEqual(await f.db.queryPdfAnnotationSnapshot(1), { annotationsJson: '[]', modifiedTime: 20 })
  }
})

test('reader migration during import retries only the exact legacy unwrapping', async () => {
  for (const edited of [false, true]) {
    const f = fixture()
    f.add({})
    Object.assign(f.state, { annotations: JSON.stringify('[{"id":1}]'), revision: 10 })
    const replace = f.db.replacePdfAnnotationSnapshot
    let once = false
    f.db.replacePdfAnnotationSnapshot = async (id, baseline, next) => {
      if (!once) {
        once = true
        await replace(id, baseline, { annotationsJson: edited ? '[{"id":3}]' : '[{"id":1}]', modifiedTime: 10 })
      }
      return replace(id, baseline, next)
    }
    const incoming = item(f.make({}), { annotationsJson: '[]', annotationsModifiedTime: 20 })
    assert.equal((await f.restore([incoming])).success, !edited)
    assert.equal(f.state.annotations, edited ? '[{"id":3}]' : '[]')
    assert.equal(f.state.revision, edited ? 10 : 20)
  }
})

test('a pending status or metadata change does not hide a newer annotation clear', async () => {
  for (const strategy of ['ask', 'local']) {
    for (const dateModified of [5, 40]) {
      const f = fixture()
      f.add({ dateModified: 30 })
      Object.assign(f.state, { annotations: '[{"id":1}]', revision: 10, strategy })
      f.db.hasPendingCloudSyncEventForItem = (id, operation) => id === 1 && operation !== 'annotation'
      const incoming = item(f.make({ dateModified }), { annotationsJson: '[]', annotationsModifiedTime: 20 })
      assert.equal((await f.restore([incoming])).success, true)
      assert.equal(f.state.annotations, '[]')
      assert.equal(f.state.revision, 20)
    }
  }
})

test('annotation rollback preserves the old revision or a newer reader edit', async () => {
  for (const edited of [true, false]) {
    const f = fixture()
    f.add({})
    Object.assign(f.state, { annotations: '[{"id":1}]', revision: 10 })
    f.db.queryAttachmentsByItemId = () => {
      if (edited) Object.assign(f.state, { annotations: '[{"id":3}]', revision: 30 })
      return []
    }
    const incoming = item(f.make({}), { annotationsJson: '[{"id":2}]', annotationsModifiedTime: 20 })
    assert.equal((await f.restore([incoming], 0, false)).success, false)
    assert.equal(f.state.annotations, edited ? '[{"id":3}]' : '[{"id":1}]')
    assert.equal(f.state.revision, edited ? 30 : 10)
  }
})

test('rollback leaves a position saved by the reader during import untouched', async () => {
  const f = fixture()
  f.add({})
  f.db.queryAttachmentsByItemId = () => {
    f.state.reading = { articleId: 1, lastReadTime: 33 }
    return []
  }
  const r = await f.restore([item(f.make({}), { readingState: { lastReadTime: 30 } })], 0, false)
  assert.equal(r.success, false)
  assert.equal(f.state.reading.lastReadTime, 33)
})

test('annotation read failures stay distinct from an empty library', async () => {
  const { DBHelper } = database()
  await assert.rejects(DBHelper.queryPdfAnnotationsJson(1), /not initialized/)
  DBHelper.store = {}
  DBHelper.safeQuery = () => { throw Error('storage unavailable') }
  await assert.rejects(DBHelper.queryPdfAnnotationsJson(1), /storage unavailable/)
  DBHelper.safeQuery = () => ({ goToNextRow: () => false, close() {} })
  assert.equal(await DBHelper.queryPdfAnnotationsJson(1), '[]')
})

test('a failed archive rolls back only the inserted snapshot, not edits after insert', async () => {
  for (const edited of [false,true]) {
    const f=fixture()
    const insert=f.db.insertLocalArticle
    f.db.insertLocalArticle=row=>{
      const id=insert(row)
      if (edited) f.rows.get(id).title='concurrent title'
      return id
    }
    let expected
    f.db.permanentlyDeleteLiteratureItem=(id,deletedAt,original)=>{
      expected=original
      if (JSON.stringify(f.rows.get(id))!==JSON.stringify(original)) return false
      return f.rows.delete(id)
    }
    const result=await f.restore([item(f.make({title:'original',dateAdded:0,dateModified:0}))],0,false)
    assert.equal(result.success,false)
    assert.equal(expected.title,'original')
    assert.equal(expected.id,1)
    assert.equal(f.rows.get(1)?.title,edited?'concurrent title':undefined)
  }
})

test('legacy tombstones cannot trash or suppress another article sharing a landing page', async () => {
  for (const fields of [{title:'Other'},{author:'C, D'},{author:'A, C'},{year:2019}]) {
    const f=fixture()
    f.add({link:'shared',...fields})
    const marker=deletion({link:'shared'})
    assert.equal((await f.restore([marker])).success,true)
    assert.equal(f.rows.get(1).deletedAt,0)
    const g=fixture()
    const incoming=g.make({link:'shared',...fields})
    assert.equal((await g.restore([marker,item(incoming)])).imported,1)
    assert.equal(g.rows.get(1).deletedAt,0)
  }
})

test('an edited new article retains its PDF when the archive end record is missing', async () => {
  const f=fixture()
  f.files.set('root/paper.pdf','pdf'.repeat(101))
  f.db.insertAttachment=a=>{
    f.attachments.push(a)
    Object.assign(f.rows.get(a.itemId),{hasPrimaryAttachment:true,title:'user edit'})
  }
  const incoming=item(f.make({}), {attachments:[{
    attachment:{id:'abcd1234',fileName:'paper.pdf'},relativePath:'paper.pdf',sha256:sha('pdf'.repeat(101))
  }]})
  assert.equal((await f.restore([incoming],1,false)).success,false)
  assert.equal(f.rows.get(1).title,'user edit')
  assert.equal(f.attachments[0].id,'abcd1234')
})

test('ambiguous import aborts and unwinds earlier records instead of manufacturing a third match', async () => {
  const f=fixture()
  f.add({})
  f.add({})
  f.db.findLiteratureItemIdByIdentity=(row,strict)=>{
    if (row.doi) return 0
    if (strict) throw new Error('multiple matches')
    return 0
  }
  for (let i=0;i<3;i++) {
    const result=await f.restore([item(f.make({doi:'10/new'})),item(f.make({}))])
    assert.equal(result.success,false)
    assert.match(result.message,/multiple matches/)
    assert.deepEqual([...f.rows.keys()],[1,2])
  }
})

test('duplicate DOI records with a primary PDF roll back only revisions made by this import', async () => {
  for(const edit of ['none','beforeMerge','afterMerge']) {
    const f=fixture()
    f.files.set('root/paper.pdf','pdf'.repeat(101))
    f.state.pending=true
    f.db.insertAttachment=a=>{
      f.attachments.push(a)
      const row=f.rows.get(a.itemId)
      row.hasPrimaryAttachment=true
      if(edit==='beforeMerge') row.title='local change'
    }
    const remove=f.db.deleteAttachment
    f.db.deleteAttachment=id=>{remove(id); f.rows.get(1).hasPrimaryAttachment=false}
    const update=f.db.updateLiteratureItemPreservingModified.bind(f.db)
    f.db.updateLiteratureItemPreservingModified=async(...args)=>{
      const result=await update(...args)
      if(edit==='afterMerge') f.rows.get(1).title='local change'
      return result
    }
    const pdf={attachment:{id:'abcd1234',fileName:'paper.pdf'},relativePath:'paper.pdf',sha256:sha('pdf'.repeat(101))}
    const result=await f.restore([item(f.make({doi:'10/a',title:'first'}),{attachments:[pdf]}),
      item(f.make({doi:'10/a',title:'revised',dateModified:20}))],1,false)
    assert.equal(result.success,false)
    if(edit==='none') {
      assert.equal(f.rows.size,0,result.message)
      assert.equal(f.attachments.length,0)
    } else {
      assert.equal(f.rows.get(1).title,'local change')
      assert.equal(f.attachments.length,1)
    }
  }
})

test('new item rollback verifies ownership before touching files, including late edits and cleanup failure',async()=>{
  for(const mode of ['edited','failed','clean']){
    const f=fixture()
    f.files.set('root/paper.pdf','pdf'.repeat(101))
    const pdf={attachment:{id:'abcd1234',fileName:'paper.pdf'},relativePath:'paper.pdf',sha256:sha('pdf'.repeat(101))}
    const remove=f.db.permanentlyDeleteLiteratureItem
    f.db.permanentlyDeleteLiteratureItem=(id,...args)=>{
      if(mode==='edited') f.rows.get(id).title='user edit'
      return remove(id,...args)
    }
    let cleanups=0
    f.storage.deleteAttachmentFiles=()=>{cleanups++;return mode!=='failed'}
    const result=await f.restore([item(f.make({doi:'10/test'}),{attachments:[pdf]})],1,false)
    assert.equal(result.success,false)
    assert.equal(cleanups,mode==='edited'?0:1)
    assert.equal(f.attachments.length,mode==='clean'?0:1)
    assert.equal(f.rows.size,mode==='clean'?0:1)
    if(mode==='edited')assert.equal(f.rows.get(1).title,'user edit')
  }
})

test('full backup and restore keep both read and explicit unread timestamps on the wire',async()=>{
  const f=fixture()
  f.db.queryAllFeeds=()=>[{id:7,url:'feed'}]
  f.db.exportReadState=(id,record,since)=>{
    assert.deepEqual([id,since],[7,0])
    Object.assign(record,{addedKeys:['a'],addedAt:[11],removedKeys:['b'],removedAt:[22]})
  }
  assert.equal((await f.backup()).success,true)
  let replayed
  f.db.commitArchiveSubscriptions=(feeds,sites,states)=>{replayed=states}
  assert.equal((await f.replay()).success,true)
  assert.equal(replayed.length,1)
  const {feedUrl,addedKeys,removedKeys,addedAt,removedAt}=replayed[0]
  assert.deepEqual({feedUrl,addedKeys,removedKeys,addedAt,removedAt},
    {feedUrl:'feed',addedKeys:['a'],removedKeys:['b'],addedAt:[11],removedAt:[22]})
})

test('archive export finishes at a zero-date cursor and rejects repeated pages',async()=>{
  for (const repeat of [false,true]) {
    const f=fixture()
    f.add({dateAdded:0})
    let reads=0
    f.db.queryLiteratureItemsKeysetPage=(date,id)=>{
      assert.ok(++reads<4,'page loop')
      return id===0 || repeat ? [f.rows.get(1)] : []
    }
    const output=await f.backup()
    assert.equal(output.success,!repeat)
    assert.equal(reads,2)
    if(repeat)assert.match(output.message,/Invalid export cursor/)
    else assert.equal(JSON.parse(f.state.output.trim().split('\n').at(-1)).itemCount,1)
  }
})

test('failed restore cannot erase a note edited after insertion on either an existing or a new article',async()=>{
  for (const existing of [true,false]) {
    const f=fixture()
    if(existing) f.add({doi:'10/x',title:'old'})
    const insert=f.db.insertNote
    f.db.insertNote=(...args)=>{
      const id=insert(...args)
      f.notes.get(id).content='user edit'
      return id
    }
    const result=await f.restore([item(f.make({doi:'10/x',title:'new',dateModified:20}),
      {notes:[{content:'from archive'}]})],0,false)
    assert.equal(result.success,false)
    assert.equal(f.rows.size,1)
    assert.equal(f.notes.get(7).content,'user edit')
  }
})

test('legacy local annotations survive backup and restore without accepting invalid remote anchors',async()=>{
  const a=fixture(), b=fixture()
  a.add({doi:'10/legacy'})
  const raw=JSON.stringify([{id:1,type:'area',page:1,x:1.04,y:0.5,w:0.1,h:0.1},
    {id:'note',type:'note',page:1,x:1,y:0.5,color:'red'}])
  Object.assign(a.state,{annotations:raw,revision:15})
  assert.ok((await a.backup(true)).success)
  assert.equal(a.state.annotations,raw)
  b.state.output=a.state.output
  const result=await b.replay(false)
  assert.ok(result.success,result.message)
  const current=b.state.annotations
  const decoded=JSON.parse(current)
  assert.equal(decoded.length,2)
  assert.ok(decoded.every(mark=>mark.x<1))
  const incoming=item(b.make({doi:'10/legacy'}),{
    annotationsJson:JSON.stringify([{id:1,type:'note',page:1,x:1,y:0.4}]),annotationsModifiedTime:30})
  assert.ok((await b.restore([incoming])).success)
  assert.equal(b.state.annotations,current)
  assert.equal(b.state.revision,15)
})

test('malformed annotation elements cannot replace a valid annotation revision',async()=>{
  const f=fixture()
  f.add({doi:'10/x'})
  Object.assign(f.state,{annotations:'[{"id":"kept"}]',revision:5})
  for(const annotationsJson of ['[null]','[{}]','[{"id":"a"},{"id":"a"}]','[{"id":"a","position":{"rects":[null]}}]',
    '[{"id":"a","points":[null]}]','[{"id":"bad","type":"textHighlight","page":1,"rects":[{}]}]']) {
    await f.restore([item(f.make({doi:'10/x'}),{annotationsJson,annotationsModifiedTime:30})])
    assert.equal(f.state.annotations,'[{"id":"kept"}]')
    assert.equal(f.state.revision,5)
  }
})

test('an acknowledged conflict keeps both versions through two complete round trips', async () => {
  const a = fixture(), b = fixture()
  const doi = '10.1234/roundtrip'
  a.add({doi, title: 'A', dateModified:10})
  b.add({doi, title: 'B', dateModified:30})
  Object.assign(a.state, {annotations:'[{"id":"A"}]', revision:10, pending:true})
  Object.assign(b.state, {annotations:'[{"id":"B"}]', revision:20})
  async function publish(sender, receiver) {
    assert.equal((await sender.backup()).success, true)
    sender.state.pending = false
    receiver.state.output = sender.state.output
    assert.equal((await receiver.replay()).success, true)
    assert.equal(receiver.rows.size, 2)
    assert.equal(receiver.rows.get(1).title, 'A')
    assert.equal(receiver.state.annotations, '[{"id":"A"}]')
    assert.match(receiver.rows.get(2).title, /^B \(Conflict copy /)
    assert.equal((await receiver.db.queryPdfAnnotationSnapshot(2)).annotationsJson, '[{"id":"B"}]')
  }
  for (let i=0; i<2; i++) {
    await publish(b,a)
    await publish(a,b)
  }
})

test('simultaneous annotation timestamps with differing content keep a remote copy', async () => {
  const f=fixture()
  f.add({doi:'10/tie', title:'A', dateModified:10})
  Object.assign(f.state,{annotations:'[{"id":"A"}]',revision:20,pending:true})
  const incoming=item(f.make({doi:'10/tie',title:'B',dateModified:10}),
    {annotationsJson:'[{"id":"B"}]',annotationsModifiedTime:20})
  for(let i=0;i<2;i++) {
    assert.equal((await f.restore([incoming])).success,true)
    assert.equal(f.rows.size,2)
    assert.equal(f.rows.get(1).title,'A')
    assert.equal(f.state.annotations,'[{"id":"A"}]')
    assert.equal(f.state.revision,21)
    assert.equal((await f.db.queryPdfAnnotationSnapshot(2)).annotationsJson,'[{"id":"B"}]')
  }
})

test('failed archive import rolls back both conflict resolution revisions', async () => {
  const f=fixture()
  f.add({doi:'10/1', title:'A', dateModified:10})
  Object.assign(f.state,{annotations:'[{"id":"A"}]', revision:10, pending:true})
  const result=await f.restore([item(f.make({doi:'10/1',title:'B',dateModified:30}),
    {annotationsJson:'[{"id":"B"}]', annotationsModifiedTime:20})],0,false)
  assert.equal(result.success,false)
  assert.equal(f.rows.size,1)
  assert.equal(f.rows.get(1).dateModified,10)
  assert.equal(f.state.revision,10)
  assert.equal(f.state.annotations,'[{"id":"A"}]')
})

test('a local annotation alone does not block newer remote metadata', async () => {
  for (const strategy of ['ask','cloud','local']) {
    const f=fixture()
    f.add({doi:'10/1', title:'A', dateModified:10})
    Object.assign(f.state,{annotations:'[{"id":"A"}]', revision:30, strategy})
    f.db.hasPendingCloudSyncEventForItem=(id,op,parent)=>id===1&&!parent&&op==='annotation'
    const result=await f.restore([item(f.make({doi:'10/1',title:'B',dateModified:20}),
      {annotationsJson:'[]', annotationsModifiedTime:10})])
    assert.equal(result.success,true)
    assert.equal(f.rows.size,1)
    assert.equal(f.rows.get(1).title,'B')
    assert.equal(f.state.annotations,'[{"id":"A"}]')
  }
})

function archiveCitationFixture(t,files){
  const f=fixture(files),{db,DBHelper:b}=libraryFixture('fixture',t)
  db.exec(database().SQL_CREATE_CLOUD_SYNC_OBJECTS_TABLE)
  const fields=['id','title','link','year','author','deletedAt','dateAdded','dateModified','doi','publication','volume','issue','pages','publisher','conference','summary','itemType','keywords','readStatus','isStarred','filePath']
  const add=db.prepare('INSERT INTO local_articles('+fields.join(',')+') VALUES('+fields.map(()=>'?').join(',')+')')
  const refresh=()=>{
    db.exec('DELETE FROM local_articles')
    for(const row of f.rows.values())add.run(...fields.map(k=>k==='isStarred'?Number(!!row[k]):row[k]??''))
  }
  f.db.findLiteratureItemIdByIdentity=(...args)=>{
    refresh()
    return b.findLiteratureItemIdByIdentity(...args)
  }
  const execute=f.db.store.executeSql
  f.db.store.executeSql=(sql,args)=>{
    if(sql.includes('item_sync_keys'))refresh()
    return /citeora_app_metadata|item_sync_keys/.test(sql)?db.prepare(sql).run(...args):execute(sql,args)
  }
  f.db.itemSyncOrigin=id=>b.itemSyncOrigin(id)
  f.db.hasArtifactScope=id=>b.hasArtifactScope(id)
  f.db.artifactCollisions=id=>b.artifactCollisions(id)
  f.db.artifactAddressConflict=(...args)=>b.artifactAddressConflict(...args)
  f.db.archiveHint=key=>b.archiveHint(key)
  f.db.legacyReceiptValues=prefix=>b.legacyReceiptValues(prefix)
  f.db.retainedDeletionBases=row=>b.retainedDeletionBases(row)
  f.db.rememberArtifactCollision=(...args)=>{refresh();return b.rememberArtifactCollision(...args)}
  f.db.hasLocalItemHistory=id=>b.hasLocalItemHistory(id)
  f.db.hasArticleChat=id=>b.hasArticleChat(id)
  f.db.reserveArtifactScope=id=>{refresh();return b.reserveArtifactScope(id)}
  f.db.itemSyncAliases=id=>b.itemSyncAliases(id)
  f.db.priorSparseAddresses=id=>b.priorSparseAddresses(id)
  f.db.rememberSparseStart=(id,address)=>{refresh();return b.rememberSparseStart(id,address)}
  f.db.citationPeers=(...args)=>{refresh();return b.citationPeers(...args)}
  f.db.itemBySyncOrigin=key=>b.itemBySyncOrigin(key)
  return {f,b}
}

for(const purge of [false,true])test('same URL citations keep independent deletion clocks, purged '+purge,async t=>{
  const {f,b}=archiveCitationFixture(t)
  const first=f.make({link:'https://journal.test/issue',publication:'Journal',pages:'421'})
  const other={...first,pages:'999'}
  assert.ok((await f.restore([item(first),item(other)])).success)
  assert.equal(f.rows.size,2)
  assert.notEqual(f.transfer.publicItemIdentity(first),f.transfer.publicItemIdentity(other))
  const removed=f.rows.get(2)
  removed.dateModified=removed.deletedAt=300
  if(purge){
    await b.retainDeletionUnlocked(removed)
    f.rows.delete(2)
    f.db.queryRemoteDeletes=()=>b.queryRemoteDeletes()
  }
  for(const initial of [[],[first],[first,other]]){
    const receiver=archiveCitationFixture(t).f
    for(const row of initial)receiver.add(row)
    await publishBetween(f,receiver)
    assert.deepEqual([...receiver.rows.values()].filter(r=>!r.deletedAt).map(r=>r.pages),['421'])
    if(initial.length===2)assert.equal(receiver.rows.get(2).deletedAt,300)
  }
})

test('a synced citation survives issue changes and transmits trash and purge without deleting siblings',async t=>{
  for(const [prior,pages] of [['','421'],['421',''],['420','421']])for(const purge of [true,false]){
    const {f:sender,b}=archiveCitationFixture(t),receiver=archiveCitationFixture(t).f
    const work={link:'https://journal.test/issue',publication:'Journal',pages:prior,dateModified:100}
    sender.add(work)
    await publishBetween(sender,receiver)
    const previous=sender.state.output
    const origin=await b.itemSyncOrigin(1)
    assert.ok(b.validItemOrigin(origin))
    assert.equal(await receiver.db.itemBySyncOrigin(origin),1)
    receiver.add({...work,pages:'999'})
    Object.assign(sender.rows.get(1),{dateModified:200,deletedAt:200,pages})
    if(purge){
      await b.retainDeletionUnlocked(sender.rows.get(1))
      sender.rows.delete(1)
      sender.db.queryRemoteDeletes=()=>b.queryRemoteDeletes()
    }
    await publishBetween(sender,receiver)
    assert.equal(receiver.rows.get(1).deletedAt,200)
    assert.equal(receiver.rows.get(2).deletedAt,0)
    const empty=archiveCitationFixture(t).f
    await publishBetween(sender,empty)
    empty.state.output=previous
    assert.ok((await empty.replay()).success)
    assert.equal(empty.rows.size,0)
  }
})

test('independent first exports retain both origins after matching, including delayed archives and reverse deletion',async t=>{
  for(const reverse of [true,false]){
    const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f
    for(const f of [a,b]){
      f.add({link:'https://journal.test/independent',publication:'Journal',pages:'420',dateModified:100})
      assert.ok((await f.backup()).success)
    }
    const first=await a.db.itemSyncOrigin(1),second=await b.db.itemSyncOrigin(1)
    assert.notEqual(first,second)
    const delayed=b.state.output
    await publishBetween(a,b)
    assert.equal(await b.db.itemBySyncOrigin(first),1)
    assert.equal(await b.db.itemBySyncOrigin(second),1)
    const [sender,peer]=reverse?[b,a]:[a,b]
    Object.assign(sender.rows.get(1),{dateModified:200,deletedAt:200,pages:'421'})
    await publishBetween(sender,peer)
    assert.equal(peer.rows.get(1).deletedAt,200)
    b.state.output=delayed
    assert.ok((await b.replay()).success)
    assert.equal(b.rows.size,1)
    assert.equal(b.rows.get(1).deletedAt,200)
  }
})

test('a third replica follows an adopted archive origin after a citation correction, relay and purge',async t=>{
  for(const mode of ['trash','purge','relay']){
    const a=archiveCitationFixture(t).f,{f:b,b:db}=archiveCitationFixture(t),c=archiveCitationFixture(t).f
    const work={link:'https://journal.test/relay',pages:'1',dateModified:100}
    a.add(work);b.add(work)
    await publishBetween(b,c)
    const prior=await b.db.itemSyncOrigin(1)
    await publishBetween(a,b)
    assert.notEqual(await b.db.itemSyncOrigin(1),prior)
    let sender=b
    if(mode==='relay'){
      sender=archiveCitationFixture(t).f
      await publishBetween(b,sender)
      assert.equal(await sender.db.itemBySyncOrigin(prior),1)
    }
    Object.assign(sender.rows.get(1),{dateModified:150,pages:'2',deletedAt:200})
    if(mode==='purge'){
      await db.retainDeletionUnlocked(sender.rows.get(1))
      sender.rows.delete(1)
      sender.db.queryRemoteDeletes=()=>db.queryRemoteDeletes()
    }
    await publishBetween(sender,c)
    assert.equal(c.rows.get(1).deletedAt,200,mode)
    assert.equal(c.rows.size,1)
  }
})

test('a corrected deletion sharing a live citation spares its sibling on fresh, synced and relaying devices',async t=>{
  for(const synced of [true,false]){
    const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f,c=archiveCitationFixture(t).f
    for(const pages of ['1','2'])a.add({link:'https://journal.test/collision',pages,dateModified:55})
    if(synced)await publishBetween(a,b)
    Object.assign(a.rows.get(1),{pages:'2',dateModified:100,deletedAt:120})
    await publishBetween(a,b)
    await publishBetween(a,b)
    await publishBetween(b,c)
    for(const peer of [b,c]){
      const active=[...peer.rows.values()].filter(r=>!r.deletedAt)
      assert.equal(active.length,1)
      assert.equal(active[0].pages,'2')
      assert.equal(await peer.db.itemBySyncOrigin(await a.db.itemSyncOrigin(2)),active[0].id)
    }
    if(synced)assert.equal([...b.rows.values()].filter(r=>r.deletedAt===120).length,1)
  }
})

test('sparse edits follow a committed origin and prior PDF packages require that same owner',async t=>{
  for(const changes of [{summary:'revised'},{summary:''},{itemType:'book'},{summary:'new',pages:'22'}]){
    const a=archiveCitationFixture(t).f,{f:b,b:db}=archiveCitationFixture(t)
    a.add({link:'https://journal.test/sparse',author:'',year:0,summary:'first',dateModified:100})
    await publishBetween(a,b)
    const old={...a.rows.get(1)},address=a.transfer.publicItemIdentity(old)
    const origin=await a.db.itemSyncOrigin(1)
    Object.assign(a.rows.get(1),changes,{dateModified:200})
    await publishBetween(a,b)
    assert.equal(b.rows.size,1)
    const row=b.rows.get(1),key=b.transfer.publicItemIdentity(row)
    for(const [name,value] of Object.entries(changes))assert.equal(row[name],value)
    assert.ok((await db.priorSparseAddresses(1)).includes(address))
    for(const valid of [false,true]){
      const record={...item(old,{attachments:[{id:'xx'}]}),origin:valid?origin:require('node:crypto').randomUUID()}
      const lines=[{recordType:'header',kind:'citeora-library',schemaVersion:2},record,
        {recordType:'end',itemCount:1,attachmentCount:1}]
      b.transfer.readJsonlRecords=async (_,fn)=>{for(const [i,line] of lines.entries())await fn(JSON.stringify(line),i+1)}
      assert.equal(!!await b.transfer.readItemPackage('root',key,{},row),valid)
      assert.equal(await b.transfer.matchesPriorMetadata(JSON.stringify(record),key,row),valid)
    }
  }
})

async function restoreFullArchive(sender,receiver){
  const sent=await sender.backup(true)
  assert.ok(sent.success,sent.message)
  const lines=sender.state.output.trim().split('\n')
  receiver.transfer.readJsonlRecords=async (_,handle)=>{
    for(const [i,line] of lines.entries())await handle(line,i+1)
  }
  const restored=await receiver.transfer.importJsonlArchive('library.jsonl','root',{},false,true)
  assert.ok(restored.success,restored.message)
}

for(const mode of ['backup','only deleted owner','detached clock','purged before sync','previously synced']){
  test('a live sibling survives a matching deletion and repeated restore with '+mode,async t=>{
    const {f:a,b:db}=archiveCitationFixture(t),b=archiveCitationFixture(t).f
    const work={link:'https://journal.test/independent-clocks',dateModified:55,pages:'1'}
    a.add(work)
    if(mode==='only deleted owner'){
      await publishBetween(a,b)
      b.rows.get(1).pages='2'
    }
    if(mode==='previously synced'){
      a.add({...work,pages:'2'})
      await publishBetween(a,b)
    }
    Object.assign(a.rows.get(1),{dateModified:100,pages:'2',deletedAt:120})
    if(mode==='detached clock')await publishBetween(a,b)
    if(mode!=='previously synced')a.add({...work,pages:'2'})
    if(mode==='purged before sync'){
      await db.retainDeletionUnlocked(a.rows.get(1))
      a.rows.delete(1)
      a.db.queryRemoteDeletes=keys=>db.queryRemoteDeletes(keys)
    }
    await a.db.insertNote(2,'survivor',51,51,'note')
    for(let i=0;i<2;i++){
      if(mode==='backup'||mode==='previously synced')await restoreFullArchive(a,b)
      else await publishBetween(a,b)
      const live=[...b.rows.values()].filter(r=>!r.deletedAt)
      assert.equal(live.length,1)
      assert.equal(live[0].pages,'2')
      assert.equal(await b.db.itemBySyncOrigin(await a.db.itemSyncOrigin(2)),live[0].id)
      assert.deepEqual([...b.notes.values()].map(n=>[n.articleId,n.content]),[[live[0].id,'survivor']])
      if(mode==='only deleted owner'||mode==='previously synced'){
        assert.equal([...b.rows.values()].find(r=>r.deletedAt)?.deletedAt,120)
      }
    }
  })
}

test('two converging citations retain separate children and independent deletion clocks',async t=>{
  for(const full of [false,true]){
    const send=full?restoreFullArchive:publishBetween
    const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f,c=archiveCitationFixture(t).f
    for(const pages of ['1','2']){
      a.add({link:'https://journal.test/coincide',pages,dateModified:55})
      await a.db.insertNote(Number(pages),'note '+pages,50,50,'note')
    }
    await send(a,b)
    Object.assign(a.rows.get(1),{pages:'2',dateModified:100})
    await send(a,c)
    await send(a,c)
    assert.equal(c.rows.size,2)
    for(const id of [1,2]){
      const owner=await c.db.itemBySyncOrigin(await a.db.itemSyncOrigin(id))
      assert.equal([...c.notes.values()].find(n=>n.content==='note '+id).articleId,owner)
      a.rows.get(id).deletedAt=110+id
    }
    await send(a,b)
    await send(a,c)
    for(const peer of [b,c])for(const id of [1,2]){
      const owner=await peer.db.itemBySyncOrigin(await a.db.itemSyncOrigin(id))
      assert.equal(peer.rows.get(owner).deletedAt,110+id)
    }
  }
})

test('a relay keeps the deleted peer aliases after applying a clock to another page range',async t=>{
  const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f,c=archiveCitationFixture(t).f
  for(const f of [a,b])f.add({pages:'1',dateModified:55})
  await publishBetween(b,c)
  await publishBetween(a,b)
  Object.assign(a.rows.get(1),{pages:'3',dateModified:80})
  Object.assign(b.rows.get(1),{pages:'2',dateModified:100,deletedAt:120})
  await publishBetween(b,a)
  await publishBetween(a,c)
  assert.equal(c.rows.size,1)
  assert.equal(c.rows.get(1).deletedAt,120)
})

test('sparse metadata uses the original PDF address across edits and deletion requires the known origin',async t=>{
  for(const purge of [false,true]){
    const {f:a,b:db}=archiveCitationFixture(t),{f:b,b:peer}=archiveCitationFixture(t),c=archiveCitationFixture(t).f
    const work={link:'https://journal.test/sparse',author:'',year:0,summary:'first',dateModified:55}
    a.add(work)
    await restoreFullArchive(a,b)
    const initial=a.transfer.publicItemIdentity(a.rows.get(1))
    for(let i=1;i<=3;i++){
      Object.assign(a.rows.get(1),{summary:'edit'+i,dateModified:55+i})
      await restoreFullArchive(a,b)
      assert.equal(b.rows.size,1)
      assert.equal(b.rows.get(1).summary,'edit'+i)
      assert.ok((await peer.priorSparseAddresses(1)).includes(initial))
    }
    c.add({...work,summary:'edit3'})
    a.rows.get(1).deletedAt=120
    if(purge){
      await db.retainDeletionUnlocked(a.rows.get(1))
      a.rows.delete(1)
      a.db.queryRemoteDeletes=keys=>db.queryRemoteDeletes(keys)
    }
    await publishBetween(a,b)
    await publishBetween(a,c)
    assert.equal(b.rows.get(1).deletedAt,120)
    assert.equal(c.rows.get(1).deletedAt,0)
  }
})

test('a later sparse restoration retires its detached clock in the same import',async t=>{
  const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f
  a.add({link:'https://journal.test/revive',author:'',year:0,summary:'first',dateModified:55,deletedAt:80})
  await publishBetween(a,b)
  assert.equal(b.db.queryRemoteDeletes().length,1)
  Object.assign(a.rows.get(1),{dateModified:100,deletedAt:0})
  await publishBetween(a,b)
  assert.equal(b.rows.get(1).deletedAt,0)
  assert.equal(b.db.queryRemoteDeletes().length,0)
})

test('issue corrections follow a committed origin only inside the same full authors and URL',async t=>{
  const sender=archiveCitationFixture(t).f,receiver=archiveCitationFixture(t).f
  sender.add({link:'https://journal.test/issue',pages:'420',dateModified:100})
  await publishBetween(sender,receiver)
  Object.assign(sender.rows.get(1),{pages:'421',dateModified:150})
  await publishBetween(sender,receiver)
  assert.equal(receiver.rows.size,1)
  assert.equal(receiver.rows.get(1).pages,'421')
  Object.assign(sender.rows.get(1),{author:'A, C',deletedAt:200})
  await publishBetween(sender,receiver)
  assert.equal(receiver.rows.get(1).deletedAt,0)
})

test('sparse article types and abstracts stay separate in imports and cloud attachment checks',async t=>{
  for(const changes of [{itemType:'book'},{summary:''},{summary:'another'},{itemType:'book',summary:'another'}]){
    const {f}=archiveCitationFixture(t)
    const a=f.make({link:'https://journal.test/issue',itemType:'journalArticle',summary:'first',author:'',year:0,
      dateModified:0,dateAdded:0})
    const b={...a,...changes}
    const record=(work,content)=>item(work,{notes:[{type:'note',content,dateAdded:1,dateModified:1}]})
    for(let i=0;i<2;i++)assert.ok((await f.restore([record(a,'a'),record(b,'b')])).success)
    assert.equal(f.rows.size,2)
    assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[1,2])
    const key=f.transfer.publicItemIdentity(f.rows.get(2))
    assert.equal(key,f.transfer.publicItemIdentity(b))
    assert.notEqual(key,f.transfer.publicItemIdentity(a))
    const lines=[{recordType:'header',kind:'citeora-library',schemaVersion:2},
      item(a,{attachments:[{id:'xx'}]}),{recordType:'end',itemCount:1,attachmentCount:1}]
    f.transfer.readJsonlRecords=async (_,fn)=>{for(const [i,line] of lines.entries())await fn(JSON.stringify(line),i+1)}
    const result={}
    assert.equal(await f.transfer.readItemPackage('root',key,result,f.rows.get(2)),null)
    assert.equal(result.zipIdentityMismatch,true)
  }
})

test('partially populated old citations require a unique local owner for metadata and ZIP recovery',async t=>{
  for(const initial of [{},{publication:'Journal'},{author:'',publication:'Journal'},{year:0}]){
    const {f}=archiveCitationFixture(t)
    const old=f.make({link:'https://journal.test/issue',...initial})
    const current={...old,id:1,pages:'421',publication:'Journal'}
    f.add(current)
    const key=f.transfer.publicItemIdentity(current)
    const lines=[{recordType:'header',kind:'citeora-library',schemaVersion:2},
      item(old,{attachments:[{id:'xx'}]}),{recordType:'end',itemCount:1,attachmentCount:1}]
    f.transfer.readJsonlRecords=async (_,fn)=>{for(const [i,line] of lines.entries())await fn(JSON.stringify(line),i+1)}
    for(const unique of [true,false]){
      if(!unique)f.add({...current,pages:'999'})
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(lines[1]),key,current),unique)
      assert.equal(!!await f.transfer.readItemPackage('root',key,{},current),unique)
    }
  }
})

test('retired links prioritize the original revision over a new occupant without stealing sparse works',async t=>{
  for(const enriched of [true,false])for(const sparse of [false,true]){
    const {f}=archiveCitationFixture(t)
    const first=f.make({link:'https://journal.test/issue',doi:'10.1000/a',dateModified:100,publication:'Journal',pages:'421'})
    if(!enriched)first.summary='original'
    const weak=f.make({link:first.link,doi:'',dateModified:50,summary:'original'})
    if(sparse)for(const k of ['author','year','dateAdded','dateModified'])delete weak[k]
    const note=(row,content)=>item(row,{notes:[{type:'note',content,dateAdded:8,dateModified:8}]})
    for(const record of [item(first),note(weak,'initial'),item({...first,link:first.link+'/new',dateModified:110})])
      assert.ok((await f.restore([record])).success)
    if(!enriched)assert.equal(f.rows.get(1).link,first.link+'/new')
    const other=sparse?{...weak,itemType:'book',summary:'unrelated'}:
      {...weak,publication:'Other',pages:'999',dateModified:90,summary:'unrelated'}
    assert.ok((await f.restore([note(other,'different')])).success)
    assert.ok((await f.restore([note(weak,'initial')])).success)
    assert.equal(f.rows.size,2)
    assert.deepEqual([...f.notes.values()].map(n=>[n.articleId,n.content]),[[1,'initial'],[2,'different']])
  }
})

test('a late independent snapshot cannot revive a detached deletion before the alias relay arrives',async t=>{
  const a=archiveCitationFixture(t).f,{f:b,b:db}=archiveCitationFixture(t),c=archiveCitationFixture(t).f
  b.db.queryRemoteDeletes=k=>db.queryRemoteDeletes(k)
  b.db.rememberRemoteDeletesUnlocked=k=>db.rememberRemoteDeletesUnlocked(k)
  for(const f of [a,c])f.add({link:'https://test.com',pages:'1',dateModified:55})
  assert.ok((await c.backup()).success)
  const delayed=c.state.output
  await publishBetween(a,c)
  a.rows.get(1).deletedAt=120
  await publishBetween(a,b)
  b.state.output=delayed
  assert.ok((await b.replay()).success)
  assert.equal(b.rows.size,0)
  assert.equal(JSON.parse((await db.queryRemoteDeletes())[0]).deletedAt,120)
  await publishBetween(c,b)
  await publishBetween(a,b)
  assert.equal(b.rows.size,0)
  // A v7 receiver may already have admitted the old copy before upgrading.
  const keys=[],old=JSON.parse((await db.queryRemoteDeletes(keys))[0])
  old.originOnly=true
  await db.rememberRemoteDeletesUnlocked(new Map([[keys[0],JSON.stringify(old)]]))
  b.state.output=delayed
  assert.ok((await b.replay()).success)
  assert.equal(b.rows.get(1).deletedAt,0)
  await publishBetween(c,b)
  assert.equal(b.rows.get(1).deletedAt,120)
  assert.equal((await db.queryRemoteDeletes()).length,0)
})

test('matching independent copies are used once when two live citations converge',async t=>{
  for(const count of [1,2]){
    const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f
    const work={link:'https://test.com',pages:'2',dateModified:55}
    for(let i=0;i<count;i++)b.add(work)
    a.add(work);a.add(work)
    await publishBetween(a,b)
    await publishBetween(a,b)
    assert.equal(b.rows.size,2)
    const ids=await Promise.all([1,2].map(async id=>b.db.itemBySyncOrigin(await a.db.itemSyncOrigin(id))))
    assert.deepEqual(ids.sort(),[1,2])
  }
})

test('independent articles with local context are not assigned to a random identical sibling',async t=>{
  const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f
  const work={link:'https://test.com',pages:'1',dateModified:55}
  a.add(work);a.add(work)
  b.add({...work,isStarred:true})
  b.add(work)
  await b.db.insertNote(2,'my annotation',50,50,'note')
  await publishBetween(a,b)
  await publishBetween(a,b)
  assert.equal(b.rows.size,4)
  assert.equal(b.rows.get(1).isStarred,true)
  assert.equal([...b.notes.values()][0].articleId,2)
})

test('a late sibling never takes the row already bound through an older alias',async t=>{
  const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
  const work={link:'https://test.com',pages:'1',dateModified:55}
  a.add(work);c.add(work)
  await publishBetween(a,b)
  await publishBetween(c,b)
  a.add(work)
  await publishBetween(a,b)
  assert.equal(b.rows.size,2)
  assert.equal(await b.db.itemBySyncOrigin(await a.db.itemSyncOrigin(1)),1)
  assert.equal(await b.db.itemBySyncOrigin(await a.db.itemSyncOrigin(2)),2)
})

function artifactSync(f){
  const code=stripTypeScriptTypes(source('services/CloudSyncService').replace(/^import .*$/gm,''))
  return Function('DBHelper','Sha256Compat','LibraryTransferService','WebDavClient','HuaweiCloudClient','PreferencesUtil',
    code+'\nreturn CloudSyncService')(f.db,{hashString:sha},f.transfer,class{},class{},
      {getCloudRemoteDir:()=>'',getCloudProvider:()=>'webdav'})
}

test('converging citations use separate addresses and cannot consume each other’s META or ZIP',async t=>{
  const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f
  for(const pages of ['1','2'])a.add({link:'https://test.com',pages,dateModified:55})
  await publishBetween(a,b)
  Object.assign(a.rows.get(1),{pages:'2',dateModified:100})
  await publishBetween(a,b)
  const keys=await Promise.all([1,2].map(id=>a.transfer.artifactIdentity(a.rows.get(id))))
  assert.notEqual(keys[0],keys[1])
  const origin=await a.db.itemSyncOrigin(1)
  const r={...item(a.rows.get(1),{attachments:[{id:'xx'}]}),origin}
  const lines=[{recordType:'header',kind:'citeora-library',schemaVersion:2},r,
    {recordType:'end',itemCount:1,attachmentCount:1}]
  b.transfer.readJsonlRecords=async (_,fn)=>{
    for(const [i,line] of lines.entries())await fn(JSON.stringify(line),i+1)
  }
  for(const id of [1,2]){
    const target=b.rows.get(await b.db.itemBySyncOrigin(await a.db.itemSyncOrigin(id)))
    assert.equal(await b.transfer.artifactIdentity(target),keys[id-1])
    for(const key of [keys[id-1],b.transfer.publicItemIdentity(target)]){
      assert.equal(await b.transfer.matchesPriorMetadata(JSON.stringify(r),key,target),id===1)
      assert.equal(!!await b.transfer.readItemPackage('root',key,{},target),id===1)
    }
    delete r.origin
    assert.equal(!!await b.transfer.readItemPackage('root',keys[id-1],{},target),false)
    r.origin=origin
  }
  const target=b.rows.get(await b.db.itemBySyncOrigin(origin)),sync=artifactSync(b)
  assert.equal(await sync.identityKeyFor(target),keys[0])
  b.rows.get(await b.db.itemBySyncOrigin(await a.db.itemSyncOrigin(2))).pages='3'
  const restoredKey=await sync.identityKeyFor(target)
  assert.equal(restoredKey,b.transfer.publicItemIdentity(target))
  const remote=await sync.metaPathFor(keys[0])
  const client={getText:path=>path===remote?{ok:true,bodyText:JSON.stringify(r)}:null}
  assert.equal((await sync.readItemMetadata(client,target,restoredKey)).bodyText,JSON.stringify(r))
})

test('a new device finds sparse artifacts after the sender has edited the summary, without exporting old text',async t=>{
  const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f
  a.add({author:'',year:0,summary:'first abstract',link:'https://test.com'})
  assert.ok((await a.backup()).success)
  const initial=a.transfer.publicItemIdentity(a.rows.get(1))
  const descriptor=JSON.stringify({...item(a.rows.get(1)),origin:await a.db.itemSyncOrigin(1)})
  Object.assign(a.rows.get(1),{summary:'second',dateModified:100})
  await publishBetween(a,b)
  assert.ok(!a.state.output.includes('first abstract'))
  const prior=await b.db.priorSparseAddresses(1),hint='sha256:'+sha(initial)
  assert.ok(prior.includes(hint))
  const target=b.rows.get(1),key=b.transfer.publicItemIdentity(target)
  assert.ok(await b.transfer.matchesPriorMetadata(descriptor,key,target))
  const sync=artifactSync(b)
  assert.equal(await sync.itemZipName(hint),await sync.itemZipName(initial))
  const remote=await sync.metaPathFor(initial)
  const client={getText:path=>path===remote?{ok:true,bodyText:descriptor}:null}
  assert.equal((await sync.readItemMetadata(client,target,key)).bodyText,descriptor)
})

test('a late peer receives local sparse revisions and historical cloud receipts in publication order',async t=>{
  for(const receiptsOnly of [false,true]){
    const {f:a,b:db}=archiveCitationFixture(t),b=archiveCitationFixture(t).f
    a.add({...siblingWork(),year:0,author:''})
    const history=[]
    for(let i=0;i<40;i++){
      Object.assign(a.rows.get(1),{dateModified:60+i,summary:'local revision '+i+' end'})
      const key=a.transfer.publicItemIdentity(a.rows.get(1))
      history.push(key)
      if(!receiptsOnly||i===0)assert.ok((await a.backup()).success)
      if(receiptsOnly||i<7){
        await db.store.executeSql('INSERT INTO cloud_sync_objects(objectKey,itemId,itemKey,remotePath,modifiedAt) VALUES(?,1,?,?,?)',
          ['receipt'+i,key,'path'+i,i])
      }
    }
    await publishBetween(a,b)
    const row=b.rows.get(1),sync=artifactSync(b)
    const paths=new Set(await Promise.all((await sync.artifactKeys(row,await sync.identityKeyFor(row))).map(k=>sync.metaPathFor(k))))
    for(const key of [history[0],...history.slice(-32)])assert.ok(paths.has(await sync.metaPathFor(key)),key)
    assert.ok(!a.state.output.includes('local revision 2 end'))
  }
})

test('switching a long public history to scoped ZIPs keeps original paths for two-list readers',async t=>{
  const [a,relay]=[1,2].map(()=>archiveCitationFixture(t).f)
  a.add({...siblingWork(),year:0,author:'',summary:'original public abstract'})
  const history=[]
  for(let i=0;i<40;i++){
    const row=a.rows.get(1)
    if(i)Object.assign(row,{dateModified:60+i,summary:'public revision '+i})
    assert.ok((await a.backup()).success)
    history.push(await a.transfer.artifactIdentity(row))
  }
  await a.transfer.reserveArtifactAddress(a.rows.get(1))
  Object.assign(a.rows.get(1),{dateModified:150,summary:'now scoped'})
  await publishBetween(a,relay)
  for(const src of [a,relay]){
    const b=archiveCitationFixture(t).f
    assert.ok((await src.backup()).success)
    assert.ok(!src.state.output.includes('original public abstract'))
    b.state.output=src.state.output.trim().split('\n').map(line=>{
      const rec=JSON.parse(line)
      for(const field of ['artifactDerivedHashes','artifactPublicHashes','artifactPriorPublic'])delete rec[field]
      return JSON.stringify(rec)
    }).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    const row=b.rows.get(1),sync=artifactSync(b)
    const paths=new Set(await Promise.all((await sync.artifactKeys(row,await sync.identityKeyFor(row))).map(k=>sync.metaPathFor(k))))
    for(const key of [history[0],...history.slice(-31)])assert.ok(paths.has(await sync.metaPathFor(key)),key)
  }
})

test('one public ZIP survives 40 scoped revisions in the two legacy lists',async t=>{
  const {f}=archiveCitationFixture(t)
  f.add({...siblingWork(),year:0,author:'',summary:'original'})
  assert.ok((await f.backup()).success)
  const key=await f.transfer.artifactIdentity(f.rows.get(1))
  await f.transfer.reserveArtifactAddress(f.rows.get(1))
  for(let i=0;i<40;i++){
    Object.assign(f.rows.get(1),{dateModified:60+i,summary:'scoped'+i})
    assert.ok((await f.backup()).success)
  }
  const record=f.state.output.trim().split('\n').map(line=>JSON.parse(line)).find(r=>r.recordType==='item')
  assert.ok(record.artifactHashes.concat(record.artifactExtraHashes).includes(createHash('sha256').update(key).digest('hex')))
})

test('a collision preserves already published sparse addresses for old clients after a relay',async t=>{
  for(const direct of [true,false])for(const count of [1,17,32]){
    const [a,b]=[1,2].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),year:0,author:'',summary:'previous abstract'})
    const row=a.rows.get(1),hash=createHash('sha256').update(a.transfer.publicItemIdentity(row)).digest('hex')
    for(let i=0;i<count;i++){
      if(i)Object.assign(row,{dateModified:60+i,summary:'changed '+i})
      assert.ok((await a.backup()).success)
    }
    const origin=await a.db.itemSyncOrigin(1)
    a.add({...row,id:2})
    if(direct)assert.match(await a.transfer.artifactIdentity(row),/origin:/)
    assert.ok((await a.backup()).success)
    for(let i=0;i<40;i++){
      Object.assign(row,{dateModified:125+i,summary:'scoped'+i})
      assert.ok((await a.backup()).success)
    }
    await publishBetween(a,b)
    assert.ok((await b.backup()).success)
    for(const f of [a,b]){
      const rec=f.state.output.trim().split('\n').map(line=>JSON.parse(line)).find(r=>r.origin===origin)
      assert.ok(rec.artifactHashes.concat(rec.artifactExtraHashes).includes(hash))
    }
  }
})

test('active scoped sparse ZIPs survive a second UUID and full legacy hash lists',async t=>{
  for(const old of [true,false]){
    const [a,x,b,relay]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
    const work={...siblingWork(),year:0,author:'',summary:'local 0 end'}
    a.add(work);x.add(work)
    assert.ok((await a.backup()).success)
    await publishBetween(x,a)
    assert.equal((await a.db.itemSyncAliases(1)).get(1).length,1)
    await a.transfer.reserveArtifactAddress(a.rows.get(1))
    const history=[]
    for(let i=0;i<34;i++){
      const row=a.rows.get(1)
      Object.assign(row,{dateModified:60+i,summary:'local '+i+' end'})
      assert.ok((await a.backup()).success)
      history.push(await a.transfer.artifactIdentity(row))
      if(i%3===0)await publishBetween(a,relay)
    }
    assert.ok((await relay.backup()).success)
    b.state.output=relay.state.output.trim().split('\n').map(line=>{
      const record=JSON.parse(line)
      if(old){
        delete record.artifactDerivedHashes
        delete record.artifactPublicHashes
      }
      return JSON.stringify(record)
    }).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    const row=b.rows.get(1),sync=artifactSync(b)
    const paths=new Set(await Promise.all((await sync.artifactKeys(row,await sync.identityKeyFor(row))).map(k=>sync.metaPathFor(k))))
    for(const key of [history[0],...history.slice(-32)])assert.ok(paths.has(await sync.metaPathFor(key)),key)
    assert.ok(!relay.state.output.includes('local 32 end'))
  }
})

test('a reader of the two historical hash lists can still locate earlier scoped sparse ZIPs',async t=>{
  const [a,b]=[1,2].map(()=>archiveCitationFixture(t).f)
  for(let i=0;i<2;i++)a.add({...siblingWork(),year:0,author:'',summary:'initial abstract'})
  assert.ok((await a.backup()).success)
  const origin=await a.db.itemSyncOrigin(1),key=await a.transfer.artifactIdentity(a.rows.get(1))
  for(const row of a.rows.values())Object.assign(row,{dateModified:125,summary:'changed '+row.id})
  assert.ok((await a.backup()).success)
  b.state.output=a.state.output.trim().split('\n').map(line=>{
    const record=JSON.parse(line)
    if(record.recordType==='item'){
      assert.ok(record.artifactDerivedHashes.length)
      for(const field of ['artifactHashes','artifactExtraHashes'])assert.ok((record[field]??[]).length<=16)
      delete record.artifactDerivedHashes
    }
    return JSON.stringify(record)
  }).join('\n')+'\n'
  assert.ok((await b.replay()).success)
  const row=b.rows.get(await b.db.itemBySyncOrigin(origin)),sync=artifactSync(b)
  const names=await Promise.all((await sync.artifactKeys(row,await sync.identityKeyFor(row))).map(k=>sync.itemZipName(k)))
  assert.ok(names.includes(await sync.itemZipName(key)))
})

test('real sparse addresses survive a four-device relay after every single edit',async t=>{
  const [a,b,c,d]=Array.from({length:4},()=>archiveCitationFixture(t).f)
  a.add({...siblingWork(),year:0,author:''})
  const history=[],sync=artifactSync(d)
  for(let i=0;i<40;i++){
    Object.assign(a.rows.get(1),{dateModified:60+i,summary:'revision '+i+' end'})
    history.push(a.transfer.publicItemIdentity(a.rows.get(1)))
    await publishBetween(a,b)
    await publishBetween(b,c)
    await publishBetween(c,d)
    const row=d.rows.get(1)
    const keys=await sync.artifactKeys(row,await sync.identityKeyFor(row))
    const paths=new Set(await Promise.all(keys.map(k=>sync.metaPathFor(k))))
    for(const key of [history[0],...history.slice(-32)])assert.ok(paths.has(await sync.metaPathFor(key)),i+' '+key)
    if(i>0)assert.ok(!d.state.output.includes('revision '+(i-1)+' end'))
  }
})

test('real sparse addresses survive repeated edits and two relays ahead of derived variants',async t=>{
  const [a,b,c,d]=Array.from({length:4},()=>archiveCitationFixture(t).f)
  a.add({...siblingWork(),year:0,author:''})
  const docs=[]
  for(let i=0;i<40;i++){
    Object.assign(a.rows.get(1),{dateModified:60+i,summary:'abstract '+i+' end'})
    await publishBetween(a,b)
    docs.push({...item({...a.rows.get(1)},{attachments:[{id:'p'}]}),origin:await a.db.itemSyncOrigin(1)})
  }
  await publishBetween(b,c)
  await publishBetween(c,d)
  for(const f of [b,c,d]){
    const r=f.rows.get(1),sync=artifactSync(f),key=await sync.identityKeyFor(r)
    const keys=await sync.artifactKeys(r,key)
    const paths=await Promise.all(keys.map(k=>sync.metaPathFor(k)))
    const zips=await Promise.all(keys.map(k=>sync.itemZipName(k)))
    // At capacity every relay retains the initial and most recent 31
    // historical addresses, plus the active address.
    for(const doc of [docs[0],...docs.slice(-32)]){
      const prior=f.transfer.publicItemIdentity(doc.item.item)
      assert.ok(paths.includes(await sync.metaPathFor(prior)))
      assert.ok(zips.includes(await sync.itemZipName(prior)))
      assert.ok(await acceptsPackage(f,doc,key,r))
      if(doc.item.item.summary!==r.summary)assert.ok(!f.state.output.includes(doc.item.item.summary))
    }
  }
})

function siblingWork(pages='1'){
  return {link:'https://test.com',pages,dateModified:55}
}

async function replaySiblings(sender,receiver,reverse=false){
  const archive=await sender.backup()
  assert.ok(archive.success,archive.message)
  const lines=sender.state.output.trim().split('\n')
  if(reverse){
    const records=lines.filter(x=>JSON.parse(x).recordType==='item')
    for(let i=0;i<lines.length;i++)if(JSON.parse(lines[i]).recordType==='item')lines[i]=records.pop()
  }
  receiver.state.output=lines.join('\n')+'\n'
  const result=await receiver.replay()
  assert.ok(result.success,result.message)
}

test('detached deletion protects only its own origin in both orders of a stale sibling snapshot',async t=>{
  for(const time of [55,150])for(const reverse of [false,true]){
    const a=archiveCitationFixture(t).f,{f:b,b:db}=archiveCitationFixture(t),c=archiveCitationFixture(t).f
    b.db.queryRemoteDeletes=k=>db.queryRemoteDeletes(k)
    b.db.rememberRemoteDeletesUnlocked=k=>db.rememberRemoteDeletesUnlocked(k)
    a.add(siblingWork())
    await publishBetween(a,c)
    a.add({...siblingWork(),dateModified:time})
    await a.db.insertNote(2,'keep',50,50,'note')
    c.rows.get(1).deletedAt=120
    await publishBetween(c,b)
    for(const order of [reverse,!reverse]){
      await replaySiblings(a,b,order)
      assert.equal(b.rows.size,1)
      assert.equal(await b.db.itemBySyncOrigin(await a.db.itemSyncOrigin(2)),1)
      assert.deepEqual([...b.notes.values()].map(n=>n.content),['keep'])
      assert.equal(b.rows.get(1).deletedAt,0)
      const markers=await db.queryRemoteDeletes()
      assert.equal(markers.length,1)
      assert.equal(JSON.parse(markers[0]).deletedAt,120)
    }
  }
})

test('a detached deletion follows its edited owner and spares the new occupant of the old citation',async t=>{
  for(const reverse of [false,true])for(const modified of [95,150]){
    const a=archiveCitationFixture(t).f,{f:b,b:db}=archiveCitationFixture(t),c=archiveCitationFixture(t).f
    b.db.queryRemoteDeletes=k=>db.queryRemoteDeletes(k)
    b.db.rememberRemoteDeletesUnlocked=k=>db.rememberRemoteDeletesUnlocked(k)
    a.add(siblingWork())
    await publishBetween(a,c)
    Object.assign(a.rows.get(1),{pages:'2',dateModified:modified})
    a.add(siblingWork())
    await a.db.insertNote(2,'keep',50,50,'note')
    c.rows.get(1).deletedAt=120
    await publishBetween(c,b)
    for(const order of [reverse,!reverse]){
      await replaySiblings(a,b,order)
      const owner=await b.db.itemBySyncOrigin(await a.db.itemSyncOrigin(2))
      assert.equal(b.rows.size,modified<120?1:2)
      assert.equal(b.rows.get(owner).deletedAt,0)
      assert.equal([...b.notes.values()].find(n=>n.content==='keep').articleId,owner)
      assert.equal((await db.queryRemoteDeletes()).length,modified<120?1:0)
    }
  }
})

test('a relay that owns a local copy preserves merged deletion bases through trash and purge',async t=>{
  const peer=()=>{
    const {f,b}=archiveCitationFixture(t)
    f.db.queryRemoteDeletes=k=>b.queryRemoteDeletes(k)
    f.db.rememberRemoteDeletesUnlocked=k=>b.rememberRemoteDeletesUnlocked(k)
    f.purge=async()=>{await b.retainDeletionUnlocked(f.rows.get(1)); f.rows.delete(1)}
    return f
  }
  const replay=async(f,data)=>{f.state.output=data;assert.ok((await f.replay()).success)}
  for(const field of [{title:'changed'},{link:'https://test.com/new'},{author:'another'},{year:2021}]){
    const a=peer(),b=peer(),c=peer()
    a.add(siblingWork())
    await publishBetween(a,c)
    const first=a.state.output
    c.rows.get(1).deletedAt=120
    Object.assign(a.rows.get(1),field,{dateModified:80})
    assert.ok((await a.backup()).success)
    const second=a.state.output
    a.rows.get(1).deletedAt=90
    await publishBetween(a,b)
    await publishBetween(c,b)
    for(const [local,stale] of [[first,second],[second,first]])for(const senders of [[b],[a,c],[c,a]]){
      const d=peer()
      await replay(d,local)
      for(const source of senders){
        await publishBetween(source,d)
        if(source===senders[0]&&((source===a&&local===first)||(source===c&&local===second))){
          assert.equal(d.rows.get(1).deletedAt,0,'a single foreign base cannot delete the live row')
        }
      }
      assert.equal(d.rows.get(1).deletedAt,120)
      for(const purge of [false,true]){
        if(purge)await d.purge()
        const e=peer()
        await publishBetween(d,e)
        await replay(e,stale)
        assert.equal(e.rows.size,0)
      }
    }
  }
})

test('coalescing deleted aliases preserves both proven bases across stale backups and relays',async t=>{
  for(const rotated of [false,true])for(const field of [{link:'url2'},{title:'new title'},{author:'another'},{year:2021}]){
    const [a,c,d]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    const peers=[1,2].map(()=>{
      const {f,b}=archiveCitationFixture(t)
      f.db.queryRemoteDeletes=k=>b.queryRemoteDeletes(k)
      f.db.rememberRemoteDeletesUnlocked=k=>b.rememberRemoteDeletesUnlocked(k)
      return f
    })
    a.add(siblingWork())
    await publishBetween(a,c)
    if(rotated){
      d.add(siblingWork())
      await publishBetween(d,c)
    }
    c.rows.get(1).deletedAt=120
    Object.assign(a.rows.get(1),field,{dateModified:80})
    assert.ok((await a.backup()).success)
    const stale=a.state.output
    a.rows.get(1).deletedAt=90
    await publishBetween(a,peers[0])
    await publishBetween(c,peers[0])
    await publishBetween(peers[0],peers[1])
    for(const f of peers){
      f.state.output=stale
      assert.ok((await f.replay()).success)
      assert.equal(f.rows.size,0)
      const markers=await f.db.queryRemoteDeletes()
      assert.equal(markers.length,1)
      assert.equal(JSON.parse(markers[0]).deletedAt,120)
    }
    Object.assign(a.rows.get(1),{dateModified:150,deletedAt:0})
    await publishBetween(a,peers[0])
    assert.equal(peers[0].rows.size,1)
    assert.equal((await peers[0].db.queryRemoteDeletes()).length,0)
  }
})

test('a later deletion from the old citation cannot trash the already restored sibling',async t=>{
  const edits=[{pages:'2'},{link:'https://test.com/new'},{title:'corrected'},{author:'A, B, C'},{year:2021}]
  for(const rotated of [true,false])for(const deletedAt of [90,120,125])for(const edit of edits){
    const a=archiveCitationFixture(t).f,{f:b,b:db}=archiveCitationFixture(t),c=archiveCitationFixture(t).f
    b.db.queryRemoteDeletes=k=>db.queryRemoteDeletes(k)
    b.db.rememberRemoteDeletesUnlocked=k=>db.rememberRemoteDeletesUnlocked(k)
    a.add(siblingWork())
    await publishBetween(a,c)
    if(rotated){
      const d=archiveCitationFixture(t).f
      d.add(siblingWork())
      await publishBetween(d,c)
    }
    c.rows.get(1).deletedAt=120
    Object.assign(a.rows.get(1),{dateModified:80,...edit,deletedAt})
    a.add(siblingWork())
    await a.db.insertNote(2,'keep',50,50,'note')
    for(const sender of [a,c,a,c]){
      await publishBetween(sender,b)
      assert.equal(b.rows.size,1)
      assert.equal(b.rows.get(1).deletedAt,0)
      assert.deepEqual([...b.notes.values()].map(n=>n.content),['keep'])
      assert.equal((await db.queryRemoteDeletes()).length,1)
    }
  }
})

test('a rotated primary UUID and its alias have one deletion clock after a page edit',async t=>{
  for(const deletedAt of [90,120,125]){
    const a=archiveCitationFixture(t).f,{f:b,b:db}=archiveCitationFixture(t)
    const c=archiveCitationFixture(t).f,d=archiveCitationFixture(t).f
    b.db.queryRemoteDeletes=k=>db.queryRemoteDeletes(k)
    b.db.rememberRemoteDeletesUnlocked=k=>db.rememberRemoteDeletesUnlocked(k)
    a.add(siblingWork())
    d.add(siblingWork())
    await publishBetween(a,c)
    await publishBetween(d,c)
    assert.ok((await c.db.itemSyncAliases(1)).get(1).includes(await a.db.itemSyncOrigin(1)))
    c.rows.get(1).deletedAt=120
    await publishBetween(c,b)
    Object.assign(a.rows.get(1),{dateModified:80,pages:'2',deletedAt})
    a.add(siblingWork())
    await a.db.insertNote(2,'keep',50,50,'note')
    for(let i=0;i<2;i++){
      await publishBetween(a,b)
      assert.equal(b.rows.size,1)
      assert.equal(b.rows.get(1).deletedAt,0)
      assert.deepEqual([...b.notes.values()].map(n=>n.content),['keep'])
      const clocks=await db.queryRemoteDeletes()
      assert.equal(clocks.length,1)
      assert.equal(JSON.parse(clocks[0]).deletedAt,Math.max(deletedAt,120))
    }
  }
})

test('a stale incoming deletion still distinguishes its sibling from a newer detached clock',async t=>{
  for(const deletedAt of [90,120,125])for(const pages of ['1','2']){
    const a=archiveCitationFixture(t).f,{f:b,b:db}=archiveCitationFixture(t),c=archiveCitationFixture(t).f
    b.db.queryRemoteDeletes=k=>db.queryRemoteDeletes(k)
    b.db.rememberRemoteDeletesUnlocked=k=>db.rememberRemoteDeletesUnlocked(k)
    a.add(siblingWork())
    await publishBetween(a,c)
    c.rows.get(1).deletedAt=120
    await publishBetween(c,b)
    Object.assign(a.rows.get(1),{dateModified:80,pages,deletedAt})
    a.add(siblingWork())
    await a.db.insertNote(2,'keep',50,50,'note')
    for(let i=0;i<2;i++){
      await publishBetween(a,b)
      assert.equal(b.rows.size,1)
      assert.equal(b.rows.get(1).deletedAt,0)
      assert.equal(await b.db.itemBySyncOrigin(await a.db.itemSyncOrigin(2)),1)
      assert.deepEqual([...b.notes.values()].map(n=>n.content),['keep'])
      assert.equal(JSON.parse((await db.queryRemoteDeletes())[0]).deletedAt,Math.max(deletedAt,120))
    }
  }
})

test('a foreign deletion cannot claim a local chat after its original owner is purged',async t=>{
  const a=archiveCitationFixture(t).f,{f:b,b:db}=archiveCitationFixture(t)
  b.db.queryRemoteDeletes=k=>db.queryRemoteDeletes(k)
  b.db.rememberRemoteDeletesUnlocked=k=>db.rememberRemoteDeletesUnlocked(k)
  b.add(siblingWork())
  await db.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
  a.add(siblingWork())
  await a.db.insertNote(1,'remote',50,50,'note')
  await publishBetween(a,b)
  a.rows.get(1).deletedAt=120
  await publishBetween(a,b)
  const origin=await a.db.itemSyncOrigin(1),id=await b.db.itemBySyncOrigin(origin)
  assert.equal(id,2)
  assert.equal(b.rows.get(id).deletedAt,120)
  await db.retainDeletionUnlocked(b.rows.get(id))
  b.rows.delete(id)
  await db.store.executeSql('DELETE FROM item_sync_keys WHERE itemId=?',[id])
  await db.store.executeSql("DELETE FROM citeora_app_metadata WHERE metadataKey GLOB 'archiveOrigin:*' AND metadataValue=?",[String(id)])
  await db.store.executeSql('DELETE FROM local_articles WHERE id=?',[id])
  await publishBetween(a,b)
  await publishBetween(a,b)
  assert.equal(b.rows.get(1).deletedAt,0)
  assert.equal(await b.db.itemBySyncOrigin(origin),0)
  assert.ok(await db.hasArticleChat(1))
})

test('protecting a local chat cannot divert notes onto a less complete paper',async t=>{
  for(const link of ['', 'https://test.com'])for(const doi of ['10.9999/second','']){
    const {f,b:db}=archiveCitationFixture(t)
    f.add({...siblingWork(),link,summary:'first'})
    f.add({...siblingWork(),link,doi,summary:'second',pages:''})
    await db.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const legacy=item(f.make({...siblingWork(),link,summary:'first'}),
      {notes:[{type:'note',content:'foreign',dateAdded:8,dateModified:8}]})
    for(let i=0;i<2;i++){
      assert.ok((await f.restore([legacy])).success)
      assert.equal(f.rows.size,3)
      assert.equal(f.rows.get(2).pages,'')
      assert.equal(f.rows.get(2).doi,doi)
      assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[3])
    }
  }
})

test('richer chat records remain protected when an incoming archive omits identifiers',async t=>{
  for(const missing of [{doi:''},{link:''},{year:0},{author:''},{author:'',year:0,link:''}]){
    const {f,b:db}=archiveCitationFixture(t)
    f.add({...siblingWork(),summary:'first',doi:'doi' in missing?'10.9999/first':''})
    f.add({...siblingWork(),link:missing.link??siblingWork().link,summary:'second',pages:''})
    await db.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const legacy=item(f.make({...siblingWork(),summary:'first',...missing}),
      {notes:[{type:'note',content:'foreign',dateAdded:8,dateModified:8}]})
    for(let i=0;i<2;i++){
      assert.ok((await f.restore([legacy])).success)
      assert.equal(f.rows.size,3)
      assert.equal(f.rows.get(2).pages,'')
      assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[3])
    }
  }
})

test('a linked title-less record does not duplicate its notes on each replay beside a chat',async t=>{
  const {f,b}=archiveCitationFixture(t)
  f.add({...siblingWork(),summary:'local'})
  await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
  const legacy=item(f.make({...siblingWork(),title:'',summary:'local',dateModified:60}),
    {notes:[{type:'note',content:'imported',dateAdded:8,dateModified:8}]})
  for(let i=0;i<3;i++){
    assert.ok((await f.restore([legacy])).success)
    assert.equal(f.rows.size,2)
    assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[2])
  }
})

for(const dateAdded of [0,1])test('an existing pre-marker copy beside a chat can prove its old note after an upgrade '+dateAdded,async t=>{
  const {f,b}=archiveCitationFixture(t)
  f.add({...siblingWork(),summary:'local'})
  await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
  f.add({...siblingWork(),summary:'edited',dateModified:500})
  await f.db.insertNote(2,'imported',8,8,'item')
  const legacy=item(f.make({...siblingWork(),summary:'before',dateModified:60,dateAdded}),
    {notes:[{type:'note',content:'imported',dateAdded:8,dateModified:8}]})
  assert.ok((await f.restore([legacy])).success)
  assert.equal(f.rows.size,2)
  assert.equal(f.rows.get(2).summary,'edited')
  assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[2])
})

test('equal or absent creation dates cannot alone authorize replacing an edited legacy copy',async t=>{
  for(const dateAdded of [0,1]){
    const {f,b}=archiveCitationFixture(t)
    const work={...siblingWork(),dateAdded}
    f.add({...work,summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const record=(summary,itemType,dateModified)=>item(f.make({...work,summary,itemType,dateModified}),
      {notes:[{type:'note',content:summary,dateAdded:8,dateModified:8}]})
    assert.ok((await f.restore([record('first','journalArticle',60)])).success)
    Object.assign(f.rows.get(2),{dateModified:500,summary:'user edit'})
    for(let i=0;i<2;i++)assert.ok((await f.restore([record('other','book',600)])).success)
    assert.equal(f.rows.size,3)
    assert.equal(f.rows.get(2).summary,'user edit')
    assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[2,3])
  }
})

test('a shared note does not authorize replacing an unrelated parent beside a chat',async t=>{
  for(const created of [11,21])for(const stamp of [100,600]){
    const {f,b}=archiveCitationFixture(t)
    f.add({...siblingWork(),summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    f.add({...siblingWork(),dateAdded:11,summary:'local edit',dateModified:500})
    await f.db.insertNote(2,'shared',28,28,'item')
    const incoming=item(f.make({...siblingWork(),dateAdded:created,summary:'foreign',dateModified:stamp,itemType:'book'}),
      {notes:[{type:'note',content:'shared',dateAdded:28,dateModified:28},
        {type:'note',content:'extra',dateAdded:29,dateModified:29}]})
    assert.ok((await f.restore([incoming])).success)
    assert.equal(f.rows.get(2).summary,'local edit')
    assert.equal(f.rows.get(2).itemType,'journalArticle')
    assert.equal([...f.notes.values()].find(n=>n.content==='extra').articleId,3)
  }
})

test('one known note cannot transfer other reading data from an unverified legacy work',async t=>{
  for(const dateAdded of [0,11])for(const extra of [
    {annotationsJson:'[{"id":"other"}]',annotationsModifiedTime:830},
    {readingState:{lastReadTime:650,page:9}}
  ]){
    const {f,b}=archiveCitationFixture(t)
    f.add({...siblingWork(),summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    f.add({...siblingWork(),dateAdded:11,summary:'local edit',dateModified:500})
    await f.db.insertNote(2,'shared',28,28,'item')
    const incoming=item(f.make({...siblingWork(),dateAdded,summary:'foreign',dateModified:100,itemType:'book'}),
      {notes:[{type:'note',content:'shared',dateAdded:28,dateModified:28}],...extra})
    for(let i=0;i<2;i++)assert.ok((await f.restore([incoming])).success)
    assert.equal(f.rows.size,3)
    assert.equal(await f.db.queryPdfAnnotationSnapshot(2),null)
    if(extra.readingState)assert.equal(f.state.reading.articleId,3)
    else assert.equal((await f.db.queryPdfAnnotationSnapshot(3)).annotationsJson,extra.annotationsJson)
  }
})

test('replaying the original anonymous archive after a local type edit keeps its owner without a chat',async t=>{
  for(const firstV1 of [true,false])for(const field of ['summary','keywords']){
    const {f}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    const record=()=>item(f.make({...siblingWork(),dateAdded:11,summary:'original',keywords:'old',dateModified:100}),
      {notes:[{type:'note',content:'mine',dateAdded:28,dateModified:28}],
       annotationsJson:'[{"id":"local"}]',annotationsModifiedTime:830})
    for(const v1 of [firstV1,!firstV1,firstV1]){
      const r=v1?await f.transfer.importArchiveData({items:[record().item],collections:[]},'',{},'',true):await f.restore([record()])
      assert.ok(r.success,r.message)
      assert.equal(f.rows.size,1)
      assert.equal(f.notes.size,1)
      Object.assign(f.rows.get(1),{itemType:'book',[field]:'user edit',dateModified:500})
    }
    assert.equal(f.rows.get(1)[field],'user edit')
    assert.equal((await f.db.queryPdfAnnotationSnapshot(1)).annotationsJson,'[{"id":"local"}]')
  }
})

test('a shared note across independent types is not a replay of a pre-receipt copy',async t=>{
  for(const mode of ['seq','batch','v1'])for(const reverse of [false,true])for(const link of ['','https://test.com']){
    const {f}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    const records=[0,1].map(n=>item(f.make({...siblingWork(),link,id:11+n,itemType:n?'book':'journalArticle',
      dateAdded:10,dateModified:200+n,keywords:'k'+n,summary:'paper'+n}),{sourceId:11+n,
      notes:[{type:'note',content:'todo',dateAdded:28,dateModified:28}]}))
    if(reverse)records.reverse()
    for(let i=0;i<2;i++){
      if(mode==='seq'){for(const rec of records)assert.ok((await f.restore([rec])).success)}
      else if(mode==='batch')assert.ok((await f.restore(records)).success)
      else assert.ok((await f.transfer.importArchiveData({items:records.map(x=>x.item),collections:[]},'',{},'',true)).success)
      assert.equal(f.rows.size,2,mode)
      assert.deepEqual([...f.rows.values()].map(x=>x.summary).sort(),['paper0','paper1'])
      assert.equal(new Set([...f.notes.values()].map(n=>n.articleId)).size,2)
      records.reverse()
    }
  }
})

test('each merged anonymous revision keeps its original owner after local edits',async t=>{
  for(const v1 of [false,true])for(const dateAdded of [0,11])for(const relation of ['none','annotation','page','edited']){
    const {f}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    const restore=n=>{
      const rec=item(f.make({...siblingWork(),dateAdded,summary:'v'+n,keywords:'k'+n,dateModified:100+n}),
        {notes:relation==='edited'?[{type:'note',content:'shared',dateAdded:28,dateModified:28}]:[],
         ...(relation==='annotation'||relation==='edited'?{annotationsJson:'[{"id":"local"}]',annotationsModifiedTime:830}:
           relation==='page'?{readingState:{currentPage:1,lastReadTime:650}}:{})})
      return v1?f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true):f.restore([rec])
    }
    for(const n of [0,1,2])assert.ok((await restore(n)).success)
    assert.equal(f.rows.size,1)
    Object.assign(f.rows.get(1),{itemType:'book',summary:'local edit',dateModified:500})
    if(relation==='edited'){f.state.revision=950;f.state.annotations='[{"id":"edited"}]'}
    for(const n of [2,0,1,2]){
      assert.ok((await restore(n)).success)
      assert.equal(f.rows.size,1,relation)
      assert.equal(f.rows.get(1).summary,'local edit')
    }
    if(relation==='edited')assert.equal(f.state.annotations,'[{"id":"edited"}]')
  }
})

test('keyword revisions with a verified PDF keep progress and annotations on their own work',async t=>{
  for(const order of [[0,1],[1,0]])for(const pinned of [false,true])for(const mode of ['progress','annotation','different']){
    const {f,b}=archiveCitationFixture(t)
    f.storage.generateHexId=()=> 'bcdf1234'
    f.add({...siblingWork(),summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const records=[0,1].map(n=>{
      const bytes=mode==='different'&&n?'xyz'.repeat(101):'pdf'.repeat(101)
      const relativePath='file'+n+'.pdf'
      f.files.set('root/'+relativePath,bytes)
      return item(f.make({...siblingWork(),id:11,dateAdded:121,dateModified:200+n,keywords:'k'+n,summary:'same'}),
        {sourceId:11,attachments:[{attachment:{id:'abcd1234',fileName:'paper.pdf',promotionDigest:pinned?sha(bytes):''},
          relativePath,sha256:sha(bytes)}],notes:[{type:'note',content:'shared',dateAdded:28,dateModified:28}],
         ...(mode==='annotation'?{annotationsJson:JSON.stringify([{id:'a'+n}]),annotationsModifiedTime:830+n}:
           {readingState:{currentPage:1+n,lastReadTime:650+n}})})
    })
    for(const n of order){
      const r=await f.restore([records[n]],1)
      assert.ok(r.success,r.message)
    }
    assert.equal(f.rows.size,mode==='different'?3:2,mode)
    assert.equal(f.attachments.length,mode==='different'?2:1,mode)
    if(mode==='progress')assert.equal(f.state.reading.currentPage,2)
    if(mode==='annotation')assert.equal((await f.db.queryPdfAnnotationSnapshot(2)).annotationsJson,'[{"id":"a1"}]')
  }
})

test('a tied inferred ZIP remains valid for a strictly later edit regardless of the initial lookup',async t=>{
  for(const lookup of [true,false])for(const edit of [true,false]){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:10})
    const zip=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    b.state.output=a.state.output.trim().split('\n').map(l=>{
      const r=JSON.parse(l)
      delete r.artifactFirstRevision
      return JSON.stringify(r)
    }).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    b.add({...siblingWork('2'),dateAdded:10})
    const row=b.rows.get(1),key=await b.transfer.artifactIdentity(row)
    if(lookup)assert.equal(await acceptsPackage(b,zip,key,row),false)
    if(edit)Object.assign(row,{dateModified:250,summary:'changed'})
    await publishBetween(b,c)
    for(const f of [b,c]){
      const target=[...f.rows.values()].find(x=>x.pages==='1'),address=await f.transfer.artifactIdentity(target)
      assert.equal(await acceptsPackage(f,zip,address,target),edit)
      Object.assign([...f.rows.values()].find(x=>x.pages==='2'),{title:'renamed'})
      assert.equal(await acceptsPackage(f,zip,address,target),edit)
    }
  }
})

test('a renamed UUID owner keeps the earlier complete archive without adopting its anonymous ZIP',async t=>{
  for(const dateAdded of [0,11])for(const changed of ['title','pages','owner']){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork('2'),dateAdded,dateModified:75})
    a.add({...siblingWork('1'),dateAdded,dateModified:55})
    await publishBetween(a,b)
    const original=a.state.output
    const moved=[...b.rows.values()].find(x=>x.pages==='2')
    Object.assign(moved,{title:'renamed',dateModified:200})
    await publishBetween(b,c)
    const zip=item({...a.rows.get(2)},{attachments:[{id:'one'}]})
    c.state.output=original.trim().split('\n').map(l=>{
      const rec=JSON.parse(l)
      if(rec.item?.item.pages==='2'){
        if(changed==='owner')rec.origin='11223344-2222-3333-4444-111111111111'
        if(changed==='pages')rec.item.item.pages='3'
      }
      return JSON.stringify(rec)
    }).join('\n')+'\n'
    assert.ok((await c.replay()).success)
    assert.equal(c.rows.size,changed==='title'?2:3,changed)
    assert.equal([...c.rows.values()].filter(x=>x.title==='renamed').length,1)
    const other=[...c.rows.values()].find(x=>x.pages==='1')
    assert.equal(await acceptsPackage(c,zip,await c.transfer.artifactIdentity(other),other),false)
  }
})

test('legacy ZIP disputes survive author year and URL edits without blocking older unrelated works',async t=>{
  for(const reverse of [false,true])for(const field of ['title','author','year','link','title-link','independent']){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:100,dateModified:55})
    const change=field==='title-link'?{title:'renamed',link:'https://new.test'}:
      field==='independent'?{dateAdded:8,dateModified:15,title:'unrelated'}:
        {[field]:field==='year'?2024:field==='link'?'https://other.test':'renamed'}
    a.add({...siblingWork('2'),dateAdded:101,dateModified:200,...change})
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    const lines=a.state.output.trim().split('\n').map(JSON.parse)
    const old=lines.find(r=>r.item?.item.pages==='1')
    delete old.artifactFirstRevision
    delete old.artifactDisputeConfirmed
    old.artifactContested=true
    if(reverse)[lines[1],lines[2]]=[lines[2],lines[1]]
    b.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),field==='independent',field)
      assert.equal(await acceptsPackage(f,zip,key,row),field==='independent',field)
    }
  }
})

test('contested legacy ZIP checks pairs of changed fields and permits a previously independent work',async t=>{
  for(const reversed of [true,false])for(const field of ['title-year','author-title','author-year','author-link','year-link','independent']){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:100,dateModified:55})
    const other={...siblingWork('51'),dateAdded:101,dateModified:200}
    if(field==='independent')Object.assign(other,{dateAdded:8,title:'separate paper',link:'https://else.test'})
    else for(const key of field.split('-'))other[key]=key==='year'?2024:key==='link'?'https://else.test':'changed'
    a.add(other)
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    const lines=a.state.output.trim().split('\n').map(JSON.parse)
    const old=lines.find(r=>r.item?.item.pages==='1')
    delete old.artifactFirstRevision
    delete old.artifactDisputeConfirmed
    old.artifactContested=true
    if(reversed)[lines[1],lines[2]]=[lines[2],lines[1]]
    b.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await acceptsPackage(f,zip,key,row),field==='independent',field)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),field==='independent',field)
    }
  }
})

test('undated ZIP cannot move between unlinked works after a two-field edit',async t=>{
  for(const reversed of [true,false])for(const field of ['title-year','author-title','author-year','unique']){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),link:'',dateAdded:100,dateModified:55})
    if(field!=='unique'){
      const peer={...siblingWork('2'),link:'',dateAdded:101,dateModified:200}
      for(const key of field.split('-'))peer[key]=key==='year'?2024:'changed'
      a.add(peer)
    }
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    const lines=a.state.output.trim().split('\n').map(JSON.parse)
    const old=lines.find(r=>r.item?.item.pages==='1')
    delete old.artifactFirstRevision
    delete old.artifactDisputeConfirmed
    old.artifactContested=true
    if(reversed&&field!=='unique')[lines[1],lines[2]]=[lines[2],lines[1]]
    b.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await acceptsPackage(f,zip,key,row),field==='unique',field)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),field==='unique',field)
    }
  }
})

test('anonymous ZIP cannot follow a renamed relay just because its restore clock drifted',async t=>{
  for(const delta of [0,1,3,10,100])for(const reverse of [false,true]){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:100,dateModified:55,keywords:'old'})
    a.add({...siblingWork('51'),dateAdded:100+delta,dateModified:250,title:'renamed',
      link:'https://new.test',keywords:'moved'})
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    const lines=a.state.output.trim().split('\n').map(JSON.parse)
    // The old relay could only attest to the peer's post-rename address.
    for(const entry of lines)delete entry.artifactInitial
    const old=lines.find(r=>r.item?.item.pages==='1')
    delete old.artifactFirstRevision
    old.artifactContested=true
    if(reverse)[lines[1],lines[2]]=[lines[2],lines[1]]
    b.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await acceptsPackage(f,zip,key,row),false,String(delta))
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),false)
    }
  }
})

test('contested undated ZIP keeps a shared restore clock distinct from independent editions',async t=>{
  for(const mode of ['moved','reclassified','year only','author only','unlinked move','unrelated'])for(const reverse of [false,true]){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    const linked=mode==='moved'||mode==='reclassified'
    const conflict=linked||mode==='unlinked move'
    a.add({...siblingWork(),link:linked?'https://test.com':'',dateAdded:100,dateModified:55})
    a.add({...siblingWork('51'),dateAdded:conflict||mode==='unrelated'&&reverse?100:101,dateModified:200,title:'separate paper',
      link:linked?'https://other.example.org':'',keywords:'moved',
      ...(mode==='year only'||mode==='unrelated'?{author:'else'}:{}),
      ...(mode==='author only'||mode==='unlinked move'||mode==='reclassified'||mode==='unrelated'?{year:2025}:{})})
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    const lines=a.state.output.trim().split('\n').map(JSON.parse)
    const legacy=lines.find(r=>r.item?.item.pages==='1')
    delete legacy.artifactFirstRevision
    delete legacy.artifactDisputeConfirmed
    legacy.artifactContested=true
    // A relay that first observed the address after the move did not
    // attest it as the initial address. The proven variant is tested below.
    if(mode==='moved')delete lines.find(r=>r.item?.item.pages==='51').artifactInitial
    if(reverse)[lines[1],lines[2]]=[lines[2],lines[1]]
    b.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await acceptsPackage(f,zip,key,row),!conflict,mode)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),!conflict,mode)
    }
  }
})

test('relay drift across a title, URL and author or year correction cannot redirect an anonymous ZIP',async t=>{
  for(const delta of [0,1,10,101])for(const field of ['author','year','both']){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:100,dateModified:55,keywords:'old'})
    a.add({...siblingWork('51'),dateAdded:100+delta,dateModified:200,title:'renamed',
      link:'https://new.test',keywords:'moved',...(field!=='year'?{author:'changed'}:{}),...(field!=='author'?{year:2024}:{})})
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    const lines=a.state.output.trim().split('\n').map(JSON.parse)
    for(const entry of lines)delete entry.artifactInitial
    const old=lines.find(r=>r.item?.item.pages==='1')
    delete old.artifactFirstRevision
    old.artifactContested=true
    b.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await acceptsPackage(f,zip,key,row),false,field+' '+delta)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),false)
    }
  }
})

test('contested ZIP distinguishes post-edit relay receipts from independently attested works',async t=>{
  for(const mode of ['second edit','no link','prior date','DOI','independent summary','independent keywords','unrelated'])for(const reverse of [false,true]){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    const independent=mode.startsWith('independent'),unrelated=mode==='unrelated'
    const linked=mode!=='no link'
    a.add({...siblingWork(),link:linked?'https://test.com':'',dateAdded:100,dateModified:55,
      keywords:independent||unrelated?'':'old'})
    a.add({...siblingWork('51'),dateAdded:mode==='prior date'?8:independent?100:101,
      dateModified:200,title:'different paper',link:linked?'https://new.test':'',
      keywords:mode==='independent summary'||unrelated?'':'moved',summary:mode==='independent summary'?'independent description':'',
      ...(independent||mode==='prior date'||mode==='DOI'?{}:{year:2025}),
      ...(unrelated?{author:'else'}:{}),...(mode==='DOI'?{doi:'10.7777/moved'}:{})})
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    if(mode==='second edit'){
      Object.assign(a.rows.get(2),{summary:'second',dateModified:299})
      assert.ok((await a.backup()).success)
    }
    const lines=a.state.output.trim().split('\n').map(JSON.parse)
    const old=lines.find(r=>r.item?.item.pages==='1')
    delete old.artifactFirstRevision
    delete old.artifactDisputeConfirmed
    if(mode==='prior date'){
      delete old.restoredCreation
      delete old.restoredRevision
    }else old.artifactContested=true
    if(!independent)for(const entry of lines)delete entry.artifactInitial
    if(reverse)[lines[1],lines[2]]=[lines[2],lines[1]]
    b.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await acceptsPackage(f,zip,key,row),independent||unrelated,mode)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),independent||unrelated,mode)
    }
  }
})

test('anonymous ZIP rejects a whole citation rewrite across old relay formats even with identical or missing keywords',async t=>{
  for(const [before,after] of [['',''],['abc','abc'],['','new'],['old','']])for(const mode of ['edit','second','doi']){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:100,dateModified:55,keywords:before})
    a.add({...siblingWork('51'),dateAdded:101,dateModified:200,title:'renamed',author:'else',year:2024,
      link:'https://else.test',keywords:after,doi:mode==='doi'?'10.7777/moved':''})
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    if(mode==='second'){
      Object.assign(a.rows.get(2),{dateModified:299,summary:'changed'})
      assert.ok((await a.backup()).success)
    }
    const lines=withoutRestoreMarkers(a).trim().split('\n').map(JSON.parse)
    const disputed=lines.find(r=>r.item?.item.pages==='1')
    delete disputed.artifactFirstRevision
    disputed.artifactContested=true
    b.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await acceptsPackage(f,zip,key,row),false,mode)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),false,mode)
    }
  }
})

test('one shared year does not give a different DOI or a distinct proven article a claim on an old ZIP',async t=>{
  for(const created of [8,100,101])for(const doi of ['10.7777/else','']){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:100,dateModified:55})
    a.add({...siblingWork(doi?'51':''),dateAdded:created,dateModified:200,title:'another paper',
      author:'different',link:'https://other.example.org',doi})
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    const lines=a.state.output.trim().split('\n').map(JSON.parse)
    const disputed=lines.find(r=>r.item?.item.pages==='1')
    delete disputed.artifactFirstRevision
    disputed.artifactContested=true
    b.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await acceptsPackage(f,zip,key,row),true,doi+'/'+created)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),true)
    }
  }
})

test('a summary edit on a proven independent publication preserves the original ZIP claim on the next relay',async t=>{
  const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
  a.add({...siblingWork(),dateAdded:100,dateModified:55})
  a.add({...siblingWork('51'),dateAdded:101,dateModified:200,title:'separate paper',link:'https://else.test'})
  const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
  assert.ok((await a.backup()).success)
  const lines=a.state.output.trim().split('\n').map(JSON.parse)
  const disputed=lines.find(r=>r.item?.item.pages==='1')
  delete disputed.artifactFirstRevision
  disputed.artifactContested=true
  b.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
  assert.ok((await b.replay()).success)
  Object.assign([...b.rows.values()].find(x=>x.pages==='51'),{dateModified:250,summary:'changed'})
  await publishBetween(b,c)
  for(const f of [b,c]){
    const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
    assert.ok(await acceptsPackage(f,zip,key,row))
    assert.ok(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row))
  }
})

test('a later independent publication does not contest the ZIP of another work by the same author',async t=>{
  for(const created of [8,55,56,95,100,101,190])for(const reverse of [false,true]){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:100,dateModified:55})
    a.add({...siblingWork('51'),dateAdded:created,dateModified:200,title:'separate paper',link:'https://else.test'})
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    const lines=a.state.output.trim().split('\n').map(JSON.parse)
    const old=lines.find(r=>r.item?.item.pages==='1')
    delete old.artifactFirstRevision
    delete old.artifactDisputeConfirmed
    old.artifactContested=true
    if(reverse)[lines[1],lines[2]]=[lines[2],lines[1]]
    b.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.ok(await acceptsPackage(f,zip,key,row),String(created))
      assert.ok(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row))
    }
  }
})

test('equal parent clocks and descriptions cannot collapse independently numbered notes and files',async t=>{
  const bytes=libraryFixture('revisionHistory',t).initial
  for(const chat of [true,false])for(const v1 of [true,false])for(const batch of [true,false]){
    const {f,b}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    if(chat){
      f.add({...siblingWork(),summary:'chat'})
      await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    }
    const records=[0,1].map(n=>{
      const fileName='work'+n+'.pdf'
      f.files.set('root/'+fileName,bytes)
      return item(f.make({...siblingWork(),id:11+n,dateAdded:121,dateModified:200,summary:'same'}),
        {sourceId:11+n,attachments:[{attachment:{id:'abcd123'+n,fileName},relativePath:fileName,sha256:sha(bytes)}],
          notes:[{type:'note',content:'note'+n,dateAdded:28,dateModified:28}]})
    })
    const seen=new Set()
    for(const group of [...(batch?[records]:[[records[0]],[records[1]]]),[...records].reverse(),records]){
      for(const r of group)seen.add(r.item.sourceId)
      const result=v1?await f.transfer.importArchiveData({items:group.map(r=>r.item),collections:[]},'root',{},'',true):
        await f.restore(group,group.length)
      assert.ok(result.success,result.message)
      assert.equal(f.rows.size,Number(chat)+seen.size)
      assert.equal(f.attachments.length,seen.size)
      for(const file of f.attachments){
        const notes=[...f.notes.values()].filter(x=>x.articleId===file.itemId)
        assert.deepEqual(notes.map(x=>x.content),['note'+file.id.slice(-1)])
      }
    }
  }
})

test('verified identical files alone do not merge independent numbered works beside a chat',async t=>{
  for(const order of [[0,1],[1,0]])for(const batch of [true,false]){
    const {f,b}=archiveCitationFixture(t)
    f.add({...siblingWork(),summary:'chat',keywords:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const bytes=libraryFixture('revisionHistory',t).initial
    const records=[0,1].map(n=>{
      const fileName='work'+n+'.pdf'
      f.files.set('root/'+fileName,bytes)
      return item(f.make({...siblingWork(),id:11+n,dateAdded:121,dateModified:200+n,keywords:'k'+n,summary:'work'+n}),
        {sourceId:11+n,attachments:[{attachment:{id:'abcd123'+n,fileName},relativePath:fileName,sha256:sha(bytes)}],
          notes:[{type:'note',content:'shared',dateAdded:28,dateModified:28}],
          annotationsJson:JSON.stringify([{id:'a'+n}]),annotationsModifiedTime:830+n})
    })
    for(const ids of batch?[order]:[[order[0]],[order[1]]])assert.ok((await f.restore(ids.map(i=>records[i]),ids.length)).success)
    assert.ok((await f.restore(records,2)).success)
    assert.equal(f.rows.size,3)
    assert.equal(f.attachments.length,2)
    for(const file of f.attachments){
      const n=file.id.slice(-1)
      assert.equal(f.rows.get(file.itemId).summary,'work'+n)
      assert.equal((await f.db.queryPdfAnnotationSnapshot(file.itemId)).annotationsJson,JSON.stringify([{id:'a'+n}]))
    }
  }
})

test('legacy metadata enrichment survives edition replays including old chapter labels',async t=>{
  for(const field of ['title','author','year','chapter'])for(const order of [[0,1],[1,0]]){
    const {f}=archiveCitationFixture(t)
    const rec=n=>item(f.make({...siblingWork(),dateAdded:11,summary:'v'+n,keywords:'k'+n,dateModified:100+n,
      ...(field==='chapter'?{itemType:'bookChapter',pages:n?'1':''}:n?{}:{[field]:field==='year'?0:''})}))
    for(const n of order)assert.ok((await f.restore([rec(n)])).success)
    assert.equal(f.rows.size,1,field)
    Object.assign(f.rows.get(1),{itemType:'book',summary:'local edit',dateModified:500})
    for(const n of [1,0,1]){
      assert.ok((await f.restore([rec(n)])).success)
      assert.equal(f.rows.size,1,field+' '+order+' '+n)
      assert.equal(f.rows.get(1).summary,'local edit')
    }
  }
})

test('a legacy revision without its row number finds only a unique numbered receipt after local edits',async t=>{
  for(const order of [[11,0],[0,11],[11,11]])for(const v1 of [false,true]){
    const {f}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    const restore=n=>{
      const rec=item(f.make({...siblingWork(),id:n,itemType:'journalArticle',dateAdded:10,dateModified:200,
        keywords:'same',summary:'paper'}),{sourceId:n})
      return v1?f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true):f.restore([rec])
    }
    assert.ok((await restore(order[0])).success)
    Object.assign(f.rows.get(1),{itemType:'book',dateModified:500,summary:'local edit'})
    assert.ok((await restore(order[1])).success)
    assert.equal(f.rows.size,1)
    assert.equal(f.rows.get(1).summary,'local edit')
  }
})

test('legacy link enrichment keeps the same parent and never collapses distinct numbered links',async t=>{
  for(const v1 of [true,false])for(const reverse of [true,false])for(const different of [true,false]) {
    const {f}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    const records=[0,1].map(n=>{
      const id=different?11+n:11
      return item(f.make({...siblingWork(),id,link:n?'https://test.com':'',dateAdded:11,dateModified:100+n}),
        {sourceId:id,notes:[{type:'note',content:'note'+n,dateAdded:30+n,dateModified:30+n}]})
    })
    if(reverse)records.reverse()
    for(const rec of records.concat([...records].reverse())){
      const r=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true):await f.restore([rec])
      assert.ok(r.success,r.message)
    }
    assert.equal(f.rows.size,different?2:1)
    assert.equal(new Set([...f.notes.values()].map(n=>n.articleId)).size,different?2:1)
    if(!different)assert.equal(f.rows.get(1).link,'https://test.com')
  }
})

test('numbered legacy link enrichment survives incomplete citations, tied and synthetic clocks',async t=>{
  for(const missing of [{author:''},{year:0},{dateModified:100},{dateAdded:0},{dateModified:0}])
    for(const reverse of [false,true])for(const v1 of [false,true]){
      const {f}=archiveCitationFixture(t)
      f.storage.isExternalStorageAvailable=()=>true
      const revisions=[0,1].map(n=>item(f.make({...siblingWork(),id:11,dateAdded:11,dateModified:100+n,
        link:n?'https://test.com':'',...missing}),{sourceId:11}))
      if(reverse)revisions.reverse()
      for(const r of revisions.concat([...revisions].reverse())){
        const result=v1?await f.transfer.importArchiveData({items:[r.item],collections:[]},'',{},'',true):await f.restore([r])
        assert.ok(result.success,result.message)
      }
      assert.equal(f.rows.size,1,JSON.stringify(missing))
      assert.equal(f.rows.get(1).link,'https://test.com')
    }
})

function withoutRestoreMarkers(f){
  return f.state.output.trim().split('\n').map(line=>{
    const entry=JSON.parse(line)
    delete entry.restoredRevision
    delete entry.restoredCreation
    delete entry.artifactInitial
    return JSON.stringify(entry)
  }).join('\n')+'\n'
}

test('pre-marker relay can export an undated item long after restoring or editing it',async t=>{
  for(const mode of ['unstar','restore','progress','doi'])for(const reverse of [true,false]){
    const [a,b,c,d]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:11,dateModified:0,isStarred:mode!=='progress',
      doi:mode==='doi'?'10.7777/a':'',summary:'original'})
    b.state.now=500
    c.state.now=200
    d.state.now=800
    // Older importers ignored restoredRevision but retained the transmitted
    // first revision. Their export wall clock need not equal insertion time.
    assert.ok((await a.backup()).success)
    for(const f of [b,c]){
      f.state.output=withoutRestoreMarkers(a)
      assert.ok((await f.replay()).success)
    }
    if(mode==='restore')Object.assign(c.rows.get(1),{dateModified:400,deletedAt:400})
    else if(mode==='unstar'){
      Object.assign(b.rows.get(1),{dateModified:250,deletedAt:250})
      Object.assign(c.rows.get(1),{dateModified:400,isStarred:false})
    }else if(mode==='progress')Object.assign(c.rows.get(1),{dateModified:400,readStatus:2,isStarred:true})
    else Object.assign(c.rows.get(1),{dateModified:400,summary:''})
    b.state.now=620
    c.state.now=680
    for(const src of reverse?[c,b,c]:[b,c,b]){
      assert.ok((await src.backup()).success)
      d.state.output=withoutRestoreMarkers(src)
      assert.ok((await d.replay()).success)
    }
    const row=d.rows.get(1)
    if(mode==='restore')assert.ok(!row||row.deletedAt===400)
    else assert.deepEqual([row?.deletedAt,row?.dateModified,row?.isStarred,row?.summary],
      [0,400,mode!=='unstar',mode==='doi'?'':'original'],mode)
  }
})

test('a starred or read legacy restore never revives a deleted item and an authored unstar does',async t=>{
  for(const mode of ['star','read','unstar'])for(const reverse of [true,false]){
    const [a,b,c,d]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:11,dateModified:0,isStarred:mode!=='read',readStatus:mode==='read'?2:0})
    b.state.now=220
    c.state.now=300
    d.state.now=800
    await publishBetween(a,b)
    await publishBetween(a,c)
    Object.assign(b.rows.get(1),{dateModified:250,deletedAt:250})
    if(mode==='unstar')Object.assign(c.rows.get(1),{dateModified:400,isStarred:false})
    for(const src of reverse?[c,b,c]:[b,c,b]){
      assert.ok((await src.backup()).success)
      d.state.output=withoutRestoreMarkers(src)
      assert.ok((await d.replay()).success)
    }
    const row=d.rows.get(1)
    if(mode==='unstar')assert.deepEqual([row?.deletedAt,row?.isStarred,row?.dateModified],[0,false,400])
    else assert.ok(!row||row.deletedAt===250,mode)
  }
})

test('legacy flag precedence does not depend on the presence of reading progress',async t=>{
  for(const mode of ['unstar','star and read','unstar and read'])for(const reverse of [true,false]){
    const [a,b,c,d]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:11,dateModified:0,isStarred:mode!=='star and read'})
    b.state.now=mode==='unstar'?200:500
    c.state.now=220
    d.state.now=800
    await publishBetween(a,b)
    await publishBetween(a,c)
    Object.assign(c.rows.get(1),{dateModified:400,isStarred:mode==='star and read',readStatus:mode==='unstar'?0:2})
    for(const src of reverse?[c,b,c]:[b,c,b]){
      assert.ok((await src.backup()).success)
      d.state.output=withoutRestoreMarkers(src)
      assert.ok((await d.replay()).success)
    }
    const row=d.rows.get(1)
    assert.deepEqual([row.dateModified,row.isStarred,row.readStatus],[400,mode==='star and read',mode==='unstar'?0:2])
  }
})

test('legacy undated snapshots cannot refill fields after relay, DOI promotion or loss of UUID',async t=>{
  for(const mode of ['doi','promoted','anonymous'])for(const created of [0,11])for(const reverse of [true,false]){
    const [a,b,c,d]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:created,dateModified:0,doi:mode==='doi'?'10.7777/a':'',summary:'old',keywords:'old'})
    b.state.now=500
    c.state.now=200
    d.state.now=800
    await publishBetween(a,b)
    await publishBetween(a,c)
    Object.assign(c.rows.get(1),{dateModified:400,summary:'',keywords:'',...(mode==='promoted'?{doi:'10.7777/a'}:{})})
    for(const src of reverse?[c,b,c]:[b,c,b]){
      assert.ok((await src.backup()).success)
      d.state.output=src===c?src.state.output:withoutRestoreMarkers(src).trim().split('\n').map(l=>{
        const r=JSON.parse(l)
        if(mode==='anonymous')delete r.origin
        return JSON.stringify(r)
      }).join('\n')+'\n'
      assert.ok((await d.replay()).success)
    }
    const row=d.rows.get(1)
    assert.deepEqual([d.rows.size,row.dateModified,row.summary,row.keywords,row.doi],
      [1,400,'','',mode==='anonymous'?'':'10.7777/a'],[mode,created,reverse].join('/'))
  }
})

test('legacy flag edits after deletion survive both replay orders',async t=>{
  for(const edit of [{isStarred:true},{readStatus:2}])for(const reverse of [false,true]){
    const [a,b,c,d]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:11,dateModified:0})
    b.state.now=220
    c.state.now=300
    d.state.now=800
    await publishBetween(a,b)
    await publishBetween(a,c)
    Object.assign(b.rows.get(1),{dateModified:250,deletedAt:250})
    Object.assign(c.rows.get(1),{dateModified:400,...edit})
    for(const src of reverse?[c,b,c]:[b,c,b]){
      assert.ok((await src.backup()).success)
      d.state.output=src===c?withoutRestoreMarkers(src):src.state.output
      assert.ok((await d.replay()).success)
    }
    const row=d.rows.get(1)
    assert.deepEqual([d.rows.size,row?.deletedAt,row?.dateModified,row?.isStarred,row?.readStatus],
      [1,0,400,!!edit.isStarred,edit.readStatus||0])
  }
})

test('legacy flag edits preserve later unstar and monotone reading progress',async t=>{
  for(const unstar of [true,false])for(const bothOld of [true,false])for(const reverse of [false,true]){
    const [a,b,c,d]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:11,dateModified:0,isStarred:true})
    b.state.now=220
    c.state.now=300
    d.state.now=800
    await publishBetween(a,b)
    await publishBetween(a,c)
    Object.assign(b.rows.get(1),{dateModified:250,readStatus:1})
    Object.assign(c.rows.get(1),{dateModified:400,...(unstar?{isStarred:false}:{readStatus:2})})
    for(const src of reverse?[c,b,c]:[b,c,b]){
      assert.ok((await src.backup()).success)
      d.state.output=src===c||bothOld?withoutRestoreMarkers(src):src.state.output
      assert.ok((await d.replay()).success)
    }
    const row=d.rows.get(1)
    assert.deepEqual([d.rows.size,row.dateModified,row.isStarred,row.readStatus],[1,400,!unstar,unstar?1:2])
  }
})

test('older native descriptions stay cleared after DOI promotion or loss of UUID',async t=>{
  for(const v1 of [false,true])for(const variant of ['no origin','new DOI','existing DOI']){
    const [a,b]=[1,2].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),doi:variant==='existing DOI'?'10.7777/a':'',dateAdded:11,
      dateModified:100,summary:'text',keywords:'words'})
    await publishBetween(a,b)
    const record=a.state.output.trim().split('\n').map(JSON.parse).find(x=>x.recordType==='item')
    if(variant==='no origin')delete record.origin
    Object.assign(b.rows.get(1),{dateModified:400,summary:'',keywords:'',...(variant==='new DOI'?{doi:'10.7777/a'}:{})})
    b.storage.isExternalStorageAvailable=()=>true
    const result=v1?await b.transfer.importArchiveData({items:[record.item],collections:[]},'',{},'',true):await b.restore([record])
    assert.ok(result.success,result.message)
    const row=b.rows.get(1)
    assert.deepEqual([b.rows.size,row.summary,row.keywords,row.dateModified],[1,'','',400],variant+'/'+v1)
  }
})

test('UUID restore cannot override a real deletion even when its local insertion time is later',async t=>{
  for(const legacy of [false,true])for(const reverse of [true,false])for(const initial of [0,300,800]){
    const [a,b,c,d]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:11,dateModified:0})
    b.state.now=500
    c.state.now=200
    d.state.now=initial||800
    await publishBetween(a,b)
    await publishBetween(a,c)
    if(initial)await publishBetween(a,d)
    Object.assign(c.rows.get(1),{dateModified:400,deletedAt:400})
    for(const f of reverse?[b,c,b]:[c,b,c]){
      assert.ok((await f.backup()).success)
      d.state.output=legacy&&f===b?withoutRestoreMarkers(f):f.state.output
      assert.ok((await d.replay()).success)
    }
    assert.ok(!d.rows.size||d.rows.get(1).deletedAt===400,[legacy,reverse,initial].join('/'))
    Object.assign(c.rows.get(1),{dateModified:450,deletedAt:0,summary:'restored'})
    await publishBetween(c,d)
    assert.equal(d.rows.size,1)
    assert.deepEqual([d.rows.get(1).deletedAt,d.rows.get(1).summary],[0,'restored'])
  }
})

test('partial or DOI snapshots never refill deliberately cleared fields on an older replay',async t=>{
  for(const doi of ['', '10.1234/abc'])for(const reverse of [false,true])for(const clock of [0,100]){
    const [a,b,c,d]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),doi,dateAdded:11,dateModified:clock,summary:'text',keywords:'words'})
    b.state.now=500
    c.state.now=300
    d.state.now=800
    await publishBetween(a,b)
    await publishBetween(a,c)
    Object.assign(c.rows.get(1),{dateModified:400,summary:'',keywords:''})
    for(const src of reverse?[c,b,c]:[b,c,b]){
      assert.ok((await src.backup()).success)
      d.state.output=src.state.output.trim().split('\n').map(line=>{
        const entry=JSON.parse(line)
        if(!doi&&entry.item&&src===b)delete entry.item.item.isStarred
        return JSON.stringify(entry)
      }).join('\n')+'\n'
      assert.ok((await d.replay()).success)
    }
    const row=d.rows.get(1)
    assert.deepEqual([d.rows.size,row.summary,row.keywords,row.dateModified],[1,'','',400])
  }
})

test('legacy starred edit wins over a prior reading change and a later synthetic restore',async t=>{
  for(const dateAdded of [0,11])for(const reverse of [false,true])for(const legacy of [false,true]){
    const [a,b,c,d]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded,dateModified:0})
    b.state.now=legacy?500:220
    c.state.now=300
    d.state.now=800
    await publishBetween(a,b)
    await publishBetween(a,c)
    if(!legacy)Object.assign(b.rows.get(1),{readStatus:1,dateModified:250})
    Object.assign(c.rows.get(1),{dateModified:400,isStarred:true})
    for(const src of reverse?[c,b,c]:[b,c,b]){
      assert.ok((await src.backup()).success)
      d.state.output=legacy||src===c?withoutRestoreMarkers(src):src.state.output
      assert.ok((await d.replay()).success)
    }
    const row=d.rows.get(1)
    assert.deepEqual([d.rows.size,row.dateModified,row.isStarred],[1,400,true])
  }
})

test('direct UUID replay cannot refill a deliberately cleared summary or keywords',async t=>{
  for(const clock of [0,75])for(const reverse of [false,true]){
    const [a,b,c,d]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:0,dateModified:clock,summary:'prior',keywords:'prior',isStarred:true})
    b.state.now=500
    c.state.now=300
    d.state.now=800
    await publishBetween(a,b)
    await publishBetween(a,c)
    Object.assign(c.rows.get(1),{dateModified:400,title:'new title',summary:'',keywords:'',isStarred:false})
    for(const source of reverse?[c,b,c,b]:[b,c,b,c])await publishBetween(source,d)
    assert.equal(d.rows.size,1)
    const row=d.rows.get(1)
    assert.deepEqual([row.title,row.summary,row.keywords,row.isStarred,row.dateModified],['new title','','',false,400])
  }
})

test('old UUID relay receipts preserve missing dates through title and star-only edits',async t=>{
  for(const missing of ['created','modified','both','star','star-undated'])for(const reverse of [false,true]){
    const star=missing.startsWith('star')
    const [a,b,c,d]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:missing==='modified'||missing==='star'?11:0,dateModified:missing==='created'?75:0})
    b.state.now=star?200:500
    c.state.now=300
    d.state.now=800
    await publishBetween(a,b)
    await publishBetween(a,c)
    Object.assign(c.rows.get(1),star?{dateModified:400,isStarred:true}:{dateModified:400,title:'renamed',summary:'authored'})
    for(const source of reverse?[c,b,c]:[b,c,b]){
      assert.ok((await source.backup()).success)
      d.state.output=source.state.output.trim().split('\n').map(line=>{
        const entry=JSON.parse(line)
        delete entry.restoredRevision
        delete entry.restoredCreation
        delete entry.artifactInitial
        return JSON.stringify(entry)
      }).join('\n')+'\n'
      assert.ok((await d.replay()).success)
    }
    assert.equal(d.rows.size,1,missing)
    const row=d.rows.get(1)
    if(star) assert.deepEqual([row.isStarred,row.dateModified],[true,400],missing)
    else assert.deepEqual([row.title,row.summary,row.dateModified],['renamed','authored',400],missing)
  }
})

test('receiver-assigned revision clocks do not change the logical backup digest',async t=>{
  const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
  a.add({...siblingWork(),dateAdded:0,dateModified:0})
  const original=await a.backup()
  assert.ok(original.success&&original.contentSha)
  b.state.now=500
  c.state.now=800
  await publishBetween(a,b)
  const relay=await b.backup()
  assert.equal(relay.contentSha,original.contentSha)
  c.state.output=b.state.output
  const received=await c.replay()
  assert.ok(received.success,received.message)
  assert.equal(received.contentSha,original.contentSha)
  assert.equal((await c.backup()).contentSha,original.contentSha)
  assert.equal(c.rows.get(1).dateModified,800)
  c.rows.get(1).dateModified=850
  assert.notEqual((await c.backup()).contentSha,original.contentSha)
})

test('UUID restore clocks survive two independent relays and never outrank authored edits',async t=>{
  for(const missing of ['created','modified','both','direct','sparse'])for(const reverse of [true,false]){
    const [a,b,c,d,e]=[1,2,3,4,5].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:['modified','direct'].includes(missing)?11:0,
      dateModified:missing==='created'?75:0,...(missing==='sparse'?{author:'',year:0,link:'',pages:''}:{})})
    b.state.now=500
    c.state.now=300
    d.state.now=800
    await publishBetween(a,b)
    await publishBetween(a,c)
    Object.assign(c.rows.get(1),{dateModified:400,title:'renamed',summary:'new summary',keywords:'new',isStarred:true})
    const older=missing==='direct'?a:b
    const origin=await a.db.itemSyncOrigin(1)
    for(const source of reverse?[c,older,c]:[older,c,older])await publishBetween(source,d)
    await publishBetween(d,e)
    await publishBetween(older,e)
    for(const f of [d,e]){
      assert.equal(f.rows.size,1,missing)
      assert.equal(await f.db.itemSyncOrigin(1),origin)
      const row=f.rows.get(1)
      assert.deepEqual([row.title,row.summary,row.keywords,row.isStarred,row.dateModified],
        ['renamed','new summary','new',true,400],missing)
    }
  }
})

test('direct UUID title edits accept undated originals and different restore clocks in either order',async t=>{
  for(const mode of ['tie','sparse','missing modified'])for(const reverse of [true,false]){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:mode==='missing modified'?11:0,dateModified:mode==='missing modified'?0:75,
      ...(mode==='sparse'?{year:0,author:'',link:'',pages:''}:{})})
    await publishBetween(a,b)
    const old=a.state.output
    Object.assign(b.rows.get(1),{title:'renamed',dateModified:mode==='tie'?75:200})
    assert.ok((await b.backup()).success)
    c.state.now=500
    const current=b.state.output
    for(const data of reverse?[current,old,current]:[old,current,old]){
      c.state.output=data
      assert.ok((await c.replay()).success)
      assert.equal(c.rows.size,1,mode)
    }
    assert.equal(c.rows.get(1).title,'renamed',mode)
  }
})

test('direct UUID title correction keeps one owner with no author year or URL and tied clocks',async t=>{
  for(const sparse of [true,false])for(const equal of [true,false])for(const reverse of [true,false]){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:11,dateModified:75,...(sparse?{year:0,author:'',link:'',pages:''}:{})})
    await publishBetween(a,b)
    const old=a.state.output
    Object.assign(b.rows.get(1),{title:'renamed',dateModified:equal?75:200})
    assert.ok((await b.backup()).success)
    const current=b.state.output
    for(const data of reverse?[current,old,current]:[old,current,old]){
      c.state.output=data
      assert.ok((await c.replay()).success)
      assert.equal(c.rows.size,1)
    }
    assert.equal(c.rows.get(1).title,'renamed')
  }
})

test('UUID title correction is symmetric for complete and incomplete citations',async t=>{
  for(const reverse of [true,false])for(const missing of [{},{year:0},{author:''}]){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:11,dateModified:75,...missing})
    await publishBetween(a,b)
    const old=a.state.output
    Object.assign(b.rows.get(1),{title:'renamed',dateModified:200})
    assert.ok((await b.backup()).success)
    const current=b.state.output
    for(const data of reverse?[current,old,current]:[old,current,old]){
      c.state.output=data
      assert.ok((await c.replay()).success)
      assert.equal(c.rows.size,1)
    }
    assert.equal(c.rows.get(1).title,'renamed')
  }
})

test('only a manual decision can join ambiguous pre-upgrade type edits without attachment evidence',async t=>{
  for(const v1 of [false,true])for(const mode of ['join','keep','changed','known']){
    const {f,b}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    f.add({...siblingWork(),summary:'chat',keywords:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    let queries=0
    const decide=async (title,old,next)=>{
      queries++
      assert.equal(title,f.rows.get(2).title)
      assert.match(old,/paper0/)
      assert.match(next,/paper1/)
      if(mode==='changed')Object.assign(f.rows.get(2),{dateModified:500,summary:'changed locally'})
      return mode!=='keep'
    }
    const restore=n=>{
      const rec=item(f.make({...siblingWork(),id:11,itemType:n?'book':'journalArticle',dateAdded:10,
        dateModified:200+n,keywords:'same',summary:'paper'+n}),{sourceId:11,
        notes:[{type:'note',content:'todo',dateAdded:28,dateModified:28}]})
      if(v1)return f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true,decide)
      f.transfer.readJsonlRecords=async (_,fn)=>{
        const lines=[{recordType:'header',kind:'citeora-library',schemaVersion:2},rec,
          {recordType:'end',itemCount:1,attachmentCount:0}]
        for(const [i,line] of lines.entries())await fn(JSON.stringify(line),i+1)
      }
      return f.transfer.importJsonlArchive('library.jsonl','root',{},false,true,decide)
    }
    assert.ok((await restore(0)).success)
    if(mode!=='known')await b.store.executeSql("DELETE FROM citeora_app_metadata WHERE metadataKey like 'legacyRow:%'",[])
    for(const n of [1,1,0])assert.ok((await restore(n)).success)
    assert.equal(queries,mode==='known'?0:1,mode)
    assert.equal(f.rows.size,mode==='join'||mode==='known'?2:3,mode)
    assert.equal(f.rows.get(1).summary,'chat')
    if(mode==='changed')assert.equal(f.rows.get(2).summary,'changed locally')
    if(mode==='join')assert.equal(await b.archiveHint('legacyRow:2'),'11')
  }
})

test('type changes with neither source number require confirmation beside a chat',async t=>{
  for(const v1 of [true,false])for(const action of ['join','keep','background']){
    const {f,b}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    f.add({...siblingWork(),summary:'chat',keywords:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    let queries=0
    const decide=action==='background'?undefined:async()=>{queries++;return action==='join'}
    for(const n of [0,1,1,0]){
      const rec=item(f.make({...siblingWork(),id:0,itemType:n?'book':'journalArticle',dateAdded:10,
        dateModified:200+n,keywords:'same',summary:'paper'+n}),{sourceId:0,
        notes:[{type:'note',content:'todo',dateAdded:28,dateModified:28}]})
      f.transfer.readJsonlRecords=async (_,fn)=>{
        const lines=[{recordType:'header',kind:'citeora-library',schemaVersion:2},rec,
          {recordType:'end',itemCount:1,attachmentCount:0}]
        for(const [i,line] of lines.entries())await fn(JSON.stringify(line),i+1)
      }
      const r=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true,decide):
        await f.transfer.importJsonlArchive('library.jsonl','root',{},false,true,decide)
      assert.ok(r.success,r.message)
    }
    assert.equal(queries,action==='background'?0:1)
    assert.equal(f.rows.size,action==='join'?2:3)
    assert.ok(!await b.archiveHint('legacyRow:2'))
  }
})

test('equal note clocks with different text do not authorize an unnumbered type change',async t=>{
  for(const v1 of [false,true])for(const action of ['join','keep','background'])for(const reverse of [false,true]){
    const {f,b}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    f.add({...siblingWork(),summary:'chat',keywords:'private'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    let queries=0
    const decide=action==='background'?undefined:async()=>{queries++;return action==='join'}
    for(const n of reverse?[1,0,1,0]:[0,1,0,1]){
      const rec=item(f.make({...siblingWork(),id:0,itemType:n?'book':'journalArticle',dateAdded:10,
        dateModified:200+n,keywords:'same',summary:'paper'+n}),{sourceId:0,
        notes:[{type:'note',content:'note'+n,dateAdded:28,dateModified:28}]})
      const r=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true,decide):
        await f.restore([rec],0,true,decide)
      assert.ok(r.success,r.message)
    }
    assert.equal(queries,action==='background'?0:1)
    assert.equal(f.rows.size,action==='join'?2:3)
    assert.equal(f.notes.size,2)
    assert.equal(new Set([...f.notes.values()].map(n=>n.articleId)).size,action==='join'?1:2)
  }
})

test('verified old revision recovers missing source numbers for subsequent type edits',async t=>{
  for(const v1 of [false,true])for(const different of [true,false]){
    const {f,b}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    f.add({...siblingWork(),summary:'chat',keywords:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const restore=n=>{
      const id=different&&n?12:11
      const rec=item(f.make({...siblingWork(),id,itemType:n?'book':'journalArticle',dateAdded:10,
        dateModified:200+n,keywords:'same',summary:'paper'+n}),{sourceId:id,
        notes:[{type:'note',content:'todo',dateAdded:28,dateModified:28}]})
      return v1?f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true):f.restore([rec])
    }
    assert.ok((await restore(0)).success)
    await b.store.executeSql("DELETE FROM citeora_app_metadata WHERE metadataKey like 'legacyRow:%'",[])
    for(const n of [0,1,0,1])assert.ok((await restore(n)).success)
    assert.equal(f.rows.size,different?3:2)
  }
})

test('a disputed undated ZIP cannot move to another work after a legacy relay renamed its owner',async t=>{
  for(const reverse of [false,true])for(const link of ['','https://test.com']){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),link,dateAdded:100,dateModified:55})
    a.add({...siblingWork('2'),link,dateAdded:reverse?101:100,dateModified:200,title:'renamed'})
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    const lines=a.state.output.trim().split('\n').map(JSON.parse)
    const disputed=lines.find(r=>r.item?.item.pages==='1')
    delete disputed.artifactFirstRevision
    delete disputed.artifactDisputeConfirmed
    disputed.artifactContested=true
    if(reverse)[lines[1],lines[2]]=[lines[2],lines[1]]
    b.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    Object.assign([...b.rows.values()].find(x=>x.pages==='2'),{link:'changed-again'})
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),false)
      assert.equal(await acceptsPackage(f,zip,key,row),false)
    }
  }
})

test('legacy enrichment remembers each accepted page revision across local edits',async t=>{
  for(const order of [[0,1],[1,0]])
  for(const v1 of [false,true])for(const dateAdded of [0,11])for(const relation of ['none','note','page','annotation']){
    const {f}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    const restore=n=>{
      const rec=item(f.make({...siblingWork(n?'1':''),dateAdded,summary:'v'+n,keywords:'k'+n,dateModified:100+n}),
        {notes:relation==='note'?[{type:'note',content:'shared',dateAdded:28,dateModified:28}]:[],
        ...(relation==='annotation'?{annotationsJson:'[{"id":"local"}]',annotationsModifiedTime:830}:
          relation==='page'?{readingState:{currentPage:1,lastReadTime:650}}:{})})
      return v1?f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true):f.restore([rec])
    }
    for(const n of order)assert.ok((await restore(n)).success)
    assert.equal(f.rows.size,1)
    assert.equal(f.rows.get(1).pages,'1')
    Object.assign(f.rows.get(1),{itemType:'book',summary:'local edit',dateModified:500})
    for(const n of [1,0,1]){
      assert.ok((await restore(n)).success)
      assert.equal(f.rows.size,1,JSON.stringify({v1,dateAdded,relation,n}))
      assert.equal(f.rows.get(1).summary,'local edit')
    }
  }
})

test('an occupied attachment ID does not split a verified remapped PDF revision',async t=>{
  for(const tagged of [true,false])
  for(const order of [[0,1],[1,0]])for(const mode of ['progress','annotation','none','different']){
    const {f,b}=archiveCitationFixture(t)
    const taggedItems=new Set(),tag={id:1,name:'same tag'}
    f.db.queryTagByName=()=>tag
    f.db.addArticleTag=id=>{const added=!taggedItems.has(id);taggedItems.add(id);return added}
    f.db.queryTagsByArticleId=id=>taggedItems.has(id)?[tag]:[]
    let next=0
    f.storage.generateHexId=()=> 'bcdf123'+(++next)
    f.storage.saveFileToHexStorage=(id,path,fileName,itemId)=>{
      const local='local/'+id+'/'+fileName
      f.files.set(local,f.files.get(path))
      return {id,path:local,fileName,itemId,fileSize:f.files.get(local).length}
    }
    f.add({...siblingWork(),summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    f.attachments.push({itemId:1,id:'abcd1234',fileName:'foreign.pdf',path:'x'})
    f.files.set('x','other'.repeat(101))
    for(const n of order.concat(order)){
      const bytes=mode==='different'&&n?'xyz'.repeat(101):'pdf'.repeat(101)
      f.files.set('root/paper.pdf',bytes)
      const rec=item(f.make({...siblingWork(),id:11,dateAdded:121,dateModified:200+n,keywords:'k'+n,summary:'same'}),
        {sourceId:11,tags:tagged?[tag]:[],attachments:[{attachment:{id:'abcd1234',fileName:'paper.pdf'},relativePath:'paper.pdf',sha256:sha(bytes)}],
         notes:[{type:'note',content:'shared',dateAdded:28,dateModified:28}],
         ...(mode==='progress'?{readingState:{currentPage:1+n,lastReadTime:650+n}}:
           mode==='annotation'?{annotationsJson:JSON.stringify([{id:'a'+n}]),annotationsModifiedTime:830+n}:{})})
      const result=await f.restore([rec],1)
      assert.ok(result.success,result.message)
    }
    assert.equal(f.rows.size,mode==='different'?3:2,mode)
    assert.equal(f.attachments.length,f.rows.size)
    assert.equal(f.attachments[0].itemId,1)
    assert.equal(f.files.get('x'),'other'.repeat(101))
    if(mode==='progress')assert.equal(f.state.reading.currentPage,2)
    if(mode==='annotation')assert.equal((await f.db.queryPdfAnnotationSnapshot(2)).annotationsJson,'[{"id":"a1"}]')
  }
})

test('a verified remapped PDF keeps its owner across tag changes and absent notes',async t=>{
  for(const upgrade of [false,true])for(const order of [[0,1],[1,0]])for(const tagged of [0,1])for(const notes of [true,false]){
    const {f,b}=archiveCitationFixture(t)
    f.add({...siblingWork(),summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const tag={id:1,name:'tag'},taggedItems=new Set()
    f.db.queryTagByName=()=>tag
    f.db.addArticleTag=id=>{const added=!taggedItems.has(id);taggedItems.add(id);return added}
    f.db.queryTagsByArticleId=id=>taggedItems.has(id)?[tag]:[]
    f.attachments.push({itemId:1,id:'abcd1234',fileName:'foreign.pdf',path:'x'})
    f.files.set('x','other'.repeat(101))
    const bytes=libraryFixture('revisionHistory',t).initial
    f.files.set('root/paper.pdf',bytes)
    let next=0
    f.storage.generateHexId=()=> 'bcdf123'+(++next)
    f.storage.saveFileToHexStorage=(id,path,fileName,itemId)=>{
      const local='local/'+id+'/'+fileName
      f.files.set(local,f.files.get(path))
      return {id,path:local,fileName,itemId,fileSize:f.files.get(local).length}
    }
    let purged=false
    for(const n of order.concat(order)){
      const rec=item(f.make({...siblingWork(),id:11,dateAdded:121,dateModified:200+n,keywords:'k'+n,summary:'same'}),
        {sourceId:11,tags:n===tagged?[tag]:[],attachments:[{attachment:{id:'abcd1234',fileName:'paper.pdf'},relativePath:'paper.pdf',sha256:sha(bytes)}],
         notes:notes?[{type:'note',content:'shared',dateAdded:28,dateModified:28}]:[],
         annotationsJson:JSON.stringify([{id:'a'+n}]),annotationsModifiedTime:830+n})
      const result=await f.restore([rec],1)
      assert.ok(result.success,result.message)
      if(upgrade&&!purged){
        await b.store.executeSql("DELETE FROM citeora_app_metadata WHERE metadataKey like 'legacyAttachment:%'",[])
        f.attachments.splice(0,1)
        purged=true
      }
    }
    assert.equal(f.rows.size,2)
    assert.equal(f.attachments.length,upgrade?1:2)
    assert.ok(taggedItems.has(2))
    assert.equal((await f.db.queryPdfAnnotationSnapshot(2)).annotationsJson,'[{"id":"a1"}]')
  }
})

test('verified remapped PDF keeps its owner across note edits, clock changes and collections',async t=>{
  const bytes=libraryFixture('revisionHistory',t).initial
  for(const mode of ['edit','clock','collection'])for(const order of [[0,1],[1,0]]){
    const {f,b}=archiveCitationFixture(t)
    const readNotes=f.db.queryNotesByArticleId,update=f.db.store.update
    f.db.queryNotesByArticleId=id=>readNotes(id).map(n=>({...n,clone(){return {...this}}}))
    f.db.requireActiveNoteOwnerUnlocked=id=>assert.equal(f.rows.get(id)?.deletedAt,0)
    f.db.store.update=(values,where)=>{
      if(where.table!=='notes')return update(values,where)
      const note=f.notes.get(where.id)
      if(!note||Object.keys(where).some(k=>k!=='table'&&note[k]!==where[k]))return 0
      Object.assign(note,values)
      return 1
    }
    f.add({...siblingWork(),summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const tag={id:1,name:'same tag'},tagged=new Set(),members=new Set(),category={id:1,name:'papers',parentId:0,sortOrder:0}
    f.db.queryAllCollections=()=>[category]
    f.db.addArticleToCollection=(id,c)=>{assert.equal(c,1);const added=!members.has(id);members.add(id);return added}
    f.db.queryCollectionIdsByArticleId=id=>members.has(id)?[1]:[]
    f.db.queryTagByName=()=>tag
    f.db.addArticleTag=id=>{const added=!tagged.has(id);tagged.add(id);return added}
    f.db.queryTagsByArticleId=id=>tagged.has(id)?[tag]:[]
    f.attachments.push({itemId:1,id:'abcd1234',fileName:'foreign.pdf',path:'x'})
    f.files.set('x','other'.repeat(101))
    f.files.set('root/paper.pdf',bytes)
    let next=0
    f.storage.generateHexId=()=> 'bcdf123'+(++next)
    f.storage.saveFileToHexStorage=(id,path,fileName,itemId)=>{
      const local='local/'+id+'/'+fileName
      f.files.set(local,f.files.get(path))
      return {id,path:local,fileName,itemId,fileSize:f.files.get(local).length}
    }
    for(const n of order.concat(order)){
      const rec=item(f.make({...siblingWork(),id:11,dateAdded:121,dateModified:200+n,keywords:'k'+n,summary:'same'}),
        {sourceId:11,tags:[tag],collectionIds:mode==='collection'?[1]:[],
         attachments:[{attachment:{id:'abcd1234',fileName:'paper.pdf'},relativePath:'paper.pdf',sha256:sha(bytes)}],
         notes:[{type:'note',content:mode==='edit'?'note'+n:'same',dateAdded:28,dateModified:mode==='collection'?28:28+n}],
         annotationsJson:JSON.stringify([{id:'a'+n}]),annotationsModifiedTime:830+n})
      const result=await f.restore([{recordType:'collection',collection:category},rec],1)
      assert.ok(result.success,result.message)
    }
    assert.equal(f.rows.size,2,mode)
    assert.equal(f.attachments.length,2)
    assert.ok([...f.notes.values()].every(note=>note.articleId===2))
    assert.equal(f.notes.size,mode==='edit'?2:1)
    if(mode==='clock')assert.equal([...f.notes.values()][0].dateModified,29)
    assert.equal(f.files.get('x'),'other'.repeat(101))
    if(mode==='collection')assert.deepEqual([...members],[2])
    assert.equal((await f.db.queryPdfAnnotationSnapshot(2)).annotationsJson,'[{"id":"a1"}]')
  }
})

test('independent source IDs beside a chat stay separate despite identical note clocks and keywords',async t=>{
  for(const upgrade of [true,false])
  for(const v1 of [false,true])for(const order of [[0,1],[1,0]]){
    const {f,b}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    f.add({...siblingWork(),summary:'chat',keywords:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const records=[0,1].map(n=>item(f.make({...siblingWork(),id:11+n,itemType:n?'book':'journalArticle',
      dateAdded:10,dateModified:200+n,keywords:'same',summary:'paper'+n}),{sourceId:11+n,
      notes:[{type:'note',content:'todo',dateAdded:28,dateModified:28}]}))
    for(const part of [[order[0]],[order[1]],order,[...order].reverse()]){
      const batch=part.map(i=>records[i])
      const r=v1?await f.transfer.importArchiveData({items:batch.map(x=>x.item),collections:[]},'',{},'',true):await f.restore(batch)
      assert.ok(r.success,r.message)
      if(upgrade)await b.store.executeSql("DELETE FROM citeora_app_metadata WHERE metadataKey like 'legacyRow:%'",[])
    }
    assert.deepEqual([...f.rows.values()].map(x=>x.summary).sort(),['chat','paper0','paper1'])
    assert.equal(new Set([...f.notes.values()].map(n=>n.articleId)).size,2)
  }
})

test('an undated ZIP through a legacy relay only matches a unique unchanged synthetic date',async t=>{
  for(const mode of ['unique','newer','dated','sibling','different','real date']){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:mode==='real date'?10:100,dateModified:55})
    if(mode==='sibling')a.add({...siblingWork('2'),dateAdded:100})
    const zip=item({...a.rows.get(1),dateAdded:mode==='dated'?100:0,dateModified:mode==='newer'?56:55,
      keywords:mode==='different'?'other':''},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    b.state.output=a.state.output.trim().split('\n').map(l=>{
      const r=JSON.parse(l)
      if(r.item){delete r.artifactFirstRevision;r.artifactContested=true;delete r.artifactDisputeConfirmed}
      return JSON.stringify(r)
    }).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    if(mode==='sibling')Object.assign([...b.rows.values()].find(x=>x.pages==='2'),{title:'renamed'})
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),mode==='unique',mode)
      assert.equal(await acceptsPackage(f,zip,key,row),mode==='unique',mode)
    }
  }
})

test('pre-receipt anonymous replays require an earlier parent and fully corroborated children',async t=>{
  for(const link of ['', 'https://test.com'])for(const change of ['none','date','note','newer','pages','annotation']){
    const {f}=archiveCitationFixture(t)
    f.add({...siblingWork(),link,dateAdded:11,itemType:'book',summary:'local edit',dateModified:500})
    await f.db.insertNote(1,'shared',28,28,'item')
    const legacy=item(f.make({...siblingWork(),link,dateAdded:change==='date'?10:11,pages:change==='pages'?'2':'1',
      summary:'original',dateModified:change==='newer'?600:100}),
      {notes:[{type:'note',content:change==='note'?'other':'shared',dateAdded:28,dateModified:28}],
       ...(change==='annotation'?{annotationsJson:'[{"id":"other"}]',annotationsModifiedTime:830}:{})})
    for(let i=0;i<2;i++)assert.ok((await f.restore([legacy])).success)
    assert.equal(f.rows.size,change==='none'?1:2,change)
    assert.equal(f.rows.get(1).summary,'local edit')
    assert.equal(await f.db.queryPdfAnnotationSnapshot(1),null)
  }
})

test('a missing abstract cannot join independent anonymous types with different creation dates',async t=>{
  for(const mode of ['seq','batch','v1'])for(const reverse of [false,true])for(const link of ['', 'https://test.com']){
    const {f}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    const records=[0,1].map(n=>item(f.make({...siblingWork(),link,id:11+n,itemType:n?'book':'journalArticle',
      dateAdded:10+n,dateModified:200+n,keywords:'',summary:n?'other':''}),{sourceId:11+n,
      notes:[{type:'note',content:'n'+n,dateAdded:28+n,dateModified:28+n}],
      annotationsJson:JSON.stringify([{id:'ann'+n}]),annotationsModifiedTime:830+n}))
    if(reverse)records.reverse()
    for(let i=0;i<2;i++){
      if(mode==='seq'){for(const rec of records)assert.ok((await f.restore([rec])).success)}
      else if(mode==='batch')assert.ok((await f.restore(records)).success)
      else assert.ok((await f.transfer.importArchiveData({items:records.map(x=>x.item),collections:[]},'',{},'',true)).success)
      records.reverse()
      assert.equal(f.rows.size,2)
      assert.equal(f.notes.size,2)
      for(const note of f.notes.values()){
        const n=Number(note.content[1])
        assert.equal(f.rows.get(note.articleId).itemType,n?'book':'journalArticle')
        assert.equal((await f.db.queryPdfAnnotationSnapshot(note.articleId)).annotationsJson,JSON.stringify([{id:'ann'+n}]))
      }
    }
  }
})

test('keyword edits with a shared note can update progress and annotations in either order',async t=>{
  for(const order of [[0,1],[1,0]])for(const related of [true,false])for(const first of [true,false]){
    const {f,b}=archiveCitationFixture(t)
    f.add({...siblingWork(),summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const records=[0,1].map(n=>item(f.make({...siblingWork(),dateAdded:121,dateModified:200+n,keywords:'k'+n}),
      {notes:[{type:'note',content:related?'common':'n'+n,dateAdded:28,dateModified:28}],
      ...((n||first)?{annotationsJson:JSON.stringify([{id:'a'+n}]),annotationsModifiedTime:830+n,
         readingState:{currentPage:1+n,lastReadTime:650+n}}:{})}))
    for(const i of order.concat(order))assert.ok((await f.restore([records[i]])).success)
    assert.equal(f.rows.size,related?2:3)
    assert.equal(f.notes.size,related?1:2)
    const row=[...f.rows.values()].find(x=>x.keywords==='k1')
    assert.equal((await f.db.queryPdfAnnotationSnapshot(row.id)).annotationsJson,'[{"id":"a1"}]')
    if(related)assert.equal(f.state.reading.currentPage,2)
  }
})

test('a legacy ZIP with no creation time still belongs to the unique original after relay',async t=>{
  for(const peers of [false,true])for(const omit of [true,false]){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:0})
    const zip=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
    if(omit)delete zip.item.item.dateAdded
    if(peers)a.add({...siblingWork('2'),dateAdded:0})
    assert.ok((await a.backup()).success)
    b.state.output=a.state.output.trim().split('\n').map(line=>{
      const r=JSON.parse(line)
      delete r.artifactFirstRevision
      delete r.artifactContested
      if(omit&&r.item)delete r.item.item.dateAdded
      return JSON.stringify(r)
    }).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),!peers)
      assert.equal(await acceptsPackage(f,zip,key,row),!peers)
    }
  }
})

test('a later competing citation prevents an unverified ZIP tie even after the competitor is renamed',async t=>{
  for(const dateAdded of [0,10])for(const verified of [false,true]){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded})
    const zip=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    b.state.output=a.state.output.trim().split('\n').map(l=>{
      const r=JSON.parse(l)
      if(!verified)delete r.artifactFirstRevision
      return JSON.stringify(r)
    }).join('\n')+'\n'
    assert.ok((await b.replay()).success)
    b.add({...siblingWork('2'),dateAdded:b.rows.get(1).dateAdded})
    const row=b.rows.get(1),key=await b.transfer.artifactIdentity(row)
    assert.equal(await acceptsPackage(b,zip,key,row),verified)
    Object.assign(b.rows.get(2),{title:'rename'})
    assert.equal(await acceptsPackage(b,zip,key,row),verified)
    await publishBetween(b,c)
    const remote=[...c.rows.values()].find(x=>x.pages==='1')
    assert.equal(await acceptsPackage(c,zip,await c.transfer.artifactIdentity(remote),remote),verified)
  }
})

test('an explicit ZIP dispute supersedes an inferred owner before a peer rename',async t=>{
  const [a,b,c,d]=[1,2,3,4].map(()=>archiveCitationFixture(t).f)
  const work={...siblingWork(),keywords:'old',dateAdded:10}
  a.add(work)
  const old=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
  Object.assign(a.rows.get(1),{pages:'2',keywords:'modified',dateModified:150})
  d.add(work)
  assert.ok((await d.backup()).success)
  const legacy=d.state.output.trim().split('\n').map(line=>{
    const r=JSON.parse(line)
    delete r.artifactFirstRevision
    return JSON.stringify(r)
  }).join('\n')+'\n'
  for(const f of [a,b]){
    f.state.output=legacy
    assert.ok((await f.replay()).success)
  }
  await publishBetween(a,b)
  assert.ok(a.state.output.includes('"artifactContested":true'))
  b.state.output=legacy
  assert.ok((await b.replay()).success)
  Object.assign([...b.rows.values()].find(x=>x.pages==='2'),{title:'renamed',dateModified:220})
  await publishBetween(b,c)
  for(const f of [b,c]){
    const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
    assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(old),key,row),false)
    assert.equal(await acceptsPackage(f,old,key,row),false)
  }
})

test('keyword revisions retain a corroborated note and admit later notes in either order',async t=>{
  for(const order of [[0,1],[1,0]])for(const summary of [false,true])for(const extra of [true,false]){
    const {f,b}=archiveCitationFixture(t)
    f.add({...siblingWork(),summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const records=[0,1].map(n=>item(f.make({...siblingWork(),dateAdded:121,dateModified:200+n,
      keywords:'k'+n,summary:summary?'version'+n:'same'}),
      {notes:(extra&&n?['common','more']:['common']).map((content,i)=>({content,dateAdded:28+i,dateModified:28+i,type:'note'}))}))
    for(const n of order.concat(order))assert.ok((await f.restore([records[n]])).success)
    assert.equal(f.rows.size,2)
    assert.equal(f.rows.get(2).keywords,'k1')
    assert.deepEqual([...f.notes.values()].map(n=>n.articleId),extra?[2,2]:[2])
  }
})

test('an old copy without replay markers can corroborate matching annotations and reading position',async t=>{
  for(const progress of [true,false])for(const different of [true,false])for(const dateAdded of [0,11]){
    const {f,b}=archiveCitationFixture(t)
    f.add({...siblingWork(),summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const record=value=>item(f.make({...siblingWork(),dateAdded,summary:'original',dateModified:100}),{
      notes:[{type:'note',content:'shared',dateAdded:28,dateModified:28}],
      ...(progress?{readingState:{currentPage:value,lastReadTime:650}}:
        {annotationsJson:JSON.stringify([{id:value}]),annotationsModifiedTime:830})})
    assert.ok((await f.restore([record(1)])).success)
    await b.store.executeSql("DELETE FROM citeora_app_metadata WHERE metadataKey like 'legacy%'",[])
    Object.assign(f.rows.get(2),{summary:'local edit',dateModified:500})
    for(let i=0;i<2;i++)assert.ok((await f.restore([record(different?2:1)])).success)
    assert.equal(f.rows.size,different?3:2)
    assert.equal(f.rows.get(2).summary,'local edit')
    if(!progress)assert.equal((await f.db.queryPdfAnnotationSnapshot(2)).annotationsJson,'[{"id":1}]')
  }
})

test('anonymous citations stay separate in one batch and after metadata-only imports',async t=>{
  for(const chat of [true,false])for(const mode of ['v1','jsonl','metadata'])for(const reverse of [false,true])for(const common of [true,false]){
    const {f,b}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    if(chat){
      f.add({...siblingWork(),summary:'chat'})
      await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    }
    const pair=['journalArticle','book'].map((itemType,i)=>item(f.make({...siblingWork(),id:11+i,
      itemType,keywords:common?'':'k'+i,summary:'paper'+i,dateModified:60+i}),{sourceId:11+i,
      notes:[{type:'note',content:'n'+i,dateAdded:20+i,dateModified:20+i}],
      annotationsJson:JSON.stringify([{id:i}]),annotationsModifiedTime:800+i}))
    if(reverse)pair.reverse()
    const apply=async records=>{
      const r=mode==='v1'?await f.transfer.importArchiveData({items:records.map(x=>x.item),collections:[]},'',{},'',true):
        await f.restore(records)
      assert.ok(r.success,r.message)
    }
    if(mode==='metadata'){
      await apply([pair[0]])
      await apply([item({...pair[1].item.item})])
      await apply([pair[1]])
    }else await apply(pair)
    await apply([...pair].reverse())
    assert.equal(f.rows.size,chat?3:2,mode)
    assert.equal(f.notes.size,2)
    for(const n of f.notes.values()){
      const i=Number(n.content[1])
      assert.equal(f.rows.get(n.articleId).summary,'paper'+i)
      assert.equal((await f.db.queryPdfAnnotationSnapshot(n.articleId)).annotationsJson,JSON.stringify([{id:i}]))
    }
  }
})

test('unseen children and changed keywords cannot identify an independent anonymous work by time',async t=>{
  for(const order of [[0,1],[1,0]]){
    const {f,b}=archiveCitationFixture(t)
    f.add({...siblingWork(),summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const records=['journalArticle','book'].map((itemType,i)=>item(f.make({...siblingWork(),itemType,
      keywords:'distinct'+i,summary:'work'+i,dateModified:60+i}),
      {notes:[{type:'note',content:'note'+i,dateAdded:28+i,dateModified:28+i}]}))
    for(const i of order.concat(order))assert.ok((await f.restore([records[i]])).success)
    assert.equal(f.rows.size,3)
    for(const n of f.notes.values())assert.equal(f.rows.get(n.articleId).summary,'work'+n.content.slice(-1))
    assert.equal(f.notes.size,2)
  }
})

test('alternating metadata-only backups remember previous revisions independently of their children',async t=>{
  for(const title of ['title','']){
    const {f,b}=archiveCitationFixture(t)
    f.add({...siblingWork(),title:'title',summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    for(const n of [0,1,0,1,2,1,0,2,...Array.from({length:34},(_,i)=>i+3),1,36]){
      const record=item(f.make({...siblingWork(),title,summary:'revision'+n,dateModified:60+n}))
      const r=await f.restore([record])
      assert.ok(r.success,r.message)
      assert.equal(f.rows.size,2)
    }
    assert.equal(f.rows.get(2).summary,'revision36')
  }
})

test('newest-first metadata and keyword-only revisions reuse the untouched legacy owner',async t=>{
  for(const field of ['summary','keywords'])for(const order of [[1,0,1,0],[0,1,0,1]])for(const summary of ['chat','version1','']){
    const {f,b}=archiveCitationFixture(t)
    f.add({...siblingWork(),summary})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    for(const n of order){
      const r=await f.restore([item(f.make({...siblingWork(),[field]:'version'+n,dateModified:60+n}))])
      assert.ok(r.success,r.message)
      assert.equal(f.rows.size,2)
    }
    assert.equal(f.rows.get(2)[field],'version1')
    assert.equal(f.rows.get(1).summary,summary)
  }
})

test('an exact legacy replay still finds a sparse copy after bibliographic enrichment',async t=>{
  for(const edit of [{year:2001},{author:'Mary'},{pages:'2'},{doi:'10.7777/a'}]){
    const {f,b}=archiveCitationFixture(t)
    const work={...siblingWork(),year:0,author:'',dateAdded:31,summary:'old'}
    f.add(work)
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const record=item(f.make({...work,dateModified:60}),{notes:[{type:'note',content:'imported',dateAdded:38,dateModified:38}]})
    assert.ok((await f.restore([record])).success)
    Object.assign(f.rows.get(2),edit,{summary:'edited',dateModified:500})
    for(let i=0;i<2;i++)assert.ok((await f.restore([record])).success)
    assert.equal(f.rows.size,2)
    assert.equal(f.rows.get(2).summary,'edited')
    for(const [field,value] of Object.entries(edit))assert.equal(f.rows.get(2)[field],value)
    assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[2])
  }
})

test('a proven legacy replay still addresses its enriched owner after the original chat is removed',async t=>{
  for(const edit of [{year:2001},{author:'Mary'},{pages:'2'},{doi:'10.7777/a'}]){
    const {f,b}=archiveCitationFixture(t)
    const work={...siblingWork(),year:0,author:'',dateAdded:31,summary:'old'}
    f.add(work)
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const record=item(f.make({...work,dateModified:60}),{notes:[{type:'note',content:'imported',dateAdded:38,dateModified:38}]})
    assert.ok((await f.restore([record])).success)
    Object.assign(f.rows.get(2),edit,{summary:'edited',dateModified:500})
    await b.store.executeSql('DELETE FROM ai_chats WHERE articleId=1',[])
    for(let i=0;i<2;i++)assert.ok((await f.restore([record])).success)
    assert.equal(f.rows.size,2)
    assert.equal(f.rows.get(1).dateModified,55)
    assert.equal(f.rows.get(2).summary,'edited')
    assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[2])
  }
})

test('editing a sparse legacy summary beside a chat still permits a proven replay',async t=>{
  for(const title of ['title',''])for(const link of ['https://test.com',''])for(const summary of ['original','other']){
    if(!title&&!link)continue
    const {f,b}=archiveCitationFixture(t)
    const work={...siblingWork(),link,year:0,author:'',summary:'original'}
    f.add({...work,title:'title',summary})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const record=item(f.make({...work,title,dateModified:60}),
      {notes:[{type:'note',content:'imported',dateAdded:8,dateModified:8}]})
    for(let i=0;i<3;i++){
      assert.ok((await f.restore([record])).success)
      assert.equal(f.rows.size,2)
      assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[2])
      Object.assign(f.rows.get(2),{dateModified:500,summary:'edited'})
    }
  }
})

test('a legacy copy beside a chat can receive revisions and replays after local edits',async t=>{
  const {f,b:db}=archiveCitationFixture(t)
  f.add({...siblingWork(),summary:'chat'})
  await db.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
  const records=[0,1,2].map(i=>item(f.make({...siblingWork(),dateModified:60+i,summary:'revision'+i,
    itemType:i===1?'book':'journalArticle'}),{notes:[{type:'note',content:'note'+i,dateAdded:8,dateModified:8}]}))
  let confirmations=0
  for(const record of records)assert.ok((await f.restore([record],0,true,async()=>{confirmations++;return true})).success)
  assert.ok(confirmations>0)
  Object.assign(f.rows.get(2),{dateModified:500,summary:'user edit'})
  assert.ok((await f.restore([records[0]])).success)
  assert.equal(f.rows.size,2)
  assert.equal(f.rows.get(1).summary,'chat')
  assert.equal(f.rows.get(2).summary,'user edit')
  assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[2,2,2])
})

test('V1 and JSONL backups reuse the same independent legacy copy beside a chat',async t=>{
  for(const firstV1 of [true,false]){
    const {f,b:db}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    f.add({...siblingWork(),summary:'local'})
    await db.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const legacy=item(f.make({...siblingWork(),dateModified:60,summary:'imported'}),
      {notes:[{type:'note',content:'foreign note',dateAdded:8,dateModified:8}]})
    for(const v1 of [firstV1,!firstV1,firstV1]){
      const result=v1?await f.transfer.importArchiveData({items:[legacy.item],collections:[]},'',{},'',true):
        await f.restore([legacy])
      assert.ok(result.success,result.message)
      assert.equal(f.rows.size,2)
      assert.equal(f.rows.get(1).summary,'local')
      assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[2])
      Object.assign(f.rows.get(2),{dateModified:500,summary:'user edit'})
    }
    assert.equal(f.rows.get(2).summary,'user edit')
  }
})

test('a legacy replay marker cannot claim a different origin or a newly created anonymous record',async t=>{
  for(const withOrigin of [true,false]){
    const {f,b:db}=archiveCitationFixture(t)
    f.add({...siblingWork(),summary:'local'})
    await db.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    const legacy=item(f.make({...siblingWork(),summary:'first',dateModified:60}),
      {notes:[{type:'note',content:'first',dateAdded:8,dateModified:8}]})
    assert.ok((await f.restore([legacy])).success)
    Object.assign(f.rows.get(2),{dateModified:500,summary:'user edit'})
    const independent=item(f.make({...siblingWork(),summary:'independent',dateAdded:withOrigin?1:120,dateModified:600}),
      {notes:[{type:'note',content:'second',dateAdded:500,dateModified:500}]})
    if(withOrigin)independent.origin=require('node:crypto').randomUUID()
    for(let i=0;i<2;i++){
      assert.ok((await f.restore([independent])).success)
      assert.ok((await f.restore([legacy])).success)
      assert.equal(f.rows.size,3)
      assert.equal(f.rows.get(2).summary,'user edit')
      assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[2,3])
    }
  }
})

test('legacy records without origin preserve independent AI chats across repeated restores',async t=>{
  const {f,b:db}=archiveCitationFixture(t)
  f.add(siblingWork())
  await db.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
  const legacy=item(f.make(siblingWork()),{notes:[{type:'note',content:'foreign',dateAdded:8,dateModified:8}]})
  for(let i=0;i<3;i++){
    assert.ok((await f.restore([legacy])).success)
    assert.equal(f.rows.size,2)
    assert.deepEqual([...f.notes.values()].map(n=>n.articleId),[2])
    assert.ok(await db.hasArticleChat(1))
  }
})

test('a single unbound incoming origin cannot claim an independent local AI chat',async t=>{
  for(const deleted of [false,true]){
    const a=archiveCitationFixture(t).f,{f:b,b:db}=archiveCitationFixture(t)
    a.add(siblingWork());a.add(siblingWork());b.add(siblingWork())
    await db.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    await a.db.insertNote(2,'foreign note',50,50,'note')
    if(deleted)a.rows.get(1).deletedAt=120
    else a.rows.delete(1)
    await publishBetween(a,b)
    await publishBetween(a,b)
    assert.equal(b.rows.size,2)
    assert.equal(b.rows.get(1).deletedAt,0)
    assert.equal(await b.db.itemBySyncOrigin(await a.db.itemSyncOrigin(2)),2)
    assert.deepEqual([...b.notes.values()].map(n=>n.articleId),[2])
  }
})

test('AI conversations and historical device bindings cannot be assigned by sibling order',async t=>{
  for(const reverse of [false,true])for(const mode of ['chat','relay']){
    const a=archiveCitationFixture(t).f,{f:b,b:db}=archiveCitationFixture(t),c=archiveCitationFixture(t).f
    a.add(siblingWork());a.add(siblingWork());b.add(siblingWork())
    for(const id of [1,2])await a.db.insertNote(id,'from '+id,50,50,'note')
    if(mode==='chat')await db.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    else await publishBetween(b,c)
    await replaySiblings(a,b,reverse)
    await replaySiblings(a,b,!reverse)
    if(mode==='relay'){
      c.rows.get(1).deletedAt=120
      await publishBetween(c,b)
      assert.equal(b.rows.get(1).deletedAt,120)
    }
    assert.equal(b.rows.size,3)
    for(const id of [1,2]){
      const owner=await b.db.itemBySyncOrigin(await a.db.itemSyncOrigin(id))
      assert.notEqual(owner,1)
      assert.equal(b.rows.get(owner).deletedAt,0)
      assert.equal([...b.notes.values()].find(n=>n.content==='from '+id).articleId,owner)
    }
  }
})

async function acceptsPackage(f,record,key,target){
  const lines=[{recordType:'header',kind:'citeora-library',schemaVersion:2},record,
    {recordType:'end',itemCount:1,attachmentCount:1}]
  f.transfer.readJsonlRecords=async (_,fn)=>{
    for(const [i,line] of lines.entries())await fn(JSON.stringify(line),i+1)
  }
  return !!await f.transfer.readItemPackage('root',key,{},target)
}

test('public artifacts cannot replace a sibling after purge, deletion or a citation edit',async t=>{
  for(const mode of ['removed','edited','purged','sparse']){
    const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f
    const work=mode==='sparse'?{...siblingWork(),year:0,author:'',summary:'x'}:siblingWork()
    a.add(work);a.add(work)
    const packages=[]
    for(const id of [1,2]){
      const origin=await a.db.ensureItemSyncKey(id)
      packages.push({...item({...a.rows.get(id)},{attachments:[{id:'p'+id}]}),origin})
    }
    const base=a.transfer.publicItemIdentity(a.rows.get(1))
    const scoped=await a.transfer.artifactIdentity(a.rows.get(2))
    if(mode==='edited')a.rows.get(1).pages='3'
    else if(mode==='purged')a.rows.delete(1)
    else a.rows.get(1).deletedAt=120
    await publishBetween(a,b)
    const target=b.rows.get(await b.db.itemBySyncOrigin(packages[1].origin))
    const sync=artifactSync(b),expected=await sync.identityKeyFor(target)
    const remote=new Map([[await sync.metaPathFor(base),JSON.stringify(packages[0])],
      [await sync.metaPathFor(scoped),JSON.stringify(packages[1])]])
    const client={getText:p=>remote.has(p)?{ok:true,bodyText:remote.get(p)}:null}
    const selected=await sync.readItemMetadata(client,target,expected)
    assert.equal(JSON.parse(selected.bodyText).origin,packages[1].origin)
    assert.equal(await acceptsPackage(b,packages[0],expected,target),false)
    assert.equal(await acceptsPackage(b,packages[1],expected,target),true)
    if(mode==='removed'||mode==='sparse'){
      assert.equal(expected,scoped)
      assert.equal(b.db.queryRemoteDeletes().length,1)
      const c=archiveCitationFixture(t).f
      await publishBetween(b,c)
      assert.equal(await c.transfer.artifactIdentity(c.rows.get(1)),scoped)
    }
  }
})

test('anonymous ZIPs check the archived work and keep collision evidence even without an attachment lookup',async t=>{
  for(const sharedBackup of [false,true]){
    const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f
    a.add({...siblingWork(),summary:'original'})
    const old=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    a.add({...siblingWork(),summary:sharedBackup?'original':'other paper'})
    if(sharedBackup)assert.ok((await a.backup()).success)
    a.rows.get(1).pages='2'
    await publishBetween(a,b)
    for(const f of [a,b]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(old),key,row),false)
      assert.equal(await acceptsPackage(f,old,key,row),false)
    }
  }
})

test('a reused citation cannot adopt an anonymous ZIP with conflicting creation or keyword evidence',async t=>{
  for(const moved of [false,true])for(const changed of [{keywords:'other'},{dateAdded:20},
    {summary:'other paper',dateModified:100},{keywords:'other',dateModified:100}]){
    const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f
    const work={...siblingWork(),keywords:'original',dateAdded:10}
    a.add(work)
    const old=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    a.add({...work,...changed})
    if(moved)a.rows.get(1).pages='2'
    else a.rows.delete(1)
    await publishBetween(a,b)
    for(const f of [a,b]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(old),key,row),false)
      assert.equal(await acceptsPackage(f,old,key,row),false)
    }
  }
})

test('a local citation edit records the old normalized attachment address before first publication',async t=>{
  const {db,DBHelper:b}=libraryFixture('fixture',t)
  db.prepare('INSERT INTO local_articles(title,author,year,link,pages,keywords,dateAdded,dateModified) VALUES(?,?,?,?,?,?,10,55)')
    .run(' e\u0301',' A, B ',2020,'https://test.com','1','kw')
  const before=await b.queryLiteratureItemById(1)
  const hash=require('node:crypto').createHash('sha256').update(fixture().transfer.publicItemIdentity(before)).digest('hex')
  await b.updateLiteratureItem({...before,pages:'2'})
  assert.equal((await b.queryLiteratureItemById(1)).pages,'2')
  assert.equal(await b.artifactAddressConflict(2,hash),true)
  assert.equal(await b.artifactAddressConflict(1,hash),false)
})

test('anonymous ZIPs cannot follow a reused address before first publication or on a receiving device',async t=>{
  for(const mode of ['unregistered','receiver','before export'])for(const edit of [{keywords:'other'},{summary:'other'}]){
    const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f
    const work={...siblingWork(),keywords:'original',dateAdded:10}
    a.add(work)
    const old=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
    if(mode!=='unregistered')await publishBetween(a,b)
    const f=mode==='receiver'?b:a
    f.rows.get(1).pages='2'
    f.add({...work,...edit,dateModified:200})
    if(mode==='receiver')f.rows.get(1).title='renamed'
    if(mode!=='before export')assert.ok((await f.backup()).success)
    const row=f.rows.get(2),key=await f.transfer.artifactIdentity(row)
    assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(old),key,row),false,mode)
    assert.equal(await acceptsPackage(f,old,key,row),false,mode)
  }
})

test('a registered anonymous ZIP survives an independent page sibling but a late UUID cannot claim it',async t=>{
  for(const registered of [false,true])for(const changed of ['summary','keywords']){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    const work={...siblingWork(),keywords:'old',dateAdded:10}
    a.add(work)
    const old=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
    if(registered){
      assert.ok((await a.backup()).success)
      a.add({...work,pages:'2'})
      Object.assign(a.rows.get(1),{[changed]:'edited',dateModified:200})
    }else{
      // Reconstruct a library edited before the client tracked ownership.
      Object.assign(a.rows.get(1),{pages:'2',keywords:'modified',dateModified:150})
      a.add({...work,[changed]:'edited',dateModified:200})
    }
    await publishBetween(a,b)
    await publishBetween(b,c)
    for(const f of [a,b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(old),key,row),registered)
      assert.equal(await acceptsPackage(f,old,key,row),registered)
    }
  }
})

test('mirror UUID lookups recognize mixed-case aliases and distinguish disputed ownership',async t=>{
  const {db,DBHelper:b}=libraryFixture('fixture',t)
  const key='aAbBcCdD-2222-3333-4444-123456789abC'
  db.prepare('INSERT INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)').run('archiveOrigin:'+key,'1')
  assert.equal(await b.itemBySyncOrigin(key.toUpperCase()),0)
  assert.equal(await b.itemBySyncOrigin(key.toUpperCase(),true),1)
  db.prepare('INSERT INTO item_sync_keys(itemId,syncKey) VALUES (?,?)').run(2,key.toLowerCase())
  assert.equal(await b.itemBySyncOrigin(key,true),-1)
  assert.equal(await b.itemBySyncOrigin(key),1)
})

test('a same-clock sibling cannot acquire an anonymous ZIP by registering after the address moved',async t=>{
  for(const modified of [50,55,60])for(const early of [false,true]){
    const [a,b]=[1,2].map(()=>archiveCitationFixture(t).f)
    const work={...siblingWork(),keywords:'old',dateAdded:10}
    a.add(work)
    const old=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
    if(early){
      assert.ok((await a.backup()).success)
      a.add({...work,pages:'2',keywords:'modified',dateModified:150})
    }else{
      Object.assign(a.rows.get(1),{pages:'2',keywords:'modified',dateModified:150})
      a.add({...work,dateModified:modified})
    }
    await publishBetween(a,b)
    for(const f of [a,b]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(old),key,row),early)
      assert.equal(await acceptsPackage(f,old,key,row),early)
    }
  }
})

test('pre-upgrade first observations survive relays without becoming proof for a timestamp tie',async t=>{
  for(const stamp of [55,200]){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    const work={...siblingWork(),keywords:'old',dateAdded:10}
    a.add(work)
    const row=a.rows.get(1),zip=item({...row},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    const slot='artifactFirst:'+sha(a.transfer.publicItemIdentity(row))
    await a.db.store.executeSql('UPDATE citeora_app_metadata SET metadataValue=? WHERE metadataKey=?',
      [a.transfer.artifactRevision(row),slot])
    a.add({...work,pages:'2'})
    if(stamp>55)Object.assign(row,{dateModified:stamp,summary:'changed'})
    await publishBetween(a,b)
    await publishBetween(b,c)
    for(const f of [a,b,c]){
      const owner=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(owner)
      assert.equal(await acceptsPackage(f,zip,key,owner),stamp>55)
    }
  }
})

test('the first unique observation from an old relay still proves a strictly earlier ZIP after later edits',async t=>{
  const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
  const work={...siblingWork(),keywords:'old',dateAdded:10}
  a.add(work)
  const old=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
  assert.ok((await a.backup()).success)
  b.state.output=a.state.output.trim().split('\n').map(line=>{
    const r=JSON.parse(line)
    delete r.artifactFirstRevision
    return JSON.stringify(r)
  }).join('\n')+'\n'
  assert.ok((await b.replay()).success)
  Object.assign(b.rows.get(1),{dateModified:200,summary:'changed'})
  b.add({...work,pages:'2'})
  await publishBetween(b,c)
  for(const f of [b,c]){
    const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
    assert.ok(await f.transfer.matchesPriorMetadata(JSON.stringify(old),key,row))
    assert.ok(await acceptsPackage(f,old,key,row))
  }
})

test('an ambiguous first address remains disputed when the previous occupant is renamed',async t=>{
  for(const stage of ['lookup','backup','upgrade'])for(const edit of [{title:'renamed'},{author:'another'},{year:2001},{link:'https://test.com/changed'}]){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    const work={...siblingWork(),keywords:'old',dateAdded:10}
    a.add(work)
    const old=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
    Object.assign(a.rows.get(1),{pages:'2',keywords:'modified',dateModified:150})
    a.add(work)
    if(stage==='lookup'){
      const owner=a.rows.get(2),key=await a.transfer.artifactIdentity(owner)
      assert.equal(await acceptsPackage(a,old,key,owner),false)
      Object.assign(a.rows.get(1),edit,{dateModified:200})
    }
    await publishBetween(a,b)
    for(const f of [a,b]){
      if(stage==='upgrade'){
        await f.db.store.executeSql("UPDATE citeora_app_metadata SET metadataValue='unverified' WHERE metadataKey like 'artifactFirst:%'",[])
        const owner=[...f.rows.values()].find(x=>x.pages==='1')
        assert.equal(await acceptsPackage(f,old,await f.transfer.artifactIdentity(owner),owner),false)
      }
      Object.assign([...f.rows.values()].find(x=>x.pages==='2'),edit,{dateModified:200})
    }
    await publishBetween(a,c)
    for(const f of [a,b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(old),key,row),false)
      assert.equal(await acceptsPackage(f,old,key,row),false)
    }
  }
})

test('a legacy relay without first publication evidence cannot freeze out a later proof',async t=>{
  for(const edit of ['keywords','summary']){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    const work={...siblingWork(),keywords:'old',dateAdded:10}
    a.add(work)
    const old=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
    assert.ok((await a.backup()).success)
    a.add({...work,pages:'2',summary:'other'})
    Object.assign(a.rows.get(1),{[edit]:'changed',dateModified:180})
    assert.ok((await a.backup()).success)
    const legacy=a.state.output.trim().split('\n').map(line=>{
      const r=JSON.parse(line)
      delete r.artifactFirstRevision
      return JSON.stringify(r)
    }).join('\n')+'\n'
    for(const data of [legacy,a.state.output,legacy]){
      b.state.output=data
      assert.ok((await b.replay()).success)
    }
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.ok(await f.transfer.matchesPriorMetadata(JSON.stringify(old),key,row))
      assert.ok(await acceptsPackage(f,old,key,row))
    }
  }
})

test('an anonymous ZIP survives a newer summary or keyword edit on its unique original work',async t=>{
  for(const summary of ['','previous'])for(const edit of [{summary:'user edit'},{keywords:'tags'}]){
    const {f:a,b:db}=archiveCitationFixture(t),b=archiveCitationFixture(t).f
    a.add({...siblingWork(),summary})
    const old=item({...a.rows.get(1)},{attachments:[{id:'one'}]})
    await db.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    Object.assign(a.rows.get(1),{dateModified:200,...edit})
    for(const stage of [0,1,2]){
      if(stage===1)await publishBetween(a,b)
      const f=stage===2?b:a,row=f.rows.get(1),key=await f.transfer.artifactIdentity(row)
      assert.ok(await f.transfer.matchesPriorMetadata(JSON.stringify(old),key,row))
      assert.ok(await acceptsPackage(f,old,key,row))
    }
  }
})

test('a unique anonymous package remains readable after assigning a UUID and restoring on another device',async t=>{
  const {f:a,b:db}=archiveCitationFixture(t),b=archiveCitationFixture(t).f
  a.add(siblingWork())
  await db.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
  const row=a.rows.get(1),key=a.transfer.publicItemIdentity(row)
  const old=item({...row},{attachments:[{id:'one'}]})
  for(const stage of [0,1,2]){
    if(stage===1)await publishBetween(a,b)
    const f=stage===2?b:a,target=f.rows.get(1)
    assert.equal(!!await f.db.itemSyncOrigin(1),stage!==0)
    const foreign=item({...row,summary:'unrelated article'},{attachments:[{id:'other'}]})
    assert.equal(await acceptsPackage(f,foreign,key,target),false)
    assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(foreign),key,target),false)
    assert.ok(await f.transfer.matchesPriorMetadata(JSON.stringify(old),key,target))
    assert.ok(await acceptsPackage(f,old,key,target))
  }
  const marker={...row,deletedAt:72,citation:JSON.stringify(['','','','1','',''])}
  b.db.queryRemoteDeletes=()=>[JSON.stringify(marker)]
  assert.equal(await acceptsPackage(b,old,key,b.rows.get(1)),false)
  marker.citation=JSON.stringify(['','','','2','',''])
  assert.ok(await acceptsPackage(b,old,key,b.rows.get(1)))
})

test('a public ZIP for a different or unknown owner cannot hide the surviving scoped ZIP',async t=>{
  for(const mode of ['foreign','legacy','corrupt','throttled']){
    const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f
    a.add(siblingWork());a.add(siblingWork())
    const pack=async id=>({...item({...a.rows.get(id)},{attachments:[{id:'p'+id}]}),origin:await a.db.ensureItemSyncKey(id)})
    const bad=await pack(1),good=await pack(2)
    if(mode==='legacy')delete bad.origin
    const base=a.transfer.publicItemIdentity(a.rows.get(1)),scoped=await a.transfer.artifactIdentity(a.rows.get(2))
    a.rows.delete(1)
    await publishBetween(a,b)
    const target=b.rows.get(await b.db.itemBySyncOrigin(good.origin)),sync=artifactSync(b)
    const key=await sync.identityKeyFor(target)
    assert.equal(key,base)
    assert.equal(await b.transfer.matchesPriorMetadata(JSON.stringify(bad),key,target),false)
    assert.equal(await acceptsPackage(b,bad,key,target),false)
    const first=await sync.itemZipName(base),second=await sync.itemZipName(scoped)
    let selected,reads=[],accepted=[]
    sync.downloadArchiveTo=async(client,path,local,transfer)=>{
      reads.push(path)
      selected=path===first?bad:path===second?good:null
      transfer.status=mode==='throttled'?429:selected?200:404
      transfer.headers.etag='public'
      return transfer.status===200
    }
    b.transfer.importLibraryFile=async(local,ctx,full,expected,row)=>{
      if(mode==='corrupt')return {success:false,zipIdentityMismatch:false}
      const success=await acceptsPackage(b,selected,expected,row)
      if(success)accepted.push(selected.origin)
      return {success,zipIdentityMismatch:!success}
    }
    const transfer={headers:{}}
    const result=await sync.fetchItemZip({}, {}, target,key,'local',transfer)
    if(mode==='corrupt'||mode==='throttled'){
      assert.equal(!!result?.success,false)
      assert.deepEqual(reads,[first])
    }else{
      assert.ok(result.success)
      assert.deepEqual(reads,[first,second])
      assert.equal(transfer.headers.etag,'')
      assert.deepEqual(accepted,[good.origin])
    }
  }
})

test('edited sparse works recover a formerly scoped address locally and on fresh devices',async t=>{
  const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f,c=archiveCitationFixture(t).f
  const work={...siblingWork(),year:0,author:'',summary:'previous abstract'}
  a.add(work);a.add(work)
  await publishBetween(a,b)
  const origin=await a.db.itemSyncOrigin(1)
  const record={...item({...a.rows.get(1)},{attachments:[{id:'one'}]}),origin}
  const old=await a.transfer.artifactIdentity(a.rows.get(1))
  for(const row of a.rows.values())Object.assign(row,{dateModified:125,summary:'changed '+row.id})
  for(const receiver of [b,c]){
    await publishBetween(a,receiver)
    assert.ok(!a.state.output.includes('previous abstract'))
    const sync=artifactSync(receiver),row=receiver.rows.get(await receiver.db.itemBySyncOrigin(origin))
    const key=await sync.identityKeyFor(row),remote=await sync.metaPathFor(old)
    const client={getText:p=>p===remote?{ok:true,bodyText:JSON.stringify(record)}:null}
    assert.ok(await sync.readItemMetadata(client,row,key))
    assert.ok(await acceptsPackage(receiver,record,key,row))
    const names=await Promise.all((await sync.artifactKeys(row,key)).map(k=>sync.itemZipName(k)))
    assert.ok(names.includes(await sync.itemZipName(old)))
  }
})

test('sparse prior summary remains usable after a split when the earlier artifact owner is known',async t=>{
  const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f
  const work={...siblingWork(),year:0,author:'',summary:'first'}
  a.add(work);a.add({...work,summary:'second'})
  await publishBetween(a,b)
  const origin=await a.db.itemSyncOrigin(1)
  const old={...item({...a.rows.get(1)},{attachments:[{id:'one'}]}),origin}
  Object.assign(a.rows.get(1),{dateModified:125,summary:'second'})
  await publishBetween(a,b)
  const sync=artifactSync(b),original=b.transfer.publicItemIdentity(old.item.item)
  const remote=await sync.metaPathFor(original)
  const client={getText:p=>p===remote?{ok:true,bodyText:JSON.stringify(old)}:null}
  for(const row of b.rows.values()){
    const key=await sync.identityKeyFor(row)
    assert.notEqual(key,b.transfer.publicItemIdentity(row))
    const valid=row.id===await b.db.itemBySyncOrigin(origin)
    assert.equal(!!await sync.readItemMetadata(client,row,key),valid)
    assert.equal(await acceptsPackage(b,old,key,row),valid)
  }
})

test('an adopted alias can still read its former scoped metadata and ZIP addresses',async t=>{
  const a=archiveCitationFixture(t).f,b=archiveCitationFixture(t).f,c=archiveCitationFixture(t).f
  a.add(siblingWork());a.add(siblingWork());c.add(siblingWork())
  await publishBetween(a,b)
  const id=await b.db.itemBySyncOrigin(await a.db.itemSyncOrigin(1))
  const sync=artifactSync(b),old=await sync.identityKeyFor(b.rows.get(id))
  const record={...item({...b.rows.get(id)},{attachments:[{id:'one'}]}),origin:await b.db.itemSyncOrigin(id)}
  const other=[...b.rows.values()].find(row=>row.id!==id)
  other.pages='2'
  await publishBetween(c,b)
  other.pages='1'
  const row=b.rows.get(id),key=await sync.identityKeyFor(row)
  assert.notEqual(key,old)
  const remote=await sync.metaPathFor(old)
  const client={getText:p=>p===remote?{ok:true,bodyText:JSON.stringify(record)}:null}
  assert.ok((await sync.artifactKeys(row,key)).includes(old))
  assert.ok(await sync.readItemMetadata(client,row,key))
  assert.ok(await acceptsPackage(b,record,key,row))
})

async function publishBetween(sender, receiver) {
  const sent = await sender.backup()
  assert.ok(sent.success, sent.message)
  sender.state.pending = false
  receiver.state.output = sender.state.output
  const received = await receiver.replay()
  assert.ok(received.success, received.message)
}

test('a newer local annotation and newer remote title keep both complete pairs after acknowledgment', async () => {
  const a = fixture(), b = fixture()
  a.add({doi:'10/cross',title:'A',dateModified:10})
  b.add({doi:'10/cross',title:'B',dateModified:20})
  Object.assign(a.state,{annotations:'[{"id":"A"}]',revision:30,pending:true})
  Object.assign(b.state,{annotations:'[{"id":"B"}]',revision:10,pending:true})
  for (let i=0; i<2; i++) {
    await publishBetween(b,a)
    await publishBetween(a,b)
    for (const f of [a,b]) {
      assert.equal(f.rows.size,2)
      assert.equal(f.rows.get(1).title,'A')
      assert.equal(f.state.annotations,'[{"id":"A"}]')
      assert.equal(f.state.revision,30)
      assert.match(f.rows.get(2).title,/^B \(Conflict copy /)
      assert.equal((await f.db.queryPdfAnnotationSnapshot(2)).annotationsJson,'[{"id":"B"}]')
    }
  }
})

test('pending metadata decisions survive publication with a newer or simultaneous remote parent', async () => {
  for (const strategy of ['ask','local','cloud']) for (const time of [10,20]) {
    const a = fixture(), b = fixture()
    a.add({doi:'10/tie',title:'A',dateModified:time})
    b.add({doi:'10/tie',title:'B',dateModified:20})
    for (const f of [a,b]) Object.assign(f.state,{strategy,pending:true})
    for(let i=0; i<2; i++){
      await publishBetween(b,a)
      await publishBetween(a,b)
      for (const f of [a,b]) {
        assert.equal(f.rows.get(1).title,strategy==='local'?'A':'B')
        assert.equal(f.rows.size,strategy==='ask'?2:1)
        if(strategy==='ask')assert.match(f.rows.get(2).title,/^A \(Conflict copy /)
      }
    }
  }
})

test('an earlier remote deletion cannot silence a later annotation or its subsequent return trip',async()=>{
  for(const revision of [29,30,40]){
    const a=fixture(),b=fixture()
    a.add({doi:'10/delete',title:'Local',dateModified:10})
    b.add({doi:'10/delete',title:'B',dateModified:30,deletedAt:30})
    Object.assign(a.state,{annotations:'[{"id":"fresh"}]',revision,pending:true})
    await publishBetween(b,a)
    assert.equal(a.rows.get(1).deletedAt,revision<30?30:0)
    await publishBetween(a,b)
    if(revision>=30) {
      assert.equal(b.rows.get(1).deletedAt,0)
      assert.equal(b.state.annotations,'[{"id":"fresh"}]')
      assert.equal(b.state.revision,revision)
      assert.equal(b.rows.get(1).title,'B')
    }
  }
})

test('a newer annotation in the same archive supersedes a stale deletion marker',async()=>{
  const a=fixture()
  const result=await a.restore([deletion({doi:'10/d',deletedAt:30}),
    item(a.make({doi:'10/d',dateModified:10}),{annotationsJson:'[{"id":"fresh"}]',annotationsModifiedTime:40})])
  assert.equal(result.success,true)
  assert.equal(a.rows.get(1).deletedAt,0)
  assert.equal(a.state.revision,40)
})

test('NFC and decomposed title or author tombstones match in both directions',async()=>{
  for(const form of ['NFC','NFD']){
    const f=fixture()
    const title='\u00c9tude clinique',author='M\u00fcller'
    const other=form==='NFC'?'NFD':'NFC'
    f.add({title:title.normalize(form),year:2020,author:author.normalize(form),dateModified:10})
    const result=await f.restore([deletion({title:title.normalize(other),year:2020,author:author.normalize(other),deletedAt:30})])
    assert.equal(result.success,true)
    assert.equal(f.rows.get(1).deletedAt,30)
  }
})

test('local metadata wins but keeps independently merged notes, reading progress and PDFs',async()=>{
  for(const dateModified of [10,20]){
    const f=fixture()
    f.add({doi:'10/tie',title:'A'})
    Object.assign(f.state,{strategy:'local',pending:dateModified===20})
    f.files.set('root/one.pdf','file'.repeat(101))
    const row=item(f.make({doi:'10/tie',title:'B',dateModified}),{
      notes:[{content:'unique'}],readingState:{lastReadTime:19},
      attachments:[{attachment:{id:'12345678',fileName:'one.pdf',isPrimary:true},
        relativePath:'one.pdf',sha256:sha('file'.repeat(101))}]
    })
    const result=await f.restore([row],1)
    assert.equal(result.success,true,result.message)
    assert.equal(f.rows.get(1).title,'A')
    assert.equal(f.notes.size,1)
    assert.equal(f.state.reading.lastReadTime,19)
    assert.equal(f.attachments.length,1)
  }
})

test('a local deletion clock blocks older metadata from a third replica but permits a later edit',async()=>{
  for (const strategy of ['ask','local','cloud']){
    const a=fixture(),b=fixture(),c=fixture()
    a.add({doi:'10/delete',title:'local',dateModified:10})
    b.add({doi:'10/delete',dateModified:30,deletedAt:30})
    c.add({doi:'10/delete',title:'stale',dateModified:20})
    a.state.strategy=strategy
    await publishBetween(b,a)
    assert.equal(a.rows.get(1).deletedAt,30)
    await publishBetween(c,a)
    assert.equal(a.rows.get(1).deletedAt,30)
    assert.equal(a.rows.get(1).title,'local')
    c.rows.get(1).dateModified=31
    await publishBetween(c,a)
    assert.equal(a.rows.get(1).deletedAt,0)
  }
})

test('empty and previously trashed replicas retain and relay the greatest deletion clock',async()=>{
  for(const empty of [true,false]){
    const a=fixture(),b=fixture(),c=fixture(),d=fixture()
    const doi='10/absent'
    if(!empty)a.add({doi,deletedAt:15})
    b.add({doi,dateModified:30,deletedAt:30})
    c.add({doi,dateModified:20})
    d.add({doi,dateModified:10})
    await publishBetween(b,a)
    assert.equal(a.rows.size,empty?0:1)
    if(!empty)assert.equal(a.rows.get(1).deletedAt,30)
    await publishBetween(c,a)
    assert.equal([...a.rows.values()].filter(r=>!r.deletedAt).length,0)
    await publishBetween(a,d)
    assert.equal(d.rows.get(1).deletedAt,30)
    c.rows.get(1).dateModified=31
    await publishBetween(c,a)
    assert.equal(a.rows.get(1).deletedAt,0)
    await publishBetween(a,d)
    assert.equal(d.rows.get(1).deletedAt,0)
    assert.ok(!a.state.output.includes('"recordType":"tombstone"'))
  }
})

test('SQLite detached delete clocks are monotonic and commit with the final archive transaction',async t=>{
  const sql=new (require('node:sqlite').DatabaseSync)(':memory:')
  t.after(()=>sql.close())
  const {DBHelper:db}=database()
  sql.exec(Function('relationalStore',dbSource+'\nreturn SQL_CREATE_REMOTE_DELETES')({SecurityLevel:{}}))
  db.queryRetiredFeeds=()=>[]
  db.store={beginTransaction:()=>sql.exec('BEGIN'),commit:()=>sql.exec('COMMIT'),rollBack:()=>sql.exec('ROLLBACK'),
    executeSql:(q,args)=>sql.prepare(q).run(...args),querySql:q=>{
      const rows=sql.prepare(q).all()
      let i=-1
      return {goToNextRow:()=>++i<rows.length,getColumnIndex:()=>0,getString:()=>rows[i].payload,
        isColumnNull:()=>false,close(){}}
    }}
  const commit=(clock,fail=false)=>db.commitArchiveSubscriptions([],[],[],new Map(),[],
    new Map([['doi:10/test',JSON.stringify({deletedAt:clock})],...(fail?[['invalid','{}']]:[])]))
  await assert.rejects(commit(30,true))
  assert.deepEqual(await db.queryRemoteDeletes(),[])
  for(const clock of [30,20,-25])await commit(clock)
  assert.deepEqual(await db.queryRemoteDeletes(),['{"deletedAt":30}'])
  await commit(-30)
  assert.deepEqual(await db.queryRemoteDeletes(),[])
})

test('metadata wins a deletion tie in either order, including a locally stamped deletion',async()=>{
  for(const removedFirst of [true,false]){
    const a=fixture(),b=fixture()
    a.add({doi:'10/tie',title:'new',dateModified:30})
    b.add({doi:'10/tie',title:'old',dateModified:30,deletedAt:30})
    for(const [from,to] of removedFirst?[[b,a],[a,b]]:[[a,b],[b,a]]) await publishBetween(from,to)
    for(const f of [a,b])assert.deepEqual([f.rows.get(1).deletedAt,f.rows.get(1).title],[0,'new'])
  }
})

test('a later unlinked deletion cannot extend the deletion clock of a distinct URL',async()=>{
  for(const order of [true,false]){
    const f=fixture()
    const a=deletion({link:'url',author:'A, B',year:2020,deletedAt:15})
    const b=deletion({link:'',author:'A, B',year:2020,deletedAt:30})
    for(const record of order?[a,b]:[b,a])assert.ok((await f.restore([record])).success)
    assert.ok((await f.restore([item(f.make({link:'url',dateModified:14}))])).success)
    assert.equal(f.rows.size,0)
    assert.ok((await f.restore([item(f.make({link:'url',dateModified:20}))])).success)
    assert.equal(f.rows.get(1).dateModified,20)
    assert.equal(f.rows.get(1).deletedAt,0)
    assert.ok((await f.restore([item(f.make({link:'url',dateModified:31}))])).success)
    assert.equal(f.rows.get(1).deletedAt,0)
  }
})

test('a second pull after revival does not treat pre-delete annotations as new conflicts',async()=>{
  for(const strategy of ['local','ask','cloud']){
    const a=fixture(),b=fixture()
    a.add({doi:'10/revive',title:'old',dateModified:30,deletedAt:30})
    Object.assign(a.state,{pending:true,strategy,revision:10,annotations:'[{"id":"old"}]'})
    for(const clock of [40,50]){
      b.rows.clear()
      b.add({doi:'10/revive',title:'restored'+clock,dateModified:clock})
      Object.assign(b.state,{revision:clock,annotations:JSON.stringify([{id:String(clock)}])})
      await publishBetween(b,a)
      assert.deepEqual([a.rows.size,a.rows.get(1).title,a.state.annotations,a.state.revision],
        [1,'restored'+clock,b.state.annotations,clock])
    }
  }
})

test('metadata refresh and revival preserve the device-local legacy attachment path',async()=>{
  for(const deletedAt of [0,30]){
    const f=fixture()
    f.add({doi:'10/legacy',title:'old',dateModified:10,deletedAt,filePath:'local.pdf'})
    const remote=f.make({doi:'10/legacy',title:'changed',dateModified:30,filePath:'remote.pdf'})
    const result=await f.restore([item(remote)])
    assert.ok(result.success,result.message)
    assert.deepEqual([f.rows.get(1).filePath,f.rows.get(1).title,f.rows.get(1).deletedAt],['local.pdf','changed',0])
  }
})

test('pre-deletion pending annotations cannot veto a newer restoration',async()=>{
  for(const strategy of ['local','ask','cloud']){
    const a=fixture(),b=fixture()
    a.add({doi:'10/revive',title:'old',dateModified:30,deletedAt:30})
    Object.assign(a.state,{pending:true,strategy,revision:10,annotations:'[{"id":"old"}]'})
    b.add({doi:'10/revive',title:'restored',dateModified:40})
    Object.assign(b.state,{revision:40,annotations:'[{"id":"new"}]'})
    await publishBetween(b,a)
    assert.deepEqual([a.rows.size,a.rows.get(1).deletedAt,a.rows.get(1).title,a.state.annotations,a.state.revision],
      [1,0,'restored',b.state.annotations,40])
  }
})

test('a late reader save after trashing is rejected without a receipt or a pending event',async t=>{
  const sql=new (require('node:sqlite').DatabaseSync)(':memory:')
  t.after(()=>sql.close())
  sql.exec('CREATE TABLE local_articles(id INTEGER,deletedAt INTEGER); INSERT INTO local_articles VALUES(1,30)')
  const f=fixture(), receipt={}
  let writes=0
  f.db.store.querySql=(s,args)=>({goToNextRow:()=>Boolean(sql.prepare(s).get(...args)),close(){}})
  f.db.store.insert=()=>++writes
  f.db.notifyCloudChange=()=>{}
  assert.equal(await f.db.savePdfAnnotationsJson(1,'[{"id":"after"}]',null,receipt),null)
  assert.deepEqual(receipt,{})
  assert.equal(writes,0)
})

test('cloud wins a positive annotation tie and the chosen revision survives stale replay',async()=>{
  const a=fixture(),b=fixture()
  for(const [f,id,time] of [[a,'A',10],[b,'B',20]]){
    f.add({doi:'10/tie',title:id,dateModified:time})
    Object.assign(f.state,{strategy:'cloud',annotations:JSON.stringify([{id}]),revision:30,pending:true})
  }
  await publishBetween(b,a)
  await publishBetween(a,b)
  for (const f of [a,b]) {
    assert.equal(f.state.annotations,'[{"id":"B"}]')
    assert.equal(f.state.revision,31)
  }
  await a.restore([item(a.make({doi:'10/tie',title:'A'}),{annotationsJson:'[{"id":"A"}]',annotationsModifiedTime:30})])
  assert.equal(a.state.annotations,'[{"id":"B"}]')
})

test('RSS cloud hash ignores local ids, order, refresh time and HTTP validators but includes real changes',async()=>{
  const f=fixture()
  let rows=[{id:5,url:'z',lastSyncTime:10,etag:'A'},{id:2,url:'a',title:'title',lastModified:'today'}]
  f.db.queryAllFeeds=()=>rows.slice()
  f.db.exportReadState=()=>{}
  const first=await f.backup()
  assert.equal(first.success,true)
  rows=rows.reverse().map(x=>({...x,id:x.id+4,lastSyncTime:900,etag:'B',lastModified:'tomorrow'}))
  assert.equal((await f.backup()).contentSha,first.contentSha)
  rows[0].title='different'
  assert.notEqual((await f.backup()).contentSha,first.contentSha)
})

test('explicit main PDF is primary regardless of ZIP order and digest duplicates',async()=>{
  for (const duplicate of [false,true]){
    const f=fixture()
    const specs=[['aaaa0001','extra.pdf',false],['aaaa0002','main.pdf',true]]
    const attachments=specs.map(([id,fileName,isPrimary])=>{
      const data=(duplicate?'same':fileName).repeat(50)
      f.files.set('root/'+fileName,data)
      return {attachment:{id,fileName,isPrimary},relativePath:fileName,sha256:sha(data)}
    })
    const r=await f.restore([item(f.make({doi:'10/ordered'}),{attachments})],2)
    assert.equal(r.success,true,r.message)
    assert.deepEqual(f.attachments.filter(a=>a.isPrimary).map(a=>a.fileName),['main.pdf'])
    assert.equal(f.attachments.length,duplicate?1:2)
  }
})

test('a matching digest cannot make an incomplete first PDF a valid attachment',async()=>{
  for(const size of [0,9,100,101]){
    const f=fixture(),data='x'.repeat(size)
    f.files.set('root/one.pdf',data)
    const entry={attachment:{id:'aaaa0001',fileName:'one.pdf',isPrimary:true},relativePath:'one.pdf',sha256:sha(data)}
    const r=await f.restore([item(f.make({doi:'10/truncated'}),{attachments:[entry]})],1)
    assert.equal(r.success,size>100)
    assert.equal(f.attachments.length,size>100?1:0)
    assert.equal(f.rows.size,size>100?1:0)
  }
})

test('manual backup reports truncated PDFs and restores all items and intact files',async()=>{
  for(const size of [0,50,100,101]){
    const a=fixture(),b=fixture()
    for (const [id,name,n] of [['aa001122','original.pdf',size],['aa001133','ok.pdf',302]]) {
      const itemId=a.add({doi:'10/'+id})
      a.attachments.push({itemId,id,fileName:name,isPrimary:true,fileSize:n,path:name})
      a.files.set(name,'x'.repeat(n))
    }
    a.storage.filesMatchBySha256=(l,r)=>sha(a.files.get(l))===sha(a.files.get(r))
    const exported=await a.backup(true)
    assert.equal(exported.success,true,exported.message)
    assert.equal(exported.failed,Number(size<=100))
    assert.equal(exported.attachments,2-exported.failed)
    b.state.output=a.state.output
    for(const [path,data] of a.files)if(path.startsWith('archive/')) b.files.set('root/'+path.slice(8),data)
    const restored=await b.replay(false)
    assert.equal(restored.success,true,restored.message)
    assert.equal(b.rows.size,2)
    assert.equal(b.attachments.length,exported.attachments)
    assert.ok(b.attachments.some(file=>file.fileName==='ok.pdf'))
  }
})

test('ambiguous unlinked deletes never displace the exact URL, including on an empty peer', async () => {
  for (const order of ['local', 'markers-first', 'together', 'reversed']) {
    const f = fixture()
    f.db.findLiteratureItemIdByIdentity = x => [...f.rows.values()].find(y => y.link === x.link)?.id ?? 0
    const exact = deletion({ link: 'A', author: 'A, B', year: 2020, deletedAt: 15 })
    const weak = deletion({ link: '', author: 'A, B', year: 2020, deletedAt: 30 })
    const entries = ['A', 'B'].map(link => item(f.make({ link })))
    if (order === 'local') {
      f.add({ link: 'A' })
      f.add({ link: 'B' })
      assert.ok((await f.restore([exact, weak])).success)
      assert.equal(f.rows.get(1).deletedAt, 15)
    } else if (order === 'markers-first') {
      assert.ok((await f.restore([exact, weak])).success)
      assert.ok((await f.restore(entries)).success)
    } else {
      if (order === 'reversed') entries.reverse()
      assert.ok((await f.restore([weak, exact, ...entries])).success)
    }
    assert.deepEqual([...f.rows.values()].filter(x => !x.deletedAt).map(x => x.link), ['B'])
    assert.ok((await f.backup()).success)
    assert.ok((await f.replay()).success)
    assert.deepEqual([...f.rows.values()].filter(x => !x.deletedAt).map(x => x.link), ['B'])
  }
})

test('local PDF paths stay off the wire and do not cause alternating metadata uploads', async () => {
  const a = fixture(), b = fixture()
  a.add({ doi: '10/local', filePath: 'private/a.pdf', fileType: '', hasPrimaryAttachment: true, dateModified: 1 })
  b.add({ doi: '10/local', filePath: '', dateModified: 2 })
  for (const [sender, receiver] of [[b,a],[a,b],[b,a],[a,b]]) {
    const sent = await sender.backup()
    assert.ok(sent.success)
    assert.ok(!sender.state.output.includes('private/a.pdf'))
    receiver.state.output = sender.state.output
    const pulled = await receiver.replay()
    assert.ok(pulled.success, pulled.message)
    assert.equal((await receiver.backup()).contentSha, sent.contentSha)
    assert.equal(pulled.contentSha, sent.contentSha)
    assert.equal(a.rows.get(1).filePath, 'private/a.pdf')
    assert.equal(a.rows.get(1).fileType, '')
    assert.equal(a.rows.get(1).hasPrimaryAttachment, true)
  }
})

test('deletion history beyond a single JSONL line round trips without dropping old clocks', async () => {
  const a = fixture(), b = fixture()
  const title = 'x'.repeat(16800)
  const history = Array.from({length: 1000}, (_, i) => JSON.stringify({title, doi:'10/old'+i, deletedAt:20+i}))
  assert.ok(history.join('').length > 16*1024*1024)
  a.db.queryRemoteDeletes = () => history
  a.add({doi:'10/trashed', deletedAt:3000})
  const result = await a.backup()
  assert.ok(result.success, result.message)
  const lines = a.state.output.trim().split('\n')
  assert.ok(lines.every(line => line.length <= 16*1024*1024))
  b.state.output = a.state.output
  const back = await b.replay()
  assert.ok(back.success, back.message)
  assert.equal(result.contentSha, back.contentSha)
  const clocks = b.db.queryRemoteDeletes().map(s => JSON.parse(s).deletedAt)
  assert.deepEqual(clocks, [...history.map(s=>JSON.parse(s).deletedAt), 3000])
})

test('manual restore repairs the existing primary and rolls back its bytes and size on a bad trailing record', async () => {
  for (const size of [0,50,100,234]) {
    const f=fixture()
    f.add({doi:'10/repair',hasPrimaryAttachment:true})
    const recorded=size===234?301:size
    const local={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:recorded,path:'local/main.pdf'}
    f.attachments.push(local)
    f.db.queryAttachmentsByItemId=id=>f.attachments.filter(a=>a.itemId===id).map(a=>({...a}))
    f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
    f.db.correctRepairedSize=(row,prev,next)=>{
      assert.equal(local.id,row.id)
      assert.equal(local.fileSize,prev)
      local.fileSize=next
    }
    const original='x'.repeat(size), valid='y'.repeat(301)
    f.files.set(local.path,original)
    f.files.set('root/main.pdf',valid)
    const entry=item(f.make({doi:'10/repair'}),{attachments:[
      {attachment:{...local,fileSize:301},relativePath:'main.pdf',sha256:sha(valid)}]})
    assert.equal((await f.restore([entry],1,false)).success,false)
    assert.equal(f.files.get(local.path),original)
    assert.equal(local.fileSize,recorded)
    const restored=await f.restore([entry],1)
    assert.ok(restored.success,restored.message)
    assert.equal(restored.attachments,1)
    assert.equal(f.attachments.length,1)
    assert.equal(local.isPrimary,true)
    assert.equal(local.fileSize,301)
    assert.equal(f.files.get(local.path),valid)
    assert.deepEqual([...f.files.keys()].sort(),['local/main.pdf','root/main.pdf'])
    assert.equal((await f.restore([entry],1)).attachments,0)
  }
})

test('two distinct URL deletes cannot erase an independent no-link deletion', async () => {
  const marker = (link,deletedAt) => deletion({link,author:'A, B',year:2020,deletedAt})
  for (const separate of [false,true]) {
    const f = fixture()
    const earlier = [marker('A',15),marker('B',15)]
    if (separate) assert.ok((await f.restore([marker('',30)])).success)
    else earlier.unshift(marker('',30))
    assert.ok((await f.restore(earlier)).success)
    assert.equal(f.db.queryRemoteDeletes().length,3)
    const peer = fixture()
    assert.ok((await f.backup()).success)
    peer.state.output = f.state.output
    assert.ok((await peer.replay()).success)
    assert.ok((await peer.restore([item(peer.make({link:'',dateModified:10}))])).success)
    assert.equal(peer.rows.size,0)
    assert.ok((await peer.restore([item(peer.make({link:'',dateModified:31}))])).success)
    assert.equal(peer.rows.size,1)
  }
})

test('an unlinked deletion never becomes a URL-specific trash stamp before a second URL arrives', async () => {
  for (const together of [false,true]) {
    const f = fixture()
    f.db.findLiteratureItemIdByIdentity = x => [...f.rows.values()].find(y=>y.link===x.link)?.id ?? 0
    const a=f.make({link:'A',dateModified:20}), b=f.make({link:'B',dateModified:10})
    f.add(a)
    if(together) f.add(b)
    const markers=[deletion({link:'A',author:'A, B',year:2020,deletedAt:15}),
      deletion({link:'',author:'A, B',year:2020,deletedAt:30})]
    assert.ok((await f.restore(markers)).success)
    if(!together) assert.ok((await f.restore([item(b)])).success)
    assert.deepEqual([...f.rows.values()].map(row=>[row.link,row.deletedAt]),[['A',0],['B',0]])
    assert.ok((await f.restore([...markers,item(a),item(b)])).success)
    assert.deepEqual([...f.rows.values()].map(row=>row.deletedAt),[0,0])
  }
})

test('cloud digests ignore row IDs, creation dates and pagination order but retain real changes', async () => {
  const a=fixture(), b=fixture()
  for (const [f,id,second] of [[a,1,2],[b,9,3]]) {
    f.rows.set(id,f.make({id,doi:'10/one',dateAdded:id}))
    f.rows.set(second,f.make({id:second,doi:'10/two',dateAdded:second}))
    f.notes.set(id,{id,articleId:id,dateAdded:id,content:'text',dateModified:10})
    f.notes.set(20,{id:20,articleId:id,dateAdded:id,content:'other',dateModified:10})
    f.db.queryTagsByArticleId = n => n===id?[{id,name:'tag'}]:[]
    f.db.queryPdfReadingState = n => n===id?{id,articleId:id,currentPage:7,lastReadTime:10}:null
  }
  const expected = (await a.backup()).contentSha
  assert.ok(expected)
  assert.equal((await b.backup()).contentSha,expected)
  const wire=b.state.output.split('\n').map(x=>x&&JSON.parse(x)).find(x=>x?.item?.item?.doi==='10/one')
  assert.deepEqual([wire.item.item.id,wire.item.item.dateAdded,wire.item.notes[0].id],[9,9,9])
  b.notes.get(9).content='changed'
  assert.notEqual((await b.backup()).contentSha,expected)
  b.notes.get(9).content='text'
  b.db.queryPdfReadingState=()=>null
  assert.notEqual((await b.backup()).contentSha,expected)
})

test('single PDF cloud package omits the private legacy path without touching its owner',async()=>{
  const f=fixture()
  f.add({doi:'10/local',filePath:'/private/paper.pdf'})
  f.attachments.push({itemId:1,id:'aa001122',fileName:'orig.pdf',isPrimary:true,fileSize:310,path:'orig.pdf'})
  f.files.set('orig.pdf','x'.repeat(310))
  const data=await f.transfer.buildSingleItemArchiveJson(1,{})
  assert.equal(data.includes('/private/paper.pdf'),false)
  assert.equal(JSON.parse(data.split('\n')[1]).item.attachments[0].sha256,sha('x'.repeat(310)))
  assert.equal(f.rows.get(1).filePath,'/private/paper.pdf')
})

test('one unlinked marker cannot suppress distinct URLs arriving separately or together',async()=>{
  for(const order of ['AB','BA','together']){
    const f=fixture()
    f.db.findLiteratureItemIdByIdentity=x=>[...f.rows.values()].find(y=>y.link===x.link)?.id??0
    const weak=deletion({link:'',author:'A, B',year:2020,deletedAt:30})
    const rows=[...(order==='together'?'AB':order)].map(link=>item(f.make({link,dateModified:20})))
    for (const batch of order==='together'?[[weak,...rows]]:[[weak],[rows[0]],[rows[1]]]) {
      assert.ok((await f.restore(batch)).success)
    }
    assert.ok((await f.restore([item(f.make({link:'',dateModified:20}))])).success)
    assert.deepEqual([...f.rows.values()].map(x=>x.link).sort(),['A','B'])
    assert.equal(f.db.queryRemoteDeletes().length,1)
  }
})

test('combined weak and exact markers give identical results for AB, BA and one archive',async()=>{
  for(const order of ['AB','BA','together']) {
    const f=fixture()
    f.db.findLiteratureItemIdByIdentity=x=>[...f.rows.values()].find(y=>y.link===x.link)?.id??0
    const weak=deletion({link:'',author:'A, B',year:2020,deletedAt:30})
    const exact=deletion({link:'A',author:'A, B',year:2020,deletedAt:15})
    const entries=[...(order==='together'?'AB':order)].map(link=>item(f.make({link,dateModified:20})))
    for (const batch of order==='together'?[[weak,exact,...entries]]:[[weak,exact],[entries[0]],[entries[1]]]) {
      assert.ok((await f.restore(batch)).success)
    }
    assert.ok((await f.restore([item(f.make({link:'',dateModified:20}))])).success)
    assert.deepEqual([...f.rows.values()].filter(x=>!x.deletedAt).map(x=>x.link).sort(),['A','B'])
  }
})

test('replaying duplicate siblings never reassigns the first occurrence to a new lower sort order',async()=>{
  const f=fixture()
  const local=[{id:11,parentId:0,name:'X',sortOrder:100}]
  const remote=[{id:1,parentId:0,name:'X',sortOrder:1},{id:2,parentId:0,name:'X',sortOrder:2},{id:3,parentId:1,name:'Nested',sortOrder:1}]
  f.db.queryAllCollections=()=>local.slice()
  f.db.insertCollection=(name,parentId,sortOrder)=>{let id=local.length+11;local.push({id,parentId,name,sortOrder});return id}
  for(let i=0;i<3;i++){
    assert.deepEqual([...await f.transfer.importCollections(remote,[])],[[1,11],[2,12],[3,13]])
    assert.equal(local.length,3)
  }
})

test('duplicate siblings retain separate memberships, descendants and display order across ID changes',async()=>{
  const f=fixture()
  f.add({doi:'10/example'})
  const cats=n=>[{id:n,name:'New Category',sortOrder:1,parentId:0},
    {id:n+1,name:'New Category',sortOrder:2,parentId:0},{id:n+2,name:'Nested',sortOrder:0,parentId:n}]
  const rows=cats(1)
  let member=1
  f.db.queryAllCollections=()=>rows
  f.db.queryCollectionIdsByArticleId=()=>[member]
  const original=(await f.backup()).contentSha
  assert.ok(original)
  member=2
  assert.notEqual((await f.backup()).contentSha,original)
  member=1
  rows[0].sortOrder=2
  rows[1].sortOrder=1
  assert.notEqual((await f.backup()).contentSha,original)
  f.db.queryAllCollections=()=>cats(21).reverse()
  member=21
  assert.equal((await f.backup()).contentSha,original)
  assert.deepEqual([...(await f.transfer.importCollections(cats(1).reverse(),[]))],[[1,21],[2,22],[3,23]])
})

test('cloud digests compare category paths, memberships and website content independently of IDs',async()=>{
  const a=fixture(), b=fixture()
  for (const [f,n] of [[a,1],[b,20]]) {
    f.add({doi:'10/example'})
    f.categories=['A','B','child','child'].map((name,i)=>({name,id:n+i,dateAdded:n,sortOrder:i,
      parentId:i>1?n+i-2:0}))
    f.sites=['a','b'].map((name,i)=>({name,url:'https://'+name,id:n+i,dateAdded:n,
      iconUrl:'',sortOrder:i,isBuiltin:false}))
    if(n===20){f.categories.reverse();f.sites.reverse()}
    f.member=n+2
    f.db.queryAllCollections=()=>f.categories
    f.db.queryCollectionIdsByArticleId=()=>[f.member]
    f.db.queryAllWebsites=()=>f.sites
    f.db.addArticleToCollection=()=>false
    f.db.upsertWebsiteForSyncUnlocked=()=>{}
  }
  const expected=(await a.backup()).contentSha
  assert.ok(expected)
  assert.equal((await b.backup()).contentSha,expected)
  const wire=b.state.output.trim().split('\n').map(s=>JSON.parse(s))
  assert.deepEqual(wire.find(r=>r.recordType==='item').item.collectionIds,[22])
  b.state.output=a.state.output
  const replay=await b.replay()
  assert.ok(replay.success,replay.message)
  assert.equal(replay.contentSha,expected)
  b.member=23
  assert.notEqual((await b.backup()).contentSha,expected)
  b.member=22
  b.sites[0].name='changed'
  assert.notEqual((await b.backup()).contentSha,expected)
  b.sites[0].name='b'
  b.categories[0].name='renamed'
  assert.notEqual((await b.backup()).contentSha,expected)
  b.rows.clear()
  const empty=await b.backup()
  assert.ok(empty.contentSha)
  assert.equal((await b.replay()).contentSha,empty.contentSha)
})

test('only an explicitly selected local backup recovers legacy edge notes alongside valid areas',async()=>{
  const raw=JSON.stringify([{id:1,type:'area',page:1,x:0.3,y:0.5,w:0.1,h:0.1},
    {id:'note',type:'note',page:1,x:1,y:0.5,color:'red'}])
  for(const manual of [true,false]){
    const f=fixture()
    const records=[{recordType:'header',kind:'citeora-library',schemaVersion:2},
      item(f.make({doi:'10/legacy'}),{annotationsJson:raw,annotationsModifiedTime:15}),
      {recordType:'end',itemCount:1,attachmentCount:0}]
    f.transfer.readJsonlRecords=async (_,handle)=>{
      for(const [i,row] of records.entries())await handle(JSON.stringify(row),i+1)
    }
    const result=await f.transfer.importJsonlArchive('library.jsonl','root',{},false,manual)
    assert.ok(result.success,result.message)
    const marks=JSON.parse(f.state.annotations)
    assert.deepEqual(marks.map(m=>m.id),manual?[1,'note']:[])
    if(manual)assert.ok(marks[1].x<1&&marks[1].color==='red')
  }
})

test('exporting repaired legacy coordinates does not create a conflict with the same local annotation',async()=>{
  for(const strategy of ['ask','cloud','local']){
    const f=fixture()
    f.add({doi:'10/legacy'})
    const raw=JSON.stringify([{id:0,type:'note',page:1,x:1,y:0.5,color:'red'}])
    Object.assign(f.state,{annotations:raw,revision:15,pending:true,strategy})
    assert.ok((await f.backup()).success)
    assert.ok((await f.replay()).success)
    assert.equal(f.rows.size,1)
    assert.equal(f.state.revision,15)
    assert.equal(f.state.annotations,raw)
  }
})

test('double-encoded and formatted local annotations round trip without manufacturing new edits',async()=>{
  const list=[{id:0,type:'note',page:1,x:0.5,y:0.5,color:'red',content:'original  text'}]
  const compact=JSON.stringify(list)
  for(const strategy of ['ask','cloud','local']){
    for(const raw of [JSON.stringify(compact),JSON.stringify(list,null,2)]){
      const f=fixture()
      f.add({doi:'10/legacy'})
      Object.assign(f.state,{annotations:raw,revision:15,pending:true,strategy})
      const exported=await f.backup()
      assert.ok(exported.success)
      assert.ok((await f.replay()).success)
      assert.equal(f.rows.size,1)
      assert.equal(f.state.revision,15)
      assert.equal(f.state.annotations,raw)
      f.state.annotations=compact
      assert.equal((await f.backup()).contentSha,exported.contentSha)
    }
  }
})

test('annotation object key order is irrelevant to conflicts and logical digests, array order is significant',async()=>{
  const original=JSON.stringify([{id:1,type:'textHighlight',color:'red',position:{pageIndex:0,rects:[[0,1,2,3],[2,3,4,5]]}}])
  const incoming=[{position:{rects:[[0,1,2,3],[2,3,4,5]],pageIndex:0},color:'red',type:'textHighlight',id:1}]
  for(const strategy of ['ask','local','cloud']){
    const f=fixture()
    f.add({doi:'10/example'})
    Object.assign(f.state,{annotations:original,revision:15,pending:true,strategy})
    const digest=(await f.backup()).contentSha
    const result=await f.restore([item(f.make({doi:'10/example'}),{
      annotationsJson:JSON.stringify(incoming),annotationsModifiedTime:15})])
    assert.ok(result.success)
    assert.equal(f.rows.size,1)
    assert.equal(f.state.revision,15)
    assert.equal(f.state.annotations,original)
    f.state.annotations=JSON.stringify(incoming)
    assert.equal((await f.backup()).contentSha,digest)
    const reordered=structuredClone(incoming)
    reordered[0].position.rects.reverse()
    f.state.annotations=JSON.stringify(reordered)
    assert.notEqual((await f.backup()).contentSha,digest)
  }
})

test('manual backups preserve only active feed generation clocks while sync retains deletion history',async()=>{
  const f=fixture()
  const active={url:'feed',active:true,changedAt:200,resetAt:100}
  const retired={url:'other',active:false,changedAt:150,resetAt:150}
  f.db.queryAllFeeds=()=>[{url:'feed',title:'Current',settingsAt:220}]
  f.db.exportReadState=()=>{}
  f.db.queryRetiredFeeds=()=>[active,retired]
  for(const manual of [true,false]){
    assert.ok((await f.backup(manual)).success)
    const header=JSON.parse(f.state.output.split('\n')[0])
    assert.deepEqual(header.feedRevisions,manual?[active]:[active,retired])
  }
})

test('a truncated ordinary PDF cannot masquerade as a verified manual or cloud backup',async()=>{
  const f=fixture()
  f.add({doi:'10/partial'})
  const local={itemId:1,id:'11111111',fileName:'main.pdf',fileSize:303,path:'local/main.pdf',isPrimary:true}
  f.attachments.push(local)
  const cut='x'.repeat(201)
  f.files.set(local.path,cut)
  f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
  const saved=await f.backup(true)
  assert.equal(saved.failed,1)
  assert.equal(saved.attachments,0)
  await assert.rejects(f.transfer.buildSingleItemArchiveJson(1,{}),/Incomplete PDF/)
  f.files.set('root/main.pdf',cut)
  const res=await f.restore([item(f.make({doi:'10/other'}),{attachments:[
    {attachment:local,relativePath:'main.pdf',sha256:sha(cut)}]})],1)
  assert.ok(!res.success||res.failed>0)
  assert.equal(f.attachments.length,1)
})

test('legacy recovery records include the real managed incoming PDF and report missing files',async t=>{
  const f=fixture()
  const {docs,restart}=libraryFixture('revisionHistory',t)
  const st=restart()
  f.storage.sha256File=(p,fresh)=>{docs.set(p,f.files.get(p));return st.sha256File(p,fresh)}
  f.storage.verifyPdfRevision=st.verifyPdfRevision
  const stored='Storage/01234567/paper.pdf',content=makePdf('restore',0)
  f.add({doi:'10/legacy',filePath:stored,title:'待恢复 - paper.pdf'})
  f.storage.resolveIncomingFilePath=p=>p===stored&&f.files.has('incoming')?'incoming':''
  f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
  assert.equal((await f.backup(true)).failed,1)
  f.files.set('incoming',content)
  const backup=await f.backup(true)
  assert.ok(backup.success,backup.message)
  assert.equal(backup.failed,0)
  assert.equal(backup.attachments,1)
  const record=f.state.output.trim().split('\n').map(s=>JSON.parse(s)).find(x=>x.recordType==='item')
  const entry=record.item.attachments[0]
  assert.equal(entry.sha256,sha(content))
  assert.equal(entry.attachment.fileSize,content.length)
  const peer=fixture()
  peer.files.set('root/'+entry.relativePath,f.files.get('archive/'+entry.relativePath))
  const restored=await peer.restore([record],1)
  assert.ok(restored.success,restored.message)
  assert.equal(restored.attachments,1)
  assert.equal(peer.files.get(peer.attachments[0].path),content)
})

test('a verified manual backup can recover an edited, previously pinned primary',async()=>{
  const f=fixture()
  f.add({doi:'10/pin'})
  const local={itemId:1,id:'11111111',fileName:'main.pdf',fileSize:303,path:'local/main.pdf',
    isPrimary:true,promotionDigest:sha('a'.repeat(303)),createdTime:1,relativePath:'Storage/11111111/main.pdf',
    clone(){return {...this}}}
  f.attachments.push(local)
  const content='b'.repeat(303)
  f.files.set(local.path,content)
  f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
  f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
  f.db.refreshBackupDigests=pins=>{local.promotionDigest=pins.get(local)}
  const pins=new Map(),digests=new Map()
  const json=await f.transfer.buildSingleItemArchiveJson(1,{},'',pins,digests)
  const single=JSON.parse(json.split('\n')[1]).item.attachments[0]
  assert.equal(single.attachment.promotionDigest,sha(content))
  assert.equal(digests.get(local.id),sha(content))
  assert.equal(pins.get(local),sha(content))
  assert.equal(local.promotionDigest,sha('a'.repeat(303)),'only a committed copy advances the local digest')
  const backup=await f.backup(true)
  assert.ok(backup.success,backup.message)
  const record=f.state.output.trim().split('\n').map(s=>JSON.parse(s)).find(x=>x.recordType==='item')
  const exported=record.item.attachments[0]
  assert.equal(exported.attachment.promotionDigest,sha(content))
  assert.equal(local.promotionDigest,sha(content))
  f.files.set(local.path,'c'.repeat(303))
  assert.equal((await f.transfer.exportLibraryFile('picked',{cacheDir:'cache'})).success,false)
  assert.equal(f.state.compressing,true)
  assert.equal(local.promotionDigest,sha(content))
  f.transfer.writeText=()=>{throw Error('no space for manifest')}
  assert.equal((await f.transfer.exportLibrary('root',{})).success,false)
  assert.equal(local.promotionDigest,sha(content))
  f.files.set('root/'+exported.relativePath,content)
  f.files.set(local.path,'')
  const restored=await f.restore([record],1)
  assert.ok(restored.success,restored.message)
  assert.equal(f.files.get(local.path),content)
})

test('repair preserves an edit made to the shortened original during archive verification',async()=>{
  const f=fixture(),content='g'.repeat(303),changed='b'.repeat(234)
  f.add({doi:'10/repair'})
  const local={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:303,path:'local/main.pdf'}
  f.attachments.push(local)
  f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
  f.files.set(local.path,'a'.repeat(234))
  f.files.set('root/main.pdf',content)
  f.storage.sha256File=p=>{
    if(p==='root/main.pdf')f.files.set(local.path,changed)
    return sha(f.files.get(p))
  }
  const entry=item(f.make({doi:'10/repair'}),{attachments:[
    {attachment:local,relativePath:'main.pdf',sha256:sha(content)}]})
  const result=await f.restore([entry],1)
  assert.equal(result.success,false)
  assert.equal(f.files.get(local.path),changed)
  assert.equal(f.attachments.length,1)
})

for(const content of ['g'.repeat(410),'%PDF-1.6\n'+'X'.repeat(230)+'\n%%EOF\n'])
test('manual backup and same-device recovery reconcile verified edits of size '+content.length,async()=>{
  for(const pinned of [false,true]){
    const f=fixture()
    f.add({doi:'10/grown'})
    const local={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:303,path:'local/main.pdf',
      promotionDigest:pinned?sha('a'.repeat(303)):'',createdTime:8,relativePath:'Storage/11112222/main.pdf',
      clone(){return {...this}}}
    f.attachments.push(local)
    f.db.queryAttachmentsByItemId=()=>[local.clone()]
    f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
    f.files.set(local.path,content)
    f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
    await f.backup(false)
    assert.equal((await f.transfer.exportLibraryFile('picked',{cacheDir:'cache'})).success,false)
    assert.equal(local.fileSize,303)
    const exported=await f.backup(true)
    assert.ok(exported.success,exported.message)
    assert.equal(exported.failed,0)
    assert.equal(local.fileSize,content.length)
    assert.equal(local.promotionDigest,pinned?sha(content):'')
    const entry=f.state.output.trim().split('\n').map(s=>JSON.parse(s)).find(x=>x.recordType==='item')
    const attachment=entry.item.attachments[0]
    assert.equal(attachment.attachment.fileSize,content.length)
    f.files.set('root/'+attachment.relativePath,content)
    f.files.delete(local.path)
    f.storage.resolveAttachmentPath=a=>f.files.has(a.path)?a.path:''
    f.storage.ensureHexDirForImport=()=>'local'
    const result=await f.restore([entry],1)
    assert.ok(result.success,result.message)
    assert.equal(f.files.get(local.path),content)
    assert.equal(f.attachments.length,1)
  }
})

for(const name of ['main.pdf','other.pdf'])for(const legacy of [false,true]) {
  test('archive import remaps a migration-reserved HEXID before writing '+name+', legacy path only '+legacy,async t=>{
    const {add,files,stats,run,D,context,fs}=libraryFixture('legacyMigrationFixture',t)
    if(legacy)add(71,'Storage/00000001/main.pdf',601,1)
    else add(71,'legacy/main.pdf')
    if(!legacy)stats.failures=1
    await run()
    const f=fixture()
    f.add({doi:'10/pin'})
    f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
    const content='b'.repeat(303)
    f.files.set('root/'+name,content)
    const record=item(f.make({doi:'10/pin'}),{attachments:[
      {attachment:{id:'00000001',isPrimary:true,fileName:name,fileSize:303},
        relativePath:name,sha256:sha(content)}]})
    const dir='/private/Storage/00000001'
    const original=Buffer.from(files.get(dir+'/main.pdf'))
    const dirs=new Set(['/private/Storage',dir])
    Object.assign(fs,{mkdirSync:p=>dirs.add(p),accessSync:p=>dirs.has(p)||files.has(p),
      statSync:p=>{if(files.has(p))return {size:files.get(p).length}
        throw Object.assign(Error('missing'),{code:13900002})},
      copyFileSync:(p,q)=>files.set(q,Buffer.from(f.files.get(p))),
      listFileSync:p=>[...files.keys()].filter(k=>k.startsWith(p+'/')),rmdirSync:p=>dirs.delete(p)})
    const S=Function('fs','DBHelper','PreferencesUtil','Attachment','hilog',
      stripTypeScriptTypes(source('services/StorageService'))+'\nreturn StorageService')(
        fs,D,{getStorageMode:()=>'sandbox',getStorageUri:()=>''},class{},{info(){},warn(){},error(){}})
    fs.moveFileSync=(from,to,mode)=>{
      if(mode===1&&files.has(to))throw Error('already exists')
      files.set(to,files.get(from));files.delete(from)
    }
    f.storage.saveFileToHexStorage=(id,src,n,i,_,failed)=>S.saveFileToHexStorage(id,src,n,i,context,failed)
    // The source is in the archive fixture, installed files live in the
    // migration fixture. Resolve and verify the actual copy in that store.
    f.storage.resolveAttachmentPath=a=>S.resolveAttachmentPath(a,context,true)
    f.storage.sha256File=path=>sha(files.get(path)??f.files.get(path))
    f.storage.generateHexId=()=> 'fffffffe'
    f.db.migrationIdReserved=id=>D.migrationIdReserved(id)
    D.queryAttachmentsByItemId=id=>f.attachments
    assert.ok(await D.migrationIdReserved('00000001'))
    const result=await f.restore([record],1)
    assert.ok(result.success,result.message)
    assert.equal(f.attachments[0].id,'fffffffe')
    assert.ok(await S.deleteAttachmentFiles(f.attachments[0],context))
    assert.ok(files.get(dir+'/main.pdf').equals(original))
  })
}

test('legacy external Storage PDF is backed up only for its owner',async()=>{
  const f=fixture(),stored='Storage/01234567/paper.pdf',path='/external/'+stored
  f.add({doi:'10/legacy',filePath:stored})
  f.storage.isExternalStorage=()=>true
  f.storage.resolveIncomingFilePath=()=>''
  f.storage.resolveLegacyFilePath=p=>'/external/'+p
  f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
  f.files.set(path,'%PDF-1.6\n'+'x'.repeat(287)+'\n%%EOF\n')
  assert.equal((await f.backup(true)).attachments,1)
  const marker='/external/Storage/01234567/metadata.json'
  f.files.set(marker,'{"item":{"id":2}}')
  assert.equal((await f.backup(true)).failed,1)
  f.files.set(marker,'{"item":{"id":1}}')
  assert.equal((await f.backup(true)).attachments,1)
  const incoming='/external/.citeora-incoming/01234567/paper.pdf'
  f.storage.resolveIncomingFilePath=()=>incoming
  f.storage.resolveLegacyFilePath=(p,_context,_id,skip,owner)=>skip&&owner===1?'/external/'+p:incoming
  f.files.set(incoming,'y'.repeat(32))
  assert.equal((await f.backup(true)).attachments,1)
  assert.ok(f.state.output.includes(sha(f.files.get(path))))
  assert.equal(f.files.get(incoming).length,32)
  f.files.set(incoming,'y'.repeat(303))
  f.files.set('/external/.citeora-incoming/01234567/metadata.json','{"item":{"id":2}}')
  assert.equal((await f.backup(true)).failed,1)
  f.storage.resolveIncomingFilePath=()=>''
  f.attachments.push({itemId:2,id:'01234567'})
  assert.equal((await f.backup(true)).failed,1)
})

test('dedup pins the identical primary before its supplement and accepts only verified size reconciliation',async()=>{
  for(const mode of ['supplement','growth','concurrentBytes','concurrentCached','concurrentOwner','locked']){
    const f=fixture(),content='x'.repeat(200)
    f.add({doi:'10/shared'})
    const local={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:mode==='supplement'?200:180,
      path:'local/main.pdf',promotionDigest:'',createdTime:8,relativePath:'Storage/11112222/main.pdf'}
    const supplement={...local,isPrimary:false,id:'33334444',path:'local/extra.pdf'}
    f.attachments.push(supplement,local)
    f.files.set(local.path,content)
    f.files.set(supplement.path,content)
    f.files.set('root/main.pdf',content)
    f.db.queryAttachmentsByItemId=()=>f.attachments.map(a=>({...a}))
    if(mode==='locked')f.storage.sha256File=p=>{
      if(p===local.path)throw Error('locked')
      return sha(f.files.get(p))
    }
    if(mode==='concurrentCached'){
      const cached=new Map()
      f.storage.sha256File=(p,fresh)=>{
        if(fresh||!cached.has(p))cached.set(p,sha(f.files.get(p)))
        return cached.get(p)
      }
    }
    f.storage.syncLibraryStructure=()=>{
      local.fileSize=200
      if(mode==='concurrentBytes'||mode==='concurrentCached')f.files.set(local.path,'b'.repeat(200))
      if(mode==='concurrentOwner')local.itemId=2
      return true
    }
    const record=item(f.make({doi:'10/shared'}),{attachments:[
      {attachment:{...local,fileSize:200,promotionDigest:sha(content)},relativePath:'main.pdf',sha256:sha(content)}]})
    const res=await f.restore([record],1)
    const success=!mode.startsWith('concurrent')&&mode!=='locked'
    assert.equal(res.success,success,res.message)
    assert.equal(local.promotionDigest,success?sha(content):'')
    assert.equal(supplement.promotionDigest,'')
    assert.equal(f.attachments.length,2)
  }
})

test('native V1 backup repairs the existing primary and rolls back its bytes on sync failure',async()=>{
  for(const sync of [true,false]){
    const f=fixture(),original='a'.repeat(303),short=original.slice(0,234)
    f.state.sync=sync
    f.add({doi:'10/repair'})
    const local={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:303,
      path:'local/main.pdf',promotionDigest:sha(original)}
    f.attachments.push(local)
    f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
    f.files.set(local.path,short)
    f.files.set('root/main.pdf',original)
    const entry=item(f.make({doi:'10/repair'}),{attachments:[
      {attachment:local,relativePath:'main.pdf',sha256:sha(original)}]})
    f.storage.isExternalStorageAvailable=()=>true
    f.transfer.readMetadataText=p=>f.files.get(p)
    f.files.set('root/library.json',JSON.stringify({kind:'citeora-library',schemaVersion:1,
      items:[entry.item],collections:[]}))
    const result=await f.transfer.importLibrary('root',{},false,true)
    assert.equal(result.success,sync,result.message)
    assert.equal(f.attachments.length,1)
    assert.equal(f.files.get(local.path),sync?original:short)
    if(sync)assert.equal(result.attachments,1)
  }
})

for(const content of ['g'.repeat(410),'%PDF-1.6\n'+'X'.repeat(230)+'\n%%EOF\n'])
test('edited cloud primary recovers digest and size on retry and restores after loss, size '+content.length,async()=>{
  for(const pinned of [true,false]){
    const f=fixture()
    f.add({doi:'10/grown'})
    const local={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:303,path:'local/main.pdf',
      promotionDigest:pinned?sha('a'.repeat(303)):'',createdTime:8,relativePath:'Storage/11112222/main.pdf',
      clone(){return {...this}}}
    f.attachments.push(local)
    f.db.queryAttachmentsByItemId=()=>[local.clone()]
    f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
    f.files.set(local.path,content)
    f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
    const pins=new Map(),digests=new Map(),sizes=new Map()
    const json=await f.transfer.buildSingleItemArchiveJson(1,{},'',pins,digests,sizes)
    const entry=JSON.parse(json.split('\n')[1]).item
    const attachment=entry.attachments[0]
    assert.equal(attachment.attachment.fileSize,content.length)
    assert.equal(attachment.sha256,sha(content))
    assert.deepEqual([...sizes.values()],[content.length])
    assert.equal(pins.size,Number(pinned))
    assert.equal(local.fileSize,303)
    f.files.set('root/'+attachment.relativePath,content)
    const retry=await f.transfer.mergeZipAttachments(entry,f.rows.get(1),'root',{})
    assert.ok(retry.success,retry.message)
    assert.equal(retry.attachments,0)
    assert.equal(local.fileSize,303)
    await f.db.refreshBackupDigests(retry.matchedBackupPins,retry.matchedBackupSizes)
    assert.equal(local.fileSize,content.length)
    assert.equal(local.promotionDigest,pinned?sha(content):'')
    f.files.delete(local.path)
    f.storage.resolveAttachmentPath=a=>f.files.has(a.path)?a.path:''
    f.storage.ensureHexDirForImport=()=>'local'
    const result=await f.transfer.mergeZipAttachments(entry,f.rows.get(1),'root',{})
    assert.ok(result.success,result.message)
    assert.equal(f.files.get(local.path),content)
    assert.equal(f.attachments.length,1)
  }
})

test('a cross-device primary keeps its protection using the bytes verified at import',async()=>{
  const f=fixture()
  f.add({doi:'10/pin'})
  f.storage.saveFileToHexStorage=(id,src,fileName,itemId)=>{
    const path='local/'+fileName
    f.files.set(path,f.files.get(src))
    return {id,itemId,fileName,path,fileSize:303}
  }
  f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
  const content='b'.repeat(303)
  f.files.set('root/main.pdf',content)
  const record=item(f.make({doi:'10/pin'}),{attachments:[
    {attachment:{id:'22222222',isPrimary:true,fileName:'main.pdf',fileSize:303,promotionDigest:sha('old')},
      relativePath:'main.pdf',sha256:sha(content)}]})
  const first=await f.restore([record],1)
  assert.ok(first.success,first.message)
  const local=f.attachments[0]
  assert.equal(local.promotionDigest,sha(content))
  f.files.set(local.path,'')
  f.files.set('root/main.pdf','x'.repeat(303))
  record.item.attachments[0].sha256=sha(f.files.get('root/main.pdf'))
  assert.equal((await f.restore([record],1)).success,false)
  assert.equal(f.files.get(local.path),'')
  f.files.set('root/main.pdf',content)
  Object.assign(record.item.attachments[0],{sha256:sha(content)})
  Object.assign(record.item.attachments[0].attachment,{id:'33333333',fileName:'other.pdf'})
  assert.ok((await f.restore([record],1)).success)
  assert.equal(f.files.get(local.path),content)
})

test('a repeated manual backup recovers a primary renamed after a supplement filename collision',async()=>{
  for(const legacy of [false,true]){
    const f=fixture()
    f.add({doi:'10/collision'})
    f.attachments.push({itemId:1,id:'11111111',fileName:'main.pdf',fileSize:303,path:'local/main.pdf',isPrimary:false})
    f.files.set('local/main.pdf','s'.repeat(303))
    f.files.set('root/main.pdf','m'.repeat(303))
    f.storage.saveFileToHexStorage=(id,src,fileName,itemId)=>{
      const path='local/'+fileName
      f.files.set(path,f.files.get(src))
      return {id,itemId,fileName,path,fileSize:303}
    }
    f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
    const incoming=item(f.make({doi:'10/collision'}),{attachments:[
      {attachment:{id:'22222222',isPrimary:true,fileName:'main.pdf',fileSize:303},
        relativePath:'main.pdf',sha256:sha(f.files.get('root/main.pdf'))}]})
    const first=await f.restore([incoming],1)
    assert.ok(first.success,first.message)
    const local=f.attachments.find(a=>a.isPrimary)
    assert.match(local.fileName,/^main \[[0-9a-f]{8}\]\.pdf$/)
    assert.equal(local.promotionDigest,incoming.item.attachments[0].sha256)
    f.files.set(local.path,'')
    if(legacy)delete local.promotionDigest
    else {
      const altered=structuredClone(incoming)
      f.files.set('root/main.pdf','x'.repeat(303))
      altered.item.attachments[0].sha256=sha(f.files.get('root/main.pdf'))
      assert.equal((await f.restore([altered],1)).success,false)
      assert.equal(f.files.get(local.path),'')
      f.files.set('root/main.pdf','m'.repeat(303))
    }
    const second=await f.restore([incoming],1)
    assert.ok(second.success,second.message)
    assert.equal(second.attachments,1)
    assert.equal(f.files.get(local.path),'m'.repeat(303))
    assert.equal(f.files.get('local/main.pdf'),'s'.repeat(303))
    assert.equal(f.attachments.length,2)
    assert.equal((await f.restore([incoming],1)).attachments,0)
  }
})

test('repair cannot write through a staging marker owned by another item',async t=>{
  const {st,row,inc,docs,ctx}=libraryFixture('storageMigration',t)
  const f=fixture(),payload='a'.repeat(320)
  const hash=sha(payload)
  f.add({doi:'10/repair'})
  row.promotionDigest=hash
  f.attachments.push(row)
  f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
  f.files.set('root/main.pdf',payload)
  docs.set(inc.replace('main.pdf','metadata.json'),JSON.stringify({item:{id:99},attachments:[]}))
  f.storage.ensureHexDirForImport=id=>st.ensureHexDirForImport(id,ctx)
  f.storage.resolveAttachmentPath=a=>st.resolveAttachmentPath(a,ctx)
  await assert.rejects(f.transfer.restoreVerifiedPdf(f.rows.get(1),row,'root/main.pdf',hash,'',ctx))
  assert.equal(f.files.has(inc),false)
  assert.equal(f.files.get('root/main.pdf'),payload)
})

for(const mode of ['suppLocked','mainLocked','sameAsMain'])test('locked attachment deduplication '+mode,async()=>{
  const f=fixture()
  f.add({doi:'10/locked'})
  const main={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:303,path:'local/main.pdf',promotionDigest:sha('M'.repeat(303))}
  const supp={...main,id:'33334444',isPrimary:false,fileName:'sup.pdf',fileSize:205,path:'local/sup.pdf',promotionDigest:''}
  f.attachments.push(main)
  if(mode==='suppLocked')f.attachments.push(supp)
  f.files.set(main.path,'M'.repeat(303))
  f.files.set(supp.path,'s'.repeat(205))
  const body=mode==='sameAsMain'?f.files.get(main.path):f.files.get(supp.path)
  f.files.set('root/sup.pdf',body)
  f.storage.sha256File=p=>{if(p===(mode==='suppLocked'?supp.path:main.path))throw Error('locked');return sha(f.files.get(p))}
  f.storage.generateHexId=()=> '22223333'
  const record=item(f.make({doi:'10/locked'}),{attachments:[
  {attachment:mode==='sameAsMain'?{...main,isPrimary:false}:supp,relativePath:'sup.pdf',sha256:sha(body)}]})
  const result=await f.restore([record],1)
  assert.equal(result.success,mode==='mainLocked')
  assert.equal(f.attachments.length,mode==='sameAsMain'?1:2)
  assert.equal(f.files.get(main.path),'M'.repeat(303))
})

for(const role of ['implicit','explicit'])test('matching V1 supplement cannot repair a different primary '+role,async()=>{
  const f=fixture(),payload='a'.repeat(320),orig='p'.repeat(310)
  f.add({doi:'10/repair'})
  const row={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:orig.length,path:'local/main.pdf',promotionDigest:sha(orig)}
  const supp={...row,id:'33334444',isPrimary:false,fileName:'supp.pdf',fileSize:payload.length,path:'local/supp.pdf',promotionDigest:''}
  f.attachments.push(row,supp)
  f.files.set(supp.path,payload);f.files.set(row.path,'bad')
  f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
  f.files.set('root/supp.pdf',payload)
  const entry=item(f.make({doi:'10/repair',publication:'journal'}),{attachments:[{attachment:{...supp},relativePath:'supp.pdf'}]})
  if(role==='implicit')delete entry.item.attachments[0].attachment.isPrimary
  f.storage.generateHexId=()=> '55556666'
  f.storage.isExternalStorageAvailable=()=>true
  f.transfer.readMetadataText=p=>f.files.get(p)
  f.files.set('root/library.json',JSON.stringify({kind:'citeora-library',schemaVersion:1,items:[entry.item],collections:[]}))
  const res=await f.transfer.importLibrary('root',{},false,true)
  assert.ok(res.success,res.message)
  assert.equal(f.attachments.length,2)
  assert.equal(f.files.get(row.path),'bad')
  assert.equal(f.rows.get(1).publication,'journal')
})

test('a placeholder changing ownership at the final size check is never replaced',async t=>{
  const {st,row,docs,ctx,inc}=libraryFixture('storageMigration',t)
  const f=fixture(),payload='a'.repeat(320)
  const hash=require("crypto").createHash('sha256').update(payload).digest('hex')
  const both=()=>{docs.clear();for(const [k,v] of f.files)docs.set(k,v)}
  f.add({doi:'10/repair'});row.promotionDigest=hash; f.attachments.push(row);f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
  f.files.set('root/main.pdf',payload);f.files.set(inc,'bad');both()
  f.storage.isExternalStorage=()=>true
  f.storage.ensureHexDirForImport=(id)=>st.ensureHexDirForImport(id,ctx)
  f.storage.resolveAttachmentPath=a=>{both();return st.resolveAttachmentPath(a,ctx)}
  assert.equal(f.storage.resolveAttachmentPath(row),inc)
  const size=f.transfer.checkedFileSize
  let calls=0
  f.transfer.checkedFileSize=async p=>{const s=await size(p);if(p===inc&&++calls===2)f.files.set(inc.replace('main.pdf','metadata.json'),JSON.stringify({item:{id:99},attachments:[]}));return s}
  await assert.rejects(f.transfer.restoreVerifiedPdf(f.rows.get(1),row,'root/main.pdf',hash,inc,ctx))
  assert.equal(f.files.get(inc),'bad')
  assert.equal(f.storage.resolveAttachmentPath(row),'')
})

test('a sole locked primary cannot silently acquire a duplicate supplement',async()=>{
  const f=fixture(),content='z'.repeat(200)
  f.add({doi:'10/locked'})
  const main={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:200,path:'local/main.pdf'}
  f.attachments.push(main)
  f.files.set(main.path,content)
  f.files.set('root/main.pdf',content)
  f.storage.sha256File=p=>{if(p===main.path)throw Error('locked');return sha(f.files.get(p))}
  f.storage.generateHexId=()=> '22223333'
  const record=item(f.make({doi:'10/locked'}),{attachments:[
    {attachment:{...main,isPrimary:false},relativePath:'main.pdf',sha256:sha(content)}]})
  const result=await f.restore([record],1)
  assert.equal(result.success,false)
  assert.deepEqual(f.attachments,[main])
  assert.equal(f.files.get(main.path),content)
})

test('a locked primary cannot block deduplication of a separately verified supplement',async()=>{
  for(const failure of ['resolve','hash']){
    const f=fixture(),content='z'.repeat(200)
    f.add({doi:'10/supplement'})
    const main={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:201,
      path:'local/main.pdf',promotionDigest:sha('q'.repeat(201))}
    const extra={...main,id:'33334444',isPrimary:false,fileName:'extra.pdf',fileSize:200,
      path:'local/extra.pdf',promotionDigest:''}
    f.attachments.push(main,extra)
    f.files.set(main.path,'q'.repeat(201))
    f.files.set(extra.path,content)
    f.files.set('root/extra.pdf',content)
    f.storage.resolveAttachmentPath=row=>{
      if(failure==='resolve'&&row.isPrimary)throw Error('locked')
      return row.path
    }
    f.storage.sha256File=p=>{
      if(failure==='hash'&&p===main.path)throw Error('locked')
      return sha(f.files.get(p))
    }
    const record=item(f.make({doi:'10/supplement'}),{attachments:[
      {attachment:extra,relativePath:'extra.pdf',sha256:sha(content)}]})
    const result=await f.restore([record],1)
    assert.ok(result.success,result.message)
    assert.equal(result.attachments,0)
    assert.equal(f.attachments.length,2)
    assert.equal(main.promotionDigest,sha('q'.repeat(201)))
    assert.equal(extra.promotionDigest,'')
  }
})

test('an unfinished staging PDF larger than 100 bytes cannot shadow an intact legacy backup',async()=>{
  const f=fixture(),stored='Storage/01234567/paper.pdf',path='/external/'+stored
  const incoming='/external/.citeora-incoming/01234567/paper.pdf'
  const original='%PDF-1.4\n'+'a'.repeat(530)+'\n%%EOF\n'
  f.add({doi:'10/staging',filePath:stored})
  f.storage.isExternalStorage=()=>true
  f.storage.resolveIncomingFilePath=()=>incoming
  f.storage.resolveLegacyFilePath=(p,_ctx,_id,skip,owner)=>skip&&owner===1?'/external/'+p:incoming
  f.storage.filesMatchBySha256=(p,q)=>f.files.get(p)===f.files.get(q)
  f.files.set(path,original)
  f.files.set(incoming,original.slice(0,234))
  const result=await f.backup(true)
  assert.ok(result.success,result.message)
  assert.equal(result.attachments,1)
  assert.ok(f.state.output.includes(sha(original)))
  assert.equal(f.files.get(incoming),original.slice(0,234))
  f.files.set(path,original.slice(0,420))
  const broken=await f.backup(true)
  assert.equal(broken.attachments,0)
  assert.equal(broken.failed,1)
  f.files.set(path,original)
  f.files.set('/external/Storage/01234567/metadata.json','{"item":{"id":2}}')
  assert.equal((await f.backup(true)).failed,1)
  f.files.delete(path)
  assert.equal((await f.backup(true)).failed,1)
  f.files.set(incoming,original)
  assert.equal((await f.backup(true)).attachments,1)
})

test('a V1 primary without an archive digest requires the verified local pin for in-place repair',async()=>{
  for(const mode of ['matching','wrongBytes','noPin','syncFailure','implicit','implicitWrong']){
    const f=fixture(),original='a'.repeat(549),short=original.slice(0,234)
    f.state.sync=mode!=='syncFailure'
    f.add({doi:'10/v1-repair'})
    const local={id:'11112222',itemId:1,isPrimary:true,fileName:'main.pdf',fileSize:original.length,
      path:'local/main.pdf',promotionDigest:mode==='noPin'?'':sha(original)}
    f.attachments.push(local)
    f.db.queryActiveLiteratureItemById=id=>f.rows.get(id)?.clone()??null
    f.files.set(local.path,short)
    const source=mode==='wrongBytes'||mode==='implicitWrong'?'b'.repeat(549):original
    f.files.set('root/main.pdf',source)
    const entry=item(f.make({doi:'10/v1-repair'}),{attachments:[
      {attachment:{...local,promotionDigest:sha(source)},relativePath:'main.pdf'}]})
    if(mode.startsWith('implicit'))delete entry.item.attachments[0].attachment.isPrimary
    f.storage.generateHexId=()=> '33334444'
    f.storage.isExternalStorageAvailable=()=>true
    f.transfer.readMetadataText=p=>f.files.get(p)
    f.files.set('root/library.json',JSON.stringify({kind:'citeora-library',schemaVersion:1,
      items:[entry.item],collections:[]}))
    const result=await f.transfer.importLibrary('root',{},false,true)
    const repaired=mode==='matching'||mode==='implicit'
    assert.equal(result.success,repaired,mode+' '+result.message)
    assert.equal(f.attachments.length,1)
    assert.equal(f.files.get(local.path),repaired?original:short)
    if(result.success)assert.equal(result.attachments,1)
  }
})

test('unnumbered legacy link enrichment replays its exact sparse revision regardless of clock order',async t=>{
  for(const v1 of [false,true])for(const clocks of [[120,119],[0,101],[100,101]])for(const reverse of [false,true]){
    const {f}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    for(const n of reverse?[1,0,1,0]:[0,1,0,1]){
      const rec=item(f.make({...siblingWork(),id:0,link:n?'https://test.com':'',dateAdded:11,dateModified:clocks[n]}),
        {sourceId:0,notes:[{type:'note',content:'note'+n,dateAdded:30+n,dateModified:30+n}]})
      const result=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true):await f.restore([rec])
      assert.ok(result.success,result.message)
      assert.equal(f.rows.size,1,[v1,clocks,reverse,n].join('/'))
    }
    assert.equal(f.rows.get(1).link,'https://test.com')
    assert.equal(f.notes.size,2)
    assert.ok([...f.notes.values()].every(note=>note.articleId===1))
  }
})

test('unnumbered type changes without a chat still require a decision when the abstracts are empty',async t=>{
  for(const v1 of [false,true])for(const action of ['join','keep','background'])for(const reverse of [false,true])
    for(const link of ['','https://test.com']){
    const {f}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    let queries=0
    const decide=action==='background'?undefined:async()=>{queries++;return action==='join'}
    for(const n of reverse?[1,0,1,0]:[0,1,0,1]){
      const rec=item(f.make({...siblingWork(),id:0,link,itemType:n?'book':'journalArticle',dateAdded:10,
        dateModified:200+n,keywords:'same',summary:''}),{sourceId:0,
        notes:[{type:'note',content:'note'+n,dateAdded:28,dateModified:28}]})
      const result=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true,decide):
        await f.restore([rec],0,true,decide)
      assert.ok(result.success,result.message)
    }
    assert.equal(queries,action==='background'?0:1)
    assert.equal(f.rows.size,action==='join'?1:2)
    assert.equal(f.notes.size,2)
    assert.equal(new Set([...f.notes.values()].map(n=>n.articleId)).size,action==='join'?1:2)
  }
})

test('a verified legacy primary joins keyword edits with supplements, tied or missing dates',async t=>{
  const bytes=libraryFixture('revisionHistory',t).initial,other=bytes.replace('300 300','300 305')
  assert.notEqual(sha(bytes),sha(other))
  for(const v1 of [false,true])for(const mode of ['supplement','tied','undated','no-clock','different-primary','different-source'])
    for(const reverse of [true,false]){
    const {f,b}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    f.add({...siblingWork(),summary:'chat'})
    await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
    f.attachments.push({itemId:1,id:'abcd1234',fileName:'foreign.pdf',path:'x'})
    f.files.set('x','other'.repeat(101))
    f.files.set('root/second.pdf',other)
    let next=0
    f.storage.generateHexId=()=> 'bcdf123'+(++next)
    f.storage.saveFileToHexStorage=(id,path,fileName,itemId)=>{
      const local='local/'+id+'/'+fileName
      f.files.set(local,f.files.get(path))
      return {id,path:local,fileName,itemId,fileSize:f.files.get(local).length}
    }
    for(const n of reverse?[1,0,1,0]:[0,1,0,1]){
      const id=mode==='different-source'?11+n:11
      const primary=n&&mode==='different-primary'?other:bytes
      f.files.set('root/paper.pdf',primary)
      const attachments=[{attachment:{id:'abcd1234',fileName:'paper.pdf'},relativePath:'paper.pdf',sha256:sha(primary)}]
      if(mode==='supplement'&&n)attachments.push({attachment:{id:'eeee1234',fileName:'second.pdf'},
        relativePath:'second.pdf',sha256:sha(other)})
      const rec=item(f.make({...siblingWork(),id,dateAdded:mode==='undated'?0:121,
        dateModified:mode==='no-clock'?0:mode==='tied'?200:200+n,keywords:'k'+n,summary:'same'}),{sourceId:id,attachments,
        notes:[{type:'note',content:'note'+n,dateAdded:28,dateModified:28}],
        annotationsJson:JSON.stringify([{id:'a'+n}]),annotationsModifiedTime:830+n})
      const result=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'root',{},'',true):
        await f.restore([rec],attachments.length)
      assert.ok(result.success,result.message)
    }
    const distinct=mode.startsWith('different')
    assert.equal(f.rows.size,distinct?3:2,mode)
    assert.equal(f.attachments.length,distinct||mode==='supplement'?3:2)
    assert.equal(f.files.get('x'),'other'.repeat(101))
    assert.equal(new Set([...f.notes.values()].map(n=>n.articleId)).size,distinct?2:1)
    if(!distinct)assert.equal((await f.db.queryPdfAnnotationSnapshot(2)).annotationsJson,'[{"id":"a1"}]')
  }
})

test('legacy sparse replay after restoring a missing source number keeps its original owner',async t=>{
  for(const v1 of [false,true])for(const sequence of [[0,3,4,0],[0,1,2,0],[1,2,0]]){
    const {f,b}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    for(const n of sequence.concat(sequence)){
      const id=n===0||n===3?0:11
      const linked=n>=2
      const rec=item(f.make({...siblingWork(),id,link:linked?'https://test.com':'',dateAdded:11,
        dateModified:linked?119:120}),{sourceId:id,notes:[{type:'note',content:linked?'linked':'sparse',
        dateAdded:linked?30:28,dateModified:linked?30:28}]})
      const result=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true):await f.restore([rec])
      assert.ok(result.success,result.message)
      assert.equal(f.rows.size,1,sequence.join('/'))
    }
    assert.equal(await b.archiveHint('legacyRow:1'),'11')
    assert.equal(f.rows.get(1).link,'https://test.com')
    assert.equal(f.notes.size,2)
    assert.ok([...f.notes.values()].every(note=>note.articleId===1))
  }
})

async function legacyPrimaryFixture(t,collision){
  const {f,b}=archiveCitationFixture(t)
  f.storage.isExternalStorageAvailable=()=>true
  f.add({...siblingWork(),summary:'chat'})
  await b.store.executeSql("INSERT INTO ai_chats(articleId,title) VALUES(1,'local chat')",[])
  if(collision){
    f.attachments.push({itemId:1,id:'abcd1234',fileName:'foreign.pdf',path:'x'})
    f.files.set('x','other'.repeat(101))
  }
  return legacyPdfStorage(t,f)
}

function legacyPdfStorage(t,f){
  const bytes=libraryFixture('revisionHistory',t).initial
  f.files.set('root/paper.pdf',bytes)
  f.files.set('root/second.pdf',bytes.replace('300 300','300 305'))
  let next=0
  f.storage.generateHexId=()=> 'bcdf123'+(++next)
  f.storage.saveFileToHexStorage=(id,path,fileName,itemId)=>{
    const local='local/'+id+'/'+fileName
    f.files.set(local,f.files.get(path))
    return {id,path:local,fileName,itemId,fileSize:f.files.get(local).length}
  }
  return f
}

test('edited legacy owner accepts only independently corroborated older PDF and note revisions',async t=>{
  for(const v1 of [true,false])for(const collision of [false,true])for(const change of ['none','note','pdf']){
    const f=await legacyPrimaryFixture(t,collision)
    for(const n of [1,0,0]){
      if(!n)Object.assign(f.rows.get(2),{dateModified:500,summary:'local edit'})
      const relativePath=!n&&change==='pdf'?'second.pdf':'paper.pdf'
      const rec=item(f.make({...siblingWork(),id:11,dateAdded:121,dateModified:200+n,keywords:'k'+n,summary:'same'}),
        {sourceId:11,attachments:[{attachment:{id:'abcd1234',fileName:'paper.pdf',isPrimary:true},relativePath,
          sha256:sha(f.files.get('root/'+relativePath))}],
        notes:[{type:'note',content:!n&&change==='note'?'other':'shared',dateAdded:28,dateModified:28}]})
      const result=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'root',{},'',true):await f.restore([rec],1)
      assert.ok(result.success,result.message)
    }
    assert.equal(f.rows.size,change==='none'?2:3)
    assert.equal(f.attachments.length,(collision?1:0)+(change==='none'?1:2))
    assert.equal(f.rows.get(2).summary,'local edit')
    assert.equal(f.rows.get(2).dateModified,500)
    assert.equal([...f.notes.values()].filter(note=>note.articleId===2).length,1)
  }
})

test('legacy supplements without an ID or digest still follow the verified primary in both orders',async t=>{
  for(const v1 of [false,true])for(const reverse of [false,true])for(const missing of ['id','digest','both']){
    const f=await legacyPrimaryFixture(t,true)
    // Both the first appearance and a later revision of a supplement
    // must keep its parent when the source has never supplied a digest.
    for(const n of reverse?[2,1,0,1,2]:[0,1,2,1,0]){
      const attachments=[{attachment:{id:'abcd1234',fileName:'paper.pdf',isPrimary:true},
        relativePath:'paper.pdf',sha256:sha(f.files.get('root/paper.pdf'))}]
      if(n)attachments.push({attachment:{id:missing==='digest'?'eeee1234':'',fileName:'second.pdf',isPrimary:false},
        relativePath:'second.pdf',sha256:missing==='id'?sha(f.files.get('root/second.pdf')):''})
      const rec=item(f.make({...siblingWork(),id:11,dateAdded:121,dateModified:200+n,keywords:'k'+n,summary:'same'}),
        {sourceId:11,attachments,notes:[{type:'note',content:'note'+n,dateAdded:28,dateModified:28}]})
      const result=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'root',{},'',true):
        await f.restore([rec],attachments.length)
      assert.ok(result.success,result.message)
    }
    assert.equal(f.rows.size,2)
    assert.equal(f.attachments.length,3)
    assert.equal(f.files.get('x'),'other'.repeat(101))
    const supplement=f.attachments.find(a=>a.fileName==='second.pdf')
    assert.equal(supplement.itemId,2)
    assert.equal(supplement.isPrimary,false)
    assert.equal(f.files.get(supplement.path),f.files.get('root/second.pdf'))
    assert.equal(f.notes.size,3)
    assert.ok([...f.notes.values()].every(note=>note.articleId===2))
  }
})

test('legacy type review works with one missing number and never assigns a conflicting URL to a DOI',async t=>{
  for(const v1 of [false,true])for(const link of ['','https://test.com'])for(const reverse of [false,true])
    for(const action of ['join','keep','background','doi']){
    const {f}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    let queries=0
    const decide=action==='background'?undefined:async()=>{queries++;return action==='join'}
    for(const n of reverse?[1,0,1,0]:[0,1,0,1]){
      const id=action==='doi'||!n?0:11
      const rec=item(f.make({...siblingWork(),link,id,itemType:n?'book':'journalArticle',dateAdded:10,
        dateModified:200+n,keywords:'same',summary:''}),{sourceId:id,
        notes:[{type:'note',content:'note'+n,dateAdded:28,dateModified:28}]})
      const result=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true,decide):
        await f.restore([rec],0,true,decide)
      assert.ok(result.success,result.message)
      if(action==='doi')f.rows.get(1).doi='10.1000/example'
    }
    assert.equal(queries,action==='join'||action==='keep'?1:0)
    assert.equal(f.rows.size,action==='join'?1:2)
    assert.equal(f.notes.size,2)
    if(action!=='join')for(const note of f.notes.values()){
      assert.equal(f.rows.get(note.articleId).itemType,note.content==='note1'?'book':'journalArticle')
    }
    if(action==='doi')assert.equal(f.rows.get(1).doi,'10.1000/example')
  }
})

test('legacy bare and numbered receipts cannot move independent notes after a URL edit',async t=>{
  for(const v1 of [false,true])for(const batch of ['none','initial','replay','reverse','reverse-split'])
    for(const both of [false,true]){
    const {f}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    const rec=(id,content,linked=false)=>item(f.make({...siblingWork(),id,link:linked?'https://test.com/'+content:'',
      dateAdded:11,dateModified:linked?121:120}),{sourceId:id,notes:[{type:'note',content,dateAdded:30,dateModified:30}]})
    const write=async records=>{
      const r=v1?await f.transfer.importArchiveData({items:records.map(x=>x.item),collections:[]},'',{},'',true):await f.restore(records)
      assert.ok(r.success,r.message)
    }
    if(batch==='initial'||batch.startsWith('reverse')){
      const entries=batch==='initial'?[rec(11,'A'),rec(12,'B')]:[rec(12,'B'),rec(11,'A')]
      if(batch==='reverse-split'){
        await write([rec(0,'A')])
        for(const row of entries)await write([row])
      }else await write([rec(0,'A'),...entries])
      await write([rec(11,'A',true)])
    }else{
      await write([rec(0,'A')])
      await write([rec(11,'A')])
      if(batch==='none')await write([rec(12,'B')])
      await write([rec(11,'A',true)])
      if(batch==='replay')await write([rec(12,'B'),rec(0,'B'),rec(0,'A')])
    }
    if(both)await write([rec(12,'B',true)])
    await write([rec(0,'B')])
    await write([rec(0,'A')])
    await write([rec(0,'A'),rec(0,'B')])
    assert.equal(f.rows.size,2)
    assert.equal(f.rows.get(1).link,'https://test.com/A')
    assert.equal(f.rows.get(2).link,both?'https://test.com/B':'')
    assert.deepEqual([...f.notes.values()].map(n=>n.articleId+':'+n.content).sort(),['1:A','2:B'])
  }
})

test('legacy unmarked supplement before an explicit primary keeps the same owner',async t=>{
  for(const v1 of [false,true])for(const reverse of [false,true])for(const collision of [false,true]){
    const f=await legacyPrimaryFixture(t,collision)
    for(const n of reverse?[1,0,1,0]:[0,1,0,1]){
      const attachments=[{attachment:{id:'abcd1234',fileName:'paper.pdf',isPrimary:true},
        relativePath:'paper.pdf',sha256:sha(f.files.get('root/paper.pdf'))}]
      if(n)attachments.unshift({attachment:{fileName:'second.pdf'},relativePath:'second.pdf'})
      const rec=item(f.make({...siblingWork(),id:11,dateAdded:121,dateModified:200+n,keywords:'k'+n,summary:'same'}),
        {sourceId:11,attachments,notes:[{type:'note',content:'note'+n,dateAdded:28,dateModified:28}]})
      const r=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'root',{},'',true):
        await f.restore([rec],attachments.length)
      assert.ok(r.success,r.message)
    }
    assert.equal(f.rows.size,2)
    const files=f.attachments.filter(a=>a.itemId===2)
    assert.equal(files.length,2)
    assert.deepEqual(files.filter(a=>a.isPrimary).map(a=>a.fileName),['paper.pdf'])
    assert.equal(f.notes.size,2)
    assert.ok([...f.notes.values()].every(n=>n.articleId===2))
  }
})

test('legacy pinned PDF requires matching current bytes on a locally edited parent',async t=>{
  for(const v1 of [false,true])for(const stale of [true,false]){
    const f=await legacyPrimaryFixture(t,false)
    const digest=sha(f.files.get('root/paper.pdf'))
    for(const n of [1,0,0]){
      if(!n){
        Object.assign(f.rows.get(2),{dateModified:500,summary:'local edit'})
        const local=f.attachments.find(a=>a.itemId===2)
        assert.equal(local.promotionDigest,digest)
        if(stale)f.files.set(local.path,f.files.get('root/second.pdf'))
      }
      const rec=item(f.make({...siblingWork(),id:11,dateAdded:121,dateModified:200+n,keywords:'k'+n,summary:'same'}),
        {sourceId:11,attachments:[{attachment:{id:'abcd1234',fileName:'paper.pdf',isPrimary:true,promotionDigest:digest},
          relativePath:'paper.pdf',sha256:digest}],notes:[{type:'note',content:'shared',dateAdded:28,dateModified:28}]})
      const r=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'root',{},'',true):await f.restore([rec],1)
      assert.ok(r.success,r.message)
    }
    assert.equal(f.rows.size,stale?3:2)
    assert.equal(f.attachments.filter(a=>a.itemId===2).length,1)
    const local=f.attachments.find(a=>a.itemId===2)
    assert.equal(f.files.get(local.path),f.files.get(stale?'root/second.pdf':'root/paper.pdf'))
    assert.equal(f.rows.get(2).summary,'local edit')
    assert.equal(f.rows.get(2).dateModified,500)
    if(stale)assert.equal(f.files.get(f.attachments.find(a=>a.itemId===3).path),f.files.get('root/paper.pdf'))
  }
})

test('legacy accepted DOI replay survives a local type edit but not a different incoming revision',async t=>{
  for(const v1 of [false,true])for(const mode of ['confirmed','same','moved','changed-note','changed-type','changed-doi','bare','old','changed-old']){
    const {f,b}=archiveCitationFixture(t)
    f.storage.isExternalStorageAvailable=()=>true
    const data={...siblingWork(),id:0,itemType:'journalArticle',dateAdded:10,dateModified:200,keywords:'same',summary:''}
    const restore=async rec=>{
      const r=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'',{},'',true):await f.restore([rec])
      assert.ok(r.success,r.message)
    }
    f.add({...data,id:1,doi:'10.1000/example'})
    const weak=(kind='journalArticle',content='original')=>item(f.make({...data,itemType:kind}),{sourceId:0,
      notes:mode==='bare'?[]:[{type:'note',content,dateAdded:28,dateModified:28}]})
    await restore(weak())
    if(mode!=='same')await restore(item(f.make({...data,doi:'10.1000/example',dateModified:201})))
    if(mode.endsWith('old'))await b.store.executeSql("DELETE FROM citeora_app_metadata WHERE metadataKey GLOB 'legacySeen:1:*'",[])
    const row=f.rows.get(1)
    Object.assign(row,{dateModified:500,itemType:'book'})
    if(mode==='moved')row.link='https://test.com/new'
    if(mode==='changed-doi')row.doi='10.1000/another'
    for(let i=0;i<2;i++)await restore(weak(mode==='changed-type'?'thesis':'journalArticle',
      mode==='changed-note'||mode==='changed-old'?'foreign':'original'))
    const split=mode.startsWith('changed-')
    assert.equal(f.rows.size,split?2:1,mode)
    assert.equal(f.notes.size,mode==='bare'?0:split?2:1,mode)
    assert.equal(f.rows.get(1).itemType,'book')
    assert.equal(f.rows.get(1).dateModified,500)
    assert.ok([...f.notes.values()].every(n=>n.articleId!==1||n.content==='original'))
  }
})

function legacyReplayFixture(t,v1){
  const {f,b}=archiveCitationFixture(t)
  f.storage.isExternalStorageAvailable=()=>true
  legacyPdfStorage(t,f)
  const restore=async (...records)=>{
    const r=v1?await f.transfer.importArchiveData({items:records.map(x=>x.item),collections:[]},'root',{},'',true):
      await f.restore(records,records.reduce((n,x)=>n+(x.item.attachments?.length??0),0))
    assert.ok(r.success,r.message)
    assert.equal(r.failed,0)
  }
  const pdf=(which,primary=true,hash=true)=>{
    const name=which==='A'?'paper.pdf':'second.pdf'
    return {attachment:{id:which==='A'?'eeee1234':'abcd1234',fileName:name,isPrimary:primary},
      relativePath:name,sha256:hash?sha(f.files.get('root/'+name)):undefined}
  }
  const note=(content,dateAdded=28)=>({type:'note',content,dateAdded,dateModified:dateAdded})
  const data={...siblingWork(),id:0,itemType:'journalArticle',dateAdded:10,dateModified:200,keywords:'same',summary:''}
  const doi='10.1000/example'
  const accept=async (record,confirm=true)=>{
    f.add({...data,id:1,doi})
    await restore(record)
    if(confirm)await restore(item(f.make({...data,doi,dateModified:201})))
    Object.assign(f.rows.get(1),{dateModified:500,itemType:'book'})
  }
  return {f,b,restore,pdf,note,data,accept}
}

test('legacy replay separates a numbered sibling with different note clocks or an independent primary',async t=>{
  for(const v1 of [false,true])for(const batch of [false,true])for(const mode of ['notes','pdf','both']){
    const {f,restore,pdf,note}=legacyReplayFixture(t,v1)
    const rec=(id,n,linked=false)=>item(f.make({...siblingWork(),id,link:linked?'https://test.com/'+n:'',
      dateAdded:11,dateModified:linked?121:120}),{sourceId:id,
      notes:mode==='pdf'?[]:[note(n,n==='A'?30:31)],attachments:mode==='notes'?[]:[pdf(n)]})
    const initial=[rec(0,'A'),rec(12,'B'),rec(11,'A')]
    if(batch)await restore(...initial)
    else for(const row of initial)await restore(row)
    await restore(rec(11,'A',true))
    await restore(rec(12,'B',true))
    assert.deepEqual([...f.rows.values()].map(row=>row.link),['https://test.com/A','https://test.com/B'])
    if(mode!=='pdf')assert.deepEqual([...f.notes.values()].map(n=>n.articleId+':'+n.content),['1:A','2:B'])
    if(mode!=='notes')assert.deepEqual(f.attachments.map(a=>a.itemId+':'+a.fileName),['1:paper.pdf','2:second.pdf'])
  }
})

test('legacy replay resolves a unique primary even without a supplied digest or notes',async t=>{
  for(const v1 of [false,true])for(const hash of [false,true])for(const withNotes of [false,true]){
    const {f,restore,pdf,note}=legacyReplayFixture(t,v1)
    const rec=(id,n,linked=false)=>item(f.make({...siblingWork(),id,link:linked?'https://test.com/'+n:'',
      dateAdded:11,dateModified:linked?121:120}),{sourceId:id,notes:withNotes?[note(n)]:[],attachments:[pdf(n,true,hash)]})
    for(const row of [rec(11,'A'),rec(12,'B'),rec(11,'A',true)])await restore(row)
    for(let i=0;i<4;i++)await restore(rec(0,'B'))
    assert.equal(f.rows.size,2)
    assert.deepEqual(f.attachments.map(a=>a.itemId+':'+a.fileName),['1:paper.pdf','2:second.pdf'])
    assert.equal(f.notes.size,withNotes?2:0)
  }
})

test('legacy replay preserves a DOI receipt in either batch order and rejects changed old descriptions',async t=>{
  for(const v1 of [false,true])for(const mode of ['batch','reverse','split','old','weak']){
    const {f,b,restore,note,data,accept}=legacyReplayFixture(t,v1)
    const weak=(content='original',fields={})=>item(f.make({...data,...fields}),{sourceId:0,notes:[note(content)]})
    await accept(weak(),mode!=='weak')
    if(mode==='old'){
      await b.store.executeSql("DELETE FROM citeora_app_metadata WHERE metadataKey GLOB 'legacySeen:1:*'",[])
      await restore(weak('original',{itemType:'thesis',keywords:'other',summary:'unrelated'}))
    }else if(mode==='split'){
      await restore(weak('foreign'))
      await restore(weak())
    }else await restore(...(mode==='batch'?[weak(),weak('foreign')]:[weak('foreign'),weak()]))
    assert.equal(f.rows.size,2,mode)
    assert.deepEqual([...f.notes.values()].map(n=>n.articleId+':'+n.content),['1:original',mode==='old'?'2:original':'2:foreign'])
    assert.equal(f.rows.get(1).itemType,'book')
  }
})

test('legacy replay proofs use stable note and file ordering and the effective sole primary',async t=>{
  for(const v1 of [true,false])for(const mode of ['implicit','notes','files']){
    const {f,restore,pdf,note,data,accept}=legacyReplayFixture(t,v1)
    const weak=reverse=>{
      const notes=[note('original'),note('second',30)]
      const attachments=mode==='notes'?[]:[pdf('A')]
      if(mode==='implicit')delete attachments[0].attachment.isPrimary
      if(mode==='files')attachments.push(pdf('B',false))
      if(reverse)(mode==='notes'?notes:attachments).reverse()
      return item(f.make(data),{sourceId:0,notes,attachments})
    }
    await accept(weak(false))
    await restore(weak(true))
    assert.equal(f.rows.size,1,mode)
    assert.equal(f.notes.size,2)
    assert.equal(f.attachments.length,mode==='notes'?0:mode==='files'?2:1)
  }
})

test('legacy replay normalizes archive digest case and whitespace before matching a local PDF',async t=>{
  for(const v1 of [false,true])for(const collision of [false,true]){
    const f=await legacyPrimaryFixture(t,collision)
    const digest=sha(f.files.get('root/paper.pdf'))
    for(const n of [1,0,0]){
      if(!n)Object.assign(f.rows.get(2),{dateModified:500,summary:'local edit'})
      const rec=item(f.make({...siblingWork(),id:11,dateAdded:121,dateModified:200+n,keywords:'k'+n,summary:'same'}),
        {sourceId:11,attachments:[{attachment:{id:'abcd1234',fileName:'paper.pdf',isPrimary:true},
          relativePath:'paper.pdf',sha256:n?digest:' '+digest.toUpperCase()+' '}],
        notes:[{type:'note',content:'shared',dateAdded:28,dateModified:28}]})
      const r=v1?await f.transfer.importArchiveData({items:[rec.item],collections:[]},'root',{},'',true):await f.restore([rec],1)
      assert.ok(r.success,r.message)
    }
    assert.equal(f.rows.size,2)
    assert.equal(f.attachments.length,collision?2:1)
    assert.equal(f.rows.get(2).summary,'local edit')
  }
})

for(const v1 of [false,true]){
  const format=v1?'V1':'JSONL'
  test('legacy replay keeps independent anonymous parents apart before either gets a number '+format,async t=>{
    for(const mode of ['files','notes','both']){
      const {f,restore,pdf,note}=legacyReplayFixture(t,v1)
      const rec=(id,n,linked=false)=>item(f.make({...siblingWork(),id,link:linked?'https://test.com/'+n:'',
        dateAdded:11,dateModified:linked?121:120}),{sourceId:id,
        notes:mode==='files'?[]:[note(n,n==='A'?30:31)],attachments:mode==='notes'?[]:[pdf(n,true,false)]})
      await restore(rec(0,'A'),rec(0,'B'))
      assert.equal(f.rows.size,2,mode)
      await restore(rec(0,'B'),rec(0,'A'))
      await restore(rec(11,'A'),rec(12,'B'))
      await restore(rec(11,'A',true),rec(12,'B',true))
      assert.deepEqual([...f.rows.values()].map(row=>row.link),['https://test.com/A','https://test.com/B'])
      if(mode!=='files')assert.deepEqual([...f.notes.values()].map(n=>n.articleId+':'+n.content),['1:A','2:B'])
      if(mode!=='notes')assert.deepEqual(f.attachments.map(a=>[a.itemId,a.fileName,a.isPrimary]),
        [[1,'paper.pdf',true],[2,'second.pdf',true]])
    }
  })

  test('legacy replay separates anonymous siblings with shared and independent notes '+format,async t=>{
    for(const sameClock of [true,false])for(const extra of [true,false,'undated','files only']){
      const {f,restore,pdf,note,data}=legacyReplayFixture(t,v1)
      const rec=(id,n,linked=false)=>item(f.make({...data,id,link:linked?'https://test.com/'+n:'',
        dateAdded:11,dateModified:linked?121:120}),{sourceId:id,
        notes:extra==='files only'?[]:[{...note('common',20),dateModified:n==='A'||sameClock?25:22},
          note(n,extra==='undated'?0:n==='A'?30:31)],
        attachments:extra===true||extra==='files only'?[pdf(n,false)]:[]})
      await restore(rec(0,'A'),rec(0,'B'))
      assert.equal(f.rows.size,2)
      await restore(rec(0,'B'),rec(0,'A'))
      await restore(rec(11,'A'),rec(12,'B'))
      await restore(rec(11,'A',true),rec(12,'B',true))
      assert.deepEqual([...f.rows.values()].map(row=>row.link),['https://test.com/A','https://test.com/B'])
      assert.deepEqual([...f.notes.values()].map(n=>n.articleId+':'+n.content),
        extra==='files only'?[]:['1:common','1:A','2:common','2:B'])
      if(extra===true||extra==='files only')assert.deepEqual(f.attachments.map(a=>[a.itemId,a.fileName]),
        [[1,'paper.pdf'],[2,'second.pdf']])
    }
  })

  test('legacy replay retains an exact anonymous receipt across a local primary edit '+format,async t=>{
    const {f,restore,pdf,note,data}=legacyReplayFixture(t,v1)
    const rec=()=>item(f.make(data),{sourceId:0,notes:[note('original')],attachments:[pdf('A',true,false)]})
    await restore(rec())
    const primary=f.attachments[0]
    f.files.set(primary.path,f.files.get('root/second.pdf'))
    await restore(rec())
    await restore(rec())
    assert.equal(f.rows.size,1)
    assert.equal(f.notes.size,1)
    assert.equal(f.files.get(primary.path),f.files.get('root/second.pdf'))
    assert.ok(f.attachments.every(file=>file.itemId===1))
  })

  test('legacy replay matches unchanged anonymous note content across independent revision clocks '+format,async t=>{
    for(const supplement of [false,true]){
      const {f,restore,pdf,note,data}=legacyReplayFixture(t,v1)
      const rec=(dateModified,created=28)=>item(f.make(data),{sourceId:0,
        notes:[{...note('original',created),dateModified}],attachments:supplement?[pdf('A',false)]:[]})
      await restore(rec(32))
      await restore(rec(28))
      await restore(rec(28))
      assert.equal(f.rows.size,1)
      assert.equal(f.notes.size,1)
      assert.equal([...f.notes.values()][0].dateModified,32)
      assert.equal(f.attachments.length,Number(supplement))
      await restore(rec(31,31))
      assert.equal(f.rows.size,2)
    }
  })

  test('legacy replay distinguishes an edited anonymous sibling by its verified primary '+format,async t=>{
    for(const mode of ['edit','new id','no id','edited anonymous','edit with URL','both']){
      const {f,b,restore,pdf,note,data}=legacyReplayFixture(t,v1)
      const rec=(id,n,linked=false,change=false)=>{
        const file=pdf(n,true,false)
        if(change&&['new id','both'].includes(mode))file.attachment.id='adcc1234'
        if(change&&mode==='no id')delete file.attachment.id
        const edited=change&&['edit','both','edited anonymous','edit with URL'].includes(mode)
        const notes=[edited?{...note('updated',30),dateModified:40}:note(n,n==='A'?30:31)]
        return item(f.make({...data,id,link:linked?'https://test.com/'+n:'',dateAdded:11,dateModified:linked?121:120}),
          {sourceId:id,notes,attachments:[file]})
      }
      await restore(rec(0,'A'),rec(0,'B'))
      if(mode==='edited anonymous'){
        await restore(rec(0,'A',false,true))
        assert.equal(f.rows.size,2,mode)
      }
      await restore(rec(11,'A',false,mode!=='edit with URL'),rec(12,'B'))
      assert.equal(await b.archiveHint('legacyRow:1'),'11',mode)
      assert.equal(await b.archiveHint('legacyRow:2'),'12',mode)
      await restore(rec(11,'A',true,true),rec(12,'B',true))
      await restore(rec(0,'A',false,true),rec(0,'B'))
      assert.deepEqual([...f.rows.values()].map(row=>row.link),['https://test.com/A','https://test.com/B'],mode)
      assert.equal(f.attachments.length,2,mode)
      for(const row of f.notes.values())assert.equal(row.articleId,row.content==='B'?2:1,mode)
    }
  })

  test('legacy replay checks role and bytes after primary and supplement IDs are swapped '+format,async t=>{
    for(const different of [false,true]){
      const {f,restore,pdf,note,data}=legacyReplayFixture(t,v1)
      const rec=id=>{
        const p=pdf('A',true,false),s=pdf('B',false,false)
        if(id){
          const previous=p.attachment.id
          p.attachment.id=s.attachment.id
          s.attachment.id=previous
          if(different)p.relativePath='second.pdf'
        }
        return item(f.make({...data,id}),{sourceId:id,notes:[note('original')],attachments:[p,s]})
      }
      await restore(rec(0))
      await restore(rec(11))
      await restore(rec(11))
      assert.equal(f.rows.size,different?2:1)
      assert.equal(f.attachments.filter(file=>file.itemId===1).length,2)
      assert.equal(f.attachments.find(file=>file.itemId===1&&file.isPrimary).fileName,'paper.pdf')
    }
  })

  test('legacy replay reassociates rotated attachment IDs by role name and verified content '+format,async t=>{
    for(const order of [[0,2,1],[2,0,1],[1,2,0]])for(const different of [false,true]){
      const {f,restore,pdf,note,data}=legacyReplayFixture(t,v1)
      f.files.set('root/third.pdf',f.files.get('root/paper.pdf').replace('300 300','300 309'))
      const rec=id=>{
        const attachments=[pdf('A',true,false),pdf('B',false,false),
          {attachment:{id:'bbbb1234',fileName:'third.pdf',isPrimary:false},relativePath:'third.pdf'}]
        if(id){
          const ids=attachments.map(file=>file.attachment.id)
          attachments.forEach((file,i)=>file.attachment.id=ids[order[i]])
          if(different)attachments[1].relativePath='third.pdf'
        }
        return item(f.make({...data,id}),{sourceId:id,notes:[note('A')],attachments})
      }
      await restore(rec(0))
      await restore(rec(11))
      await restore(rec(11))
      assert.equal(f.rows.size,different?2:1,order.join())
      assert.equal(f.notes.size,different?2:1)
      assert.equal(f.attachments.filter(a=>a.itemId===1).length,3)
    }
  })

  test('legacy replay accepts a changed note clock with an independently verified primary '+format,async t=>{
    for(const local of [false,true]){
      const {f,restore,pdf,note,data}=legacyReplayFixture(t,v1)
      const rec=id=>item(f.make({...data,id}),{sourceId:id,notes:[id&&!local?
        {...note('updated'),dateModified:32}:note('original')],attachments:[pdf('A',true,false)]})
      await restore(rec(0))
      if(local)Object.assign([...f.notes.values()][0],{content:'updated',dateModified:32})
      await restore(rec(11))
      await restore(rec(11))
      assert.equal(f.rows.size,1)
      assert.equal(f.attachments.length,1)
      assert.ok([...f.notes.values()].every(n=>n.articleId===1))
      assert.ok([...f.notes.values()].some(n=>n.content==='updated'))
    }
  })

  test('legacy replay verifies a renamed attachment ID by the sole primary bytes '+format,async t=>{
    for(const mode of ['renumbered','missing','other bytes']){
      const {f,restore,pdf,note,data}=legacyReplayFixture(t,v1)
      const rec=id=>{
        const file=pdf('A',true,false)
        if(id)file.attachment.id=mode==='missing'?'':'adcc1234'
        return item(f.make({...data,id}),{sourceId:id,notes:[note('original')],attachments:[file]})
      }
      await restore(rec(0))
      if(mode==='other bytes')f.files.set('root/paper.pdf',f.files.get('root/second.pdf'))
      await restore(rec(11))
      await restore(rec(11))
      assert.equal(f.rows.size,mode==='other bytes'?2:1,mode)
      assert.equal(f.attachments.length,f.rows.size)
      assert.equal(f.notes.size,f.rows.size)
    }
  })

  test('legacy replay finds a unique primary without source ID or SHA after local edits '+format,async t=>{
    const {f,restore,pdf}=legacyReplayFixture(t,v1)
    const rec=(id,n,linked=false)=>{
      const file=pdf(n,true,false)
      delete file.attachment.id
      return item(f.make({...siblingWork(),id,link:linked?'https://test.com/'+n:'',dateAdded:11,
        dateModified:linked?121:120}),{sourceId:id,attachments:[file]})
    }
    await restore(rec(11,'A'),rec(12,'B'))
    await restore(rec(11,'A',true),rec(12,'B',true))
    Object.assign(f.rows.get(2),{dateModified:500,summary:'local edit',itemType:'book'})
    for(let i=0;i<3;i++)await restore(rec(0,'B'))
    assert.equal(f.rows.size,2)
    assert.equal(f.attachments.length,2)
    assert.equal(f.rows.get(2).summary,'local edit')
  })

  test('legacy replay binds an inferred SHA to the actual imported file '+format,async t=>{
    const {f,restore,pdf}=legacyReplayFixture(t,v1)
    const rec=(id,n,linked=false)=>item(f.make({...siblingWork(),id,link:linked?'https://test.com/'+n:'',
      dateAdded:11,dateModified:linked?121:120}),{sourceId:id,attachments:[pdf(n,true,false)]})
    await restore(rec(11,'A'),rec(12,'B'))
    await restore(rec(11,'A',true))
    const hash=f.storage.sha256File
    let changed=false
    f.storage.sha256File=async(p,...args)=>{
      const value=await hash(p,...args)
      if(!changed&&p==='root/second.pdf'){changed=true;f.files.set(p,f.files.get('root/paper.pdf'))}
      return value
    }
    const row=rec(0,'B')
    const result=v1?await f.transfer.importArchiveData({items:[row.item],collections:[]},'root',{},'',true):
      await f.restore([row],1)
    assert.ok(changed)
    assert.equal(result.success,false)
    assert.equal(f.rows.size,2)
    assert.equal(f.attachments.length,2)
    assert.notEqual(f.files.get(f.attachments[0].path),f.files.get(f.attachments[1].path))
  })

  test('legacy replay verifies missing digests before selecting an owner and before committing '+format,async t=>{
    for(const mode of ['missing','busy','offline','changed after hash']){
      const {f,b,restore,pdf,note,data}=legacyReplayFixture(t,v1)
      const rec=id=>item(f.make({...data,id}),{sourceId:id,notes:id?[note('original'),note('new',32)]:[note('original')],
        attachments:[pdf('A',true,false)]})
      await restore(rec(0))
      const hash=f.storage.sha256File
      let reads=0
      f.storage.sha256File=async(p,...args)=>{
        const value=await hash(p,...args)
        if(p==='root/paper.pdf'){
          reads++
          if(mode==='missing'&&reads===1)f.files.delete(p)
          if(mode==='offline'||(mode==='busy'&&reads===1))throw Error('offline')
          if(mode==='changed after hash'&&reads===2)f.files.set(p,f.files.get('root/second.pdf'))
        }
        return value
      }
      const row=rec(11)
      const result=v1?await f.transfer.importArchiveData({items:[row.item],collections:[]},'root',{},'',true):
        await f.restore([row],1)
      assert.equal(result.success,mode==='busy',mode)
      assert.equal(f.rows.size,1,mode)
      assert.equal(f.notes.size,mode==='busy'?2:1,mode)
      assert.equal(f.attachments.length,1,mode)
      assert.equal(await b.archiveHint('legacyRow:1'),mode==='busy'?'11':'',mode)
    }
  })

  test('legacy replay refuses a missing or invalid declared file before binding its parent '+format,async t=>{
    for(const mode of ['missing','replaced','offline','changed after hash']){
      const {f,b,restore,pdf,note,data}=legacyReplayFixture(t,v1)
      const rec=id=>item(f.make({...data,id}),{sourceId:id,notes:id?[note('original'),note('new',32)]:[note('original')],
        attachments:[pdf('A')]})
      await restore(rec(0))
      const row=rec(11)
      const hash=f.storage.sha256File
      if(mode==='missing')f.files.delete('root/paper.pdf')
      if(mode==='replaced')f.files.set('root/paper.pdf',f.files.get('root/second.pdf'))
      f.storage.sha256File=async(p,...args)=>{
        const value=await hash(p,...args)
        if(p==='root/paper.pdf'){
          if(mode==='offline')throw Error('offline')
          if(mode==='changed after hash')f.files.set(p,f.files.get('root/second.pdf'))
        }
        return value
      }
      const result=v1?await f.transfer.importArchiveData({items:[row.item],collections:[]},'root',{},'',true):
        await f.restore([row],1)
      assert.equal(result.success,false,mode)
      assert.equal(result.failed,1,mode)
      assert.equal(f.rows.size,1,mode)
      assert.equal(f.notes.size,1,mode)
      assert.equal(f.attachments.length,1,mode)
      assert.equal(await b.archiveHint('legacyRow:1'),'',mode)
    }
  })

  test('legacy replay reports incomplete rollback for changed unpublished bytes '+format,async t=>{
    for(const declared of [true,false]){
      const {f,pdf,data}=legacyReplayFixture(t,v1)
      const row=item(f.make({...data,id:12}),{sourceId:12,attachments:[pdf('A',false,declared)]})
      const save=f.storage.saveFileToHexStorage
      f.storage.saveFileToHexStorage=(id,path,...args)=>save(id,'root/second.pdf',...args)
      f.storage.deleteAttachmentFiles=async (a,context,digest)=>sha(f.files.get(a.path))===digest&&f.files.delete(a.path)
      const result=v1?await f.transfer.importArchiveData({items:[row.item],collections:[]},'root',{},'',true):
        await f.restore([row],1)
      assert.equal(result.success,false)
      assert.equal(result.failed,1)
      assert.match(result.message,/未能完整回滚/)
      assert.deepEqual([result.imported,result.merged,result.attachments],[0,0,0])
      assert.equal(f.rows.size,0)
      assert.equal(f.attachments.length,0)
      assert.equal(f.files.get('local/eeee1234/paper.pdf'),f.files.get('root/second.pdf'))
    }
  })

  test('native import checks actual storage cleanup and rollback counts '+format,async t=>{
    for(const mode of ['complete','short','unlink denied','false access','unlink ignored','stat denied',
      'copy throws','target appears','replaced','existing','move then throw','move ignored','move copied',
      'move copied then throw']){
      const {f,pdf,data}=legacyReplayFixture(t,v1)
      const target='local/eeee1234/paper.pdf', bytes=f.files.get('root/paper.pdf')
      const other=f.files.get('root/second.pdf')
      const missing=()=>Object.assign(Error('missing'),{code:13900002})
      let staged='', changed=false, removals=0
      if(mode==='existing')f.files.set(target,other)
      const stat=p=>{
        if(!f.files.has(p))throw missing()
        if(mode==='stat denied'&&p===staged)throw Error('offline')
        return {size:f.files.get(p).length,ino:changed?52:51,isFile:()=>true}
      }
      const fs={
        accessSync:p=>mode!=='false access'&&f.files.has(p),statSync:stat,
        lstatSync:p=>{
          if(mode==='replaced'&&p===staged){changed=true;f.files.set(p,other)}
          return stat(p)
        },
        copyFileSync:(p,q)=>{
          staged=q
          f.files.set(q,['complete','target appears','move then throw','move ignored','move copied',
            'move copied then throw'].includes(mode)?bytes:'x')
          if(mode==='copy throws')throw Error('copy failed')
        },
        moveFileSync:(p,q,flag)=>{
          assert.equal(flag,1)
          if(mode==='target appears')f.files.set(q,other)
          if(f.files.has(q))throw Object.assign(Error('exists'),{code:13900015})
          if(mode==='move ignored')return
          f.files.set(q,f.files.get(p))
          if(mode==='move copied then throw')throw Error('copy succeeded but source removal failed')
          if(mode!=='move copied')f.files.delete(p)
          if(mode==='move then throw')throw Error('result unavailable')
        },
        unlinkSync:p=>{
          removals++
          if(mode==='unlink denied'||mode==='false access')throw Error('EPERM')
          if(mode!=='unlink ignored')f.files.delete(p)
        }
      }
      const S=Function('fs','Attachment','hilog',stripTypeScriptTypes(source('services/StorageService'))+
        '\nreturn StorageService')(fs,class{},{info(){},warn(){},error(){}})
      S.ensureHexDirForImport=id=>'local/'+id
      f.storage.saveFileToHexStorage=(...args)=>S.saveFileToHexStorage(...args)
      f.storage.resolveAttachmentPath=a=>'local/'+a.id+'/'+a.fileName
      f.add({...data,id:1,doi:'10.1000/existing'})
      const rows=[item(f.make({...data,doi:'10.1000/existing',id:10}),{sourceId:10}),
        item(f.make({...data,doi:'10.1000/new',id:11}),{sourceId:11,attachments:[pdf('A',false)]})]
      const result=v1?await f.transfer.importArchiveData({items:rows.map(r=>r.item),collections:[]},'root',{},'',true):
        await f.restore(rows,1)
      const ok=mode==='complete'
      const retained=['unlink denied','false access','unlink ignored','stat denied','replaced'].includes(mode)
      assert.equal(result.success,ok,mode+': '+result.message)
      assert.equal(result.failed,Number(!ok),mode)
      assert.deepEqual([result.imported,result.merged,result.attachments],ok?[1,1,1]:[0,0,0],mode)
      assert.equal(f.rows.size,ok?2:1,mode)
      assert.equal(f.attachments.length,Number(ok),mode)
      const ambiguous=['move then throw','move copied','move copied then throw'].includes(mode)
      if(!ok)assert.match(result.message,retained||ambiguous?/未能完整回滚/:/已撤销/,mode)
      assert.equal(f.files.get('root/paper.pdf'),bytes,mode)
      assert.equal(f.files.get(target),ok||ambiguous?bytes:
        ['target appears','existing'].includes(mode)?other:undefined,mode)
      if(staged){
        assert.notEqual(staged,target,mode)
        assert.equal(f.files.get(staged),retained?(mode==='replaced'?other:'x'):undefined,mode)
      }
      if(['existing','replaced','stat denied','move then throw'].includes(mode))assert.equal(removals,0,mode)
    }
  })

  test('legacy replay rolls back a failed batch including previously installed supplements '+format,async t=>{
    for(const declared of [true,false])for(const primary of [true,false]){
      const {f,b,pdf,data}=legacyReplayFixture(t,v1)
      const rows=[item(f.make({...data,id:11,title:'unrelated'}),{sourceId:11}),
        item(f.make({...data,id:12,title:'affected'}),{sourceId:12,
          attachments:[pdf('A',primary,declared),pdf('B',false,declared)]})]
      const save=f.storage.saveFileToHexStorage
      f.storage.saveFileToHexStorage=(id,path,...args)=>path==='root/second.pdf'?null:save(id,path,...args)
      f.storage.deleteItemFiles=async id=>{
        for(const row of await f.db.queryAttachmentsByItemId(id))f.files.delete(row.path)
        return true
      }
      f.storage.deleteAttachmentFiles=async (a,context,digest)=>sha(f.files.get(a.path))===digest&&f.files.delete(a.path)
      const result=v1?await f.transfer.importArchiveData({items:rows.map(r=>r.item),collections:[]},'root',{},'',true):
        await f.restore(rows,2)
      assert.equal(result.success,false)
      assert.equal(result.failed,1)
      assert.match(result.message,/已撤销/)
      assert.deepEqual([result.imported,result.attachments,result.merged],[0,0,0])
      assert.equal(f.rows.size,0)
      assert.equal(f.attachments.length,0)
      assert.equal(await b.archiveHint('legacyRow:1'),'')
      assert.deepEqual([...f.files.keys()].filter(k=>k.startsWith('local/')),[])
    }
  })

  for(const mode of ['notes','files','case','tags','new tags','three tags','three files','tied notes','padded','key order',
    'long notes','four notes','old key order','leading','trailing']){
    test('legacy replay upgrades historical ordered receipts without accepting unrelated edits '+format+' '+mode,async t=>{
      const {f,b,restore,pdf,note,data,accept}=legacyReplayFixture(t,v1)
      f.db.queryTagByName=name=>({id:name==='z'?1:2,name})
      f.db.addArticleTag=()=>false
      const record=(reverse=false,changed=false)=>{
        const notes=[note(changed?'other':'zeta',26),note('alpha',30)]
        const attachments=[pdf('B',false),pdf('A')]
        const tags=mode.endsWith('tags')?[{name:'z'},{name:'a'}]:[]
        if(mode==='three tags')tags.splice(0,2,{id:3,name:'a'},{id:2,name:'b'},{id:1,name:'z'})
        if(mode==='tied notes'){
          notes[0].dateModified=30
          notes.push({...note('beta',28),dateModified:30})
        }
        if(mode==='three files'){
          const extra=pdf('A',false)
          extra.attachment.id='bbbb1234'
          extra.attachment.fileName='extra.pdf'
          attachments.push(extra)
        }
        if(mode==='key order')tags.push(reverse?{name:'a',id:1}:{id:1,name:'a'})
        if(mode==='old key order')tags.push(reverse?{id:1,name:'z'}:{name:'z',id:1})
        if(mode==='long notes'){
          if(!changed)notes[0].content='z'.repeat(65000)
          tags.push({id:3,name:'a'},{id:2,name:'b'},{id:1,name:'z'})
          attachments.push({...pdf('A',false),attachment:{id:'bbbb1234',fileName:'extra.pdf',isPrimary:false}})
        }
        if(mode==='four notes'){
          notes.push(note('beta',28),note('delta',29))
          notes.forEach(n=>n.dateModified=30)
        }
        if(reverse){
          if(mode==='long notes')notes.reverse()
          if(mode==='four notes')notes.push(notes.shift())
          if(mode==='notes')notes.reverse()
          if(mode==='files')attachments.reverse()
          if(mode==='three tags')tags.push(tags.shift())
          else if(mode.endsWith('tags'))tags.reverse()
          if(mode==='tied notes')notes.push(notes.shift())
          if(mode==='three files')attachments.push(attachments.shift())
        }else if(mode==='case')attachments[0].sha256=attachments[0].sha256.toUpperCase()
        else if(mode==='padded')attachments[0].sha256=' '+attachments[0].sha256.toUpperCase()+' '
        else if(mode==='leading')attachments[0].sha256=' '+attachments[0].sha256
        else if(mode==='trailing')attachments[0].sha256=attachments[0].sha256+' '
        return item(f.make(data),{sourceId:0,notes,attachments,tags})
      }
      const old=record().item
      await accept(record())
      if(mode!=='new tags'&&mode!=='key order'){
        const notes=old.notes.map(n=>JSON.stringify([n.type,n.content,n.dateAdded,n.dateModified]))
        const files=old.attachments.map(({attachment:a,sha256})=>JSON.stringify([a.id,a.fileName,a.isPrimary,sha256]))
        const proof=sha(JSON.stringify([f.transfer.legacyRecordKey(old),notes,files,[],old.tags,[],'[]',0,null]))
        await b.store.executeSql("DELETE FROM citeora_app_metadata WHERE metadataKey GLOB 'legacySeen:1:doi:*'",[])
        await b.store.executeSql('INSERT INTO citeora_app_metadata(metadataKey,metadataValue) VALUES (?,?)',
          ['legacySeen:1:doi:'+proof,f.rows.get(1).doi])
      }
      await restore(record(true))
      assert.equal(f.rows.size,1,mode)
      assert.equal(f.rows.get(1).itemType,'book')
      assert.equal(f.attachments.length,2)
      assert.equal(f.notes.size,mode==='tied notes'?3:mode==='four notes'?4:2)
      await restore(record(true,true))
      assert.equal(f.rows.size,2)
      assert.equal([...f.notes.values()].find(n=>n.content==='other').articleId,2)
    })
  }
}

test('large import verifies the locked descriptor in a worker with no second open',async t=>{
  const disk=require('node:fs'),{Worker}=require('node:worker_threads')
  const dir=disk.mkdtempSync(resolve(require('node:os').tmpdir(),'Citeora-check-'))
  const path=resolve(dir,'paper.pdf')
  t.after(()=>{if(disk.existsSync(path))disk.unlinkSync(path);disk.rmdirSync(dir)})
  const bytes=Buffer.from(makePdf('X',2150000))
  disk.writeFileSync(path,bytes)
  const hashSource=source('utils/Sha256Compat')
  const digestSource=source('utils/ImportDigest').replace('@Concurrent','')
  const workerCode=stripTypeScriptTypes(`
    const {parentPort,workerData}=require('node:worker_threads')
    const canIUse=()=>false
    const fs={readSync:(fd,b)=>require('node:fs').readSync(fd,Buffer.from(b),0,Math.min(8191,b.byteLength),null)}
    ${hashSource}
    ${digestSource}
    parentPort.postMessage(verifyLockedImport(...workerData))
  `)
  const service=stripTypeScriptTypes('const canIUse=()=>false;'+hashSource+'\n'+digestSource+'\n'+source('services/StorageService'))+';return StorageService'
  for(const mode of ['locked','changed','busy','unsupported']){
    let open=false,locked=false,started=false
    const fs={
      OpenMode:{READ_ONLY:0},statSync:()=>({size:bytes.length,ctime:1,mtime:1,ino:1}),
      openSync:()=>{
        assert.ok(!open)
        open=true
        return {fd:disk.openSync(path,'r'),tryLock(){
          if(mode==='busy'||mode==='unsupported')throw Object.assign(Error(mode),{code:mode==='busy'?13900034:13900031})
          locked=true
        }}
      },
      readSync:(fd,b)=>disk.readSync(fd,Buffer.from(b),0,b.byteLength,null),
      closeSync:fd=>{open=false;locked=false;disk.closeSync(fd)}
    }
    const taskpool={execute:async (fn,...args)=>{
      assert.equal(fn.name,'verifyLockedImport')
      assert.ok(locked&&open)
      started=true
      const answer=await new Promise((resolve,reject)=>{
        const worker=new Worker(workerCode,{eval:true,workerData:args})
        worker.once('message',resolve)
        worker.once('error',reject)
      })
      assert.ok(locked&&open)
      return answer
    }}
    const S=Function('fs','taskpool',service)(fs,taskpool)
    S.yieldToUi=async()=>{}
    const expected=mode==='changed'?sha(Buffer.from('not the expected PDF')):sha(bytes)
    assert.equal(await S.verifyLargeImport(path,fs.statSync(path),expected),mode==='locked'||mode==='unsupported',mode)
    assert.equal(started,mode==='locked'||mode==='changed')
    assert.ok(!open&&!locked)
  }
})

test('import verification closes the first reader and compares the last block before yielding',async()=>{
  const code=stripTypeScriptTypes('const canIUse=()=>false;'+source('utils/Sha256Compat')+'\n'+
    source('services/StorageService'))+';return StorageService'
  for(const mode of ['small','native','fallback','short reads','changed tail','watched edit','truncated']){
    const size=mode==='small'?20:2150000
    const original=Buffer.from(makePdf('A',size)),changed=Buffer.from(makePdf('B',size))
    let bytes=original,active=null,opens=0,overlaps=0,nativeReads=0
    let lateYield=false,yields=0,mutated=false,notify=null
    const fs={
      OpenMode:{READ_ONLY:1},
      statSync:()=>({size:bytes.length,mtime:100,ctime:100,ino:10,ctimeNs:0n,mtimeNs:0n}),
      openSync:()=>{
        if(active){overlaps++;throw Error('only one reader allowed')}
        active={i:0,pass:++opens}
        return {fd:active}
      },
      closeSync:fd=>{assert.equal(fd,active);active=null},
      readSync:(fd,ab)=>{
        if(mode==='truncated'&&fd.pass===2&&fd.i>0)return 0
        const limit=mode==='short reads'?8191:ab.byteLength
        const n=bytes.copy(Buffer.from(ab),0,fd.i,fd.i+limit)
        fd.i+=n
        return n
      },
      createWatcher:(_path,_flags,listener)=>{
        if(mode!=='watched edit')throw Error('no watcher')
        return {start(){notify=listener},stop(){notify=null}}
      }
    }
    const fileHash={hash:async()=>{
      if(active){overlaps++;throw Error('only one reader allowed')}
      if(mode!=='native')throw Error('no native file hash')
      nativeReads++
      return sha(bytes)
    }}
    const S=Function('fs','fileHash','ServiceMsg',code)(fs,fileHash,{format:(_,args)=>args[0]})
    S.yieldToUi=async()=>{
      if(active?.pass!==2)return
      yields++
      if(active.i===bytes.length){
        lateYield=true
        bytes=changed
      }else if(!mutated&&mode==='changed tail'){
        bytes=changed
        mutated=true
      }else if(!mutated&&mode==='watched edit'){
        bytes=Buffer.from(original)
        bytes[10]^=1
        mutated=true
        notify()
      }
    }
    const verify=S.sha256File('paper.pdf',true,'',false,true)
    if(['truncated','changed tail','watched edit'].includes(mode)){
      await assert.rejects(verify,/changed during verification/,mode)
    }else{
      assert.equal(await verify,sha(original),mode)
      assert.equal(sha(bytes),sha(original),mode)
    }
    if(mode==='changed tail'||mode==='watched edit')assert.ok(mutated,mode)
    if(mode==='fallback'||mode==='short reads')assert.ok(yields>0,mode)
    assert.equal(lateYield,false,mode)
    assert.equal(active,null,mode)
    assert.equal(notify,null,mode)
    assert.equal(overlaps,0,mode)
    assert.equal(nativeReads,Number(mode==='native'),mode)
    assert.equal(opens,mode==='native'?1:2,mode)
  }
})

test('JSONL import protects live copies and reconciles attachment and item commits',async t=>{
  for(const mode of ['sweep','insert before','insert after','insert after unreadable',
    'delete before','delete after','delete replacement','item before','item after',
    'same size','same size unreadable','same size reserve failed','same size journal failed',
    'same size late','same size late ns','same size late coarse','same size late zero','same size late tick',
    'journal unavailable','journal unreadable',
    'missing parent','insert uncertain','insert retry uncertain','insert external uncertain',
    'insert external edited uncertain','delete uncertain','insert transient','delete transient']){
    const {fs,docs,ctx}=libraryFixture('storageMigration',t)
    const {f,b}=archiveCitationFixture(t,docs)
    const external=mode.includes('external')
    const staging=external?'/external/.citeora-incoming':ctx.filesDir+'/Storage'
    const id='eeee1234',bytes=makePdf('A',20),path=staging+'/'+id+'/paper.pdf'
    docs.set('root/paper.pdf',bytes)
    let copies=0
    fs.copyFileSync=(src,dst)=>{
      if(!external)assert.ok([...docs.keys()].some(p=>p.endsWith('-'+id+'.pending')))
      copies++
      docs.set(dst,docs.get(src))
    }
    const start=()=>Function('fs','Attachment','hilog','DBHelper','ServiceMsg','PreferencesUtil',
      stripTypeScriptTypes('const canIUse=()=>false;'+source('utils/Sha256Compat')+'\n'+source('services/StorageService'))+
      ';return StorageService')(fs,class{},{info(){},warn(){},error(){}},b,{format:(_,args)=>args[0]},
        {getStorageUri:()=>'/external'})
    const S=start()
    S.isExternalStorage=f.storage.isExternalStorage=()=>external
    S.externalPermissionHealthy=true
    S.getActiveRootPath=()=>external?'/external':ctx.filesDir
    S.getSandboxStorageDir=()=>ctx.filesDir+'/Storage'
    S.ensureDirectory=()=>true
    if(!external)S.ensureHexDirForImport=id=>ctx.filesDir+'/Storage/'+id
    const freshHash=S.sha256File
    S.sha256File=f.storage.sha256File
    Object.assign(f.storage,{
      resumeImportFiles:()=>S.resumeImportFiles(ctx),
      beginImportFile:(id,n,i,d)=>S.beginImportFile(id,n,i,d,ctx),
      finishImportFile:S.finishImportFile,
      privateImportStamp:a=>S.privateImportStamp(a,ctx),
      protectFailedImport:(a,c,d,stamp,journal)=>S.protectFailedImport(a,ctx,d,stamp,journal),
      reserveImportDirectory:S.reserveImportDirectory,
      resolveIncomingFilePath:rel=>S.resolveIncomingFilePath(rel,ctx,true),
      saveFileToHexStorage:(id,p,n,item,c,fail)=>S.saveFileToHexStorage(id,p,n,item,ctx,fail),
      resolveAttachmentPath:a=>staging+'/'+a.id+'/'+a.fileName,
      generateHexId:()=>'1234aaaa',
      deleteAttachmentFiles:(a,c,d,held)=>S.deleteAttachmentFiles(a,ctx,d,held),
      finishHeldFiles:(held,removed)=>S.finishHeldFiles(held,removed,ctx)
    })
    const itemRollback=mode.startsWith('item')
    let injected=false
    const rollback=b.store.rollBack
    const retain=b.retainMigrationFallback,lookup=b.queryAttachmentById
    if(mode==='journal unavailable')S.publishMetadata=()=>{injected=true;return false}
    if(mode==='journal unreadable'){
      const read=fs.readTextSync
      fs.readTextSync=p=>{if(p.endsWith('.pending')){injected=true;throw Error('offline')}return read(p)}
    }
    f.db.readCommittedImport=b.readCommittedImport
    f.db.prepareImport=b.prepareImport
    if(external){
      const published=a=>'/external/collection/'+a.id+'/'+a.fileName
      f.storage.resolveExternalAttachmentPath=published
      f.storage.syncLibraryStructure=async()=>{
        for(const a of await b.queryAttachmentsByItemId(1,true)){
          const src=f.storage.resolveAttachmentPath(a)
          if(docs.has(src))docs.set(published(a),docs.get(src))
        }
        return true
      }
      f.storage.removePrivateAttachmentCopy=()=>true
    }
    if(itemRollback){
      b.queryAttachmentsByItemId=f.db.queryAttachmentsByItemId
      const remove=f.db.permanentlyDeleteLiteratureItem
      f.db.permanentlyDeleteLiteratureItem=async(id,a,expected,check)=>{
        if(mode==='item after')assert.ok(await remove(id,a,expected,check))
        else assert.ok(await check())
        injected=true
        throw Error('unconfirmed item deletion')
      }
    }else{
      f.add({doi:'10.1000/foo'})
      b.store.query=p=>p.filters.id!==undefined?
        b.store.querySql('SELECT * FROM attachments WHERE id=?',[p.filters.id]):
        b.store.querySql('SELECT * FROM attachments WHERE itemId=?',[p.filters.itemId])
      b.queryAllAttachmentsAfterId=()=>[]
      b.queryAllLiteratureItemIds=()=>[1]
      f.db.queryAttachmentById=(...args)=>{
        if(injected&&mode==='insert after unreadable')throw Error('offline')
        return b.queryAttachmentById(...args)
      }
      f.db.queryAttachmentsByItemId=b.queryAttachmentsByItemId
      const commit=b.store.commit
      const interrupt=()=>{
        injected=true
        if(mode.includes('after'))commit()
        if(mode.endsWith('uncertain')||mode.endsWith('transient'))b.store.rollBack=()=>{
          if(mode.endsWith('transient'))b.store.rollBack=rollback
          throw Error('unconfirmed rollback')
        }
        throw Error('unconfirmed transaction')
      }
      f.db.insertAttachment=async(...args)=>{
        if(mode.startsWith('same size late')){
          // Keep reading the old descriptor while a rename changes the public path.
          const stat=fs.statSync,open=fs.openSync,read=fs.readSync
          const ns=mode.endsWith('zero')?0n:100000000000n
          fs.statSync=p=>mode.endsWith('tick')||mode.endsWith('zero')?
            {...stat(p),mtime:100,ctime:100,ino:10,ctimeNs:ns,mtimeNs:ns}:
            mode.endsWith('coarse')?{...stat(p),mtime:100,ctime:100}:({...stat(p),mtime:100,ctime:100,
            ino:mode.endsWith('ns')||docs.get(p)===bytes?10:11,mtimeNs:1n,
            ctimeNs:mode.endsWith('ns')&&docs.get(p)!==bytes?2n:1n})
          fs.openSync=(p,...a)=>p===path?{fd:{bytes:Buffer.from(docs.get(p)),i:0}}:open(p,...a)
          fs.readSync=(fd,ab)=>{
            if(!fd?.bytes)return read(fd,ab)
            const n=fd.bytes.copy(Buffer.from(ab),0,fd.i)
            fd.i+=n
            return n
          }
          S.yieldToUi=async()=>{injected=true;docs.set(path,makePdf('B',20))}
          f.storage.sha256File=freshHash
        }else if(mode.startsWith('same size')){
          injected=true
          docs.set(path,makePdf('B',20))
          assert.equal(docs.get(path).length,bytes.length)
          if(mode.endsWith('unreadable'))b.queryAttachmentById=()=>{throw Error('offline')}
          if(mode.endsWith('failed'))b.retainMigrationFallback=()=>{throw Error('retain unavailable')}
          if(mode.endsWith('journal failed'))S.publishMetadata=()=>false
        }
        if(mode==='missing parent'){
          injected=true
          f.rows.delete(1)
          await b.safeExecuteSql('DELETE FROM local_articles WHERE id=?',[1])
        }
        if(mode==='sweep'){
          injected=true
          assert.ok(docs.has(path))
          assert.equal(await S.cleanupOrphanedPrivateStorage(ctx),0)
        }
        if(mode.startsWith('insert')&&!injected)b.store.commit=interrupt
        try{return await b.insertAttachment(...args)}finally{b.store.commit=commit}
      }
      f.db.deleteAttachment=async(...args)=>{
        if(mode==='delete replacement'){
          injected=true
          await b.safeExecuteSql('UPDATE attachments SET createdTime=createdTime+1 WHERE id=?',[id])
        }else b.store.commit=interrupt
        try{return await b.deleteAttachment(...args)}finally{b.store.commit=commit}
      }
    }
    f.state.sync=!(mode.startsWith('delete')||itemRollback)
    const incoming=item(f.make({doi:'10.1000/foo'}),{attachments:[
      {attachment:{id,isPrimary:false,fileName:'paper.pdf',fileSize:bytes.length},
        relativePath:'paper.pdf',sha256:sha(bytes)}]})
    const result=await f.restore([incoming],1)
    assert.ok(injected,mode+' '+result.message)
    if(mode.startsWith('journal ')){
      assert.equal(result.success,false,mode)
      assert.equal(copies,0,mode)
      assert.equal(docs.has(path),false,mode)
      assert.equal((await b.queryAttachmentsByItemId(1,true)).length,0,mode)
      assert.equal(S.busyDirectories.size,0)
      continue
    }
    if(mode.endsWith('uncertain')){
      assert.equal(result.success,false,mode)
      assert.match(result.message,/未能完整回滚|无法完整回滚/)
      await assert.rejects(b.queryAttachmentsByItemId(1,true))
      await assert.rejects(b.queryAttachmentById(id,true))
      await assert.rejects(b.safeExecuteSql('DELETE FROM attachments'))
      b.store.rollBack=rollback
      if(external){
        const original=mode.includes('edited')?makePdf('B',20):bytes
        assert.equal(docs.get(path),bytes)
        docs.set(path,original)
        for(let retry=0;retry<2;retry++){
          const r=await f.restore([incoming],1)
          assert.equal(r.success,true,r.message)
          assert.equal(r.attachments,retry===0?1:0)
          assert.deepEqual((await b.queryAttachmentsByItemId(1,true)).map(a=>a.id),['1234aaaa'])
          assert.equal(docs.get('/external/collection/1234aaaa/paper.pdf'),bytes)
          assert.equal(docs.get(path),original)
        }
        continue
      }
      if(mode==='insert retry uncertain'){
        const retry=await f.restore([incoming],1)
        assert.equal(retry.success,true,retry.message)
        assert.equal(retry.attachments,1)
        await b.safeExecuteSql('DELETE FROM attachments WHERE itemId=-1')
        assert.equal((await b.queryAttachmentsByItemId(1,true)).length,1)
        await S.cleanupOrphanedPrivateStorage(ctx)
        assert.equal(docs.get(path),bytes)
        assert.ok(![...docs.keys()].some(p=>p.endsWith('.pending')))
        continue
      }
      await b.readCommittedImport(async()=>{})
      if(mode.startsWith('delete')){
        assert.equal(await S.recoverHeldFiles(ctx,ctx.filesDir),true)
        assert.equal(docs.get(path),bytes)
      }
      assert.equal((await b.queryAttachmentsByItemId(1)).length,Number(mode.startsWith('delete')))
      continue
    }
    const success=['sweep','insert after'].includes(mode)
    const retained=success||['delete before','delete transient','delete replacement','item before','insert after unreadable'].includes(mode)
    assert.equal(result.success,success,mode+' '+result.message)
    assert.equal(!!(await b.queryAttachmentsByItemId(1)).length,retained,mode)
    assert.equal(docs.get(path),mode.startsWith('same size')?makePdf('B',20):retained?bytes:undefined,mode)
    if(mode.startsWith('same size')){
      assert.match(result.message,/未能完整回滚/)
      if(mode.endsWith('journal failed')){
        const restarted=start()
        restarted.isExternalStorage=()=>false
        restarted.getActiveRootPath=()=>ctx.filesDir
        restarted.getSandboxStorageDir=()=>ctx.filesDir+'/Storage'
        const marker=[...docs.keys()].find(p=>p.endsWith('.pending'))
        assert.equal(JSON.parse(docs.get(marker)).stamp,'unpublished')
        await restarted.cleanupOrphanedPrivateStorage(ctx)
        assert.equal(docs.get(path),makePdf('B',20))
        b.retainMigrationFallback=retain
        await restarted.resumeImportFiles(ctx)
        assert.equal(docs.has(marker),false)
      }else if(mode.endsWith('unreadable')||mode.endsWith('failed')){
        assert.ok([...docs.keys()].some(p=>p.endsWith('.pending')))
        b.queryAttachmentById=lookup
        b.retainMigrationFallback=retain
        await S.cleanupOrphanedPrivateStorage(ctx)
        assert.equal(docs.get(path),makePdf('B',20))
        assert.ok(await S.recoverHeldFiles(ctx,ctx.filesDir))
        assert.ok(![...docs.keys()].some(p=>p.endsWith('.pending')))
      }
      assert.ok(await b.retainedMigrationPath(path))
      for(let pass=0;pass<2;pass++){
        await S.cleanupOrphanedPrivateStorage(ctx)
        assert.equal(docs.get(path),makePdf('B',20))
      }
      // Simulate resolving the retained file, then check the transient import lock separately.
      await b.releaseMigrationFallback(path)
    }
    if(mode==='insert after unreadable')assert.match(result.message,/未能完整回滚/)
    if(!itemRollback){
      await b.safeExecuteSql('DELETE FROM attachments WHERE id=?',[id])
      if(!docs.has(path))docs.set(path,bytes)
      assert.equal(await S.cleanupOrphanedPrivateStorage(ctx),1,mode+' must release the directory')
    }
  }
})

test('JSONL import verifies both move outcomes, file ownership, retries and final counts',async t=>{
  for(const mode of ['move read source','move read target','changed stat','fd','unlink then throw','rollback access',
    'edited first','edited second','no move','no move conflict','no move changed','no move long','permission','normal',
    'no move primary','no move conflict offline','copy collision','short collision','fd collision','deleted first']){
    const {f}=archiveCitationFixture(t)
    const bytes=makePdf('A',20),other=mode==='short collision'?'saved':makePdf('B',20)
    const name=mode==='no move long'?'字'.repeat(78)+'.pdf':'paper.pdf'
    const root='local/Storage/',target=root+'eeee1234/'+name
    f.files.set('root/paper.pdf',bytes)
    const err=code=>Object.assign(Error(String(code)),{code})
    let staged='',changed=false,moved=false,once=true,opened=0,unlinks=0
    const stat=p=>{
      if(!f.files.has(p))throw err(13900002)
      if(mode==='changed stat'&&p===staged&&once){
        once=false;f.files.set(p,other);changed=true;throw err(13900012)
      }
      return {size:f.files.get(p).length,ino:changed?52:51,isFile:()=>true}
    }
    const fs={OpenMode:{READ_ONLY:1},statSync:stat,lstatSync:stat,
      accessSync:p=>{
        if(mode==='rollback access'&&p===target)return false
        if(moved&&once&&((['move read target','no move conflict offline'].includes(mode)&&p===target)||
          (mode==='move read source'&&p===staged))){
          once=false;throw err(13900012)
        }
        return f.files.has(p)
      },
      openSync:p=>{opened++;if(mode==='fd collision')f.files.set(staged,other);return {fd:40}},closeSync(){},
      readSync:(fd,arr)=>{const b=Buffer.from(f.files.get(target));new Uint8Array(arr).set(b);return b.length},
      copyFileSync:(p,q)=>{
        staged=q
        if(mode.startsWith('fd')&&typeof p==='string'){f.files.set(q,'');throw err(13900020)}
        if(mode==='copy collision'||mode==='short collision'){f.files.set(q,other);throw err(13900012)}
        if(mode.startsWith('edited'))f.rows.get(mode==='edited first'?1:2).title='changed'
        if(mode==='deleted first')f.rows.delete(1)
        f.files.set(q,mode.startsWith('edited')||mode==='deleted first'||mode==='unlink then throw'?'x':bytes)
      },
      moveFileSync:(p,q,flag)=>{
        if(flag!==1)throw Error('unsafe overwrite')
        moved=true
        if(mode==='permission')throw err(13900012)
        if(mode.startsWith('no move conflict'))f.files.set(q,other)
        if(mode==='no move primary')throw err(13900016)
        if(mode==='no move changed')f.files.set(p,other)
        if(mode.startsWith('no move'))throw err(13900031)
        f.files.set(q,f.files.get(p))
        if(!mode.startsWith('move read'))f.files.delete(p)
      },
      unlinkSync:p=>{unlinks++;f.files.delete(p);if(mode==='unlink then throw')throw err(13900012)}
    }
    const S=Function('fs','Attachment','hilog','DBHelper',
      stripTypeScriptTypes('const canIUse=()=>false;'+source('utils/Sha256Compat')+'\n'+source('services/StorageService'))+
      ';return StorageService')(fs,class{},{info(){},warn(){},error(){}},f.db)
    S.isExternalStorage=()=>false
    S.ensureHexDirForImport=id=>root+id
    S.sha256File=f.storage.sha256File
    f.storage.saveFileToHexStorage=(...args)=>S.saveFileToHexStorage(...args)
    f.storage.resolveAttachmentPath=a=>root+a.id+'/'+a.fileName
    f.storage.deleteAttachmentFiles=(a,c,d)=>S.deleteAttachmentFiles(a,{filesDir:'local'},d)
    if(mode==='rollback access')f.db.insertAttachment=()=>{throw Error('insert failed')}
    const rows=[item(f.make({doi:'10.1000/prior',id:10,title:'prior'}),{sourceId:10}),
      item(f.make({doi:'10.1000/foo',id:36}),{sourceId:36,attachments:[
        {attachment:{id:'eeee1234',isPrimary:mode==='no move primary',fileName:name,fileSize:bytes.length},
          relativePath:'paper.pdf',sha256:sha(bytes)}]})]
    const result=await f.restore(rows,1)
    const success=['fd','no move','no move long','no move primary','normal'].includes(mode)
    const retained=mode.startsWith('edited')
    assert.equal(result.success,success,mode+' '+result.message)
    assert.equal(result.failed,Number(!success),mode)
    assert.equal(f.rows.size,success?2:Number(retained),mode)
    assert.deepEqual([result.imported,result.merged,result.attachments],[f.rows.size,0,Number(success)],mode)
    assert.equal(f.attachments.length,Number(success),mode)
    const foreign=['changed stat','no move changed','copy collision','short collision','fd collision'].includes(mode)
    if(!success)assert.match(result.message,retained||mode==='deleted first'||mode.startsWith('move read')||
      foreign||mode.startsWith('no move conflict')?/未能完整回滚/:/已撤销/,mode)
    if(mode==='fd')assert.ok(opened)
    if(mode==='rollback access')assert.equal(unlinks,1)
    if(success){
      const file=f.attachments[0]
      assert.equal(f.files.get(f.storage.resolveAttachmentPath(file)),bytes)
      assert.ok(file.fileName.endsWith('.pdf')&&Buffer.byteLength(file.fileName)<=255)
      if(mode==='no move')assert.ok(file.fileName.endsWith(name))
      assert.ok((await f.restore(rows,1)).success)
      assert.equal(f.attachments.length,1)
      assert.equal([...f.files.keys()].filter(k=>k.startsWith(root)).length,1)
    }else{
      assert.equal(f.files.get(target),mode.startsWith('no move conflict')?other:mode.startsWith('move read')?bytes:undefined,mode)
      assert.equal(f.files.get(staged),foreign?other:undefined,mode)
    }
  }
})

// Recreate the wire format of a pre-marker exporter, including the original
// zero clock. Stripping markers from a current portable backup is insufficient.
async function historicalRecords(f){
  assert.ok((await f.backup()).success)
  const lines=withoutRestoreMarkers(f).trim().split('\n').map(JSON.parse)
  for(const entry of lines){
    delete entry.artifactRelayDispute
    delete entry.explicitRelayDisputes
  }
  return lines
}

async function replayHistorical(f,lines){
  f.state.output=lines.map(r=>JSON.stringify(r)).join('\n')+'\n'
  const result=await f.replay()
  assert.ok(result.success,result.message)
}

test('historical ZIP tracks the contested owner across split, reordered and relayed archives',async t=>{
  for(const mode of ['split','reverse','equal','sparse','doi','relay','independent','unrelated DOI','same year DOI']){
    const [a,b,c]=[1,2,3].map(()=>archiveCitationFixture(t).f)
    const independent=['independent','unrelated DOI','same year DOI'].includes(mode)
    a.add({...siblingWork(),dateAdded:100,dateModified:55})
    a.add({...siblingWork('51'),dateAdded:101,dateModified:mode==='equal'?55:200,
      title:'Revised',author:mode==='sparse'?'':'Different',link:'https://else.test',
      year:mode==='sparse'?0:mode.toLowerCase().includes('doi')?2020:2024,
      doi:mode.toLowerCase().includes('doi')?'10.7777/moved':''})
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    const lines=await historicalRecords(a)
    const first=lines.find(r=>r.item?.item.pages==='1')
    delete first.artifactFirstRevision
    if(!independent)first.artifactContested=true
    if(mode==='relay')for(const entry of lines)if(entry.item)entry.restoredRevision=0
    if(['split','reverse','doi'].includes(mode)){
      lines.at(-1).itemCount=1
      for(const page of mode==='reverse'?['1','51']:['51','1']){
        await replayHistorical(b,lines.filter(r=>!r.item||r.item.item.pages===page))
      }
    }else await replayHistorical(b,lines)
    await publishBetween(b,c)
    for(const f of [b,c]){
      const row=[...f.rows.values()].find(x=>x.pages==='1'),key=await f.transfer.artifactIdentity(row)
      assert.equal(await acceptsPackage(f,zip,key,row),independent,mode)
      assert.equal(await f.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),independent,mode)
    }
  }
})

test('historical flag edits and same-millisecond DOI renames beat earlier deletions in both orders',async t=>{
  for(const edit of [{isStarred:true},{isStarred:false},{readStatus:2},{title:'revision'}]){
    const [a,b]=[1,2].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateAdded:11,dateModified:edit.title?100:0,
      doi:edit.title?'10.7777/a':'',isStarred:edit.isStarred===false})
    await publishBetween(a,b)
    Object.assign(b.rows.get(1),{dateModified:250,deletedAt:250})
    const tombstones=await historicalRecords(b)
    const first=a.transfer.artifactRevision(a.rows.get(1))
    Object.assign(a.rows.get(1),edit,{dateModified:400})
    a.state.now=edit.title||edit.readStatus?400:610
    const changes=await historicalRecords(a)
    if(!edit.title)changes.find(r=>r.item).artifactFirstRevision=first
    for(const reverse of [true,false]){
      const d=archiveCitationFixture(t).f
      for(const lines of reverse?[changes,tombstones,changes]:[tombstones,changes,tombstones])await replayHistorical(d,lines)
      const row=d.rows.get(1)
      assert.deepEqual([row?.deletedAt,row?.dateModified],[0,400])
      for(const [key,value] of Object.entries(edit))assert.equal(row[key],value)
    }
  }
})

test('pre-marker pagination time cannot undo a reading edit or refill a cleared description',async t=>{
  for(const mode of ['star','unstar','doi','zero DOI','promoted','anonymous']){
    const [a,c]=[1,2].map(()=>archiveCitationFixture(t).f)
    const flag=mode==='star'||mode==='unstar'
    a.add({...siblingWork(),dateAdded:mode==='zero DOI'?0:11,dateModified:0,
      doi:mode.toLowerCase().includes('doi')?'10.7777/a':'',isStarred:mode==='unstar',summary:'text',keywords:'old'})
    c.state.now=200
    await publishBetween(a,c)
    const first=a.transfer.artifactRevision(a.rows.get(1))
    Object.assign(a.rows.get(1),{dateAdded:mode==='zero DOI'?500:11,dateModified:500})
    a.state.now=670
    const old=await historicalRecords(a)
    const record=old.find(r=>r.item)
    if(!record.item.item.doi)record.artifactFirstRevision=first
    if(mode==='anonymous')delete record.origin
    Object.assign(c.rows.get(1),{dateModified:400,...(flag?{isStarred:mode==='star',readStatus:2}:
      {summary:'',keywords:'',...(mode==='promoted'?{doi:'10.7777/a'}:{})})})
    c.state.now=680
    assert.ok((await c.backup()).success)
    const current=c.state.output.trim().split('\n').map(JSON.parse)
    const edit=flag?await historicalRecords(c):current
    if(flag)edit.find(r=>r.item).artifactFirstRevision=first
    const middle=archiveCitationFixture(t).f
    middle.state.now=790
    await replayHistorical(middle,old)
    assert.ok((await middle.backup()).success)
    const relayed=middle.state.output.trim().split('\n').map(JSON.parse)
    for(const snapshot of [old,relayed])for(const reverse of [true,false]){
      const d=archiveCitationFixture(t).f
      for(const lines of reverse?[edit,snapshot,edit]:[snapshot,edit,snapshot])await replayHistorical(d,lines)
      const row=d.rows.get(1)
      assert.deepEqual([d.rows.size,row.dateModified],[1,400],mode)
      if(flag)assert.deepEqual([row.readStatus,row.isStarred],[2,mode==='star'])
      else assert.deepEqual([row.keywords,row.summary],['',''])
    }
  }
})

test('unproven old creation dates and rewritten relay descriptions cannot silently move an anonymous ZIP',async t=>{
  for(const mode of ['early','early DOI','relay summary','relay keywords','relay DOI','manual skip','manual approve','automatic']){
    const [a,b]=[1,2].map(()=>archiveCitationFixture(t).f)
    const early=mode.startsWith('early')
    a.add({...siblingWork(),dateAdded:100,dateModified:55})
    a.add({...siblingWork('51'),dateAdded:early?8:101,dateModified:200,
      title:'Revised',author:'Other',year:2024,link:'https://other.example.org',
      doi:mode.includes('DOI')?'10.7777/moved':'',summary:mode.endsWith('summary')?'changed':'',
      keywords:mode.endsWith('keywords')?'new words':''})
    const zip=item({...a.rows.get(1),dateAdded:0},{attachments:[{id:'one'}]})
    const lines=await historicalRecords(a),original=lines.find(r=>r.item?.item.pages==='1')
    delete original.artifactFirstRevision
    if(!early){
      original.artifactContested=true
      for(const entry of lines)if(entry.item&&!entry.item.item.doi)entry.restoredRevision=0
    }
    const manual=mode.startsWith('manual')
    let calls=0
    b.transfer.readJsonlRecords=async (_,handle)=>{
      for(const [i,r] of lines.entries())await handle(JSON.stringify(r),i+1)
    }
    const readArchive=b.transfer.readJsonlRecords
    const yes=mode==='manual approve'
    const result=await b.transfer.importJsonlArchive('library.jsonl','root',{},false,manual,undefined,
      async(label,peers)=>{calls++;assert.ok(label.includes('2020'));assert.equal(peers.length,1);return yes})
    assert.ok(result.success,result.message)
    assert.equal(calls,Number(manual))
    const row=[...b.rows.values()].find(x=>x.pages==='1'),key=await b.transfer.artifactIdentity(row)
    assert.equal(await acceptsPackage(b,zip,key,row),yes,mode)
    assert.equal(await b.transfer.matchesPriorMetadata(JSON.stringify(zip),key,row),yes)
    if(yes){
      assert.equal(await acceptsPackage(b,item({...a.rows.get(1),dateAdded:0,dateModified:54}),key,row),false)
      b.transfer.readJsonlRecords=readArchive
      const replay=await b.transfer.importJsonlArchive('library.jsonl','root',{},false,true,undefined,
        async()=>{calls++;return false})
      assert.ok(replay.success,replay.message)
      assert.equal(calls,1)
      assert.equal(await acceptsPackage(b,zip,key,row),true)
    }
  }
})

test('old flag edits merge progress independently and survive missing UUID on the first deletion replay',async t=>{
  for(const starred of [false,true])for(const missing of [false,true]){
    const a=archiveCitationFixture(t).f
    a.add({...siblingWork(),isStarred:!starred,dateAdded:11,dateModified:0})
    const first=a.transfer.artifactRevision(a.rows.get(1))
    a.state.now=670
    Object.assign(a.rows.get(1),{dateModified:300,readStatus:2,deletedAt:missing?300:0})
    const earlier=await historicalRecords(a)
    Object.assign(a.rows.get(1),{dateModified:400,readStatus:0,isStarred:starred,deletedAt:0})
    a.state.now=680
    const later=await historicalRecords(a)
    for(const entry of [...earlier,...later])if(entry.item){
      delete entry.restoreBase
      delete entry.legacyRevision
      entry.artifactFirstRevision=first
      if(missing)delete entry.origin
    }
    for(const reverse of [false,true]){
      const d=archiveCitationFixture(t).f
      for(const lines of reverse?[later,earlier]:[earlier,later])await replayHistorical(d,lines)
      const row=d.rows.get(1)
      assert.deepEqual([d.rows.size,row.deletedAt,row.dateModified,row.isStarred,row.readStatus],
        [1,0,400,starred,missing?0:2])
    }
  }
})

test('equal-clock metadata fills and reading progress are applied together on the first import',async t=>{
  for(const field of ['summary','keywords','publication']){
    const [a,b]=[1,2].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),dateModified:300,dateAdded:11,readStatus:0})
    a.state.now=670
    await publishBetween(a,b)
    Object.assign(a.rows.get(1),{[field]:'additional',readStatus:2})
    a.state.now=680
    await publishBetween(a,b)
    const row=b.rows.get(1)
    assert.deepEqual([b.rows.size,row[field],row.readStatus],[1,'additional',2],field)
  }
})

test('an earlier empty DOI description does not erase real legacy additions',async t=>{
  for(const filled of [{summary:'added'},{keywords:'key'},{summary:'added',keywords:'key'}]){
    const a=archiveCitationFixture(t).f
    a.add({...siblingWork(),doi:'10.7777/a',dateAdded:11,dateModified:100})
    assert.ok((await a.backup()).success)
    const empty=a.state.output.trim().split('\n').map(JSON.parse)
    a.state.now=670
    Object.assign(a.rows.get(1),filled,{dateModified:500})
    const edited=await historicalRecords(a)
    for(const reverse of [false,true]){
      const d=archiveCitationFixture(t).f
      for(const lines of reverse?[empty,edited,empty]:[edited,empty,edited])await replayHistorical(d,lines)
      const row=d.rows.get(1)
      assert.deepEqual([row.dateModified,row.summary,row.keywords],[500,filled.summary||'',filled.keywords||''])
    }
  }
})

test('DOI restore provenance protects a clear combined with an independent edit',async t=>{
  for(const edit of [{isStarred:true},{title:'rename'},{keywords:'new words'},{isStarred:true,readStatus:2}]){
    const [a,c]=[1,2].map(()=>archiveCitationFixture(t).f)
    a.add({...siblingWork(),doi:'10.7777/a',dateAdded:11,dateModified:0,summary:'old',keywords:'before'})
    c.state.now=200
    await publishBetween(a,c)
    Object.assign(a.rows.get(1),{dateModified:500})
    a.state.now=670
    const old=await historicalRecords(a)
    Object.assign(c.rows.get(1),{dateModified:400,summary:'',keywords:'',...edit})
    c.state.now=680
    assert.ok((await c.backup()).success)
    const latest=c.state.output.trim().split('\n').map(JSON.parse)
    for(const reverse of [false,true]){
      const d=archiveCitationFixture(t).f
      for(const lines of reverse?[latest,old,latest]:[old,latest,old])await replayHistorical(d,lines)
      const row=d.rows.get(1)
      assert.deepEqual([row.dateModified,row.summary,row.keywords],[400,'',edit.keywords||''])
      for(const [key,value] of Object.entries(edit))assert.equal(row[key],value)
    }
  }
})

test('JSONL registration verifies the entire PDF when a provider cannot watch already-read pages',async t=>{
  // Keep the visible page in the first block. Whitespace before xref pushes
  // the valid PDF over the large-file threshold without moving any objects.
  const pdf=label=>{
    const small=makePdf(label,20),offset=small.indexOf('xref\n'),gap=' '.repeat(2150000)
    return small.slice(0,offset)+gap+small.slice(offset).replace('startxref\n'+offset,'startxref\n'+(offset+gap.length))
  }
  const original=pdf('A'),edit=pdf('B')
  assert.equal(original.length,edit.length)
  assert.equal(original.slice(256*1024),edit.slice(256*1024))
  assert.notEqual(sha(original),sha(edit))
  const code=stripTypeScriptTypes('const canIUse=()=>false;'+source('utils/Sha256Compat')+'\n'+
    source('services/StorageService'))+';return StorageService'
  for(const mode of ['no watcher','start refused','healthy']){
    const {fs,docs,ctx}=libraryFixture('storageMigration',t)
    const {f,b}=archiveCitationFixture(t,docs)
    const id='1122eeee',path=ctx.filesDir+'/Storage/'+id+'/paper.pdf'
    docs.set('root/paper.pdf',original)
    const {statSync,openSync,readSync,closeSync}=fs
    let registering=false,opens=0,active=null,editAt=-1,overlap=false
    fs.copyFileSync=(src,dst)=>docs.set(dst,docs.get(src))
    fs.statSync=p=>({...statSync(p),ino:10,mtime:100,ctime:100,mtimeNs:0n,ctimeNs:0n})
    if(mode==='start refused')fs.createWatcher=()=>({start(){throw Error('no notifications')},stop(){}})
    fs.openSync=(p,...args)=>{
      if(p!==path)return openSync(p,...args)
      if(active){overlap=true;throw Error('only one reader')}
      active={offset:0,pass:registering?++opens:0}
      return {fd:active}
    }
    fs.readSync=(fd,buffer)=>{
      if(fd!==active)return readSync(fd,buffer)
      const data=docs.get(path)
      const n=Buffer.from(data.slice(fd.offset,fd.offset+Math.min(65535,buffer.byteLength))).copy(Buffer.from(buffer))
      fd.offset+=n
      return n
    }
    fs.closeSync=fd=>{if(fd===active)active=null;else closeSync(fd)}
    const S=Function('fs','Attachment','hilog','DBHelper','ServiceMsg','fileHash',code)(
      fs,class{},{info(){},warn(){},error(){}},b,{format:(_,args)=>args[0]},{hash:async()=>{throw Error('unsupported')}})
    Object.assign(S,{isExternalStorage:()=>false,getActiveRootPath:()=>ctx.filesDir,
      ensureDirectory:()=>true,ensureHexDirForImport:id=>ctx.filesDir+'/Storage/'+id,
      yieldToUi:async()=>{
        if(active?.pass===2&&editAt<0){
          editAt=active.offset
          if(mode!=='healthy')docs.set(path,edit)
        }
      }})
    Object.assign(f.storage,{
      beginImportFile:(id,n,i,d)=>S.beginImportFile(id,n,i,d,ctx),finishImportFile:S.finishImportFile,
      privateImportStamp:a=>S.privateImportStamp(a,ctx),
      protectFailedImport:(a,c,d,stamp,journal)=>S.protectFailedImport(a,ctx,d,stamp,journal),
      reserveImportDirectory:S.reserveImportDirectory,
      saveFileToHexStorage:(id,p,n,i,c,fail)=>S.saveFileToHexStorage(id,p,n,i,ctx,fail),
      resolveIncomingFilePath:rel=>S.resolveIncomingFilePath(rel,ctx,true,true),
      resolveAttachmentPath:a=>ctx.filesDir+'/'+a.relativePath,
      sha256File:(p,...args)=>p===path?S.sha256File(p,...args):sha(docs.get(p)),
      deleteAttachmentFiles:(a,c,d,held)=>S.deleteAttachmentFiles(a,ctx,d,held)
    })
    f.add({doi:'10.1000/foo'})
    b.store.query=p=>p.filters.id!==undefined?
      b.store.querySql('SELECT * FROM attachments WHERE id=?',[p.filters.id]):
      b.store.querySql('SELECT * FROM attachments WHERE itemId=?',[p.filters.itemId])
    Object.assign(f.db,{queryAttachmentById:b.queryAttachmentById,queryAttachmentsByItemId:b.queryAttachmentsByItemId,
      prepareImport:b.prepareImport,readCommittedImport:b.readCommittedImport,
      insertAttachment:async(...args)=>{
        registering=true
        try{return await b.insertAttachment(...args)}finally{registering=false}
      }})
    const incoming=item(f.make({doi:'10.1000/foo'}),{attachments:[{
      attachment:{id,isPrimary:false,fileName:'paper.pdf',fileSize:original.length},
      relativePath:'paper.pdf',sha256:sha(original)}]})
    const result=await f.restore([incoming],1)
    const valid=mode==='healthy'
    assert.equal(result.success,valid,mode+' '+result.message)
    assert.equal((await b.queryAttachmentsByItemId(1,true)).length,Number(valid),mode)
    assert.equal(opens,2,mode)
    assert.equal(editAt,0,mode)
    assert.equal(overlap,false,mode)
    assert.equal(active,null,mode)
    assert.equal(sha(docs.get(path)),sha(valid?original:edit),mode)
    if(!valid)assert.ok(await b.retainedMigrationPath(path))
  }
})

test('large import reopens an unidentifiable path after the last pre-read yield',async()=>{
  const {Worker}=require('node:worker_threads')
  const digest=stripTypeScriptTypes('const canIUse=()=>false;'+source('utils/Sha256Compat')+'\n'+
    source('utils/ImportDigest').replace('@Concurrent',''))
  const workerCode=`
    const {parentPort,workerData}=require('node:worker_threads')
    const data=Buffer.from(workerData.bytes)
    let pos=0
    const fs={readSync(fd,block){
      if(fd!==workerData.fd)throw Error('unexpected descriptor')
      const n=data.copy(Buffer.from(block),0,pos,pos+Math.min(8191,block.byteLength))
      pos+=n
      return n
    }}
    ${digest}
    parentPort.postMessage(verifyLockedImport(workerData.fd,workerData.size,workerData.expected))
  `
  const service=digest+'\n'+stripTypeScriptTypes(source('services/StorageService'))+';return StorageService'
  const original=Buffer.from(makePdf('A',2150000)),replacement=Buffer.from(makePdf('B',2150000))
  assert.equal(original.length,replacement.length)
  for(const mode of ['worker unchanged','worker replacement','unsupported replacement','unsupported unchanged']){
    const worker=mode.startsWith('worker'),replace=mode.endsWith('replacement')
    let current=original,active=null,opens=0,closes=0,workers=0
    let fallback=false,yielded=false,overlap=false
    const fs={
      OpenMode:{READ_ONLY:0},
      statSync:()=>({size:current.length,ino:worker?0n:undefined,mtime:5,ctime:5,mtimeNs:0n,ctimeNs:0n}),
      createWatcher:()=>({start(){throw Error('unsupported')},stop(){}}),
      openSync:()=>{
        if(active){overlap=true;throw Error('one reader per file')}
        // An open descriptor still refers to the old bytes after a rename.
        active={fd:++opens,bytes:current,pos:0,locked:false}
        return {fd:active.fd,tryLock(){
          if(!worker)throw Object.assign(Error('no lock support'),{code:13900031})
          active.locked=true
        }}
      },
      readSync:(fd,block)=>{
        assert.equal(fd,active.fd)
        const n=active.bytes.copy(Buffer.from(block),0,active.pos)
        active.pos+=n
        return n
      },
      closeSync:fd=>{assert.equal(active.fd,fd);active=null;closes++}
    }
    const fileHash={hash:async()=>{fallback=true;throw Error('no native hashing')}}
    const taskpool={execute:async(fn,fd,size,expected)=>{
      assert.equal(fn.name,'verifyLockedImport')
      assert.ok(active.locked&&active.fd===fd)
      workers++
      return await new Promise((resolve,reject)=>{
        const w=new Worker(workerCode,{eval:true,workerData:{fd,size,expected,bytes:active.bytes}})
        w.once('message',resolve)
        w.once('error',reject)
      })
    }}
    const S=Function('fs','fileHash','taskpool','ServiceMsg',service)(fs,fileHash,taskpool,{format:(_,args)=>args[0]})
    S.yieldToUi=async()=>{
      if(!fallback||yielded)return
      yielded=true
      if(replace)current=replacement
    }
    const result=S.sha256File('paper.pdf',true,'',false,true)
    if(replace)await assert.rejects(result,/Imported PDF changed during verification/,mode)
    else assert.equal(await result,sha(original),mode)
    assert.equal(yielded,true,mode)
    assert.equal(workers,Number(worker),mode)
    assert.equal(overlap,false,mode)
    assert.equal(opens,2,mode)
    assert.equal(closes,2,mode)
  }
})

test('attachment registration checks the current name after hashing a locked import without an inode',async t=>{
  const code=stripTypeScriptTypes('const canIUse=()=>false;'+source('utils/Sha256Compat')+'\n'+
    source('utils/ImportDigest').replace('@Concurrent','')+'\n'+source('services/StorageService'))+';return StorageService'
  for(const mode of ['worker replacement','worker unchanged','native replacement','changed root',
    'larger replacement','larger unchanged','reliable inode']){
    const id='cccc1234',name='paper.pdf',relativePath='Storage/'+id+'/'+name,path='/private/'+relativePath
    const original=Buffer.from(makePdf('A',mode.startsWith('larger')?9*1024*1024:2150000))
    const replaced=Buffer.from(original)
    replaced[replaced.indexOf('(A)')+1]=66
    assert.notEqual(sha(original),sha(replaced))
    const docs=new Map([[path,original]])
    const {f,b}=archiveCitationFixture(t,docs)
    f.add({doi:'10.1000/foo'})
    const row={id,itemId:1,fileName:name,fileSize:original.length,relativePath,createdTime:10,
      isPrimary:false,mimeType:'application/pdf'}
    let currentPath=path,active=null,opens=0,overlap=false,verified=false
    const fs={
      OpenMode:{READ_ONLY:0},statSync:()=>({size:original.length,ino:mode==='reliable inode'?12n:0n,
        ctime:1,mtime:1,ctimeNs:0n,mtimeNs:0n}),lstatSync:()=>({isFile:()=>true}),
      openSync:p=>{
        if(active){overlap=true;throw Error('single reader provider')}
        active={fd:++opens,data:docs.get(p),pos:0,tryLock(){this.locked=true}}
        return active
      },
      readSync:(fd,buffer)=>{
        assert.equal(active.fd,fd)
        const n=active.data.copy(Buffer.from(buffer),0,active.pos,active.pos+Math.min(32767,buffer.byteLength))
        active.pos+=n
        return n
      },
      closeSync:fd=>{assert.equal(active.fd,fd);active=null}
    }
    const finish=async result=>{
      await new Promise(resolve=>setImmediate(resolve))
      if(mode.endsWith('replacement'))docs.set(path,replaced)
      if(mode==='changed root')currentPath='/other/'+relativePath
      verified=true
      return result
    }
    const fileHash={hash:async p=>{
      if(mode!=='native replacement')throw Error('unsupported')
      return finish(sha(docs.get(p)))
    }}
    const taskpool={execute:async(fn,fd,size,digest)=>{
      assert.equal(active.fd,fd)
      assert.ok(active.locked)
      const ok=fn(fd,size,digest)
      assert.equal(ok,true)
      return finish(ok)
    }}
    const S=Function('fs','fileHash','taskpool','ServiceMsg',code)(fs,fileHash,taskpool,{format:(_,args)=>args[0]})
    S.yieldToUi=async()=>{}
    f.storage.resolveIncomingFilePath=()=>currentPath
    f.storage.sha256File=S.sha256File
    f.db.insertAttachment=b.insertAttachment
    f.db.readCommittedImport=b.readCommittedImport
    b.store.query=p=>b.store.querySql('SELECT * FROM attachments WHERE id=?',[p.filters.id])
    f.db.queryAttachmentById=b.queryAttachmentById
    const registration=f.transfer.registerImportFile(row,sha(original),{}, {incompleteFileCleanup:false})
    const success=mode.endsWith('unchanged')||mode==='reliable inode'
    if(success)await registration
    else await assert.rejects(registration,/Staged PDF changed before commit/,mode)
    assert.equal(!!await b.queryAttachmentById(id,true),success,mode)
    assert.ok(verified,mode)
    assert.equal(overlap,false,mode)
    assert.equal(active,null,mode)
    assert.equal(docs.get(path),mode.endsWith('replacement')?replaced:original)
    if(mode==='reliable inode')assert.equal(opens,2)
  }
})

for(const mode of ['small root switch','large root switch','native edit','native unchanged',
  'worker edit','worker unchanged','worker root switch']){
  test('registration rechecks a stable inode after '+mode,async t=>{
    const id='cccc1234',fileName='paper.pdf',relativePath='Storage/'+id+'/'+fileName
    const path='/private/'+relativePath,bytes=Buffer.from(makePdf('A',mode.startsWith('small')?20:2150000))
    const digest=sha(bytes),{f,b}=archiveCitationFixture(t,new Map([[path,bytes]]))
    f.add({doi:'10.1000/foo'})
    const row={id,itemId:1,fileName,fileSize:bytes.length,relativePath,createdTime:10,isPrimary:false,mimeType:'application/pdf'}
    let current=path,active=null,overlap=false,native=false,worker=false,opens=0
    const fs={
      OpenMode:{READ_ONLY:0},statSync:()=>({size:bytes.length,ino:12n,ctime:1,mtime:1,ctimeNs:0n,mtimeNs:0n}),
      lstatSync:()=>({isFile:()=>true}),
      openSync:()=>{
        if(active){overlap=true;throw Error('single reader')}
        opens++
        active={offset:0}
        if(mode.startsWith('worker'))return {fd:active,tryLock(){active.locked=true}}
        return {fd:active}
      },
      readSync:(fd,buffer)=>{
        const n=bytes.copy(Buffer.from(buffer),0,fd.offset)
        fd.offset+=n
        return n
      },
      closeSync:fd=>{assert.equal(fd,active);active=null}
    }
    const fileHash={hash:async()=>{
      if(mode.startsWith('worker'))throw Error('no native hash')
      if(active)overlap=true
      const result=sha(bytes)
      native=true
      if(mode==='native edit')bytes[bytes.indexOf('(A)')+1]=66
      return result
    }}
    const taskpool={execute:async(fn,...args)=>{
      assert.ok(active.locked)
      const valid=fn(...args)
      await new Promise(resolve=>setImmediate(resolve))
      worker=true
      if(mode==='worker edit')bytes[bytes.indexOf('(A)')+1]=66
      if(mode==='worker root switch')current='/other/'+relativePath
      return valid
    }}
    const code=stripTypeScriptTypes('const canIUse=()=>false;'+source('utils/Sha256Compat')+'\n'+
      source('utils/ImportDigest').replace('@Concurrent','')+'\n'+source('services/StorageService'))+';return StorageService'
    const S=Function('fs','fileHash','taskpool','ServiceMsg',code)(fs,fileHash,taskpool,{format:(_,args)=>args[0]})
    S.yieldToUi=async()=>{if(mode.endsWith('root switch'))current='/other/'+relativePath}
    Object.assign(f.storage,{resolveIncomingFilePath:()=>current,sha256File:S.sha256File})
    Object.assign(f.db,{insertAttachment:b.insertAttachment,readCommittedImport:b.readCommittedImport,
      queryAttachmentById:b.queryAttachmentById})
    b.store.query=p=>b.store.querySql('SELECT * FROM attachments WHERE id=?',[p.filters.id])
    const result=f.transfer.registerImportFile(row,digest,{},{incompleteFileCleanup:false})
    const ok=mode.endsWith('unchanged')
    if(ok)await result
    else await assert.rejects(result,/Staged PDF changed before commit|Imported PDF changed during verification/)
    assert.equal(!!await b.queryAttachmentById(id,true),ok)
    if(mode.startsWith('native'))assert.ok(native)
    else if(mode.startsWith('worker')){
      assert.ok(worker)
      assert.ok(opens<=2)
      if(mode==='worker root switch')assert.notEqual(current,path)
    }
    else assert.notEqual(current,path)
    assert.equal(sha(bytes)===digest,!mode.endsWith(' edit'))
    assert.equal(overlap,false)
    assert.equal(active,null)
  })
}

for(const fault of ['empty first','empty second','empty twice','throw first','throw second','throw twice',
  'empty three times','throw three times']){
  test('rollback measures a short copy with both metadata calls blocked and '+fault,async t=>{
    const {st,restart,b,ctx,row,index,dir,marker,dest,fs,docs}=libraryFixture('storageMigration',t)
    const original=makePdf('A',20),held=new Map()
    await index()
    row.fileSize=original.length
    docs.set(dir+'/metadata.json',marker)
    docs.set(dest,original)
    b.queryAttachmentsByItemId=()=>[row]
    const {moveFileSync:move,openSync:open,readSync:read}=fs
    let temporary='',busy=false,reads=0,errors=0
    fs.moveFileSync=(p,q,flag)=>{
      if(p===dest)temporary=q
      if(p===temporary&&q===dest&&!errors){
        busy=true
        docs.set(dest,original.slice(0,180))
        throw Error('interrupted copy')
      }
      return move(p,q,flag)
    }
    for(const op of ['statSync','lstatSync']){
      const stat=fs[op]
      fs[op]=p=>{if(busy&&p===dest)throw Error('metadata locked');return stat(p)}
    }
    fs.openSync=(p,flags)=>busy&&p===dest?{fd:{path:p,offset:0}}:open(p,flags)
    fs.readSync=(fd,buffer)=>{
      if(!busy||fd.path!==dest)return read(fd,buffer)
      reads++
      if(fault.endsWith('three times')?reads<=3:fault.endsWith('twice')?reads<=2:reads===(fault.endsWith('first')?1:2)){
        errors++
        if(fault.startsWith('throw'))throw Error('interrupted read')
        return 0
      }
      const n=Buffer.from(docs.get(dest)).copy(Buffer.from(buffer),0,fd.offset,fd.offset+47)
      fd.offset+=n
      return n
    }
    assert.ok(await st.deleteAttachmentFiles(row,ctx,st.sha256File(dest),held))
    assert.equal(await st.finishHeldFiles(held,false,ctx),false)
    assert.equal(errors,fault.endsWith('three times')?3:fault.endsWith('twice')?2:1)
    busy=false
    for(let pass=0;pass<2;pass++){
      const next=restart()
      assert.ok(await next.syncLibraryStructure(ctx))
      assert.equal(docs.get(next.resolveAttachmentPath(row,ctx)),original)
      assert.ok(!docs.has(temporary)&&![...docs.keys()].some(p=>p.includes('.citeora-recovery/')))
    }
  })
}
