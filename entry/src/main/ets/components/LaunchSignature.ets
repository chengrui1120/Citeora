import { AnimatorResult } from '@kit.ArkUI'
import { SignatureInk } from '../utils/SignatureInk'
import { resolveIsDark } from '../utils/ThemePalette'

@Component
export struct LaunchSignature {
  onDone: () => void = () => {}
  @Prop @Watch('visibilityChanged') inBackground: boolean = false
  @State private fadingOut: boolean = false
  private surface: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true))
  private player?: AnimatorResult
  private stopped: boolean = false
  private holding: boolean = false
  private inkProgress: number = 0
  private watchdog: number = -1
  private deadline: number = 0
  private remaining: number = 0
  @StorageProp('themeIsDark') @Watch('onInkColorChanged') dark: boolean = resolveIsDark(2)

  aboutToAppear(): void {
    // The scene must remain usable if the renderer never sends onReady or onFinish.
    this.armTimer(3000)
  }

  private armTimer(ms: number): void {
    if (this.watchdog !== -1) clearTimeout(this.watchdog)
    this.watchdog = -1
    this.remaining = ms
    if (this.inBackground || this.stopped) return
    this.deadline = Date.now() + ms
    this.watchdog = setTimeout((): void => {
      this.watchdog = -1
      if (this.stopped || this.inBackground) return
      if (this.holding && !this.fadingOut) {
        this.fadingOut = true
        this.armTimer(240)
      } else {
        this.finish()
      }
    }, ms)
  }

  private visibilityChanged(): void {
    if (this.stopped) return
    if (this.inBackground) {
      if (this.watchdog !== -1) {
        clearTimeout(this.watchdog)
        this.watchdog = -1
        this.remaining = Math.max(0, Math.min(this.remaining, this.deadline - Date.now()))
      }
      if (!this.holding) {
        try { this.player?.pause() } catch (_) {}
      }
    } else {
      this.armTimer(this.remaining)
      if (!this.holding) {
        try { this.player?.play() } catch (_) { this.finish() }
      }
    }
  }

  aboutToDisappear(): void {
    this.releasePlayer()
  }

  private releasePlayer(): void {
    this.stopped = true
    if (this.watchdog !== -1) clearTimeout(this.watchdog)
    this.watchdog = -1
    const player = this.player
    this.player = undefined
    try {
      player?.cancel()
    } catch (_) {}
  }

  private finish(): void {
    if (this.stopped) return
    this.releasePlayer()
    this.onDone()
  }

  private paint(): void {
    SignatureInk.draw(this.surface, this.inkProgress, this.dark)
  }

  private onInkColorChanged(): void {
    // During playback the next frame uses the new ink. The held signature
    // has no more frames, so update it without restarting the animation.
    if (!this.holding || this.stopped || this.fadingOut) return
    try { this.paint() } catch (_) { this.finish() }
  }

  private holdSignature(): void {
    if (this.stopped || this.holding) return
    this.holding = true
    // Completion may arrive before the last draw callback on a busy display.
    this.inkProgress = 1
    try {
      this.paint()
    } catch (_) {
      this.finish()
      return
    }
    this.armTimer(900)
  }

  private start(): void {
    if (this.stopped) return
    try {
      this.paint()
      // Canvas may become ready again after a resize or a fold transition.
      if (this.player) return
      const player = this.getUIContext().createAnimator({
        duration: 1360, easing: 'linear', delay: 0, fill: 'forwards',
        direction: 'normal', iterations: 1, begin: 0, end: 1
      })
      this.player = player
      player.onFrame = (progress: number): void => {
        if (this.stopped || this.holding || this.inBackground) return
        this.inkProgress = progress
        try {
          this.paint()
        } catch (_) {
          this.finish()
        }
      }
      player.onFinish = (): void => {
        if (!this.stopped) this.holdSignature()
      }
      if (!this.inBackground) player.play()
    } catch (_) {
      this.finish()
    }
  }

  build() {
    Stack() {
      Canvas(this.surface)
        .width('86%').constraintSize({ maxWidth: 546, maxHeight: '85%' }).aspectRatio(620 / 230)
        .accessibilityLevel('no')
        .onReady((): void => {
          this.start()
        })
    }
    .width('100%').height('100%')
    .backgroundColor($r('app.color.start_window_background'))
    .radialGradient({ center: ['50%', '49%'], radius: '76%',
      colors: [[$r('app.color.launch_glow'), 0], [$r('app.color.start_window_background'), 1]] })
    .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.START, SafeAreaEdge.END])
    .opacity(this.fadingOut ? 0 : 1)
    .animation({ duration: 240, curve: Curve.EaseOut })
    .focusable(true).defaultFocus(true)
    .accessibilityText('Citeora')
    .hitTestBehavior(HitTestMode.Block)
  }
}
