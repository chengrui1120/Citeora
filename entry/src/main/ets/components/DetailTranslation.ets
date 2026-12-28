import { pasteboard } from '@kit.BasicServicesKit'
import { TranslateManager } from '../services/translate/TranslateManager'
import { translateLangName, TranslateServiceDef } from '../services/translate/TranslateTypes'
import { I18nUtil } from '../utils/I18nUtil'
import { LayoutMetrics } from '../utils/LayoutMetrics'
import { MarkdownLite } from '../utils/MarkdownLite'
import { PreferencesUtil } from '../utils/PreferencesUtil'

// Each field owns a request. Changing layout moves the result without
// translating again, and closing one field never cancels the other.
@Observed
export class FieldTranslation {
  private static next: number = 0
  request: number = 0
  phase: string = ''
  service: string = ''
  private requested: string = ''
  result: string = ''
  error: string = ''
  raw: string = ''
  from: string = ''
  to: string = ''

  close(): void {
    this.request = 0
    this.phase = ''
    this.raw = ''
    this.result = ''
    this.error = ''
  }

  retry(): void {
    if (this.phase !== 'error' && this.phase !== 'done') return
    // A failed chain retries the original choice. On success the selector
    // follows the provider that actually supplied the displayed text.
    this.run(this.raw, this.phase === 'error' ? this.requested : this.service, true)
  }

  async run(raw: string, service: string = PreferencesUtil.getTranslateService(), force: boolean = false): Promise<void> {
    if (!AppStorage.get<boolean>('translateEnabled') || !raw.trim()) {
      this.close()
      return
    }
    const request = ++FieldTranslation.next
    const revision = AppStorage.get<number>('translationRevision') ?? 0
    this.request = request
    this.raw = raw
    this.requested = service
    this.service = service
    this.phase = 'loading'
    this.result = ''
    this.error = ''
    this.from = PreferencesUtil.getTranslateSourceLang()
    this.to = PreferencesUtil.getTranslateTargetLang()
    const current = (): boolean => this.request === request && this.phase === 'loading' &&
      (AppStorage.get<boolean>('translateEnabled') ?? false) &&
      revision === (AppStorage.get<number>('translationRevision') ?? 0)
    try {
      const text = await TranslateManager.translate(raw, {
        service: service, sourceLang: this.from, targetLang: this.to, force: force,
        isCurrent: current,
        onService: (id: string) => {
          if (!current()) return
          this.service = id
          this.result = ''
        },
        onPartial: (part: string) => {
          if (current()) this.result = part
        }
      })
      if (!current()) return
      this.result = text
      this.phase = 'done'
    } catch (error) {
      if (!current()) return
      this.result = ''
      this.error = (error as Error).message
      this.phase = 'error'
    }
  }
}

@Component
export struct DetailTranslationAction {
  @StorageProp('layoutMetrics') @Watch('onWindowClassChanged') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('translationRevision') @Watch('reset') revision: number = 0
  @StorageProp('themeFontAccent') accent: string = ''
  @Prop @Watch('reset') identity: string = ''
  @Prop @Watch('reset') source: string = ''
  @Prop summary: boolean = false
  @ObjectLink session: FieldTranslation
  @ObjectLink sibling: FieldTranslation
  private zh: boolean = PreferencesUtil.isAppLanguageZh()

  private reset(): void {
    this.session.close()
  }

  aboutToDisappear(): void {
    this.reset()
  }

  private onWindowClassChanged(): void {
    if (this.ui.compactWindow && this.session.request < this.sibling.request) this.reset()
  }

  private toggle(): void {
    if (this.session.phase) {
      this.reset()
      return
    }
    if (this.ui.compactWindow) this.sibling.close()
    this.session.run(this.source)
  }

  build() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 4 }) {
        SymbolGlyph($r('sys.symbol.translate')).fontSize(15).fontColor([this.accent])
        Text(this.session.phase ? (this.zh ? '收起译文' : 'Hide') : (this.zh ? '翻译' : 'Translate'))
          .fontColor(this.accent).fontSize(this.ui.caption)
      }
    }
    .height(this.ui.control).backgroundColor(Color.Transparent).borderRadius(8)
    .padding({ left: 6, right: 6 }).enabled(this.source.trim().length > 0)
    .accessibilityText(this.session.phase ? (this.zh ? '收起译文' : 'Hide translation') :
      I18nUtil.getString(this.getUIContext().getHostContext() as Context,
        this.summary ? $r('app.string.translate_action_summary').id : $r('app.string.translate_action_title').id))
    .onClick(() => this.toggle())
  }
}

@Component
export struct DetailTranslationPanel {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('themeFontPrimary') primary: string = ''
  @StorageProp('themeFontSecondary') secondary: string = ''
  @StorageProp('themeFontTertiary') tertiary: string = ''
  @StorageProp('themeFontAccent') accent: string = ''
  @StorageProp('themeAccentBackgroundLight') tint: string = ''
  @StorageProp('themeBrandPrimary') brand: string = ''
  @StorageProp('themeFontOnBrand') onBrand: string = ''
  @StorageProp('themeCardBackground') card: string = ''
  @StorageProp('themeDividerColor') line: string = ''
  @StorageProp('themeFontError') danger: string = ''
  @ObjectLink session: FieldTranslation
  @Prop sheet: boolean = false
  @Prop heading: string = ''
  @Prop browser: boolean = false
  onDismiss: () => void = () => {}
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  private services: TranslateServiceDef[] = TranslateManager.getAllServices()
  private choices: SelectOption[] = []

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext() as Context
    this.choices = this.services.map((service: TranslateServiceDef): SelectOption => ({
      value: I18nUtil.getStringByName(context, service.nameKey) || service.id
    }))
  }

  private index(): number {
    return this.services.findIndex((service: TranslateServiceDef) => service.id === this.session.service)
  }

  private async copy(): Promise<void> {
    const request = this.session.request
    if (this.session.phase !== 'done' || !this.session.result) return
    let message = $r('app.string.translate_result_copied')
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(
        pasteboard.MIMETYPE_TEXT_PLAIN, this.session.result))
    } catch (_) {
      message = $r('app.string.msg_copy_failed')
    }
    if (this.session.request !== request) return
    try {
      this.getUIContext().getPromptAction().showToast({
        message: I18nUtil.getString(this.getUIContext().getHostContext() as Context, message.id)
      })
    } catch (_) {
      // The originating pane may have been removed.
    }
  }

  @Builder
  private header() {
    Row({ space: 7 }) {
      SymbolGlyph($r('sys.symbol.translate')).fontSize(18).fontColor([this.accent])
      Text(this.browser ? $r('app.string.translate_result_title') : this.heading)
        .fontSize(this.ui.title).fontWeight(FontWeight.Medium).fontColor(this.primary).layoutWeight(1)
      Button('×', { type: ButtonType.Circle }).width(this.ui.control).height(this.ui.control)
        .padding(0).fontSize(21).fontColor(this.secondary).backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.btn_close'))
        .onClick(() => {
          this.session.close()
          this.onDismiss()
        })
    }.width('100%')
  }

  @Builder
  private content() {
    Column({ space: 8 }) {
      if (this.browser && this.heading) {
        Text(this.heading).width('100%').fontSize(this.ui.caption).fontColor(this.secondary)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      Row({ space: 6 }) {
        Text((this.sheet ? translateLangName(this.session.from, this.zh) + ' → ' : '') +
          translateLangName(this.session.to, this.zh))
          .fontColor(this.accent).fontSize(this.ui.caption).layoutWeight(1)
        Select(this.choices).selected(this.index())
          .menuAlign(this.ui.selectAlignment).avoidance(this.ui.selectAvoidance)
          .value(this.index() >= 0 ? this.choices[this.index()].value : this.session.service)
          .font({ size: this.ui.caption }).fontColor(this.primary)
          .backgroundColor(this.sheet ? this.tint : this.card)
          .constraintSize({ minHeight: this.ui.control, maxWidth: '53%' }).borderRadius(8)
          .onSelect((index: number) => {
            if (index < 0 || index >= this.services.length || !this.session.phase) return
            const service = this.services[index].id
            if (service !== this.session.service) this.session.run(this.session.raw, service)
          })
      }.width('100%')
      if (this.session.phase === 'loading') {
        Row({ space: 8 }) {
          LoadingProgress().height(18).width(18).color(this.accent)
          Text($r('app.string.translate_result_translating')).fontSize(this.ui.caption).fontColor(this.secondary)
        }
        if (this.session.result) {
          Text(this.session.result).width('100%').fontSize(this.ui.body).fontColor(this.primary)
        }
      } else if (this.session.phase === 'error') {
        Text($r('app.string.translate_result_failed')).fontSize(this.ui.body).fontColor(this.danger)
        Text(this.session.error).fontSize(this.ui.caption).fontColor(this.secondary)
      } else if (this.session.phase === 'done') {
        // MarkdownLite keys its blocks by position. A new request must also
        // replace an old document with the same number and kind of blocks.
        ForEach([this.session.request], (_key: number) => {
          MarkdownLite({
            content: this.session.result, fontPrimary: this.primary, fontSecondary: this.secondary,
            fontTertiary: this.tertiary, brandPrimary: this.accent, codeBackground: this.card, dividerColor: this.line
          })
        }, (key: number) => key.toString())
      }
      if (this.session.phase === 'done' || this.session.phase === 'error') {
        Row({ space: 6 }) {
          Button(this.session.phase === 'error' ? $r('app.string.translate_result_retry') :
            (this.zh ? '重新翻译' : 'Retranslate'))
            .height(this.ui.control).fontSize(this.ui.caption).padding({ left: 5, right: 5 })
            .fontColor(this.accent).backgroundColor(this.sheet ? this.tint : Color.Transparent)
            .layoutWeight(1).onClick(() => this.session.retry())
          if (this.session.phase === 'done') {
            Button(this.sheet ? (this.zh ? '复制译文' : 'Copy') : $r('app.string.translate_result_copy'))
              .height(this.ui.control).fontSize(this.ui.caption).padding({ left: 5, right: 5 })
              .backgroundColor(this.sheet ? this.brand : Color.Transparent)
              .fontColor(this.sheet ? this.onBrand : this.accent).layoutWeight(1).onClick(() => this.copy())
          }
        }.width('100%')
      }
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  build() {
    Column({ space: 5 }) {
      if (this.sheet) {
        this.header()
        Scroll() {
          this.content()
        }.width('100%').scrollBar(BarState.Auto).align(Alignment.Top)
          .constraintSize({ maxHeight: this.browser ? '60%' : '40%' })
      } else {
        this.content()
      }
    }
    .width('100%').padding(this.sheet ? this.ui.gutter : 10)
    .backgroundColor(this.sheet ? this.card : this.tint)
    .borderRadius(this.sheet ? 16 : 10)
    .border({ width: { top: this.sheet ? 1 : 0 }, color: this.line })
  }
}
