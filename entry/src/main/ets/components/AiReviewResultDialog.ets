import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { MarkdownLite } from '../utils/MarkdownLite'
import { pasteboard } from '@kit.BasicServicesKit'

/** Shows the generated literature review with copy support. */
@CustomDialog
export struct AiReviewResultDialog {
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @Link reviewText: string
  @Link reviewHeading: string

  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themePageBackground') pageBackground: string = ''

  controller: CustomDialogController = new CustomDialogController({
    builder: AiReviewResultDialog()
  })

  private copyAll(): void {
    const data: pasteboard.PasteData =
      pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.reviewText)
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      try {
        this.getUIContext().getPromptAction().showToast({ message: '综述已复制到剪贴板' })
      } catch (_e) {
      }
    }).catch(() => {
      try {
        this.getUIContext().getPromptAction().showToast({ message: '复制失败' })
      } catch (_e2) {
      }
    })
  }

  build() {
    Stack() {
      Row().width('100%').height('100%').onClick(() => { this.controller?.close() })
      this.dialogContent()
    }.width('100%').height('100%')
      .padding({ left: this.fold.left, right: this.fold.right, top: this.fold.top, bottom: this.fold.bottom })
  }

  @Builder
  private dialogContent() {
    Column() {
      Row() {
        Column() {
          Text('📚 文献综述')
            .fontSize(this.ui.title)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.fontPrimary)
          if (this.reviewHeading.length > 0) {
            Text(this.reviewHeading)
              .fontSize(this.ui.caption)
              .fontColor(this.fontTertiary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 2 })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Row() {
          Text('✕')
            .fontSize(this.ui.secondary)
            .fontColor(this.fontSecondary)
        }
        .width(28)
        .height(28)
        .borderRadius(14)
        .backgroundColor(this.componentBackground)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.controller.close()
        })
      }
      .width('100%')
      .padding({ left: 16, right: 12, top: 12, bottom: 12 })
      .backgroundColor(this.cardBackground)
      .alignItems(VerticalAlign.Center)

      Divider().color(this.dividerColor)

      Scroll() {
        Column() {
          MarkdownLite({
            content: this.reviewText,
            fontPrimary: this.fontPrimary,
            fontSecondary: this.fontSecondary,
            fontTertiary: this.fontTertiary,
            brandPrimary: this.brandPrimary
          })
        }
        .width('100%')
        .padding({ left: 18, right: 18, top: 14, bottom: 14 })
        .alignItems(HorizontalAlign.Start)
      }
      .layoutWeight(1)
      .width('100%')
      .backgroundColor(this.pageBackground)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.None)
      .align(Alignment.Top)

      Row() {
        Text('已保存为独立笔记，可在笔记中继续编辑')
          .fontSize(this.ui.caption)
          .fontColor(this.fontTertiary)
          .layoutWeight(1)
        Text('⧉ 复制全文')
          .fontSize(this.ui.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor('#667eea')
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .borderRadius(6)
          .backgroundColor(this.cardBackground)
          .border({ width: 1.5, color: '#667eea' })
          .onClick(() => {
            this.copyAll()
          })
        Text('关闭')
          .fontSize(this.ui.caption)
          .fontColor(this.fontSecondary)
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .borderRadius(6)
          .backgroundColor(this.cardBackground)
          .border({ width: 1.5, color: this.dividerColor })
          .margin({ left: 8 })
          .onClick(() => {
            this.controller.close()
          })
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 10, bottom: 12 })
      .backgroundColor(this.cardBackground)
      .border({ width: { top: 1 }, color: this.dividerColor })
      .alignItems(VerticalAlign.Center)
    }
    .width(this.ui.compactWindow ? '94%' : '90%')
    .constraintSize({ maxWidth: 820 })
    .height('86%')
    .backgroundColor(this.pageBackground)
    .borderRadius(14)
    .clip(true)
  }
}
