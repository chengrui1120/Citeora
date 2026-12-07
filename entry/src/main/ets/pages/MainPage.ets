// MainPage.ets
// 四栏布局组件：顶部覆盖栏 + 左侧栏 + 主内容区 + 右侧栏
// Row 布局：侧边栏固定宽度，主内容 layoutWeight(1) 自动填满剩余空间
// 侧边栏展开/折叠通过宽度动画实现，主内容自动扩展/缩小
// 顶部覆盖栏始终全屏，不受侧边栏影响

export const SIDEBAR_ANIM_DURATION: number = 100
export const SIDEBAR_ANIM_CURVE: Curve = Curve.EaseOut

@Component
export struct SidebarLayout {
  @Prop isLeftOpen: boolean = false
  @Prop isRightOpen: boolean = false

  private leftWidth: number = 260
  private rightWidth: number = 320

  @BuilderParam leftContent: () => void
  @BuilderParam rightContent: () => void
  @BuilderParam topBar: () => void
  @BuilderParam mainContent: () => void

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 底层：Row 布局，侧边栏 + 主内容区
      Row() {
        // 左侧边栏：展开时占 leftWidth，折叠时宽度为 0
        Column() {
          this.leftContent()
        }
        .width(this.isLeftOpen ? this.leftWidth : 0)
        .height('100%')
        .clip(true)
        .animation({ duration: SIDEBAR_ANIM_DURATION, curve: SIDEBAR_ANIM_CURVE })

        // 主内容区：layoutWeight(1) 自动填满左右侧边栏之间的全部剩余空间
        Column() {
          this.mainContent()
        }
        .layoutWeight(1)
        .height('100%')

        // 右侧边栏：展开时占 rightWidth，折叠时宽度为 0
        Column() {
          this.rightContent()
        }
        .width(this.isRightOpen ? this.rightWidth : 0)
        .height('100%')
        .clip(true)
        .animation({ duration: SIDEBAR_ANIM_DURATION, curve: SIDEBAR_ANIM_CURVE })
      }
      .width('100%')
      .height('100%')

      // 顶层：顶部覆盖栏，始终全屏宽度
      Column() {
        this.topBar()
      }
      .width('100%')
      .zIndex(99)
    }
    .width('100%')
    .height('100%')
  }
}
