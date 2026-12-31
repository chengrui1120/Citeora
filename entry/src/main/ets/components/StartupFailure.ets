@Component
export struct StartupFailure {
  @Prop title: Resource = $r('app.string.startup_library_failed')

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Image($r('app.media.startIcon')).width(56).height(56).borderRadius(13)
          .accessibilityLevel('no')
        Text(this.title)
          .fontSize(20).fontWeight(FontWeight.Medium).fontColor($r('app.color.font_primary'))
          .textAlign(TextAlign.Center)
        Text($r('app.string.startup_retry_hint'))
          .fontSize(15).fontColor($r('app.color.font_secondary')).textAlign(TextAlign.Center)
        Button($r('app.string.btn_retry'), { type: ButtonType.Normal })
          .padding({ left: 32, right: 32, top: 10, bottom: 10 })
          .constraintSize({ minHeight: 44 }).borderRadius(12)
          .fontSize(16).fontColor($r('app.color.font_on_brand')).backgroundColor($r('app.color.brand_fill'))
          .onClick((): void => { this.getUIContext().getHostContext()?.eventHub.emit('citeora.retryStartup') })
      }
      .width('100%').constraintSize({ maxWidth: 460 }).padding(24)
    }
    .width('100%').height('100%').align(Alignment.Center)
    .backgroundColor($r('app.color.page_background'))
  }
}
