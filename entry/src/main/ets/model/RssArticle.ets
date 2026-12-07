@Observed
export class RssArticle {
  id: number = 0
  feedId: number = 0
  title: string = ''
  author: string = ''
  publishDate: string = ''
  publication: string = ''
  summary: string = ''
  doi: string = ''
  keywords: string = ''
  link: string = ''
  pdfLink: string = ''
  guid: string = ''
  contentFingerprint: string = ''
  isRead: boolean = false
  dateAdded: number = 0

  static of(feedId: number, title: string, author: string, publishDate: string, link: string, guid: string): RssArticle {
    const article: RssArticle = new RssArticle()
    article.feedId = feedId
    article.title = title
    article.author = author
    article.publishDate = publishDate
    article.link = link
    article.guid = guid
    return article
  }

  clone(): RssArticle {
    const copy: RssArticle = new RssArticle()
    copy.id = this.id
    copy.feedId = this.feedId
    copy.title = this.title
    copy.author = this.author
    copy.publishDate = this.publishDate
    copy.publication = this.publication
    copy.summary = this.summary
    copy.doi = this.doi
    copy.keywords = this.keywords
    copy.link = this.link
    copy.pdfLink = this.pdfLink
    copy.guid = this.guid
    copy.contentFingerprint = this.contentFingerprint
    copy.isRead = this.isRead
    copy.dateAdded = this.dateAdded
    return copy
  }
}
