import { LayoutMetrics } from '../utils/LayoutMetrics'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { KeyCode } from '@kit.InputKit'

@Component
export struct SidebarOrderSettings {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('themeFontPrimary') primary: string = ''
  @StorageProp('themeFontSecondary') secondary: string = ''
  @StorageProp('themeFontAccent') accent: string = ''
  @StorageProp('themeFontError') errorColor: string = ''
  @StorageProp('themeRowSelected') selected: string = ''
  @StorageProp('sidebarOrder') @Watch('resetDrag') order: string = PreferencesUtil.defaultSidebarOrder
  @State saving: boolean = false
  @State error: boolean = false
  @State source: number = -1
  @State target: number = -1
  @State dragOffset: number = 0
  private disposed: boolean = false

  aboutToAppear(): void {
    if (this.disposed) this.saving = false
    this.disposed = false
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.resetDrag()
  }

  private t(zh: string, en: string): string {
    return PreferencesUtil.isAppLanguageZh() ? zh : en
  }

  private name(id: string): string {
    if (id === 'root_websites') return this.t('网站', 'Websites')
    if (id === 'root_library') return this.t('文库', 'Library')
    return this.t('订阅', 'Subscriptions')
  }

  private rowHeight(): number {
    return Math.max(44, this.ui.control + 6)
  }

  private async save(next: string): Promise<void> {
    if (this.saving || this.disposed || next === this.order) return
    this.saving = true
    this.error = false
    const saved = await PreferencesUtil.saveSidebarOrder(this.order, next)
    if (!this.disposed) {
      this.saving = false
      this.error = !saved
    }
  }

  private move(from: number, to: number): void {
    const keys = this.order.split(',')
    if (from < 0 || to < 0 || from >= keys.length || to >= keys.length || from === to) return
    const key = keys.splice(from, 1)[0]
    keys.splice(to, 0, key)
    this.save(keys.join(','))
  }

  // Rows keep their identity and keyboard focus when their positions change.
  // Resolve the current position on every gesture, including repeated key presses.
  private orderIndex(id: string): number {
    return this.order.split(',').indexOf(id)
  }

  private step(id: string, direction: number): void {
    if (this.saving || this.disposed || this.source >= 0) return
    const index = this.orderIndex(id)
    this.move(index, index + direction)
  }

  private gripKey(id: string, event: KeyEvent): boolean {
    if (this.disposed || event.type !== KeyType.Down) return false
    if (event.keyCode === KeyCode.KEYCODE_ESCAPE && this.source >= 0) {
      this.resetDrag()
      return true
    }
    if (event.getModifierKeyState?.(['Ctrl']) || event.getModifierKeyState?.(['Alt']) ||
      event.getModifierKeyState?.(['Shift'])) return false
    if (event.keyCode === KeyCode.KEYCODE_DPAD_UP) this.step(id, -1)
    else if (event.keyCode === KeyCode.KEYCODE_DPAD_DOWN) this.step(id, 1)
    else return false
    return true
  }

  private beginDrag(id: string, delta: number): void {
    const index = this.orderIndex(id)
    if (this.disposed || this.saving || this.source >= 0 || index < 0 || !Number.isFinite(delta)) return
    this.source = index
    this.drag(index, delta)
    try {
      this.getUIContext().getFocusController().requestFocus('sidebar_grip_' + id)
    } catch (_) {
      // A touch drag can continue without keyboard focus.
    }
  }

  private resetDrag(): void {
    this.source = -1
    this.target = -1
    this.dragOffset = 0
  }

  private drag(index: number, delta: number): void {
    if (this.source !== index || !Number.isFinite(delta)) return
    const height = this.rowHeight()
    const first = -index * height
    const last = (2 - index) * height
    this.dragOffset = Math.max(first, Math.min(last, delta))
    this.target = index + Math.round(this.dragOffset / height)
  }

  private drop(index: number, delta: number): void {
    if (this.source !== index) return
    this.drag(index, delta)
    const destination = this.target
    this.resetDrag()
    if (Number.isFinite(delta)) this.move(index, destination)
  }

  private shift(index: number): number {
    if (this.source < 0) return 0
    if (this.source === index) return this.dragOffset
    if (this.source < index && index <= this.target) return -this.rowHeight()
    if (this.source > index && index >= this.target) return this.rowHeight()
    return 0
  }

  @Builder
  private grip(id: string) {
    Column({ space: 3 }) {
      ForEach([0, 1, 2], (line: number) => {
        Row({ space: 3 }) {
          Row().width(3).height(3).borderRadius(2).backgroundColor(this.secondary)
          Row().width(3).height(3).borderRadius(2).backgroundColor(this.secondary)
        }
      }, (line: number) => String(line))
    }.width(this.ui.control).height(this.rowHeight()).justifyContent(FlexAlign.Center)
    .id('sidebar_grip_' + id).focusable(true).borderRadius(8)
    .accessibilityText(this.name(id) + this.t('，拖动或按上下方向键排序', ', drag or use the up and down keys to reorder'))
    .onKeyEvent((event: KeyEvent) => this.gripKey(id, event))
    .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Vertical, distance: 5 })
      .onActionStart((event: GestureEvent) => this.beginDrag(id, event.offsetY))
      .onActionUpdate((event: GestureEvent) => this.drag(this.orderIndex(id), event.offsetY))
      .onActionEnd((event: GestureEvent) => this.drop(this.orderIndex(id), event.offsetY))
      .onActionCancel(() => this.resetDrag()))
  }

  @Builder
  private arrow(id: string, step: number) {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph(step < 0 ? $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down'))
        .fontSize(15).fontColor([this.accent])
    }
    .width(this.ui.control).height(this.ui.control).padding(0).backgroundColor(Color.Transparent)
    .accessibilityText(this.name(id) + ' ' + (step < 0 ? this.t('上移', 'Move up') : this.t('下移', 'Move down')))
    .enabled(!this.saving && this.source < 0 && this.orderIndex(id) + step >= 0 && this.orderIndex(id) + step < 3)
    .onClick(() => this.step(id, step))
  }

  build() {
    Column() {
      Row({ space: 6 }) {
        Text(this.t('侧栏顺序', 'Sidebar order')).fontSize(this.ui.body).fontColor(this.primary)
          .fontWeight(FontWeight.Medium).layoutWeight(1)
        Button(this.t('恢复默认', 'Reset')).height(this.ui.control).padding({ left: 8, right: 8 })
          .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.secondary })
          .fontColor(this.accent).backgroundColor(Color.Transparent).constraintSize({ maxWidth: '48%' })
          .enabled(!this.saving && this.source < 0 && this.order !== PreferencesUtil.defaultSidebarOrder)
          .onClick(() => this.save(PreferencesUtil.defaultSidebarOrder))
      }.width('100%').padding({ left: 8 })
      Text(this.error ? this.t('顺序未保存，请重试', 'Order not saved. Try again.') :
        this.t('拖动左侧手柄，或点击箭头调整顺序', 'Drag a handle or use the arrows to reorder.'))
        .width('100%').padding({ left: 8, right: 8, bottom: 6 }).fontSize(this.ui.caption)
        .fontColor(this.error ? this.errorColor : this.secondary)
      Column() {
        ForEach(this.order.split(','), (id: string) => {
          Row() {
            this.grip(id)
            Text(this.name(id)).layoutWeight(1).fontSize(this.ui.body).fontColor(this.primary)
              .maxLines(2).minFontSize(12).maxFontSize(this.ui.body).textOverflow({ overflow: TextOverflow.Ellipsis })
            this.arrow(id, -1)
            this.arrow(id, 1)
          }.width('100%').height(this.rowHeight()).borderRadius(10)
          .backgroundColor(this.source === this.orderIndex(id) ? this.selected : Color.Transparent)
          .translate({ y: this.shift(this.orderIndex(id)) }).zIndex(this.source === this.orderIndex(id) ? 1 : 0)
        }, (id: string) => id)
      }.width('100%').onAreaChange(() => this.resetDrag())
    }
    .width('100%').padding(8).borderRadius(16).backgroundColor($r('app.color.settings_card_bg'))
    .margin({ bottom: 20 })
  }
}
