import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { RssFeed } from '../model/RssFeed'
import { DBHelper } from '../model/DBHelper'
import { validFeedAddress } from '../utils/FeedAddress'
import { PreferencesUtil } from '../utils/PreferencesUtil'

@CustomDialog
struct EditFeedDialog {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  controller: CustomDialogController
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeDialogBackground') dialogBackground: string = ''
  @State urlInput: string = ''
  @State duplicateUrl: boolean = false
  @State original: RssFeed | null = null
  @State busy: boolean = false
  @State error: string = ''
  private epoch: number = 0
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  @State nameInput: string = ''
  @State unreadRetentionDays: number = 30
  @State readRetentionDays: number = 3
  @State refreshIntervalMinutes: number = 60
  getFeedId: () => number = () => 0
  onFeedUpdated: (id: number, title: string) => void = () => {}

  aboutToAppear(): void {
    this.loadFeed()
  }

  aboutToDisappear(): void {
    this.epoch++
  }

  private async loadFeed(): Promise<void> {
    const targetId: number = this.getFeedId()
    const ticket = ++this.epoch
    this.busy = true
    this.error = ''
    this.duplicateUrl = false
    this.original = null
    try {
      const feeds = await DBHelper.queryAllFeeds()
      if (ticket !== this.epoch) return
      const source = feeds.find((row: RssFeed) => row.id === targetId)
      if (!source || this.getFeedId() !== targetId) throw new Error('Missing feed')
      this.original = source
      this.urlInput = source.url
      this.nameInput = source.title
      this.unreadRetentionDays = source.unreadRetentionDays
      this.readRetentionDays = source.readRetentionDays
      this.refreshIntervalMinutes = source.refreshIntervalMinutes
    } catch (_) {
      if (ticket === this.epoch) this.error = this.zh ? '未能加载订阅，请重试' : 'Could not load this feed. Retry.'
    } finally {
      if (ticket === this.epoch) this.busy = false
    }
  }

  @Builder
  private feedForm() {
    Column() {
      Text($r('app.string.dialog_edit_subscription_title'))
        .fontSize(this.ui.heading)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 16 })

      Scroll() {
        Column() {
          Text($r('app.string.label_feed_name')).fontSize(this.ui.secondary).fontColor(this.fontSecondary)
            .width('100%').margin({ bottom: 6 })
          TextInput({ placeholder: $r('app.string.label_feed_name'), text: this.nameInput })
            .fontSize(this.ui.body)
            .height(this.ui.control)
            .padding({ left: 12, right: 12 })
            .backgroundColor(this.inputBackground)
            .borderRadius(8)
            .onChange((value: string) => {
              this.nameInput = value
            })

          Text($r('app.string.label_rss_url')).fontSize(this.ui.secondary).fontColor(this.fontSecondary)
            .width('100%').margin({ top: 12 })
          TextInput({ placeholder: $r('app.string.label_rss_url'), text: this.urlInput })
            .fontSize(this.ui.body)
            .height(this.ui.control)
            .padding({ left: 12, right: 12 })
            .backgroundColor(this.inputBackground)
            .borderRadius(8)
            .margin({ top: 8 })
            .onChange((value: string) => {
              this.urlInput = value
              this.duplicateUrl = false
              this.error = ''
            })

          if (this.original && !validFeedAddress(this.urlInput)) {
            Text(this.zh ? '请输入完整的 http:// 或 https:// 地址' : 'Enter a complete http:// or https:// address.')
              .fontSize(this.ui.secondary).fontColor(this.fontError).width('100%').margin({ top: 6 })
          }
          if (this.original && this.urlInput !== this.original.url) {
            Button(this.zh ? '恢复原地址' : 'Restore original URL').height(this.ui.control).fontSize(this.ui.secondary)
              .fontColor(this.brandPrimary).backgroundColor(Color.Transparent)
              .onClick(() => {
                if (this.original) this.urlInput = this.original.url
                this.duplicateUrl = false
                this.error = ''
              })
          }
          if (this.duplicateUrl) {
            Text($r('app.string.err_save_feed_exists'))
              .fontColor(this.fontError)
              .fontSize(this.ui.secondary)
              .margin({ top: 6 })
          }

          Divider()
            .margin({ top: 16, bottom: 12 })

          Text($r('app.string.label_article_retention'))
            .fontSize(this.ui.title)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.fontPrimary)
            .margin({ bottom: 8 })

          Row() {
            Text($r('app.string.label_unread_retention'))
              .fontSize(this.ui.body)
              .fontColor(this.fontSecondary)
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
          .alignItems(VerticalAlign.Center)
          .margin({ bottom: 8 })

          Row() {
            Text($r('app.string.label_read_retention'))
              .fontSize(this.ui.body)
              .fontColor(this.fontSecondary)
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
          .alignItems(VerticalAlign.Center)

          Divider()
            .margin({ top: 16, bottom: 12 })

          Text($r('app.string.label_update_frequency'))
            .fontSize(this.ui.title)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.fontPrimary)
            .margin({ bottom: 8 })

          Row() {
            Text($r('app.string.label_refresh_interval'))
              .fontSize(this.ui.body)
              .fontColor(this.fontSecondary)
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
          .alignItems(VerticalAlign.Center)
        }.width('100%').enabled(!this.busy && !!this.original)
      }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto)

      if (this.error) {
        Row({ space: 6 }) {
          Text(this.error).fontColor(this.fontError).fontSize(this.ui.caption).layoutWeight(1)
          Button(this.zh ? '重新加载' : 'Reload').fontColor(this.brandPrimary).backgroundColor(Color.Transparent)
            .height(this.ui.control).fontSize(this.ui.caption).enabled(!this.busy).onClick(() => { this.loadFeed() })
        }.width('100%')
      }
      Row() {
        Button($r('app.string.btn_cancel'))
          .enabled(!this.busy || !this.original)
          .fontSize(this.ui.body)
          .layoutWeight(1)
          .backgroundColor(this.buttonSecondaryBg)
          .fontColor(this.fontPrimary)
          .onClick(() => {
            this.controller.close()
          })

        Button($r('app.string.btn_save'))
          .enabled(!this.busy && !!this.original && validFeedAddress(this.urlInput) && !this.duplicateUrl)
          .fontSize(this.ui.body)
          .layoutWeight(1)
          .backgroundColor(this.brandPrimary)
          .fontColor(this.fontOnBrand)
          .margin({ left: 12 })
          .onClick(() => {
            if (this.original && this.original.id === this.getFeedId() && validFeedAddress(this.urlInput)) {
              this.confirmSave()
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
        if (!this.busy || !this.original) this.controller.close()
      })
      this.feedForm()
    }.width('100%').height('100%')
      .padding({ top: this.fold.top, left: this.fold.left, bottom: this.fold.bottom, right: this.fold.right })
  }

  private async confirmSave(): Promise<void> {
    if (this.busy) return
    this.busy = true
    const ticket = this.epoch
    const expected = this.original
    const targetId: number = this.getFeedId()
    const address = this.urlInput.trim()
    const name = this.nameInput.trim()
    this.error = ''
    try {
      const feeds = await DBHelper.queryAllFeeds()
      if (ticket !== this.epoch || this.getFeedId() !== targetId) return
      const row = feeds.find((feed: RssFeed) => feed.id === targetId)
      if (!row) throw new Error('Missing feed')
      row.title = name || row.title
      if (address && address !== row.url) {
        row.url = address
        row.etag = ''
        row.lastModified = ''
        row.lastSyncTime = 0
        row.notModifiedStreak = 0
      }
      row.unreadRetentionDays = this.unreadRetentionDays
      row.readRetentionDays = this.readRetentionDays
      row.refreshIntervalMinutes = this.refreshIntervalMinutes
      if (!await DBHelper.updateFeed(row, expected)) {
        if (ticket === this.epoch) this.duplicateUrl = true
        return
      }
      this.onFeedUpdated(targetId, row.title)
      if (ticket === this.epoch && this.getFeedId() === targetId) this.controller.close()
    } catch (e) {
      if (ticket !== this.epoch) return
      this.error = (e as Error).message === 'Feed changed' ?
        (this.zh ? '订阅已在其他位置修改，请重新加载' : 'This feed changed elsewhere. Reload first.') :
        (this.zh ? '保存失败，已保留输入，请重试' : 'Save failed. Your changes are still here. Retry.')
    } finally {
      if (ticket === this.epoch) this.busy = false
    }
  }
}

export { EditFeedDialog }
