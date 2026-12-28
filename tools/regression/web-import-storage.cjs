'use strict'
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const page=readFileSync(join(__dirname,'web-import-page.cjs'),'utf8')
const fallback=Function('require','__dirname',
  page.slice(0,page.indexOf('for(const signal of'))+
  page.slice(page.indexOf('const ieeeRoot='),page.indexOf('const ieeeSource='))+
  page.slice(page.indexOf('function fallback('),page.indexOf("test('an unrelated delegate"))+
  '\nreturn fallback')(require,__dirname)

for (const fault of ['directory','access','collision','start']) {
  test('a failed PDF '+fault+' releases its owner even when the native item cannot cancel', async t=>{
    const {web,env,path,files,callbacks,item,saved}=fallback(t)
    const transfer=item(), errors=[], removed=[]
    web.onPdfFetchError=error=>errors.push(error)
    transfer.cancel=()=>{throw Error('native delegate already released')}
    files.set(path,9876)
    env.StorageService.discardIncomingFile=p=>removed.push(p)
    if(fault==='directory') env.StorageService.ensureHexDirForImport=()=>''
    if(fault==='access') env.fs.accessSync=()=>{throw Error('unavailable')}
    if(fault==='start'){
      files.delete(path)
      transfer.start=()=>{throw Error('cannot start')}
    }
    callbacks.begin(transfer)
    await Promise.resolve()
    await Promise.resolve()
    assert.equal(web.activeDownloadItem,null)
    assert.equal(web.downloadArticleId,0)
    assert.equal(web.isFetchingPdf,false)
    assert.equal(web.pdfNavigationTimer,-1)
    assert.equal(errors.length,1)
    if (fault!=='start'){
      assert.equal(files.get(path),9876)
      assert.deepEqual(removed,[])
    }
    assert.deepEqual(saved,[])
    callbacks.fail(transfer)
    t.mock.timers.tick(100000)
    assert.equal(errors.length,1)
  })
}
