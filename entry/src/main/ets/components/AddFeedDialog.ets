import { validFeedAddress } from '../utils/FeedAddress'
import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { RssFeed } from '../model/RssFeed'
import { DBHelper } from '../model/DBHelper'
import { RssParser } from '../services/RssParser'
import { I18nUtil } from '../utils/I18nUtil'

@CustomDialog
struct AddFeedDialog {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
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
  private addAttempt: number = 0
  @State errorMsg: string = ''
  @State unreadRetentionDays: number = 30
  @State readRetentionDays: number = 3
  @State refreshIntervalMinutes: number = 60
  onFeedAdded: (feedId: number) => void = (_feedId: number) => {}

  @Builder
  private feedForm() {
    Column() {
      Text($r('app.string.dialog_add_subscription_title'))
        .fontSize(this.ui.heading)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 16 })

      Scroll() {
        Column() {
          TextInput({ placeholder: $r('app.string.ph_enter_rss_url'), text: this.urlInput })
            .enabled(!this.isLoading)
            .fontSize(this.ui.body)
            .height(this.ui.control)
            .padding({ left: 12, right: 12 })
            .backgroundColor(this.inputBackground)
            .borderRadius(8)
            .onChange((value: string) => {
              this.urlInput = value
            })

          TextInput({ placeholder: $r('app.string.ph_feed_name_optional'), text: this.nameInput })
            .enabled(!this.isLoading)
            .fontSize(this.ui.body)
            .height(this.ui.control)
            .padding({ left: 12, right: 12 })
            .backgroundColor(this.inputBackground)
            .borderRadius(8)
            .margin({ top: 8 })
            .onChange((value: string) => {
              this.nameInput = value
            })

          if (this.errorMsg.length > 0) {
            Text(this.errorMsg)
              .fontSize(this.ui.secondary)
              .fontColor(this.fontError)
              .margin({ top: 8 })
          }

          if (this.isLoading) {
            Row() {
              LoadingProgress()
                .width(20)
                .height(20)
              Text($r('app.string.msg_fetching_feed'))
                .fontSize(this.ui.body)
                .fontColor(this.fontSecondary)
                .margin({ left: 8 })
            }
            .margin({ top: 12 })
          }

          Divider()
            .color(this.dividerColor)
            .margin({ top: 16, bottom: 12 })

          Text($r('app.string.label_article_retention'))
            .fontSize(this.ui.title)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.fontPrimary)
            .margin({ bottom: 8 })

          Row() {
            Text($r('app.string.label_unread_retention'))
              .fontSize(this.ui.body)
              .fontColor(this.fontPrimary)
              .layoutWeight(1)
            Row() {
              Button('-')
                .fontSize(this.ui.body)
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
                  .fontSize(this.ui.body)
                  .fontColor(this.fontPrimary)
                Text($r('app.string.unit_days'))
                  .fontSize(this.ui.body)
                  .fontColor(this.fontPrimary)
              }
              .width(60)
              .justifyContent(FlexAlign.Center)
              Button('+')
                .fontSize(this.ui.body)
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
          .enabled(!this.isLoading)
          .alignItems(VerticalAlign.Center)
          .margin({ bottom: 8 })

          Row() {
            Text($r('app.string.label_read_retention'))
              .fontSize(this.ui.body)
              .fontColor(this.fontPrimary)
              .layoutWeight(1)
            Row() {
              Button('-')
                .fontSize(this.ui.body)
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
                  .fontSize(this.ui.body)
                  .fontColor(this.fontPrimary)
                Text($r('app.string.unit_days'))
                  .fontSize(this.ui.body)
                  .fontColor(this.fontPrimary)
              }
              .width(60)
              .justifyContent(FlexAlign.Center)
              Button('+')
                .fontSize(this.ui.body)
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
          .enabled(!this.isLoading)
          .alignItems(VerticalAlign.Center)

          Divider()
            .color(this.dividerColor)
            .margin({ top: 16, bottom: 12 })

          Text($r('app.string.label_update_frequency'))
            .fontSize(this.ui.title)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.fontPrimary)
            .margin({ bottom: 8 })

          Row() {
            Text($r('app.string.label_refresh_interval'))
              .fontSize(this.ui.body)
              .fontColor(this.fontPrimary)
              .layoutWeight(1)
            Row() {
              Button('-')
                .fontSize(this.ui.body)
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
                  .fontSize(this.ui.body)
                  .fontColor(this.fontPrimary)
                Text($r('app.string.unit_minutes'))
                  .fontSize(this.ui.body)
                  .fontColor(this.fontPrimary)
              }
              .width(72)
              .justifyContent(FlexAlign.Center)
              Button('+')
                .fontSize(this.ui.body)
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
          .enabled(!this.isLoading)
          .alignItems(VerticalAlign.Center)
        }.width('100%')
      }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto)

      Row() {
        Button($r('app.string.btn_cancel'))
          .fontSize(this.ui.body)
          .layoutWeight(1)
          .backgroundColor(this.buttonSecondaryBg)
          .fontColor(this.fontPrimary)
          .onClick(() => {
            this.invalidateAdd()
            this.controller.close()
          })

        Button($r('app.string.btn_add'))
          .fontSize(this.ui.body)
          .layoutWeight(1)
          .backgroundColor(this.brandPrimary)
          .fontColor(this.fontOnBrand)
          .enabled(!this.isLoading)
          .margin({ left: 12 })
          .onClick(() => {
            if (!validFeedAddress(this.urlInput)) {
              this.errorMsg = I18nUtil.getString(this.getUIContext().getHostContext() as Context,
                this.urlInput.trim() ? $r('app.string.err_url_must_http').id : $r('app.string.err_enter_rss_url').id)
            } else {
              this.confirmAdd()
            }
          })
      }
      .width('100%')
      .margin({ top: 20 })
    }
    .width('90%')
    .height('94%').constraintSize({ maxWidth: 400, maxHeight: 540 })
    .padding(this.ui.gutter)
    .backgroundColor(this.dialogBackground)
    .borderRadius(16)
  }

  build() {
    Stack() {
      Column().width('100%').height('100%').onClick(() => {
        this.invalidateAdd()
        this.controller.close()
      })
      this.feedForm()
    }.width('100%').height('100%')
      .padding({ top: this.fold.top, left: this.fold.left, bottom: this.fold.bottom, right: this.fold.right })
  }

  private async confirmAdd(): Promise<void> {
    if (this.isLoading) return
    const url: string = this.urlInput.trim()
    if (url.length === 0) {
      this.errorMsg = I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.err_enter_rss_url').id)
      return
    }
    if (!/^https?:\/\//i.test(url)) {
      this.errorMsg = I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.err_url_must_http').id)
      return
    }

    this.errorMsg = ''
    // Take all choices from the same submission, before the network wait.
    const name: string = this.nameInput.trim()
    const feed: RssFeed = new RssFeed()
    feed.url = url
    feed.unreadRetentionDays = this.unreadRetentionDays
    feed.readRetentionDays = this.readRetentionDays
    feed.refreshIntervalMinutes = this.refreshIntervalMinutes
    this.isLoading = true
    const attempt: number = (this.addAttempt ?? 0) + 1
    this.addAttempt = attempt
    const cancelled = (): boolean => attempt !== this.addAttempt

    try {
      const parser: RssParser = new RssParser()
      const result = await parser.fetchFeed(url)
      if (cancelled()) return

      feed.title = name.length > 0 ? name : (result.feedTitle.length > 0 ? result.feedTitle : url)
      feed.description = result.feedDescription
      feed.link = result.feedLink
      feed.lastSyncTime = Date.now()

      for (let i = 0; i < result.articles.length; i++) {
        const article = result.articles[i]
        article.contentFingerprint = RssParser.generateFingerprint(article.title, article.author, article.publishDate)
      }
      const feedId: number = await DBHelper.insertFeed(feed, result.articles, cancelled)
      if (cancelled()) return
      if (feedId > 0) {
        this.isLoading = false
        this.onFeedAdded(feedId)
        this.controller.close()
      } else {
        this.isLoading = false
        this.errorMsg = I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.err_save_feed_exists').id)
      }
    } catch (e) {
      if (cancelled()) return
      this.isLoading = false
      this.errorMsg = I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.err_fetch_feed_failed').id, (e as Error).message)
    }
  }

  private invalidateAdd(): void {
    this.addAttempt++
    this.isLoading = false
  }

  aboutToDisappear(): void {
    this.invalidateAdd()
  }
}

export { AddFeedDialog }
