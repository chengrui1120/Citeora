import { LiteratureItem } from '../model/LiteratureItem'
import { CitationService } from '../services/CitationService'
import { pasteboard } from '@kit.BasicServicesKit'
import { picker, fileIo as fs } from '@kit.CoreFileKit'
import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { I18nUtil } from '../utils/I18nUtil'

const DOMAIN: number = 0xA000
const TAG: string = 'CitationExportDialog'
const MAX_CLIPBOARD_ARTICLES: number = 500
const MAX_CLIPBOARD_CHARACTERS: number = 4 * 1024 * 1024

@Component
export struct CitationExportDialog {
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeFontSuccess') fontSuccess: string = ''
  @Prop articles: Array<LiteratureItem> = []
  @State selectedIndex: number = 0
  @State previewText: string = ''
  @State inTextCitation: string = ''
  @State isSaving: boolean = false
  @State saveMessage: ResourceStr = ''
  @State hasSaveMessage: boolean = false
  @State useAbbrev: boolean = false
  // formatIndex must remain the same (0=BibTeX, 1=APA, etc.) for backward compatibility
  formats: string[] = ['BibTeX', 'APA 7th', 'MLA 9th', 'Chicago 17th', 'Harvard', 'Vancouver / ICMJE', 'IEEE', 'ACS', 'GB/T 7714-2015', 'RIS', 'EndNote XML', 'CSL JSON', 'Refer/BibIX', 'RefWorks', 'MODS XML', 'COinS', 'Plain Text', 'Nature', 'AIP', 'AMA', 'Chicago Notes', 'GB/T Author-Date']
  // Citation formats (formatted bibliography): indices 1-8, 16-21
  citationFormatIndices: number[] = [1, 2, 3, 4, 5, 6, 7, 8, 16, 17, 18, 19, 20, 21]
  // Data formats (structured data export): indices 0, 9-15
  dataFormatIndices: number[] = [0, 9, 10, 11, 12, 13, 14, 15]
  onClose: () => void = () => {}

  aboutToAppear(): void {
    // Defer preview generation to avoid blocking the main thread during
    // component creation. CitationService.toBibtex() and friends perform
    // heavy string operations (regex, replaceAll loops) that can trigger
    // JS ERROR KILL if run synchronously in aboutToAppear.
    setTimeout(() => {
      this.updatePreview()
    }, 0)
  }

  build() {
    Column() {
      Row() {
        Text($r('app.string.dialog_export_citation_title'))
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
        if (this.articles.length > 1) {
          Row() {
            Text(`${this.articles.length}`)
              .fontSize(12)
              .fontColor(this.fontSecondary)
            Text($r('app.string.unit_articles'))
              .fontSize(12)
              .fontColor(this.fontSecondary)
          }
          .margin({ right: 12 })
        }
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

      // Article list summary (multi-article mode)
      if (this.articles.length > 1) {
        Row() {
          Text($r('app.string.citation_export_desc_before'))
            .fontSize(12)
            .fontColor(this.fontSecondary)
          Text(`${this.articles.length}`)
            .fontSize(12)
            .fontColor(this.fontSecondary)
          Text($r('app.string.unit_articles'))
            .fontSize(12)
            .fontColor(this.fontSecondary)
          Text($r('app.string.citation_export_desc_after'))
            .fontSize(12)
            .fontColor(this.fontSecondary)
        }
        .width('100%')
        .margin({ bottom: 12 })
      }

      // ── Citation Formats ────────────────────────────
      Text($r('app.string.citation_category_label'))
        .fontSize(11)
        .fontColor(this.fontTertiary)
        .margin({ bottom: 4 })

      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(this.citationFormatIndices, (idx: number) => {
          Text(this.formats[idx])
            .fontSize(12)
            .fontColor(this.selectedIndex === idx ? this.fontOnBrand : this.fontPrimary)
            .backgroundColor(this.selectedIndex === idx ? this.brandPrimary : this.buttonSecondaryBg)
            .borderRadius(16)
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .margin({ right: 6, bottom: 6 })
            .onClick(() => {
              this.selectedIndex = idx
              this.updatePreview()
            })
        }, (idx: number) => idx.toString())
      }
      .width('100%')
      .margin({ bottom: 12 })

      // ── Data Formats ────────────────────────────────
      Text($r('app.string.data_category_label'))
        .fontSize(11)
        .fontColor(this.fontTertiary)
        .margin({ bottom: 4 })

      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(this.dataFormatIndices, (idx: number) => {
          Text(this.formats[idx])
            .fontSize(12)
            .fontColor(this.selectedIndex === idx ? this.fontOnBrand : this.fontPrimary)
            .backgroundColor(this.selectedIndex === idx ? this.brandPrimary : this.buttonSecondaryBg)
            .borderRadius(16)
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .margin({ right: 6, bottom: 6 })
            .onClick(() => {
              this.selectedIndex = idx
              this.updatePreview()
            })
        }, (idx: number) => idx.toString())
      }
      .width('100%')
      .margin({ bottom: 12 })

      // ── Journal Abbreviation Toggle (Data formats only) ───
      if (this.isDataFormat()) {
        Row() {
          Text($r('app.string.label_use_abbreviated_journal'))
            .fontSize(12)
            .fontColor(this.fontPrimary)
            .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.useAbbrev })
            .selectedColor(this.brandPrimary)
            .onChange((isOn: boolean) => {
              this.useAbbrev = isOn
              this.updatePreview()
            })
        }
        .width('100%')
        .margin({ bottom: 12 })
      }

      // ── Preview ─────────────────────────────────────
      Scroll() {
        Text(this.previewText)
          .fontSize(12)
          .fontColor(this.fontPrimary)
          .fontFamily('monospace')
          .width('100%')
          .copyOption(CopyOptions.InApp)
      }
      .width('100%')
      .height(160)
      .backgroundColor(this.inputBackground)
      .borderRadius(8)
      .padding(8)
      .margin({ bottom: 12 })

      // ── In-Text Citation Preview ────────────────────
      if (this.inTextCitation.length > 0) {
        Row() {
          Text('In-text: ')
            .fontSize(11)
            .fontColor(this.fontTertiary)
          Text(this.inTextCitation)
            .fontSize(12)
            .fontColor(this.brandPrimary)
            .fontWeight(FontWeight.Medium)
            .copyOption(CopyOptions.InApp)
        }
        .width('100%')
        .margin({ bottom: 8 })
      }

      // Save message feedback
      if (this.hasSaveMessage) {
        Text(this.saveMessage)
          .fontSize(12)
          .fontColor(this.fontSuccess)
          .width('100%')
          .margin({ bottom: 8 })
      }

      // ── Action Buttons ──────────────────────────────
      if (this.isDataFormat()) {
        // Data formats: single Copy to Clipboard + Save to File
        Row() {
          Button($r('app.string.btn_copy_to_clipboard'))
            .fontSize(13)
            .height(36)
            .backgroundColor(this.buttonSecondaryBg)
            .fontColor(this.fontPrimary)
            .layoutWeight(1)
            .borderRadius(8)
            .onClick(() => {
              this.copyToClipboard()
            })
          Blank().width(8)
          Button($r('app.string.btn_save_to_file'))
            .fontSize(13)
            .height(36)
            .backgroundColor(this.brandPrimary)
            .fontColor(this.fontOnBrand)
            .layoutWeight(1)
            .borderRadius(8)
            .enabled(!this.isSaving)
            .onClick(() => {
              this.saveToFile()
            })
        }
        .width('100%')
      } else {
        // Citation formats: Copy as Plain Text + Copy as Rich Text + Save to File
        Row() {
          Button($r('app.string.btn_copy_plain'))
            .fontSize(13)
            .height(36)
            .backgroundColor(this.buttonSecondaryBg)
            .fontColor(this.fontPrimary)
            .layoutWeight(1)
            .borderRadius(8)
            .onClick(() => {
              this.copyToClipboard()
            })
          Blank().width(6)
          Button($r('app.string.btn_copy_rich'))
            .fontSize(13)
            .height(36)
            .backgroundColor(this.buttonSecondaryBg)
            .fontColor(this.fontPrimary)
            .layoutWeight(1)
            .borderRadius(8)
            .onClick(() => {
              this.copyToClipboardHtml()
            })
          Blank().width(6)
          Button($r('app.string.btn_save_to_file'))
            .fontSize(13)
            .height(36)
            .backgroundColor(this.brandPrimary)
            .fontColor(this.fontOnBrand)
            .layoutWeight(1)
            .borderRadius(8)
            .enabled(!this.isSaving)
            .onClick(() => {
              this.saveToFile()
            })
        }
        .width('100%')
      }
    }
    .width('100%')
    .height('100%')
    .padding(20)
  }

  private isDataFormat(): boolean {
    return this.selectedIndex === 0 || this.selectedIndex === 9 || this.selectedIndex === 10 ||
      this.selectedIndex === 11 || this.selectedIndex === 12 || this.selectedIndex === 13 ||
      this.selectedIndex === 14 || this.selectedIndex === 15
  }

  private updatePreview(): void {
    if (this.articles.length === 0) {
      this.previewText = ''
      this.inTextCitation = ''
      return
    }
    try {
      if (this.articles.length === 1) {
        this.previewText = this.formatSingle(this.articles[0])
      } else {
        const first: string = this.formatSingle(this.articles[0])
        this.previewText = first + '\n\n' + I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.citation_preview_more').id, this.articles.length.toString())
      }
      // Calculate in-text citation
      this.inTextCitation = CitationService.formatInTextCitations(this.articles, this.selectedIndex)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `updatePreview failed: ${(e as Error).message}`)
      this.previewText = this.articles.length > 0 ? this.articles[0].title : ''
      this.inTextCitation = ''
    }
  }

  private formatSingle(article: LiteratureItem): string {
    const abbrev: boolean = this.isDataFormat() && this.useAbbrev
    switch (this.selectedIndex) {
      case 0: return CitationService.toBibtex(article, abbrev)
      case 1: return CitationService.toApa(article)
      case 2: return CitationService.toMla(article)
      case 3: return CitationService.toChicago(article)
      case 4: return CitationService.toHarvard(article)
      case 5: return CitationService.toVancouver(article)
      case 6: return CitationService.toIeee(article)
      case 7: return CitationService.toAcs(article)
      case 8: return CitationService.toGbt7714(article)
      case 9: return CitationService.toRis(article, abbrev)
      case 10: return CitationService.toEndnoteXml(article, abbrev)
      case 11: return CitationService.toCslJson(article, abbrev)
      case 12: return CitationService.toRefer(article, abbrev)
      case 13: return CitationService.toRefWorks(article, abbrev)
      case 14: return CitationService.toMods(article, abbrev)
      case 15: return CitationService.toCoins(article, abbrev)
      case 16: return CitationService.toPlainTextSingle(article)
      case 17: return CitationService.toNatureSingle(article)
      case 18: return CitationService.toAipSingle(article)
      case 19: return CitationService.toAmaSingle(article)
      case 20: return CitationService.toChicagoNotesSingle(article)
      case 21: return CitationService.toGbtAuthorDate(article)
      default: return ''
    }
  }

  /** Full output for all articles (used when copying or saving). */
  private getFullOutput(): string {
    return CitationService.formatArticles(this.articles, this.selectedIndex, this.isDataFormat() && this.useAbbrev)
  }

  /** HTML output for all articles (rich text). */
  private getFullOutputHtml(): string {
    return CitationService.formatArticlesHtml(this.articles, this.selectedIndex, this.isDataFormat() && this.useAbbrev)
  }

  /** Protect the UI and system pasteboard from an accidental whole-library copy. */
  private canCopyWholeResult(): boolean {
    if (this.articles.length > MAX_CLIPBOARD_ARTICLES) {
      this.saveMessage = $r('app.string.citation_clipboard_too_large')
      this.hasSaveMessage = true
      return false
    }
    return true
  }

  private copyToClipboard(): void {
    try {
      if (!this.canCopyWholeResult()) return
      const content: string = this.getFullOutput()
      if (content.length > MAX_CLIPBOARD_CHARACTERS) {
        this.saveMessage = $r('app.string.citation_clipboard_too_large')
        this.hasSaveMessage = true
        return
      }
      const pasteData: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, content)
      const sysPasteboard: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard()
      sysPasteboard.setData(pasteData).then(() => {
        this.saveMessage = $r('app.string.msg_copied_to_clipboard')
        this.hasSaveMessage = true
        hilog.info(DOMAIN, TAG, 'Citation copied to clipboard')
      }).catch((err: Error) => {
        this.saveMessage = $r('app.string.msg_copy_failed')
        this.hasSaveMessage = true
        hilog.error(DOMAIN, TAG, `Copy failed: ${err.message}`)
      })
    } catch (e) {
      this.saveMessage = $r('app.string.msg_copy_failed')
      this.hasSaveMessage = true
      hilog.error(DOMAIN, TAG, `Copy to clipboard failed: ${(e as Error).message}`)
    }
  }

  private copyToClipboardHtml(): void {
    try {
      if (!this.canCopyWholeResult()) return
      const content: string = this.getFullOutputHtml()
      if (content.length > MAX_CLIPBOARD_CHARACTERS) {
        this.saveMessage = $r('app.string.citation_clipboard_too_large')
        this.hasSaveMessage = true
        return
      }
      // Use HTML MIME type for rich text
      const pasteData: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_HTML, content)
      const sysPasteboard: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard()
      sysPasteboard.setData(pasteData).then(() => {
        this.saveMessage = $r('app.string.msg_copied_to_clipboard')
        this.hasSaveMessage = true
        hilog.info(DOMAIN, TAG, 'Citation (HTML) copied to clipboard')
      }).catch((err: Error) => {
        // Fallback to plain text
        this.copyToClipboard()
        hilog.warn(DOMAIN, TAG, `HTML copy failed, falling back to plain: ${err.message}`)
      })
    } catch (e) {
      // Fallback to plain text copy
      this.copyToClipboard()
      hilog.warn(DOMAIN, TAG, `HTML copy failed, falling back to plain: ${(e as Error).message}`)
    }
  }

  private async saveToFile(): Promise<void> {
    if (this.isSaving) {
      return
    }
    this.isSaving = true
    this.saveMessage = ''
    this.hasSaveMessage = false
    try {
      const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('context') as common.UIAbilityContext
      const ext: string = CitationService.getFileExtension(this.selectedIndex)
      const fmtName: string = this.formats[this.selectedIndex]
      let defaultName: string = 'citations' + ext

      const saveOptions: picker.DocumentSaveOptions = new picker.DocumentSaveOptions()
      saveOptions.newFileNames = [defaultName]
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context)
      const uris: Array<string> = await documentPicker.save(saveOptions)
      if (uris.length === 0) {
        this.isSaving = false
        return
      }

      const file: fs.File = fs.openSync(uris[0], fs.OpenMode.READ_WRITE)
      try {
        // Generate and write one record at a time so saving a large category
        // does not build a second whole-library string on the ArkTS heap.
        if (this.selectedIndex === 10) {
          fs.writeSync(file.fd, '<?xml version="1.0" encoding="UTF-8"?>\n<xml>\n  <records>\n')
        } else if (this.selectedIndex === 11) {
          fs.writeSync(file.fd, '[')
        } else if (this.selectedIndex === 14) {
          fs.writeSync(file.fd,
            '<?xml version="1.0" encoding="UTF-8"?>\n<modsCollection xmlns="http://www.loc.gov/mods/v3">\n')
        }
        for (let i: number = 0; i < this.articles.length; i++) {
          if (i > 0) {
            if (this.selectedIndex === 11) {
              fs.writeSync(file.fd, ',\n')
            } else if (this.selectedIndex !== 10 && this.selectedIndex !== 14) {
              fs.writeSync(file.fd, '\n\n')
            }
          }
          fs.writeSync(file.fd, this.formatSingle(this.articles[i]))
          if ((i + 1) % 100 === 0) {
            await new Promise<void>((resolve: () => void): void => {
              setTimeout(resolve, 0)
            })
          }
        }
        if (this.selectedIndex === 10) {
          fs.writeSync(file.fd, '\n  </records>\n</xml>')
        } else if (this.selectedIndex === 11) {
          fs.writeSync(file.fd, ']')
        } else if (this.selectedIndex === 14) {
          fs.writeSync(file.fd, '\n</modsCollection>')
        }
      } finally {
        fs.closeSync(file.fd)
      }

      this.saveMessage = I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.citation_saved_format').id, this.articles.length.toString(), fmtName)
      this.hasSaveMessage = true
      hilog.info(DOMAIN, TAG, `Citations saved to ${uris[0]}`)
    } catch (e) {
      this.saveMessage = $r('app.string.citation_save_failed')
      this.hasSaveMessage = true
      hilog.error(DOMAIN, TAG, `Save to file failed: ${(e as Error).message}`)
    }
    this.isSaving = false
  }
}
