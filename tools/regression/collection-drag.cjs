'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { stripTypeScriptTypes } = require('node:module')
const source = file => readFileSync(join(__dirname, '../../entry/src/main/ets', file + '.ets'), 'utf8')
const model = file => source('model/' + file).replace(/^import .*$/gm, '').replace(/^export /gm, '')
const text = source('components/CollectionTree')
function part(first, after) {
  const start = text.indexOf(first)
  const end = text.indexOf(after, start)
  assert.ok(start >= 0 && end > start, first)
  return text.slice(start, end)
}
const KeyCode = new Proxy({}, {get: (_, key) => key})
const code = stripTypeScriptTypes([
  model('Collection'), model('CollectionDrag'), part('const DOMAIN:', '@Component'),
  'class Tree {', part('  aboutToDisappear()', '  private onPrefsReady('),
  part('  private rebuildCollectionIndex(', '  private getChildren('),
  part('  private rebuildVisibleNodes(', '  private getNextSiblingSortOrder('),
  part('  private getSiblingGroupIndex(', '  private hasChildren('),
  part('  private isColNode(', '  private isVirtualLibNode('),
  part('  private parseColId(', '  private findFeedById('), '}'
].join('\n'))
const load = Function('DBHelper', 'setInterval', 'clearInterval', 'KeyCode', 'KeyType', 'FrameCallback',
  '$r', 'hilog', 'PreferencesUtil', 'ScrollAlign', code + '\nreturn {Tree, Collection, CollectionDrag, PITCH}')
const {CollectionDrag, PITCH} = load({}, null, null, KeyCode, {}, class {})
const node = (id, depth=1) => ({node:{id: typeof id === 'number' ? 'col_' + id : id},depth})
const next = () => new Promise(resolve => setImmediate(resolve))

test('every expanded sibling block moves intact and the insertion marker tracks its new slot', () => {
  const groups = [[node(1),node(11,2)], [node(2)], [node(3),node(31,2),node(311,3)], [node(4),node(41,2)]]
  const rows = [node('root',0), ...groups.flat(), node('col_trash')]
  for (let i=0;i<groups.length;i++) {
    const d = new CollectionDrag(rows,'col_'+(i+1),[1,2,3,4],13)
    assert.equal(d.target(d.origin+13),i)
    assert.equal(d.target(PITCH-1),-1)
    assert.equal(d.target((rows.length-1)*PITCH),-1)
    assert.equal(d.target(NaN),-1)
    for (let j=0;j<groups.length;j++) {
      const moved = groups.slice()
      moved.splice(j,0,...moved.splice(i,1))
      const expected = [rows[0], ...moved.flat(), rows.at(-1)]
      const y = d.starts[j]*PITCH + (j > i ? 21 : 19)
      assert.equal(d.target(y),j)
      assert.equal(d.target(d.starts[j]*PITCH + 20),j, 'a centre-to-centre drag reaches the indicated row')
      assert.equal(d.line(j,13),expected.indexOf(groups[i][0])*PITCH-13)
      for (const [k,row] of rows.entries()) {
        assert.equal(d.translate(row.node.id,j),(expected.indexOf(row)-k)*PITCH)
      }
    }
  }
})

test('invalid or hidden sibling orders cannot start a drag, scroll stops at the group boundary', () => {
  const rows = [node(10), node(1,2), node(2,2), node(3,2), node(20)]
  for (const ids of [[2,1],[1,1],[1,4],[2,3],[]]) {
    assert.throws(() => new CollectionDrag(rows,'col_1',ids,0))
  }
  const d = new CollectionDrag(rows,'col_1',[1,2,3],0)
  assert.equal(d.edgeStep(0,96,42),0)
  assert.equal(d.edgeStep(96,96,72),0)
  assert.ok(d.edgeStep(0,96,65)<0)
  assert.ok(d.edgeStep(96,96,50)>0)
  assert.equal(d.edgeStep(48,96,50),0)
})

function fixture(count=8) {
  const writes=[], messages=[], timers=new Map(), db={}, scrolls=[]
  let offset=0
  const {Tree,Collection} = load(db, fn=>{timers.set(1,fn);return 1}, id=>timers.delete(id),
    KeyCode, {Down:1}, class {}, id=>id, {info(){},warn(){}}, {setExpandedIds(){}}, {CENTER:1})
  const collections=Array.from({length:count},(_,i)=>Object.assign(new Collection(),{id:i+1,name:'C'+(i+1)}))
  const tree=Object.assign(new Tree(),{
    collections, expandedIds:[], listWidth:240, listHeight:210, edgeTimer:-1, localDataVersion:0,
    collectionLoadToken:0, undoMove:null, moving:false, disposed:false,
    scroller:{
      currentOffset:()=>({yOffset:offset}), isAtEnd:()=>offset>=count*PITCH-tree.listHeight,
      scrollBy:(_,step)=>{offset+=step}, scrollToIndex:i=>scrolls.push(i)
    },
    getUIContext:()=>({getFocusController:()=>({requestFocus(){}}),postFrameCallback:cb=>cb.onIdle(0)}),
    message:r=>messages.push(r), buildVisibleNodes:()=>tree.collections.map(c=>node(c.id)),
    syncLibraryFolders:async()=>true,loadCollections:async()=>{}
  })
  tree.rebuildCollectionIndex()
  tree.rebuildVisibleNodes()
  db.moveCollection=async (id,parent,index,expected)=>{
    writes.push([id,parent,index,expected.map(c=>c.id)])
    const rows=expected.map(c=>c.clone())
    const [item]=rows.splice(rows.findIndex(c=>c.id===id),1)
    item.parentId=parent
    rows.splice(index===-1 ? rows.length : index,0,item)
    return rows
  }
  return {tree,db,writes,messages,timers,scrolls}
}

test('holding the grip without moving, virtual rows and singleton groups never write', () => {
  const {tree,writes}=fixture()
  tree.beginDrag('col_trash')
  assert.equal(tree.drag,null)
  tree.beginDrag('col_1')
  assert.equal(tree.dragTarget,0)
  tree.releaseHold('col_1')
  assert.equal(tree.drag,null)
  tree.endDrag('col_1',0,120)
  assert.deepEqual(writes,[])
  const single=fixture(1).tree
  single.beginDrag('col_1')
  assert.equal(single.drag,null)
})

test('autoscroll continues without pointer movement, then release commits exactly once and undo restores the order', async () => {
  const {tree,writes,timers}=fixture(501)
  tree.beginDrag('col_1')
  tree.updateDrag('col_1',-5,189)
  tree.releaseHold('col_1')
  assert.equal(timers.size,1)
  for (let i=0;i<1500 && timers.size;i++) timers.get(1)()
  assert.equal(timers.size,0)
  assert.equal(tree.dragTarget,500)
  assert.equal(tree.shiftRow('col_501'),-PITCH)
  assert.equal(writes.length,0)
  tree.endDrag('col_1',-5,189)
  tree.endDrag('col_1',-5,189)
  await next()
  assert.equal(writes.length,1)
  assert.deepEqual(writes[0].slice(0,3),[1,0,500])
  assert.equal(tree.collections.at(-1).id,1)
  assert.equal(tree.shiftRow('col_501'),0)
  tree.undoLastMove()
  await next()
  assert.deepEqual(tree.collections.map(c=>c.id),writes[0][3])
  assert.equal(tree.undoMove,null)
  assert.equal(tree.localDataVersion,0)
})

const key=(name,mod='Alt')=>({type:1,keyCode:'KEYCODE_'+name,getModifierKeyState:([k])=>k===mod})
test('the contact point determines the drop even when grabbed near a corner or with a mouse', async () => {
  for (const fingerList of [[{localX:38,localY:44}], []]) {
    const {tree,writes}=fixture()
    tree.startGripPan('col_1',{fingerList,offsetX:0,offsetY:6})
    tree.endDrag('col_1',0,30)
    await next()
    if (fingerList.length) assert.deepEqual(writes[0].slice(0,3),[1,0,1])
    else assert.equal(writes.length,0)
  }
  const {tree,writes}=fixture()
  tree.startGripPan('col_1',{fingerList:[{localX:38,localY:26}],offsetX:0,offsetY:6})
  tree.endDrag('col_1',12,90)
  assert.equal(writes.length,0)
})

test('cancellation, Escape, layout, data and lifecycle changes clear preview and edge scrolling', () => {
  for (const stop of [
    t=>t.cancelDrag(),t=>t.onViewportChanged(),t=>t.resizeList(260,180),t=>t.rebuildVisibleNodes(),
    t=>t.aboutToDisappear(),t=>t.handleGripKey('col_1',key('ESCAPE')),t=>t.endDrag('col_1',40,180),
    t=>t.endDrag('col_1',-250,180),t=>t.endDrag('col_1',0,210)
  ]) {
    const {tree,timers,writes}=fixture()
    tree.beginDrag('col_1')
    tree.updateDrag('col_1',0,180)
    assert.equal(timers.size,1)
    stop(tree)
    tree.endDrag('col_1',0,120)
    assert.equal(tree.drag,null)
    assert.equal(timers.size,0)
    assert.equal(writes.length,0)
  }
})

test('keyboard moves use sibling positions and skip boundaries, unrelated keys and concurrent submissions', async () => {
  const {tree,writes,scrolls}=fixture()
  const press=(name,mod)=>tree.handleGripKey('col_1',key(name,mod))
  assert.equal(press('DPAD_DOWN',''),false)
  press('DPAD_UP')
  assert.equal(writes.length,0)
  for (const name of ['DPAD_DOWN','DPAD_UP','MOVE_END','MOVE_HOME','Z']) {
    assert.equal(press(name,name==='Z'?'Ctrl':'Alt'),true)
    tree.moveCollectionDown(2)
    await next()
  }
  assert.deepEqual(writes.map(row=>row[2]),[1,0,7,0,7])
  assert.deepEqual(scrolls,[7,7])
})

test('failed persistence keeps the original order, reloads and releases the busy state', async () => {
  const {tree,db,messages}=fixture()
  let reloads=0
  tree.loadCollections=async()=>reloads++
  db.moveCollection=async()=>{throw Error('stale order')}
  await tree.saveMove(1,0,5,tree.snapshot())
  assert.equal(tree.collections[0].id,1)
  assert.equal(reloads,1)
  assert.equal(tree.undoMove,null)
  assert.equal(tree.moving,false)
  assert.deepEqual(messages,['app.string.collection_move_failed'])
})

test('cross-parent moves reveal ancestors, keep their undo and report folder sync failure separately', async () => {
  const {tree,messages}=fixture()
  tree.collections[1].parentId=3
  tree.syncLibraryFolders=async()=>false
  await tree.saveMove(1,2,-1,tree.snapshot())
  assert.ok(tree.expandedIds.includes('col_2') && tree.expandedIds.includes('col_3'))
  assert.equal(tree.localDataVersion,1)
  assert.deepEqual(messages,['app.string.msg_category_saved_sync_failed'])
  tree.syncLibraryFolders=async()=>true
  tree.undoLastMove()
  await next()
  assert.equal(tree.collections[0].parentId,0)
  assert.equal(tree.localDataVersion,2)
})

test('a stale undo cannot replace new changes, and a failed scroll cannot prevent folder sync', async () => {
  const {tree,db,messages}=fixture()
  let synced=0
  tree.getUIContext=()=>{throw Error('window detached')}
  tree.syncLibraryFolders=async()=>{synced++;return true}
  await tree.saveMove(1,2,-1,tree.snapshot())
  assert.equal(synced,1)
  assert.equal(tree.cachedVisibleNodes.at(-1).node.id,'col_1')
  db.moveCollection=async()=>{throw Error('another edit')}
  tree.undoLastMove()
  await next()
  assert.equal(tree.undoMove,null)
  assert.equal(tree.collections.at(-1).parentId,2)
  assert.deepEqual(messages,['app.string.collection_move_failed'])
})
