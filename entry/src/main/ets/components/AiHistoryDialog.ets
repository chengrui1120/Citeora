import { DBHelper } from '../model/DBHelper'
import { AiChat, AiMessage } from '../model/AiChat'
import { MarkdownLite } from '../utils/MarkdownLite'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'AiHistoryDialog'
const COLOR_DANGER: string = '#f44336'

interface HistoryRow {
  chat: AiChat
  messageCount: number
}

/**
 * Full AI conversation history: every persisted session (single summaries,
 * batch summaries, multi-round deep reads and follow-up Q&A), with a
 * read-only transcript view, per-item delete and clear-all.
 */
@CustomDialog
export struct AiHistoryDialog {
  controller?: CustomDialogController
  onClosed: () => void = () => {}

  @State rows: Array<HistoryRow> = []
  @State expandedChatId: number = -1
  @State expandedMessages: Array<AiMessage> = []

  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  codeBackground: string = '#F1F3F5'

  aboutToAppear(): void {
    this.reload()
  }

  aboutToDisappear(): void {
    this.onClosed()
  }

  private async reload(): Promise<void> {
    try {
      const chats: Array<AiChat> = await DBHelper.queryAiChats(200)
      const counts: Map<number, number> = await DBHelper.queryAiMessageCounts()
      const list: Array<HistoryRow> = []
      for (let i: number = 0; i < chats.length; i++) {
        list.push({ chat: chats[i], messageCount: counts.get(chats[i].id) ?? 0 })
      }
      this.rows = list
    } catch (e) {
      hilog.error(DOMAIN, TAG, `load history failed: ${(e as Error).message}`)
      this.rows = []
    }
  }

  private timeLabel(ts: number): string {
    if (ts <= 0) return ''
    const d: Date = new Date(ts)
    const pad = (n: number): string => {
      return n < 10 ? '0' + n.toString() : n.toString()
    }
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ` +
      `${pad(d.getHours())}:${pad(d.getMinutes())}`
  }

  private async toggleExpand(chatId: number): Promise<void> {
    if (this.expandedChatId === chatId) {
      this.expandedChatId = -1
      this.expandedMessages = []
      return
    }
    try {
      this.expandedMessages = await DBHelper.queryAiMessages(chatId)
      this.expandedChatId = chatId
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `load messages failed: ${(e as Error).message}`)
    }
  }

  private async deleteOne(chatId: number): Promise<void> {
    try {
      await DBHelper.deleteAiChat(chatId)
      if (this.expandedChatId === chatId) {
        this.expandedChatId = -1
        this.expandedMessages = []
      }
      await this.reload()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `delete chat failed: ${(e as Error).message}`)
    }
  }

  private async clearAll(): Promise<void> {
    try {
      await DBHelper.clearAiChats()
      this.expandedChatId = -1
      this.expandedMessages = []
      await this.reload()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `clear chats failed: ${(e as Error).message}`)
    }
  }

  private messageKindLabel(kind: string): string {
    if (kind === 'summary') return 'AI 总结'
    if (kind === 'round') return '分轮解读'
    if (kind === 'fold') return '整体总结'
    if (kind === 'error') return '出错'
    return '追问'
  }

  @Builder
  private TranscriptBubble(msg: AiMessage) {
    Column({ space: 2 }) {
      Row({ space: 6 }) {
        Text(msg.role === 'user' ? '我' : 'AI')
          .fontSize(10)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.brandPrimary)
        Text(this.messageKindLabel(msg.kind))
          .fontSize(9)
          .fontColor(this.fontTertiary)
        if (msg.completionTokens > 0) {
          Text(`${msg.promptTokens}/${msg.completionTokens} tok`)
            .fontSize(9)
            .fontColor(this.fontTertiary)
        }
      }
      .width('100%')
      if (msg.role === 'user') {
        Text(msg.content)
          .fontSize(12)
          .fontColor(this.fontPrimary)
          .width('100%')
      } else {
        MarkdownLite({
          content: msg.content,
          fontPrimary: this.fontPrimary,
          fontSecondary: this.fontSecondary,
          fontTertiary: this.fontTertiary,
          brandPrimary: this.brandPrimary,
          codeBackground: this.codeBackground,
          dividerColor: this.dividerColor
        })
      }
    }
    .width('100%')
    .padding(10)
    .borderRadius(10)
    .backgroundColor(this.buttonSecondaryBg)
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column() {
      // header
      Row() {
        Column() {
          Text('AI 历史记录')
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.fontPrimary)
          Text(`${this.rows.length.toString()} 个会话 · 点击查看完整对话`)
            .fontSize(10)
            .fontColor(this.fontTertiary)
            .margin({ top: 2 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Row({ space: 8 }) {
          if (this.rows.length > 0) {
            Text('清空')
              .fontSize(11)
              .fontColor(COLOR_DANGER)
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
              .borderRadius(6)
              .border({ width: 1, color: COLOR_DANGER })
              .onClick(() => {
                this.clearAll()
              })
          }
          Row() {
            Text('✕')
              .fontSize(13)
              .fontColor(this.fontSecondary)
          }
          .width(28)
          .height(28)
          .borderRadius(14)
          .backgroundColor(this.componentBackground)
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
          .onClick(() => {
            this.controller?.close()
          })
        }
      }
      .width('100%')
      .padding({ left: 16, right: 12, top: 12, bottom: 12 })
      .alignItems(VerticalAlign.Center)

      Divider().color(this.dividerColor)

      Scroll() {
        Column() {
          if (this.rows.length === 0) {
            Text('暂无历史会话。对文献执行 AI 总结、批量总结或追问后，会话会自动保存在这里。')
              .fontSize(11)
              .fontColor(this.fontTertiary)
              .width('100%')
              .lineHeight(16)
              .padding(20)
              .textAlign(TextAlign.Center)
          }
          ForEach(this.rows, (row: HistoryRow) => {
            Column() {
              Row({ space: 8 }) {
                Column() {
                  Text(row.chat.title.length > 0 ? row.chat.title : '（无标题）')
                    .fontSize(12)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.fontPrimary)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(`${row.chat.model.length > 0 ? row.chat.model : '未知模型'} · ` +
                    `${row.messageCount.toString()} 条 · ${this.timeLabel(row.chat.updatedAt)}`)
                    .fontSize(9)
                    .fontColor(this.fontTertiary)
                    .margin({ top: 3 })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                Text('🗑')
                  .fontSize(13)
                  .padding(4)
                  .onClick(() => {
                    this.deleteOne(row.chat.id)
                  })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
              .onClick(() => {
                this.toggleExpand(row.chat.id)
              })

              if (this.expandedChatId === row.chat.id) {
                Divider().color(this.dividerColor).margin({ top: 8, bottom: 8 })
                Column({ space: 8 }) {
                  ForEach(this.expandedMessages, (msg: AiMessage) => {
                    this.TranscriptBubble(msg)
                  }, (msg: AiMessage) => msg.id.toString())
                }
                .width('100%')
              }
            }
            .width('100%')
            .padding({ left: 14, right: 14, top: 9, bottom: 9 })
            .backgroundColor(this.cardBackground)
            .borderRadius(10)
            .margin({ bottom: 8 })
            .alignItems(HorizontalAlign.Start)
          }, (row: HistoryRow) => `${row.chat.id.toString()}-${row.chat.updatedAt.toString()}-` +
            `${row.messageCount.toString()}-${this.expandedChatId.toString()}`)
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 12, bottom: 14 })
        .alignItems(HorizontalAlign.Start)
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Auto)
      .align(Alignment.Top)
    }
    .width('92%')
    .constraintSize({ maxWidth: 560, minWidth: 320 })
    .height('84%')
    .backgroundColor(this.componentBackground)
    .borderRadius(14)
    .clip(true)
  }
}

/**
 * Host component so the history dialog can be opened from inside the
 * @CustomDialog AiConfigDialog (which may only own its own controller).
 * The parent flips `openFlag` to open; the dialog reports back on close.
 */
@Component
export struct AiHistoryLauncher {
  @Link @Watch('onFlagChange') openFlag: boolean
  private dialogController: CustomDialogController = new CustomDialogController({
    builder: AiHistoryDialog({
      onClosed: (): void => {
        this.openFlag = false
      }
    }),
    alignment: DialogAlignment.Center,
    customStyle: true,
    autoCancel: true
  })

  private onFlagChange(): void {
    if (this.openFlag) {
      this.dialogController.open()
    } else {
      this.dialogController.close()
    }
  }

  build() {
    Column()
      .width(0)
      .height(0)
  }
}
