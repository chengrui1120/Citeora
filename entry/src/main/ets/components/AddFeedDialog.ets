import { RssFeed } from '../model/RssFeed'
import { DBHelper } from '../model/DBHelper'
import { RssParser } from '../services/RssParser'
import { I18nUtil } from '../utils/I18nUtil'

@CustomDialog
struct AddFeedDialog {
  controller: CustomDialogController
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeDialogBackground') dialogBackground: string = ''
  @State urlInput: string = ''
  @State nameInput: string = ''
  @State isLoading: boolean = false
  @State errorMsg: string = ''
  @State unreadRetentionDays: number = 30
  @State readRetentionDays: number = 3
  @State refreshIntervalMinutes: number = 60
  onFeedAdded: (feedId: number) => void = (_feedId: number) => {}

  build() {
    Column() {
      Text($r('app.string.dialog_add_subscription_title'))
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 16 })

      TextInput({ placeholder: $r('app.string.ph_enter_rss_url'), text: this.urlInput })
        .fontSize(14)
        .height(40)
        .padding({ left: 12, right: 12 })
        .backgroundColor(this.inputBackground)
        .borderRadius(8)
        .onChange((value: string) => {
          this.urlInput = value
        })

      TextInput({ placeholder: $r('app.string.ph_feed_name_optional'), text: this.nameInput })
        .fontSize(14)
        .height(40)
        .padding({ left: 12, right: 12 })
        .backgroundColor(this.inputBackground)
        .borderRadius(8)
        .margin({ top: 8 })
        .onChange((value: string) => {
          this.nameInput = value
        })

      if (this.errorMsg.length > 0) {
        Text(this.errorMsg)
          .fontSize(13)
          .fontColor(this.fontError)
          .margin({ top: 8 })
      }

      if (this.isLoading) {
        Row() {
          LoadingProgress()
            .width(20)
            .height(20)
          Text($r('app.string.msg_fetching_feed'))
            .fontSize(14)
            .fontColor(this.fontSecondary)
            .margin({ left: 8 })
        }
        .margin({ top: 12 })
      }

      Divider()
        .color(this.dividerColor)
        .margin({ top: 16, bottom: 12 })

      Text($r('app.string.label_article_retention'))
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 8 })

      Row() {
        Text($r('app.string.label_unread_retention'))
          .fontSize(14)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
        Row() {
          Button('-')
            .fontSize(14)
            .width(32)
            .height(32)
            .padding(0)
            .backgroundColor(this.buttonSecondaryBg)
            .fontColor(this.fontPrimary)
            .onClick(() => {
              if (this.unreadRetentionDays > 1) {
                this.unreadRetentionDays--
              }
            })
          Row() {
            Text(`${this.unreadRetentionDays}`)
              .fontSize(14)
              .fontColor(this.fontPrimary)
            Text($r('app.string.unit_days'))
              .fontSize(14)
              .fontColor(this.fontPrimary)
          }
          .width(60)
          .justifyContent(FlexAlign.Center)
          Button('+')
            .fontSize(14)
            .width(32)
            .height(32)
            .padding(0)
            .backgroundColor(this.buttonSecondaryBg)
            .fontColor(this.fontPrimary)
            .onClick(() => {
              if (this.unreadRetentionDays < 365) {
                this.unreadRetentionDays++
              }
            })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .margin({ bottom: 8 })

      Row() {
        Text($r('app.string.label_read_retention'))
          .fontSize(14)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
        Row() {
          Button('-')
            .fontSize(14)
            .width(32)
            .height(32)
            .padding(0)
            .backgroundColor(this.buttonSecondaryBg)
            .fontColor(this.fontPrimary)
            .onClick(() => {
              if (this.readRetentionDays > 1) {
                this.readRetentionDays--
              }
            })
          Row() {
            Text(`${this.readRetentionDays}`)
              .fontSize(14)
              .fontColor(this.fontPrimary)
            Text($r('app.string.unit_days'))
              .fontSize(14)
              .fontColor(this.fontPrimary)
          }
          .width(60)
          .justifyContent(FlexAlign.Center)
          Button('+')
            .fontSize(14)
            .width(32)
            .height(32)
            .padding(0)
            .backgroundColor(this.buttonSecondaryBg)
            .fontColor(this.fontPrimary)
            .onClick(() => {
              if (this.readRetentionDays < 365) {
                this.readRetentionDays++
              }
            })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Divider()
        .color(this.dividerColor)
        .margin({ top: 16, bottom: 12 })

      Text($r('app.string.label_update_frequency'))
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 8 })

      Row() {
        Text($r('app.string.label_refresh_interval'))
          .fontSize(14)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
        Row() {
          Button('-')
            .fontSize(14)
            .width(32)
            .height(32)
            .padding(0)
            .backgroundColor(this.buttonSecondaryBg)
            .fontColor(this.fontPrimary)
            .onClick(() => {
              if (this.refreshIntervalMinutes > 5) {
                this.refreshIntervalMinutes -= 5
              }
            })
          Row() {
            Text(`${this.refreshIntervalMinutes}`)
              .fontSize(14)
              .fontColor(this.fontPrimary)
            Text($r('app.string.unit_minutes'))
              .fontSize(14)
              .fontColor(this.fontPrimary)
          }
          .width(72)
          .justifyContent(FlexAlign.Center)
          Button('+')
            .fontSize(14)
            .width(32)
            .height(32)
            .padding(0)
            .backgroundColor(this.buttonSecondaryBg)
            .fontColor(this.fontPrimary)
            .onClick(() => {
              if (this.refreshIntervalMinutes < 1440) {
                this.refreshIntervalMinutes += 5
              }
            })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Row() {
        Button($r('app.string.btn_cancel'))
          .fontSize(14)
          .layoutWeight(1)
          .backgroundColor(this.buttonSecondaryBg)
          .fontColor(this.fontPrimary)
          .onClick(() => {
            this.controller.close()
          })

        Button($r('app.string.btn_add'))
          .fontSize(14)
          .layoutWeight(1)
          .backgroundColor(this.brandPrimary)
          .fontColor(this.fontOnBrand)
          .enabled(!this.isLoading)
          .margin({ left: 12 })
          .onClick(() => {
            this.confirmAdd()
          })
      }
      .width('100%')
      .margin({ top: 20 })
    }
    .width('90%')
    .constraintSize({ minWidth: 280, maxWidth: 360 })
    .padding(24)
    .backgroundColor(this.dialogBackground)
    .borderRadius(16)
  }

  private async confirmAdd(): Promise<void> {
    const url: string = this.urlInput.trim()
    if (url.length === 0) {
      this.errorMsg = I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.err_enter_rss_url').id)
      return
    }
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      this.errorMsg = I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.err_url_must_http').id)
      return
    }

    this.errorMsg = ''
    this.isLoading = true

    try {
      const parser: RssParser = new RssParser()
      const result = await parser.fetchFeed(url)

      const feed: RssFeed = new RssFeed()
      feed.url = url
      feed.title = this.nameInput.trim().length > 0 ? this.nameInput.trim() : (result.feedTitle.length > 0 ? result.feedTitle : url)
      feed.description = result.feedDescription
      feed.link = result.feedLink
      feed.lastSyncTime = Date.now()
      feed.unreadRetentionDays = this.unreadRetentionDays
      feed.readRetentionDays = this.readRetentionDays
      feed.refreshIntervalMinutes = this.refreshIntervalMinutes

      const feedId: number = await DBHelper.insertFeed(feed)
      if (feedId > 0) {
        feed.id = feedId
        for (let i = 0; i < result.articles.length; i++) {
          const article = result.articles[i]
          article.feedId = feedId
          article.contentFingerprint = RssParser.generateFingerprint(article.title, article.author, article.publishDate)
          await DBHelper.insertArticle(article)
        }
        this.isLoading = false
        this.onFeedAdded(feedId)
        this.controller.close()
      } else {
        this.isLoading = false
        this.errorMsg = I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.err_save_feed_exists').id)
      }
    } catch (e) {
      this.isLoading = false
      this.errorMsg = I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.err_fetch_feed_failed').id, (e as Error).message)
    }
  }
}

export { AddFeedDialog }
