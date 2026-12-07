export class Website {
  id: number = 0
  name: string = ''
  url: string = ''
  iconUrl: string = ''
  sortOrder: number = 0
  dateAdded: number = 0
  isBuiltin: boolean = false

  clone(): Website {
    const copy: Website = new Website()
    copy.id = this.id
    copy.name = this.name
    copy.url = this.url
    copy.iconUrl = this.iconUrl
    copy.sortOrder = this.sortOrder
    copy.dateAdded = this.dateAdded
    copy.isBuiltin = this.isBuiltin
    return copy
  }
}
