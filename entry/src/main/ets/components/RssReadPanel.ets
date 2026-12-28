import { DBHelper, RssReadStamp } from '../model/DBHelper'
import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { PreferencesUtil } from '../utils/PreferencesUtil'

@Component
export struct RssReadPanel {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('themeComponentBackground') surface: string = ''
  @StorageProp('themeFontPrimary') ink: string = ''
  @StorageProp('themeFontSecondary') muted: string = ''
  @StorageProp('themeButtonSecondaryBg') soft: string = ''
  @StorageProp('themeBrandPrimary') brand: string = ''
  @StorageProp('themeFontAccent') accent: string = ''
  @StorageProp('themeFontError') danger: string = ''
  @StorageProp('themeRowSelected') selected: string = ''
  @Prop feedId: number = 0
  @Prop currentFeed: number = 0
  @Prop filter: number = 0
  onClose: () => void = () => {}
  onDone: (receipt: RssReadStamp[]) => void = () => {}
  onBusy: (busy: boolean) => void = () => {}
  onAll: () => Promise<void> = async (): Promise<void> => {}
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  private snapshot: RssReadStamp[] = []
  @State totals: number[] = [0, 0, 0]
  @State choice: number = 0
  @State loading: boolean = true
  @State busy: boolean = false
  @State error: boolean = false
  @State panelWidth: number = 0
  @State panelHeight: number = 0
  @State feedTitle: string = ''

  aboutToAppear(): void {
    this.load()
  }

  private async load(): Promise<void> {
    this.loading = true
    this.error = false
    try {
      this.snapshot = await DBHelper.rssReadStamps()
      this.totals = [this.targets(0).length, this.targets(1).length, this.snapshot.length]
      if (this.feedId || this.currentFeed) {
        for (const feed of await DBHelper.queryAllFeeds()) {
          if (feed.id === (this.feedId || this.currentFeed)) this.feedTitle = feed.title
        }
      }
    } catch (_) {
      this.error = true
    } finally {
      this.loading = false
    }
  }

  private targets(scope: number): RssReadStamp[] {
    if (scope === 2) return this.snapshot
    if (scope === 1) return this.snapshot.filter((r: RssReadStamp) => r.feedId === (this.feedId || this.currentFeed))
    return this.snapshot.filter((r: RssReadStamp) => (!this.feedId || r.feedId === this.feedId) &&
      (this.filter !== 2 || r.favorite))
  }

  private async confirm(): Promise<void> {
    if (this.busy || this.loading || this.error) return
    this.busy = true
    this.onBusy(true)
    try {
      if (this.choice === 3) {
        await this.onAll()
      } else {
        this.onDone(await DBHelper.applyRssReadSelection(this.targets(this.choice), true,
          this.choice === 0 && this.filter === 2))
      }
      this.onClose()
    } catch (_) {
      this.error = true
    } finally {
      this.busy = false
      this.onBusy(false)
    }
  }

  private folded(): boolean {
    return this.fold.expanded && this.panelWidth >= 620
  }

  @Builder
  option(index: number, label: string, hint: string) {
    Row({ space: 9 }) {
      Text(this.choice === index ? '◉' : '○').fontSize(18).fontColor(this.choice === index ? this.accent : this.muted)
      Column({ space: 3 }) {
        Text(label).fontSize(this.ui.body).fontWeight(FontWeight.Medium)
          .fontColor(this.choice === index ? this.accent : this.ink)
        Text(hint).fontSize(this.ui.caption).fontColor(this.muted)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (index < 3) {
        Text(this.totals[index].toString()).fontSize(this.ui.body).fontColor(this.ink)
      }
    }.width('100%').padding(12).borderRadius(12).backgroundColor(this.choice === index ? this.selected : this.soft)
      .border({ width: this.choice === index ? 1 : 0, color: this.brand })
      .accessibilityGroup(true).enabled(!this.busy).onClick(() => { this.choice = index })
  }

  build() {
    Stack({ alignContent: this.folded() ? Alignment.End : this.ui.compactWindow ? Alignment.Bottom : Alignment.Center }) {
      Row().width('100%').height('100%').backgroundColor('rgba(0,0,0,0.30)')
        .onClick(() => { if (!this.busy) this.onClose() })
      Column() {
        Row() {
          Text(this.zh ? '标为已读' : 'Mark as read').fontSize(this.ui.title).fontWeight(FontWeight.Bold)
            .fontColor(this.ink).layoutWeight(1)
          Button('×').width(this.ui.control).height(this.ui.control).fontSize(22).fontColor(this.muted)
            .backgroundColor(this.surface).enabled(!this.busy).onClick(() => this.onClose())
            .accessibilityText(this.zh ? '关闭' : 'Close')
        }.width('100%')
        Scroll() {
          Column({ space: 9 }) {
            if (this.error) {
              Text(this.zh ? '读取或更新失败，请重试' : 'Failed to load or update').fontColor(this.danger)
              Button(this.zh ? '重试' : 'Retry').onClick(() => { this.load() })
            } else if (this.loading) {
              LoadingProgress().height(30).width(30).color(this.brand)
            } else {
              this.option(0, this.zh ? '当前筛选' : 'Current filter',
                this.filter === 2 ? (this.zh ? '仅收藏中的未读文章' : 'Unread favorites only') :
                this.feedId > 0 ? this.feedTitle : (this.zh ? '列表中的全部未读文章' : 'All unread in the list'))
              if ((this.currentFeed || this.feedId) && (!this.feedId || this.filter === 2)) {
                this.option(1, this.zh ? '当前订阅源' : 'Current feed', this.feedTitle)
              }
              if (this.filter === 2 || this.feedId > 0) {
                this.option(2, this.zh ? '全部订阅' : 'All subscriptions',
                  this.zh ? '包含其他订阅源和未收藏的文章' : 'Includes other feeds and unsaved articles')
              }
              if (this.filter === 0) {
                this.option(3, this.zh ? '包括云端待加载记录' : 'Include pending cloud items',
                  this.zh ? '当前列表及待加载记录，此操作无法撤销' : 'Includes pending items. Cannot be undone.')
              }
            }
          }.width('100%')
        }.layoutWeight(1).width('100%').align(Alignment.Top)
        Row({ space: 10 }) {
          Button(this.zh ? '取消' : 'Cancel').layoutWeight(1).height(this.ui.control).fontColor(this.ink)
            .backgroundColor(this.soft).enabled(!this.busy).onClick(() => this.onClose())
          Button(this.choice === 3 ? (this.zh ? '全部标为已读' : 'Mark all') :
            (this.zh ? '标记 ' + this.totals[this.choice] + ' 篇' : 'Mark ' + this.totals[this.choice]))
            .layoutWeight(1.6).height(this.ui.control).fontColor(Color.White).backgroundColor(this.brand)
            .enabled(!this.busy && !this.loading && !this.error && (this.choice === 3 || this.totals[this.choice] > 0))
            .onClick(() => { this.confirm() })
        }.width('100%').margin({ top: 8 })
      }.padding({ left: 15, right: 15, top: 6, bottom: 10 }).backgroundColor(this.surface).borderRadius(18)
        .width(this.folded() ? Math.floor(this.panelWidth / 2) : this.ui.compactWindow ? '100%' : '90%')
        .constraintSize({ maxWidth: 430 })
        .height(Math.max(0, Math.min(this.panelHeight - 8, this.currentFeed && !this.feedId && this.filter === 2 ? 378 : 332)))
    }.width('100%').height('100%').zIndex(101)
      .onAreaChange((_old: Area, area: Area) => {
        this.panelWidth = Number(area.width)
        this.panelHeight = Number(area.height)
      })
  }
}
