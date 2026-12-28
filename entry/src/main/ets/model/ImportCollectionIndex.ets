import { Collection } from './Collection'

export class ImportCollectionRow {
  id: number
  name: string
  path: string
  depth: number
  hasChildren: boolean = false

  constructor(item: Collection, parent?: ImportCollectionRow) {
    this.id = item.id
    this.name = item.name
    this.path = parent ? parent.path + ' / ' + item.name : item.name
    this.depth = parent ? parent.depth + 1 : 0
  }
}

export class ImportCollectionIndex {
  private rows: Map<number, ImportCollectionRow> = new Map<number, ImportCollectionRow>()
  private parents: Map<number, number> = new Map<number, number>()
  private children: Map<number, ImportCollectionRow[]> = new Map<number, ImportCollectionRow[]>()

  constructor(collections: Collection[]) {
    const items: Map<number, Collection> = new Map<number, Collection>()
    for (const item of collections) {
      if (item.id > 0 && !items.has(item.id)) items.set(item.id, item)
    }
    // Children can sort before their parents. Resolve each chain once, using
    // a local root for a missing parent or a cycle without changing the DB.
    for (const item of items.values()) {
      if (this.rows.has(item.id)) continue
      const chain: Collection[] = []
      const seen: Set<number> = new Set<number>()
      let current: Collection | undefined = item
      while (current && !this.rows.has(current.id) && !seen.has(current.id)) {
        seen.add(current.id)
        chain.push(current)
        current = items.get(current.parentId)
      }
      let parent: ImportCollectionRow | undefined = current ? this.rows.get(current.id) : undefined
      for (let i: number = chain.length - 1; i >= 0; i--) {
        const row: ImportCollectionRow = new ImportCollectionRow(chain[i], parent)
        this.rows.set(row.id, row)
        this.parents.set(row.id, parent ? parent.id : 0)
        if (parent) parent.hasChildren = true
        parent = row
      }
    }
    // Preserve the query's sortOrder/name ordering within every sibling group.
    for (const id of items.keys()) {
      const parentId: number = this.parents.get(id) ?? 0
      const group: ImportCollectionRow[] = this.children.get(parentId) ?? []
      group.push(this.rows.get(id) as ImportCollectionRow)
      this.children.set(parentId, group)
    }
  }

  get(id: number): ImportCollectionRow | undefined {
    return this.rows.get(id)
  }

  visible(expanded: number[], query: string): ImportCollectionRow[] {
    const search: string = query.trim().toLowerCase()
    const terms: string[] = search ? search.split(/\s+/) : []
    const open: Set<number> = new Set<number>(expanded)
    const result: ImportCollectionRow[] = []
    const stack: ImportCollectionRow[] = (this.children.get(0) ?? []).slice().reverse()
    while (stack.length > 0) {
      const row: ImportCollectionRow = stack.pop() as ImportCollectionRow
      if (terms.length === 0) {
        result.push(row)
        if (!open.has(row.id)) continue
      } else {
        const path: string = row.path.toLowerCase()
        if (terms.every((term: string): boolean => path.includes(term))) result.push(row)
      }
      const children: ImportCollectionRow[] | undefined = this.children.get(row.id)
      if (children) {
        for (let i: number = children.length - 1; i >= 0; i--) stack.push(children[i])
      }
    }
    return result
  }

  reveal(expanded: number[], id: number): number[] {
    const open: Set<number> = new Set<number>(expanded)
    const ancestors: number[] = []
    let parent: number = this.parents.get(id) ?? 0
    while (parent > 0) {
      ancestors.push(parent)
      parent = this.parents.get(parent) ?? 0
    }
    for (let i: number = ancestors.length - 1; i >= 0; i--) open.add(ancestors[i])
    return Array.from(open)
  }

  recent(ids: number[]): ImportCollectionRow[] {
    const result: ImportCollectionRow[] = []
    for (const id of ids) {
      const row: ImportCollectionRow | undefined = this.get(id)
      if (row && !result.includes(row)) result.push(row)
      if (result.length === 3) break
    }
    return result
  }

  preferred(current: number, recent: number[]): number {
    if (this.rows.has(current)) return current
    return this.recent(recent)[0]?.id ?? 0
  }
}
