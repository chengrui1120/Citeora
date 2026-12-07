export class Note {
  id: number = 0
  articleId: number = 0
  /** 'item' (attached to a literature record) | 'standalone' (free note) */
  type: string = 'item'
  content: string = ''
  dateAdded: number = 0
  dateModified: number = 0

  clone(): Note {
    const copy: Note = new Note()
    copy.id = this.id
    copy.articleId = this.articleId
    copy.type = this.type
    copy.content = this.content
    copy.dateAdded = this.dateAdded
    copy.dateModified = this.dateModified
    return copy
  }
}
