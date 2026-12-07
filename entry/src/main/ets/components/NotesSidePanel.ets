import { Note } from '../model/Note'
import { DBHelper } from '../model/DBHelper'
import { MarkdownLite } from '../utils/MarkdownLite'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'NotesSidePanel'
const AUTOSAVE_DELAY_MS: number = 2000

/**
 * Right-sidebar note editor bound to the currently selected literature.
 * ONE note document per article: clicking a paper auto-loads (and lazily
 * creates) its single note; editing is a single view — rendered Markdown
 * when idle, raw text while focused — with debounced auto-save.
 * Legacy multiple notes for one article are merged into the newest one.
 */
@Component
export struct NotesSidePanel {
  @Prop @Watch('onArticleChanged') currentArticleId: number = 0
  @Prop currentArticleTitle: string = ''

  @State note: Note = new Note()
  @State hasNote: boolean = false
  @State editing: boolean = false
  @State editText: string = ''
  @State loadedArticleId: number = -1
  private saveTimerId: number = -1
  private pendingDirty: boolean = false

  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  codeBackground: string = '#F1F3F5'

  aboutToAppear(): void {
    this.loadFor(this.currentArticleId)
  }

  private onArticleChanged(): void {
    this.loadFor(this.currentArticleId)
  }

  aboutToDisappear(): void {
    this.flushSave()
  }

  private loadFor(articleId: number): Promise<void> {
    this.flushSave()
    this.editing = false
    this.editText = ''
    this.loadedArticleId = articleId
    if (articleId <= 0) {
      this.hasNote = false
      this.note = new Note()
      return Promise.resolve()
    }
    return DBHelper.queryNotesByArticleId(articleId).then((rows: Array<Note>): void => {
      if (this.loadedArticleId !== articleId) return
      if (rows.length === 0) {
        this.hasNote = false
        this.note = new Note()
        return
      }
      if (rows.length > 1) {
        // Legacy fragments: merge everything into the newest note once.
        let merged: string = rows[0].content
        for (let i: number = 1; i < rows.length; i++) {
          if (rows[i].content.trim().length > 0) {
            merged = merged + '\n\n' + rows[i].content
          }
          DBHelper.deleteNote(rows[i].id).catch((): void => {
          })
        }
        rows[0].content = merged
        DBHelper.updateNote(rows[0]).catch((): void => {
        })
      }
      this.note = rows[0]
      this.hasNote = true
    }).catch((e: Error): void => {
      hilog.error(DOMAIN, TAG, `loadFor failed: ${e.message}`)
      this.hasNote = false
    })
  }

  private startEditing(): void {
    this.editing = true
    this.editText = this.note.content
  }

  private onEditText(value: string): void {
    this.editText = value
    this.pendingDirty = true
    if (this.saveTimerId !== -1) clearTimeout(this.saveTimerId)
    this.saveTimerId = setTimeout((): void => {
      this.saveTimerId = -1
      this.flushSave()
    }, AUTOSAVE_DELAY_MS)
  }

  /** Persist pending edits immediately (debounce expiry, blur, tab switch). */
  private flushSave(): void {
    if (this.saveTimerId !== -1) {
      clearTimeout(this.saveTimerId)
      this.saveTimerId = -1
    }
    if (!this.pendingDirty) return
    this.pendingDirty = false
    this.saveNow()
  }

  private saveNow(): void {
    const articleId: number = this.loadedArticleId
    if (articleId <= 0) return
    const content: string = this.editText
    if (this.hasNote) {
      this.note.content = content
      DBHelper.updateNote(this.note).catch((e: Error): void => {
        hilog.error(DOMAIN, TAG, `saveNow update failed: ${e.message}`)
      })
    } else {
      DBHelper.insertNote(articleId, content, 0, 0, 'item').then((id: number): void => {
        if (id > 0) {
          this.note = new Note()
          this.note.id = id
          this.note.articleId = articleId
          this.note.type = 'item'
          this.note.content = content
          this.note.dateModified = Date.now()
          this.hasNote = true
        }
      }).catch((e: Error): void => {
        hilog.error(DOMAIN, TAG, `saveNow insert failed: ${e.message}`)
      })
    }
  }

  private finishEditing(): void {
    this.flushSave()
    this.editing = false
  }

  private deleteNoteDoc(): void {
    if (this.saveTimerId !== -1) {
      clearTimeout(this.saveTimerId)
      this.saveTimerId = -1
    }
    this.pendingDirty = false
    if (this.hasNote) {
      DBHelper.deleteNote(this.note.id).catch((e: Error): void => {
        hilog.error(DOMAIN, TAG, `deleteNoteDoc failed: ${e.message}`)
      })
    }
    this.hasNote = false
    this.note = new Note()
    this.editing = false
    this.editText = ''
  }

  build() {
    Column() {
      // Source literature header
      Row({ space: 6 }) {
        Text('📖')
          .fontSize(12)
        Text(this.currentArticleId > 0 ? this.currentArticleTitle : $r('app.string.notes_select_article'))
          .fontSize(12)
          .fontColor(this.fontSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (this.hasNote && this.currentArticleId > 0) {
          SymbolGlyph($r('sys.symbol.trash'))
            .fontSize(15)
            .fontColor([this.fontError])
            .onClick(() => {
              this.deleteNoteDoc()
            })
        }
      }
      .width('100%')
      .padding({ left: 12, right: 12, top: 10, bottom: 8 })

      Divider().color(this.dividerColor)

      if (this.currentArticleId <= 0) {
        Column() {
          Text($r('app.string.notes_select_article'))
            .fontSize(12)
            .fontColor(this.fontTertiary)
            .margin({ top: 28 })
        }
        .width('100%')
      } else if (this.editing) {
        Column({ space: 6 }) {
          TextArea({ text: this.editText })
            .fontSize(13)
            .width('100%')
            .layoutWeight(1)
            .borderRadius(8)
            .backgroundColor(this.buttonSecondaryBg)
            .onChange((value: string) => {
              this.onEditText(value)
            })
          Row({ space: 8 }) {
            Text($r('app.string.notes_autosave_hint'))
              .fontSize(10)
              .fontColor(this.fontTertiary)
              .layoutWeight(1)
            Button($r('app.string.notes_done'), { buttonStyle: ButtonStyleMode.NORMAL })
              .fontSize(12)
              .height(28)
              .fontColor(Color.White)
              .backgroundColor(this.brandPrimary)
              .onClick(() => {
                this.finishEditing()
              })
          }
          .width('100%')
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
      } else {
        // Single-view live rendering: tap anywhere to edit this one document
        Scroll() {
          Column() {
            if (!this.hasNote || this.note.content.trim().length === 0) {
              Text($r('app.string.notes_empty'))
                .fontSize(12)
                .fontColor(this.fontTertiary)
                .margin({ top: 20 })
                .width('100%')
            } else {
              MarkdownLite({
                content: this.note.content,
                fontPrimary: this.fontPrimary,
                fontSecondary: this.fontSecondary,
                fontTertiary: this.fontTertiary,
                brandPrimary: this.brandPrimary,
                codeBackground: this.codeBackground,
                dividerColor: this.dividerColor
              })
            }
            // Tap target below the content as well
            Blank().height(60)
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .onClick(() => {
          this.startEditing()
        })
      }
    }
    .width('100%')
    .height('100%')
  }
}
