'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')

const source = file => readFileSync(join(__dirname, '../../entry/src/main/ets', file + '.ets'), 'utf8')
const index = source('model/ImportCollectionIndex').replace(/^import .*$/gm, '').replace(/^export /gm, '')
const text = source('components/MoveCollectionDialog')
const start = text.indexOf('  aboutToAppear()')
const end = text.indexOf('  private positionHint()')
assert.ok(start > 0 && end > start)
const Move = Function('$r', stripTypeScriptTypes(index + '\nclass Move {' + text.slice(start, end) +
  '}') + '\nreturn Move')(id => id)

// Entries are already in the DB query's sibling order. A child can precede its parent.
const items = [[3,'Paper',2],[6,'A',5],[1,'Home',0],[7,'B',5],[2,'Source',1],
  [4,'A',1],[5,'Outside',0],[8,'Notes',3],[9,'C',1]]
  .map(([id,name,parentId])=>Object.freeze({id,name,parentId}))
function fixture(movingId=2, byPosition=false, rows=items) {
  const calls=[]
  const dialog=Object.assign(new Move(),{
    movingId,byPosition,items:rows,currentPosition:0,currentParent:-1,positionText:'',destination:-1,
    repeated:new Set(),query:'',submitted:false,scroller:{scrollTo(){}},
    onMove:(id,pos)=>calls.push([id,pos]),controller:{close:()=>calls.push('closed')}
  })
  dialog.aboutToAppear()
  return {dialog,calls}
}

test('single category position is 1-based among siblings and cannot submit twice',()=>{
  const {dialog:d,calls}=fixture(4,true)
  assert.equal(d.currentPosition,2)
  assert.equal(d.count,3)
  for (const invalid of ['', '0', '1.5', '2', ' 3', '1e0', '-1', '4', '0x1', '9007199254740993']) {
    d.positionText=invalid
    d.submit()
  }
  assert.deepEqual(calls,[])
  d.positionText='3'
  d.submit()
  d.submit()
  assert.deepEqual(calls,[[1,2],'closed'])
  const first=fixture(5,true)
  first.dialog.positionText='1'
  first.dialog.submit()
  assert.deepEqual(first.calls,[[0,0],'closed'])
})

test('reparenting excludes the source subtree, supports root and rejects the current parent',()=>{
  const {dialog:d,calls}=fixture()
  assert.equal(d.currentPath,'Home / Source')
  for(const id of [-1,1,2,3,8,999]){
    d.destination=id
    d.submit()
  }
  assert.deepEqual(calls,[])
  d.search('Paper')
  assert.deepEqual(d.rows,[])
  d.search('')
  d.toggle(1)
  assert.deepEqual(d.rows.map(r=>r.id),[1,4,9,5])
  d.destination=0
  assert.equal(d.proposedPath(),'Source')
  d.submit()
  assert.deepEqual(calls,[[0,-1],'closed'])
})

test('matching paths distinguish repeated names, reveal a selected branch and preserve its children',()=>{
  const {dialog:d,calls}=fixture()
  d.search('A')
  assert.deepEqual(d.rows.map(r=>r.path),['Home / A','Outside / A'])
  assert.notEqual(d.parentLabel(d.rows[0],false),d.parentLabel(d.rows[1],false))
  d.search('OUTSide a')
  assert.deepEqual(d.rows.map(r=>r.id),[6])
  d.destination=6
  d.search('')
  assert.ok(d.rows.some(r=>r.id===6))
  assert.equal(d.proposedPath(),'Outside / A (#6) / Source')
  d.submit()
  assert.deepEqual(calls,[[6,-1],'closed'])
  assert.equal(items.find(c=>c.id===3).parentId,2)
})

test('no target is offered for a lone root or a malformed parent chain',()=>{
  const rows=[{id:1,name:'Only',parentId:0},{id:2,name:'Child',parentId:1},
    {id:3,name:'Broken',parentId:4},{id:4,name:'Cycle',parentId:3},{id:5,name:'Lost',parentId:99}]
  const {dialog:d}=fixture(1,false,rows)
  assert.deepEqual(d.rows,[])
  for (const id of [0,1,2,3,4,5]) assert.equal(d.canSelect(id),false)
  const missing=fixture(99,false,rows)
  missing.dialog.destination=0
  missing.dialog.submit()
  assert.deepEqual(missing.calls,[])
})
