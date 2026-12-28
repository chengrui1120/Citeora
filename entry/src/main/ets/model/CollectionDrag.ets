import { VisibleNode } from './TreeNode'

// All rows have the same height. Distances are in vp, including pointer events
// and Scroller.currentOffset(). No display density or device-type conversions.
export const TREE_ROW_HEIGHT: number = 40
export const TREE_ROW_SPACE: number = 2
const PITCH: number = TREE_ROW_HEIGHT + TREE_ROW_SPACE

/** Frozen visible row ranges for a single drag. Expanded siblings move as
 * blocks. The source collection's parent is never inferred from the pointer. */
export class CollectionDrag {
  readonly nodeId: string
  readonly starts: number[] = []
  readonly source: number
  readonly size: number
  readonly origin: number
  readonly count: number
  private readonly indices: Map<string, number> = new Map<string, number>()

  constructor(nodes: VisibleNode[], nodeId: string, siblings: number[], scroll: number) {
    this.nodeId = nodeId
    for (let i: number = 0; i < nodes.length; i++) this.indices.set(nodes[i].node.id, i)
    for (const id of siblings) {
      const row: number = this.indices.get('col_' + id.toString()) ?? -1
      if (row < 0 || (this.starts.length > 0 && row <= this.starts[this.starts.length - 1])) {
        throw new Error('The visible classification tree changed')
      }
      this.starts.push(row)
    }
    this.count = siblings.length
    this.source = this.starts.indexOf(this.indices.get(nodeId) ?? -1)
    if (this.source < 0) throw new Error('Missing source collection')
    const last: number = this.starts[this.count - 1]
    let end: number = last + 1
    while (end < nodes.length && nodes[end].depth > nodes[last].depth) end++
    this.starts.push(end)
    this.size = this.starts[this.source + 1] - this.starts[this.source]
    this.origin = this.starts[this.source] * PITCH + TREE_ROW_HEIGHT / 2 - scroll
  }

  target(contentY: number): number {
    if (!Number.isFinite(contentY) || contentY < this.starts[0] * PITCH ||
      contentY >= this.starts[this.count] * PITCH) return -1
    // Locate the gap between sibling centres, then remove the original slot.
    let low: number = 0
    let high: number = this.count
    while (low < high) {
      const middle: number = Math.floor((low + high) / 2)
      // Dropping exactly on a sibling's centre takes that sibling's slot
      // in either direction, including a drag of exactly one row.
      const centre: number = this.starts[middle] * PITCH + TREE_ROW_HEIGHT / 2
      if (centre < contentY || (centre === contentY && middle > this.source)) low = middle + 1
      else high = middle
    }
    return low > this.source ? low - 1 : low
  }

  slot(target: number): number {
    return target > this.source ? this.starts[target + 1] - this.size : this.starts[target]
  }

  line(target: number, scroll: number): number {
    return this.slot(target) * PITCH - scroll
  }

  translate(nodeId: string, target: number): number {
    if (target < 0 || target === this.source) return 0
    const index: number = this.indices.get(nodeId) ?? -1
    const start: number = this.starts[this.source]
    const slot: number = this.slot(target)
    if (index >= start && index < start + this.size) return (slot - start) * PITCH
    if (index >= slot && index < start) return this.size * PITCH
    if (index >= start + this.size && index < slot + this.size) return -this.size * PITCH
    return 0
  }

  edgeStep(y: number, height: number, offset: number): number {
    if (height <= 0 || y < 0 || y > height) return 0
    const edge: number = Math.min(46, height / 4)
    const distance: number = Math.min(y, height - y)
    if (distance >= edge) return 0
    const speed: number = 3 + 16 * (1 - distance / edge)
    // Stop automatically once the first/last valid destination is reached.
    if (y < edge) return Math.min(0, Math.max(-speed, this.starts[0] * PITCH + 1 - offset - y))
    return Math.max(0, Math.min(speed, this.starts[this.count] * PITCH - offset - y - 1))
  }
}
