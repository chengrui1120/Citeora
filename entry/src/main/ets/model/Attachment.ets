export class Attachment {
  id: string = ''
  itemId: number = 0
  fileName: string = 'original.pdf'
  relativePath: string = ''
  fileSize: number = 0
  mimeType: string = 'application/pdf'
  isPrimary: boolean = true
  createdTime: number = 0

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
    return copy
  }
}
