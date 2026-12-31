import { display, window } from '@kit.ArkUI'
import { FoldInsets, LayoutMetrics } from './LayoutMetrics'

export class FoldMonitor {
  private static main: window.Window | undefined = undefined
  private static measured: FoldInsets = new FoldInsets()
  private static deviceLayout: number = 0
  private static wide: boolean = false

  // Keep the physical safety insets on every layout. A manual foldable
  // layout uses adjacent panes without fabricating a hinge on a flat screen.
  static useLayout(choice: number, width: number): void {
    const wide = width >= 620
    if (choice === FoldMonitor.deviceLayout && wide === FoldMonitor.wide) return
    FoldMonitor.deviceLayout = choice
    FoldMonitor.wide = wide
    FoldMonitor.publish()
  }

  private static publish(): void {
    const real = FoldMonitor.measured
    if (FoldMonitor.deviceLayout === 0) {
      AppStorage.setOrCreate('foldInsets', real)
      return
    }
    const adjusted = new FoldInsets()
    adjusted.top = real.top
    adjusted.bottom = real.bottom
    adjusted.left = real.left
    adjusted.right = real.right
    adjusted.expanded = FoldMonitor.deviceLayout === LayoutMetrics.foldable && FoldMonitor.wide &&
      !real.top && !real.bottom && !real.left && !real.right
    AppStorage.setOrCreate('foldInsets', adjusted)
  }
  private static keyboard: number = 0
  private static readonly keyboardChanged = (height: number): void => {
    FoldMonitor.keyboard = Math.max(0, height)
    FoldMonitor.refresh()
  }

  private static readonly refresh = (): void => {
    const win = FoldMonitor.main
    if (!win) return
    let inset = new FoldInsets()
    try {
      const state = display.getFoldStatus()
      if (state === display.FoldStatus.FOLD_STATUS_HALF_FOLDED || state === display.FoldStatus.FOLD_STATUS_EXPANDED ||
        state === display.FoldStatus.FOLD_STATUS_HALF_FOLDED_WITH_SECOND_HALF_FOLDED ||
        state === display.FoldStatus.FOLD_STATUS_EXPANDED_WITH_SECOND_HALF_FOLDED ||
        state === display.FoldStatus.FOLD_STATUS_HALF_FOLDED_WITH_SECOND_EXPANDED) {
        const props = win.getWindowProperties()
        const screen = display.getDefaultDisplaySync()
        const region = display.getCurrentFoldCreaseRegion()
        if (region.displayId === props.displayId && screen.id === props.displayId) {
          const bounds = props.windowRect
          const scale = screen.densityPixels
          const height = Math.max(0, bounds.height - FoldMonitor.keyboard)
          for (const r of region.creaseRects) {
            const x = r.left - bounds.left
            const y = r.top - bounds.top
            if (state === display.FoldStatus.FOLD_STATUS_EXPANDED) {
              // Only split across a central vertical crease. A floating window
              // entirely on one half keeps its normal tablet breakpoints.
              inset.expanded = region.creaseRects.length === 1 && scale > 0 &&
                bounds.width >= 620 * scale && r.height > r.width && y < height && y + r.height > 0 &&
                Math.abs(x + r.width / 2 - bounds.width / 2) <= Math.max(16 * scale, r.width)
              break
            }
            const l = inset.left * scale
            const t = inset.top * scale
            const w = bounds.width - l - inset.right * scale
            const h = height - t - inset.bottom * scale
            const part = FoldInsets.fromRect(w, h, x - l, y - t, r.width, r.height, scale)
            inset.left += part.left
            inset.right += part.right
            inset.top += part.top
            inset.bottom += part.bottom
          }
        }
      }
    } catch (_unsupported) {
      // External displays and older window managers can omit crease geometry.
    }
    FoldMonitor.measured = inset
    FoldMonitor.publish()
  }

  static start(stage: window.WindowStage): void {
    FoldMonitor.stop()
    try {
      if (!display.isFoldable()) return
      FoldMonitor.main = stage.getMainWindowSync()
      display.on('foldStatusChange', FoldMonitor.refresh)
      FoldMonitor.main.on('windowRectChange', FoldMonitor.refresh)
      try {
        FoldMonitor.main.on('keyboardHeightChange', FoldMonitor.keyboardChanged)
      } catch (_unsupportedKeyboard) {}
      FoldMonitor.refresh()
    } catch (_unsupported) {
      FoldMonitor.stop()
    }
  }

  static stop(): void {
    const win = FoldMonitor.main
    FoldMonitor.main = undefined
    FoldMonitor.keyboard = 0
    FoldMonitor.measured = new FoldInsets()
    if (!win) return
    try {
      display.off('foldStatusChange', FoldMonitor.refresh)
    } catch (_closed) {}
    try {
      win.off('windowRectChange', FoldMonitor.refresh)
    } catch (_closed) {}
    try {
      win.off('keyboardHeightChange', FoldMonitor.keyboardChanged)
    } catch (_closed) {}
    FoldMonitor.publish()
  }
}
