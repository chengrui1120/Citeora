import { LayoutMetrics } from '../utils/LayoutMetrics'
import { DBHelper } from '../model/DBHelper'
import { AiChat, AiMessage } from '../model/AiChat'
import { MarkdownLite } from '../utils/MarkdownLite'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'AiHistoryPanel'

interface HistoryRow {
  chat: AiChat
  messageCount: number
}

/** The settings host owns scrolling, back navigation and fold insets. */
@Component
export struct AiHistoryPanel {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()

  @State rows: Array<HistoryRow> = []
  @State loadingList: boolean = true
  @State listFailed: boolean = false
  @State expandedChatId: number = -1
  @State expandedMessages: Array<AiMessage> = []
  @State loadingMessages: boolean = false
  @State messagesFailed: boolean = false
  // Positive IDs identify one chat. Zero selects the entire history.
  @State deleteTarget: number = -1
  @State deleting: boolean = false
  @State deleteFailed: boolean = false
  private transcriptRequest: number = 0
  private listRequest: number = 0
  private closed: boolean = false

  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''

  aboutToAppear(): void {
    this.closed = false
    this.reload()
  }

  aboutToDisappear(): void {
    this.closed = true
    this.listRequest++
    this.transcriptRequest++
  }

  private async reload(): Promise<void> {
    if (this.closed) return
    const request = ++this.listRequest
    this.loadingList = true
    this.listFailed = false
    try {
      const chats: Array<AiChat> = await DBHelper.queryAiChats(200)
      if (this.closed || request !== this.listRequest) return
      const counts: Map<number, number> = await DBHelper.queryAiMessageCounts()
      const list: Array<HistoryRow> = []
      for (let i: number = 0; i < chats.length; i++) {
        list.push({ chat: chats[i], messageCount: counts.get(chats[i].id) ?? 0 })
      }
      if (this.closed || request !== this.listRequest) return
      if (!list.some((row: HistoryRow) => row.chat.id === this.expandedChatId)) this.collapse()
      this.rows = list
    } catch (e) {
      hilog.error(DOMAIN, TAG, `load history failed: ${(e as Error).message}`)
      if (!this.closed && request === this.listRequest) this.listFailed = true
    } finally {
      if (!this.closed && request === this.listRequest) this.loadingList = false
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

  private collapse(): void {
    this.transcriptRequest++
    this.expandedChatId = -1
    this.expandedMessages = []
    this.loadingMessages = false
    this.messagesFailed = false
  }

  private async toggleExpand(chatId: number, retry: boolean = false): Promise<void> {
    if (this.closed || this.deleting) return
    if (retry && (this.expandedChatId !== chatId || !this.messagesFailed)) return
    this.deleteTarget = -1
    const same = this.expandedChatId === chatId
    this.collapse()
    if (same && !retry) return
    this.expandedChatId = chatId
    this.loadingMessages = true
    const request = this.transcriptRequest
    try {
      const messages = await DBHelper.queryAiMessages(chatId)
      if (this.closed || this.transcriptRequest !== request) return
      this.expandedMessages = messages.filter((msg: AiMessage) => msg.kind !== 'plan')
      this.loadingMessages = false
    } catch (e) {
      if (!this.closed && this.transcriptRequest === request) {
        this.messagesFailed = true
        this.loadingMessages = false
      }
      hilog.warn(DOMAIN, TAG, 'load messages failed: ' + (e as Error).message)
    }
  }

  private async deleteOne(chatId: number): Promise<void> {
    if (chatId > 0) await this.removeChats(chatId)
  }

  private async clearAll(): Promise<void> {
    await this.removeChats(0)
  }

  private chooseDelete(chatId: number): void {
    if (this.closed || this.deleting) return
    this.deleteTarget = chatId
    this.deleteFailed = false
  }

  private async removeChats(chatId: number): Promise<void> {
    if (this.closed || this.deleting) return
    this.deleting = true
    this.deleteFailed = false
    try {
      if (chatId === 0) await DBHelper.clearAiChats()
      else await DBHelper.deleteAiChat(chatId)
      if (this.closed) return
      if (chatId === 0 || this.expandedChatId === chatId) this.collapse()
      this.deleteTarget = -1
      if (this.rows?.length) {
        this.rows = chatId === 0 ? [] : this.rows.filter((row: HistoryRow) => row.chat.id !== chatId)
      }
      await this.reload()
    } catch (e) {
      if (!this.closed) this.deleteFailed = true
      hilog.error(DOMAIN, TAG, `delete chat failed: ${(e as Error).message}`)
    } finally {
      if (!this.closed) this.deleting = false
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
          .fontSize(this.ui.caption)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.brandPrimary)
        Text(this.messageKindLabel(msg.kind))
          .fontSize(this.ui.caption)
          .fontColor(this.fontTertiary)
        if (msg.completionTokens > 0) {
          Text(`${msg.promptTokens}/${msg.completionTokens} tok`)
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
        }
      }
      .width('100%')
      if (msg.role === 'user') {
        Text(msg.content)
          .fontSize(this.ui.caption)
          .fontColor(this.fontPrimary)
          .width('100%')
      } else {
        MarkdownLite({
          content: msg.content,
          fontPrimary: this.fontPrimary,
          fontSecondary: this.fontSecondary,
          fontTertiary: this.fontTertiary,
          brandPrimary: this.brandPrimary,
          codeBackground: this.componentBackground,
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

  @Builder
  private DeletePrompt(chatId: number) {
    Column({ space: 6 }) {
      Text(this.deleteFailed ? '删除失败，请重试。' :
        (chatId === 0 ? '确认清空所有会话？此操作无法撤销。' : '确认删除这条会话？此操作无法撤销。'))
        .fontSize(this.ui.secondary).fontColor(this.deleteFailed ? this.fontError : this.fontPrimary)
      Row({ space: 8 }) {
        Button('取消', { type: ButtonType.Normal }).layoutWeight(1).height(this.ui.control)
          .fontSize(this.ui.secondary).fontColor(this.fontPrimary).backgroundColor(this.buttonSecondaryBg)
          .borderRadius(8).enabled(!this.deleting).onClick(() => this.chooseDelete(-1))
        Button(this.deleting ? '正在删除…' : (chatId === 0 ? '确认清空' : '确认删除'), { type: ButtonType.Normal })
          .layoutWeight(1).height(this.ui.control).fontSize(this.ui.secondary).fontColor(this.fontError)
          .backgroundColor(this.buttonSecondaryBg).borderRadius(8).enabled(!this.deleting)
          .onClick(() => {
            if (this.deleteTarget !== chatId) return
            if (chatId === 0) this.clearAll()
            else this.deleteOne(chatId)
          })
      }.width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start).margin({ top: 6 })
  }

  @Builder
  private ChatRow(row: HistoryRow) {
    Column() {
      Row({ space: 6 }) {
        Row({ space: 8 }) {
          SymbolGlyph(this.expandedChatId === row.chat.id ? $r('sys.symbol.chevron_down') :
            $r('sys.symbol.chevron_right')).fontSize(13).fontColor([this.fontSecondary])
          Column({ space: 3 }) {
            Text(row.chat.title || '（无标题）')
              .fontSize(this.ui.body).fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(row.chat.sourceId.startsWith('pdf:') ? 'PDF · ' + row.chat.sourceId.slice(4, 12) :
              row.chat.sourceId ? '文献信息' : '早期会话 · 版本未知')
              .fontSize(this.ui.caption).fontColor(this.brandPrimary)
            Text(`${row.chat.model || '未知模型'} · ${row.messageCount.toString()} 条 · ${this.timeLabel(row.chat.updatedAt)}`)
              .fontSize(this.ui.caption).fontColor(this.fontSecondary)
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        }.layoutWeight(1).constraintSize({ minHeight: this.ui.control }).focusable(true)
        .accessibilityText((this.expandedChatId === row.chat.id ? '收起会话 ' : '展开会话 ') +
          (row.chat.title || '（无标题）'))
        .onClick(() => { this.toggleExpand(row.chat.id) })

        Button({ type: ButtonType.Normal }) {
          SymbolGlyph($r('sys.symbol.trash')).fontSize(this.ui.title).fontColor([this.fontError])
        }.width(this.ui.control).height(this.ui.control).backgroundColor(Color.Transparent)
        .borderRadius(8).enabled(!this.deleting).accessibilityText('删除会话 ' + (row.chat.title || '（无标题）'))
        .onClick(() => this.chooseDelete(row.chat.id))
      }.width('100%').alignItems(VerticalAlign.Center)

      if (this.deleteTarget === row.chat.id) {
        this.DeletePrompt(row.chat.id)
      }
      if (this.expandedChatId === row.chat.id) {
        Divider().color(this.dividerColor).margin({ top: 8, bottom: 8 })
        Column({ space: 8 }) {
          if (this.loadingMessages) {
            LoadingProgress().height(this.ui.control).width(this.ui.control).color(this.brandPrimary)
          } else if (this.messagesFailed) {
            Button('消息加载失败，点击重试', { type: ButtonType.Normal })
              .fontSize(this.ui.secondary).fontColor(this.brandPrimary).height(this.ui.control)
              .backgroundColor(this.buttonSecondaryBg).borderRadius(8)
              .onClick(() => { this.toggleExpand(row.chat.id, true) })
          } else if (!this.expandedMessages.length) {
            Text('暂无已完成的消息').fontSize(this.ui.caption).fontColor(this.fontSecondary)
          }
          ForEach(this.expandedMessages, (msg: AiMessage) => {
            this.TranscriptBubble(msg)
          }, (msg: AiMessage) => msg.id.toString())
        }.width('100%')
      }
    }.width('100%').padding({ left: 12, right: 8, top: this.ui.rowPadding, bottom: this.ui.rowPadding })
    .backgroundColor(this.cardBackground).borderRadius(10).alignItems(HorizontalAlign.Start)
  }

  build() {
    Column({ space: 8 }) {
      if (this.loadingList) {
        LoadingProgress().height(this.ui.control).width(this.ui.control).color(this.brandPrimary)
      } else if (this.listFailed) {
        Button('会话加载失败，点击重试', { type: ButtonType.Normal })
          .fontSize(this.ui.secondary).fontColor(this.brandPrimary).height(this.ui.control)
          .backgroundColor(this.buttonSecondaryBg).borderRadius(8)
          .onClick(() => { this.reload() })
      } else if (this.rows.length === 0) {
        Text('暂无历史会话。对文献执行 AI 总结、批量总结或追问后，会话会自动保存在这里。')
          .fontSize(this.ui.secondary).fontColor(this.fontSecondary).width('100%')
          .padding(16).backgroundColor(this.cardBackground).borderRadius(10)
      } else {
        Row({ space: 6 }) {
          Text(`最近 ${this.rows.length.toString()} 个会话 · 点击查看对话`)
            .layoutWeight(1).fontSize(this.ui.caption).fontColor(this.fontSecondary)
          Button('清空全部', { type: ButtonType.Normal })
            .fontSize(this.ui.secondary).fontColor(this.fontError).height(this.ui.control)
            .padding({ left: 8, right: 8 }).borderRadius(8).backgroundColor(Color.Transparent)
            .enabled(!this.deleting).onClick(() => this.chooseDelete(0))
        }.width('100%')
        if (this.deleteTarget === 0) {
          this.DeletePrompt(0)
        }
        ForEach(this.rows, (row: HistoryRow) => {
          this.ChatRow(row)
        }, (row: HistoryRow) => `${row.chat.id.toString()}-${row.chat.updatedAt.toString()}-${row.messageCount.toString()}`)
      }
    }.width('100%').alignItems(HorizontalAlign.Start)
  }
}
