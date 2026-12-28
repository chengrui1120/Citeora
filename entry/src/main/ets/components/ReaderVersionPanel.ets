import { Attachment } from '../model/Attachment'
import { AiChat, AiMessage } from '../model/AiChat'
import { DBHelper, PdfAnnotationSnapshot } from '../model/DBHelper'
import { LayoutMetrics } from '../utils/LayoutMetrics'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { PdfTranslationPolicy, ReaderPassageDraft } from './PdfTranslationPolicy'

interface ReaderVersion {
  file: Attachment
  ordinal: number
  marks: number
  chats: number
  more: boolean
  page: number
  pages: number
  recoveries: number
  passages: ReaderPassageDraft[]
}

interface MarkEntry {
  page: number
  body: string
  kind: string
  color: string
}

@Component
export struct ReaderVersionPanel {
  @Prop articleId: number = 0
  @Prop version: string = ''
  @Prop path: string = ''
  @Prop page: number = 1
  @Prop pages: number = 0
  @Prop mode: number = 0
  @Prop assistantEnabled: boolean = false
  @Prop currentJson: string = '[]'
  @Prop canRestore: boolean = false
  @Prop hasDownload: boolean = false
  onClose: () => void = () => {}
  onMode: (index: number) => void = () => {}
  onAssistant: () => void = () => {}
  onMark: (page: number) => void = () => {}
  onMarks: () => void = () => {}
  onRecover: () => void = () => {}
  onResume: (draft: ReaderPassageDraft) => void = () => {}
  onRestore: (current: Attachment, target: Attachment, key: string) => void = () => {}
  onDownload: (digest: string) => void = () => {}
  recoveryCount: (version: string) => number = () => 0
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('themeFontPrimary') ink: string = ''
  @StorageProp('themeFontSecondary') muted: string = ''
  @StorageProp('themeFontAccent') accent: string = ''
  @StorageProp('themeFontError') error: string = ''
  @StorageProp('themeDividerColor') line: string = ''
  @StorageProp('themeInputBackground') field: string = ''
  @StorageProp('themeComponentBackground') paper: string = ''
  @StorageProp('themeRowSelected') selected: string = ''
  @StorageProp('themeBrandPrimary') brand: string = ''
  @StorageProp('themeFontOnBrand') onBrand: string = ''
  @StorageProp('localDataVersion') @Watch('reload') revision: number = 0
  @State private loading: boolean = true
  @State private failed: boolean = false
  @State private versions: ReaderVersion[] = []
  @State private pending: string[] = []
  @State private marks: MarkEntry[] = []
  @State private chats: AiChat[] = []
  @State private more: boolean = false
  @State private chat: number = 0
  @State private messages: AiMessage[] = []
  @State private busy: boolean = false
  @State private chatFailed: boolean = false
  private epoch: number = 0
  private zh: boolean = PreferencesUtil.isAppLanguageZh()

  private t(zh: string, en: string): string {
    return this.zh ? zh : en
  }

  aboutToAppear(): void { this.reload() }
  aboutToDisappear(): void { this.epoch++ }

  private entries(raw: string): MarkEntry[] {
    const value = JSON.parse(PdfAnnotationSnapshot.recoverLocalBounds(raw)) as Object
    const payload = typeof value === 'string' ? JSON.parse(value as string) as Object : value
    if (!PdfAnnotationSnapshot.validPayload(payload)) throw new Error('Invalid annotations')
    return (payload as Record<string, Object>[]).map((entry: Record<string, Object>): MarkEntry => {
      const position = entry['position'] as Record<string, Object> | undefined
      const page = Number(entry['page'] || (Number(position?.['pageIndex']) + 1))
      const color = String(entry['color'] || '')
      const type = String(entry['type'] || '')
      const text = String(entry['text'] || entry['quote'] || '')
      const kind = type === 'textHighlight' ? this.t('高亮', 'Highlight') :
        type === 'underline' ? this.t('下划线', 'Underline') :
        type === 'ink' ? this.t('手写', 'Ink') : this.t('批注', 'Annotation')
      return { page: Number.isSafeInteger(page) && page > 0 ? page : 0, body: text,
        kind: kind, color: /^#[0-9a-f]{6}$/i.test(color) ? color : this.brand }
    })
  }

  private async reload(): Promise<void> {
    const token = ++this.epoch
    const owner = this.articleId
    this.failed = false
    this.loading = true
    this.chat = 0
    this.busy = false
    this.chatFailed = false
    try {
      const files = await DBHelper.queryAttachmentsByItemId(owner)
      files.sort((a: Attachment, b: Attachment) => a.createdTime - b.createdTime || a.id.localeCompare(b.id))
      if (!this.version) {
        const legacy = new Attachment()
        legacy.itemId = owner
        legacy.fileName = this.path.split('/').pop() || 'PDF'
        files.unshift(legacy)
      }
      const versions: ReaderVersion[] = []
      const drafts = PdfTranslationPolicy.passages(owner)
      const entries = this.entries(this.currentJson)
      const source = await DBHelper.aiSourceId(owner)
      if (this.version && source !== 'pdf:' + this.version) throw new Error('PDF has changed')
      for (let i = 0; i < files.length; i++) {
        if (token !== this.epoch) return
        const file = files[i]
        const current = file.id === this.version
        const data = current ? null : await DBHelper.pdfVersionData(owner, file.id)
        if (!current && !data) continue
        const chats = await DBHelper.articleChatPage(owner, 0, current ? source : 'pdf:' + file.id)
        if (token !== this.epoch) return
        if (current) {
          this.chats = chats.slice(0, 50)
          this.more = chats.length > 50
        }
        let count = entries.length
        if (!current) {
          try {
            count = this.entries(data?.marks?.annotationsJson ?? '[]').length
          } catch (_) {
            count = -1
          }
        }
        versions.push({ file: file, ordinal: i + 1, marks: count, chats: Math.min(chats.length, 50),
          more: chats.length > 50, page: current ? this.page : data?.reading?.currentPage ?? 0,
          pages: current ? this.pages : data?.reading?.totalPages ?? 0, recoveries: this.recoveryCount(file.id),
          passages: drafts.filter((d: ReaderPassageDraft) => d.version === (file.id || this.path)) })
      }
      const pending: string[] = []
      if (this.hasDownload) {
        for (const info of await DBHelper.pendingPdfVersions(owner)) {
          if (info.digest) pending.push(info.digest)
        }
      }
      if (token !== this.epoch) return
      if (!versions.some((v: ReaderVersion) => v.file.id === this.version)) throw new Error('No active PDF')
      this.versions = versions.sort((a: ReaderVersion, b: ReaderVersion) =>
        a.file.id === this.version ? -1 : b.file.id === this.version ? 1 : b.ordinal - a.ordinal)
      this.pending = pending
      this.marks = entries
    } catch (_) {
      if (token === this.epoch) this.failed = true
    } finally {
      if (token === this.epoch) this.loading = false
    }
  }

  private async readChat(id: number): Promise<void> {
    if (this.busy) return
    const token = this.epoch
    this.busy = true
    this.chatFailed = false
    try {
      const source = await DBHelper.aiSourceId(this.articleId)
      if (token !== this.epoch) return
      if (this.version && source !== 'pdf:' + this.version) throw new Error('PDF has changed')
      if (!id) {
        const rows = await DBHelper.articleChatPage(this.articleId, this.chats.length, source)
        if (token !== this.epoch) return
        this.more = rows.length > 50
        this.chats = this.chats.concat(rows.slice(0, 50))
        return
      }
      if (!this.chats.some((v: AiChat) => v.id === id && v.articleId === this.articleId && v.sourceId === source)) return
      const messages = await DBHelper.queryAiMessages(id)
      if (token !== this.epoch) return
      this.messages = messages.filter((m: AiMessage) => m.kind !== 'plan' && m.chatId === id)
      this.chat = id
    } catch (_) {
      if (token === this.epoch) this.chatFailed = true
    } finally {
      if (token === this.epoch) this.busy = false
    }
  }

  private info(row: ReaderVersion): string {
    const details: string[] = []
    if (row.file.createdTime) details.push(new Date(row.file.createdTime).toLocaleDateString())
    if (row.pages > 0) details.push((row.page > 0 ? row.page + '/' : '') + row.pages + this.t(' 页', ' pp.'))
    if (row.file.fileSize > 0) details.push((row.file.fileSize / 1048576).toFixed(1) + ' MB')
    return details.join('  ·  ')
  }

  @Builder
  private tab(label: string, index: number) {
    Button(label).layoutWeight(1).height(this.ui.control).padding(3).fontSize(this.ui.secondary).borderRadius(9)
      .backgroundColor(this.mode === index ? this.paper : Color.Transparent)
      .fontColor(this.mode === index ? this.accent : this.muted)
      .accessibilitySelected(this.mode === index).onClick(() => { this.mode = index; this.onMode(index) })
  }

  @Builder
  private versionCard(row: ReaderVersion, active: boolean) {
    Column({ space: 7 }) {
      Row({ space: 9 }) {
        Text('V' + row.ordinal).fontSize(this.ui.title).fontWeight(FontWeight.Bold)
          .fontColor(active ? this.accent : this.muted)
        Column({ space: 5 }) {
          Text(row.file.fileName).fontSize(this.ui.body).fontWeight(FontWeight.Medium)
            .fontColor(this.ink).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.info(row)) {
            Text(this.info(row)).fontSize(this.ui.caption).fontColor(this.muted)
          }
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }.width('100%')
      Text((row.marks === -1 ? this.t('批注不可读', 'Unreadable annotations') :
        row.marks + this.t(' 条批注', ' annotations')) + '   ·   ' + row.chats +
        (row.more ? '+' : '') + this.t(' 个会话', ' chats'))
        .fontSize(this.ui.secondary).fontColor(this.muted)
      if (row.recoveries > 0) {
        Text(row.recoveries + this.t(' 份未保存的批注，可重开该版本恢复', ' pending snapshots. Reopen to recover.'))
          .fontSize(this.ui.caption).fontColor(this.error)
        if (active) {
          Button(this.t('重新打开并恢复批注', 'Reopen and recover')).height(this.ui.control)
            .fontSize(this.ui.secondary).fontColor(this.accent).backgroundColor(this.paper).onClick(this.onRecover)
        }
      }
      ForEach(row.passages, (draft: ReaderPassageDraft) => {
        Column({ space: 6 }) {
          Text(this.t('未保存批注 · 第 ', 'Draft · p. ') + draft.page + this.t(' 页', ''))
            .fontSize(this.ui.secondary).fontColor(this.accent)
          Text(draft.text || draft.source).fontColor(this.ink).fontSize(this.ui.secondary)
            .maxLines(4).textOverflow({ overflow: TextOverflow.Ellipsis }).copyOption(CopyOptions.InApp)
          Button(active ? this.t('继续编辑草稿', 'Resume draft') :
            this.t('切换到 V', 'Switch to V') + row.ordinal + this.t(' 并恢复草稿', ' and resume'))
            .enabled(active || this.canRestore).height(this.ui.control).width('100%').padding(3)
            .fontColor(this.accent).fontSize(this.ui.secondary).backgroundColor(this.paper)
            .onClick(() => {
              if (active) this.onResume(draft)
              else this.onRestore(this.versions[0].file, row.file, draft.key)
            })
        }.padding(9).width('100%').borderRadius(10).backgroundColor(this.field).alignItems(HorizontalAlign.Start)
      }, (draft: ReaderPassageDraft) => draft.key)
      if (!active && this.canRestore) {
        Button(this.t('对比版本与切换', 'Compare and switch')).width('100%').height(this.ui.control)
          .fontSize(this.ui.secondary).fontColor(this.accent).backgroundColor(this.field)
          .onClick(() => { this.onRestore(this.versions[0].file, row.file, '') })
      }
    }.width('100%').alignItems(HorizontalAlign.Start).padding(12).borderRadius(12)
      .border({ width: 1, color: active ? this.brand : this.line })
      .backgroundColor(active ? this.selected : this.paper)
  }

  @Builder
  private versionList() {
    Text(this.t('当前版本', 'Current PDF')).fontSize(this.ui.secondary).fontColor(this.muted)
    if (this.versions.length > 0) {
      this.versionCard(this.versions[0], true)
    }
    if (this.versions.length > 1 || this.pending.length > 0) {
      Text(this.t('历史版本', 'Previous PDFs')).fontSize(this.ui.secondary).fontColor(this.muted)
    }
    ForEach(this.versions.slice(1), (version: ReaderVersion) => {
      this.versionCard(version, false)
    }, (version: ReaderVersion) => version.file.id + ':' + this.epoch)
    ForEach(this.pending, (digest: string) => {
      Button(this.t('下载云端版本 · ', 'Download PDF · ') + digest.slice(0, 8)).height(this.ui.control)
        .fontSize(this.ui.secondary).fontColor(this.accent).backgroundColor(this.field)
        .onClick(() => { this.onDownload(digest) })
    })
    Text(this.t('批注和 AI 会话按 PDF 版本分别保存。', 'Annotations and AI chats belong to a specific PDF version.'))
      .fontSize(this.ui.caption).fontColor(this.muted)
  }

  @Builder
  private annotations() {
    if (this.versions.length && this.versions[0].passages.length > 0) {
      ForEach(this.versions[0].passages, (draft: ReaderPassageDraft) => {
        Button(this.t('恢复第 ', 'Resume draft on p. ') + draft.page + this.t(' 页的草稿', ''))
          .height(this.ui.control).fontSize(this.ui.secondary).fontColor(this.accent)
          .backgroundColor(this.field).onClick(() => { this.onResume(draft) })
      }, (draft: ReaderPassageDraft) => draft.key)
    }
    if (!this.marks.length) {
      Text(this.t('当前版本暂无批注', 'No annotations yet')).fontSize(this.ui.body).fontColor(this.muted)
    }
    ForEach(this.marks, (mark: MarkEntry) => {
      Column({ space: 6 }) {
        Row() {
          Row().width(11).height(11).borderRadius(3).backgroundColor(mark.color)
          Text(mark.kind).fontSize(this.ui.secondary).fontColor(this.ink).padding({ left: 7 })
          Blank()
          if (mark.page > 0) {
            Button(this.t('第 ', 'p. ') + mark.page + this.t(' 页 →', ' →')).height(this.ui.control)
              .fontSize(this.ui.secondary).fontColor(this.accent).backgroundColor(Color.Transparent)
              .onClick(() => { this.onMark(mark.page) })
          }
        }.width('100%')
        if (mark.body) {
          Text(mark.body).fontSize(this.ui.body).fontColor(this.ink).maxLines(5)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).copyOption(CopyOptions.InApp)
        }
        Divider().color(this.line)
      }.width('100%').alignItems(HorizontalAlign.Start)
    }, (_item: MarkEntry, index: number) => this.epoch + ':' + index)
  }

  @Builder
  private conversations() {
    if (this.busy) {
      LoadingProgress().width(24).height(24)
    } else if (this.chat) {
      Button(this.t('‹ 返回会话列表', '‹ Back to chats')).height(this.ui.control)
        .fontSize(this.ui.secondary).fontColor(this.accent).backgroundColor(this.field)
        .onClick(() => { this.chat = 0; this.messages = [] })
      ForEach(this.messages, (msg: AiMessage) => {
        Text(msg.content).width('100%').fontSize(this.ui.body).fontColor(this.ink).padding(10)
          .copyOption(CopyOptions.InApp).backgroundColor(msg.role === 'user' ? this.selected : this.field)
          .borderRadius(10)
      }, (msg: AiMessage) => msg.id.toString())
    } else {
      if (!this.chats.length) {
        Text(this.t('此版本暂无 AI 会话', 'No AI chats on this version')).fontSize(this.ui.body).fontColor(this.muted)
      }
      ForEach(this.chats, (row: AiChat) => {
        Column({ space: 7 }) {
          Text(row.model || row.title).fontColor(this.ink).fontSize(this.ui.body)
          Text(new Date(row.updatedAt).toLocaleString() + '   →').fontSize(this.ui.caption).fontColor(this.muted)
        }.padding(12).width('100%').borderRadius(10).alignItems(HorizontalAlign.Start).backgroundColor(this.field)
          .onClick(() => { this.readChat(row.id) })
      }, (row: AiChat) => row.id.toString())
      if (this.more) {
        Button(this.t('更多会话', 'More chats')).height(this.ui.control).fontSize(this.ui.secondary)
          .backgroundColor(this.field).fontColor(this.accent).onClick(() => { this.readChat(0) })
      }
      if (this.chatFailed) {
        Text(this.t('读取失败，请重试', 'Unable to load. Retry.')).fontColor(this.error).fontSize(this.ui.secondary)
      }
    }
  }

  build() {
    Column() {
      Row() {
        Text(this.t('版本与批注', 'PDF versions')).fontSize(this.ui.title).fontWeight(FontWeight.Medium)
          .fontColor(this.ink).layoutWeight(1)
        Button('×').height(this.ui.control).width(this.ui.control).fontSize(22).fontColor(this.muted)
          .backgroundColor(Color.Transparent).accessibilityText(this.t('关闭', 'Close')).onClick(this.onClose)
      }.padding({ left: 15, right: 6, top: 4, bottom: 4 }).width('100%')
      Row({ space: 3 }) {
        this.tab(this.t('版本记录', 'Versions'), 0)
        this.tab(this.t('批注 ', 'Marks ') + this.marks.length, 1)
        this.tab(this.t('AI 会话', 'AI chats'), 2)
      }.padding(3).backgroundColor(this.field).borderRadius(10).width('92%')
      Scroll() {
        Column({ space: 10 }) {
          if (this.loading) {
            LoadingProgress().width(26).height(26)
          } else if (this.failed) {
            Text(this.t('版本已变化或读取失败，请重新打开 PDF。', 'The PDF changed or is unavailable. Reopen this file.'))
              .fontSize(this.ui.body).fontColor(this.error)
            Button(this.t('重试', 'Retry')).height(this.ui.control).backgroundColor(this.field)
              .fontColor(this.accent).onClick(() => { this.reload() })
          } else if (this.mode === 0) {
            this.versionList()
          } else if (this.mode === 1) {
            this.annotations()
          } else {
            this.conversations()
          }
        }.padding(14).width('100%').alignItems(HorizontalAlign.Start)
      }.layoutWeight(1).width('100%').align(Alignment.Top)
      Divider().color(this.line)
      Row({ space: 8 }) {
        if (this.mode !== 0) {
          Button(this.t('版本记录', 'Versions')).layoutWeight(1).height(this.ui.control).padding(3)
            .fontColor(this.ink).fontSize(this.ui.secondary).backgroundColor(this.field)
            .onClick(() => { this.mode = 0; this.onMode(0) })
        }
        Button(this.mode === 1 ? this.t('管理批注', 'Manage marks') :
          this.mode === 2 && this.assistantEnabled ? this.t('打开 AI 助手', 'Open AI') :
          this.t('查看原文', 'Read PDF')).layoutWeight(1.3).height(this.ui.control).padding(3)
          .fontColor(this.onBrand).backgroundColor(this.brand).fontSize(this.ui.secondary)
          .onClick(() => {
            if (this.mode === 1) this.onMarks()
            else if (this.mode === 2 && this.assistantEnabled) this.onAssistant()
            else this.onClose()
          })
      }.padding(10).width('100%')
    }.width('100%').height('100%').backgroundColor(this.paper)
  }
}
