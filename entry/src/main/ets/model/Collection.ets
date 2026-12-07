export class Collection {
  id: number = 0
  name: string = ''
  parentId: number = 0
  sortOrder: number = 0
  dateAdded: number = 0

  clone(): Collection {
    const copy: Collection = new Collection()
    copy.id = this.id
    copy.name = this.name
    copy.parentId = this.parentId
    copy.sortOrder = this.sortOrder
    copy.dateAdded = this.dateAdded
    return copy
  }
}
