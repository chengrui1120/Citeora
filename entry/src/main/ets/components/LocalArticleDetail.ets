import { LiteratureItem } from '../model/LiteratureItem'
import { Attachment } from '../model/Attachment'
import { Tag } from '../model/Tag'
import { Note } from '../model/Note'
import { DBHelper } from '../model/DBHelper'
import { LocalArticleEditDialog } from './LocalArticleEditDialog'
import { CitationExportDialog } from './CitationExportDialog'
import { TagSelectorDialog } from './TagSelectorDialog'
import { AddNoteDialog } from './AddNoteDialog'
import { TranslateResultDialog } from './TranslateResultDialog'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { I18nUtil } from '../utils/I18nUtil'

const DOMAIN: number = 0xA000
const TAG: string = 'LocalArticleDetail'

@Component
export struct LocalArticleDetail {
  @Prop article: LiteratureItem = new LiteratureItem()
  @StorageLink('localDataVersion') @Watch('onDataChanged') localDataVersion: number = 0
  @Prop @Watch('onArticleChanged') selectedArticleId: number = 0
  @State articleTags: Array<Tag> = []
  @State articleNotes: Array<Note> = []
  @State showEditDialog: boolean = false
  @State showCitationDialog: boolean = false
  @State showTagDialog: boolean = false
  @State showNoteDialog: boolean = false
  @State editingNote: Note | null = null
  @State notesExpanded: boolean = false
  @State primaryAttachment: Attachment | null = null
  @State editingField: string = ''
  @State editingValue: string = ''
  @State editingIssue: string = ''
  @State editingPages: string = ''
  @State hoveredField: string = ''
  @State showEmptyFields: boolean = false
   @State inlineError: string = ''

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
  onArticleUpdated: () => void = () => {}
  private detailLoadToken: number = 0
  private focusTimerId: number = -1
  // Source text captured for the translation result dialog (set before open()).
  private translateRawText: string = ''
  private translateHeadingText: string = ''
  private translateResultController: CustomDialogController = new CustomDialogController({
    builder: TranslateResultDialog({
      getRawText: (): string => this.translateRawText,
      getHeadingText: (): string => this.translateHeadingText
    }),
    alignment: DialogAlignment.Center,
    customStyle: true,
    autoCancel: true
  })

  /** Open the translation result dialog for the title ('title') or abstract ('summary'). */
  private openTranslate(field: string): void {
    const raw: string = field === 'title' ? this.article.title : this.article.summary
    if (raw.length === 0) {
      return
    }
    this.translateRawText = raw
    this.translateHeadingText = raw
    this.translateResultController.open()
  }

  /**
   * Get a field value from this.article by field name.
   * Used inside @Builder to read article properties directly (not via params)
   * so that @Prop updates trigger re-render.
   */
  private getArticleField(field: string): string {
    switch (field) {
      case 'itemType': return this.article.itemType
      case 'author': return this.article.author
      case 'year': return this.article.year > 0 ? this.article.year.toString() : ''
      case 'publication': return this.article.publication
      case 'volume': return this.article.volume
      case 'issue': return this.article.issue
      case 'pages': return this.article.pages
      case 'publisher': return this.article.publisher
      case 'conference': return this.article.conference
      case 'doi': return this.article.doi
      case 'link': return this.article.link
      case 'keywords': return this.article.keywords
      case 'title': return this.article.title
      case 'summary': return this.article.summary
      default: return ''
    }
  }

  /**
   * Get display value for a field, with optional localization.
   * For itemType, converts "journalArticle" → localized "期刊论文" etc.
   */
  private getDisplayValue(field: string, localize: boolean): string {
    const raw: string = this.getArticleField(field)
    if (raw.length === 0) {
      return ''
    }
    if (localize && field === 'itemType') {
      return this.localizeItemType(raw)
    }
    return raw
  }

  /**
   * Map internal itemType strings to localized display names.
   * Falls back to the raw value for unknown types.
   */
  private localizeItemType(itemType: string): string {
    switch (itemType) {
      case 'journalArticle': return I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.itemtype_journal').id)
      case 'book': return I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.itemtype_book').id)
      case 'bookSection': return I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.itemtype_book_section').id)
      case 'conferencePaper': return I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.itemtype_conference').id)
      case 'thesis': return I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.itemtype_thesis').id)
      case 'preprint': return I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.itemtype_preprint').id)
      case 'report': return I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.itemtype_report').id)
      case 'webpage': return I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.itemtype_webpage').id)
      default: return itemType
    }
  }

  aboutToAppear(): void {
    this.loadTagsAndNotes()
  }

  aboutToDisappear(): void {
    this.detailLoadToken++
    if (this.focusTimerId !== -1) {
      clearTimeout(this.focusTimerId)
      this.focusTimerId = -1
    }
  }

  private onDataChanged(): void {
    this.loadTagsAndNotes()
  }

  private onArticleChanged(): void {
    this.cancelInlineEdit()
    this.loadTagsAndNotes()
  }

  private async loadTagsAndNotes(): Promise<void> {
    const articleId: number = this.article.id
    const token: number = ++this.detailLoadToken
    if (articleId === 0) {
      this.articleTags = []
      this.articleNotes = []
      this.primaryAttachment = null
      return
    }
    try {
      const tags: Array<Tag> = await DBHelper.queryTagsByArticleId(articleId)
      const notes: Array<Note> = await DBHelper.queryNotesByArticleId(articleId)
      const attachment: Attachment | null = await DBHelper.queryPrimaryAttachment(articleId)
      if (token === this.detailLoadToken && this.article.id === articleId) {
        this.articleTags = tags
        this.articleNotes = notes
        this.primaryAttachment = attachment
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadTagsAndNotes failed: ${(e as Error).message}`)
    }
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Scroll() {
        Column() {
          if (this.article.id === 0) {
            Column() {
              Text($r('app.string.empty_select_literature'))
                .fontSize(14)
                .fontColor(this.fontTertiary)
            }
            .width('100%')
            .height('100%')
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          } else {
            this.editableTitle()

            Row() {
              Text($r('app.string.label_literature_info'))
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.fontSecondary)
                .layoutWeight(1)
            }
              .width('100%')
              .margin({ bottom: 10 })

            this.editableDetailRow($r('app.string.label_type'), 'itemType', false, true)
            this.editableDetailRow($r('app.string.label_author'), 'author')
            this.editableDetailRow($r('app.string.label_year'), 'year')
            if (this.article.publication.length > 0) {
              this.editableDetailRow($r('app.string.label_journal'), 'publication')
            }
            if (this.buildVipDisplay().length > 0) {
              this.vipRow()
            }
            if (this.article.publisher.length > 0) {
              this.editableDetailRow($r('app.string.label_publisher'), 'publisher')
            }
            if (this.article.conference.length > 0) {
              this.editableDetailRow($r('app.string.label_conference'), 'conference')
            }
            if (this.article.doi.length > 0) {
              this.editableDetailRow('DOI', 'doi', true)
            }
            if (this.article.link.length > 0) {
              this.editableDetailRow('URL', 'link', true)
            }
            if (this.article.keywords.length > 0) {
              this.editableDetailRow($r('app.string.label_keywords'), 'keywords')
            }
            if (this.article.summary.length > 0) {
              this.editableSummary()
            }

            // Show empty conditional fields when toggled
            if (this.showEmptyFields) {
              if (this.article.publication.length === 0) {
                this.editableDetailRow($r('app.string.label_journal'), 'publication')
              }
              if (this.buildVipDisplay().length === 0) {
                this.vipRow()
              }
              if (this.article.publisher.length === 0) {
                this.editableDetailRow($r('app.string.label_publisher'), 'publisher')
              }
              if (this.article.conference.length === 0) {
                this.editableDetailRow($r('app.string.label_conference'), 'conference')
              }
              if (this.article.doi.length === 0) {
                this.editableDetailRow('DOI', 'doi', true)
              }
              if (this.article.link.length === 0) {
                this.editableDetailRow('URL', 'link', true)
              }
              if (this.article.keywords.length === 0) {
                this.editableDetailRow($r('app.string.label_keywords'), 'keywords')
              }
              if (this.article.summary.length === 0) {
                this.editableSummary()
              }
            }

            // "Show empty fields" / "Hide empty fields" toggle
            if (this.hasEmptyConditionalFields()) {
              Text(this.showEmptyFields ? $r('app.string.hide_empty_fields') : $r('app.string.show_empty_fields'))
                .fontSize(11)
                .fontColor(this.fontAccent)
                .margin({ bottom: 10 })
                .onClick(() => {
                  this.showEmptyFields = !this.showEmptyFields
                })
            }

            if (this.inlineError.length > 0) {
              Text(this.inlineError)
                .fontSize(11)
                .fontColor(this.fontError)
                .width('100%')
                .margin({ bottom: 8 })
            }

            if (this.primaryAttachment !== null) {
              Row() {
                Text($r('app.string.label_file'))
                  .fontSize(12)
                  .fontColor(this.fontTertiary)
                  .width(60)
                  .flexShrink(0)
                Text(this.primaryAttachment.fileName + ' (' + this.formatFileSize(this.primaryAttachment.fileSize) + ')')
                  .fontSize(12)
                  .fontColor(this.fontPrimary)
                  .copyOption(CopyOptions.LocalDevice)
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .width('100%')
              .margin({ bottom: 16 })
            }

            if (this.article.dateAdded > 0) {
              this.readOnlyDetailRow($r('app.string.label_date_added'), this.formatTimestamp(this.article.dateAdded))
            }
            if (this.article.dateModified > 0) {
              this.readOnlyDetailRow($r('app.string.label_date_modified'), this.formatTimestamp(this.article.dateModified))
            }



            Row() {
              Button($r('app.string.ctx_edit_info'))
                .fontSize(12)
                .height(32)
                .backgroundColor(this.inputBackground)
                .fontColor(this.fontPrimary)
                .layoutWeight(1)
                .onClick(() => { this.showEditDialog = true })
              Blank().width(8)
              Button($r('app.string.ctx_export_citation'))
                .fontSize(12)
                .height(32)
                .backgroundColor(this.inputBackground)
                .fontColor(this.fontPrimary)
                .layoutWeight(1)
                .onClick(() => { this.showCitationDialog = true })
            }
            .width('100%')
            .margin({ bottom: 12 })

            Column() {
              Row() {
                Text($r('app.string.label_tags'))
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.fontPrimary)
                  .layoutWeight(1)
                Text('+')
                  .fontSize(16)
                  .fontColor(this.fontAccent)
                  .bindTips($r('app.string.tip_add_tag'))
                  .onClick(() => { this.showTagDialog = true })
              }
              .width('100%')
              .margin({ bottom: 6 })

              if (this.articleTags.length > 0) {
                Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
                  ForEach(this.articleTags, (tag: Tag) => {
                    Text(tag.name)
                      .fontSize(11)
                      .fontColor(this.fontAccent)
                      .backgroundColor(this.accentBackground)
                      .borderRadius(10)
                      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                      .margin({ right: 4, bottom: 4 })
                  }, (tag: Tag) => tag.id.toString())
                }
              } else {
                Text($r('app.string.empty_no_tags'))
                  .fontSize(12)
                  .fontColor(this.fontTertiary)
              }
            }
            .width('100%')
            .margin({ bottom: 16 })

            Column() {
              Row() {
                Text($r('app.string.label_notes'))
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.fontPrimary)
                  .layoutWeight(1)
                Text('+')
                  .fontSize(16)
                  .fontColor(this.fontAccent)
                  .bindTips($r('app.string.tip_add_note'))
                  .onClick(() => {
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
                        .fontSize(12)
                        .fontColor(this.fontPrimary)
                        .maxLines(this.notesExpanded ? 100 : 3)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .width('100%')
                      Row() {
                        Text(this.formatTimestamp(note.dateModified))
                          .fontSize(10)
                          .fontColor(this.fontDisabled)
                        Blank()
                         Text($r('app.string.edit_label'))
                          .fontSize(11)
                          .fontColor(this.fontAccent)
                          .margin({ left: 12 })
                          .onClick(() => {
                            this.editingNote = note
                            this.showNoteDialog = true
                          })
                         Text($r('app.string.btn_delete'))
                          .fontSize(11)
                          .fontColor(this.fontError)
                          .margin({ left: 12 })
                          .onClick(() => {
                            this.deleteNote(note.id)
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
                  }, (note: Note) => note.id.toString())
                }
              } else {
                Text($r('app.string.empty_no_notes'))
                  .fontSize(12)
                  .fontColor(this.fontTertiary)
              }
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding(16)
      }
      .width('100%')
      .height('100%')
      .align(Alignment.TopStart)
      .scrollBar(BarState.Auto)
      .backgroundColor(this.componentBackground)

      if (this.showEditDialog) {
        Column() {
          LocalArticleEditDialog({
            article: this.article,
            onSave: (updated: LiteratureItem): void => {
              this.handleSaveArticle(updated)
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

      if (this.showCitationDialog) {
        Column() {
          CitationExportDialog({
            articles: [this.article],
            onClose: (): void => {
              this.showCitationDialog = false
            }
          })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.componentBackground)
        .zIndex(10)
      }

      if (this.showTagDialog) {
        Column() {
          TagSelectorDialog({
            articleTags: this.articleTags,
            onAddTag: (tagId: number): void => {
              this.handleAddTag(tagId)
            },
            onRemoveTag: (tagId: number): void => {
              this.handleRemoveTag(tagId)
            },
            onCreateTag: (name: string): void => {
              this.handleCreateTag(name)
            },
            onClose: (): void => {
              this.showTagDialog = false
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
  }

  @Builder
  private editableTitle() {
    if (this.editingField === 'title') {
      Column() {
        TextInput({ text: this.editingValue, placeholder: $r('app.string.ph_enter_title') })
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.fontPrimary)
          .copyOption(CopyOptions.LocalDevice)
          .width('100%')
          .height(44)
          .padding({ left: 10, right: 10 })
          .backgroundColor(this.accentBackgroundLight)
            .border({ width: 1.5, color: this.brandPrimary, radius: 7 })
          .onChange((value: string) => {
            this.editingValue = value
            this.inlineError = ''
          })
          .onSubmit(() => {
            this.saveInlineEdit()
          })
          .onBlur(() => {
            this.saveInlineEdit()
          })
        Text($r('app.string.enter_or_click_save'))
          .fontSize(10)
          .fontColor(this.fontTertiary)
          .width('100%')
          .margin({ top: 3 })
      }
      .width('100%')
      .margin({ bottom: 12 })
    } else {
      Row() {
        Text(this.article.title.length > 0 ? this.article.title : $r('app.string.click_to_add_title'))
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.article.title.length > 0 ? this.fontPrimary : this.fontDisabled)
          .copyOption(CopyOptions.LocalDevice)
          .layoutWeight(1)
          .maxLines(4)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.translateEnabled && this.article.title.length > 0) {
          Text('译')
            .fontSize(10)
            .fontColor(this.fontAccent)
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(4)
            .border({ width: 1, color: this.fontAccent })
            .margin({ left: 8 })
            .bindTips($r('app.string.translate_action_title'))
            .onClick(() => {
              this.openTranslate('title')
            })
        }
        if (this.hoveredField === 'title') {
          Text($r('app.string.edit_label'))
            .fontSize(10)
            .fontColor(this.fontAccent)
            .margin({ left: 8 })
        }
      }
      .width('100%')
      .padding({ left: 8, right: 8, top: 7, bottom: 7 })
      .margin({ left: -8, right: -8, bottom: 10 })
      .borderRadius(7)
      .backgroundColor(this.hoveredField === 'title' ? this.accentBackgroundLight : this.transparent)
      .border({
        width: this.hoveredField === 'title' ? 1 : 0,
        color: this.hoveredField === 'title' ? this.brandPrimary : this.transparent,
        radius: 7
      })
      .onHover((isHovering: boolean) => {
        this.hoveredField = isHovering ? 'title' : ''
      })
      .onClick(() => {
        this.beginInlineEdit('title', this.article.title)
      })
    }
  }

  @Builder
  private editableDetailRow(label: ResourceStr, field: string, showOpenAction: boolean = false, localizeValue: boolean = false) {
    // Read value directly from this.article to ensure reactivity on @Prop updates
    // (passing string values as @Builder params does not trigger re-render)
    Row() {
      Text(label)
        .fontSize(12)
        .fontColor(this.fontTertiary)
        .width(60)
        .flexShrink(0)

      if (this.editingField === field) {
        TextInput({ text: this.editingValue, placeholder: $r('app.string.input_label') })
          .fontSize(13)
          .fontColor(this.fontPrimary)
          .copyOption(CopyOptions.LocalDevice)
          .layoutWeight(1)
          .height(34)
          .padding({ left: 8, right: 8 })
          .backgroundColor(this.accentBackgroundLight)
          .border({ width: 1.5, color: this.brandPrimary, radius: 6 })
          .onChange((newValue: string) => {
            this.editingValue = newValue
            this.inlineError = ''
          })
          .onSubmit(() => {
            this.saveInlineEdit()
          })
          .onBlur(() => {
            this.saveInlineEdit()
          })
      } else {
        Row() {
          Text(this.getDisplayValue(field, localizeValue).length > 0 ? this.getDisplayValue(field, localizeValue) : $r('app.string.click_to_add'))
            .fontSize(13)
            .fontColor(this.getArticleField(field).length > 0 ? this.fontPrimary : this.fontDisabled)
            .copyOption(CopyOptions.LocalDevice)
            .layoutWeight(1)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .onClick(() => {
              this.beginInlineEdit(field, this.getArticleField(field))
            })

          if (showOpenAction && this.getArticleField(field).length > 0) {
            Text($r('app.string.open_label'))
              .fontSize(10)
              .fontColor(this.fontAccent)
              .padding({ left: 6, right: 6, top: 4, bottom: 4 })
              .margin({ left: 4 })
              .onClick(() => {
                this.openMetadataLink(field, this.getArticleField(field))
              })
          } else if (this.hoveredField === field) {
            Text($r('app.string.edit_label'))
              .fontSize(10)
              .fontColor(this.fontAccent)
              .margin({ left: 6 })
          }
        }
        .layoutWeight(1)
        .constraintSize({ minHeight: 30 })
        .padding({ left: 7, right: 5, top: 5, bottom: 5 })
        .borderRadius(5)
        .backgroundColor(this.hoveredField === field ? this.accentBackgroundLight : this.transparent)
        .onHover((isHovering: boolean) => {
          this.hoveredField = isHovering ? field : ''
        })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 34 })
    .alignItems(VerticalAlign.Center)
    .margin({ bottom: 3 })
  }

  /**
   * Combined Volume/Issue/Pages row — compact format: "V12(3), pp.45-67"
   * Only shown when at least one of volume/issue/pages has a value.
   */
  @Builder
  private vipRow() {
    if (this.buildVipDisplay().length > 0 || this.editingField === 'vip') {
      Row() {
      Text($r('app.string.label_vip'))
        .fontSize(12)
        .fontColor(this.fontTertiary)
        .width(60)
        .flexShrink(0)

      if (this.editingField === 'vip') {
        // Three small inputs for volume, issue, pages
        Row() {
          TextInput({ text: this.editingValue, placeholder: 'Vol' })
            .fontSize(12)
            .fontColor(this.fontPrimary)
            .width(50)
            .height(30)
            .padding({ left: 4, right: 4 })
            .backgroundColor(this.accentBackgroundLight)
            .border({ width: 1, color: this.brandPrimary, radius: 4 })
            .onChange((v: string) => { this.editingValue = v })
            .onSubmit(() => { this.saveVipEdit('volume') })
          Text('(')
            .fontSize(12)
            .fontColor(this.fontSecondary)
          TextInput({ text: this.editingIssue, placeholder: 'Iss' })
            .fontSize(12)
            .fontColor(this.fontPrimary)
            .width(50)
            .height(30)
            .padding({ left: 4, right: 4 })
            .backgroundColor(this.accentBackgroundLight)
            .border({ width: 1, color: this.brandPrimary, radius: 4 })
            .onChange((v: string) => { this.editingIssue = v })
            .onSubmit(() => { this.saveVipEdit('issue') })
          Text(')')
            .fontSize(12)
            .fontColor(this.fontSecondary)
          Text(', pp.')
            .fontSize(12)
            .fontColor(this.fontSecondary)
          TextInput({ text: this.editingPages, placeholder: 'Pages' })
            .fontSize(12)
            .fontColor(this.fontPrimary)
            .width(70)
            .height(30)
            .padding({ left: 4, right: 4 })
            .backgroundColor(this.accentBackgroundLight)
            .border({ width: 1, color: this.brandPrimary, radius: 4 })
            .onChange((v: string) => { this.editingPages = v })
            .onSubmit(() => { this.saveVipEdit('pages') })
          Text($r('app.string.btn_save'))
            .fontSize(10)
            .fontColor(this.fontOnBrand)
            .backgroundColor(this.brandPrimary)
            .borderRadius(4)
            .padding({ left: 6, right: 6, top: 3, bottom: 3 })
            .margin({ left: 4 })
            .onClick(() => { this.saveVipEdit('all') })
          Text($r('app.string.btn_cancel'))
            .fontSize(10)
            .fontColor(this.fontSecondary)
            .margin({ left: 4 })
            .onClick(() => { this.cancelInlineEdit() })
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)
      } else {
        Row() {
          Text(this.buildVipDisplay().length > 0 ? this.buildVipDisplay() : $r('app.string.click_to_add'))
            .fontSize(13)
            .fontColor(this.buildVipDisplay().length > 0 ? this.fontPrimary : this.fontDisabled)
            .copyOption(CopyOptions.LocalDevice)
            .layoutWeight(1)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .onClick(() => {
              this.editingField = 'vip'
              this.editingValue = this.article.volume
              this.editingIssue = this.article.issue
              this.editingPages = this.article.pages
            })
          if (this.hoveredField === 'vip') {
            Text($r('app.string.edit_label'))
              .fontSize(10)
              .fontColor(this.fontAccent)
              .margin({ left: 6 })
          }
        }
        .layoutWeight(1)
        .constraintSize({ minHeight: 30 })
        .padding({ left: 7, right: 5, top: 5, bottom: 5 })
        .borderRadius(5)
        .backgroundColor(this.hoveredField === 'vip' ? this.accentBackgroundLight : this.transparent)
        .onHover((isHovering: boolean) => {
          this.hoveredField = isHovering ? 'vip' : ''
        })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 34 })
    .alignItems(VerticalAlign.Center)
    .margin({ bottom: 3 })
    }
  }

  @Builder
  private editableSummary() {
    Column() {
      Row() {
        Text($r('app.string.label_abstract'))
          .fontSize(12)
          .fontColor(this.fontTertiary)
          .layoutWeight(1)
        // US5 toggle (change 4, SC-010): translation disabled -> neither the
        // active nor the disabled "译" placeholder renders.
        if (this.translateEnabled) {
          if (this.article.summary.length > 0) {
            Text('译')
              .fontSize(10)
              .fontColor(this.fontAccent)
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .borderRadius(4)
              .border({ width: 1, color: this.fontAccent })
              .margin({ left: 8 })
              .bindTips($r('app.string.translate_action_summary'))
              .onClick(() => {
                this.openTranslate('summary')
              })
          } else {
            Text('译')
              .fontSize(10)
              .fontColor(this.fontDisabled)
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .borderRadius(4)
              .border({ width: 1, color: this.dividerColor })
              .margin({ left: 8 })
              .opacity(0.6)
          }
        }
      }
      .width('100%')
      .margin({ bottom: 4 })
      if (this.editingField === 'summary') {
        Column() {
          TextArea({ text: this.editingValue, placeholder: $r('app.string.ph_enter_abstract') })
            .fontSize(13)
            .fontColor(this.fontPrimary)
            .copyOption(CopyOptions.LocalDevice)
            .width('100%')
            .height(126)
            .padding(9)
            .backgroundColor(this.accentBackgroundLight)
          .border({ width: 1.5, color: this.brandPrimary, radius: 7 })
            .onChange((value: string) => {
              this.editingValue = value
              this.inlineError = ''
            })
          Row({ space: 8 }) {
            Text($r('app.string.btn_cancel'))
              .fontSize(11)
              .fontColor(this.fontSecondary)
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
              .onClick(() => {
                this.cancelInlineEdit()
              })
            Text($r('app.string.btn_save'))
              .fontSize(11)
              .fontColor(this.fontOnBrand)
              .backgroundColor(this.brandPrimary)
              .borderRadius(5)
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .onClick(() => {
                this.saveInlineEdit()
              })
          }
          .width('100%')
          .justifyContent(FlexAlign.End)
          .margin({ top: 5 })
        }
        .width('100%')
      } else {
        Row() {
          Text(this.article.summary.length > 0 ? this.article.summary : $r('app.string.click_to_add_abstract'))
            .fontSize(13)
            .fontColor(this.article.summary.length > 0 ? this.fontPrimary : this.fontDisabled)
            .lineHeight(20)
            .copyOption(CopyOptions.LocalDevice)
            .layoutWeight(1)
          if (this.hoveredField === 'summary') {
            Text($r('app.string.edit_label'))
              .fontSize(10)
              .fontColor(this.fontAccent)
              .margin({ left: 8 })
          }
        }
        .width('100%')
        .padding(8)
        .borderRadius(6)
        .backgroundColor(this.hoveredField === 'summary' ? this.accentBackgroundLight : this.transparent)
        .onHover((isHovering: boolean) => {
          this.hoveredField = isHovering ? 'summary' : ''
        })
        .onClick(() => {
          this.beginInlineEdit('summary', this.article.summary)
        })
      }
    }
    .width('100%')
    .margin({ top: 5, bottom: 14 })
  }

  @Builder
  private readOnlyDetailRow(label: ResourceStr, value: string) {
    Row() {
      Text(label)
        .fontSize(12)
        .fontColor(this.fontTertiary)
        .width(60)
        .flexShrink(0)
      Text(value)
        .fontSize(12)
        .fontColor(this.fontSecondary)
        .copyOption(CopyOptions.LocalDevice)
        .layoutWeight(1)
    }
    .width('100%')
    .margin({ bottom: 7 })
  }

  private beginInlineEdit(field: string, value: string): void {
    if (this.editingField === field) {
      return
    }
    this.editingField = field
    this.editingValue = value
    this.inlineError = ''
    if (this.focusTimerId !== -1) {
      clearTimeout(this.focusTimerId)
    }
    this.focusTimerId = setTimeout(() => {
      this.focusTimerId = -1
      focusControl.requestFocus('inline_metadata_editor')
    }, 30)
  }

  private cancelInlineEdit(): void {
    this.editingField = ''
    this.editingValue = ''
    this.editingIssue = ''
    this.editingPages = ''
    this.inlineError = ''
  }

  /**
   * Build compact display string for Volume/Issue/Pages.
   * Format: "V12(3), pp.45-67" or "V12" or "pp.45-67" etc.
   */
  private buildVipDisplay(): string {
    const vol: string = this.article.volume.trim()
    const iss: string = this.article.issue.trim()
    const pgs: string = this.article.pages.trim()
    if (vol.length === 0 && iss.length === 0 && pgs.length === 0) {
      return ''
    }
    let result: string = ''
    if (vol.length > 0) {
      result = 'V' + vol
      if (iss.length > 0) {
        result = result + '(' + iss + ')'
      }
    }
    if (pgs.length > 0) {
      if (result.length > 0) {
        result = result + ', pp.' + pgs
      } else {
        result = 'pp.' + pgs
      }
    }
    return result
  }

  private async saveVipEdit(trigger: string): Promise<void> {
    const updated: LiteratureItem = this.article.clone()
    updated.volume = this.editingValue.trim()
    updated.issue = this.editingIssue.trim()
    updated.pages = this.editingPages.trim()
    this.editingField = ''
    this.editingValue = ''
    this.editingIssue = ''
    this.editingPages = ''
    this.inlineError = ''
    try {
      await DBHelper.updateLiteratureItem(updated)
      this.onArticleUpdated()
    } catch (e) {
      this.inlineError = (e as Error).message
      hilog.error(DOMAIN, TAG, `saveVipEdit failed: ${(e as Error).message}`)
    }
  }

  private async saveInlineEdit(): Promise<void> {
    const field: string = this.editingField
    if (field.length === 0) {
      return
    }
    const value: string = this.editingValue.trim()
    if (field === 'title' && value.length === 0) {
      this.inlineError = I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.err_title_required').id)
      return
    }
    if (field === 'year' && value.length > 0 && !/^\d{1,4}$/.test(value)) {
      this.inlineError = I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.err_year_format').id)
      return
    }
    if (this.getFieldValue(field) === value) {
      this.cancelInlineEdit()
      return
    }

    const updated: LiteratureItem = this.article.clone()
    this.applyFieldValue(updated, field, value)
    this.editingField = ''
    this.editingValue = ''
    this.inlineError = ''
    try {
      await DBHelper.updateLiteratureItem(updated)
      // The parent reloads the database row, updates an open PDF tab title and
      // rebuilds the external category metadata.json files.
      this.onArticleUpdated()
    } catch (e) {
      this.inlineError = I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.err_save_inline_detail').id, (e as Error).message)
      hilog.error(DOMAIN, TAG, `saveInlineEdit failed: ${(e as Error).message}`)
    }
  }

  private getFieldValue(field: string): string {
    if (field === 'title') return this.article.title.trim()
    if (field === 'itemType') return this.article.itemType.trim()
    if (field === 'author') return this.article.author.trim()
    if (field === 'year') return this.article.year > 0 ? this.article.year.toString() : ''
    if (field === 'publication') return this.article.publication.trim()
    if (field === 'volume') return this.article.volume.trim()
    if (field === 'issue') return this.article.issue.trim()
    if (field === 'pages') return this.article.pages.trim()
    if (field === 'publisher') return this.article.publisher.trim()
    if (field === 'conference') return this.article.conference.trim()
    if (field === 'doi') return this.article.doi.trim()
    if (field === 'link') return this.article.link.trim()
    if (field === 'keywords') return this.article.keywords.trim()
    if (field === 'summary') return this.article.summary.trim()
    return ''
  }

  private applyFieldValue(item: LiteratureItem, field: string, value: string): void {
    if (field === 'title') item.title = value
    else if (field === 'itemType') item.itemType = value
    else if (field === 'author') item.author = value
    else if (field === 'year') item.year = value.length > 0 ? parseInt(value) : 0
    else if (field === 'publication') item.publication = value
    else if (field === 'volume') item.volume = value
    else if (field === 'issue') item.issue = value
    else if (field === 'pages') item.pages = value
    else if (field === 'publisher') item.publisher = value
    else if (field === 'conference') item.conference = value
    else if (field === 'doi') item.doi = value
    else if (field === 'link') item.link = value
    else if (field === 'keywords') item.keywords = value
    else if (field === 'summary') item.summary = value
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

  private async handleSaveArticle(updated: LiteratureItem): Promise<void> {
    try {
      await DBHelper.updateLiteratureItem(updated)
      this.showEditDialog = false
      this.onArticleUpdated()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `handleSaveArticle failed: ${(e as Error).message}`)
    }
  }

  private async handleAddTag(tagId: number): Promise<void> {
    try {
      await DBHelper.addArticleTag(this.article.id, tagId)
      this.articleTags = await DBHelper.queryTagsByArticleId(this.article.id)
      this.onArticleUpdated()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `handleAddTag failed: ${(e as Error).message}`)
    }
  }

  private async handleRemoveTag(tagId: number): Promise<void> {
    try {
      await DBHelper.removeArticleTag(this.article.id, tagId)
      this.articleTags = await DBHelper.queryTagsByArticleId(this.article.id)
      this.onArticleUpdated()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `handleRemoveTag failed: ${(e as Error).message}`)
    }
  }

  private async handleCreateTag(name: string): Promise<void> {
    try {
      let tagId: number = 0
      const existing: Tag | null = await DBHelper.queryTagByName(name)
      if (existing !== null) {
        tagId = existing.id
      } else {
        tagId = await DBHelper.insertTag(name)
      }
      if (tagId > 0) {
        await DBHelper.addArticleTag(this.article.id, tagId)
        this.articleTags = await DBHelper.queryTagsByArticleId(this.article.id)
        this.onArticleUpdated()
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `handleCreateTag failed: ${(e as Error).message}`)
    }
  }

  private async deleteNote(noteId: number): Promise<void> {
    try {
      await DBHelper.deleteNote(noteId)
      this.articleNotes = await DBHelper.queryNotesByArticleId(this.article.id)
      this.onArticleUpdated()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `deleteNote failed: ${(e as Error).message}`)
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

  /**
   * Check if any conditional field is empty (i.e. there's something to show via toggle).
   */
  private hasEmptyConditionalFields(): boolean {
    return this.article.publication.length === 0 ||
      this.article.volume.length === 0 ||
      this.article.issue.length === 0 ||
      this.article.pages.length === 0 ||
      this.article.publisher.length === 0 ||
      this.article.conference.length === 0 ||
      this.article.doi.length === 0 ||
      this.article.link.length === 0 ||
      this.article.keywords.length === 0 ||
      this.article.summary.length === 0
  }
}
