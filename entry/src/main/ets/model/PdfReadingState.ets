export class PdfReadingState {
  id: number = 0
  articleId: number = 0
  currentPage: number = 0
  totalPages: number = 0
  lastReadTime: number = 0
  zoomScale: number = 1.0
  viewMode: string = 'continuous'
  fitMode: string = 'width'

  clone(): PdfReadingState {
    const copy: PdfReadingState = new PdfReadingState()
    copy.id = this.id
    copy.articleId = this.articleId
    copy.currentPage = this.currentPage
    copy.totalPages = this.totalPages
    copy.lastReadTime = this.lastReadTime
    copy.zoomScale = this.zoomScale
    copy.viewMode = this.viewMode
    copy.fitMode = this.fitMode
    return copy
  }

  getProgressPercent(): number {
    if (this.totalPages <= 0) {
      return 0
    }
    return Math.round((this.currentPage / this.totalPages) * 100)
  }
}
