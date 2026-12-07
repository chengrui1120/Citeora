import { common, Want } from '@kit.AbilityKit'
import { deviceInfo } from '@kit.BasicServicesKit'

@CustomDialog
export struct HelpGuideDialog {
  @Prop firstRun: boolean = false
  @State currentPage: number = 0
  private isPcDevice: boolean = deviceInfo.deviceType === '2in1' || deviceInfo.deviceType === 'pc'

  @StorageLink('themeDialogBackground') dialogBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeFontWarning') fontWarning: string = ''
  @StorageLink('themeAccentBackground') accentBackground: string = ''
  @StorageLink('themeAccentBackgroundLight') accentBackgroundLight: string = ''
  @StorageLink('themeWarningBackground') warningBackground: string = ''
  @StorageLink('themeTransparent') transparent: string = ''

  onFinished: () => void = () => {}
  controller: CustomDialogController = new CustomDialogController({
    builder: HelpGuideDialog()
  })

  build() {
    Column() {
      Row() {
        Column() {
          Row({ space: 8 }) {
            Text($r('app.string.dialog_help_title'))
              .fontSize(20)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.fontPrimary)
            if (this.firstRun) {
              Text($r('app.string.help_first_run_badge'))
                .fontSize(10)
                .fontColor(this.fontAccent)
                .backgroundColor(this.accentBackground)
                .borderRadius(10)
                .padding({ left: 8, right: 8, top: 3, bottom: 3 })
            }
          }
          .width('100%')

          Text($r('app.string.help_subtitle'))
            .fontSize(12)
            .fontColor(this.fontSecondary)
            .margin({ top: 5 })
            .width('100%')
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Row() {
          Text('✕')
            .fontSize(13)
            .fontColor(this.fontSecondary)
        }
        .width(28)
        .height(28)
        .borderRadius(14)
        .backgroundColor(this.accentBackground)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.onFinished()
          this.controller.close()
        })
      }
      .width('100%')
      .margin({ bottom: 16 })

      Divider().color(this.dividerColor)

      Row() {
        Column({ space: 6 }) {
          this.NavButton($r('app.string.help_quick_start'), 0)
          this.NavButton($r('app.string.help_import_migration'), 1)
          this.NavButton($r('app.string.help_organization'), 2)
          this.NavButton($r('app.string.help_websites_subscriptions'), 3)
          this.NavButton($r('app.string.help_pdf_reading'), 4)
          this.NavButton($r('app.string.help_files_trash'), 5)
          this.NavButton($r('app.string.help_faq'), 6)
        }
        .width(148)
        .height('100%')
        .padding({ top: 14, right: 14 })
        .alignItems(HorizontalAlign.Start)

        Divider()
          .vertical(true)
          .height('100%')
          .color(this.dividerColor)

        Scroll() {
          Column() {
            if (this.currentPage === 0) {
              this.QuickStartPage()
            } else if (this.currentPage === 1) {
              this.ImportPage()
            } else if (this.currentPage === 2) {
              this.OrganizePage()
            } else if (this.currentPage === 3) {
              this.WebsiteAndFeedPage()
            } else if (this.currentPage === 4) {
              this.ReaderPage()
            } else if (this.currentPage === 5) {
              this.StoragePage()
            } else {
              this.TroubleshootingPage()
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding({ left: 22, right: 8, top: 14, bottom: 20 })
        }
        .layoutWeight(1)
        .height('100%')
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
      }
      .width('100%')
      .height(470)

    }
    .width('90%')
    .constraintSize({ minWidth: 300, maxWidth: 760 })
    .padding({ left: 24, right: 24, top: 22, bottom: 10 })
    .backgroundColor(this.dialogBackground)
    .borderRadius(16)
  }

  @Builder
  private NavButton(label: ResourceStr, page: number) {
    Button(label)
      .fontSize(12)
      .fontWeight(this.currentPage === page ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.currentPage === page ? this.fontAccent : this.fontSecondary)
      .backgroundColor(this.currentPage === page ? this.accentBackground : this.transparent)
      .borderRadius(6)
      .height(34)
      .width('100%')
      .padding({ left: 12, right: 8 })
      .onClick(() => {
        this.currentPage = page
      })
  }

  @Builder
  private PageTitle(title: ResourceStr, subtitle: ResourceStr) {
    Text(title)
      .fontSize(18)
      .fontWeight(FontWeight.Bold)
      .fontColor(this.fontPrimary)
      .width('100%')
    Text(subtitle)
      .fontSize(12)
      .fontColor(this.fontSecondary)
      .lineHeight(19)
      .width('100%')
      .margin({ top: 5, bottom: 16 })
  }

  @Builder
  private SectionTitle(title: ResourceStr) {
    Text(title)
      .fontSize(14)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.fontPrimary)
      .width('100%')
      .margin({ top: 10, bottom: 6 })
  }

  @Builder
  private GuideText(text: ResourceStr) {
    Text(text)
      .fontSize(12)
      .fontColor(this.fontSecondary)
      .lineHeight(20)
      .width('100%')
      .margin({ bottom: 5 })
  }

  @Builder
  private Step(number: string, title: ResourceStr, detail: ResourceStr) {
    Row() {
      Text(number)
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontOnBrand)
        .textAlign(TextAlign.Center)
        .width(22)
        .height(22)
        .borderRadius(11)
        .backgroundColor(this.brandPrimary)
        .margin({ right: 10, top: 1 })
      Column() {
        Text(title)
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary)
          .width('100%')
        Text(detail)
          .fontSize(12)
          .fontColor(this.fontSecondary)
          .lineHeight(19)
          .width('100%')
          .margin({ top: 3 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
    .margin({ bottom: 12 })
  }

  @Builder
  private Notice(title: ResourceStr, detail: ResourceStr, warning: boolean = false) {
    Column() {
      Text(title)
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(warning ? this.fontWarning : this.fontAccent)
        .width('100%')
      Text(detail)
        .fontSize(11)
        .fontColor(this.fontSecondary)
        .lineHeight(18)
        .width('100%')
        .margin({ top: 3 })
    }
    .width('100%')
    .padding(12)
    .backgroundColor(warning ? this.warningBackground : this.accentBackgroundLight)
    .borderRadius(7)
    .margin({ top: 6, bottom: 10 })
  }

  @Builder
  private QuickStartPage() {
    this.PageTitle($r('app.string.help_quick_start'), $r('app.string.help_qstart_subtitle'))
    if (this.firstRun && !this.isPcDevice) {
      this.Notice($r('app.string.storage_non_pc_notice'),
        $r('app.string.storage_non_pc_notice_detail'))
    }
    this.Step('1', $r('app.string.help_qstart_step1_title'), $r('app.string.help_qstart_step1_detail'))
    this.Step('2', $r('app.string.help_qstart_step2_title'), $r('app.string.help_qstart_step2_detail'))
    this.Step('3', $r('app.string.help_qstart_step3_title'), $r('app.string.help_qstart_step3_detail'))
    this.Step('4', $r('app.string.help_qstart_step4_title'), $r('app.string.help_qstart_step4_detail'))
    this.Notice($r('app.string.help_qstart_notice_title'), $r('app.string.help_qstart_notice_detail'))
  }

  @Builder
  private ImportPage() {
    this.PageTitle($r('app.string.help_import_migration'), $r('app.string.help_import_subtitle'))
    this.SectionTitle($r('app.string.help_import_section_zotero'))
    this.Step('1', $r('app.string.help_import_step1_title'), $r('app.string.help_import_step1_detail'))
    this.Step('2', $r('app.string.help_import_step2_title'), $r('app.string.help_import_step2_detail'))
    this.Step('3', $r('app.string.help_import_step3_title'), $r('app.string.help_import_step3_detail'))
    this.Step('4', $r('app.string.help_import_step4_title'), $r('app.string.help_import_step4_detail'))
    this.Notice($r('app.string.help_import_notice_title'), $r('app.string.help_import_notice_detail'), true)
    this.SectionTitle($r('app.string.help_import_section_endnote'))
    this.Step('1', $r('app.string.help_import_enl_step1_title'), $r('app.string.help_import_enl_step1_detail'))
    this.Step('2', $r('app.string.help_import_enl_step2_title'), $r('app.string.help_import_enl_step2_detail'))
    this.Step('3', $r('app.string.help_import_enl_step3_title'), $r('app.string.help_import_enl_step3_detail'))
    this.Notice($r('app.string.help_import_enl_notice_title'), $r('app.string.help_import_enl_notice_detail'), false)
    this.SectionTitle($r('app.string.help_import_section_migration'))
    this.GuideText($r('app.string.help_import_migrate_old'))
    this.GuideText($r('app.string.help_import_migrate_new'))
    this.GuideText($r('app.string.help_import_migrate_legacy'))
  }

  @Builder
  private OrganizePage() {
    this.PageTitle($r('app.string.help_organization'), $r('app.string.help_org_subtitle'))
    this.SectionTitle($r('app.string.help_org_section_category'))
    this.GuideText($r('app.string.help_org_category_text1'))
    this.GuideText($r('app.string.help_org_category_text2'))
    this.SectionTitle($r('app.string.help_org_section_list'))
    this.GuideText($r('app.string.help_org_list_text1'))
    this.GuideText($r('app.string.help_org_list_text2'))
    this.GuideText($r('app.string.help_org_list_text3'))
    this.GuideText($r('app.string.help_org_list_text4'))
    this.SectionTitle($r('app.string.help_org_section_context'))
    this.GuideText($r('app.string.help_org_context_text1'))
  }

  @Builder
  private WebsiteAndFeedPage() {
    this.PageTitle($r('app.string.help_websites_subscriptions'), $r('app.string.help_web_subtitle'))
    this.SectionTitle($r('app.string.help_web_section_website_add'))
    this.GuideText($r('app.string.help_web_website_text1'))
    this.GuideText($r('app.string.help_web_website_text2'))
    this.SectionTitle($r('app.string.help_web_section_website_import'))
    this.GuideText($r('app.string.help_web_import_text1'))
    this.GuideText($r('app.string.help_web_import_text2'))
    this.GuideText($r('app.string.help_web_import_text3'))
    this.SectionTitle($r('app.string.help_web_section_feed_manage'))
    this.GuideText($r('app.string.help_web_feed_text1'))
    this.GuideText($r('app.string.help_web_feed_text2'))
    this.SectionTitle($r('app.string.help_web_section_feed_article'))
    this.GuideText($r('app.string.help_web_article_text1'))
    this.GuideText($r('app.string.help_web_article_text2'))
    this.Notice($r('app.string.help_web_notice_title'), $r('app.string.help_web_notice_detail'))
  }

  @Builder
  private ReaderPage() {
    this.PageTitle($r('app.string.help_pdf_reading'), $r('app.string.help_pdf_subtitle'))
    this.SectionTitle($r('app.string.help_pdf_section_view'))
    this.GuideText($r('app.string.help_pdf_view_text1'))
    this.GuideText($r('app.string.help_pdf_view_text2'))
    this.SectionTitle($r('app.string.help_pdf_section_annotation'))
    this.GuideText($r('app.string.help_pdf_anno_text1'))
    this.GuideText($r('app.string.help_pdf_anno_text2'))
    this.GuideText($r('app.string.help_pdf_anno_text3'))
    this.GuideText($r('app.string.help_pdf_anno_text4'))
    this.SectionTitle($r('app.string.help_pdf_section_theme'))
    this.GuideText($r('app.string.help_pdf_theme_text1'))
  }

  @Builder
  private StoragePage() {
    this.PageTitle($r('app.string.help_files_trash'), $r('app.string.help_files_subtitle'))
    this.SectionTitle($r('app.string.help_files_section_location'))
    this.GuideText($r('app.string.help_files_location_text1'))
    this.GuideText($r('app.string.help_files_location_text2'))
    if (!this.isPcDevice) {
      this.Notice($r('app.string.storage_non_pc_notice'),
        $r('app.string.storage_non_pc_notice_detail'))
    }
    this.SectionTitle($r('app.string.help_files_section_trash'))
    this.GuideText($r('app.string.help_files_trash_text1'))
    this.GuideText($r('app.string.help_files_trash_text2'))
    this.SectionTitle($r('app.string.help_files_section_backup'))
    this.GuideText($r('app.string.help_files_backup_text1'))
  }

  @Builder
  private TroubleshootingPage() {
    this.PageTitle($r('app.string.help_faq'), $r('app.string.help_faq_subtitle'))
    this.SectionTitle($r('app.string.help_faq_section_missing'))
    this.GuideText($r('app.string.help_faq_missing_text1'))
    this.GuideText($r('app.string.help_faq_missing_text2'))
    this.GuideText($r('app.string.help_faq_missing_text3'))
    this.GuideText($r('app.string.help_faq_missing_text4'))
    this.SectionTitle($r('app.string.help_faq_section_pdf'))
    this.GuideText($r('app.string.help_faq_pdf_text1'))
    this.SectionTitle($r('app.string.help_faq_section_count'))
    this.GuideText($r('app.string.help_faq_count_text1'))
    this.SectionTitle($r('app.string.help_faq_section_unresolved'))
    this.GuideText($r('app.string.help_faq_unresolved_text1'))
  }
}
