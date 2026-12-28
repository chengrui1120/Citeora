import { LayoutMetrics } from '../utils/LayoutMetrics'
import { Note } from '../model/Note'
import { DBHelper } from '../model/DBHelper'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'AddNoteDialog'

@Component
export struct AddNoteDialog {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @Prop articleId: number = 0
  @Prop editingNote: Note | null = null
  @Prop @Watch('cancel') cancelRequest: number = 0
  @Prop @Watch('saveNote') saveRequest: number = 0
  @State busy: boolean = false
  private closed: boolean = false
  @State noteContent: string = ''
  onSave: () => void = () => {}
  onCancel: () => void = () => {}

  aboutToAppear(): void {
    this.closed = false
    if (this.editingNote !== null) {
      this.noteContent = this.editingNote.content
    }
  }

  aboutToDisappear(): void {
    this.closed = true
  }

  private async cancel(): Promise<void> {
    if (this.busy || this.closed) return
    const owner = this.articleId
    if (this.noteContent !== (this.editingNote?.content ?? '')) {
      this.busy = true
      try {
        const result = await this.getUIContext().getPromptAction().showDialog({
          message: $r('app.string.metadata_discard'),
          buttons: [{ text: $r('app.string.btn_cancel'), color: this.fontPrimary },
            { text: $r('app.string.metadata_discard_action'), color: this.brandPrimary }]
        })
        if (result.index !== 1) return
      } catch (_cancelled) {
        return
      } finally {
        if (!this.closed) this.busy = false
      }
    }
    if (!this.closed && owner === this.articleId) this.onCancel()
  }

  build() {
    Column() {
      Row() {
        Text(this.editingNote !== null ? $r('app.string.dialog_edit_note_title') : $r('app.string.dialog_add_note_title'))
          .fontSize(this.ui.title)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
        Stack() {
          Column()
            .width(this.ui.control)
            .height(this.ui.control)
            .borderRadius(this.ui.control / 2)
            .backgroundColor(this.hoverOverlay)
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(14)
            .fontColor([this.fontTertiary])
        }
        .onClick(() => {
          this.cancel()
        })
      }
      .width('100%')
      .margin({ bottom: 12 })

      TextArea({ text: this.noteContent, placeholder: $r('app.string.ph_enter_note') })
        .fontSize(this.ui.secondary)
        .width('100%')
        .layoutWeight(1)
        .onChange((value: string) => {
          this.noteContent = value
        })
        .margin({ bottom: 12 })

      Row() {
        Button($r('app.string.btn_cancel'))
          .fontSize(this.ui.secondary)
          .height(this.ui.control)
          .backgroundColor(this.buttonSecondaryBg)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
          .onClick(() => {
            this.cancel()
          })
        Blank().width(12)
        Button($r('app.string.btn_save'))
          .fontSize(this.ui.secondary)
          .height(this.ui.control)
          .backgroundColor(this.brandPrimary)
          .fontColor(this.fontOnBrand)
          .layoutWeight(1)
          .enabled(this.noteContent.trim().length > 0)
          .onClick(() => {
            this.saveNote()
          })
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding(this.ui.gutter)
    .enabled(!this.busy)
  }

  private async saveNote(): Promise<void> {
    if (this.busy || this.closed || this.noteContent.trim().length === 0) return
    const owner = this.articleId
    if (owner <= 0 || (this.editingNote && this.editingNote.articleId !== owner)) return
    this.busy = true
    try {
      if (this.editingNote !== null) {
        const updated: Note = new Note()
        updated.id = this.editingNote.id
        updated.articleId = this.editingNote.articleId
        updated.content = this.noteContent
        updated.dateAdded = this.editingNote.dateAdded
        updated.dateModified = Date.now()
        await DBHelper.updateNote(updated, [], this.editingNote.content)
      } else {
        if (await DBHelper.insertNote(owner, this.noteContent) <= 0) throw new Error('No note id returned')
      }
      if (!this.closed && owner === this.articleId) this.onSave()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `saveNote failed: ${(e as Error).message}`)
      try {
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.citation_save_failed') })
      } catch (_closed) {
        hilog.warn(DOMAIN, TAG, 'Note save failure could not be displayed')
      }
    } finally {
      if (!this.closed) this.busy = false
    }
  }
}
