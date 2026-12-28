import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { Website } from '../model/Website'
import { DBHelper } from '../model/DBHelper'
import { url } from '@kit.ArkTS'
import { KeyCode } from '@kit.InputKit'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0x0001
const TAG: string = 'AddWebsiteDialog'

@CustomDialog
struct AddWebsiteDialog {
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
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
  @State saving: boolean = false
  private closed: boolean = false
  private attempt: number = 0
  onWebsiteAdded: (siteId: number, name: string, url: string) => void = (_siteId: number, _name: string, _url: string) => {}

  aboutToAppear(): void {
    this.closed = false
    this.saving = false
  }

  aboutToDisappear(): void {
    this.closed = true
    this.attempt++
  }

  private close(): void {
    if (this.saving || this.closed) return
    this.closed = true
    this.controller.close()
  }

  private websiteUrl(value: string): string {
    const address = value.trim()
    if (!/^https:\/\/[^/?#\s\\]+(?:[/?#]|$)/i.test(address) || address.includes('\\')) return ''
    try {
      const parsed = url.URL.parseURL(address)
      return parsed.protocol === 'https:' && !!parsed.hostname && !/^\.+$/.test(parsed.hostname) ? parsed.href : ''
    } catch (_) {
      return ''
    }
  }

  @Builder
  private panel() {
    Column() {
      Text($r('app.string.dialog_add_website_title'))
        .fontSize(this.ui.heading)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 16 })

      TextInput({ text: this.urlInput, placeholder: $r('app.string.ph_enter_website_url') })
        .fontSize(this.ui.body)
        .height(40)
        .padding({ left: 12, right: 12 })
        .backgroundColor(this.inputBackground)
        .borderRadius(8)
        .onChange((value: string) => {
          this.urlInput = value
          this.errorMsg = ''
        })
        .margin({ bottom: 8 })

      TextInput({ text: this.nameInput, placeholder: $r('app.string.ph_enter_website_name') })
        .fontSize(this.ui.body)
        .height(40)
        .padding({ left: 12, right: 12 })
        .backgroundColor(this.inputBackground)
        .borderRadius(8)
        .onChange((value: string) => {
          this.nameInput = value
          this.errorMsg = ''
        })
        .enterKeyType(EnterKeyType.Done)
        .onSubmit(() => { this.confirmAddWebsite() })
        .margin({ bottom: this.errorMsg === '' ? 16 : 6 })

      if (this.errorMsg !== '') {
        Text(this.errorMsg)
          .fontSize(this.ui.secondary)
          .fontColor(this.fontError)
          .margin({ bottom: 12 })
      }

      Row({ space: 12 }) {
        Button($r('app.string.btn_cancel'))
          .fontSize(this.ui.body)
          .backgroundColor(this.buttonSecondaryBg)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
          .onClick(() => this.close())
        Button(this.saving ? $r('app.string.msg_saving') : $r('app.string.btn_confirm'))
          .fontSize(this.ui.body)
          .backgroundColor(this.brandPrimary)
          .fontColor(this.fontOnBrand)
          .layoutWeight(1)
          .onClick(() => {
            this.confirmAddWebsite()
          })
      }
      .width('100%')
    }
    .enabled(!this.saving)
    .width('90%')
    .constraintSize({ maxWidth: 320 })
    .padding(20)
    .backgroundColor(this.dialogBackground)
    .borderRadius(12)
  }

  build() {
    Stack() {
      Column().width('100%').height('100%').onClick(() => this.close())
      Scroll() {
        this.panel()
      }.constraintSize({ maxHeight: '96%' }).scrollBar(BarState.Auto)
    }.width('100%').height('100%')
    .padding({ left: this.fold.left, right: this.fold.right, top: this.fold.top, bottom: this.fold.bottom })
    .onKeyEvent((event: KeyEvent) => {
      if (event.type !== KeyType.Down || event.keyCode !== KeyCode.KEYCODE_ESCAPE) return false
      this.close()
      return true
    })
  }

  private async confirmAddWebsite(): Promise<void> {
    if (this.saving || this.closed) return
    const name = this.nameInput.trim()
    if (!name || !this.urlInput.trim()) {
      this.errorMsg = $r('app.string.err_website_name_url_required')
      return
    }
    const address = this.websiteUrl(this.urlInput)
    if (!address) {
      this.errorMsg = $r('app.string.err_website_https_required')
      return
    }
    this.saving = true
    this.errorMsg = ''
    const request = ++this.attempt
    let newId: number = 0
    try {
      const site = new Website()
      site.name = name
      site.url = address
      newId = await DBHelper.insertWebsite(site)
      if (newId <= 0) throw new Error('Website was not saved')
    } catch (_) {
      if (!this.closed && request === this.attempt) {
        this.errorMsg = $r('app.string.err_website_save_failed')
        hilog.error(DOMAIN, TAG, 'Could not save website')
      }
      return
    } finally {
      if (request === this.attempt) this.saving = false
    }
    if (this.closed || request !== this.attempt) return
    this.close()
    this.onWebsiteAdded(newId, name, address)
  }
}

export { AddWebsiteDialog }
