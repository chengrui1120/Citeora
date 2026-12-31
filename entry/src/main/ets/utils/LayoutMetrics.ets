// Layout dimensions are vp. Text sizes are fp so the system font scale still applies.
export class LayoutMetrics {
  caption: number
  secondary: number
  body: number
  title: number
  heading: number
  control: number
  toolbar: number
  gutter: number
  rowPadding: number
  tableRow: number
  compactWindow: boolean
  desktop: boolean
  // 0 follows the actual device and adaptive window breakpoints. Overrides
  // change presentation only, never permissions or the cloud device identity.
  deviceLayout: number
  static readonly phone: number = 1
  static readonly tablet: number = 2
  static readonly foldable: number = 3
  static readonly computer: number = 4

  static layoutChoice(value: number): number {
    return Number.isInteger(value) && value >= 0 && value <= LayoutMetrics.computer ? value : 0
  }

  constructor(width: number = 0, height: number = 0, density: number = 0, text: number = 0,
    desktop: boolean = false, deviceLayout: number = 0) {
    this.deviceLayout = LayoutMetrics.layoutChoice(deviceLayout)
    this.desktop = this.deviceLayout === 0 ? desktop : this.deviceLayout === LayoutMetrics.computer
    this.compactWindow = width < 600 || this.deviceLayout === LayoutMetrics.phone
    const short = height > 0 && height < 500
    const comfortable = density === 1 || (density === 0 && !this.desktop && !short)
    const compact = density === 3 || (density === 0 && short)
    const offset = text === 1 ? -1 : (text === 2 ? 2 : 0)
    this.caption = Math.max(12, (comfortable ? 13 : 12) + offset)
    this.secondary = Math.max(12, (comfortable ? 14 : 13) + offset)
    this.body = (comfortable ? 15 : 14) + offset
    this.title = (comfortable ? 16 : 15) + offset
    this.heading = (comfortable ? 20 : 18) + offset
    this.control = this.desktop && !comfortable && desktop ? (compact ? 34 : 36) : 44
    this.toolbar = Math.max(this.control + 4, compact ? 42 : (comfortable ? 54 : 48))
    this.gutter = width < 360 ? 12 : (width < 600 ? 16 : (compact ? 12 : (comfortable ? 20 : 16)))
    this.rowPadding = compact ? 5 : (comfortable ? 11 : 8)
    this.tableRow = compact ? 46 : (comfortable ? 64 : 54)
  }

  // A wide desktop row opens at the displayed value and chevron. Let ArkUI
  // place the menu within the current window if it cannot fit below the row.
  get choiceMenuOptions(): MenuOptions | undefined {
    if (!this.desktop) return undefined
    return { placement: Placement.BottomRight, showInSubWindow: false }
  }

  get selectAlignment(): MenuAlignType {
    return this.desktop ? MenuAlignType.END : MenuAlignType.START
  }

  get selectAvoidance(): AvoidanceMode {
    return this.desktop ? AvoidanceMode.AVOID_AROUND_TARGET : AvoidanceMode.COVER_TARGET
  }

  static sidebar(value: number, left: boolean): number {
    if (!Number.isFinite(value) || value <= 0) return left ? 260 : 320
    return Math.round(Math.max(left ? 224 : 288, Math.min(left ? 380 : 460, value)))
  }

  static drawer(width: number, left: boolean): number {
    const preferred = left ? Math.min(300, Math.max(240, width * 0.78)) :
      Math.min(380, Math.max(288, width * 0.86))
    return Math.min(Math.max(width, 0), preferred)
  }

  static minCenter(reader: boolean): number {
    return reader ? 560 : 410
  }

  static searchRow(width: number, control: number): number {
    return Math.min(540, Math.max(0, width - 16 - (width < 360 ? 0 : control)))
  }

  static dialogWidth(width: number): number {
    if (width < 600) return Math.max(0, width)
    return Math.min(960, width - Math.min(80, Math.max(48, (width - 600) / 4)))
  }

  static dialogHeight(width: number, height: number): number {
    if (height < 500) return Math.max(0, height - 8)
    if (width < 600) return Math.round(height * 0.92)
    return Math.min(660, height - 48)
  }
}

// On a half-folded device, choose the larger usable pane. Both rectangles
// are screen-relative physical pixels. Padding in ArkUI must be in vp.
export class FoldInsets {
  expanded: boolean = false
  top: number = 0
  left: number = 0
  right: number = 0
  bottom: number = 0

  static fromRect(width: number, height: number, x: number, y: number, w: number, h: number,
    scale: number): FoldInsets {
    const result = new FoldInsets()
    if (!(scale > 0) || width <= 0 || height <= 0 || x >= width || y >= height || x + w <= 0 || y + h <= 0) {
      return result
    }
    const margin = 8 * scale
    if (w > h && w >= width * 0.8) {
      const below = height - y - h
      if (Math.max(y, below) < 320 * scale + margin) return result
      if (y >= below) result.bottom = Math.ceil((height - y + margin) / scale)
      else result.top = Math.ceil((y + h + margin) / scale)
    } else if (h > w && h >= height * 0.8) {
      const after = width - x - w
      if (Math.max(x, after) < 320 * scale + margin) return result
      if (x >= after) result.right = Math.ceil((width - x + margin) / scale)
      else result.left = Math.ceil((x + w + margin) / scale)
    }
    return result
  }
}
