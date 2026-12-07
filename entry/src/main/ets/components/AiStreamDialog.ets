import { LlmMessage, LlmService, LlmUsage, RoundPrompt, CancelRef } from '../services/llm/LlmService'
import { Note } from '../model/Note'
import { DBHelper } from '../model/DBHelper'
import { AiChat, AiMessage } from '../model/AiChat'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { PdfTextCache } from '../utils/PdfTextCache'
import { common } from '@kit.AbilityKit'
import { MarkdownLite } from '../utils/MarkdownLite'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'AiStreamDialog'

interface FollowUp {
  role: string
  content: string
}

/**
 * Streaming AI result window styled after the reference SummaryView:
 * title bar, scrollable markdown output, surface-2 chat bubbles for Q&A,
 * and a bottom-fixed input bar with an accent round send button.
 *
 * Sessions persist in ai_chats/ai_messages: reopening an article restores
 * its latest conversation instead of silently regenerating.
 */
@CustomDialog
struct AiStreamDialog {
  controller?: CustomDialogController
  @Link articleId: number
  @Link articleTitle: string
  @Link articleAbstract: string
  onFinished: () => void = () => {}

  @State streaming: boolean = false
  @State streamText: string = ''
  @State renderFinal: boolean = false
  @State followUps: Array<FollowUp> = []
  @State input: string = ''
  @State errorMsg: string = ''
  @State roundPhase: string = ''
  @State hasHistory: boolean = false

  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeButtonSecondaryBg') surface2: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeComponentBackground') surface: string = ''
  codeBackground: string = '#F1F3F5'

  private chatId: number = 0
  private cancelRef: CancelRef = { cancelled: false }
  private streamBuffer: string = ''
  private flushTimer: number = -1
  private followUpCount: number = 0

  aboutToAppear(): void {
    this.loadOrStart()
  }

  aboutToDisappear(): void {
    this.cancelRef.cancelled = true
    this.flushPending()
  }

  /** Restore the latest persisted session; generate only when none exists. */
  private async loadOrStart(): Promise<void> {
    try {
      const chat: AiChat | null = await DBHelper.queryLatestAiChatByArticle(this.articleId)
      if (chat !== null) {
        const msgs: Array<AiMessage> = await DBHelper.queryAiMessages(chat.id)
        if (msgs.length > 0) {
          this.chatId = chat.id
          this.restoreFromMessages(msgs)
        }
        if (this.streamText.length > 0 || this.followUps.length > 0) {
          // Restored session: enable the input bar and markdown rendering
          // (also covers follow-ups without a summary).
          this.renderFinal = true
          this.hasHistory = true
          return
        }
        // Nothing usable restored (empty or only failed attempts) — remove
        // the stale row so it does not linger in the history page, then
        // regenerate into a fresh session.
        try {
          await DBHelper.deleteAiChat(chat.id)
        } catch (_cleanupError) {
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `load chat history failed: ${(e as Error).message}`)
    }
    await this.startNewSession()
  }

  private restoreFromMessages(msgs: Array<AiMessage>): void {
    const parts: Array<string> = []
    this.followUps = []
    this.followUpCount = 0
    for (let i: number = 0; i < msgs.length; i++) {
      const msg: AiMessage = msgs[i]
      if (msg.kind === 'error') continue
      if (msg.kind === 'followup') {
        this.followUps.push({ role: msg.role, content: msg.content })
        if (msg.role === 'user') this.followUpCount++
        continue
      }
      if (msg.role === 'assistant' && msg.content.trim().length > 0) {
        parts.push(msg.content)
      }
    }
    this.streamText = parts.join('\n\n')
  }

  /** Start a fresh persisted session (new ai_chats row) and summarize. */
  private async startNewSession(): Promise<void> {
    try {
      this.chatId = await DBHelper.insertAiChat(this.articleId, this.articleTitle,
        PreferencesUtil.getAiModel())
    } catch (e) {
      this.chatId = 0
      hilog.warn(DOMAIN, TAG, `insert chat failed: ${(e as Error).message}`)
    }
    this.followUps = []
    this.followUpCount = 0
    await this.startSummary()
  }

  private summaryMeta(): string {
    let meta: string = this.articleAbstract.length > 0 ? '摘要：' + this.articleAbstract : ''
    const ctx: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext')
    let fullText: string = ''
    if (ctx !== undefined) {
      fullText = PdfTextCache.readSync(ctx, this.articleId)
    }
    if (fullText.length <= 0) {
      fullText = PreferencesUtil.getPdfTextCache(this.articleId)
    }
    if (fullText.length > 200) {
      meta = '文献全文（可能被截断）：\n' + fullText + '\n' + meta
    }
    return meta
  }

  /** First follow-up carries the paper; later turns only a short excerpt. */
  private followUpPaperMeta(): string {
    const full: string = this.summaryMeta()
    if (this.followUpCount <= 0) return full
    return full.substring(0, 3000) + '\n…（全文已在更早的上下文中提供，此处仅保留开头摘录）'
  }

  // Delta throttling: batch incoming chunks so long generations do not
  // re-render the whole text on every SSE tick.
  private pushDelta(delta: string): void {
    this.streamBuffer += delta
    if (this.flushTimer >= 0) return
    this.flushTimer = setTimeout((): void => {
      this.flushTimer = -1
      this.streamText += this.streamBuffer
      this.streamBuffer = ''
    }, 120)
  }

  private flushPending(): void {
    if (this.flushTimer >= 0) {
      clearTimeout(this.flushTimer)
      this.flushTimer = -1
    }
    if (this.streamBuffer.length > 0) {
      this.streamText += this.streamBuffer
      this.streamBuffer = ''
    }
  }

  private cancelled(): boolean {
    return this.cancelRef.cancelled
  }

  private async persistMessage(role: string, kind: string, content: string,
    usage: LlmUsage | null): Promise<void> {
    if (this.chatId <= 0 || content.length === 0) return
    try {
      await DBHelper.appendAiMessage(this.chatId, role, kind, content,
        usage !== null ? usage.promptTokens : 0, usage !== null ? usage.completionTokens : 0)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `persist message failed: ${(e as Error).message}`)
    }
  }

  private async startSummary(): Promise<void> {
    this.streaming = true
    this.streamText = ''
    this.streamBuffer = ''
    this.renderFinal = false
    this.errorMsg = ''
    this.roundPhase = ''
    this.cancelRef = { cancelled: false }
    try {
      const mode: string = PreferencesUtil.getAiSummaryMode()
      if (mode === 'multiConcat' || mode === 'multiSum') {
        const rounds: Array<RoundPrompt> = LlmService.getRoundPrompts()
        for (let r: number = 0; r < rounds.length; r++) {
          if (this.cancelled()) {
            this.streaming = false
            this.flushPending()
            return
          }
          this.roundPhase = `第 ${r + 1}/${rounds.length} 轮 · ${rounds[r].title}`
          this.streamText += (r > 0 ? '\n\n' : '') + '## ' + rounds[r].title + '\n\n'
          let roundUsage: LlmUsage | null = null
          const part: string = await LlmService.chatStream(
            LlmService.buildRoundMessages(this.articleTitle, this.summaryMeta(), rounds[r]), 2048,
            (delta: string): void => {
              this.pushDelta(delta)
            },
            {
              taskKind: 'summary',
              cancelRef: this.cancelRef,
              onUsage: (u: LlmUsage): void => { roundUsage = u }
            })
          this.flushPending()
          await this.persistMessage('assistant', 'round', '## ' + rounds[r].title + '\n\n' + part, roundUsage)
        }
        if (mode === 'multiSum') {
          this.roundPhase = '合并各轮内容生成整体总结…'
          this.streamText += '\n\n## 整体总结\n\n'
          let foldUsage: LlmUsage | null = null
          const folded: string = await LlmService.chatStream(
            LlmService.buildRoundFoldMessages(this.streamText), 2048,
            (delta: string): void => {
              this.pushDelta(delta)
            },
            {
              taskKind: 'summary',
              cancelRef: this.cancelRef,
              onUsage: (u: LlmUsage): void => { foldUsage = u }
            })
          this.flushPending()
          await this.persistMessage('assistant', 'fold', folded, foldUsage)
        }
        this.roundPhase = ''
      } else {
        this.roundPhase = '正在生成总结…'
        let summaryUsage: LlmUsage | null = null
        const answer: string = await LlmService.chatStream(
          LlmService.buildSummaryMessages(this.articleTitle, this.summaryMeta()), 2048,
          (delta: string): void => {
            this.pushDelta(delta)
          },
          {
            taskKind: 'summary',
            cancelRef: this.cancelRef,
            onUsage: (u: LlmUsage): void => { summaryUsage = u }
          })
        this.flushPending()
        this.streamText = answer
        this.roundPhase = ''
        await this.persistMessage('assistant', 'summary', answer, summaryUsage)
      }
      if (this.cancelled()) {
        this.streaming = false
        return
      }
      this.renderFinal = true
      await this.appendToNote('## AI 总结', this.streamText)
      PreferencesUtil.addAiActivity('summary', this.articleTitle, true)
      this.hasHistory = true
      this.onFinished()
    } catch (e) {
      this.flushPending()
      this.errorMsg = (e as Error).message
      PreferencesUtil.addAiActivity('summary', this.articleTitle, false)
      hilog.error(DOMAIN, TAG, `summary failed: ${(e as Error).message}`)
    }
    this.roundPhase = ''
    this.streaming = false
  }

  /** Stop generation: keeps whatever content already arrived. */
  private stopStreaming(): void {
    this.cancelRef.cancelled = true
  }

  private async sendFollowUp(): Promise<void> {
    const text: string = this.input.trim()
    if (text.length === 0 || this.streaming) return
    this.input = ''
    this.followUps.push({ role: 'user', content: text })
    this.streaming = true
    this.errorMsg = ''
    this.cancelRef = { cancelled: false }
    const idx: number = this.followUps.length
    this.followUps.push({ role: 'assistant', content: '' })
    try {
      const messages: Array<LlmMessage> = []
      messages.push({
        role: 'system',
        content: '你是学术文献助手，正在与用户讨论论文《' + this.articleTitle + '》。' +
          '依据提供的论文内容用中文简洁回答；公式用 $...$ 包裹。'
      })
      messages.push({ role: 'user', content: '论文内容：\n' + this.followUpPaperMeta() })
      messages.push({ role: 'assistant', content: this.streamText })
      const start: number = this.followUps.length > 7 ? this.followUps.length - 7 : 0
      for (let i = start; i < this.followUps.length - 1; i++) {
        messages.push({ role: this.followUps[i].role, content: this.followUps[i].content })
      }
      this.followUpCount++
      let usage: LlmUsage | null = null
      const answer: string = await LlmService.chatStream(messages, 1024,
        (delta: string): void => {
          // Element-property mutation does not re-render @State arrays —
          // rebuild the entry so the bubble streams visibly.
          const arr: Array<FollowUp> = this.followUps.slice(0)
          arr[idx] = { role: arr[idx].role, content: arr[idx].content + delta }
          this.followUps = arr
        },
        {
          taskKind: 'followup',
          cancelRef: this.cancelRef,
          onUsage: (u: LlmUsage): void => { usage = u }
        })
      const finalArr: Array<FollowUp> = this.followUps.slice(0)
      finalArr[idx] = { role: finalArr[idx].role, content: answer }
      this.followUps = finalArr
      await this.persistMessage('user', 'followup', text, null)
      await this.persistMessage('assistant', 'followup', answer, usage)
      await this.appendToNote('## 追问 · ' + text, answer)
      PreferencesUtil.addAiActivity('followup', this.articleTitle + ' · ' + text, true)
    } catch (e) {
      this.errorMsg = (e as Error).message
      const errArr: Array<FollowUp> = this.followUps.slice(0)
      errArr[idx] = { role: errArr[idx].role, content: '（出错：' + (e as Error).message + '）' }
      this.followUps = errArr
      await this.persistMessage('user', 'followup', text, null)
      await this.persistMessage('assistant', 'error', '（出错：' + (e as Error).message + '）', null)
      PreferencesUtil.addAiActivity('followup', this.articleTitle + ' · ' + text, false)
    }
    this.streaming = false
  }

  private async appendToNote(heading: string, body: string): Promise<void> {
    try {
      const rows: Array<Note> = await DBHelper.queryNotesByArticleId(this.articleId)
      const block: string = LlmService.metaComment() + '\n' + heading + '\n' +
        LlmService.sourceLine() + '\n\n' + body
      if (rows.length > 0) {
        const note: Note = rows[0]
        note.content = note.content + '\n\n' + block
        await DBHelper.updateNote(note)
      } else {
        await DBHelper.insertNote(this.articleId, block, 0, 0, 'item')
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `appendToNote failed: ${(e as Error).message}`)
    }
  }

  build() {
    Column() {
      // Title bar
      Row({ space: 8 }) {
        Column() {
          Text('AI 文献解读')
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.fontPrimary)
          Text(this.articleTitle)
            .fontSize(11)
            .fontColor(this.fontTertiary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        if (this.streaming && this.roundPhase.length > 0) {
          Text(this.roundPhase)
            .fontSize(10)
            .fontColor(this.brandPrimary)
            .maxLines(1)
            .margin({ right: 6 })
        }
        if (this.streaming) {
          Text('■ 停止')
            .fontSize(11)
            .fontColor('#f44336')
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .borderRadius(8)
            .border({ width: 1, color: '#f44336' })
            .onClick(() => {
              this.stopStreaming()
            })
        } else if (this.hasHistory) {
          Text('🔄 重新生成')
            .fontSize(11)
            .fontColor(this.brandPrimary)
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .borderRadius(8)
            .border({ width: 1, color: this.brandPrimary })
            .onClick(() => {
              this.startNewSession()
            })
        }
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(16)
          .fontColor([this.fontTertiary])
          .padding(4)
          .onClick(() => {
            this.cancelRef.cancelled = true
            this.controller?.close()
          })
      }
      .width('100%')
      .padding({ left: 20, right: 16, top: 16, bottom: 10 })

      Divider().color(this.dividerColor)

      // Scrollable output
      Scroll() {
        Column({ space: 10 }) {
          if (this.renderFinal) {
            MarkdownLite({
              content: this.streamText,
              fontPrimary: this.fontPrimary,
              fontSecondary: this.fontSecondary,
              fontTertiary: this.fontTertiary,
              brandPrimary: this.brandPrimary,
              codeBackground: this.codeBackground,
              dividerColor: this.dividerColor
            })
          } else {
            Text(this.streamText.length > 0 ? this.streamText : '正在生成…')
              .fontSize(13)
              .fontColor(this.fontSecondary)
              .width('100%')
          }

          // Q&A bubbles (reference: surface-2 rounded bubbles)
          ForEach(this.followUps, (fu: FollowUp, idx: number) => {
            Column({ space: 2 }) {
              Text(fu.role === 'user' ? '我' : 'AI')
                .fontSize(10)
                .fontColor(this.brandPrimary)
              Text(fu.content)
                .fontSize(13)
                .fontColor(this.fontPrimary)
                .width('100%')
            }
            .width('100%')
            .padding(10)
            .borderRadius(10)
            .backgroundColor(this.surface2)
          }, (fu: FollowUp, idx: number) => idx.toString() + fu.content.length.toString())

          if (this.errorMsg.length > 0) {
            Text(this.errorMsg)
              .fontSize(11)
              .fontColor('#f44336')
              .width('100%')
              .padding({ left: 4 })
          }
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 14, bottom: 12 })
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .align(Alignment.TopStart)

      // Bottom chat bar (reference: surface-2 bar, accent round send)
      Row({ space: 10 }) {
        TextInput({ placeholder: '输入追问…', text: this.input })
          .fontSize(13)
          .layoutWeight(1)
          .height(38)
          .borderRadius(19)
          .backgroundColor(this.surface)
          .enabled(!this.streaming && this.renderFinal)
          .onChange((v: string) => {
            this.input = v
          })
          .onSubmit(() => {
            this.sendFollowUp()
          })
        Text('➤')
          .fontSize(16)
          .fontColor(Color.White)
          .width(38)
          .height(38)
          .borderRadius(19)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.streaming || this.input.trim().length === 0 || !this.renderFinal ?
            '#9e9e9e' : this.brandPrimary)
          .onClick(() => {
            this.sendFollowUp()
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 8, bottom: 12 })
      .backgroundColor(this.surface2)
    }
    .width('90%')
    .constraintSize({ minWidth: 300, maxWidth: 760 })
    .height('82%')
    .backgroundColor(this.surface)
    .borderRadius(14)
  }
}

export { AiStreamDialog }
