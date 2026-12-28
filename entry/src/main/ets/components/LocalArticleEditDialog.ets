import { LayoutMetrics } from '../utils/LayoutMetrics'
import { PublicationTypes } from '../model/PublicationTypes'
import { PublicationPicker } from './PublicationPicker'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { DoiChange, MetadataDraft } from '../model/MetadataDraft'
import { DoiService } from '../services/DoiService'
import { I18nUtil } from '../utils/I18nUtil'

@Component
export struct LocalArticleEditDialog {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @Link @Watch('validateOwner') draft: MetadataDraft
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  private owner: MetadataDraft | null = null
  private reviewDoi: string = ''
  @State chooseType: boolean = false
  @State changes: DoiChange[] = []
  @State checked: string[] = []
  @State extra: boolean = false
  @State editing: string = ''
  @StorageProp('themeComponentBackground') paper: string = ''
  @StorageProp('themeFontAccent') blue: string = ''
  @StorageProp('themeRowSelected') tint: string = ''
  @Prop @Watch('cancel') cancelRequest: number = 0
  @Prop @Watch('saveArticle') saveRequest: number = 0
  private request: number = 0
  @State confirming: boolean = false
  @State isDoiLoading: boolean = false
  @State doiError: ResourceStr = ''

  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeFontError') fontError: string = ''

  onSaved: (id: number) => void = () => {}
  onCancel: () => void = () => {}

  aboutToAppear(): void {
    this.owner = this.draft
  }

  private validateOwner(): void {
    if (this.owner === this.draft) return
    this.owner = this.draft
    this.editing = ''
    this.extra = false
    this.request++
    this.isDoiLoading = false
    this.doiError = ''
    this.changes = []
    this.chooseType = false
  }

  aboutToDisappear(): void {
    this.request++
  }

  build() {
    Stack() {
      this.form()
      if (this.chooseType) {
        PublicationPicker({
          current: this.draft.values['itemType'],
          onSelect: (type: string) => { this.draft.set('itemType', type); this.chooseType = false },
          onClose: () => { this.chooseType = false }
        })
      }
      if (this.changes.length) {
        this.comparison()
      }
    }.width('100%').height('100%')
  }

  @Builder
  private comparison() {
    Column({ space: 10 }) {
      Row() {
        Text(this.zh ? '核对 DOI 信息' : 'Review DOI metadata').fontColor(this.fontPrimary)
          .fontSize(this.ui.title).fontWeight(FontWeight.Bold).layoutWeight(1)
        Button(this.checked.length === this.changes.length ? (this.zh ? '全不选' : 'None') :
          (this.zh ? '全选' : 'All')).fontColor(this.blue).fontSize(this.ui.secondary)
          .height(this.ui.control).backgroundColor(Color.Transparent)
          .onClick(() => {
            this.checked = this.checked.length === this.changes.length ? [] :
              this.changes.map((change: DoiChange) => change.key)
          })
      }.width('100%')
      Text(this.zh ? '仅应用勾选的字段，保存后生效。' : 'Only checked fields will change when saved.')
        .fontSize(this.ui.caption).fontColor(this.fontSecondary).width('100%')
      Scroll() {
        Column({ space: 10 }) {
          ForEach(this.changes, (row: DoiChange) => {
            Column({ space: 5 }) {
              Row() {
                Text(PublicationTypes.fieldLabel(this.draft.values['itemType'], row.key, this.zh))
                  .fontWeight(FontWeight.Medium).fontColor(this.fontPrimary).fontSize(this.ui.body).layoutWeight(1)
                Checkbox().select(this.checked.includes(row.key)).selectedColor(this.brandPrimary)
                  .accessibilityText(PublicationTypes.fieldLabel(this.draft.values['itemType'], row.key, this.zh))
                  .onChange((value: boolean) => {
                    if (value && !this.checked.includes(row.key)) this.checked = this.checked.concat([row.key])
                    if (!value) this.checked = this.checked.filter((k: string) => k !== row.key)
                  })
              }.width('100%').height(this.ui.control)
              Text((this.zh ? '当前　' : 'Current   ') + (row.key === 'itemType' ?
                PublicationTypes.label(row.before, this.zh) : row.before || '—'))
                .fontSize(this.ui.secondary).fontColor(this.fontSecondary).width('100%')
              Text('DOI　' + (row.key === 'itemType' ? PublicationTypes.label(row.after, this.zh) : row.after))
                .fontColor(this.blue).fontSize(this.ui.secondary).width('100%')
            }.padding({ left: 10, right: 10, bottom: 11 }).width('100%').borderRadius(10)
            .backgroundColor(this.checked.includes(row.key) ? this.tint : this.buttonSecondaryBg)
          }, (row: DoiChange) => row.key)
        }.width('100%')
      }.layoutWeight(1).align(Alignment.Top)
      Row({ space: 8 }) {
        Button($r('app.string.btn_cancel')).height(this.ui.control).layoutWeight(1).fontSize(this.ui.secondary)
          .backgroundColor(this.buttonSecondaryBg).fontColor(this.fontPrimary).onClick(() => { this.changes = [] })
        Button((this.zh ? '应用 ' : 'Apply ') + this.checked.length).enabled(this.checked.length > 0)
          .fontColor(this.fontOnBrand).backgroundColor(this.brandPrimary).fontSize(this.ui.secondary)
          .layoutWeight(1.3).height(this.ui.control)
          .onClick(() => {
            if (!this.draft.applyDoi(this.reviewDoi, this.changes, this.checked)) {
              this.doiError = this.zh ? '文献信息已更改，请重新核对。' : 'Metadata changed. Review again.'
            }
            this.changes = []
          })
      }.width('100%')
    }.width('100%').height('100%').padding(this.ui.gutter).backgroundColor(this.paper)
  }

  @Builder
  private form() {
    Column() {
      Row() {
        Text($r('app.string.dialog_edit_literature_title'))
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          .fontSize(this.ui.title)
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
        }.width(this.ui.control).height(this.ui.control).focusable(true)
        .accessibilityText($r('app.string.btn_close'))
        .onClick(() => {
          this.cancel()
        })
      }
      .width('100%')
      .margin({ bottom: 16 })

      Scroll() {
        Column() {
          Row() {
            TextInput({ placeholder: $r('app.string.ph_enter_doi'), text: this.draft.values['doi'] })
              .fontSize(this.ui.secondary)
              .layoutWeight(1)
              .onChange((value: string) => {
                this.draft.set('doi', value)
                this.doiError = ''
              })
            Button($r('app.string.btn_doi_import'))
              .fontSize(this.ui.caption)
              .height(this.ui.control)
              .backgroundColor(this.brandPrimary)
              .fontColor(this.fontOnBrand)
              .margin({ left: 8 })
              .enabled(!this.isDoiLoading && this.draft.values['doi'].length > 0)
              .onClick(() => {
                this.fetchDoiMetadata()
              })
          }
          .width('100%')
          .margin({ bottom: 4 })

          if (this.doiError) {
            Text(this.doiError)
              .fontSize(this.ui.caption)
              .fontColor(this.fontError)
              .width('100%')
              .margin({ bottom: 8 })
          }

          if (this.isDoiLoading) {
            Row() {
              LoadingProgress()
                .width(16)
                .height(16)
                .color(this.brandPrimary)
              Text($r('app.string.msg_fetching_metadata'))
                .fontSize(this.ui.caption)
                .fontColor(this.fontSecondary)
                .margin({ left: 6 })
            }
            .width('100%')
            .margin({ bottom: 8 })
          }
          Button(PublicationTypes.label(this.draft.values['itemType'], this.zh) + ' ﹀')
            .fontColor(this.blue).backgroundColor(this.tint).fontSize(this.ui.body).borderRadius(9)
            .width('100%').height(this.ui.control).margin({ bottom: 12 })
            .enabled(!this.isDoiLoading).onClick(() => { this.chooseType = true })
          this.editField($r('app.string.label_title'), 'title')
          this.editField(PublicationTypes.fieldLabel(this.draft.values['itemType'], 'author', this.zh), 'author')
          this.editField($r('app.string.label_year'), 'year')
          ForEach(PublicationTypes.fields(this.draft.values['itemType'], this.draft.values, this.extra, this.editing),
            (key: string) => {
              this.editField(PublicationTypes.fieldLabel(this.draft.values['itemType'], key, this.zh), key)
            }, (key: string) => this.draft.base.id + ':' + this.draft.values['itemType'] + ':' + key)
          Button(this.extra ? $r('app.string.hide_empty_fields') : $r('app.string.show_empty_fields'))
            .fontSize(this.ui.secondary).backgroundColor(Color.Transparent).fontColor(this.blue)
            .height(this.ui.control).onClick(() => { this.extra = !this.extra })

          Text($r('app.string.label_abstract'))
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
            .width('100%')
            .margin({ bottom: 4 })
          TextArea({ text: this.draft.values['summary'] })
            .fontSize(this.ui.secondary)
            .width('100%')
            .height(80)
            .onChange((value: string) => {
              this.draft.set('summary', value)
            })
            .margin({ bottom: 12 })
        }
      }
      .layoutWeight(1)

      if (this.draft.error) {
        Text(this.draft.message()).maxLines(2).bindTips(this.draft.message()).fontColor(this.fontError).fontSize(this.ui.caption)
          .width('100%').margin({ top: 6 })
      }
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
        Button(this.draft.saving ? $r('app.string.metadata_saving') :
          this.draft.error ? $r('app.string.metadata_retry') : $r('app.string.btn_save'))
          .enabled(!this.isDoiLoading)
          .labelStyle({ maxLines: 2, minFontSize: 11, maxFontSize: this.ui.secondary })
          .fontSize(this.ui.secondary)
          .height(this.ui.control)
          .backgroundColor(this.brandPrimary)
          .fontColor(this.fontOnBrand)
          .layoutWeight(1)
          .onClick(() => {
            this.saveArticle()
          })
      }
      .width('100%')
      .margin({ top: 12 })
    }
    .width('100%')
    .enabled(!this.draft.saving && !this.confirming && !this.chooseType && !this.changes.length)
    .height('100%')
    .padding(this.ui.gutter)
  }

  @Builder
  editField(label: ResourceStr, key: string) {
    Text(label).fontSize(this.ui.caption).fontColor(this.fontTertiary).width('100%')
      .margin({ bottom: 4 })
    TextInput({ text: this.draft.values[key] })
      .fontSize(this.ui.body).fontColor(this.fontPrimary).width('100%').height(this.ui.control)
      .borderRadius(8).accessibilityText(typeof label === 'string' ? label :
        I18nUtil.getString(this.getUIContext().getHostContext() as Context, label.id)).margin({ bottom: 12 })
      .onFocus(() => { this.editing = key })
      .onBlur(() => { if (this.editing === key) this.editing = '' })
      .onChange((value: string) => { this.draft.set(key, value) })
  }

  private async fetchDoiMetadata(): Promise<void> {
    if (this.isDoiLoading || this.draft.saving) return
    const request = ++this.request
    const editor = this.draft
    const initial = editor.values
    this.isDoiLoading = true
    this.doiError = ''
    try {
      const fetched = await DoiService.fetchMetadataByDoi(initial['doi'].trim())
      if (request !== this.request || editor !== this.draft || editor.values['doi'] !== initial['doi']) return
      if (fetched) {
        this.reviewDoi = initial['doi']
        this.changes = editor.mergeDoi(fetched, initial)
        this.checked = this.changes.filter((row: DoiChange) => !row.before).map((row: DoiChange) => row.key)
        if (!this.changes.length) this.doiError = this.zh ? '没有可更新的字段' : 'No fields to update'
      } else this.doiError = $r('app.string.err_doi_not_found')
    } catch (e) {
      if (request !== this.request || editor !== this.draft || editor.values['doi'] !== initial['doi']) return
      this.doiError = I18nUtil.format(this.getUIContext().getHostContext() as Context,
        $r('app.string.err_fetch_metadata_detail').id, (e as Error).message)
    } finally {
      if (request === this.request) this.isDoiLoading = false
    }
  }

  private async confirm(discard: boolean): Promise<boolean> {
    this.confirming = true
    try {
      const result = await this.getUIContext().getPromptAction().showDialog({
        message: discard ? $r('app.string.metadata_discard') : $r('app.string.metadata_overwrite'),
        buttons: [{ text: $r('app.string.btn_cancel'), color: this.fontSecondary },
          { text: discard ? $r('app.string.metadata_discard_action') : $r('app.string.metadata_keep'),
            color: this.fontError }]
      })
      return result.index === 1
    } catch (_) {
      return false
    } finally {
      this.confirming = false
    }
  }

  private async cancel(): Promise<void> {
    const editor = this.draft
    if (editor.saving || this.confirming) return
    if (this.chooseType) {
      this.chooseType = false
      return
    }
    if (this.changes.length) {
      this.changes = []
      return
    }
    if (editor.dirty && !await this.confirm(true)) return
    if (this.draft !== editor || editor.saving) return
    this.request++
    editor.discard()
    editor.manual = false
    this.onCancel()
  }

  private async saveArticle(): Promise<void> {
    const editor = this.draft
    if (editor.saving || this.confirming || this.isDoiLoading || this.changes.length || this.chooseType) return
    const conflict = editor.error === 'metadata_conflict'
    if (conflict && !await this.confirm(false)) return
    if (editor !== this.draft) return
    const done = this.onSaved
    if (await editor.save(() => {}, conflict)) {
      editor.manual = false
      done(editor.base.id)
    }
  }
}
