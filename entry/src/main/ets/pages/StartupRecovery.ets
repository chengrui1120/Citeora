import { StartupFailure } from '../components/StartupFailure'

// Keep this fallback independent of the workspace and its optional native kits.
@Entry
@Component
struct StartupRecovery {
  build() {
    Stack() {
      StartupFailure({ title: $r('app.string.startup_window_failed') })
    }.width('100%').height('100%')
      .backgroundColor($r('app.color.page_background'))
      .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
        [SafeAreaEdge.TOP, SafeAreaEdge.START, SafeAreaEdge.END])
  }
}
