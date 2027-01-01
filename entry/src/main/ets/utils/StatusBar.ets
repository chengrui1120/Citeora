import { common, ConfigurationConstant } from '@kit.AbilityKit'
import { window } from '@kit.ArkUI'
import { deviceInfo } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'

// Only the backdrop extends into the system insets. Keep the native title bar on
// computers, even when the user has chosen a different workspace layout.
export class StatusBar {
  private win: window.Window
  private context: common.UIAbilityContext
  private requested: string = ''
  private writing: boolean = false
  private pending: boolean = false
  private disposed: boolean = false

  private constructor(win: window.Window, context: common.UIAbilityContext) {
    this.win = win
    this.context = context
  }

  static attach(stage: window.WindowStage, context: common.UIAbilityContext): StatusBar | undefined {
    if (deviceInfo.deviceType !== 'phone' && deviceInfo.deviceType !== 'tablet') return undefined
    try {
      const win = stage.getMainWindowSync()
      return win ? new StatusBar(win, context) : undefined
    } catch (_) {
      // The first page or foreground callback can retry a not-yet-ready stage.
      return undefined
    }
  }

  private static linear(channel: number): number {
    const s = channel / 255
    return s <= 0.04045 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4)
  }

  // Choose the higher of the two contrast ratios against the painted RGB.
  static foreground(rgb: number): string {
    const luminance = 0.2126 * StatusBar.linear((rgb >> 16) & 255) +
      0.7152 * StatusBar.linear((rgb >> 8) & 255) + 0.0722 * StatusBar.linear(rgb & 255)
    return (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05) ? '#000000' : '#FFFFFF'
  }

  private contentColor(recovery: boolean): string {
    const launching = !recovery && AppStorage.get<boolean>('playLaunchSignature')
    const page = AppStorage.get<string>('themePageBackground') ?? ''
    if (!launching && !recovery && !AppStorage.get<string>('dbInitError') && /^#[0-9a-f]{6}$/i.test(page)) {
      return StatusBar.foreground(parseInt(page.substring(1), 16))
    }
    // The signature precedes preference loading. Match the actual resource,
    // including a dark cold start and the independent recovery page.
    const background = launching ? $r('app.color.start_window_background') : $r('app.color.page_background')
    try {
      return StatusBar.foreground(this.context.resourceManager.getColorSync(background.id))
    } catch (_) {
      return this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK ? '#FFFFFF' : '#000000'
    }
  }

  refresh(recovery: boolean, force: boolean = false): void {
    if (this.disposed) return
    const next = this.contentColor(recovery)
    if (!force && this.requested === next) return
    this.requested = next
    this.pending = true
    if (!this.writing) this.flush()
  }

  // At most one native call per window in flight. A later theme wins even
  // when a previous write finishes after the user has changed modes again.
  private async flush(): Promise<void> {
    this.writing = true
    while (this.pending && !this.disposed) {
      this.pending = false
      try {
        if (canIUse('SystemCapability.WindowManager.WindowManager.Core')) {
          await this.win.setWindowSystemBarProperties({
            statusBarColor: '#00000000',
            statusBarContentColor: this.requested,
            enableStatusBarAnimation: false
          })
        }
      } catch (_) {
        hilog.warn(0xA000, 'CiteoraStatusBar', 'Cannot update status bar on this window')
        // A foreground restore may have queued the same color during this call.
        if (!this.pending) this.requested = ''
      }
    }
    this.writing = false
  }

  dispose(): void {
    this.disposed = true
  }
}
