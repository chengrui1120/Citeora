'use strict'
const {test} = require('node:test')
const assert = require('node:assert/strict')
const {DatabaseSync} = require('node:sqlite')
const {stripTypeScriptTypes} = require('node:module')
const src=require('node:fs').readFileSync(require('node:path').join(__dirname,
  '../../entry/src/main/ets/model/DBHelper.ets'),'utf8')

function fixture(t){
  const db=new DatabaseSync(':memory:')
  t.after(()=>db.close())
  db.exec('CREATE TABLE local_articles(id INTEGER PRIMARY KEY,title TEXT,summary TEXT,author TEXT,publication TEXT,'+
    'keywords TEXT,doi TEXT,year INTEGER,dateModified INTEGER,deletedAt INTEGER);'+
    'CREATE TABLE collection_articles(collectionId INTEGER,articleId INTEGER)')
  for(const key of ['SQL_CREATE_FTS_TABLE','SQL_FTS_INSERT_TRIGGER']){
    db.exec(src.split('const '+key+': string = '+String.fromCharCode(96))[1].split(String.fromCharCode(96))[0])
  }
  const method=src.slice(src.indexOf('  static async searchWorkspace('),src.indexOf('  static async searchLiteratureItems('))
  const DB=Function(stripTypeScriptTypes('class DBHelper {'+method+'}')+'\nreturn DBHelper')()
  Object.assign(DB,{store:db,ftsAvailable:true,ITEM_COLUMNS:['id','title','summary'],
    safeQuerySql:(sql,args)=>db.prepare(sql).get(...args),safeGoToNextRow:r=>!!r,safeClose:()=>{},safeGetLong:(r,k)=>r[k],
    queryLiteratureItemsFromSql:(sql,args)=>db.prepare(sql).all(...args)})
  const add=db.prepare('INSERT INTO local_articles(id,title,summary,year,dateModified,deletedAt) VALUES(?,?,?,?,?,?)')
  add.run(1,'翻译模型','Optics',2023,1,0)
  add.run(2,'机器翻译模型','Optical instruments',2024,2,0)
  add.run(3,'翻译器','adopted',2024,3,0)
  add.run(4,'其他','新型翻译模型',2018,4,0)
  add.run(5,'机器翻译','Optics',2024,5,1)
  db.exec('INSERT INTO collection_articles VALUES(7,2),(7,4)')
  return {DB,add}
}
test('Han substring hits coexist with FTS prefixes, facets, field restrictions and mixed terms',async t=>{
  const {DB}=fixture(t)
  const ids=async(q,f=0,p=0,c=0)=>(await DB.searchWorkspace(q,f,p,c,0,0)).rows.map(r=>r.id).sort()
  assert.deepEqual(await ids('翻译'),[1,2,3,4])
  assert.deepEqual(await ids('翻译',1),[1,2,3])
  assert.deepEqual(await ids('翻译',2),[4])
  assert.deepEqual(await ids('翻译',0,1,7),[2])
  assert.deepEqual(await ids('翻译 opt'),[1,2])
  assert.deepEqual(await ids('模型 翻译'),[1,2,4])
  DB.ftsAvailable=false
  assert.deepEqual(await ids('翻译 instr'),[2])
})
test('Han substring filtering happens before count and page boundaries',async t=>{
  const {DB,add}=fixture(t)
  for(let i=6;i<=182;i++)add.run(i,'文本翻译','',2024,i,0)
  const ids=[]
  for(const offset of [0,80,160]){
    const page=await DB.searchWorkspace('翻译',1,0,0,1,offset)
    assert.equal(page.total,180)
    ids.push(...page.rows.map(r=>r.id))
  }
  assert.equal(ids.length,180)
  assert.equal(new Set(ids).size,180)
  assert.equal(ids.at(-1),1)
})
