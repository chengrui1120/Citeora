import { pasteboard } from '@kit.BasicServicesKit'
import { AiSourcePages } from './AiSourcePages'
import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { LlmMessage, LlmService, LlmUsage, RoundPrompt, CancelRef } from '../services/llm/LlmService'
import { DBHelper } from '../model/DBHelper'
import { AiChat, AiMessage } from '../model/AiChat'
import { Attachment } from '../model/Attachment'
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
  page?: number
  interrupted?: boolean
}

@Component
export struct AiAssistantPanel {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @Prop articleId: number
  @Prop articleTitle: string
  @Prop articleAbstract: string
  onClose: () => void = () => {}
  @Prop expectedSource: string = ''
  onPage?: (articleId: number, page: number, source?: string) => void
  onFinished: () => void = () => {}

  @State historyOpen: boolean = false
  @State history: AiChat[] = []
  @State summaryPage: number = 0
  @State stopped: boolean = false
  @State saving: boolean = false
  @State writingHistory: boolean = false
  @State finalizing: boolean = false
  @State saved: number[] = []
  @StorageLink('aiAutoSaveNotes') automatic: boolean = false
  private pages: AiSourcePages = new AiSourcePages('')
  private closed: boolean = false
  private owner: number = 0
  private output: Scroller = new Scroller()
  @State streaming: boolean = false
  @State streamText: string = ''
  @State renderFinal: boolean = false
  @State followUps: Array<FollowUp> = []
  @State input: string = ''
  @State errorMsg: string = ''
  @State roundPhase: string = ''
  @State hasHistory: boolean = false

  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeButtonSecondaryBg') surface2: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeComponentBackground') surface: string = ''
  codeBackground: string = '#F1F3F5'

  @State moreChats: boolean = false
  @State incomplete: boolean = false
  @State historyWriteFailed: boolean = false
  @State completedRounds: number = 0
  @State plannedRounds: number = 0
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('localDataVersion') @Watch('checkSource') localVersion: number = 0
  @State sourceId: string = ''
  @State activeSource: string = ''
  @State sources: string[] = []
  @State panelWidth: number = 0
  @State panelHeight: number = 0
  @State stale: boolean = false
  @State chatId: number = 0
  private roundPlan: string = ''
  private roundHeadings: string[] = []
  private roundMode: string = ''
  private completedText: string = ''
  private cancelRef: CancelRef = { cancelled: false }
  private streamBuffer: string = ''
  private flushTimer: number = -1
  private followUpCount: number = 0

  aboutToAppear(): void {
    this.owner = this.articleId
    this.prepareSource()
  }

  private async prepareSource(): Promise<void> {
    this.streaming = true
    try {
      const source = await DBHelper.aiSourceId(this.owner)
      if (this.expectedSource && source !== this.expectedSource) {
        this.stale = true
        this.errorMsg = '文献版本已变化，请重新打开助手'
        return
      }
      const versions: Attachment[] = await DBHelper.queryAttachmentsByItemId(this.owner)
      if (this.cancelled()) return
      this.sources = versions.sort((a: Attachment, b: Attachment) =>
        a.createdTime - b.createdTime || a.id.localeCompare(b.id))
        .map((file: Attachment) => 'pdf:' + file.id)
      this.sourceId = source
      this.activeSource = source
      this.pages = new AiSourcePages(this.paperText())
      if (!await this.checkSource()) return
    } catch (e) {
      this.errorMsg = (e as Error).message
      this.stale = true
      return
    } finally {
      this.streaming = false
    }
    if (!this.cancelled()) await this.loadOrStart()
  }

  private async checkSource(): Promise<boolean> {
    if (this.closed || this.owner !== this.articleId || this.stale || !this.sourceId) return false
    try {
      if (await DBHelper.aiSourceId(this.owner) === this.sourceId) {
        return !this.closed && !this.stale && this.owner === this.articleId
      }
    } catch (_) {
      this.errorMsg = '无法核对文献版本，请关闭后重试'
    }
    this.stale = true
    this.stopStreaming(true)
    this.errorMsg = this.errorMsg || '文献版本已变化，请重新打开助手'
    return false
  }

  private oldSource(): boolean {
    return this.stale || this.sourceId === '' || this.activeSource !== this.sourceId
  }

  private versionLabel(id: string): string {
    if (!id) return '早期会话 · 版本未知'
    const position = this.sources.indexOf(id)
    const name = position >= 0 ? 'PDF v' + (position + 1) : (id.startsWith('pdf:') ? 'PDF · ' + id.slice(4, 12) : '文献信息')
    return name + (id === this.sourceId && !this.stale ? ' · 当前' : ' · 历史版本')
  }

  private historyGroups(): string[] {
    const keys: string[] = [this.sourceId]
    this.history.forEach((chat: AiChat): void => {
      if (!keys.includes(chat.sourceId)) keys.push(chat.sourceId)
    })
    return keys
  }

  private groupRows(id: string): AiChat[] {
    return this.history.filter((chat: AiChat) => chat.sourceId === id)
  }

  private split(): boolean {
    return this.panelWidth >= 630 && !this.shortWindow()
  }

  private shortWindow(): boolean {
    return this.panelHeight > 0 && this.panelHeight < 345
  }

  private async refreshHistory(): Promise<void> {
    const chats = await DBHelper.articleChatPage(this.articleId, 0)
    if (this.cancelled()) return
    this.moreChats = chats.length > 50
    this.history = chats.slice(0, 50)
  }


  aboutToDisappear(): void {
    this.closed = true
    this.cancelRef.cancelled = true
    this.flushPending()
  }

  private begin(): boolean {
    if (this.closed || this.owner !== this.articleId || this.streaming || this.saving) return false
    this.streaming = true
    this.cancelRef = { cancelled: false }
    this.errorMsg = ''
    this.stopped = false
    return true
  }

  private async loadOrStart(chosen?: AiChat): Promise<void> {
    if (!this.begin()) return
    try {
      if (this.sourceId && !chosen) await this.refreshHistory()
      const chat: AiChat | null = chosen ?? await DBHelper.queryLatestAiChatByArticle(this.articleId, this.sourceId)
      if (this.cancelled()) return
      if (chat && chat.articleId === this.articleId && (chosen || chat.sourceId === this.sourceId)) {
        const msgs: AiMessage[] = await DBHelper.queryAiMessages(chat.id)
        if (this.cancelled()) return
        if (msgs.length) {
          if (chat.id !== this.chatId) this.input = ''
          this.chatId = chat.id
          this.activeSource = chat.sourceId
          this.historyWriteFailed = false
          this.saved = []
          this.restoreFromMessages(msgs)
        }
        if (msgs.length && (this.incomplete || this.streamText.length || this.followUps.length)) {
          this.renderFinal = !this.incomplete
          this.hasHistory = true
          this.historyOpen = false
          return
        }
        if (chosen) {
          this.errorMsg = '这次会话没有可显示的内容'
          return
        }
      }
      if (chosen) {
        this.errorMsg = '选中的会话已不可用'
        return
      }
      await this.createAndSummarize()
    } catch (e) {
      if (!this.cancelled()) this.errorMsg = (e as Error).message
    } finally {
      this.streaming = false
    }
  }

  private async toggleHistory(): Promise<void> {
    if (this.historyOpen) {
      this.historyOpen = false
      return
    }
    await this.loadChatPage(false)
  }

  private async loadChatPage(append: boolean): Promise<void> {
    if (!this.begin()) return
    try {
      const chats = await DBHelper.articleChatPage(this.articleId, append ? this.history.length : 0)
      if (this.cancelled()) return
      this.moreChats = chats.length > 50
      const next = chats.slice(0, 50)
      this.history = append ? this.history.concat(next) : next
      this.historyOpen = true
    } catch (e) {
      this.errorMsg = (e as Error).message
    } finally {
      this.streaming = false
    }
  }

  private restoreFromMessages(msgs: Array<AiMessage>): void {
    const parts: string[] = []
    this.followUps = []
    this.followUpCount = 0
    this.completedRounds = 0
    this.plannedRounds = 0
    this.incomplete = false
    this.roundMode = ''
    this.roundHeadings = []
    this.roundPlan = ''
    for (let i: number = 0; i < msgs.length; i++) {
      const msg: AiMessage = msgs[i]
      if (msg.kind === 'plan') {
        const plan = msg.content.split(':')
        this.roundMode = plan[0]
        this.plannedRounds = Number(plan[1]) || 0
        this.roundPlan = plan.slice(2).join(':')
        this.incomplete = true
        continue
      }
      if (msg.kind === 'followup' && msg.role === 'user') {
        const answer = msgs[i + 1]
        const ok = !!answer && answer.kind === 'followup' && answer.role === 'assistant' && !!answer.content.trim()
        this.followUps.push({ role: 'user', content: msg.content, interrupted: !ok })
        this.followUps.push({ role: 'assistant', content: ok ? answer.content : '追问未完成',
          interrupted: !ok, page: ok ? this.pages.locate(answer.content) : 0 })
        if (ok) {
          this.followUpCount++
          i++
        }
        continue
      }
      if (msg.role !== 'assistant' || !msg.content.trim() || msg.kind === 'error' || msg.kind === 'followup') continue
      if (msg.kind === 'round') {
        this.roundHeadings.push(msg.content.split('\n')[0])
        this.completedRounds++
        this.incomplete = !(this.roundMode === 'multiConcat' && this.completedRounds === this.plannedRounds)
      }
      if (msg.kind === 'summary' || msg.kind === 'fold') this.incomplete = false
      parts.push(msg.kind === 'fold' ? '## 整体总结\n\n' + msg.content : msg.content)
    }
    this.streamText = parts.join('\n\n')
    this.completedText = this.streamText
    this.stopped = this.incomplete
    this.summaryPage = this.pages.locate(this.streamText)
  }

  private async resumeRounds(): Promise<void> {
    if (!this.incomplete || this.oldSource() || !this.begin()) return
    try {
      if (this.sourceId && !await this.checkSource()) return
      const rounds = LlmService.getRoundPrompts()
      // Old, unversioned records can be read, but must not be resumed on a different PDF.
      if (!this.roundMode || this.plannedRounds !== rounds.length || this.completedRounds > rounds.length ||
        (this.roundPlan && this.roundPlan !== JSON.stringify(rounds)) ||
        (this.sourceId && (!this.roundPlan || PreferencesUtil.getAiSummaryMode() !== this.roundMode)) ||
        rounds.slice(0, this.completedRounds).some((round: RoundPrompt, i: number) =>
          this.roundHeadings[i] !== '## ' + round.title)) {
        this.errorMsg = '轮次设置已变化或旧会话缺少进度，请重新生成'
        return
      }
      await this.startSummary(true)
    } finally {
      this.streaming = false
    }
  }

  private async startNewSession(): Promise<void> {
    if (!this.begin()) return
    try {
      await this.createAndSummarize()
    } finally {
      this.streaming = false
    }
  }

  private async createAndSummarize(): Promise<void> {
    if (this.cancelled()) return
    if (this.sourceId && !await this.checkSource()) return
    this.pages = new AiSourcePages(this.paperText())
    this.activeSource = this.sourceId
    this.input = ''
    this.historyWriteFailed = false
    try {
      this.chatId = await DBHelper.insertAiChat(this.articleId, this.articleTitle, PreferencesUtil.getAiModel(), this.sourceId)
    } catch (e) {
      this.chatId = 0
      this.historyWriteFailed = true
      hilog.warn(DOMAIN, TAG, 'insert chat failed: ' + (e as Error).message)
    }
    if (this.cancelled() || (this.sourceId && !await this.checkSource())) return
    this.saved = []
    this.summaryPage = 0
    this.followUps = []
    this.followUpCount = 0
    this.historyOpen = false
    await this.startSummary()
  }

  private paperText(): string {
    const ctx: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
    return ctx ? PdfTextCache.readSync(ctx, this.articleId) : PreferencesUtil.getPdfTextCache(this.articleId)
  }

  private summaryMeta(): string {
    const full: string = this.pages.content()
    const meta: string = this.articleAbstract.length > 0 ? '摘要：' + this.articleAbstract : ''
    return full.trim() ? '文献全文（可能被截断）：\n' + full + '\n' + meta : meta
  }

  private withReferences(messages: LlmMessage[]): LlmMessage[] {
    if (messages.length && messages[0].role === 'system') messages[0].content += this.pages.guide()
    return messages
  }

  /** First follow-up carries the paper; later turns only a short excerpt. */
  private followUpPaperMeta(): string {
    const full: string = this.summaryMeta()
    if (this.followUpCount <= 0) return full
    return full.length > 3000 ? full.substring(0, 3000) + '\n…（本轮仅包含开头摘录，若信息不足请明确说明）' : full
  }

  // Delta throttling: batch incoming chunks so long generations do not
  // re-render the whole text on every SSE tick.
  private pushDelta(delta: string): void {
    if (this.cancelled()) return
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
    return this.closed || this.owner !== this.articleId || this.cancelRef.cancelled
  }

  private async persistMessage(role: string, kind: string, content: string,
    usage: LlmUsage | null, question?: string): Promise<void> {
    // Never append a later round to a history that has a gap.
    if (this.cancelled() || this.historyWriteFailed || this.chatId <= 0 || content.length === 0) return
    if (this.sourceId && (this.oldSource() || !await this.checkSource() || this.cancelled())) return
    this.writingHistory = true
    try {
      await DBHelper.appendAiMessage(this.chatId, role, kind, content,
        usage !== null ? usage.promptTokens : 0, usage !== null ? usage.completionTokens : 0, question)
    } catch (e) {
      this.historyWriteFailed = true
      hilog.warn(DOMAIN, TAG, `persist message failed: ${(e as Error).message}`)
    } finally {
      this.writingHistory = false
    }
  }

  private async startSummary(resume: boolean = false): Promise<void> {
    this.streaming = true
    if (!resume) {
      this.incomplete = false
      this.roundMode = ''
      this.completedRounds = 0
      this.plannedRounds = 0
      this.completedText = ''
      this.roundHeadings = []
      this.roundPlan = ''
    }
    this.streamText = this.completedText
    this.streamBuffer = ''
    this.renderFinal = false
    this.errorMsg = ''
    this.roundPhase = ''

    try {
      const mode: string = resume ? this.roundMode : PreferencesUtil.getAiSummaryMode()
      if (mode === 'multiConcat' || mode === 'multiSum') {
        const rounds: Array<RoundPrompt> = LlmService.getRoundPrompts()
        this.incomplete = true
        this.plannedRounds = rounds.length
        this.roundMode = mode
        if (!resume) {
          this.roundPlan = JSON.stringify(rounds)
          await this.persistMessage('system', 'plan', mode + ':' + rounds.length + ':' + this.roundPlan, null)
        }
        for (let r: number = this.completedRounds; r < rounds.length; r++) {
          if (this.cancelled()) {
            this.streaming = false
            this.flushPending()
            return
          }
          this.roundPhase = `第 ${r + 1}/${rounds.length} 轮 · ${rounds[r].title}`
          this.streamText += (r > 0 ? '\n\n' : '') + '## ' + rounds[r].title + '\n\n'
          let roundUsage: LlmUsage | null = null
          const part: string = await LlmService.chatStream(
            this.withReferences(LlmService.buildRoundMessages(this.articleTitle, this.summaryMeta(), rounds[r])), 2048,
            (delta: string): void => {
              this.pushDelta(delta)
            },
            {
              taskKind: 'summary',
              cancelRef: this.cancelRef,
              onUsage: (u: LlmUsage): void => { roundUsage = u }
            })
          this.flushPending()
          if (this.cancelled()) return
          if (!part.trim()) throw new Error('本轮未返回内容，请重试')
          this.completedRounds = r + 1
          this.roundHeadings.push('## ' + rounds[r].title)
          this.completedText += (r ? '\n\n' : '') + '## ' + rounds[r].title + '\n\n' + part
          this.streamText = this.completedText
          await this.persistMessage('assistant', 'round', '## ' + rounds[r].title + '\n\n' + part, roundUsage)
        }
        if (this.cancelled()) return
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
          if (this.cancelled()) return
          if (!folded.trim()) throw new Error('总结未返回内容，请重试')
          this.streamText = this.completedText + '\n\n## 整体总结\n\n' + folded
          await this.persistMessage('assistant', 'fold', folded, foldUsage)
        }
        this.roundPhase = ''
      } else {
        this.roundPhase = '正在生成总结…'
        let summaryUsage: LlmUsage | null = null
        const answer: string = await LlmService.chatStream(
          this.withReferences(LlmService.buildSummaryMessages(this.articleTitle, this.summaryMeta())), 2048,
          (delta: string): void => {
            this.pushDelta(delta)
          },
          {
            taskKind: 'summary',
            cancelRef: this.cancelRef,
            onUsage: (u: LlmUsage): void => { summaryUsage = u }
          })
        this.flushPending()
        if (this.cancelled()) return
        if (!answer.trim()) throw new Error('总结未返回内容，请重试')
        this.streamText = answer
        this.roundPhase = ''
        await this.persistMessage('assistant', 'summary', answer, summaryUsage)
      }
      if (this.cancelled()) {
        this.streaming = false
        return
      }
      this.finalizing = true
      this.incomplete = false
      this.renderFinal = true
      this.summaryPage = this.pages.locate(this.streamText)
      this.hasHistory = true
      if (this.sourceId) {
        if (!await this.checkSource()) return
        await this.refreshHistory()
      }
      if (this.automatic) await this.saveAnswer(-1, '## AI 总结', this.streamText)
      if (!this.cancelled()) PreferencesUtil.addAiActivity('summary', this.articleTitle, true)
    } catch (e) {
      this.flushPending()
      if (!this.cancelled()) {
        this.errorMsg = (e as Error).message
        PreferencesUtil.addAiActivity('summary', this.articleTitle, false)
      }
    } finally {
      this.roundPhase = ''
      this.finalizing = false
    }
  }

  private stopStreaming(force: boolean = false): void {
    if (!force && (this.writingHistory || this.saving || this.finalizing)) return
    this.cancelRef.cancelled = true
    this.stopped = true
    this.flushPending()
  }

  private async sendFollowUp(): Promise<void> {
    const text: string = this.input.trim()
    if (!text || !this.renderFinal || this.oldSource() || !this.begin()) return
    if (this.sourceId && (!await this.checkSource() || this.cancelled())) {
      this.streaming = false
      return
    }
    this.input = ''
    this.followUps.push({ role: 'user', content: text })
    const idx: number = this.followUps.length
    this.followUps.push({ role: 'assistant', content: '' })
    this.getUIContext().animateTo({ duration: 150 }, () => { this.output.scrollEdge(Edge.Bottom) })
    try {
      const messages: Array<LlmMessage> = []
      messages.push({
        role: 'system',
        content: '你是学术文献助手，正在与用户讨论论文《' + this.articleTitle + '》。' +
          '依据提供的论文内容用中文简洁回答；公式用 $...$ 包裹。'
      })
      messages.push({ role: 'user', content: '论文内容：\n' + this.followUpPaperMeta() })
      messages.push({ role: 'assistant', content: this.streamText })
      const start: number = Math.max(0, idx - 1 - 6)
      for (let i = start; i < this.followUps.length - 1; i++) {
        if (this.followUps[i].interrupted ||
          (this.followUps[i].role === 'user' && this.followUps[i + 1].interrupted)) continue
        messages.push({ role: this.followUps[i].role, content: this.followUps[i].content })
      }
      let usage: LlmUsage | null = null
      const answer: string = await LlmService.chatStream(this.withReferences(messages), 1024,
        (delta: string): void => {
          if (this.cancelled()) return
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
      if (this.cancelled()) return
      if (!answer.trim()) throw new Error('追问未返回内容，请重试')
      this.finalizing = true
      const finalArr: Array<FollowUp> = this.followUps.slice(0)
      finalArr[idx] = { role: finalArr[idx].role, content: answer, page: this.pages.locate(answer) }
      this.followUps = finalArr
      await this.persistMessage('assistant', 'followup', answer, usage, text)
      if (this.cancelled()) return
      if (!this.historyWriteFailed) this.followUpCount++
      if (this.automatic) await this.saveAnswer(idx, '## 追问 · ' + text, answer)
      if (!this.cancelled()) PreferencesUtil.addAiActivity('followup', this.articleTitle + ' · ' + text, true)
    } catch (e) {
      if (this.cancelled()) return
      this.errorMsg = (e as Error).message
      const errArr: Array<FollowUp> = this.followUps.slice(0)
      errArr[idx] = { role: errArr[idx].role, interrupted: true, content: '（出错：' + (e as Error).message + '）' }
      this.followUps = errArr
      await this.persistMessage('assistant', 'error', '（出错：' + (e as Error).message + '）', null, text)
      PreferencesUtil.addAiActivity('followup', this.articleTitle + ' · ' + text, false)
    } finally {
      this.finalizing = false
      if (this.cancelled() && !this.closed) {
        const arr: FollowUp[] = this.followUps.slice()
        arr[idx] = { role: 'assistant', content: arr[idx].content + '（已停止）', interrupted: true }
        this.followUps = arr
      }
      this.streaming = false
    }
  }

  private async saveAnswer(index: number, heading: string, answer: string, independent: boolean = true): Promise<void> {
    if (this.saving || this.saved.includes(index) || !answer.trim() || this.closed || this.owner !== this.articleId) return
    this.saving = true
    try {
      const caption = this.oldSource() ? heading + ' · ' + this.versionLabel(this.activeSource) : heading
      if (await this.appendToNote(caption, answer, independent)) {
        this.onFinished()
        if (!this.closed) {
          this.saved = this.saved.concat([index])
          this.errorMsg = ''
        }
      }
    } finally {
      this.saving = false
    }
  }

  private copyAnswer(value: string): void {
    pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, value))
      .then(() => {
        if (!this.closed) this.getUIContext().getPromptAction().showToast({ message: '已复制' })
      }).catch(() => { this.errorMsg = '复制失败，请重试' })
  }

  @Builder
  private answerActions(idx: number, value: string, page: number) {
    Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
      if (page > 0 && this.onPage && !this.oldSource()) {
        Button('第 ' + page + ' 页').fontSize(this.ui.caption).fontColor(this.brandPrimary)
          .backgroundColor(this.surface2).height(this.ui.control).padding(8)
          .onClick(async () => {
            const chatId = this.chatId
            if (await this.checkSource() && chatId === this.chatId && !this.oldSource()) {
              this.onPage?.(this.articleId, page, this.sourceId)
            }
          })
      }
      Button('复制').fontSize(this.ui.caption).fontColor(this.fontSecondary)
        .backgroundColor(this.surface).height(this.ui.control).padding(8)
        .onClick(() => { this.copyAnswer(value) })
      Button(this.saved.includes(idx) ? '已保存' : '保存到笔记').fontSize(this.ui.caption)
        .fontColor(this.brandPrimary).backgroundColor(this.surface2)
        .height(this.ui.control).padding(8)
        .enabled(!this.saved.includes(idx) && !this.saving && !this.streaming)
        .onClick(() => {
          this.saveAnswer(idx, idx < 0 ? '## AI 总结' : '## 追问 · ' + this.followUps[idx - 1].content, value)
        })
      if (!this.saved.includes(idx) && !this.oldSource()) {
        Button('追加到最新 AI 笔记').fontSize(this.ui.caption).fontColor(this.fontSecondary)
          .backgroundColor(this.surface).height(this.ui.control).padding(8)
          .enabled(!this.saving && !this.streaming)
          .onClick(() => {
            this.saveAnswer(idx, idx < 0 ? '## AI 总结' : '## 追问 · ' + this.followUps[idx - 1].content, value, false)
          })
      }
    }.width('100%')
  }

  @Builder
  private historyList() {
    Scroll() {
      Column({ space: 10 }) {
        Text('历史会话').fontSize(this.ui.title).fontWeight(FontWeight.Bold).fontColor(this.fontPrimary)
        Text(this.articleTitle).fontColor(this.fontSecondary).fontSize(this.ui.secondary)
          .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
        Divider().color(this.dividerColor)
        ForEach(this.historyGroups(), (id: string) => {
          Row() {
            Text(this.versionLabel(id)).fontSize(this.ui.secondary).fontWeight(FontWeight.Medium)
              .fontColor(id === this.sourceId ? this.brandPrimary : this.fontSecondary).layoutWeight(1)
            Text(this.groupRows(id).length + ' 个会话').fontColor(this.fontTertiary).fontSize(this.ui.caption)
          }.width('100%')
          ForEach(this.groupRows(id), (chat: AiChat) => {
            Column({ space: 4 }) {
              Text((chat.id === this.chatId ? '●  ' : '') + (chat.model || '文献解读'))
                .fontColor(chat.id === this.chatId ? this.brandPrimary : this.fontPrimary).fontSize(this.ui.body)
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(new Date(chat.updatedAt).toLocaleString()).fontColor(this.fontSecondary).fontSize(this.ui.caption)
            }.width('100%').alignItems(HorizontalAlign.Start).padding(12).borderRadius(10)
              .backgroundColor(chat.id === this.chatId ? this.surface2 : this.surface)
              .enabled(!this.streaming && !this.saving).onClick(() => { this.loadOrStart(chat) })
          }, (chat: AiChat) => chat.id + ':' + chat.updatedAt + ':' + this.chatId)
        }, (id: string) => id + ':' + this.chatId + ':' + this.history.length + ':' + this.localVersion)
        if (!this.history.length) {
          Text('暂无对话记录').fontColor(this.fontTertiary)
        }
        if (this.moreChats) {
          Button('加载更早的会话').height(this.ui.control).enabled(!this.streaming)
            .onClick(() => { this.loadChatPage(true) })
        }
      }.padding(14).width('100%').alignItems(HorizontalAlign.Start)
    }.layoutWeight(1).width('100%').align(Alignment.Top)
  }

  @Builder
  private conversation() {
    Scroll(this.output) {
      Column({ space: 12 }) {
        if (this.shortWindow()) {
          this.sessionHints()
        }
        if (this.oldSource()) {
          Text('历史内容仅供查阅。重新生成将使用当前版本并新建会话。')
            .fontColor(this.fontSecondary).fontSize(this.ui.secondary).backgroundColor(this.surface2)
            .padding(10).borderRadius(10).width('100%')
        }
        Row({ space: 6 }) {
          Text('文献总结').fontWeight(FontWeight.Medium).fontSize(this.ui.body)
            .fontColor(this.fontPrimary).layoutWeight(1)
          if (!this.streaming && !this.stale && (!this.incomplete || this.oldSource())) {
            Button('重新生成').fontSize(this.ui.caption).fontColor(this.brandPrimary)
              .height(this.ui.control).backgroundColor(this.surface2).padding(9)
              .enabled(!this.saving).onClick(() => { this.startNewSession() })
          }
        }.width('100%')
        if (this.renderFinal && this.streamText.length) {
          MarkdownLite({
            content: this.streamText,
            fontPrimary: this.fontPrimary, fontSecondary: this.fontSecondary, fontTertiary: this.fontTertiary,
            brandPrimary: this.brandPrimary, codeBackground: this.codeBackground, dividerColor: this.dividerColor
          })
          this.answerActions(-1, this.streamText, this.summaryPage)
        } else if (this.streaming || this.streamText.length) {
          Text(this.streamText || '正在加载…').fontSize(this.ui.body).fontColor(this.fontSecondary)
            .width('100%').copyOption(CopyOptions.InApp)
        }
        ForEach(this.followUps, (fu: FollowUp, idx: number) => {
          if (fu.role === 'user') {
            Row() {
              Blank().width(14)
              Text(fu.content).fontSize(this.ui.body).fontColor(this.fontPrimary)
                .backgroundColor(this.surface2).borderRadius(12).padding(12)
                .constraintSize({ maxWidth: '90%' }).copyOption(CopyOptions.InApp)
            }.width('100%').justifyContent(FlexAlign.End)
          } else {
            Text('AI 助手').fontSize(this.ui.caption).fontColor(this.brandPrimary)
            Text(fu.content || '正在生成…').fontSize(this.ui.body).fontColor(this.fontPrimary)
              .width('100%').copyOption(CopyOptions.InApp)
            if (idx > 0 && fu.interrupted && !this.streaming && !this.oldSource()) {
              Button('重新提问').height(this.ui.control).fontColor(this.brandPrimary).backgroundColor(this.surface2)
                .enabled(!this.input.trim()).onClick(() => { this.input = this.followUps[idx - 1].content })
            }
            if (idx > 0 && fu.content && !fu.interrupted && (!this.streaming || idx !== this.followUps.length - 1)) {
              this.answerActions(idx, fu.content, fu.page ?? 0)
            }
          }
        }, (fu: FollowUp, idx: number) => this.chatId + ':' + idx + ':' + fu.content.length + ':' +
          this.streaming + ':' + this.saved.includes(idx) + ':' + this.saving + ':' + (fu.page ?? 0))
        if (this.incomplete && !this.streaming && !this.oldSource()) {
          Column({ space: 10 }) {
            Row() {
              Text('生成已暂停').fontSize(this.ui.secondary).fontColor(this.brandPrimary).layoutWeight(1)
              Text(this.plannedRounds ? '已完成 ' + this.completedRounds + ' / ' + this.plannedRounds + ' 轮' :
                '旧版分轮记录 · 完成状态未知').fontSize(this.ui.caption).fontColor(this.fontSecondary)
            }.width('100%')
            if (this.plannedRounds > 0) {
              Progress({ value: this.completedRounds, total: this.plannedRounds, type: ProgressType.Linear })
                .width('100%').color(this.brandPrimary)
              Text(this.completedRounds < this.plannedRounds ?
                '将从第 ' + (this.completedRounds + 1) + ' 轮继续。' : '各轮已完成，将继续生成整体总结。')
                .width('100%').fontSize(this.ui.caption).fontColor(this.fontSecondary)
            }
            Row({ space: 8 }) {
              Button('重新生成').fontSize(this.ui.secondary).height(this.ui.control).layoutWeight(1)
                .fontColor(this.brandPrimary).backgroundColor(this.surface)
                .onClick(() => { this.startNewSession() })
              if (this.plannedRounds) {
                Button('继续生成').fontSize(this.ui.secondary).height(this.ui.control).layoutWeight(1)
                  .backgroundColor(this.brandPrimary).fontColor(Color.White).onClick(() => { this.resumeRounds() })
              }
            }.width('100%')
          }.width('100%').backgroundColor(this.surface2).borderRadius(12).padding(12)
        } else if (this.stopped) {
          Text('已停止生成').fontSize(this.ui.caption).fontColor(this.fontSecondary)
        }
      }.padding({ left: 16, right: 16, top: 10, bottom: 14 }).width('100%').alignItems(HorizontalAlign.Start)
    }.width('100%').layoutWeight(1).scrollBar(BarState.Auto).align(Alignment.Top)
    if (!this.oldSource()) {
      Divider().color(this.dividerColor)
      Column({ space: 5 }) {
        if (!this.shortWindow()) {
          Row({ space: 8 }) {
            Toggle({ type: ToggleType.Switch, isOn: this.automatic }).selectedColor(this.brandPrimary)
              .enabled(!this.streaming).onChange((v: boolean) => { this.automatic = v })
            Text('自动新建笔记').fontSize(this.ui.caption).fontColor(this.fontSecondary).layoutWeight(1)
          }.width('100%')
        }
        Row({ space: 6 }) {
          TextInput({ placeholder: '针对这篇文献提问…', text: this.input })
            .fontSize(this.ui.secondary).height(this.ui.control).borderRadius(10).layoutWeight(1)
            .backgroundColor(this.surface2).fontColor(this.fontPrimary)
            .enabled(this.renderFinal && !this.streaming).onChange((v: string) => { this.input = v })
            .onSubmit(() => { this.sendFollowUp() })
          if (this.writingHistory || this.saving || this.finalizing) {
            Row({ space: 5 }) {
              LoadingProgress().width(16).height(16).color(this.brandPrimary)
              Text(this.saving ? '保存笔记' : this.writingHistory ? '保存会话' : '正在整理')
                .fontSize(this.ui.caption).fontColor(this.brandPrimary).maxLines(1)
            }.height(this.ui.control).padding({ left: 5, right: 5 })
          } else if (this.streaming) {
            Button('停止').fontSize(this.ui.secondary).height(this.ui.control).fontColor(this.brandPrimary)
              .backgroundColor(this.surface2).enabled(!this.stopped).onClick(() => { this.stopStreaming() })
          } else {
            Button('发送').fontSize(this.ui.secondary).height(this.ui.control).backgroundColor(this.brandPrimary)
              .fontColor(Color.White).enabled(this.renderFinal && !!this.input.trim() && !this.saving)
              .onClick(() => { this.sendFollowUp() })
          }
        }.width('100%')
      }.width('100%').padding({ left: 12, right: 12, top: 5, bottom: 5 })
    }
  }


  @Builder
  private sessionHints() {
    Text(this.articleTitle).fontSize(this.ui.caption).fontColor(this.fontSecondary)
      .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      .padding({ left: 16, right: 16, bottom: 10 }).width('100%')
    Divider().color(this.dividerColor)
    if (this.streaming && this.roundPhase) {
      Text(this.roundPhase).fontSize(this.ui.caption).fontColor(this.brandPrimary)
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).padding(8)
    }
    if (this.historyWriteFailed) {
      Text('会话历史未完整保存，请在关闭前复制内容或保存为笔记。')
        .fontColor(this.fontError).fontSize(this.ui.caption).width('100%')
    }
    if (this.errorMsg) {
      Text(this.errorMsg).fontSize(this.ui.caption).fontColor(this.fontError)
        .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis }).padding(8)
    }
  }

  private async appendToNote(heading: string, body: string, independent: boolean = false): Promise<boolean> {
    try {
      const block: string = LlmService.noteBlock(heading, body, this.activeSource)
      if (independent) {
        const id: number = this.activeSource && this.activeSource === this.sourceId ?
          await DBHelper.insertNote(this.articleId, block, 0, 0, 'item', true, this.activeSource) :
          await DBHelper.insertNote(this.articleId, block, 0, 0, 'item')
        if (id <= 0) throw new Error('笔记未保存')
      } else {
        await DBHelper.appendToItemNote(this.articleId, block, this.activeSource)
      }
      return true
    } catch (e) {
      this.errorMsg = '笔记保存失败：' + (e as Error).message
      return false
    }
  }

  build() {
    Row() {
      if (this.split()) {
        Column() {
          this.historyList()
        }.width('35%').height('100%').backgroundColor(this.surface2)
        Divider().vertical(true).height('100%').color(this.dividerColor)
      }
      Column() {
        Row({ space: 6 }) {
          Text(this.historyOpen && !this.split() ? '对话历史' : 'AI 文献解读').fontSize(this.ui.title)
            .fontWeight(FontWeight.Bold).fontColor(this.fontPrimary).layoutWeight(1)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.sourceId) {
            Text(this.versionLabel(this.activeSource)).fontSize(this.ui.caption)
              .fontColor(this.oldSource() ? this.fontSecondary : this.brandPrimary)
              .backgroundColor(this.surface2).padding(5).borderRadius(7)
              .maxLines(1).constraintSize({ maxWidth: '40%' }).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          if (!this.split()) {
            Button() {
            SymbolGlyph($r('sys.symbol.clock')).fontSize(19).fontColor([this.brandPrimary])
          }.width(this.ui.control).height(this.ui.control).padding(0).backgroundColor(this.surface2)
            .accessibilityText(this.historyOpen ? '返回对话' : '对话历史')
            .enabled(!this.streaming && !this.saving).onClick(() => { this.toggleHistory() })
          }
          Button('×').width(this.ui.control).height(this.ui.control).padding(0)
            .backgroundColor(this.surface).fontColor(this.fontSecondary).fontSize(22)
            .accessibilityText('关闭助手').onClick(() => {
              this.closed = true
              this.cancelRef.cancelled = true
              this.onClose()
            })
        }.width('100%').padding({ left: 12, right: 6, top: this.shortWindow() ? 0 : 6 })
        if (!this.shortWindow()) {
          this.sessionHints()
        }
        if (this.historyOpen && !this.split()) {
          this.historyList()
        } else {
          this.conversation()
        }
      }.layoutWeight(1).height('100%')
    }.width('100%').height('100%').backgroundColor(this.surface)
      .onAreaChange((_old: Area, area: Area) => {
        this.panelWidth = Number(area.width)
        this.panelHeight = Number(area.height)
      })
  }
}

@CustomDialog
export struct AiStreamDialog {
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  controller?: CustomDialogController
  @Link articleId: number
  @Link articleTitle: string
  @Link articleAbstract: string
  onFinished: () => void = () => {}
  expectedSource: string = ''
  onPage?: (articleId: number, page: number, source?: string) => void

  build() {
    Stack() {
      this.dialogContent()
    }.width('100%').height('100%')
      .padding({ left: this.fold.left, right: this.fold.right, top: this.fold.top, bottom: this.fold.bottom })
  }

  @Builder
  private dialogContent() {
    Column() {
      AiAssistantPanel({
        articleId: this.articleId, articleTitle: this.articleTitle, articleAbstract: this.articleAbstract,
        onFinished: this.onFinished, onClose: () => { this.controller?.close() },
        expectedSource: this.expectedSource,
        onPage: (id: number, page: number, source?: string) => {
          if (this.onPage) {
            this.controller?.close()
            this.onPage(id, page, source)
          }
        }
      })
    }.width(this.ui.compactWindow ? '100%' : '94%').constraintSize({ maxWidth: 872, maxHeight: 720 })
      .height(this.ui.compactWindow ? '96%' : '82%').borderRadius(15).clip(true)
  }
}
