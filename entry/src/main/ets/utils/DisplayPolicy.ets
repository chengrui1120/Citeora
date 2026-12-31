import { display, UIContext, window } from '@kit.ArkUI'
import { deviceInfo } from '@kit.BasicServicesKit'
import { LayoutMetrics } from './LayoutMetrics'
import { PreferencesUtil } from './PreferencesUtil'

// Menu positions are stable. A lock stores the actual orientation, so
// reopening the app from a differently oriented home screen keeps the lock.
export class DisplayPolicy {
  private static readonly lockBase: number = 10
  private static readonly fixedBase: number = 3
  private static rotationWork: Promise<void> = Promise.resolve()
  private static savingLayout: boolean = false

  static hardware(): number {
    if (deviceInfo.deviceType === '2in1' || deviceInfo.deviceType === 'pc') return LayoutMetrics.computer
    try {
      if (display.isFoldable()) return LayoutMetrics.foldable
    } catch (_unsupported) {}
    return deviceInfo.deviceType === 'tablet' ? LayoutMetrics.tablet : LayoutMetrics.phone
  }

  static async chooseLayout(value: number): Promise<boolean> {
    if (DisplayPolicy.savingLayout || LayoutMetrics.layoutChoice(value) !== value) return false
    DisplayPolicy.savingLayout = true
    try {
      return await PreferencesUtil.saveDisplaySetting('deviceLayout', value)
    } finally {
      DisplayPolicy.savingLayout = false
    }
  }

  static normalize(value: number): number {
    if (!Number.isInteger(value)) return 0
    if (value === 1 || (value >= DisplayPolicy.fixedBase && value < DisplayPolicy.fixedBase + 4) ||
      (value >= DisplayPolicy.lockBase && value < DisplayPolicy.lockBase + 4)) return value
    return 0
  }

  static choice(value: number): number {
    const saved = DisplayPolicy.normalize(value)
    return saved >= DisplayPolicy.lockBase ? 2 : saved
  }

  static fixedIndex(value: number): number {
    const saved = DisplayPolicy.normalize(value)
    if (saved < DisplayPolicy.fixedBase) return -1
    return saved - (saved >= DisplayPolicy.lockBase ? DisplayPolicy.lockBase : DisplayPolicy.fixedBase)
  }

  static orientation(value: number): window.Orientation {
    if (value === 1) return window.Orientation.AUTO_ROTATION
    switch (DisplayPolicy.fixedIndex(value)) {
      case 0: return window.Orientation.PORTRAIT
      case 1: return window.Orientation.LANDSCAPE
      case 2: return window.Orientation.PORTRAIT_INVERTED
      case 3: return window.Orientation.LANDSCAPE_INVERTED
      default: return window.Orientation.AUTO_ROTATION_RESTRICTED
    }
  }

  private static current(win: window.Window): number {
    try {
      const screen = display.getDisplayByIdSync(win.getWindowProperties().displayId)
      switch (screen.orientation) {
        case display.Orientation.PORTRAIT: return DisplayPolicy.lockBase
        case display.Orientation.LANDSCAPE: return DisplayPolicy.lockBase + 1
        case display.Orientation.PORTRAIT_INVERTED: return DisplayPolicy.lockBase + 2
        case display.Orientation.LANDSCAPE_INVERTED: return DisplayPolicy.lockBase + 3
      }
    } catch (_unavailable) {}
    throw new Error('Unknown screen orientation')
  }

  private static async request(win: window.Window, mode: window.Orientation): Promise<boolean> {
    if (deviceInfo.deviceType === 'phone' || deviceInfo.deviceType === 'tablet') {
      try {
        if (win.getPreferredOrientation() !== mode) await win.setPreferredOrientation(mode)
        return true
      } catch (_unavailable) {}
    }
    return false
  }

  // Resolve the owning window, not the last popup opened by the app.
  // A foreground restore queued during a change reads the latest saved value.
  static apply(ui: UIContext, choice: number = -1): Promise<boolean> {
    const task = DisplayPolicy.rotationWork.then(async (): Promise<boolean> => {
      if (!Number.isInteger(choice) || choice < -1 || choice > 6) return false
      if (DisplayPolicy.hardware() === LayoutMetrics.computer) return choice === -1
      const previous = DisplayPolicy.normalize(PreferencesUtil.getLayoutNumber('screenDirection', 0))
      try {
        const name = ui.getWindowName()
        if (!name) throw new Error('No workspace window')
        const win = window.findWindow(name)
        const next = choice === -1 ? previous : choice === 2 ? DisplayPolicy.current(win) : choice
        const mode = DisplayPolicy.orientation(next)
        if (!await DisplayPolicy.request(win, mode)) throw new Error('Unsupported rotation')
        if (choice !== -1 && !await PreferencesUtil.saveDisplaySetting('screenDirection', next)) {
          await DisplayPolicy.request(win, DisplayPolicy.orientation(previous))
          throw new Error('Unable to save screen direction')
        }
        AppStorage.setOrCreate<boolean>('screenDirectionFailed', false)
        return true
      } catch (_error) {
        AppStorage.setOrCreate<boolean>('screenDirectionFailed', true)
        return false
      }
    })
    DisplayPolicy.rotationWork = task.then((): void => {}).catch((): void => {})
    return task
  }
}
