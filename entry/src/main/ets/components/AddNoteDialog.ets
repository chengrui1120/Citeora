import { Note } from '../model/Note'
import { DBHelper } from '../model/DBHelper'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'AddNoteDialog'

@Component
export struct AddNoteDialog {
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @Prop articleId: number = 0
  @Prop editingNote: Note | null = null
  @State noteContent: string = ''
  onSave: () => void = () => {}
  onCancel: () => void = () => {}

  aboutToAppear(): void {
    if (this.editingNote !== null) {
      this.noteContent = this.editingNote.content
    }
  }

  build() {
    Column() {
      Row() {
        Text(this.editingNote !== null ? $r('app.string.dialog_edit_note_title') : $r('app.string.dialog_add_note_title'))
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
        Stack() {
          Column()
            .width(28)
            .height(28)
            .borderRadius(14)
            .backgroundColor(this.hoverOverlay)
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(14)
            .fontColor([this.fontTertiary])
        }
        .onClick(() => {
          this.onCancel()
        })
      }
      .width('100%')
      .margin({ bottom: 12 })

      TextArea({ text: this.noteContent, placeholder: $r('app.string.ph_enter_note') })
        .fontSize(13)
        .width('100%')
        .height(150)
        .onChange((value: string) => {
          this.noteContent = value
        })
        .margin({ bottom: 12 })

      Row() {
        Button($r('app.string.btn_cancel'))
          .fontSize(13)
          .height(36)
           .backgroundColor(this.buttonSecondaryBg)
           .fontColor(this.fontPrimary)
          .layoutWeight(1)
          .onClick(() => {
            this.onCancel()
          })
        Blank().width(12)
        Button($r('app.string.btn_save'))
          .fontSize(13)
          .height(36)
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
    .padding(20)
  }

  private async saveNote(): Promise<void> {
    try {
      if (this.editingNote !== null) {
        const updated: Note = new Note()
        updated.id = this.editingNote.id
        updated.articleId = this.editingNote.articleId
        updated.content = this.noteContent
        updated.dateAdded = this.editingNote.dateAdded
        updated.dateModified = Date.now()
        await DBHelper.updateNote(updated)
      } else {
        await DBHelper.insertNote(this.articleId, this.noteContent)
      }
      this.onSave()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `saveNote failed: ${(e as Error).message}`)
    }
  }
}
