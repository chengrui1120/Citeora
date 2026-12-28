import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { Tag } from '../model/Tag'
import { DBHelper } from '../model/DBHelper'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { KeyCode } from '@kit.InputKit'

@CustomDialog
export struct TagSelectorDialog {
  controller: CustomDialogController
  articleId: number = 0
  dateAdded: number = 0
  title: string = ''
  onSaved: (id: number) => void = () => {}
  onClose: () => void = () => {}
  registerClose: (close: () => void) => void = () => {}
  private discarding: boolean = false
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('themeFontPrimary') ink: string = ''
  @StorageProp('themeFontSecondary') dim: string = ''
  @StorageProp('themeFontError') red: string = ''
  @StorageProp('themeComponentBackground') paper: string = ''
  @StorageProp('themeInputBackground') soft: string = ''
  @StorageProp('themeFontAccent') accent: string = ''
  @StorageProp('themeBrandPrimary') brand: string = ''
  @StorageProp('themeFontOnBrand') white: string = ''
  @StorageProp('themeDividerColor') line: string = ''
  @State widthVp: number = 0
  @State heightVp: number = 0
  @State tags: Tag[] = []
  @State selected: number[] = []
  @State query: string = ''
  @State name: string = ''
  @State color: number = 0
  @State editId: number = 0
  @State editing: boolean = false
  @State error: string = ''
  @State saving: boolean = false
  @State ready: boolean = false
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  private before: number[] = []
  private base: Tag[] = []
  private nextId: number = -1
  private closed: boolean = false
  private palette: string[] = Tag.palette

  aboutToAppear(): void {
    this.registerClose(() => this.cancel())
    this.load()
  }

  aboutToDisappear(): void {
    this.closed = true
    this.onClose()
  }

  private async load(): Promise<void> {
    this.error = ''
    try {
      const all = await DBHelper.tagChoices()
      const current = await DBHelper.queryTagsByArticleId(this.articleId)
      if (this.closed) return
      this.before = current.map((row: Tag) => row.id)
      if (this.before.some((id: number) => !all.some((tag: Tag) => tag.id === id))) throw new Error('tag_conflict')
      all.forEach((t: Tag) => {
        const color = PreferencesUtil.getLayoutNumber('tagColor.' + t.id, 0)
        t.color = this.palette[color] ? color : 0
      })
      this.base = all
      this.tags = all.map((tag: Tag) => tag.clone())
      this.selected = this.before.slice()
      this.ready = true
    } catch (_) {
      this.error = this.zh ? '无法加载标签，请重试' : 'Could not load tags'
    }
  }

  private async commit(): Promise<void> {
    if (!this.ready || this.saving || this.closed) return
    this.saving = true
    this.error = ''
    try {
      const map = await DBHelper.saveArticleTagSelection(this.articleId, this.dateAdded, this.base,
        this.tags, this.before, this.selected)
      for (const tag of this.tags) {
        if (this.base.find((old: Tag) => old.id === tag.id)?.color !== tag.color) {
          PreferencesUtil.setLayoutNumber('tagColor.' + (map.get(tag.id) ?? tag.id), tag.color)
        }
      }
      this.onSaved(this.articleId)
      if (!this.closed) this.controller.close()
    } catch (e) {
      this.error = (e as Error).message === 'tag_conflict' ?
        (this.zh ? '标签已变化或重名，请重新打开核对' : 'Tags changed. Reopen to review.') :
        (this.zh ? '未能保存，请重试' : 'Could not save. Retry.')
    } finally {
      this.saving = false
    }
  }

  private toggle(id: number): void {
    this.selected = this.selected.includes(id) ? this.selected.filter((x: number) => x !== id) : this.selected.concat([id])
  }

  private edit(tag?: Tag): void {
    this.editId = tag?.id ?? 0
    this.color = tag?.color ?? 0
    this.name = tag ? tag.name : this.query.trim()
    this.error = ''
    this.editing = true
  }

  private duplicate(text: string, except: number = 0): boolean {
    return this.tags.some((t: Tag) => t.id !== except && t.name.trim().toLowerCase() === text.trim().toLowerCase())
  }

  private applyTag(): void {
    const name = this.name.trim()
    if (!name || this.duplicate(name, this.editId)) {
      this.error = this.zh ? '请输入非空且不重复的名称' : 'Enter a unique tag name'
      return
    }
    const tag = new Tag()
    tag.name = name
    tag.color = this.color
    tag.id = this.editId || this.nextId--
    tag.count = this.tags.find((old: Tag) => old.id === tag.id)?.count ?? 0
    this.tags = [tag].concat(this.tags.filter((old: Tag) => old.id !== tag.id))
    if (!this.editId) this.selected = this.selected.concat([tag.id])
    this.query = ''
    this.error = ''
    this.editing = false
  }

  private hasChanges(): boolean {
    if (this.editing) {
      const old = this.tags.find((row: Tag) => row.id === this.editId)
      return this.name !== (old ? old.name : '') || this.color !== (old?.color ?? 0)
    }
    if (this.tags.length !== this.base.length || this.before.length !== this.selected.length ||
      this.before.some((id: number) => !this.selected.includes(id))) return true
    const prior = new Map<number, Tag>()
    for (const tag of this.base) prior.set(tag.id, tag)
    return this.tags.some((tag: Tag) => {
      const old = prior.get(tag.id)
      return !old || old.name !== tag.name || old.color !== tag.color
    })
  }

  private cancel(): void {
    if (this.saving || this.closed || this.discarding) return
    if (!this.hasChanges()) {
      this.discard()
      return
    }
    this.discarding = true
    this.getUIContext().showAlertDialog({
      title: this.zh ? '放弃未保存的标签修改？' : 'Discard unsaved tag changes?',
      message: this.editing ? (this.zh ? '当前名称或颜色尚未应用。' : 'The name or color has not been applied.') :
        (this.zh ? '关闭后，本次标签选择和编辑将丢失。' : 'Closing discards your selection and edits.'),
      primaryButton: {
        value: this.zh ? '继续编辑' : 'Keep editing',
        action: () => { this.discarding = false }
      },
      secondaryButton: {
        value: this.zh ? '放弃修改' : 'Discard',
        action: () => { this.discarding = false; this.discard() }
      },
      cancel: () => { this.discarding = false }
    })
  }

  private discard(): void {
    if (this.editing) {
      this.editing = false
      this.error = ''
    } else this.controller.close()
  }

  private wide(): boolean {
    return this.widthVp >= 640
  }

  @Builder
  private picked() {
    Column({ space: 6 }) {
      if (this.heightVp >= 500 || this.wide()) {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.doc_text')).fontColor([this.accent]).fontSize(20)
          Text(this.title).layoutWeight(1).fontColor(this.ink).fontWeight(FontWeight.Medium)
            .fontSize(this.ui.body).maxLines(this.wide() ? 3 : 1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.width('100%').padding(10).backgroundColor(this.soft).borderRadius(10)
      }
      Row() {
        Text((this.zh ? '已选标签 · ' : 'Selected · ') + this.selected.length).fontColor(this.dim)
          .fontSize(this.ui.secondary).layoutWeight(1)
        Button(this.zh ? '清空' : 'Clear').fontSize(this.ui.secondary).fontColor(this.accent)
          .height(this.ui.control).backgroundColor(Color.Transparent).onClick(() => { this.selected = [] })
      }.width('100%')
      Scroll() {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.tags.filter((t: Tag) => this.selected.includes(t.id)), (tag: Tag) => {
            Button({ type: ButtonType.Normal }) {
              Row({ space: 5 }) {
                Row().width(9).height(9).borderRadius(5).backgroundColor(this.palette[tag.color])
                Text(tag.name).fontSize(this.ui.secondary).fontColor(this.ink).maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
                SymbolGlyph($r('sys.symbol.xmark')).fontSize(12).fontColor([this.dim])
              }
            }.height(this.ui.control).padding({ left: 9, right: 9 }).backgroundColor(this.soft)
              .constraintSize({ maxWidth: '96%' }).borderRadius(9).margin({ right: 5, bottom: 5 })
              .onClick(() => this.toggle(tag.id))
          }, (tag: Tag) => JSON.stringify([tag.id, tag.name, tag.color]))
        }.width('100%')
      }.width('100%').constraintSize({ maxHeight: this.wide() ? Math.max(52, this.heightVp - 330) :
        this.heightVp < 500 ? this.ui.control + 5 : 99 })
    }.width('100%')
  }

  @Builder
  private choices() {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        TextInput({ placeholder: $r('app.string.ph_search_or_new_tag'), text: this.query })
          .layoutWeight(1).height(this.ui.control).fontSize(this.ui.body).fontColor(this.ink).backgroundColor(this.soft)
          .onChange((v: string) => { this.query = v })
        Button('+').width(this.ui.control).height(this.ui.control).fontSize(22).fontColor(this.accent).padding(0)
          .accessibilityText($r('app.string.tip_add_tag')).backgroundColor(this.soft).onClick(() => this.edit())
      }.width('100%')
      List() {
        if (this.query.trim().length && !this.duplicate(this.query)) {
          ListItem() {
            Button((this.zh ? '新建「' : 'Create “') + this.query.trim() + (this.zh ? '」' : '”'))
              .fontSize(this.ui.body).fontColor(this.accent).height(this.ui.control)
              .backgroundColor(this.soft).onClick(() => this.edit())
          }
        }
        ForEach(this.tags.filter((tag: Tag) => tag.name.toLowerCase().includes(this.query.trim().toLowerCase())),
          (tag: Tag) => {
            ListItem() {
              Row() {
                Row({ space: 8 }) {
                  Checkbox().select(this.selected.includes(tag.id)).hitTestBehavior(HitTestMode.None).width(18).height(18)
                  Row().width(9).height(9).borderRadius(5).backgroundColor(this.palette[tag.color])
                  Text(tag.name).fontColor(this.ink).fontSize(this.ui.body).layoutWeight(1).maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(tag.count.toString()).fontColor(this.dim).fontSize(this.ui.caption)
                }.layoutWeight(1).constraintSize({ minHeight: this.ui.control }).onClick(() => this.toggle(tag.id))
                Button('•••').width(this.ui.control).height(this.ui.control).fontColor(this.dim).fontSize(this.ui.body)
                  .padding(0).backgroundColor(Color.Transparent).accessibilityText(this.zh ? '编辑标签' : 'Edit tag')
                  .onClick(() => this.edit(tag))
              }.width('100%').padding({ top: 3, bottom: 3 })
            }
          }, (tag: Tag) => JSON.stringify([tag.id, tag.name, tag.color]))
      }.width('100%').layoutWeight(1).divider({ strokeWidth: 1, color: this.line })
        .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
    }.width('100%').height('100%')
  }

  @Builder
  private editor() {
    Scroll() {
      Column({ space: 12 }) {
        TextInput({ text: this.name, placeholder: this.zh ? '标签名称' : 'Tag name' }).fontSize(this.ui.body)
          .fontColor(this.ink).height(this.ui.control).onChange((v: string) => { this.name = v })
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
          ForEach(this.palette, (color: string, index: number) => {
            Button(this.color === index ? '✓' : '', { type: ButtonType.Circle }).fontSize(18).fontColor(Color.White)
              .padding(0).width(this.ui.control).height(this.ui.control).backgroundColor(color)
              .accessibilityText((this.zh ? '颜色 ' : 'Color ') + (index + 1)).onClick(() => { this.color = index })
          })
        }.width('100%')
        if (this.editId > 0) {
          Text(this.zh ? '完成后，该标签在所有关联文献中都会更新。' : 'Changes apply to all linked papers.')
            .fontColor(this.dim).fontSize(this.ui.secondary)
        }
      }.width('100%')
    }.width('100%').height('100%').align(Alignment.Top)
  }

  @Builder
  private panelContents() {
    Column() {
      Row() {
        Text(this.editing ? (this.zh ? '编辑标签' : 'Edit tag') : $r('app.string.dialog_tag_management_title'))
          .fontSize(this.ui.title).fontColor(this.ink).fontWeight(FontWeight.Bold).layoutWeight(1)
        Button('×').width(this.ui.control).height(this.ui.control).fontColor(this.dim).fontSize(22)
          .backgroundColor(Color.Transparent).padding(0).onClick(() => this.cancel())
      }.width('100%')
      if (this.ready) {
        Row({ space: 18 }) {
          if (this.wide()) {
            Scroll() { this.picked() }.layoutWeight(1).height('100%').align(Alignment.Top)
          }
          Column({ space: 8 }) {
            if (!this.wide() && !this.editing && this.heightVp > 380) {
              this.picked()
            }
            Column() {
              if (this.editing) {
                this.editor()
              } else {
                this.choices()
              }
            }.width('100%').layoutWeight(1)
          }.height('100%').layoutWeight(this.wide() && !this.fold.expanded ? 1.4 : 1)
        }.width('100%').layoutWeight(1)
      } else {
        Blank()
      }
      if (this.error) {
        Text(this.error).fontSize(this.ui.caption).fontColor(this.red)
      }
      Row({ space: 12 }) {
        Button($r('app.string.btn_cancel')).layoutWeight(1).height(this.ui.control)
          .fontColor(this.ink).backgroundColor(this.soft).onClick(() => this.cancel())
        Button(this.editing ? (this.zh ? '应用' : 'Apply') : !this.ready ? $r('app.string.btn_retry') :
          (this.zh ? '完成 ' : 'Done ') + '(' + this.selected.length + ')')
          .layoutWeight(1.4).height(this.ui.control).fontColor(this.white).backgroundColor(this.brand)
          .enabled(this.ready || !!this.error).onClick(() => {
            if (!this.ready) this.load()
            else if (this.editing) this.applyTag()
            else this.commit()
          })
      }.width('100%').padding({ top: 8 })
    }.width('100%').height(this.heightVp < 288 ? 280 : '100%')
      .padding(this.heightVp < 385 ? 7 : this.ui.gutter)
  }

  build() {
    Stack() {
      Stack({ alignContent: this.wide() ? Alignment.Center : Alignment.Bottom }) {
        Column() {
          if (this.heightVp < 288) {
            Scroll() {
              this.panelContents()
            }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto)
          } else {
            this.panelContents()
          }
        }.width(this.wide() ? Math.min(820, this.widthVp - 36) : '100%')
          .height(Math.min(594, LayoutMetrics.dialogHeight(this.widthVp, this.heightVp)))
          .backgroundColor(this.paper).borderRadius(18).clip(true)
          .enabled(!this.saving)
          .onKeyEvent((event: KeyEvent) => {
            if (event.type !== KeyType.Down || event.keyCode !== KeyCode.KEYCODE_ESCAPE) return false
            this.cancel()
            return true
          })
      }.width('100%').height('100%').onAreaChange((_old: Area, area: Area) => {
        this.widthVp = Number(area.width)
        this.heightVp = Number(area.height)
      })
    }.width('100%').height('100%').padding({ left: this.fold.left, right: this.fold.right,
      top: this.fold.top, bottom: this.fold.bottom })
  }
}
