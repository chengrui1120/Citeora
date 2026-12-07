import { ReadStatus } from './ReadStatus'

@Observed
export class LiteratureItem {
  id: number = 0
  itemType: string = 'journalArticle'
  title: string = ''
  author: string = ''
  year: number = 0
  publication: string = ''
  doi: string = ''
  keywords: string = ''
  summary: string = ''
  volume: string = ''
  issue: string = ''
  pages: string = ''
  publisher: string = ''
  conference: string = ''
  link: string = ''
  readStatus: ReadStatus = ReadStatus.Unread
  isStarred: boolean = false
  dateAdded: number = 0
  dateModified: number = 0
  /** 0 means active; otherwise the timestamp when the item entered the virtual trash. */
  deletedAt: number = 0
  // Deprecated: kept for backward compatibility during migration
  filePath: string = ''
  fileType: string = 'pdf'
  /** Whether this item has at least one primary attachment (PDF). Persisted in DB. */
  hasPrimaryAttachment: boolean = false

  clone(): LiteratureItem {
    const copy: LiteratureItem = new LiteratureItem()
    copy.id = this.id
    copy.itemType = this.itemType
    copy.title = this.title
    copy.author = this.author
    copy.year = this.year
    copy.publication = this.publication
    copy.doi = this.doi
    copy.keywords = this.keywords
    copy.summary = this.summary
    copy.volume = this.volume
    copy.issue = this.issue
    copy.pages = this.pages
    copy.publisher = this.publisher
    copy.conference = this.conference
    copy.link = this.link
    copy.readStatus = this.readStatus
    copy.isStarred = this.isStarred
    copy.dateAdded = this.dateAdded
    copy.dateModified = this.dateModified
    copy.deletedAt = this.deletedAt
    copy.filePath = this.filePath
    copy.fileType = this.fileType
    copy.hasPrimaryAttachment = this.hasPrimaryAttachment
    return copy
  }
}

// Backward compatibility alias
export { LiteratureItem as LocalArticle }
