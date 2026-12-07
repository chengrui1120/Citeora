import { RssFeed } from '../model/RssFeed'
import { DBHelper } from '../model/DBHelper'

@CustomDialog
struct EditFeedDialog {
  controller: CustomDialogController
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeDialogBackground') dialogBackground: string = ''
  @State urlInput: string = ''
  @State nameInput: string = ''
  @State unreadRetentionDays: number = 30
  @State readRetentionDays: number = 3
  @State refreshIntervalMinutes: number = 60
  getFeedId: () => number = () => 0
  onFeedUpdated: () => void = () => {}

  aboutToAppear(): void {
    this.loadFeed()
  }

  private async loadFeed(): Promise<void> {
    const targetId: number = this.getFeedId()
    const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
    for (let i = 0; i < feeds.length; i++) {
      if (feeds[i].id === targetId) {
        this.urlInput = feeds[i].url
        this.nameInput = feeds[i].title
        this.unreadRetentionDays = feeds[i].unreadRetentionDays
        this.readRetentionDays = feeds[i].readRetentionDays
        this.refreshIntervalMinutes = feeds[i].refreshIntervalMinutes
        break
      }
    }
  }

  build() {
    Column() {
      Text($r('app.string.dialog_edit_subscription_title'))
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 16 })

      TextInput({ placeholder: $r('app.string.label_feed_name'), text: this.nameInput })
        .fontSize(14)
        .height(40)
        .padding({ left: 12, right: 12 })
        .backgroundColor(this.inputBackground)
        .borderRadius(8)
        .onChange((value: string) => {
          this.nameInput = value
        })

      TextInput({ placeholder: $r('app.string.label_rss_url'), text: this.urlInput })
        .fontSize(14)
        .height(40)
        .padding({ left: 12, right: 12 })
        .backgroundColor(this.inputBackground)
        .borderRadius(8)
        .margin({ top: 8 })
        .onChange((value: string) => {
          this.urlInput = value
        })

      Divider()
        .margin({ top: 16, bottom: 12 })

      Text($r('app.string.label_article_retention'))
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 8 })

      Row() {
        Text($r('app.string.label_unread_retention'))
          .fontSize(14)
          .fontColor(this.fontSecondary)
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
          .fontColor(this.fontSecondary)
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
        .margin({ top: 16, bottom: 12 })

      Text($r('app.string.label_update_frequency'))
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 8 })

      Row() {
        Text($r('app.string.label_refresh_interval'))
          .fontSize(14)
          .fontColor(this.fontSecondary)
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

        Button($r('app.string.btn_save'))
          .fontSize(14)
          .layoutWeight(1)
          .backgroundColor(this.brandPrimary)
          .fontColor(this.fontOnBrand)
          .margin({ left: 12 })
          .onClick(() => {
            this.confirmSave()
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

  private async confirmSave(): Promise<void> {
    const targetId: number = this.getFeedId()
    const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
    for (let i = 0; i < feeds.length; i++) {
      if (feeds[i].id === targetId) {
        feeds[i].title = this.nameInput.trim().length > 0 ? this.nameInput.trim() : feeds[i].title
        feeds[i].url = this.urlInput.trim().length > 0 ? this.urlInput.trim() : feeds[i].url
        feeds[i].unreadRetentionDays = this.unreadRetentionDays
        feeds[i].readRetentionDays = this.readRetentionDays
        feeds[i].refreshIntervalMinutes = this.refreshIntervalMinutes
        await DBHelper.updateFeed(feeds[i])
        break
      }
    }
    this.onFeedUpdated()
    this.controller.close()
  }
}

export { EditFeedDialog }
