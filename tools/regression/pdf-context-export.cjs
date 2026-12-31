'use strict'
// Exercise the actual export action, name builder, PDF envelope check, picker
// options and streaming copy. Keep all of the test documents in memory.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { stripTypeScriptTypes } = require('node:module')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const read = file => readFileSync(join(__dirname, '../../entry/src/main/ets', file + '.ets'), 'utf8')
const compile = (file, args, type) => Function(...args, stripTypeScriptTypes(read(file)
  .replace(/^import \{[^}]*\} from [^\n]+/gm, '').replace(/^export /gm, '')) + '\nreturn ' + type)
const storage = compile('services/StorageService', ['fs', 'fileUri', 'PreferencesUtil'], 'StorageService')
const manual = compile('services/ManualPdfImportService', ['fs','StorageService'], 'ManualPdfImportService')
const service = compile('services/PdfExportService', ['fs','picker','DBHelper','StorageService','ManualPdfImportService'], 'PdfExportService')
const table = read('components/LocalArticleTable')
const part = (start,end) => table.slice(table.indexOf(start),table.indexOf(end, table.indexOf(start)+1))
const view = Function('PdfExportService','$r', stripTypeScriptTypes('class View {' +
  part('  private pdfExportMessage(', '  private openCollectionDialog(') +
  part('  private findArticle(', '  private setSortField(') + '}') + '\nreturn new View()')
const source = '/sandbox/Storage/abc123ef/paper.pdf'
const uri = 'file://docs/download/paper.pdf'
const doc = (size=800) => Buffer.from('%PDF-1.7\n%'+'x'.repeat(size)+'\nstartxref\n20\n%%EOF\n')

function setup(bytes=doc()) {
  const item = {id:23, dateAdded:10, filePath:'', title:'  A:研究 / One?.PDF ', fileType:'pdf'}
  const primary = {id:'abc123ef',fileName:'paper.pdf',itemId:23,isPrimary:true,fileSize:bytes.length}
  const input = {bytes, ino:42, stamp:1}, output = {bytes:Buffer.alloc(0),ino:45,stamp:1}
  const files = new Map([[source,input],[uri,output]])
  const calls = [], messages = [], pending = new Set()
  const state = {item,primary,input,output,files,calls,messages,pending,save:()=>[uri]}
  const stat = f => ({isFile:()=>true,ino:f.ino,size:f.bytes.length,ctime:f.stamp,mtime:f.stamp,
    ctimeNs:f.subsecond,mtimeNs:f.subsecond})
  const provider = {
    OpenMode:{READ_ONLY:1,READ_WRITE:2}, WhenceType:{SEEK_SET:0},
    accessSync: path=>files.has(path),statSync:path=>stat(files.get(path)),
    openSync: path=>({fd:{pos:0,file:files.get(path)}}),closeSync(){},
    lseek(fd,n){fd.pos=n},
    readSync(fd,buffer){const n=fd.file.bytes.copy(Buffer.from(buffer),0,fd.pos);fd.pos+=n;return n},
    async open(path,mode){
      calls.push([path,mode])
      assert.ok(files.has(path))
      const fd={pos:0,file:files.get(path)}
      pending.add(fd)
      return {fd}
    },
    async stat(path){return stat(typeof path==='string'?files.get(path):path.file)},
    async read(fd,buffer){
      const n=fd.file.bytes.copy(Buffer.from(buffer),0,fd.pos,fd.pos+Math.min(buffer.byteLength,state.readLimit||Infinity))
      fd.pos+=n
      return n
    },
    async write(fd,buffer){
      const chunk=Buffer.from(buffer).subarray(0,state.writeLimit||buffer.byteLength)
      fd.file.bytes=Buffer.concat([fd.file.bytes,chunk])
      return chunk.length
    },
    async fsync(){}, async close(fd){assert.ok(pending.delete(fd))},
    async truncate(fd,n){fd.file.bytes=fd.file.bytes.subarray(0,n)}
  }
  const picker = {DocumentSaveOptions:class{},DocumentViewPicker:class{
    async save(options){state.options=options;return state.save()}
  }}
  const db = {queryActiveLiteratureItemById:async id=>state.item?.id===id?{...state.item}:null,
    queryPrimaryAttachment:async id=>state.primary&&id===23?{...state.primary}:null}
  const st = storage(provider,{FileUri:class{constructor(uri){this.path=decodeURIComponent(new URL(uri).pathname)}}},
    {getStorageMode:()=> 'internal'})
  const exporter = service(provider,picker,db,st,manual(provider,st))
  const panel = Object.assign(view(exporter,k=>k),{selectedArticleId:999,contextMenuArticleId:item.id,displayedArticles:[item],
    getUIContext:()=>({getHostContext:()=>({filesDir:'/sandbox'}),getPromptAction:()=>({showToast:x=>messages.push(x.message)})})})
  return Object.assign(state,{panel,provider,exporter,run:()=>panel.exportPdf(23)})
}

test('the same library PDF export action is available by right click, long press and More, outside Trash',()=>{
  assert.match(table,/\.bindContextMenu\(\s*this\.articleContextMenuBuilder,\s*ResponseType.RightClick/)
  assert.match(table,/\.bindContextMenu\(\s*this\.articleContextMenuBuilder,\s*ResponseType.LongPress/)
  assert.match(table,/moreMenu\(\) \{\s*this\.articleContextMenuBuilder\(\)/)
  const menu=part('  articleContextMenuBuilder() {','  listContextMenuBuilder() {')
  assert.match(menu,/if \(this\.isTrashView\)[\s\S]*?\} else \{[\s\S]*ctx_open_pdf[\s\S]*ctx_export_pdf[\s\S]*this\.exportPdf\(this\.contextMenuArticleId\)[\s\S]*ctx_attach_pdf_to_article[\s\S]*ctx_export_citation/)
  const keys=[...table.matchAll(/app\.string\.((?:ctx|msg)_pdf_export\w*|ctx_export_pdf)/g)].map(m=>m[1])
  for(const locale of ['base','zh_CN','en_US']){
    const file=join(__dirname,'../../entry/src/main/resources',locale,'element/string.json')
    const strings=JSON.parse(readFileSync(file,'utf8')).string
    for(const key of keys) assert.equal(strings.filter(s=>s.name===key&&s.value.trim()).length,1,key)
  }
})

test('the clicked paper exports to the picker URI in chunks, tolerating short reads and short writes',async()=>{
  const f=setup(doc(1300000)), original=Buffer.from(f.input.bytes)
  f.readLimit=320000;f.writeLimit=75001
  await f.run()
  assert.deepEqual(f.options.newFileNames,['A_研究 _ One_.pdf'])
  assert.deepEqual(f.options.fileSuffixChoices,['PDF (*.pdf)|.pdf'])
  assert.deepEqual(f.calls,[[source,1],[uri,2]])
  assert.deepEqual(f.output.bytes,original)
  assert.deepEqual(f.input.bytes,original)
  assert.deepEqual(f.messages,['app.string.msg_pdf_exported'])
  assert.equal(f.pending.size,0)
  assert.equal(f.panel.selectedArticleId,999)
})

test('suggestions keep a PDF extension, exclude path controls and stay within a portable byte length',()=>{
  const {exporter}=setup()
  for(const title of ['..','CON.pdf','a.pdf.pdf','////','\n<>:"\u0000?\\*|','.pdf','测'.repeat(77)+'🎉'.repeat(50)]){
    const name=exporter.suggestedName(title,23)
    assert.ok(Buffer.byteLength(name)<255)
    assert.match(name,/^.+\.pdf$/)
    assert.doesNotMatch(name,/^[^\p{L}\p{N}_]*\.pdf$|^CON\.|[\/\x00-\x1f\\<>:"?*|]|\.pdf\.pdf$/iu)
    assert.ok(name.isWellFormed())
    if(title.startsWith('测')) assert.equal(name,'测'.repeat(77)+'.pdf')
  }
})

test('old paths remain exportable and an unrelated supplement cannot replace a missing primary',async()=>{
  const f=setup();f.primary=null;f.item.filePath='Storage/abc123ef/paper.pdf'
  await f.run()
  assert.deepEqual(f.output.bytes,f.input.bytes)
  const g=setup();g.item.filePath='Storage/deadbeef/supplement.pdf'
  g.files.delete(source);g.files.set('/sandbox/'+g.item.filePath,g.input)
  await g.run()
  assert.deepEqual(g.messages,['app.string.msg_pdf_export_missing'])
  assert.equal(g.options,undefined)
})

test('a missing attachment, incomplete PDF or unrecovered fragment never opens the picker',async()=>{
  for(const which of ['missing','empty','partial','fragment']){
    const f=setup()
    if(which==='missing')f.files.delete(source)
    if(which==='empty')f.input.bytes=Buffer.alloc(0)
    if(which==='partial')f.input.bytes=f.input.bytes.subarray(0,-6)
    if(which==='fragment'){f.primary=null;f.item.filePath=source;f.item.fileType='pdf-fragment-known'}
    await f.run()
    assert.equal(f.options,undefined)
    assert.equal(f.output.bytes.length,0)
    assert.equal(f.messages[0],which==='missing'?'app.string.msg_pdf_export_missing':'app.string.msg_pdf_export_invalid')
  }
})

test('cancellation and disposal are quiet, and the action locks against duplicate pickers',async()=>{
  const f=setup(),gate=Promise.withResolvers(),ready=Promise.withResolvers()
  let count=0
  f.save=()=>{count++;ready.resolve();return gate.promise}
  const first=f.run()
  await ready.promise
  await f.run()
  assert.equal(count,1)
  gate.resolve([]);await first
  assert.equal(f.panel.exportingPdf,false)
  const leaving=f.run();f.panel.disposed=true;await leaving
  assert.equal(count,1)
  assert.deepEqual(f.calls,[])
  assert.deepEqual(f.messages,[])
})

test('cloud replacement or trash while the picker is open never writes a stale file',async()=>{
  for(const change of ['trash','reuse','replace','modify']){
    const f=setup()
    f.save=()=>{
      if(change==='trash') f.item=null
      if(change==='reuse') f.item.dateAdded++
      if(change==='replace') f.primary.id='2121aaaa'
      if(change==='modify') f.input.stamp++
      return [uri]
    }
    await f.run()
    assert.deepEqual(f.messages,['app.string.msg_pdf_export_changed'])
    assert.equal(f.output.bytes.length,0)
    assert.equal(f.pending.size,0)
  }
})

test('same path, a second URI for the same descriptor and pre-existing files are never truncated',async()=>{
  for(const dest of ['same','alias','existing']){
    const f=setup(),original=Buffer.from(f.input.bytes)
    if(dest==='same')f.save=()=>['file://'+source]
    if(dest==='alias')f.files.set(uri,f.input)
    if(dest==='existing')f.output.bytes=Buffer.from('existing')
    await f.run()
    assert.deepEqual(f.messages,['app.string.msg_pdf_export_exists'])
    assert.deepEqual(f.input.bytes,original)
    if(dest==='existing')assert.equal(f.output.bytes.toString(),'existing')
    assert.equal(f.pending.size,0)
  }
})

test('an in-place sync edit of equal size in the same second cannot mix PDF revisions',async()=>{
  for(const stage of ['picker','copy']){
    const f=setup(doc(1300000))
    f.input.subsecond=1000200000n
    const change=()=>{f.input.bytes[80]++;f.input.subsecond=1000800000n}
    if(stage==='picker')f.save=()=>{change();return [uri]}
    else{
      const write=f.provider.write
      f.provider.write=async (fd,bytes)=>{if(!fd.pos&&!fd.file.bytes.length)change();return write(fd,bytes)}
    }
    await f.run()
    assert.deepEqual(f.messages,['app.string.msg_pdf_export_changed'])
    assert.equal(f.output.bytes.length,0)
    assert.equal(f.pending.size,0)
  }
})

test('copy failures never report success or leave a partial PDF in a new empty target',async()=>{
  for(const failure of ['no-space','zero-write','short-source','flush','edited']){
    const f=setup(),write=f.provider.write
    f.writeLimit=300
    f.provider.write=async(fd,chunk)=>{
      if(fd.file.bytes.length>0){
        if(failure==='no-space') throw Error('full')
        if(failure==='zero-write') return 0
      }
      return write(fd,chunk)
    }
    if(failure==='short-source'){const read=f.provider.read;f.readLimit=400;f.provider.read=async(fd,b)=>fd.pos?0:read(fd,b)}
    if(failure==='flush')f.provider.fsync=async()=>{throw Error('flush')}
    if(failure==='edited')f.provider.fsync=async()=>{f.input.stamp++}
    await f.run()
    const changed=failure==='edited'||failure==='short-source'
    assert.deepEqual(f.messages,[changed?'app.string.msg_pdf_export_changed':'app.string.msg_pdf_export_failed'])
    assert.equal(f.output.bytes.length,0)
    assert.equal(f.pending.size,0)
    assert.equal(f.panel.exportingPdf,false)
  }
})
