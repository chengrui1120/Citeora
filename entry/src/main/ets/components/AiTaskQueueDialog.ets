import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
/** One batch AI task tracked by the queue dialog. */
export interface AiTaskRec {
  articleId: number
  title: string
  /** pending | running | done | failed */
  status: string
  /** Live phase text while running: 生成中 / 审校中 … */
  phase: string
  error: string
}

const COLOR_OK: string = '#4caf50'
const COLOR_FAIL: string = '#f44336'
const COLOR_RUN: string = '#2196f3'
const COLOR_FETCH: string = '#667eea'

@CustomDialog
export struct AiTaskQueueDialog {
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @Link tasks: Array<AiTaskRec>
  retryOne: (task: AiTaskRec) => void = (_task: AiTaskRec) => {}
  onCancelAll: () => void = () => {}

  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''

  controller: CustomDialogController = new CustomDialogController({
    builder: AiTaskQueueDialog()
  })

  private countOf(status: string): number {
    let n: number = 0
    for (let i: number = 0; i < this.tasks.length; i++) {
      if (this.tasks[i].status === status) {
        n++
      }
    }
    return n
  }

  /** 'total' maps to the whole list; anything else is a status filter. */
  private statCount(key: string): number {
    return key === 'total' ? this.tasks.length : this.countOf(key)
  }

  private finishedCount(): number {
    return this.countOf('done') + this.countOf('failed')
  }

  private overallPercent(): number {
    if (this.tasks.length === 0) {
      return 0
    }
    return Math.round(this.finishedCount() * 100 / this.tasks.length)
  }

  private statusColor(status: string): string {
    if (status === 'done') {
      return COLOR_OK
    }
    if (status === 'failed') {
      return COLOR_FAIL
    }
    if (status === 'running') {
      return COLOR_RUN
    }
    return '#9e9e9e'
  }

  private statusLabel(t: AiTaskRec): string {
    if (t.status === 'done') {
      return t.phase.length > 0 ? `已完成 · ${t.phase}` : '已完成 · 写入笔记'
    }
    if (t.status === 'cancelled') {
      return '已取消'
    }
    if (t.status === 'failed') {
      return t.error.length > 0 ? t.error : '失败'
    }
    if (t.status === 'running') {
      return t.phase.length > 0 ? t.phase : '处理中…'
    }
    return '排队中'
  }

  /**
   * Stat card. The count is read from this.tasks INSIDE the builder — passing
   * it as a plain parameter would freeze the number (@Builder by-value params
   * do not refresh on state change).
   */
  @Builder
  private StatCard(key: string, label: string, color: string) {
    Column() {
      Text(this.statCount(key).toString())
        .fontSize(this.ui.heading)
        .fontWeight(FontWeight.Bold)
        .fontColor(color)
      Text(label)
        .fontSize(this.ui.caption)
        .fontColor(this.fontSecondary)
        .margin({ top: 2 })
    }
    .layoutWeight(1)
    .padding({ top: 10, bottom: 10 })
    .backgroundColor(this.cardBackground)
    .borderRadius(10)
    .alignItems(HorizontalAlign.Center)
  }

  build() {
    Stack() {
      Row().width('100%').height('100%').onClick(() => { this.controller?.close() })
      this.dialogContent()
    }.width('100%').height('100%')
      .padding({ left: this.fold.left, right: this.fold.right, top: this.fold.top, bottom: this.fold.bottom })
  }

  @Builder
  private dialogContent() {
    Column() {
      // header
      Row() {
        Column() {
          Text('📋 AI 任务队列')
            .fontSize(this.ui.title)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.fontPrimary)
          Text(this.overallPercent() >= 100 ? '全部任务已结束，可重试失败项' : '批量总结进行中，可最小化窗口继续其他操作')
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
            .margin({ top: 2 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Row({ space: 8 }) {
          if (this.countOf('running') + this.countOf('pending') > 0) {
            Text('取消队列')
              .fontSize(this.ui.caption)
              .fontColor(COLOR_FAIL)
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
              .borderRadius(6)
              .border({ width: 1, color: COLOR_FAIL })
              .onClick(() => {
                this.onCancelAll()
              })
          }
          Row() {
            Text('✕')
              .fontSize(this.ui.secondary)
              .fontColor(this.fontSecondary)
          }
          .width(28)
          .height(28)
          .borderRadius(14)
          .backgroundColor(this.componentBackground)
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
          .onClick(() => {
            this.controller.close()
          })
        }
      }
      .width('100%')
      .padding({ left: 16, right: 12, top: 12, bottom: 12 })
      .alignItems(VerticalAlign.Center)

      // stat cards (reference task-queue layout: total/done/failed/running)
      Row({ space: 8 }) {
        this.StatCard('total', '总计', this.fontPrimary)
        this.StatCard('done', '已完成', COLOR_OK)
        this.StatCard('failed', '失败', COLOR_FAIL)
        this.StatCard('running', '进行中', COLOR_RUN)
      }
      .width('100%')
      .padding({ left: 14, right: 14 })
      .margin({ bottom: 10 })

      // overall progress bar
      Column() {
        Row() {
          Text('整体进度')
            .fontSize(this.ui.caption)
            .fontColor(this.fontSecondary)
          Blank()
          Text(`${this.finishedCount()}/${this.tasks.length} · ${this.overallPercent().toString()}%`)
            .fontSize(this.ui.caption)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.brandPrimary)
        }
        .width('100%')
        .margin({ bottom: 5 })

        Stack({ alignContent: Alignment.Start }) {
          Row()
            .width('100%')
            .height(8)
            .borderRadius(4)
            .backgroundColor(this.buttonSecondaryBg)
          Row()
            .width(this.overallPercent().toString() + '%')
            .height(8)
            .borderRadius(4)
            .backgroundColor(this.brandPrimary)
            .animation({ duration: 250, curve: Curve.EaseInOut })
        }
        .width('100%')
      }
      .width('100%')
      .padding({ left: 14, right: 14 })
      .margin({ bottom: 12 })

      Divider().color(this.dividerColor)

      // task list
      Scroll() {
        Column() {
          ForEach(this.tasks, (t: AiTaskRec) => {
            Row() {
              Column()
                .width(8)
                .height(8)
                .borderRadius(4)
                .backgroundColor(this.statusColor(t.status))

              Column() {
                Text(t.title)
                  .fontSize(this.ui.caption)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.fontPrimary)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Row({ space: 5 }) {
                  if (t.status === 'running') {
                    LoadingProgress()
                      .width(10)
                      .height(10)
                      .color(COLOR_RUN)
                  }
                  Text(this.statusLabel(t))
                    .fontSize(this.ui.caption)
                    .fontColor(t.status === 'failed' ? COLOR_FAIL :
                      (t.status === 'done' ? COLOR_OK : this.fontTertiary))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .margin({ top: 3 })
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              .margin({ left: 9 })

              if (t.status === 'failed') {
                Text('↻ 重试')
                  .fontSize(this.ui.caption)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(COLOR_FETCH)
                  .padding({ left: 9, right: 9, top: 4, bottom: 4 })
                  .borderRadius(6)
                  .backgroundColor(this.cardBackground)
                  .border({ width: 1.5, color: COLOR_FETCH })
                  .onClick(() => {
                    this.retryOne(t)
                  })
              } else if (t.status === 'done') {
                Text('✓')
                  .fontSize(this.ui.caption)
                  .fontColor(COLOR_OK)
              }
            }
            .width('100%')
            .padding({ left: 14, right: 14, top: 9, bottom: 9 })
            .backgroundColor(this.cardBackground)
            .borderRadius(10)
            .margin({ bottom: 8 })
            .alignItems(VerticalAlign.Center)
          }, (t: AiTaskRec) => `${t.articleId.toString()}-${t.status}-${t.phase}-${t.error}`)
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 12, bottom: 14 })
        .alignItems(HorizontalAlign.Start)
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.None)
      .align(Alignment.Top)
    }
    .width(this.ui.compactWindow ? '94%' : '90%')
    .constraintSize({ maxWidth: 460 })
    .height('80%')
    .backgroundColor(this.componentBackground)
    .borderRadius(14)
    .clip(true)
  }
}
