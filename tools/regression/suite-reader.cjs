const test = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes: strip } = require('node:module')
const load = name=>readFileSync(join(__dirname,'../../entry/src/main/ets/components',name+'.ets'),'utf8').replaceAll('\r\n','\n')
function part(src,a,b){
  const i=src.indexOf(a),j=src.indexOf(b,i+a.length)
  assert.ok(i>=0&&j>i,a)
  return src.slice(i,j)
}
const source=load('AiSourcePages').replaceAll('export ','')
const reader=load('PdfReaderView')
const policy=load('PdfTranslationPolicy').replaceAll('export ','')
const ai=load('AiStreamDialog')
const code=strip(source+'\n'+policy+'\nclass Panel{\n'+
  part(ai,'  aboutToAppear()', '  @Builder')+part(ai,'  private async appendToNote(', '  build()')+
  '\n}\nclass Reader {\n'+part(reader,'  private onPageRequest()', '  private goToPage(')+'\n}')
const factory=Function('DBHelper','LlmService','PreferencesUtil','AppStorage','Edge','hilog','TAG','DOMAIN',
  code+';return {Panel,Reader,AiSourcePages,PdfTranslationPolicy}')
const raw='\fFirst paragraph\f\fThe context helps translation.\fRepeated phrase here.\fRepeated phrase here.'
function setup(){
  const calls=[],writes=[],records=[],activity=[],finishes=[]
  const db={
    queryLatestAiChatByArticle:async()=>null, insertAiChat:async()=>1,
    appendAiMessage:async(...args)=>records.push(args),
    insertNote:async(...args)=>writes.push(['new',...args]),
    appendToItemNote:async(...args)=>writes.push(['append',...args])
  }
  const llm={
    buildSummaryMessages:()=>[{role:'system',content:''}],
    chatStream:(messages,tokens,delta,settings)=>new Promise(resolve=>calls.push({messages,settings,delta,resolve})),
    noteBlock:(heading,answer)=>heading+'\n'+answer
  }
  const prefs={getAiModel:()=>'',getPdfTextCache:()=>raw,getAiSummaryMode:()=>'single',addAiActivity:(...args)=>activity.push(args)}
  const types=factory(db,llm,prefs,{get:()=>undefined},{Bottom:0},{warn(){},error(){}},'',0)
  const p=Object.assign(new types.Panel(),{
    articleId:1,articleTitle:'book',articleAbstract:'',owner:1,chatId:1,followUps:[],followUpCount:0,input:'Explain',
    cancelRef:{cancelled:false},pages:new types.AiSourcePages(raw),closed:false,streaming:false,saving:false,stopped:false,
    automatic:false,renderFinal:true,streamText:'abc',streamBuffer:'',saved:[],flushTimer:-1,onFinished:()=>finishes.push(1),
    getUIContext:()=>({animateTo:(_,f)=>f()}),output:{scrollEdge(){}}
  })
  return {...types,p,db,llm,calls,writes,records,activity,finishes}
}
const tick=()=>new Promise(resolve=>setImmediate(resolve))

test('page actions require an unambiguous verbatim quote, including blank PDF pages',()=>{
  const {AiSourcePages,p}=setup()
  assert.equal(p.pages.locate('“The context helps translation.”'),3)
  assert.equal(p.pages.locate('“Repeated phrase here.”'),0)
  assert.equal(p.pages.locate('第 99 页'),0)
  assert.equal(new AiSourcePages('Legacy unpaged text').locate('“Legacy unpaged text”'),0)
  assert.match(p.summaryMeta(),/\[PDF 3\]/)
})

for(const point of ['query','insert','content'])test('close during '+point+' cancels summary and note creation',async()=>{
  const {p,db,calls,writes,records}=setup()
  p.automatic=true
  let resume
  if(point!=='content')db[point==='query'?'queryLatestAiChatByArticle':'insertAiChat']=()=>new Promise(resolve=>resume=resolve)
  const done=p.loadOrStart()
  await tick()
  p.aboutToDisappear()
  if(point==='content')calls[0].resolve('partial')
  else resume(point==='query'?null:2)
  await done
  assert.equal(calls.length,point==='content'?1:0)
  assert.equal(records.length+writes.length,0)
})
test('regeneration locks before creating a chat; a second click cannot replace the session',async()=>{
  const {p,calls,records,writes}=setup()
  const done=Promise.all([p.startNewSession(),p.startNewSession()])
  await tick()
  assert.equal(calls.length,1)
  calls[0].resolve('“The context helps translation.”')
  await done
  assert.equal(p.summaryPage,3)
  assert.equal(records.length,1)
  assert.equal(writes.length,0)
})
test('interrupted follow-up does not persist partial output or record success',async()=>{
  const {p,calls,writes,records,activity}=setup()
  p.automatic=true
  const done=p.sendFollowUp()
  calls[0].delta('partial')
  p.stopStreaming()
  calls[0].delta('late')
  calls[0].resolve('partial')
  await done
  assert.equal(writes.length+records.length+activity.length,0)
  assert.equal(p.followUps[1].interrupted,true)
  assert.doesNotMatch(p.followUps[1].content,/late/)
  p.input='another question'
  const next=p.sendFollowUp()
  assert.ok(calls[1].messages.every(m=>!m.content.includes('partial')&&m.content!=='Explain'))
  calls[1].resolve('new answer')
  await next
  assert.equal(writes.length,1)
})
test('an explicit AI append selects only generated item notes for this document',async t=>{
  const db=new (require('node:sqlite').DatabaseSync)(':memory:')
  t.after(()=>db.close())
  db.exec('CREATE TABLE notes(id INTEGER PRIMARY KEY,articleId INTEGER,type TEXT,content TEXT,dateModified INTEGER)')
  let selected
  const mock={
    store:{},runTransaction:f=>f(),safeQuerySql:async (sql,args)=>{selected=db.prepare(sql).get(...args)}
  }
  const helper=load('../model/DBHelper')
  const fragment=part(helper,'  static async appendToItemNote(', '      let id: number = 0')
  const target=Function('DBHelper',strip('class Query { '+fragment+' }) } }')+';return Query')(mock)
  const generated='<!--AI-META:{"time":1}-->\n## AI 总结'
  const add=db.prepare('INSERT INTO notes VALUES (?,?,?,?,?)')
  add.run(1,2,'item',generated,1)
  add.run(2,1,'item','manual',2)
  await target.appendToItemNote(1,generated)
  assert.equal(selected,undefined)
  add.run(3,1,'item',generated,3)
  add.run(4,1,'item','edited by user',4)
  add.run(5,1,'standalone',generated,5)
  await target.appendToItemNote(1,generated)
  assert.equal(selected.id,3)
})
test('follow-up note writes a separate item, refreshes once and guards against double saves', async()=>{
  const {p,calls,writes,finishes}=setup()
  p.automatic=true
  const done=p.sendFollowUp()
  calls[0].resolve('answer')
  await done
  assert.deepEqual(writes,[['new',1,'## 追问 · Explain\nanswer',0,0,'item']])
  await p.saveAnswer(1,'foo','bar')
  assert.equal(finishes.length,1)
  assert.equal(writes.length,1)
  await p.saveAnswer(-1,'## AI 总结','another',false)
  assert.equal(writes[1][0],'append')
})
test('manual saves preserve the answer after failure and notify only on success',async()=>{
  const {p,db,finishes}=setup()
  db.insertNote=async()=>{throw new Error('busy')}
  await p.saveAnswer(-1,'title','answer')
  assert.match(p.errorMsg,/busy/)
  assert.equal(finishes.length,0)
  assert.equal(p.saved.length,0)
  db.insertNote=async()=>123
  await p.saveAnswer(-1,'title','answer')
  assert.deepEqual(p.saved,[-1])
  assert.equal(finishes.length,1)
})

test('short outer displays and landscape reserve room for selected paper text',()=>{
  const {PdfTranslationPolicy:P}=setup()
  for(const h of [225,250,290,300,340,400,550,760]){
    for(const large of [true,false]){
      assert.ok(P.sheetHeight(h,44,large,false)<h)
      assert.equal(P.sheetHeight(h,44,large,true),52)
    }
  }
})
test('an unfolded reader splits at the crease without overriding an explicit sheet or covering the marks sidebar',()=>{
  const {PdfTranslationPolicy:P}=setup()
  for(const w of [700,720,820,1040])assert.equal(P.splitAtFold(w,true,false,'auto',false),true)
  assert.equal(P.splitAtFold(699,true,false,'auto',false),false)
  assert.equal(P.splitAtFold(900,false,false,'auto',false),false)
  assert.equal(P.splitAtFold(900,true,true,'auto',false),false)
  assert.equal(P.splitAtFold(900,true,false,'bottom',true),false)
  assert.equal(P.splitAtFold(900,true,false,'float',false),false)
  assert.equal(P.splitAtFold(900,true,false,'float',true),true)
})
test('a translation draft follows its document and selection across reflow, without crossing ranges',()=>{
  const {PdfTranslationPolicy:P}=setup()
  const info={text:'same text',anchorKey:'0:2-0:7',selectionPage:1}
  const k=P.draftKey(1,'a.pdf',info)
  P.retain(k,'original','#ffeeee',true)
  assert.equal(P.draft(P.draftKey(1,'a.pdf',{...info,selectionId:5})).text,'original')
  assert.equal(P.draft(P.draftKey(2,'a.pdf',info)),undefined)
  assert.equal(P.draft(P.draftKey(1,'b.pdf',info)),undefined)
  assert.equal(P.draft(P.draftKey(1,'a.pdf',{...info,anchorKey:'0:3-0:8'})),undefined)
  P.retain(k,'new','#ffeeee',false);P.accepted(k,'original')
  assert.equal(P.draft(k).text,'new')
  P.accepted(k,'new')
  assert.equal(P.draft(k),undefined)
})
test('page requests wait for document readiness, deduplicate and never clamp bogus page numbers',()=>{
  const {Reader}=setup()
  const pages=[],messages=[]
  const r=Object.assign(new Reader(),{viewerReady:false,isActive:true,pageRequest:3,totalPages:0,
    goToPage:x=>pages.push(x),trLabel:t=>t,showToastMessage:t=>messages.push(t)})
  r.onPageRequest()
  assert.equal(pages.length,0)
  r.viewerReady=true;r.totalPages=4;r.onPageRequest();r.onPageRequest()
  r.pageRequest=-3;r.onPageRequest()
  r.pageRequest=222;r.onPageRequest()
  assert.deepEqual(pages,[3,3]);assert.equal(messages.length,1)
})

