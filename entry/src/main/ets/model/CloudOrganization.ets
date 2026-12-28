import { Collection } from './Collection'
import { Tag } from './Tag'

// Optional JSONL extension used only by the two-way cloud archive. The backup
// format and one-item packages still have additive (non-destructive) semantics.
// A clock is sorted actor:counter pairs. Causality, not a device's wall clock,
// decides whether a remote change is newer. Time is for presentation only.
export interface OrganizationRevision {
  key: string
  value: string
  clock: string[]
  time: number
}

export interface OrganizationConflict {
  identity: string
  title: string
  subject: string
  local: string
  remote: string
  localTime: number
  remoteTime: number
  localOrder?: string[]
  remoteOrder?: string[]
  orderKeys?: string[]
  remoteKeys?: string[]
  tagRename?: boolean
  tagOrigin?: string
  globalRename?: boolean
  deletion?: boolean
  affected?: number
  children?: number
}

export interface OrganizationDecision {
  identity: string
  cloud: boolean
  order?: string[]
}

export interface CollectionImpact {
  ids: number[]
  articleCount: number
  stamp: string
}

interface Placement {
  parent: string
  name: string
  order: number
}

export interface OrganizationLinkChange {
  item: number
  baseline: string
  groups: number[]
  tags: string[]
}

export class CloudOrganization {
  private actor: string
  private strategy: string
  private zh: boolean
  private uuid: () => string
  readonly prior: Map<string, string>
  readonly updates: Map<string, string> = new Map<string, string>()
  readonly before: Map<number, string> = new Map<number, string>()
  readonly moved: Map<number, Collection> = new Map<number, Collection>()
  readonly links: OrganizationLinkChange[] = []
  readonly conflicts: OrganizationConflict[] = []
  private choices: Map<string, boolean> = new Map<string, boolean>()
  private manual: Map<string, string[]> = new Map<string, string[]>()
  private projectedOrder: Map<string, number> = new Map<string, number>()
  private pendingOrder: Set<string> = new Set<string>()
  private tagNames: Map<number, Map<string, string>> = new Map<number, Map<string, string>>()
  private createdTags: Map<number, string> = new Map<number, string>()
  private renameChoices: Map<string, string> = new Map<string, string>()
  readonly replacedLabels: Set<number> = new Set<number>()
  readonly renamed: Map<string, string> = new Map<string, string>()
  readonly deleted: Set<number> = new Set<number>()
  readonly impacts: Map<number, string> = new Map<number, string>()
  private retired: Map<string, OrganizationRevision> = new Map<string, OrganizationRevision>()
  private incomingRetired: Map<string, OrganizationRevision> = new Map<string, OrganizationRevision>()
  private retained: Set<string> = new Set<string>()
  private withheld: Set<string> = new Set<string>()
  private skipped: Set<number> = new Set<number>()
  private revived: Map<string, OrganizationRevision> = new Map<string, OrganizationRevision>()
  private ids: Map<string, number> = new Map<string, number>()
  private origins: Map<number, string> = new Map<number, string>()
  private localTree: Map<string, Placement> = new Map<string, Placement>()
  private cloudTree: Map<string, Placement> = new Map<string, Placement>()
  private source: Map<number, OrganizationRevision> = new Map<number, OrganizationRevision>()
  private consumed: Set<number> = new Set<number>()
  private bound: Set<number> = new Set<number>()

  constructor(previous: Map<string, string>, strategy: string, uuid: () => string,
    decisions: OrganizationDecision[] = [], zh: boolean = true) {
    this.prior = previous
    this.strategy = strategy
    this.zh = zh
    this.uuid = uuid
    this.actor = previous.get('org.actor') || uuid()
    this.stage('org.actor', this.actor)
    for (const decision of decisions) {
      this.choices.set(decision.identity, decision.cloud)
      if (decision.order) this.manual.set(decision.identity, decision.order)
    }
    for (const key of previous.keys()) {
      if (key.startsWith('org.d.')) {
        const record = JSON.parse(previous.get(key) ?? '') as OrganizationRevision
        this.retired.set(record.key, record)
      }
      if (!key.startsWith('org.c.')) continue
      const id = Number(key.substring(6))
      const revision = JSON.parse(previous.get(key) ?? '') as OrganizationRevision
      this.bind(id, revision.key)
    }
  }

  private stage(key: string, value: string): void {
    if (this.prior.get(key) !== value) this.updates.set(key, value)
  }

  private bind(id: number, origin: string): void {
    const existing = this.ids.get(origin)
    if (!Number.isSafeInteger(id) || id <= 0 || (existing && existing !== id) ||
      (this.origins.has(id) && this.origins.get(id) !== origin)) throw new Error('Ambiguous collection identity')
    this.origins.set(id, origin)
    this.ids.set(origin, id)
  }

  private static validKey(key: string): boolean {
    return typeof key === 'string' && /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(key)
  }

  private static vector(revision: OrganizationRevision): Map<string, number> {
    const result = new Map<string, number>()
    if (!Array.isArray(revision.clock) || !revision.clock.length || !Number.isSafeInteger(revision.time) ||
      revision.time < 0 || typeof revision.value !== 'string' || typeof revision.key !== 'string') {
      throw new Error('Malformed organization history')
    }
    for (const pair of revision.clock) {
      const id = pair.substring(0, 36)
      const counter = Number(pair.substring(37))
      if (!CloudOrganization.validKey(id) || pair[36] !== ':' || result.has(id) ||
        !Number.isSafeInteger(counter) || counter <= 0) throw new Error('Invalid organization version')
      result.set(id, counter)
    }
    return result
  }

  private revision(key: string, value: string, clock: Map<string, number>, time: number,
    advance: boolean): OrganizationRevision {
    if (advance) {
      const count = (clock.get(this.actor) ?? 0) + 1
      if (!Number.isSafeInteger(count)) throw new Error('Invalid organization counter')
      clock.set(this.actor, count)
    }
    const pairs = Array.from(clock.keys()).sort().map((k: string): string => k + ':' + clock.get(k))
    return { key: key, value: value, clock: pairs, time: time }
  }

  private local(key: string, value: string, old?: OrganizationRevision): OrganizationRevision {
    if (old && old.value === value) return old
    const clock = old ? CloudOrganization.vector(old) : new Map<string, number>()
    return this.revision(key, value, clock, Date.now(), true)
  }

  private path(tree: Map<string, Placement>, key: string): string {
    const names: string[] = []
    const seen = new Set<string>()
    while (key && !seen.has(key)) {
      const parent = tree.get(key)
      if (!parent) break
      names.push(parent.name)
      seen.add(key)
      key = parent.parent
    }
    return names.reverse().join(' › ')
  }

  // Include ancestor identities as well as names. Identical-looking paths
  // under two distinct parents must not validate one another's decisions.
  private pathStamp(tree: Map<string, Placement>, key: string): string {
    const result: string[] = []
    const seen = new Set<string>()
    while (key && !seen.has(key)) {
      const entry = tree.get(key)
      if (!entry) break
      result.push(key, entry.name)
      seen.add(key)
      key = entry.parent
    }
    return JSON.stringify(result)
  }

  private stampFor(r: OrganizationRevision, tree: Map<string, Placement>): string {
    const group = r.key.startsWith('c:') ? r.key.substring(2) : r.key
    return JSON.stringify([r.key, r.value, r.clock.join('/'), this.pathStamp(tree, group)])
  }

  private label(r: OrganizationRevision, tree: Map<string, Placement>): string {
    if (r.key.startsWith('g:')) {
      const keep = this.zh ? '保留标签 · ' : 'Keep tag · '
      const drop = this.zh ? '移除标签 · ' : 'Remove tag · '
      return (r.value[0] === '1' ? keep : drop) + r.value.substring(1)
    }
    if (r.key.startsWith('t:')) {
      const keep = this.zh ? '保留标签 · ' : 'Keep tag · '
      const drop = this.zh ? '移除标签 · ' : 'Remove tag · '
      return (r.value === '1' ? keep : drop) + r.key.substring(2)
    }
    if (r.key.startsWith('c:')) {
      const add = this.zh ? '加入分类 · ' : 'File in · '
      const drop = this.zh ? '移出分类 · ' : 'Remove from · '
      return (r.value === '1' ? add : drop) + (this.path(tree, r.key.substring(2)) ||
        (this.zh ? '原分类' : 'Previous collection'))
    }
    const pos = JSON.parse(r.value) as Placement
    const parent = this.path(tree, pos.parent) || (this.zh ? '顶级分类' : 'Root')
    return parent + ' › ' + pos.name + (this.zh ? '  ·  排序 ' : '  ·  Order ') + (pos.order + 1)
  }

  private merge(local: OrganizationRevision, remote: OrganizationRevision, title: string,
    subject: string, owner: string): OrganizationRevision {
    if (local.key !== remote.key) throw new Error('Mismatched organization history')
    const clock = CloudOrganization.vector(local)
    const other = CloudOrganization.vector(remote)
    let ahead = false
    let behind = false
    for (const peer of other.keys()) {
      if ((other.get(peer) ?? 0) > (clock.get(peer) ?? 0)) behind = true
    }
    for (const peer of clock.keys()) {
      if ((clock.get(peer) ?? 0) > (other.get(peer) ?? 0)) ahead = true
    }
    if (behind && !ahead) return remote
    if (ahead && !behind) return local
    for (const peer of other.keys()) clock.set(peer, Math.max(clock.get(peer) ?? 0, other.get(peer) ?? 0))
    if (local.value === remote.value) {
      return this.revision(local.key, local.value, clock, Math.max(local.time, remote.time), false)
    }
    // A choice applies only to the exact pair of values and clocks shown in
    // the sheet. Editing either side after opening invalidates the decision.
    const identity = JSON.stringify([owner, this.stampFor(local, this.localTree), this.stampFor(remote, this.cloudTree)])
    let cloud = this.choices.get(identity)
    if (cloud === undefined && this.strategy !== 'ask') cloud = this.strategy === 'cloud'
    if (cloud === undefined) {
      this.conflicts.push({ identity: identity, title: title, subject: subject, local: this.label(local, this.localTree),
        remote: this.label(remote, this.cloudTree), localTime: local.time, remoteTime: remote.time,
        tagRename: local.key.startsWith('g:'), tagOrigin: local.key.startsWith('g:') ? local.key : undefined,
        globalRename: local.key.startsWith('g:') && local.value[0] === '1' && remote.value[0] === '1' })
      return local
    }
    const value = cloud ? remote.value : local.value
    if (local.key.startsWith('g:') && local.value[0] === '1' && remote.value[0] === '1') {
      const selected = this.renameChoices.get(local.key)
      if (selected && selected !== value) throw new Error('同一标签的名称选择不一致，请重新核对')
      this.renameChoices.set(local.key, value)
    }
    return this.revision(local.key, value, clock, Date.now(), true)
  }

  private position(row: Collection, parent: string): string {
    const data: Placement = { parent: parent, name: row.name, order: row.sortOrder }
    return JSON.stringify(data)
  }

  private origin(id: number): string {
    if (id === 0) return ''
    const key = this.origins.get(id)
    if (!key) throw new Error('Unknown collection in organization history')
    return key
  }

  private localRow(row: Collection): OrganizationRevision {
    const raw = this.prior.get('org.c.' + row.id)
    const prior: OrganizationRevision | undefined = raw ? JSON.parse(raw) as OrganizationRevision : undefined
    return this.local(this.origin(row.id), this.position(row, this.origin(row.parentId)), prior)
  }

  private index(rows: Collection[]): void {
    for (const row of rows) {
      if (!this.origins.has(row.id)) this.bind(row.id, this.uuid())
      this.before.set(row.id, CloudOrganization.stamp(row))
    }
  }

  static stamp(row: Collection): string {
    return JSON.stringify([row.name, row.parentId.toString(), row.sortOrder.toString()])
  }

  exportCollections(rows: Collection[]): Map<number, OrganizationRevision> {
    this.index(rows)
    const data = new Map<number, OrganizationRevision>()
    for (const row of rows) {
      const value = this.localRow(row)
      this.stage('org.c.' + row.id, JSON.stringify(value))
      data.set(row.id, value)
    }
    return data
  }

  // Only explicit, reviewed deletions issue a receipt. The absence of a
  // collection from an old or partial archive is never deletion evidence.
  static deletionReceipt(raw: string, actor: string): OrganizationRevision {
    const current = JSON.parse(raw) as OrganizationRevision
    const clock = CloudOrganization.vector(current)
    if (!CloudOrganization.validKey(actor)) throw new Error('Invalid organization actor')
    clock.set(actor, (clock.get(actor) ?? 0) + 1)
    current.clock = Array.from(clock.keys()).sort().map((key: string): string => key + ':' + clock.get(key))
    current.time = Date.now()
    return current
  }

  deletionHistory(): OrganizationRevision[] {
    return Array.from(this.retired.values()).sort((a: OrganizationRevision, b: OrganizationRevision): number =>
      a.key === b.key ? 0 : a.key < b.key ? -1 : 1)
  }

  receiveDeletions(records: OrganizationRevision[]): void {
    if (!Array.isArray(records)) throw new Error('Invalid collection deletion records')
    for (const entry of records) {
      if (!CloudOrganization.validKey(entry.key) || this.incomingRetired.has(entry.key)) {
        throw new Error('Duplicate collection deletion records')
      }
      CloudOrganization.vector(entry)
      const pos = JSON.parse(entry.value) as Placement
      if (!pos.name || typeof pos.name !== 'string' || typeof pos.parent !== 'string' ||
        !Number.isSafeInteger(pos.order)) throw new Error('Invalid deletion placement')
      this.incomingRetired.set(entry.key, entry)
    }
  }

  private combined(local: OrganizationRevision, remote: OrganizationRevision, value: string,
    advance: boolean = true): OrganizationRevision {
    const clock = CloudOrganization.vector(local)
    const other = CloudOrganization.vector(remote)
    for (const peer of other.keys()) clock.set(peer, Math.max(clock.get(peer) ?? 0, other.get(peer) ?? 0))
    return this.revision(local.key, value, clock, advance ? Date.now() : Math.max(local.time, remote.time), advance)
  }

  private storeDeletion(revision: OrganizationRevision): void {
    this.retired.set(revision.key, revision)
    this.stage('org.d.' + revision.key, JSON.stringify(revision))
  }

  private async remoteDeletes(existing: Collection[], impact: (id: number) => Promise<CollectionImpact>): Promise<void> {
    const seen = new Set<string>()
    const affected = new Set<number>()
    for (const row of existing) {
      const key = this.origins.get(row.id)
      if (!key || !this.incomingRetired.has(key)) continue
      affected.add(row.id)
    }
    for (const row of existing) {
      if (!affected.has(row.id) || affected.has(row.parentId)) continue
      const key = this.origin(row.id)
      const deletion = this.incomingRetired.get(key)
      if (!deletion) continue
      const current = this.localRow(row)
      const preview = await impact(row.id)
      const revisions: OrganizationRevision[] = []
      const data: string[] = [preview.stamp]
      for (const id of preview.ids) {
        if (!this.origins.has(id)) this.bind(id, this.uuid())
      }
      for (const id of preview.ids) {
        const folder = existing.find((r: Collection) => r.id === id)
        if (!folder) throw new Error('Collection changed during sync')
        this.localTree.set(this.origin(id), {
          parent: this.origin(folder.parentId), name: folder.name, order: folder.sortOrder })
        const rev = this.localRow(folder)
        const tombstone = this.incomingRetired.get(rev.key)
        if (tombstone) seen.add(rev.key)
        revisions.push(rev)
        data.push(this.stampFor(rev, this.localTree))
        if (tombstone) data.push(this.stampFor(tombstone, this.cloudTree))
      }
      const identity = JSON.stringify(['delete'].concat(data))
      let cloud = this.choices.get(identity)
      if ((this.ahead(current, deletion) && !this.ahead(deletion, current)) || this.strategy === 'local') cloud = false
      // A descendant still present remotely was moved away from a retired
      // parent. Process that move first, then review the resulting subtree.
      if (revisions.some((r: OrganizationRevision) => this.cloudTree.has(r.key))) cloud = false
      if (cloud === undefined) {
        this.conflicts.push({ identity: identity, title: this.zh ? '删除分类' : 'Delete collection',
          subject: this.path(this.localTree, key), local: this.zh ? '保留分类及文献关联' : 'Keep folders and links',
          remote: this.zh ? '删除分类和子分类，保留文献及附件' : 'Delete folders, keep items and files',
          localTime: current.time, remoteTime: deletion.time, deletion: true, affected: preview.articleCount,
          children: preview.ids.length - 1 })
      }
      if (cloud) this.impacts.set(row.id, preview.stamp)
      for (const rev of revisions) {
        const id = this.ids.get(rev.key) ?? 0
        const tombstone = this.incomingRetired.get(rev.key)
        if (cloud) {
          this.deleted.add(id)
          this.storeDeletion(tombstone ? this.combined(rev, tombstone, tombstone.value,
            this.ahead(rev, tombstone)) : this.combined(rev, rev, rev.value))
        } else if (tombstone) {
          this.retained.add(rev.key)
          if (cloud === undefined) this.withheld.add(rev.key)
          else if (this.ahead(tombstone, rev)) this.revived.set(rev.key, this.combined(rev, tombstone, rev.value))
        }
      }
    }
    for (const tombstone of this.incomingRetired.values()) {
      if (seen.has(tombstone.key)) continue
      const local = this.retired.get(tombstone.key)
      this.storeDeletion(local ? this.combined(local, tombstone,
        local.time > tombstone.time ? local.value : tombstone.value, false) : tombstone)
    }
  }

  async prepareDeletions(remote: Collection[], existing: Collection[],
    impact: (id: number) => Promise<CollectionImpact>): Promise<void> {
    if (!this.retired.size && !this.incomingRetired.size) return
    for (const row of existing) {
      if (!this.origins.has(row.id)) continue
      this.localTree.set(this.origin(row.id), {
        parent: this.origins.get(row.parentId) ?? '', name: row.name, order: row.sortOrder })
    }
    for (const row of remote) {
      const incoming = this.source.get(row.id)
      const parent = this.source.get(row.parentId)?.key ?? ''
      if (!incoming || this.incomingRetired.has(incoming.key) || incoming.value !== this.position(row, parent)) {
        throw new Error('Invalid retired collection placement')
      }
      this.cloudTree.set(incoming.key, { parent: parent, name: row.name, order: row.sortOrder })
    }
    if (this.incomingRetired.size) await this.remoteDeletes(existing, impact)
    this.localDeletes(remote)
  }

  private localDeletes(remote: Collection[]): void {
    const children = new Map<number, Collection[]>()
    const dropped = new Set<number>()
    for (const row of remote) {
      const rows: Collection[] = children.get(row.parentId) ?? []
      rows.push(row)
      children.set(row.parentId, rows)
      const key = this.source.get(row.id)?.key ?? ''
      if (this.retired.has(key)) dropped.add(row.id)
    }
    for (const row of remote) {
      if (!dropped.has(row.id) || dropped.has(row.parentId)) continue
      const incoming = this.source.get(row.id)
      if (!incoming) continue
      const local = this.retired.get(incoming.key)
      if (!local) continue
      const branch: Collection[] = [row]
      const seen = new Set<number>()
      const stamps: string[] = ['restore']
      let newer = false
      let stale = false
      let liveChild = false
      for (let i = 0; i < branch.length; i++) {
        const current = branch[i]
        if (seen.has(current.id)) throw new Error('Cyclic deleted collection')
        seen.add(current.id)
        const live = this.source.get(current.id)
        if (!live) throw new Error('Missing remote collection')
        const drop = this.retired.get(live.key)
        stamps.push(this.stampFor(live, this.cloudTree))
        if (drop) {
          stamps.push(this.stampFor(drop, this.localTree))
          newer = newer || this.ahead(live, drop)
          stale = stale || this.ahead(drop, live)
        } else {
          newer = true
          // A previously live child moved into this branch. An unmatched
          // local copy cannot be deleted by a remote-only impact preview.
          if (this.ids.has(live.key)) liveChild = true
        }
        for (const child of children.get(current.id) ?? []) branch.push(child)
      }
      const identity = JSON.stringify(stamps)
      let cloud = this.choices.get(identity)
      if (!newer) cloud = false
      else if (!stale || liveChild) cloud = true
      else if (this.strategy === 'cloud') cloud = true
      if (cloud === undefined) {
        this.conflicts.push({ identity: identity, title: this.zh ? '删除与修改冲突' : 'Deleted vs changed',
          subject: this.path(this.cloudTree, incoming.key),
          local: this.zh ? '维持删除，保留文献和附件' : 'Keep deleted, retain items and attachments',
          remote: this.zh ? '恢复云端分类及其关联' : 'Restore cloud folders and links',
          localTime: local.time, remoteTime: incoming.time, children: branch.length - 1 })
      }
      for (const current of branch) {
        const live = this.source.get(current.id)
        if (!live) throw new Error('Missing remote collection')
        const drop = this.retired.get(live.key)
        if (cloud) {
          if (!drop) continue
          this.stage('org.d.' + live.key, '')
          this.retired.delete(live.key)
          this.revived.set(live.key, this.ahead(drop, live) ? this.combined(drop, live, live.value) : live)
        } else {
          this.skipped.add(current.id)
          if (cloud === undefined) this.withheld.add(live.key)
          else if (!drop || this.ahead(live, drop)) this.storeDeletion(this.combined(drop ?? live, live, live.value))
        }
      }
    }
  }

  skipRemote(id: number): boolean {
    return this.skipped.has(id)
  }

  receive(id: number, revision: OrganizationRevision): void {
    if (this.source.has(id) || !CloudOrganization.validKey(revision.key)) throw new Error('Invalid collection identity')
    CloudOrganization.vector(revision)
    this.source.set(id, revision)
  }

  match(source: Collection, candidate: number, rows: Collection[]): number {
    const revision = this.source.get(source.id)
    // Legacy peers send only paths. Do not bind two independently identified
    // collections by name after their first association.
    if (!revision) return candidate
    const registered = this.ids.get(revision.key)
    if (registered && rows.some((r: Collection): boolean => r.id === registered)) return registered
    if (registered) {
      // A deleted group may be re-created by an old peer. Do not associate
      // stale metadata with the fresh local row.
      this.ids.delete(revision.key)
      this.origins.delete(registered)
      this.stage('org.c.' + registered, '')
    }
    return candidate && !this.origins.has(candidate) ? candidate : 0
  }

  private ahead(a: OrganizationRevision, b: OrganizationRevision): boolean {
    const left = CloudOrganization.vector(a)
    const right = CloudOrganization.vector(b)
    for (const actor of left.keys()) {
      if ((left.get(actor) ?? 0) > (right.get(actor) ?? 0)) return true
    }
    return false
  }

  // A reorder is a permutation, not independent per-folder decisions. A
  // row-wise merge can assign a slot twice, even when only one row conflicts.
  private reviewOrder(local: Map<string, OrganizationRevision>, remote: Map<string, OrganizationRevision>,
    parent: string, keys: string[]): void {
    if (keys.length < 2) return
    let ours = false
    let theirs = false
    let hereTime = 0
    let thereTime = 0
    const stamps: string[] = []
    for (const key of keys.slice().sort()) {
      const here = local.get(key)
      const there = remote.get(key)
      if (!here || !there) throw new Error('Missing sibling revision')
      stamps.push(this.stampFor(here, this.localTree), this.stampFor(there, this.cloudTree))
      hereTime = Math.max(hereTime, here.time)
      thereTime = Math.max(thereTime, there.time)
      if (this.localTree.get(key)?.order === this.cloudTree.get(key)?.order) continue
      ours = ours || this.ahead(here, there)
      theirs = theirs || this.ahead(there, here)
    }
    if (!ours || !theirs) return
    const home = keys.slice().sort((a: string, b: string): number =>
      (this.localTree.get(a)?.order ?? 0) - (this.localTree.get(b)?.order ?? 0))
    const away = keys.slice().sort((a: string, b: string): number =>
      (this.cloudTree.get(a)?.order ?? 0) - (this.cloudTree.get(b)?.order ?? 0))
    const identity = JSON.stringify(['sort', parent, JSON.stringify(stamps)])
    const manual = this.manual.get(identity)
    let cloud = this.choices.get(identity)
    if (cloud === undefined && this.strategy !== 'ask') cloud = this.strategy === 'cloud'
    // An undecided rename must not acquire the other side's clock when
    // resolving a sibling list. Present both decisions together instead.
    const priorConflicts = this.conflicts.length
    for (const key of keys) {
      const here = local.get(key)
      const there = remote.get(key)
      const name = this.localTree.get(key)?.name
      if (here && there && name && name !== this.cloudTree.get(key)?.name) {
        this.merge(here, there, this.zh ? '分类变更' : 'Collection', name, 'collection')
      }
    }
    if ((cloud === undefined && home.join() !== away.join()) || this.conflicts.length !== priorConflicts) {
      const localOrder = home.map((key: string): string => this.localTree.get(key)?.name ?? '')
      const remoteOrder = away.map((key: string): string => this.cloudTree.get(key)?.name ?? '')
      const here = this.path(this.localTree, parent) || (this.zh ? '顶级分类' : 'Root')
      const there = this.path(this.cloudTree, parent) || (this.zh ? '顶级分类' : 'Root')
      this.conflicts.push({ identity: identity, title: this.zh ? '同级分类排序' : 'Sibling order',
        subject: here === there ? here : here + ' / ' + there, local: localOrder.join(' › '),
        remote: remoteOrder.join(' › '), localTime: hereTime, remoteTime: thereTime,
        localOrder: localOrder, remoteOrder: remoteOrder, orderKeys: home, remoteKeys: away })
      for (const key of keys) this.pendingOrder.add(key)
      return
    }
    const order = manual ?? (cloud ? away : home)
    if (manual && (new Set<string>(manual).size !== keys.length ||
      manual.length !== keys.length || manual.slice().sort().join() !== keys.slice().sort().join())) {
      throw new Error('Invalid sibling permutation')
    }
    for (let n = 0; n < order.length; n++) this.projectedOrder.set(order[n], n)
  }

  private planOrders(rows: Collection[]): void {
    const groups = new Map<string, string[]>()
    const local = new Map<string, OrganizationRevision>()
    const remote = new Map<string, OrganizationRevision>()
    for (const item of this.source.values()) remote.set(item.key, item)
    for (const row of rows) {
      if (!this.prior.has('org.c.' + row.id)) continue
      const key = this.origin(row.id)
      const parent = this.origin(row.parentId)
      if (this.cloudTree.get(key)?.parent !== parent) continue
      const keys: string[] = groups.get(parent) ?? []
      keys.push(key)
      groups.set(parent, keys)
      local.set(key, this.localRow(row))
    }
    for (const parent of groups.keys()) this.reviewOrder(local, remote, parent, groups.get(parent) ?? [])
  }

  private mergePlacement(row: Collection, remote: OrganizationRevision): OrganizationRevision {
    const restored = this.revived.get(remote.key)
    if (restored) return restored
    if (!this.prior.has('org.c.' + row.id)) return remote
    const local = this.localRow(row)
    if (this.pendingOrder.has(local.key)) return local
    const rank = this.projectedOrder.get(local.key)
    const title = this.zh ? '分类变更' : 'Collection'
    if (rank === undefined) return this.merge(local, remote, title, row.name, 'collection')
    const other = JSON.parse(remote.value) as Placement
    const chosen = other.name === row.name ? local : this.merge(local, remote, title, row.name, 'collection')
    const position = JSON.parse(chosen.value) as Placement
    position.order = rank
    const clock = CloudOrganization.vector(local)
    const incoming = CloudOrganization.vector(remote)
    for (const peer of incoming.keys()) clock.set(peer, Math.max(clock.get(peer) ?? 0, incoming.get(peer) ?? 0))
    return this.revision(local.key, JSON.stringify(position), clock, Date.now(), true)
  }

  private normalizeJoinedOrders(rows: Collection[]): void {
    if (this.conflicts.length) return
    const groups = new Map<number, Collection[]>()
    for (const original of rows) {
      if (this.deleted.has(original.id)) continue
      const row = this.moved.get(original.id) ?? original
      const siblings: Collection[] = groups.get(row.parentId) ?? []
      siblings.push(row)
      groups.set(row.parentId, siblings)
    }
    for (const siblings of groups.values()) {
      const ranks = new Set<number>(siblings.map((row: Collection) => row.sortOrder))
      if (ranks.size === siblings.length) continue
      // Preserve old archives with tied positions until two independent
      // sibling lists actually meet. Do not perturb unrelated folders.
      if (!siblings.some((row: Collection) => this.projectedOrder.has(this.origin(row.id))) &&
        (!siblings.some((row: Collection) => this.bound.has(row.id)) ||
          !siblings.some((row: Collection) => !this.bound.has(row.id)))) continue
      siblings.sort((a: Collection, b: Collection): number => {
        if (a.sortOrder !== b.sortOrder) return a.sortOrder - b.sortOrder
        if (a.name !== b.name) return a.name < b.name ? -1 : 1
        return this.origin(a.id) < this.origin(b.id) ? -1 : 1
      })
      for (let index = 0; index < siblings.length; index++) {
        const row = siblings[index]
        if (row.sortOrder === index) continue
        const moved = new Collection()
        moved.id = row.id
        moved.name = row.name
        moved.parentId = row.parentId
        moved.sortOrder = index
        this.moved.set(row.id, moved)
        const name = 'org.c.' + row.id
        const raw = this.updates.get(name) ?? this.prior.get(name)
        const prev = raw ? JSON.parse(raw) as OrganizationRevision : undefined
        this.stage(name, JSON.stringify(this.local(this.origin(row.id), this.position(moved, this.origin(row.parentId)), prev)))
      }
    }
  }

  receiveCollections(remote: Collection[], rows: Collection[], mapping: Map<number, number>): void {
    for (const item of remote) {
      if (this.skipped.has(item.id)) continue
      const incoming = this.source.get(item.id)
      const id = mapping.get(item.id)
      if (!incoming || !id) throw new Error('Missing collection history')
      const parent = this.source.get(item.parentId)?.key ?? ''
      if (this.bound.has(id) || (item.parentId && !parent) || !Number.isSafeInteger(item.sortOrder) ||
        typeof item.name !== 'string' || !item.name.trim() || incoming.value !== this.position(item, parent)) {
        throw new Error('Inconsistent collection history')
      }
      this.bound.add(id)
      this.bind(id, incoming.key)
      this.cloudTree.set(incoming.key, { parent: parent, name: item.name, order: item.sortOrder })
    }
    this.index(rows)
    const byId = new Map<number, Collection>()
    const parents = new Map<number, number>()
    for (const row of rows) {
      byId.set(row.id, row)
      this.localTree.set(this.origin(row.id), { parent: this.origin(row.parentId), name: row.name, order: row.sortOrder })
      parents.set(row.id, row.parentId)
      if (!this.bound.has(row.id)) {
        const value = this.revived.get(this.origin(row.id)) ?? this.localRow(row)
        this.stage('org.c.' + row.id, JSON.stringify(value))
      }
    }
    this.planOrders(rows)
    for (const item of remote) {
      if (this.skipped.has(item.id)) continue
      const incoming = this.source.get(item.id)
      const id = mapping.get(item.id) ?? 0
      const row = byId.get(id)
      if (!row || !incoming) throw new Error('Missing collection during cloud import')
      const value = this.mergePlacement(row, incoming)
      if (value.value !== this.position(row, this.origin(row.parentId))) {
        const pos = JSON.parse(value.value) as Placement
        const moved = new Collection()
        moved.id = id
        moved.name = pos.name
        moved.parentId = this.ids.get(pos.parent) ?? 0
        moved.sortOrder = pos.order
        this.moved.set(id, moved)
        parents.set(id, moved.parentId)
      }
      this.stage('org.c.' + id, JSON.stringify(value))
    }
    this.normalizeJoinedOrders(rows)
    // Two independently valid moves can together produce a parent cycle.
    // Reject the whole projection before touching any existing category.
    const valid = new Set<number>()
    for (const id of parents.keys()) {
      const path = new Set<number>()
      let at = id
      while (at > 0 && !valid.has(at)) {
        if (path.has(at) || !parents.has(at)) throw new Error('分类层级冲突，请先调整上级分类后再同步')
        path.add(at)
        at = parents.get(at) ?? 0
      }
      for (const n of path) valid.add(n)
    }
  }

  static relationStamp(groups: number[], names: string[]): string {
    return JSON.stringify(groups.slice().sort((a: number, b: number) => a - b)) + '/' + JSON.stringify(names.slice().sort())
  }

  private linkKeys(groups: number[], names: string[]): Set<string> {
    const keys = new Set<string>()
    for (const id of groups) keys.add('c:' + this.origin(id))
    for (const name of names) {
      if (name.trim()) keys.add('t:' + name)
    }
    return keys
  }

  private relations(id: number, groups: number[], tags: string[]): Map<string, OrganizationRevision> {
    const result = new Map<string, OrganizationRevision>()
    const keys = this.linkKeys(groups, tags)
    const previous = this.prior.get('org.i.' + id)
    if (previous) {
      const history: OrganizationRevision[] = JSON.parse(previous) as OrganizationRevision[]
      for (const record of history) {
        result.set(record.key, this.local(record.key, keys.has(record.key) ? '1' : '0', record))
      }
    }
    for (const key of keys) {
      if (!result.has(key)) result.set(key, this.local(key, '1'))
    }
    return result
  }

  private saveLinks(id: number, revisions: Map<string, OrganizationRevision>): OrganizationRevision[] {
    const ordered = Array.from(revisions.values()).sort((a: OrganizationRevision, b: OrganizationRevision): number =>
      a.key === b.key ? 0 : a.key < b.key ? -1 : 1)
    if (ordered.length) this.stage('org.i.' + id, JSON.stringify(ordered))
    return ordered
  }

  // Public archives retain t:<name> membership entries for older readers.
  // New readers additionally bind the label and its membership to one stable
  // origin, so that a rename cannot be merged as an unrelated remove + add.
  // Local SQLite IDs are used only in the private binding receipt.
  private tagRows(id: number, tags: Tag[], incoming: OrganizationRevision[]): Map<string, OrganizationRevision> {
    const previous = this.prior.get('org.t.' + id)
    const history: OrganizationRevision[] = previous ? JSON.parse(previous) as OrganizationRevision[] : []
    const legacy = previous ? undefined : this.prior.get('org.i.' + id)
    if (legacy) {
      // The former format keyed tags by name. Both peers can reproduce the
      // same initial identity even if one has already renamed or removed it.
      for (const old of JSON.parse(legacy) as OrganizationRevision[]) {
        if (!old.key.startsWith('t:')) continue
        const name = old.key.substring(2)
        history.push({ key: 'g:legacy:' + name, value: old.value + name, clock: old.clock, time: old.time })
      }
    }
    const reserved = new Set<string>()
    for (const tag of tags) {
      const pinned = this.prior.get('org.tag.' + tag.id)
      if (pinned) reserved.add(pinned)
    }
    const prior = new Map<string, OrganizationRevision>()
    for (const old of history) prior.set(old.key, old)
    const result = new Map<string, OrganizationRevision>()
    const names = new Map<string, string>()
    for (const tag of tags) {
      if (!tag.name.trim()) continue
      // A local ID is authoritative for a rename. Re-created rows and the
      // first contact with another library can only be matched by name.
      const alias = this.prior.get('org.tag.' + tag.id)
      const match = history.find((r: OrganizationRevision): boolean => r.key === alias) ??
        history.find((r: OrganizationRevision): boolean => !reserved.has(r.key) &&
          r.value.substring(1) === tag.name) ??
        incoming.find((r: OrganizationRevision): boolean =>
          !reserved.has(r.key) && r.value.substring(1).trim().toLowerCase() === tag.name.trim().toLowerCase())
      const key = match?.key ?? alias ?? this.createdTags.get(tag.id) ?? 'g:' + this.uuid()
      if (result.has(key)) throw new Error('Ambiguous tag identity')
      this.createdTags.set(tag.id, key)
      names.set(tag.name, key)
      const old = prior.get(key)
      const value = '1' + tag.name
      if (!old && match && match.value === value) result.set(key, match)
      else result.set(key, this.local(key, value, old))
    }
    for (const old of history) {
      if (!result.has(old.key)) result.set(old.key, this.local(old.key, '0' + old.value.substring(1), old))
    }
    this.tagNames.set(id, names)
    return result
  }

  private saveTagHistory(id: number, rows: Map<string, OrganizationRevision>): OrganizationRevision[] {
    const list = Array.from(rows.values()).sort((a: OrganizationRevision, b: OrganizationRevision): number =>
      a.key === b.key ? 0 : a.key < b.key ? -1 : 1)
    if (list.length) this.stage('org.t.' + id, JSON.stringify(list))
    return list
  }

  bindLocalTags(id: number, tags: Tag[]): void {
    const names = this.tagNames.get(id)
    if (!names) return
    for (const tag of tags) {
      const origin = names.get(tag.name)
      if (origin) this.stage('org.tag.' + tag.id, origin)
    }
  }

  exportTagHistory(id: number, tags: Tag[]): OrganizationRevision[] {
    const rows = this.tagRows(id, tags, [])
    this.bindLocalTags(id, tags)
    return this.saveTagHistory(id, rows)
  }

  private receiveTagHistory(id: number, title: string, tags: Tag[], remoteTags: string[],
    incoming: OrganizationRevision[]): string[] {
    const seen = new Set<string>()
    const active: string[] = []
    if (!Array.isArray(incoming)) throw new Error('Malformed tag history')
    for (const entry of incoming) {
      CloudOrganization.vector(entry)
      if (!entry.key.startsWith('g:') || (!CloudOrganization.validKey(entry.key.substring(2)) &&
        !(entry.key.startsWith('g:legacy:') && entry.key.substring(9).trim())) ||
        !entry.value.substring(1).trim() || (entry.value[0] !== '1' && entry.value[0] !== '0') ||
        seen.has(entry.key)) throw new Error('Malformed tag revision')
      seen.add(entry.key)
      if (entry.value[0] === '1') active.push(entry.value.substring(1))
    }
    if (JSON.stringify(active.sort()) !== JSON.stringify(remoteTags.filter((n: string): boolean => !!n.trim()).sort())) {
      throw new Error('Inconsistent tag membership')
    }
    const rows = this.tagRows(id, tags, incoming)
    for (const revision of incoming) {
      const local = rows.get(revision.key)
      const selected = local ? this.merge(local, revision, this.zh ? '标签变更' : 'Tag',
        title, 'tag:' + id) : revision
      rows.set(revision.key, selected)
      if (local && selected.value[0] === '1' && local.value.substring(1) !== revision.value.substring(1)) {
        // Keeping one paper linked is not a second vote on the global
        // label. A reviewed rename wins irrespective of record order.
        const explicit = this.renameChoices.get(revision.key)
        const winner = (explicit ?? selected.value).substring(1)
        const existing = this.renamed.get(revision.key)
        if (!explicit && existing && existing !== winner) throw new Error('同一标签的名称选择不一致，请重新核对')
        this.renamed.set(revision.key, winner)
      }
    }
    const names = new Map<string, string>()
    const folded = new Set<string>()
    const list = Array.from(rows.values()).sort((a: OrganizationRevision, b: OrganizationRevision): number =>
      a.key < b.key ? -1 : a.key > b.key ? 1 : 0)
    for (const entry of list) {
      if (entry.value[0] !== '1') continue
      const name = entry.value.substring(1)
      const canonical = name.trim().toLowerCase()
      if (folded.has(canonical)) {
        // Independent replicas created the same tag before their first
        // contact. Pick a deterministic origin and retire the duplicate.
        rows.set(entry.key, this.local(entry.key, '0' + name, entry))
        continue
      }
      folded.add(canonical)
      names.set(name, entry.key)
    }
    for (const tag of tags) {
      const key = this.prior.get('org.tag.' + tag.id)
      const next = key ? rows.get(key) : undefined
      if (next && next.value[0] === '1' && next.value.substring(1) !== tag.name) this.replacedLabels.add(tag.id)
    }
    this.tagNames.set(id, names)
    this.bindLocalTags(id, tags)
    this.saveTagHistory(id, rows)
    return Array.from(names.keys())
  }

  // A label belongs to the library. The other replica can link that same
  // label to a second paper while its name changes on the first one. Wait
  // for the complete stream before projecting the winning name everywhere.
  hasTagProjection(id: number): boolean {
    return this.tagNames.has(id)
  }

  renamedItems(): Set<number> {
    const changed = new Set<number>()
    for (const id of this.tagNames.keys()) {
      const names = this.tagNames.get(id)
      if (!names) continue
      for (const old of names.keys()) {
        const next = this.renamed.get(names.get(old) ?? '')
        if (next && next !== old) changed.add(id)
      }
    }
    return changed
  }

  projectTagNames(id: number, tags: Tag[], groups: number[], change?: OrganizationLinkChange): void {
    const raw = this.updates.get('org.t.' + id) ?? this.prior.get('org.t.' + id)
    const streamed = this.tagNames.has(id)
    const labels = streamed ? new Map<string, OrganizationRevision>() : this.tagRows(id, tags, [])
    if (streamed && raw) {
      for (const row of JSON.parse(raw) as OrganizationRevision[]) labels.set(row.key, row)
    }
    const names = new Map<string, string>()
    const seen = new Set<string>()
    let altered = false
    // Prefer the stable origin whose name actually changed over a concurrent
    // independent creation with the same display name.
    const ordered = Array.from(labels.values()).sort((a: OrganizationRevision, b: OrganizationRevision): number =>
      Number(this.renamed.has(b.key)) - Number(this.renamed.has(a.key)))
    for (const row of ordered) {
      if (row.value[0] !== '1') continue
      const name = this.renamed.get(row.key) ?? row.value.substring(1)
      const canonical = name.trim().toLowerCase()
      const value = (seen.has(canonical) ? '0' : '1') + name
      if (value !== row.value) {
        labels.set(row.key, this.local(row.key, value, row))
        altered = true
      }
      if (value[0] === '1') names.set(name, row.key)
      seen.add(canonical)
    }
    if (!altered) return
    this.tagNames.set(id, names)
    this.saveTagHistory(id, labels)
    const current = tags.map((tag: Tag): string => tag.name)
    const legacy = this.updates.get('org.i.' + id) ?? this.prior.get('org.i.' + id)
    const links = streamed ? new Map<string, OrganizationRevision>() : this.relations(id, groups, current)
    if (streamed && legacy) {
      for (const row of JSON.parse(legacy) as OrganizationRevision[]) links.set(row.key, row)
    }
    for (const row of links.values()) {
      if (row.key.startsWith('t:')) {
        links.set(row.key, this.local(row.key, names.has(row.key.substring(2)) ? '1' : '0', row))
      }
    }
    for (const name of names.keys()) {
      if (!links.has('t:' + name)) links.set('t:' + name, this.local('t:' + name, '1'))
    }
    this.saveLinks(id, links)
    const result = current.filter((name: string): boolean => !name.trim()).concat(Array.from(names.keys()))
    if (change) change.tags = result
    else this.links.push({ item: id, baseline: CloudOrganization.relationStamp(groups, current), groups: groups, tags: result })
  }

  exportLinks(id: number, groups: number[], tags: string[]): OrganizationRevision[] {
    return this.saveLinks(id, this.relations(id, groups, tags))
  }

  receiveLinks(id: number, title: string, groups: number[], tags: string[], remoteGroups: number[],
    remoteTags: string[], incoming: OrganizationRevision[], localTags: Tag[] = [],
    tagHistory?: OrganizationRevision[]): void {
    if (this.consumed.has(id)) throw new Error('Conflicting records for the same cloud item')
    this.consumed.add(id)
    if (!Array.isArray(incoming)) throw new Error('Missing organization changes')
    const expected = new Set<string>()
    for (const group of remoteGroups) {
      const folder = this.source.get(group)
      if (!folder) throw new Error('Unknown cloud collection reference')
      expected.add('c:' + folder.key)
    }
    for (const tag of remoteTags) {
      if (tag.trim()) expected.add('t:' + tag)
    }
    const seen = new Set<string>()
    const merged = this.relations(id, groups, tags)
    const projected = tagHistory === undefined ? undefined :
      this.receiveTagHistory(id, title, localTags, remoteTags, tagHistory)
    for (const revision of incoming) {
      CloudOrganization.vector(revision)
      const key = revision.key
      const tag = key.startsWith('t:') && !!key.substring(2).trim()
      if ((!tag && (!key.startsWith('c:') || !CloudOrganization.validKey(key.substring(2)))) ||
        revision.value !== (expected.has(key) ? '1' : '0') || seen.has(key)) {
        throw new Error('Inconsistent organization changes')
      }
      seen.add(key)
      expected.delete(key)
      const local = merged.get(key)
      if (!tag && this.withheld.has(key.substring(2))) continue
      if (!tag && this.revived.has(key.substring(2)) && !this.retained.has(key.substring(2))) {
        merged.set(key, local && local.value !== revision.value ? this.combined(local, revision, revision.value) : revision)
        continue
      }
      if (!tag && this.retained.has(key.substring(2))) {
        if (local && this.ahead(revision, local)) {
          merged.set(key, this.combined(local, revision, local.value))
        }
        continue
      }
      if (!tag && this.retired.has(key.substring(2))) {
        if (!local) merged.set(key, this.local(key, '0', revision))
        else if (!this.ahead(local, revision) || this.ahead(revision, local) || local.value !== '0') {
          merged.set(key, this.combined(local, revision, '0', local.value !== '0' && revision.value !== '0'))
        }
        continue
      }
      if (tag && projected !== undefined) {
        const desired = projected.includes(key.substring(2)) ? '1' : '0'
        if (!local) merged.set(key, this.local(key, desired, revision))
        else if (!this.prior.has('org.i.' + id) && revision.value === desired) merged.set(key, revision)
        else if (local.value === revision.value) merged.set(key, this.merge(local, revision, '', '', 'legacy'))
        else if (this.ahead(revision, local) && !this.ahead(local, revision) && revision.value === desired) {
          merged.set(key, revision)
        } else if (!this.ahead(local, revision) || this.ahead(revision, local) || local.value !== desired) {
          const clock = CloudOrganization.vector(local)
          const other = CloudOrganization.vector(revision)
          for (const actor of other.keys()) clock.set(actor, Math.max(clock.get(actor) ?? 0, other.get(actor) ?? 0))
          merged.set(key, this.revision(key, desired, clock, Date.now(), true))
        }
        continue
      }
      // The archive first establishes a baseline on existing installations.
      // A matching untouched relation adopts that history without a spurious
      // local edit or an extra round trip.
      if (!local || (!this.prior.has('org.i.' + id) && local.value === revision.value)) {
        merged.set(key, revision)
      } else {
        const kind = this.zh ? (tag ? '标签变更' : '文献分类变更') : (tag ? 'Tag' : 'Collection membership')
        merged.set(key, this.merge(local, revision, kind, title, 'item:' + id))
      }
    }
    if (expected.size) throw new Error('Incomplete cloud association history')
    if (projected) {
      for (const record of merged.values()) {
        if (record.key.startsWith('t:')) {
          const desired = projected.includes(record.key.substring(2)) ? '1' : '0'
          merged.set(record.key, this.local(record.key, desired, record))
        }
      }
      for (const name of projected) {
        const key = 't:' + name
        if (!merged.has(key)) merged.set(key, this.local(key, '1'))
      }
    }
    for (const entry of merged.values()) {
      if (entry.key.startsWith('c:') && this.retired.has(entry.key.substring(2)) && entry.value === '1') {
        merged.set(entry.key, this.local(entry.key, '0', entry))
      }
    }
    const afterGroups: number[] = []
    const afterTags: string[] = tags.filter((name: string): boolean => !name.trim())
    const saved = this.saveLinks(id, merged)
    for (const entry of saved) {
      if (entry.value !== '1') continue
      if (entry.key.startsWith('t:')) afterTags.push(entry.key.substring(2))
      else {
        const folder = this.ids.get(entry.key.substring(2)) ?? 0
        if (folder <= 0 || !this.before.has(folder)) throw new Error('Missing destination collection')
        afterGroups.push(folder)
      }
    }
    const baseline = CloudOrganization.relationStamp(groups, tags)
    if (CloudOrganization.relationStamp(afterGroups, afterTags) !== baseline) {
      this.links.push({ item: id, baseline: baseline, groups: afterGroups, tags: afterTags })
    }
  }
}
