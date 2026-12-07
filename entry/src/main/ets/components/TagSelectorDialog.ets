import { Tag } from '../model/Tag'
import { DBHelper } from '../model/DBHelper'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'TagSelectorDialog'

@Component
export struct TagSelectorDialog {
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeAccentBackground') accentBackground: string = ''
  @StorageLink('themeAccentBackgroundLight') accentBackgroundLight: string = ''
  @Prop articleTags: Array<Tag> = []
  @State allTags: Array<Tag> = []
  @State searchText: string = ''
  @State newTagName: string = ''
  onClose: () => void = () => {}
  onAddTag: (tagId: number) => void = () => {}
  onRemoveTag: (tagId: number) => void = () => {}
  onCreateTag: (name: string) => void = () => {}

  aboutToAppear(): void {
    this.loadAllTags()
  }

  build() {
    Column() {
      Row() {
        Text($r('app.string.dialog_tag_management_title'))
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
          this.onClose()
        })
      }
      .width('100%')
      .margin({ bottom: 16 })

      if (this.articleTags.length > 0) {
        Text($r('app.string.label_current_tags'))
          .fontSize(12)
          .fontColor(this.fontTertiary)
          .width('100%')
          .margin({ bottom: 6 })
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
          ForEach(this.articleTags, (tag: Tag) => {
            Row() {
              Text(tag.name)
                .fontSize(12)
                .fontColor(this.fontAccent)
              SymbolGlyph($r('sys.symbol.xmark'))
                .fontSize(12)
                .fontColor([this.fontAccent])
                .margin({ left: 2 })
            }
            .backgroundColor(this.accentBackground)
            .borderRadius(12)
            .padding({ left: 8, right: 6, top: 4, bottom: 4 })
            .margin({ right: 6, bottom: 6 })
            .onClick(() => {
              this.onRemoveTag(tag.id)
            })
          }, (tag: Tag) => tag.id.toString())
        }
        .width('100%')
        .margin({ bottom: 12 })
      }

      TextInput({ placeholder: $r('app.string.ph_search_or_new_tag'), text: this.searchText })
        .fontSize(13)
        .width('100%')
        .onChange((value: string) => {
          this.searchText = value
        })
        .margin({ bottom: 8 })

      Scroll() {
        Column() {
          ForEach(this.getFilteredTags(), (tag: Tag) => {
            Row() {
              Text(tag.name)
                .fontSize(13)
          .fontColor(this.fontPrimary)
                .layoutWeight(1)
              SymbolGlyph($r('sys.symbol.plus'))
                .fontSize(14)
                .fontColor([this.fontAccent])
            }
            .width('100%')
            .height(36)
            .padding({ left: 8, right: 8 })
            .borderRadius(6)
            .onClick(() => {
              this.onAddTag(tag.id)
            })
          }, (tag: Tag) => tag.id.toString())

          if (this.searchText.length > 0 && !this.exactTagExists(this.searchText)) {
            Row() {
              Row() {
                Text($r('app.string.tag_new_tag_prefix'))
                  .fontSize(13)
                  .fontColor(this.fontAccent)
                Text(this.searchText)
                  .fontSize(13)
                  .fontColor(this.fontAccent)
                Text($r('app.string.tag_new_tag_suffix'))
                  .fontSize(13)
                  .fontColor(this.fontAccent)
              }
              .layoutWeight(1)
              SymbolGlyph($r('sys.symbol.plus_circle'))
                .fontSize(16)
                .fontColor([this.fontAccent])
            }
            .width('100%')
            .height(36)
            .padding({ left: 8, right: 8 })
            .borderRadius(6)
            .backgroundColor(this.accentBackgroundLight)
            .onClick(() => {
              this.onCreateTag(this.searchText)
            })
          }
        }
      }
      .layoutWeight(1)
      .width('100%')
    }
    .width('100%')
    .height(320)
    .padding(20)
  }

  private getFilteredTags(): Array<Tag> {
    const currentIds: Set<number> = new Set()
    for (let i: number = 0; i < this.articleTags.length; i++) {
      currentIds.add(this.articleTags[i].id)
    }
    const result: Array<Tag> = []
    for (let i: number = 0; i < this.allTags.length; i++) {
      if (!currentIds.has(this.allTags[i].id)) {
        if (this.searchText.length === 0 || this.allTags[i].name.indexOf(this.searchText) >= 0) {
          result.push(this.allTags[i])
        }
      }
    }
    return result
  }

  private exactTagExists(name: string): boolean {
    for (let i: number = 0; i < this.allTags.length; i++) {
      if (this.allTags[i].name === name) {
        return true
      }
    }
    return false
  }

  private async loadAllTags(): Promise<void> {
    try {
      this.allTags = await DBHelper.queryAllTags()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadAllTags failed: ${(e as Error).message}`)
    }
  }
}
