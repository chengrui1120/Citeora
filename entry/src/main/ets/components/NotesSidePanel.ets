import { pasteboard } from '@kit.BasicServicesKit'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { Note } from '../model/Note'
import { DBHelper } from '../model/DBHelper'
import { MarkdownLite } from '../utils/MarkdownLite'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'NotesSidePanel'
const AUTOSAVE_DELAY_MS: number = 2000

// Keep unsent text across selection changes and sidebar destruction, scoped
// to this process and article. Never write a draft onto a changed document.
class PendingNote {
  row: Note = new Note()
  previous: string = ''
}
const pendingNotes: Map<number, PendingNote> = new Map<number, PendingNote>()
const closingNotes: Map<number, Promise<void>> = new Map<number, Promise<void>>()

// The same editor serves the dock and the wider notes workspace.
@Component
export struct NotesSidePanel {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @Prop @Watch('onArticleChanged') currentArticleId: number = 0
  @Prop currentArticleTitle: string = ''
  @StorageProp('localDataVersion') @Watch('onLibraryChanged') localDataVersion: number = 0

  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @State rows: Note[] = []
  @State filter: number = 0
  @State opened: boolean = false
  @State combined: boolean = false
  @State wide: boolean = false
  @State panelHeight: number = 440
  @State saving: boolean = false
  @Prop expanded: boolean = false
  @StorageProp('notesBackRequest') @Watch('leaveEditor') backToken: number = 0
  @StorageProp('notesSaveRequest') @Watch('saveShortcut') saveToken: number = 0
  onClose: () => void = () => {}
  onExpand: (expand: boolean) => void = () => {}
  private zh: boolean = true
  @State heading: string = ''
  private marker: string = ''
  private headingPrefix: string = '# '
  private start: number = 0
  private end: number = 0
  private undo: string[] = []
  private editor: TextAreaController | undefined = undefined
  @State note: Note = new Note()
  @State hasNote: boolean = false
  @State editing: boolean = false
  @State editText: string = ''
  @State loadedArticleId: number = -1
  @State loadFailed: boolean = false
  @State saveFailed: boolean = false
  // One baseline per loaded document, shared by its queued saves only.
  private persisted: Note = new Note()
  private saveTimerId: number = -1
  private pendingDirty: boolean = false
  private loadVersion: number = 0
  private navigationIntent: number = 0
  private noteWrites: Promise<void> = Promise.resolve()

  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  codeBackground: string = '#F1F3F5'

  aboutToAppear(): void {
    this.zh = PreferencesUtil.isAppLanguageZh()
    if (canIUse('SystemCapability.ArkUI.ArkUI.Full')) {
      this.editor = new TextAreaController()
    }
    this.loadFor(this.currentArticleId, 'browse')
  }

  private onLibraryChanged(): void {
    // Leave an active document and unsaved edits under the note editor's
    // control. Its save path checks the persisted version before writing.
    if (this.currentArticleId > 0 && !this.editing && !this.pendingDirty && !this.saveFailed && !this.saving) {
      this.loadFor(this.currentArticleId, 'browse')
    }
  }

  private onArticleChanged(): void {
    this.filter = 0
    this.opened = false
    this.combined = false
    this.loadFor(this.currentArticleId, 'browse')
  }

  aboutToDisappear(): void {
    this.flushSave()
    this.loadVersion++
    this.loadedArticleId = -1
  }

  // Preserve the original document consolidation operation for an explicit
  // permanent merge. All normal reads use browse, including refresh and retry.
  private async loadFor(articleId: number, mode: string = 'merge', expected?: Note[]): Promise<void> {
    const selectedId = this.loadedArticleId === articleId && this.note ? this.note.id : 0
    // Capture the outgoing document before invalidating the old selection.
    this.flushSave()
    const version: number = ++this.loadVersion
    this.rows = []
    this.saving = false
    this.undo = []
    this.loadedArticleId = -1
    this.loadFailed = false
    this.saveFailed = false
    this.persisted = new Note()
    this.editing = false
    this.editText = ''
    this.note = new Note()
    this.hasNote = false
    if (articleId <= 0) return
    try {
      await this.noteWrites
      const closing: Promise<void> | undefined = closingNotes.get(articleId)
      if (closing !== undefined) await closing
      if (version !== this.loadVersion || articleId !== this.currentArticleId) return
      const rows: Array<Note> = await DBHelper.queryNotesByArticleId(articleId)
      if (version !== this.loadVersion || articleId !== this.currentArticleId) return
      if (rows.some((row: Note): boolean => row.articleId !== articleId)) {
        throw new Error('Note ownership changed during load')
      }
      const draft: PendingNote | undefined = pendingNotes.get(articleId)
      const preferred = draft ? draft.row.id : selectedId
      const active = rows.find((n: Note) => n.id === preferred)
      const target: Note = rows.length > 0 ? (mode === 'browse' && active ? active : rows[0]).clone() : new Note()
      target.articleId = articleId
      if (mode === 'merge' && rows.length > 1 && !draft) {
        if (expected && (expected.length !== rows.length || rows.some((n: Note, j: number) =>
          n.id !== expected[j].id || n.dateModified !== expected[j].dateModified || n.content !== expected[j].content))) {
          throw new Error('Notes changed before confirmation')
        }
        for (let i: number = 1; i < rows.length; i++) {
          if (rows[i].content.trim().length > 0) target.content += '\n\n' + rows[i].content
        }
        await DBHelper.updateNote(target, rows)
        if (version !== this.loadVersion || articleId !== this.currentArticleId) return
      }
      this.rows = mode === 'merge' && rows.length > 0 && !draft ? [target.clone()] : rows
      this.persisted = target.clone()
      if (draft !== undefined && (draft.row.id !== target.id || draft.row.content !== target.content)) {
        // Retain externally modified content as a separate row, never overwrite it.
        this.note = draft.row.clone()
        if (target.id !== draft.row.id || target.content !== draft.previous) this.note.id = 0
        this.opened = true
        this.combined = false
        this.editText = this.note.content
        this.readHeading()
        this.editing = true
        this.pendingDirty = true
        this.saveFailed = true
      } else {
        pendingNotes.delete(articleId)
        this.note = target
      }
      this.hasNote = this.note.id > 0
      this.loadedArticleId = articleId
      if (this.filter && !this.combined) this.reconcileFilter()
    } catch (e) {
      if (version === this.loadVersion && articleId === this.currentArticleId) this.loadFailed = true
      hilog.error(DOMAIN, TAG, 'Note load failed: ' + (e as Error).message)
    }
  }

  private isAi(row: Note): boolean {
    return /^(<!--AI-META:|##\s*(AI\b|追问|Follow-up))/.test(row.content.trim())
  }

  private matchesFilter(row: Note): boolean {
    return !this.filter || (this.filter === 2) === this.isAi(row)
  }

  private filtered(): Note[] {
    return this.rows.filter((row: Note) => this.matchesFilter(row))
  }

  private reconcileFilter(): void {
    // A live editor owns its draft, even if the user filters its row away.
    if (!this.ownsSelection() || this.editing || this.pendingDirty || this.saveFailed || this.saving) return
    if (this.note.id > 0 && this.matchesFilter(this.note)) return
    const first = this.rows.find((row: Note) => this.matchesFilter(row))
    this.note = first ? first.clone() : new Note()
    this.note.articleId = this.currentArticleId
    this.persisted = this.note.clone()
    this.hasNote = !!first
    this.opened = false
  }

  private changeFilter(index: number): void {
    if (index === this.filter && !this.combined) return
    this.navigationIntent = (this.navigationIntent ?? 0) + 1
    this.filter = index
    this.combined = false
    this.reconcileFilter()
  }

  private ownsSelection(): boolean {
    return this.loadedArticleId > 0 && this.loadedArticleId === this.currentArticleId &&
      this.note.articleId === this.loadedArticleId
  }

  private startEditing(): void {
    if (!this.ownsSelection()) return
    this.editing = true
    this.opened = true
    this.combined = false
    this.editText = this.note.content
    this.readHeading()
  }

  // Titles remain ordinary Markdown headings for export and existing readers.
  private readHeading(): void {
    const meta = this.editText.match(/^<!--AI-META:.*-->\r?\n/)
    this.marker = meta ? meta[0] : ''
    const match = this.editText.slice(this.marker.length).match(/^(#{1,6} +)([^\r\n]*)(?:\r?\n|$)/)
    this.heading = match ? match[2] : ''
    this.headingPrefix = match ? match[1] : '# '
    this.start = 0
    this.end = 0
    this.undo = []
  }

  private editorBody(): string {
    const value = this.editText.slice(this.marker.length)
    return this.heading ? value.replace(/^#{1,6} +[^\r\n]*(?:\r?\n|$)/, '') : value
  }

  private updateBody(body: string, formatting: boolean = false): void {
    if (!formatting && body !== this.editorBody()) this.undo = []
    this.onEditText(this.marker + (this.heading ? this.headingPrefix + this.heading + '\n' : '') + body)
  }

  private onEditText(value: string): void {
    if (!this.editing || !this.ownsSelection()) return
    if (value === this.editText) return
    this.editText = value
    this.saving = true
    this.pendingDirty = true
    if (this.saveTimerId !== -1) clearTimeout(this.saveTimerId)
    this.saveTimerId = setTimeout((): void => {
      this.saveTimerId = -1
      this.flushSave()
    }, AUTOSAVE_DELAY_MS)
  }

  /** Persist pending edits immediately (debounce expiry, blur, tab switch). */
  private flushSave(retry: boolean = false): void {
    if (this.saveTimerId !== -1) {
      clearTimeout(this.saveTimerId)
      this.saveTimerId = -1
    }
    if (!this.pendingDirty) return
    this.pendingDirty = false
    this.saveNow(retry)
  }

  private saveNow(retry: boolean): void {
    const articleId: number = this.loadedArticleId
    const target: Note = this.note
    if (articleId <= 0 || target.articleId !== articleId) return
    const version: number = this.loadVersion
    const content: string = this.editText
    const persisted: Note = this.persisted
    target.content = content
    // A second save while the first INSERT is in flight must update its id.
    this.noteWrites = this.noteWrites.then(async (): Promise<void> => {
      // Explicit retry uses the same recovery policy as reopening a draft.
      // A conflicting document stays untouched. Ordinary saves still compare
      // against the original baseline under the database writer lock.
      if (retry && target.id > 0) {
        const rows: Note[] = await DBHelper.queryNotesByArticleId(articleId)
        const latest: Note | undefined = rows.find((row: Note): boolean => row.id === target.id)
        if (latest === undefined || (latest.content !== persisted.content && latest.content !== content)) {
          target.id = 0
        } else if (latest.content === content) {
          persisted.content = content
        }
      }
      if (target.id > 0) {
        const update: Note = target.clone()
        update.content = content
        await DBHelper.updateNote(update, [], persisted.content)
      } else {
        const id: number = await DBHelper.insertNote(articleId, content, 0, 0, 'item')
        if (id <= 0) throw new Error('No note id returned')
        target.id = id
      }
      // Even after switching tabs, a later save of the outgoing note must
      // compare against the last successful write in this queue.
      persisted.content = content
      pendingNotes.delete(articleId)
      if (version === this.loadVersion && this.note === target && this.ownsSelection()) {
        const committed = target.clone()
        committed.content = content
        committed.dateModified = Date.now()
        this.rows = [committed].concat(this.rows.filter((row: Note) => row.id !== target.id))
        this.saving = content !== this.editText || this.noteWrites !== queued
        if (!this.saving) this.pendingDirty = false
        this.hasNote = true
        this.saveFailed = false
      }
    }).catch((e: Error): void => {
      const draft: PendingNote = new PendingNote()
      draft.row = target.clone()
      draft.row.content = content
      draft.previous = persisted.content
      pendingNotes.set(articleId, draft)
      if (this.noteWrites !== queued) return
      if (version === this.loadVersion && this.note === target && this.ownsSelection()) {
        this.pendingDirty = true
        this.opened = true
        this.saving = false
        this.saveFailed = true
        this.editing = true
      }
      try {
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.citation_save_failed') })
      } catch (_unmounted) {
      }
      hilog.error(DOMAIN, TAG, 'Note save failed: ' + e.message)
    })
    const queued: Promise<void> = this.noteWrites
    closingNotes.set(articleId, queued)
    queued.then((): void => {
      if (closingNotes.get(articleId) === queued) closingNotes.delete(articleId)
    })
  }

  private finishEditing(): void {
    this.flushSave(this.saveFailed)
    this.editing = false
  }

  private deleteNoteDoc(articleId: number, noteId: number): void {
    if (!this.ownsSelection() || !this.hasNote || articleId !== this.loadedArticleId ||
      noteId <= 0 || this.note.id !== noteId) return
    if (this.saveTimerId !== -1) clearTimeout(this.saveTimerId)
    this.saveTimerId = -1
    const baseline: Note = this.persisted
    const draft: PendingNote = new PendingNote()
    draft.row = this.note.clone()
    draft.row.content = this.editText
    const keepDraft: boolean = this.pendingDirty
    this.pendingDirty = false
    this.noteWrites = this.noteWrites.then(async (): Promise<void> => {
      await DBHelper.deleteNote(noteId, true, articleId, baseline.content)
      pendingNotes.delete(articleId)
    }).catch((e: Error): void => {
      if (keepDraft) {
        draft.previous = baseline.content
        pendingNotes.set(articleId, draft)
      }
      hilog.error(DOMAIN, TAG, 'Note delete failed: ' + e.message)
      try {
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.citation_save_failed') })
      } catch (_unmounted) {
      }
    })
    this.loadFor(articleId, 'browse')
  }


  @Builder
  private markdown(text: string) {
    MarkdownLite({
      content: this.clean(text),
      fontPrimary: this.fontPrimary,
      fontSecondary: this.fontSecondary,
      fontTertiary: this.fontTertiary,
      brandPrimary: this.brandPrimary,
      codeBackground: this.buttonSecondaryBg,
      dividerColor: this.dividerColor
    })
  }

  private label(zh: string, en: string): string {
    return this.zh ? zh : en
  }

  private clean(text: string): string {
    return text.replace(/<!--AI-META:[^>]*-->/g, '').trim()
  }

  private title(row: Note): string {
    return this.clean(row.content).split('\n')[0].replace(/^#+\s*/, '').slice(0, 64) ||
      this.label('无标题', 'Untitled')
  }

  private async settle(): Promise<boolean> {
    if (!this.ownsSelection()) return false
    const version = this.loadVersion
    this.flushSave(this.saveFailed)
    const queued = this.noteWrites
    await queued
    return queued === this.noteWrites && version === this.loadVersion && this.ownsSelection() &&
      !this.pendingDirty && !this.saveFailed
  }

  private async choose(id: number): Promise<void> {
    // A click on the current row must never close an active editor. A later
    // choice supersedes earlier continuations waiting on the same write.
    const intent = (this.navigationIntent ?? 0) + 1
    this.navigationIntent = intent
    if (id > 0 && this.editing && this.note.id === id) return
    const generation = this.loadVersion
    if (!await this.settle() || intent !== this.navigationIntent || generation !== this.loadVersion ||
      this.pendingDirty || this.saving) return
    const selected = this.rows.find((item: Note) => item.id === id && this.matchesFilter(item))
    if (id > 0 && !selected) return
    this.loadVersion++
    this.note = selected ? selected.clone() : new Note()
    this.hasNote = this.note.id > 0
    this.note.articleId = this.currentArticleId
    this.persisted = this.note.clone()
    this.opened = true
    this.editing = false
    this.combined = false
    this.undo = []
    this.start = 0
    this.end = 0
    if (!selected) {
      this.filter = 0
      this.startEditing()
    }
  }

  private saveShortcut(): void {
    if (this.editing) this.flushSave(this.saveFailed)
  }

  private async leaveEditor(): Promise<void> {
    const intent = (this.navigationIntent ?? 0) + 1
    this.navigationIntent = intent
    if (!this.ownsSelection() || (!this.opened && !this.editing)) {
      this.onClose()
      return
    }
    if (!await this.settle() || intent !== this.navigationIntent) return
    this.editing = false
    this.combined = false
    this.opened = false
    this.loadFor(this.currentArticleId, 'browse')
  }

  private async combinedView(): Promise<void> {
    const intent = (this.navigationIntent ?? 0) + 1
    this.navigationIntent = intent
    if (!await this.settle() || intent !== this.navigationIntent) return
    this.editing = false
    this.opened = true
    this.filter = 0
    this.combined = true
    await this.loadFor(this.currentArticleId, 'browse')
  }

  private async confirmChange(merge: boolean): Promise<void> {
    const version = this.loadVersion
    const articleId = this.loadedArticleId
    const id = this.note.id
    const rows = this.rows.map((n: Note) => n.clone())
    if (this.editing || this.saveFailed || !this.ownsSelection() ||
      (!merge && !this.matchesFilter(this.note))) return
    try {
      const result = await this.getUIContext().getPromptAction().showDialog({
        title: merge ? this.label('永久合并全部笔记？', 'Permanently merge all notes?') :
          this.label('删除这条笔记？', 'Delete this note?'),
        message: merge ? this.label('内容将写入同一条笔记，原记录将无法分别编辑。', 'The original records will become a single note.') :
          this.title(this.note),
        buttons: [
          { text: $r('app.string.btn_cancel'), color: this.fontSecondary },
          { text: $r('app.string.btn_confirm'), color: this.fontError }
        ]
      })
      if (result.index !== 1 || version !== this.loadVersion || !this.ownsSelection() ||
        id !== this.note.id || this.editing || this.combined !== merge) return
      this.opened = false
      this.combined = false
      this.filter = 0
      if (merge) await this.loadFor(articleId, 'merge', rows)
      else this.deleteNoteDoc(articleId, id)
    } catch (_cancelled) {}
  }

  private async copyNote(): Promise<void> {
    const value = this.combined ? this.rows.map((n: Note) => this.clean(n.content)).join('\n\n') :
      this.clean(this.editing ? this.editText : this.note.content)
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, value))
      this.getUIContext().getPromptAction().showToast({ message: this.label('已复制', 'Copied') })
    } catch (_failed) {
      try {
        this.getUIContext().getPromptAction().showToast({ message: this.label('复制失败', 'Copy failed') })
      } catch (_closed) {}
    }
  }

  private formatText(prefix: string, suffix: string): void {
    if (!this.editing) return
    if (!prefix) {
      const previous = this.undo.pop()
      if (previous !== undefined) this.updateBody(previous, true)
      return
    }
    const body = this.editorBody()
    const start = Math.max(0, Math.min(body.length, this.start))
    const end = Math.max(start, Math.min(body.length, this.end))
    this.undo.push(body)
    if (this.undo.length > 12) this.undo.shift()
    this.updateBody(body.slice(0, start) + prefix + body.slice(start, end) + suffix + body.slice(end), true)
    this.start = end + prefix.length
    this.end = this.start
    this.editor?.caretPosition(this.end)
  }

  @Builder
  private action(text: string, active: boolean, run: () => void) {
    Button(text, { buttonStyle: ButtonStyleMode.NORMAL }).fontSize(this.ui.secondary)
      .fontColor(active ? Color.White : this.fontPrimary)
      .backgroundColor(active ? this.brandPrimary : this.buttonSecondaryBg)
      .constraintSize({ minHeight: this.ui.control }).padding({ left: 11, right: 11 })
      .borderRadius(9).onClick(run)
  }

  @Builder
  private list() {
    Column({ space: 10 }) {
      Row({ space: 6 }) {
        Text($r('app.string.rpane_notes')).fontSize(this.ui.title).fontColor(this.fontPrimary).fontWeight(FontWeight.Bold)
        Text(this.filtered().length.toString()).fontSize(this.ui.secondary).fontColor(this.fontSecondary).layoutWeight(1)
        this.action(this.expanded ? '↙' : '⤢', false, () => {
          this.onExpand(!this.expanded)
        })
        this.action(this.label('＋ 新建', '+ New'), true, () => { this.choose(0) })
      }.width('100%')
      Text(this.currentArticleTitle).fontSize(this.ui.secondary).fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary).width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      Row({ space: 4 }) {
        ForEach([this.label('全部', 'All'), this.label('手动', 'Manual'), this.label('AI 笔记', 'AI')],
          (text: string, index: number) => {
            Button(text, { buttonStyle: ButtonStyleMode.NORMAL }).fontSize(this.ui.caption).layoutWeight(1)
              .constraintSize({ minHeight: this.ui.control }).padding(4).borderRadius(8)
              .fontColor(this.filter === index ? Color.White : this.fontSecondary)
              .backgroundColor(this.filter === index ? this.brandPrimary : this.buttonSecondaryBg)
              .onClick(() => { this.changeFilter(index) })
          })
      }.width('100%')
      List({ space: 9 }) {
        ForEach(this.filtered(), (row: Note) => {
          ListItem() {
            Column({ space: 7 }) {
              Text(this.title(row)).fontWeight(FontWeight.Medium).fontSize(this.ui.body).fontColor(this.fontPrimary)
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.clean(row.content).split('\n').slice(1).join(' ').trim() || this.clean(row.content))
                .fontSize(this.ui.secondary).fontColor(this.fontSecondary).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              Text((this.isAi(row) ? 'AI' : this.label('手动', 'Manual')) + ' · ' + new Date(row.dateModified).toLocaleDateString())
                .fontSize(this.ui.caption).fontColor(this.fontSecondary)
            }.padding(12).width('100%').alignItems(HorizontalAlign.Start)
            .border({ width: 1, color: this.note.id === row.id && !this.combined ? this.brandPrimary : this.dividerColor })
            .borderRadius(12).onClick(() => { this.choose(row.id) })
          }
        }, (row: Note) => row.id.toString() + ':' + row.dateModified.toString())
        if (this.filtered().length === 0) {
          ListItem() {
            Text(this.label('暂无笔记', 'No notes')).fontSize(this.ui.body).fontColor(this.fontSecondary)
          }
        }
      }.layoutWeight(1).width('100%')
        .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
      if (this.rows.length > 0) {
        this.action(this.label('合并阅读全部笔记', 'Read all together'), false, () => { this.combinedView() })
      }
    }.padding(12).height('100%')
  }

  @Builder
  private documentPanel() {
    Column({ space: 8 }) {
      Row({ space: 6 }) {
        if (!this.wide || this.combined) {
          this.action('‹', false, () => { this.leaveEditor() })
        }
        Text(this.combined ? this.label('合并阅读 · 只读', 'Combined · Read only') :
          this.saveFailed ? this.label('保存失败，草稿已保留', 'Draft retained · Save failed') :
          this.saving ? this.label('保存中…', 'Saving…') :
          this.note.id > 0 ? this.label('已保存到本机', 'Saved locally') : this.label('新笔记', 'New note'))
          .fontSize(this.ui.caption).layoutWeight(1).fontColor(this.saveFailed ? this.fontError : this.fontSecondary)
        this.action(this.label('复制', 'Copy'), false, () => { this.copyNote() })
        if (!this.editing && !this.combined && this.note.id > 0) {
          this.action(this.label('删除', 'Delete'), false, () => { this.confirmChange(false) })
        }
      }.width('100%')
      if (this.editing) {
        if (!this.matchesFilter(this.note)) {
          Text(this.label('正在编辑的笔记不在筛选结果中', 'Editing a note outside this filter'))
            .width('100%').fontSize(this.ui.caption).fontColor(this.brandPrimary)
        }
        Scroll() {
          Row({ space: 4 }) {
            this.action('B', false, () => { this.formatText('**', '**') })
            this.action('I', false, () => { this.formatText('*', '*') })
            this.action('H', false, () => { this.formatText('## ', '') })
            this.action('•', false, () => { this.formatText('- ', '') })
            this.action('❞', false, () => { this.formatText('> ', '') })
            this.action('↶', false, () => { this.formatText('', '') })
          }
        }.scrollable(ScrollDirection.Horizontal).width('100%')
        TextInput({ text: this.heading, placeholder: this.label('笔记标题（可选）', 'Note title (optional)') })
          .fontWeight(FontWeight.Medium).fontSize(this.ui.title).height(this.ui.control)
          .backgroundColor(this.buttonSecondaryBg).borderRadius(8).onChange((value: string) => {
            const body = this.editorBody()
            this.heading = value
            this.updateBody(body)
          })
        TextArea({ text: this.editorBody(), controller: this.editor })
          .fontSize(this.ui.body).width('100%').layoutWeight(1).borderRadius(8)
          .backgroundColor(this.buttonSecondaryBg)
          .onTextSelectionChange((start: number, end: number) => { this.start = start; this.end = end })
          .onChange((value: string) => { this.updateBody(value) })
        this.action(this.saveFailed ? this.label('重试', 'Retry') : this.label('保存并完成', 'Save and finish'), true,
          () => { this.leaveEditor() })
      } else {
        Scroll() {
          Column({ space: 12 }) {
            if (this.combined) {
              ForEach(this.rows, (row: Note) => {
                this.markdown(row.content)
                Divider().color(this.dividerColor)
              }, (row: Note) => row.id.toString() + ':' + row.dateModified.toString())
            } else if (this.note.id > 0) {
              this.markdown(this.note.content)
            } else {
              Text($r('app.string.notes_empty')).fontColor(this.fontSecondary).fontSize(this.ui.secondary)
            }
          }.width('100%')
        }.layoutWeight(1).width('100%')
        if (this.combined && this.rows.length > 1) {
          this.action(this.label('永久合并…', 'Merge permanently…'), false, () => { this.confirmChange(true) })
        } else if (!this.combined) {
          this.action(this.label('编辑', 'Edit'), true, () => { this.startEditing() })
        }
      }
    }.padding(12).height('100%')
  }

  build() {
    Column() {
      if (this.currentArticleId <= 0) {
        Text($r('app.string.notes_select_article')).fontSize(this.ui.secondary).fontColor(this.fontSecondary)
      } else if (this.loadFailed) {
        Text($r('app.string.empty_load_failed')).fontColor(this.fontSecondary)
        Button($r('app.string.btn_retry')).onClick(() => { this.loadFor(this.currentArticleId, 'browse') })
      } else if (this.loadedArticleId !== this.currentArticleId) {
        LoadingProgress().width(24).height(24)
      } else {
        Row() {
          if (this.wide || !this.opened) {
            Scroll() {
              Column() { this.list() }.width('100%')
                .height(Math.max(this.panelHeight, this.ui.control * 3 + 210))
            }.width(this.wide ? this.fold.expanded ? '50%' : '42%' : '100%').height('100%')
              .align(Alignment.Top).scrollBar(BarState.Auto)
          }
          if (this.wide || this.opened) {
            Scroll() {
              Column() {
                if (!this.combined && !this.editing && this.filter !== 0 && !this.hasNote) {
                  Text(this.label('当前筛选下暂无笔记', 'No notes in this filter'))
                    .fontSize(this.ui.body).fontColor(this.fontSecondary)
                } else {
                  this.documentPanel()
                }
              }.width('100%')
                .height(Math.max(this.panelHeight, this.editing ? this.ui.control * 4 + 208 : 252))
            }.layoutWeight(1).height('100%').align(Alignment.Top).scrollBar(BarState.Auto)
          }
        }.width('100%').height('100%')
      }
    }.width('100%').height('100%').justifyContent(FlexAlign.Center)
    .onAreaChange((_old: Area, area: Area) => {
      if (typeof area.width === 'number') this.wide = area.width >= 620
      if (typeof area.height === 'number' && area.height > 0) this.panelHeight = Math.floor(area.height)
    })
  }
}
