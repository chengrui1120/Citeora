import { LayoutMetrics } from '../utils/LayoutMetrics'
import { pasteboard } from '@kit.BasicServicesKit'
import { DBHelper } from '../model/DBHelper'
import { LiteratureItem } from '../model/LiteratureItem'
import { I18nUtil } from '../utils/I18nUtil'

@Component
export struct BibKeyField {
  @Prop @Watch('onItem') item: LiteratureItem = new LiteratureItem()
  @Prop exportMode: boolean = false
  @Prop enabledActions: boolean = true
  onSaved: (updated: LiteratureItem) => void = () => {}
  onEdit: (active: boolean) => void = () => {}
  onDraft: (value: string) => void = () => {}
  @StorageLink('layoutMetrics') ui: LayoutMetrics = AppStorage.get<LayoutMetrics>('layoutMetrics') ?? new LayoutMetrics()
  @StorageLink('themeFontPrimary') ink: string = ''
  @StorageLink('themeFontSecondary') muted: string = ''
  @StorageLink('themeFontAccent') accent: string = ''
  @StorageLink('themeFontError') error: string = ''
  @StorageLink('themeInputBackground') input: string = ''
  @StorageLink('themeAccentBackground') tint: string = ''
  @StorageLink('themeFontOnBrand') onBrand: string = ''
  @StorageLink('themeBrandPrimary') brand: string = ''
  @State editing: boolean = false
  @State busy: boolean = false
  @State draft: string = ''
  @State issue: ResourceStr = ''
  @State suggestion: string = ''
  private original: string = ''
  private activeId: number = 0

  private onItem(): void {
    if (this.editing && this.activeId !== this.item.id) this.finish()
  }

  private startEdit(): void {
    if (this.busy || !this.enabledActions || this.item.id <= 0) return
    this.activeId = this.item.id
    this.original = this.item.bibKey
    this.draft = this.original
    this.issue = ''
    this.suggestion = ''
    this.editing = true
    this.onEdit(true)
  }

  private finish(): void {
    this.editing = false
    this.busy = false
    this.onEdit(false)
  }

  private async commit(auto: boolean): Promise<void> {
    if (this.busy || !this.editing || this.item.id !== this.activeId) return
    const value: string = auto ? '' : this.draft.trim()
    if (!auto && !LiteratureItem.validBibKey(value)) {
      this.issue = $r('app.string.bibkey_invalid')
      return
    }
    this.busy = true
    const id: number = this.activeId
    try {
      const updated: LiteratureItem = await DBHelper.saveBibKey(id, value, this.original)
      if (this.item.id === id) {
        this.finish()
        this.onSaved(updated)
      }
    } catch (err) {
      if (this.item.id !== id) return
      this.busy = false
      const reason: string = (err as Error).message
      this.suggestion = reason.startsWith('duplicate:') ? reason.slice(10) : ''
      this.issue = this.suggestion ? $r('app.string.bibkey_duplicate') : $r('app.string.bibkey_error')
    }
  }

  private async copyKey(latex: boolean): Promise<void> {
    const key: string = this.item.bibKey
    if (!key) return
    let result: Resource = $r('app.string.msg_copied_to_clipboard')
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(
        pasteboard.MIMETYPE_TEXT_PLAIN, latex ? '\\cite{' + key + '}' : key))
    } catch (_) {
      result = $r('app.string.msg_copy_failed')
    }
    try {
      this.getUIContext().getPromptAction().showToast({
        message: I18nUtil.getString(this.getUIContext().getHostContext() as Context, result.id)
      })
    } catch (_) {
      // The originating panel may have closed before the pasteboard resolved.
    }
  }

  @Builder
  Tool(icon: Resource, label: Resource, action: () => void) {
    Button({ type: ButtonType.Circle }) {
      Image(icon).width(17).height(17).fillColor(this.muted).draggable(false)
    }
    .width(this.ui.control).height(this.ui.control).backgroundColor(Color.Transparent).padding(0)
    .accessibilityText(label).bindTips(label).onClick(action)
  }

  build() {
    Column({ space: 6 }) {
      if (!this.editing && this.exportMode) {
        Row() {
          Text(this.item.bibKey || '—').fontSize(this.ui.body).fontFamily('monospace').fontColor(this.ink)
            .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
            .wordBreak(WordBreak.BREAK_ALL).bindTips(this.item.bibKey)
            .onClick(() => this.startEdit())
          this.Tool($r('app.media.bib_edit'), $r('app.string.bibkey_edit'), () => this.startEdit())
        }
        .enabled(this.enabledActions).width('100%').padding({ left: 10 })
        .border({ width: 1, color: this.accent, radius: 9 })
        Row({ space: 4 }) {
          if (this.item.bibKeyLocked) {
            SymbolGlyph($r('sys.symbol.lock')).fontSize(this.ui.secondary).fontColor([this.accent])
          }
          Text(this.item.bibKeyLocked ? $r('app.string.export_ui_manual') : $r('app.string.export_ui_generated'))
            .fontSize(this.ui.secondary).fontColor(this.muted).layoutWeight(1)
          this.Tool($r('app.media.bib_copy'), $r('app.string.bibkey_copy'), () => this.copyKey(false))
          Button('\\cite').fontSize(this.ui.secondary).fontColor(this.accent).backgroundColor(Color.Transparent)
            .height(this.ui.control).padding({ left: 5, right: 5 }).accessibilityText($r('app.string.bibkey_latex'))
            .onClick(() => this.copyKey(true))
        }.width('100%').enabled(this.enabledActions)
      } else if (!this.editing) {
        Row() {
          Text('BibKey').fontSize(this.ui.caption).fontColor(this.muted).backgroundColor(this.input)
            .height(this.ui.control).padding({ left: 8, right: 8 })
          if (this.item.bibKeyLocked) {
            SymbolGlyph($r('sys.symbol.lock')).fontSize(this.ui.caption).fontColor([this.accent])
              .margin({ left: 6 }).accessibilityText($r('app.string.bibkey_locked'))
          }
          Text(this.item.bibKey || '—').fontSize(this.ui.body).fontFamily('monospace').fontColor(this.ink)
            .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ left: 8 }).bindTips(this.item.bibKey).onClick(() => this.startEdit())
          this.Tool($r('app.media.bib_edit'), $r('app.string.bibkey_edit'), () => this.startEdit())
          this.Tool($r('app.media.bib_copy'), $r('app.string.bibkey_copy'), () => this.copyKey(false))
          Button('\\cite').fontSize(this.ui.caption).fontColor(this.accent).backgroundColor(Color.Transparent)
            .height(this.ui.control).padding({ left: 4, right: 8 }).accessibilityText($r('app.string.bibkey_latex'))
            .onClick(() => this.copyKey(true))
        }
        .enabled(this.enabledActions).width('100%').border({ width: 1, color: this.tint, radius: 10 }).clip(true)
      } else {
        TextInput({ text: this.draft, placeholder: 'BibKey' })
          .width('100%').height(this.ui.control).fontColor(this.ink).backgroundColor(this.input)
          .fontFamily('monospace').fontSize(this.ui.body).borderRadius(10)
          .border({ width: 1, color: this.issue ? this.error : this.accent })
          .onChange((text: string) => {
            this.draft = text
            this.onDraft(text)
            this.suggestion = ''
            this.issue = ''
          })
          .onSubmit(() => this.commit(false))
        if (this.issue) {
          Text(this.issue).fontSize(this.ui.caption).fontColor(this.error).width('100%')
        }
        if (this.suggestion) {
          Row({ space: 6 }) {
            Text(this.suggestion).fontFamily('monospace').fontSize(this.ui.secondary).fontColor(this.ink).layoutWeight(1)
            Button($r('app.string.bibkey_use')).fontSize(this.ui.secondary).height(this.ui.control).fontColor(this.accent)
          .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.secondary })
              .backgroundColor(this.tint).onClick(() => {
                this.draft = this.suggestion
                this.onDraft(this.draft)
                this.suggestion = ''
                this.issue = ''
              })
          }.width('100%')
        }
        Text($r('app.string.bibkey_reset_warn')).fontSize(this.ui.caption).fontColor(this.muted).width('100%')
        Button($r('app.string.bibkey_auto')).fontSize(this.ui.body).height(this.ui.control).fontColor(this.accent)
          .backgroundColor(this.tint).width('100%').onClick(() => this.commit(true))
        Row({ space: 8 }) {
          Button($r('app.string.btn_cancel')).fontSize(this.ui.body).height(this.ui.control).fontColor(this.ink)
            .backgroundColor(this.input).layoutWeight(1).onClick(() => this.finish())
          Button($r('app.string.bibkey_save')).fontSize(this.ui.body).height(this.ui.control).fontColor(this.onBrand)
            .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.body })
            .backgroundColor(this.brand).layoutWeight(1.6).onClick(() => this.commit(false))
        }.width('100%')
      }
    }
    .width('100%').enabled(!this.busy)
  }
}
