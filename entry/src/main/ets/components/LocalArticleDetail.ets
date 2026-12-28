import { LayoutMetrics } from '../utils/LayoutMetrics'
import { KeyCode } from '@kit.InputKit'
import { LiteratureItem } from '../model/LiteratureItem'
import { Attachment } from '../model/Attachment'
import { Tag } from '../model/Tag'
import { Note } from '../model/Note'
import { PublicationPicker } from './PublicationPicker'
import { PublicationTypes } from '../model/PublicationTypes'
import { MetadataDraft } from '../model/MetadataDraft'
import { DBHelper } from '../model/DBHelper'
import { LocalArticleEditDialog } from './LocalArticleEditDialog'
import { BibKeyField } from './BibKeyField'
import { TagSelectorDialog } from './TagSelectorDialog'
import { AddNoteDialog } from './AddNoteDialog'
import { DetailTranslationAction, DetailTranslationPanel, FieldTranslation } from './DetailTranslation'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { I18nUtil } from '../utils/I18nUtil'

const DOMAIN: number = 0xA000
const TAG: string = 'LocalArticleDetail'

@Component
export struct LocalArticleDetail {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @Prop @Watch('onArticleSnapshot') article: LiteratureItem = new LiteratureItem()
  @StorageLink('localDataVersion') @Watch('onDataChanged') localDataVersion: number = 0
  @Prop @Watch('onArticleChanged') selectedArticleId: number = 0
  @StorageLink('pdfStoreReadyVersion') @Watch('onDataChanged') pdfStoreReadyVersion: number = 0
  @State articleTags: Array<Tag> = []
  @State articleNotes: Array<Note> = []
  @State @Watch('publishEditor') showEditDialog: boolean = false
  onExport: (item: LiteratureItem) => void = () => {}
  onAttachVersion: (id: number) => void = () => {}
  onRestoreVersion: (current: Attachment, history: Attachment) => void = () => {}
  @State pdfVersions: string[] = []
  @State pendingVersions: string[] = []
  onDownloadVersion: (id: number, digest: string) => void = () => {}
  @State @Watch('publishEditor') showTagDialog: boolean = false
  private requestTagClose?: () => void
  private tagsController: CustomDialogController = new CustomDialogController({
    builder: TagSelectorDialog({
      articleId: this.article.id,
      dateAdded: this.article.dateAdded,
      title: this.article.title,
      onSaved: (id: number) => {
        if (this.article.id === id) this.loadTagsAndNotes()
        this.onArticleUpdated(id)
      },
      registerClose: (close: () => void) => { this.requestTagClose = close },
      onClose: () => {
        this.requestTagClose = undefined
        this.showTagDialog = false
      }
    }),
    onWillDismiss: (action: DismissDialogAction): void => {
      if (this.requestTagClose) this.requestTagClose()
      else action.dismiss()
    },
    customStyle: true,
    alignment: DialogAlignment.Center
  })
  @State @Watch('publishEditor') showNoteDialog: boolean = false
  @StorageProp('detailBackRequest') @Watch('backEditor') backRequest: number = 0
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  @State @Watch('publishEditor') chooseType: boolean = false
  @State editorCancel: number = 0
  @State editorSave: number = 0
  @State editingNote: Note | null = null
  @State notesExpanded: boolean = false
  @State primaryAttachment: Attachment | null = null
  @State attachments: Attachment[] = []
  @State draft: MetadataDraft = new MetadataDraft(new LiteratureItem())
  @State activeSection: number = 0
  @State focused: string = ''
  @State showEmptyFields: boolean = false
  @StorageLink('themeFontSuccess') fontSuccess: string = ''
  onCollapse: () => void = () => {}
  onAllNotes: () => void = () => {}
  @StorageProp('metadataSaveRequest') @Watch('saveInline') saveRequest: number = 0
  private saveTimer: number = -1

  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontDisabled') fontDisabled: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeAccentBackground') accentBackground: string = ''
  @StorageLink('themeAccentBackgroundLight') accentBackgroundLight: string = ''
  @StorageLink('themeTransparent') transparent: string = ''
  // US5 toggle (change 4, SC-010): mirrors AppStorage('translateEnabled').
  // When the user switches translation off in the config dialog, the title /
  // summary "译" buttons stop rendering instantly (SC-011).
  @StorageLink('translateEnabled') translateEnabled: boolean = false

  onOpenLink: (url: string, title: string) => void = () => {}
  onArticleUpdated: (articleId?: number) => void = () => {}
  private detailLoadToken: number = 0
  private notesRevision: number = 0
  @State titleTranslation: FieldTranslation = new FieldTranslation()
  @State summaryTranslation: FieldTranslation = new FieldTranslation()

  aboutToAppear(): void {
    this.bindArticle()
    this.publishEditor()
    this.loadTagsAndNotes()
  }

  aboutToDisappear(): void {
    if (this.showTagDialog) this.tagsController.close()
    AppStorage.setOrCreate<boolean>('detailEditorOpen', false)
    this.detailLoadToken++
    this.leaveDraft()
  }

  private publishEditor(): void {
    AppStorage.setOrCreate<boolean>('detailEditorOpen', this.chooseType || this.showNoteDialog || this.showEditDialog || this.showTagDialog)
  }

  private backEditor(): void {
    if (this.chooseType) {
      this.chooseType = false
      return
    }
    if (this.showTagDialog) {
      if (this.requestTagClose) {
        this.requestTagClose()
        return
      }
      this.tagsController?.close()
      this.showTagDialog = false
    }
    else if (this.showNoteDialog || this.showEditDialog) this.editorCancel++
  }

  private editorKey(event: KeyEvent): boolean {
    if (event.type !== KeyType.Down || !(this.chooseType || this.showNoteDialog || this.showEditDialog || this.showTagDialog)) return false
    if (event.keyCode === KeyCode.KEYCODE_ESCAPE) {
      this.backEditor()
      return true
    }
    if (event.keyCode !== KeyCode.KEYCODE_S || !event.getModifierKeyState?.(['Ctrl']) ||
      event.getModifierKeyState?.(['Shift']) || event.getModifierKeyState?.(['Alt'])) return false
    if (!this.chooseType && !this.showTagDialog) this.editorSave++
    return true
  }

  private stopTimer(): void {
    if (this.saveTimer !== -1) {
      clearTimeout(this.saveTimer)
      this.saveTimer = -1
    }
  }

  private leaveDraft(): void {
    this.stopTimer()
    const leaving = this.draft
    if (leaving.dirty && !leaving.manual && !leaving.error && !leaving.saving) {
      leaving.flush(this.onArticleUpdated)
    }
    this.focused = ''
  }

  private bindArticle(authoritative: boolean = false): void {
    if (this.article.id !== this.selectedArticleId || this.article.id <= 0) {
      this.leaveDraft()
      this.draft = new MetadataDraft(new LiteratureItem())
      this.showEditDialog = false
      return
    }
    if (this.article.id !== this.draft.base.id || this.article.dateAdded !== this.draft.base.dateAdded) {
      this.leaveDraft()
      this.draft = MetadataDraft.open(this.article)
    } else {
      this.draft.refresh(this.article, authoritative)
    }
    this.showEditDialog = this.draft.manual
  }

  private onArticleSnapshot(): void {
    // The parent sequences its reads. A verified cloud replacement can have
    // an older clock than a local copy, even when it is the latest DB row.
    this.bindArticle(true)
    this.loadTagsAndNotes()
  }

  private onDataChanged(): void {
    this.loadTagsAndNotes()
  }

  private change(field: string, value: string): void {
    if (this.draft.base.id !== this.selectedArticleId || this.draft.manual) return
    this.draft.set(field, value)
    this.stopTimer()
    const editor = this.draft
    this.saveTimer = setTimeout(() => {
      this.saveTimer = -1
      if (editor === this.draft) this.saveInline()
    }, 800)
  }

  private saveInline(): void {
    this.stopTimer()
    if (!this.draft.manual && this.draft.dirty && !this.draft.error) this.draft.flush(this.onArticleUpdated)
  }

  private async retry(discard: boolean = false): Promise<void> {
    const editor = this.draft
    if (editor.saving) return
    const overwrite = editor.error === 'metadata_conflict'
    if (discard || overwrite) {
      try {
        const result = await this.getUIContext().getPromptAction().showDialog({
          message: discard ? $r('app.string.metadata_discard') : $r('app.string.metadata_overwrite'),
          buttons: [{ text: $r('app.string.btn_cancel'), color: this.fontSecondary },
            { text: discard ? $r('app.string.metadata_discard_action') : $r('app.string.metadata_keep'),
              color: this.fontError }]
        })
        if (result.index !== 1 || this.draft !== editor || editor.saving) return
      } catch (_) { return }
    }
    if (discard) {
      editor.discard()
      this.onArticleUpdated(editor.base.id)
    } else await editor.save(this.onArticleUpdated, overwrite)
  }

  private async openFullEditor(): Promise<void> {
    const editor = this.draft
    this.stopTimer()
    if (!await editor.flush(this.onArticleUpdated) || editor.dirty) return
    if (editor !== this.draft || editor.base.id !== this.selectedArticleId) return
    editor.manual = true
    this.showEditDialog = true
  }

  private async exportItem(): Promise<void> {
    const editor = this.draft
    this.stopTimer()
    if (!await editor.flush(this.onArticleUpdated) || editor.dirty) return
    if (editor === this.draft && editor.base.id === this.selectedArticleId) this.onExport(editor.base)
  }

  private onArticleChanged(): void {
    this.activeSection = 0
    this.chooseType = false
    if (this.draft) this.bindArticle()
    this.articleNotes = []
    this.articleTags = []
    this.primaryAttachment = null
    this.attachments = []
    this.pdfVersions = []
    this.pendingVersions = []
    this.notesExpanded = false
    if (this.showTagDialog) this.tagsController?.close()
    this.showTagDialog = false
    this.showNoteDialog = false
    this.editingNote = null
    this.loadTagsAndNotes()
  }

  private async loadTagsAndNotes(): Promise<void> {
    const articleId: number = this.article.id
    const token: number = ++this.detailLoadToken
    if (articleId <= 0 || articleId !== this.selectedArticleId) {
      this.articleTags = []
      this.articleNotes = []
      this.primaryAttachment = null
      return
    }
    try {
      const tags: Array<Tag> = await DBHelper.queryTagsByArticleId(articleId)
      const notes: Array<Note> = await DBHelper.queryNotesByArticleId(articleId)
      const files = await DBHelper.queryAttachmentsByItemId(articleId)
      const versions: string[] = files.some((file: Attachment) => file.isPrimary === false) ?
        await DBHelper.pdfVersionLabels(articleId) : []
      const pending: string[] = []
      try {
        for (const info of (await DBHelper.pendingPdfVersions?.(articleId)) ?? []) {
          if (info.digest) pending.push(info.digest)
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'Pending PDF versions unavailable')
      }
      if (token === this.detailLoadToken && this.article.id === articleId && this.selectedArticleId === articleId) {
        this.articleTags = tags
        // Cloud changes may reuse both the note ID and its timestamp.
        this.notesRevision = token
        this.articleNotes = notes
        this.attachments = files
        this.pdfVersions = versions
        this.pendingVersions = pending
        this.primaryAttachment = files.find((file: Attachment) => file.isPrimary) ?? null
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadTagsAndNotes failed: ${(e as Error).message}`)
    }
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      if (this.article.id <= 0 || this.article.id !== this.selectedArticleId ||
        this.article.id !== this.draft.base.id) {
        Text($r('app.string.empty_select_literature')).fontSize(this.ui.body).fontColor(this.fontSecondary)
      } else {
        Column() {
          this.header()
          Scroll() {
            Column() {
              if (this.activeSection === 0) {
                this.fields()
                if (this.article.dateAdded > 0) {
                  this.readOnlyDetailRow($r('app.string.label_date_added'), this.formatTimestamp(this.article.dateAdded))
                }
                if (this.article.dateModified > 0) {
                  this.readOnlyDetailRow($r('app.string.label_date_modified'), this.formatTimestamp(this.article.dateModified))
                }

                Row() {
                  Button($r('app.string.ctx_edit_info'))
                    .fontSize(this.ui.caption)
                    .height(this.ui.control)
                    .backgroundColor(this.inputBackground)
                    .fontColor(this.fontPrimary)
                    .layoutWeight(1)
                    .onClick(() => { this.openFullEditor() })
                  Blank().width(8)
                  Button($r('app.string.ctx_export_citation'))
                    .fontSize(this.ui.caption)
                    .height(this.ui.control)
                    .backgroundColor(this.inputBackground)
                    .fontColor(this.fontPrimary)
                    .layoutWeight(1)
                    .onClick(() => this.exportItem())
                }
                .width('100%')
                .margin({ bottom: 12 })

                Column() {
                  Row() {
                    Text($r('app.string.label_tags'))
                      .fontSize(this.ui.secondary)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.fontPrimary)
                      .layoutWeight(1)
                    Text('+')
                      .fontSize(this.ui.title)
                      .fontColor(this.fontAccent)
                      .bindTips($r('app.string.tip_add_tag'))
                      .onClick(() => { this.openTags() })
                  }
                  .width('100%')
                  .margin({ bottom: 6 })

                  if (this.articleTags.length > 0) {
                    Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
                      ForEach(this.articleTags, (tag: Tag) => {
                        Text() {
                          Span('● ').fontColor(Tag.palette[PreferencesUtil.getLayoutNumber('tagColor.' + tag.id, 0)] ?? this.fontAccent)
                          Span(tag.name)
                        }
                          .fontSize(this.ui.caption)
                          .fontColor(this.fontAccent)
                          .backgroundColor(this.accentBackground)
                          .borderRadius(10)
                          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                          .margin({ right: 4, bottom: 4 })
                      }, (tag: Tag) => tag.id.toString() + ':' + tag.name + ':' + this.notesRevision)
                    }
                  } else {
                    Text($r('app.string.empty_no_tags'))
                      .fontSize(this.ui.caption)
                      .fontColor(this.fontTertiary)
                  }
                }
                .width('100%')
                .margin({ bottom: 16 })
              } else if (this.activeSection === 1) {
                Button($r('app.string.metadata_all_notes')).fontSize(this.ui.body).fontColor(this.fontAccent)
                  .width('100%').height(this.ui.control).backgroundColor(this.inputBackground)
                  .onClick(() => this.onAllNotes()).margin({ bottom: 12 })
                Column() {
                  Row() {
                    Text($r('app.string.label_notes'))
                      .fontSize(this.ui.secondary)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(this.fontPrimary)
                      .layoutWeight(1)
                    Text('+')
                      .fontSize(this.ui.title)
                      .fontColor(this.fontAccent)
                      .bindTips($r('app.string.tip_add_note'))
                      .onClick(() => {
                        if (this.article.id <= 0 || this.selectedArticleId !== this.article.id) return
                        this.editingNote = null
                        this.showNoteDialog = true
                      })
                  }
                  .width('100%')
                  .margin({ bottom: 6 })

                  if (this.articleNotes.length > 0) {
                    Column() {
                      ForEach(this.articleNotes, (note: Note) => {
                        Column() {
                          Text(note.content)
                            .fontSize(this.ui.caption)
                            .fontColor(this.fontPrimary)
                            .maxLines(this.notesExpanded ? 100 : 3)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                            .width('100%')
                          Row() {
                            Text(this.formatTimestamp(note.dateModified))
                              .fontSize(this.ui.caption)
                              .fontColor(this.fontDisabled)
                            Blank()
                             Text($r('app.string.edit_label'))
                              .fontSize(this.ui.caption)
                              .fontColor(this.fontAccent)
                              .margin({ left: 12 })
                              .onClick(() => {
                                this.editNote(note)
                              })
                             Text($r('app.string.btn_delete'))
                              .fontSize(this.ui.caption)
                              .fontColor(this.fontError)
                              .margin({ left: 12 })
                              .onClick(() => {
                                this.confirmDeleteNote(note)
                              })
                          }
                          .width('100%')
                          .margin({ top: 4 })
                        }
                        .width('100%')
                        .padding(8)
                        .backgroundColor(this.cardBackground)
                        .borderRadius(6)
                        .margin({ bottom: 6 })
                      }, (note: Note) => note.id.toString() + ':' + this.notesRevision.toString())
                    }
                  } else {
                    Text($r('app.string.empty_no_notes'))
                      .fontSize(this.ui.caption)
                      .fontColor(this.fontTertiary)
                  }
                }
                .width('100%')
              } else {
                this.files()
              }
            }
            .width('100%').padding({ left: this.ui.gutter, right: this.ui.gutter, top: 10, bottom: 18 })
          }
          .width('100%').layoutWeight(1).align(Alignment.TopStart).scrollBar(BarState.Auto)
          if (this.translateEnabled && this.ui.compactWindow && this.activeSection === 0) {
            if (this.titleTranslation.phase) {
              DetailTranslationPanel({
                session: this.titleTranslation, sheet: true,
                heading: PreferencesUtil.isAppLanguageZh() ? '标题翻译' : 'Title translation'
              })
            } else if (this.summaryTranslation.phase) {
              DetailTranslationPanel({
                session: this.summaryTranslation, sheet: true,
                heading: PreferencesUtil.isAppLanguageZh() ? '摘要翻译' : 'Abstract translation'
              })
            }
          }
        }.width('100%').height('100%').backgroundColor(this.componentBackground)
      }

      if (this.chooseType) {
        PublicationPicker({
          current: this.draft.values['itemType'],
          onSelect: (type: string): void => {
            this.chooseType = false
            this.change('itemType', type)
            this.saveInline()
          },
          onClose: (): void => { this.chooseType = false }
        }).zIndex(12)
      }

      if (this.showEditDialog) {
        Column() {
          LocalArticleEditDialog({
            draft: $draft,
            cancelRequest: this.editorCancel,
            saveRequest: this.editorSave,
            onSaved: (id: number): void => {
              if (id === this.draft.base.id) this.showEditDialog = false
              this.onArticleUpdated(id)
            },
            onCancel: (): void => {
              this.showEditDialog = false
            }
          })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.componentBackground)
        .zIndex(10)
      }


      if (this.showNoteDialog) {
        Column() {
          AddNoteDialog({
            articleId: this.article.id,
            cancelRequest: this.editorCancel,
            saveRequest: this.editorSave,
            editingNote: this.editingNote,
            onSave: (): void => {
              this.showNoteDialog = false
              this.editingNote = null
              this.loadTagsAndNotes()
              this.onArticleUpdated()
            },
            onCancel: (): void => {
              this.showNoteDialog = false
              this.editingNote = null
            }
          })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.componentBackground)
        .zIndex(10)
      }
    }
    .width('100%')
    .height('100%')
    .onKeyEvent((event: KeyEvent) => this.editorKey(event))
  }

  @Builder
  private tab(index: number, label: Resource) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 4 }) {
        Text(label).fontSize(this.ui.body).fontColor(this.activeSection === index ? this.fontAccent : this.fontSecondary)
          .fontWeight(this.activeSection === index ? FontWeight.Bold : FontWeight.Normal)
        if (index > 0) {
          Text((index === 1 ? this.articleNotes.length : this.attachments.length).toString())
            .fontSize(this.ui.caption).fontColor(this.fontSecondary)
        }
      }
    }
    .padding(0).height(this.ui.control).layoutWeight(1).backgroundColor(this.transparent)
    .border({ width: { bottom: this.activeSection === index ? 2 : 0 }, color: this.brandPrimary })
    .accessibilitySelected(this.activeSection === index)
    .onClick(() => {
      this.saveInline()
      this.activeSection = index
    })
  }

  @Builder
  private header() {
    Row({ space: 6 }) {
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(16).fontColor([this.fontPrimary])
      }.width(this.ui.control).height(this.ui.control).padding(0).backgroundColor(this.transparent)
        .accessibilityText($r('app.string.metadata_collapse'))
        .onClick(() => { this.saveInline(); this.onCollapse() })
      Text($r('app.string.label_literature_info')).fontSize(this.ui.title).fontColor(this.fontPrimary)
        .fontWeight(FontWeight.Bold).layoutWeight(1)
      if (this.draft.saving) {
        Text($r('app.string.metadata_saving')).fontSize(this.ui.caption).fontColor(this.fontAccent)
      } else if (this.draft.dirty) {
        Button(this.draft.error ? $r('app.string.metadata_retry') : $r('app.string.btn_save'))
          .height(this.ui.control).fontSize(this.ui.secondary).fontColor(this.fontOnBrand)
          .backgroundColor(this.draft.error ? this.fontError : this.brandPrimary)
          .onClick(() => { this.retry() })
      } else {
        SymbolGlyph($r('sys.symbol.checkmark_circle')).fontSize(14).fontColor([this.fontSuccess])
        Text($r('app.string.metadata_saved')).fontSize(this.ui.caption).fontColor(this.fontSuccess)
      }
    }
    .width('100%').padding({ left: 4, right: this.ui.gutter, top: 5, bottom: 4 })
    if (this.draft.error) {
      Row({ space: 6 }) {
        Text(this.draft.message()).fontSize(this.ui.caption).fontColor(this.fontError).layoutWeight(1)
        Button($r('app.string.metadata_discard_action')).fontSize(this.ui.caption).fontColor(this.fontAccent)
          .height(this.ui.control).backgroundColor(this.transparent).padding(4).onClick(() => { this.retry(true) })
      }.width('100%').padding({ left: this.ui.gutter, right: this.ui.gutter })
    }
    Row() {
      this.tab(0, $r('app.string.metadata_info'))
      this.tab(1, $r('app.string.label_notes'))
      this.tab(2, $r('app.string.metadata_files'))
    }.width('100%')
    Divider().color(this.dividerColor)
  }

  @Builder
  private field(label: ResourceStr, key: string) {
    Column({ space: 4 }) {
      Row() {
        Text(label).fontSize(this.ui.caption).fontColor(this.fontSecondary).layoutWeight(1)
        if (this.translateEnabled && key === 'title') {
          DetailTranslationAction({
            session: this.titleTranslation, sibling: this.summaryTranslation,
            identity: this.draft.base.id + ':' + this.draft.base.dateAdded, source: this.draft.values['title']
          })
        } else if (this.translateEnabled && key === 'summary') {
          DetailTranslationAction({
            session: this.summaryTranslation, sibling: this.titleTranslation, summary: true,
            identity: this.draft.base.id + ':' + this.draft.base.dateAdded, source: this.draft.values['summary']
          })
        }
        if ((key === 'doi' || key === 'link') && this.draft.values[key].trim()) {
          Button($r('app.string.open_label')).fontSize(this.ui.caption).fontColor(this.fontAccent)
            .height(28).backgroundColor(this.transparent)
            .onClick(() => this.openMetadataLink(key, this.draft.values[key].trim()))
        }
      }.width('100%')
      if (key === 'title' || key === 'summary') {
        TextArea({ text: this.draft.values[key] })
          .fontSize(key === 'title' ? this.ui.title : this.ui.body)
          .fontWeight(key === 'title' ? FontWeight.Bold : FontWeight.Normal)
          .fontColor(this.fontPrimary).accessibilityText(typeof label === 'string' ? label :
            I18nUtil.getString(this.getUIContext().getHostContext() as Context, label.id)).copyOption(CopyOptions.LocalDevice)
          .width('100%').constraintSize({ minHeight: key === 'title' ? 64 : 92, maxHeight: key === 'title' ? 150 : 280 })
          .padding(9).borderRadius(8).backgroundColor(this.focused === key ? this.componentBackground : this.inputBackground)
          .border({ width: 1, color: this.focused === key ? this.brandPrimary : this.transparent })
          .onFocus(() => { this.focused = key })
          .onChange((value: string) => this.change(key, value))
          .onBlur(() => { if (this.focused === key) this.focused = ''; this.saveInline() })
        if (this.translateEnabled && !this.ui.compactWindow) {
          if (key === 'title' && this.titleTranslation.phase) {
            DetailTranslationPanel({ session: this.titleTranslation })
          } else if (key === 'summary' && this.summaryTranslation.phase) {
            DetailTranslationPanel({ session: this.summaryTranslation })
          }
        }
      } else {
        TextInput({ text: this.draft.values[key] })
          .width('100%').height(this.ui.control).fontSize(this.ui.body).accessibilityText(typeof label === 'string' ? label :
            I18nUtil.getString(this.getUIContext().getHostContext() as Context, label.id))
          .fontColor(key === 'doi' || key === 'link' ? this.fontAccent : this.fontPrimary)
          .copyOption(CopyOptions.LocalDevice).padding({ left: 8, right: 6 }).borderRadius(8)
          .backgroundColor(this.focused === key ? this.componentBackground : this.inputBackground)
          .border({ width: 1, color: this.focused === key ? this.brandPrimary : this.transparent })
          .onChange((value: string) => this.change(key, value))
          .onFocus(() => { this.focused = key })
          .onSubmit(() => this.saveInline())
          .onBlur(() => { if (this.focused === key) this.focused = ''; this.saveInline() })
      }
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  private fields() {
    Column({ space: 10 }) {
      Row({ space: 5 }) {
        Button(PublicationTypes.label(this.draft.values['itemType'], this.zh) + ' ﹀')
          .fontSize(this.ui.secondary).height(this.ui.control).padding({ left: 8, right: 8 })
          .fontColor(this.fontAccent).backgroundColor(this.accentBackground).borderRadius(9)
          .constraintSize({ maxWidth: '58%' }).onClick(() => { this.chooseType = true })
        Text(this.articleTags.map((tag: Tag) => tag.name).join(' · ') || $r('app.string.label_tags'))
          .fontSize(this.ui.caption).fontColor(this.fontSecondary).maxLines(1).layoutWeight(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).onClick(() => { this.openTags() })
        Button(this.draft.values['starred'] === '1' ? '★' : '☆', { type: ButtonType.Circle })
          .fontColor(this.draft.values['starred'] === '1' ? this.fontAccent : this.fontSecondary)
          .width(this.ui.control).height(this.ui.control).padding(0).backgroundColor(this.transparent).fontSize(22)
          .accessibilityText($r('app.string.metadata_star')).accessibilitySelected(this.draft.values['starred'] === '1')
          .onClick(() => { this.change('starred', this.draft.values['starred'] === '1' ? '0' : '1'); this.saveInline() })
      }.width('100%')
      this.field($r('app.string.label_title'), 'title')

      this.field(PublicationTypes.fieldLabel(this.draft.values['itemType'], 'author', this.zh), 'author')
      this.field($r('app.string.label_year'), 'year')
      ForEach(PublicationTypes.fields(this.draft.values['itemType'], this.draft.values, this.showEmptyFields,
        this.focused), (key: string) => {
        this.field(PublicationTypes.fieldLabel(this.draft.values['itemType'], key, this.zh), key)
      }, (key: string) => this.draft.base.id + ':' + this.draft.values['itemType'] + ':' + key)
      this.field('DOI', 'doi')
      this.field($r('app.string.label_abstract'), 'summary')
      if (this.hasEmptyConditionalFields()) {
        Button(this.showEmptyFields ? $r('app.string.hide_empty_fields') : $r('app.string.show_empty_fields'))
          .fontSize(this.ui.secondary).backgroundColor(this.transparent).fontColor(this.fontAccent)
          .onClick(() => { this.showEmptyFields = !this.showEmptyFields })
      }
      BibKeyField({
        item: this.article, onSaved: (updated: LiteratureItem) => { this.onArticleUpdated(updated.id) }
      })
    }.width('100%').margin({ bottom: 14 })
  }

  private versionLabel(file: Attachment): string {
    const zh = PreferencesUtil.isAppLanguageZh()
    if (file.isPrimary) return zh ? '当前版本 · ' : 'Current · '
    if (this.pdfVersions.includes('cloud:' + file.id)) return zh ? '云端版本 · ' : 'Cloud · '
    if (this.pdfVersions.includes('archived:' + file.id)) return zh ? '已归档 · ' : 'Archived · '
    return this.pdfVersions.includes(file.id) ? (zh ? '历史版本 · ' : 'Previous · ') : ''
  }

  @Builder
  private files() {
    Column({ space: 8 }) {
      Button(this.primaryAttachment ? (PreferencesUtil.isAppLanguageZh() ? '替换 PDF' : 'Replace PDF') :
        (PreferencesUtil.isAppLanguageZh() ? '关联 PDF' : 'Attach PDF'))
        .fontSize(this.ui.secondary).fontColor(this.fontAccent).backgroundColor(this.inputBackground)
        .width('100%').height(this.ui.control).enabled(this.selectedArticleId === this.article.id)
        .onClick(() => { this.onAttachVersion(this.article.id) })
      if (this.pendingVersions.length || this.pdfVersions.some((s: string) => s.startsWith('cloud:'))) {
        Text(this.primaryAttachment ? (PreferencesUtil.isAppLanguageZh() ? '云端有不同版本。批注和阅读进度已分开保留。' :
          'Cloud PDF differs. Annotations and progress are kept separately.') :
          (PreferencesUtil.isAppLanguageZh() ? '云端 PDF 待下载，下载后将核对批注和阅读进度。' :
            'Download the cloud PDF to verify its annotations and reading position.'))
          .width('100%').fontColor(this.fontAccent).fontSize(this.ui.secondary)
      }
      ForEach(this.pendingVersions, (digest: string) => {
        Button((this.primaryAttachment ? (PreferencesUtil.isAppLanguageZh() ? '下载并对比 · ' : 'Download & compare · ') :
          (PreferencesUtil.isAppLanguageZh() ? '下载 PDF · ' : 'Download PDF · ')) + digest.slice(0, 8))
          .height(this.ui.control).width('100%').fontSize(this.ui.secondary)
          .fontColor(this.fontAccent).backgroundColor(this.inputBackground)
          .onClick(() => { this.onDownloadVersion(this.article.id, digest) })
      }, (digest: string) => digest)
      if (this.pdfVersions.length) {
        Text(PreferencesUtil.isAppLanguageZh() ? '版本历史' : 'Version history')
          .width('100%').fontSize(this.ui.body).fontColor(this.fontPrimary).fontWeight(FontWeight.Medium)
      }
      if (this.attachments.length === 0) {
        Text($r('app.string.msg_no_local_attachment')).fontSize(this.ui.secondary).fontColor(this.fontSecondary)
      }
      ForEach(this.attachments, (file: Attachment) => {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.doc_text')).fontSize(18).fontColor([this.fontAccent])
          Column({ space: 3 }) {
            Text(file.fileName).fontSize(this.ui.body).fontColor(this.fontPrimary).copyOption(CopyOptions.LocalDevice)
            Text(this.versionLabel(file) + this.formatFileSize(file.fileSize))
              .fontSize(this.ui.caption).fontColor(file.isPrimary ? this.fontAccent : this.fontSecondary)
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          if (!file.isPrimary && this.pdfVersions.includes(file.id) && this.primaryAttachment) {
            Button(PreferencesUtil.isAppLanguageZh() ? '对比与恢复' : 'Compare')
              .height(this.ui.control).fontSize(this.ui.caption).fontColor(this.fontAccent)
              .backgroundColor(this.componentBackground)
              .onClick(() => {
                if (this.primaryAttachment && this.selectedArticleId === file.itemId) {
                  this.onRestoreVersion(this.primaryAttachment, file)
                }
              })
          }
        }.padding(10).width('100%').borderRadius(10).backgroundColor(this.inputBackground)
      }, (file: Attachment) => file.id + ':' + file.fileName + ':' + file.fileSize.toString() + this.versionLabel(file))
    }.width('100%')
  }

  @Builder
  private readOnlyDetailRow(label: ResourceStr, value: string) {
    Row() {
      Text(label)
        .fontSize(this.ui.caption)
        .fontColor(this.fontTertiary)
        .width(60)
        .flexShrink(0)
      Text(value)
        .fontSize(this.ui.caption)
        .fontColor(this.fontSecondary)
        .copyOption(CopyOptions.LocalDevice)
        .layoutWeight(1)
    }
    .width('100%')
    .margin({ bottom: 7 })
  }

  private openMetadataLink(field: string, value: string): void {
    if (field === 'doi') {
      const doiUrl: string = value.startsWith('http://') || value.startsWith('https://') ?
        value : 'https://doi.org/' + value
      this.onOpenLink(doiUrl, this.article.title)
    } else if (field === 'link') {
      this.onOpenLink(value, this.article.title)
    }
  }

  private openTags(): void {
    if (this.article.id <= 0 || this.article.id !== this.selectedArticleId || this.showTagDialog) return
    this.saveInline()
    this.showTagDialog = true
    this.tagsController.open()
  }

  // Keep the single-tag command bound to the initiating article across awaits.
  private async handleCreateTag(name: string): Promise<void> {
    const articleId: number = this.article.id
    if (articleId <= 0) return
    try {
      let tagId: number = 0
      const existing: Tag | null = await DBHelper.queryTagByName(name)
      if (existing !== null) {
        tagId = existing.id
      } else {
        tagId = await DBHelper.insertTag(name)
      }
      if (tagId > 0) {
        await DBHelper.addArticleTag(articleId, tagId)
        if (this.article.id === articleId) await this.loadTagsAndNotes()
        this.onArticleUpdated(articleId)
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `handleCreateTag failed: ${(e as Error).message}`)
    }
  }

  private editNote(note: Note): void {
    if (note.articleId <= 0 || note.articleId !== this.article.id || note.articleId !== this.selectedArticleId) return
    this.editingNote = note
    this.showNoteDialog = true
  }

  private async confirmDeleteNote(note: Note): Promise<void> {
    const articleId = note.articleId
    if (articleId <= 0 || this.selectedArticleId !== articleId) return
    try {
      const answer = await this.getUIContext().getPromptAction().showDialog({
        title: $r('app.string.btn_delete'), message: note.content.slice(0, 100),
        buttons: [{ text: $r('app.string.btn_cancel'), color: this.fontSecondary },
          { text: $r('app.string.btn_delete'), color: this.fontError }]
      })
      if (answer.index !== 1 || this.article.id !== articleId || this.selectedArticleId !== articleId) return
      await this.deleteNote(note)
    } catch (_dismissed) {}
  }

  private async deleteNote(note: Note): Promise<void> {
    const articleId: number = note.articleId
    if (articleId <= 0 || articleId !== this.article.id || articleId !== this.selectedArticleId) return
    try {
      await DBHelper.deleteNote(note.id, true, articleId, note.content)
      if (this.article.id === articleId) await this.loadTagsAndNotes()
      this.onArticleUpdated(articleId)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `deleteNote failed: ${(e as Error).message}`)
      if (this.article.id === articleId) await this.loadTagsAndNotes()
    }
  }

  private formatTimestamp(ts: number): string {
    if (ts === 0) {
      return ''
    }
    const d: Date = new Date(ts)
    const year: number = d.getFullYear()
    const month: number = d.getMonth() + 1
    const day: number = d.getDate()
    return year.toString() + '-' + (month < 10 ? '0' : '') + month.toString() + '-' + (day < 10 ? '0' : '') + day.toString()
  }

  private formatFileSize(bytes: number): string {
    if (bytes < 1024) {
      return bytes.toString() + ' B'
    }
    if (bytes < 1024 * 1024) {
      return (bytes / 1024).toFixed(1) + ' KB'
    }
    return (bytes / (1024 * 1024)).toFixed(1) + ' MB'
  }

  private hasEmptyConditionalFields(): boolean {
    return this.showEmptyFields || PublicationTypes.fields(this.draft.values['itemType'], this.draft.values, false).length <
      PublicationTypes.fields(this.draft.values['itemType'], this.draft.values, true).length
  }
}
