export class Attachment {
  id: string = ''
  itemId: number = 0
  fileName: string = 'original.pdf'
  relativePath: string = ''
  fileSize: number = 0
  mimeType: string = 'application/pdf'
  isPrimary: boolean = true
  createdTime: number = 0
  /** Locally verified bytes for a promoted or collision-renamed primary. */
  promotionDigest?: string

  clone(): Attachment {
    const copy: Attachment = new Attachment()
    copy.id = this.id
    copy.itemId = this.itemId
    copy.fileName = this.fileName
    copy.relativePath = this.relativePath
    copy.fileSize = this.fileSize
    copy.mimeType = this.mimeType
    copy.isPrimary = this.isPrimary
    copy.createdTime = this.createdTime
    copy.promotionDigest = this.promotionDigest
    return copy
  }
}
