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
  bibKey: string = ''
  bibKeyLocked: boolean = false
  keywords: string = ''
  summary: string = ''
  volume: string = ''
  issue: string = ''
  pages: string = ''
  publisher: string = ''
  conference: string = ''
  place: string = ''
  edition: string = ''
  accessDate: string = ''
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

  // Normalize recognized labels from old free-text editors without converting
  // unknown imported kinds, or treating an unqualified degree as a PhD.
  static canonicalType(value: string): string {
    if (!value) return ''
    switch (value.trim().toLowerCase().replace(/[\s_-]+/g, '')) {
      case 'article': case 'articlejournal': case 'journalarticle': case 'journal':
      case '期刊': case '期刊论文': case 'j': return 'journalArticle'
      case 'conferencepaper': case 'paperconference': case 'conference': case 'inproceedings':
      case '会议论文': case 'c': return 'conferencePaper'
      case 'book': case '专著': case '图书': case 'm': return 'book'
      case 'booksection': case 'chapter': case 'incollection': case 'inbook':
      case 'bookchapter': case '图书章节': case '书籍章节': return 'bookChapter'
      case 'phdthesis': case '博士论文': case '博士学位论文': case 'thesis': return 'thesis'
      case 'mastersthesis': case 'masterthesis': case "master'sthesis":
      case '硕士论文': case '硕士学位论文': return 'mastersthesis'
      case '学位论文': case 'unclassifiedthesis': case 'dissertation': case 'd': return 'unclassifiedThesis'
      case 'report': case 'techreport': case '研究报告': case '报告': case '技术报告': case 'r': return 'report'
      case 'patent': case '专利': case 'p': return 'patent'
      case 'standard': case '标准': case 's': return 'standard'
      case 'webpage': case '网页': case 'eb/ol': return 'webpage'
      case 'dataset': case '数据集': case 'ds': return 'dataset'
      case 'software': case '软件': case 'cp': return 'software'
      case 'preprint': case '预印本': return 'preprint'
      case 'online': case '在线资源': return 'online'
      case 'misc': case '其他文献': return 'misc'
      default: return value.trim()
    }
  }

  static validBibKey(key: string): boolean {
    return typeof key === 'string' && /^[A-Za-z0-9_:.+\/-]{1,128}$/.test(key) && /[A-Za-z0-9]/.test(key)
  }

  clone(): LiteratureItem {
    const copy: LiteratureItem = new LiteratureItem()
    copy.id = this.id
    copy.itemType = this.itemType
    copy.title = this.title
    copy.author = this.author
    copy.year = this.year
    copy.publication = this.publication
    copy.doi = this.doi
    copy.bibKey = this.bibKey
    copy.bibKeyLocked = this.bibKeyLocked
    copy.keywords = this.keywords
    copy.summary = this.summary
    copy.volume = this.volume
    copy.issue = this.issue
    copy.pages = this.pages
    copy.publisher = this.publisher
    copy.conference = this.conference
    copy.place = this.place
    copy.edition = this.edition
    copy.accessDate = this.accessDate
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
