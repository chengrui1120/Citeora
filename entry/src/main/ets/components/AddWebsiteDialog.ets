import { Website } from '../model/Website'
import { DBHelper } from '../model/DBHelper'
import { WorkspaceSessionManager as TabManager } from '../services/WorkspaceSessionManager'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0x0001
const TAG: string = 'AddWebsiteDialog'

@CustomDialog
struct AddWebsiteDialog {
  controller: CustomDialogController
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeDialogBackground') dialogBackground: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @State nameInput: string = ''
  @State urlInput: string = ''
  @State errorMsg: ResourceStr = ''
  onWebsiteAdded: (siteId: number, name: string, url: string) => void = (_siteId: number, _name: string, _url: string) => {}

  build() {
    Column() {
      Text($r('app.string.dialog_add_website_title'))
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 16 })

      TextInput({ text: this.urlInput, placeholder: $r('app.string.ph_enter_website_url') })
        .fontSize(14)
        .height(40)
        .padding({ left: 12, right: 12 })
        .backgroundColor(this.inputBackground)
        .borderRadius(8)
        .onChange((value: string) => {
          this.urlInput = value
        })
        .margin({ bottom: 8 })

      TextInput({ text: this.nameInput, placeholder: $r('app.string.ph_enter_website_name') })
        .fontSize(14)
        .height(40)
        .padding({ left: 12, right: 12 })
        .backgroundColor(this.inputBackground)
        .borderRadius(8)
        .onChange((value: string) => {
          this.nameInput = value
        })
        .margin({ bottom: this.errorMsg === '' ? 16 : 6 })

      if (this.errorMsg !== '') {
        Text(this.errorMsg)
          .fontSize(13)
          .fontColor(this.fontError)
          .margin({ bottom: 12 })
      }

      Row({ space: 12 }) {
        Button($r('app.string.btn_cancel'))
          .fontSize(14)
          .backgroundColor(this.buttonSecondaryBg)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
          .onClick(() => {
            this.controller.close()
          })
        Button($r('app.string.btn_confirm'))
          .fontSize(14)
          .backgroundColor(this.brandPrimary)
          .fontColor(this.fontOnBrand)
          .layoutWeight(1)
          .onClick(() => {
            this.confirmAddWebsite()
          })
      }
      .width('100%')
    }
    .width('90%')
    .constraintSize({ minWidth: 260, maxWidth: 320 })
    .padding(20)
    .backgroundColor(this.dialogBackground)
    .borderRadius(12)
  }

  private async confirmAddWebsite(): Promise<void> {
    const name: string = this.nameInput.trim()
    const url: string = this.urlInput.trim()
    if (name.length === 0 || url.length === 0) {
      this.errorMsg = $r('app.string.err_website_name_url_required')
      return
    }
    if (!url.toLowerCase().startsWith('https://')) {
      this.errorMsg = $r('app.string.err_website_https_required')
      return
    }
    try {
      const site: Website = new Website()
      site.name = name
      site.url = url
      const newId: number = await DBHelper.insertWebsite(site)
      hilog.info(DOMAIN, TAG, `confirmAddWebsite: id=${newId}`)
      this.controller.close()
      this.onWebsiteAdded(newId, name, url)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `confirmAddWebsite failed: ${e}`)
      this.errorMsg = $r('app.string.err_website_save_failed')
    }
  }
}

export { AddWebsiteDialog }
