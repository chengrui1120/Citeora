import { LayoutMetrics } from '../utils/LayoutMetrics'
interface SceneShadow {
  radius: number;
  color: ResourceStr;
  offsetY: number;
}

interface SceneStyles {
  iconSize: number;
  iconColor: ResourceStr;
  backgroundColor: ResourceStr;
  titleFontWeight: FontWeight;
  subtitleColor: ResourceStr;
  buttonStyle: string;
  buttonColor: ResourceStr;
  buttonTextColor: ResourceStr;
  shadow: SceneShadow;
  titleSize: number;
  subtitleSize: number;
}

@Component
export struct EmptyState {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeBrandShadow') brandShadow: string = ''
  @StorageLink('themeAccentBackground') accentBackground: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeFontDisabled') fontDisabled: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeTransparent') transparent: string = ''
  @StorageLink('themeShadowColor') shadowColor: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @Prop icon: Resource = $r('sys.symbol.folder')
  @Prop title: ResourceStr = ''
  @Prop subtitle: ResourceStr = ''
  @Prop actionLabel: ResourceStr = ''
  @Prop showAction: boolean = false
  @Prop warm: boolean = false
  @Prop sceneType: string = 'empty'
  @Prop animateIcon: boolean = true
  onAction: (() => void) | null = null
  @State private visible: boolean = false
  @State private iconBounce: number = 0
  @State private iconScaleState: number = 1
  // Timers must be cleared on destroy: mutating @State of a destroyed
  // component keeps its node alive and leaves a permanent ghost overlay.
  private pendingShowTimerId: number = -1
  private iconAnimTimerId: number = -1

  aboutToAppear(): void {
    this.pendingShowTimerId = setTimeout(() => {
      this.pendingShowTimerId = -1
      this.visible = true
    }, 120)

    if (this.animateIcon && (this.sceneType === 'welcome' || this.sceneType === 'empty' || this.sceneType === 'no-data')) {
      this.startIconAnimation()
    }
  }

  aboutToDisappear(): void {
    if (this.pendingShowTimerId !== -1) {
      clearTimeout(this.pendingShowTimerId)
      this.pendingShowTimerId = -1
    }
    if (this.iconAnimTimerId !== -1) {
      clearInterval(this.iconAnimTimerId)
      this.iconAnimTimerId = -1
    }
  }

  private startIconAnimation(): void {
    this.iconAnimTimerId = setInterval(() => {
      if (this.sceneType === 'welcome' || this.sceneType === 'empty' || this.sceneType === 'no-data') {
        this.iconBounce = Math.sin(Date.now() * 0.002) * 3
      }
    }, 50)
  }

  private getSceneStyles(): SceneStyles {
    const defaultShadow: SceneShadow = { radius: 8, color: this.brandShadow, offsetY: 2 }
    switch (this.sceneType) {
      case 'welcome':
        return {
          iconSize: 64,
          iconColor: this.brandPrimary,
          backgroundColor: this.accentBackground,
          titleFontWeight: FontWeight.Bold,
          subtitleColor: this.fontSecondary,
          buttonStyle: 'filled',
          buttonColor: this.brandPrimary,
          buttonTextColor: this.fontOnBrand,
          shadow: { radius: 12, color: this.brandShadow, offsetY: 4 },
          titleSize: 24,
          subtitleSize: 16
        } as SceneStyles
      case 'empty':
        return {
          iconSize: 56,
          iconColor: this.fontDisabled,
          backgroundColor: this.inputBackground,
          titleFontWeight: FontWeight.Medium,
          subtitleColor: this.fontTertiary,
          buttonStyle: 'filled',
          buttonColor: this.brandPrimary,
          buttonTextColor: this.fontOnBrand,
          shadow: { radius: 8, color: this.brandShadow, offsetY: 2 },
          titleSize: 20,
          subtitleSize: 14
        } as SceneStyles
      case 'no-data':
        return {
          iconSize: 48,
          iconColor: this.fontDisabled,
          backgroundColor: this.transparent,
          titleFontWeight: FontWeight.Medium,
          subtitleColor: this.fontTertiary,
          buttonStyle: 'filled',
          buttonColor: this.brandPrimary,
          buttonTextColor: this.fontOnBrand,
          shadow: { radius: 4, color: this.shadowColor, offsetY: 1 },
          titleSize: 18,
          subtitleSize: 14
        } as SceneStyles
      case 'select-item':
        return {
          iconSize: 48,
          iconColor: this.fontSecondary,
          backgroundColor: this.transparent,
          titleFontWeight: FontWeight.Medium,
          subtitleColor: this.fontTertiary,
          buttonStyle: 'outline',
          buttonColor: this.transparent,
          buttonTextColor: this.fontAccent,
          shadow: { radius: 0, color: this.transparent, offsetY: 0 },
          titleSize: 18,
          subtitleSize: 14
        } as SceneStyles
      default:
        return {
          iconSize: 48,
          iconColor: this.fontDisabled,
          backgroundColor: this.inputBackground,
          titleFontWeight: FontWeight.Medium,
          subtitleColor: this.fontTertiary,
          buttonStyle: 'filled',
          buttonColor: this.brandPrimary,
          buttonTextColor: this.fontOnBrand,
          shadow: defaultShadow,
          titleSize: 20,
          subtitleSize: 14
        } as SceneStyles
    }
  }

  private getSceneButtonStyle(): ButtonType {
    const styles: SceneStyles = this.getSceneStyles()
    if (styles.buttonStyle === 'filled') {
      return ButtonType.Normal
    } else {
      return ButtonType.Capsule
    }
  }

  build() {
    Column() {
      // Icon area with scene-appropriate styling
      Stack() {
        // Background circle for most scenes
        if (this.sceneType !== 'select-item') {
          Column()
            .width(this.getSceneStyles().iconSize + 32)
            .height(this.getSceneStyles().iconSize + 32)
            .borderRadius((this.getSceneStyles().iconSize + 32) / 2)
            .backgroundColor(this.getSceneStyles().backgroundColor)
            .shadow(this.getSceneStyles().shadow)
        }

        // Icon with animation
        Column() {
          SymbolGlyph(this.icon)
            .fontSize(this.getSceneStyles().iconSize)
            .fontColor([this.getSceneStyles().iconColor])
            .scale({ x: this.iconScaleState + this.iconBounce * 0.01, y: this.iconScaleState + this.iconBounce * 0.01 })
            .animation({ duration: 1000, curve: Curve.EaseInOut })
        }
      }
      .opacity(this.visible ? 1.0 : 0.0)
      .scale({ x: this.visible ? 1.0 : 0.85, y: this.visible ? 1.0 : 0.85 })
      .animation({ duration: 350, curve: Curve.EaseOut })
      .margin({ bottom: this.sceneType === 'welcome' ? 28 : 20 })

      Text(this.title)
        .fontSize(this.getSceneStyles().titleSize)
        .fontWeight(this.getSceneStyles().titleFontWeight)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 8 })
        .opacity(this.visible ? 1.0 : 0.0)
        .translate({ y: this.visible ? 0 : 12 })
        .animation({ duration: 350, curve: Curve.EaseOut })

      Text(this.subtitle)
        .fontSize(this.getSceneStyles().subtitleSize)
        .fontColor(this.getSceneStyles().subtitleColor)
        .textAlign(TextAlign.Center)
        .maxLines(4)
        .width(this.sceneType === 'welcome' ? 320 : 280)
        .lineHeight(24)
        .margin({ bottom: this.showAction ? 32 : 0 })
        .opacity(this.visible ? 1.0 : 0.0)
        .translate({ y: this.visible ? 0 : 16 })
        .animation({ duration: 400, curve: Curve.EaseOut, delay: 80 })

      if (this.showAction && this.onAction !== null) {
        Button(this.actionLabel, { type: this.getSceneButtonStyle() })
          .fontSize(this.ui.title)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.getSceneStyles().buttonTextColor)
          .backgroundColor(this.getSceneStyles().buttonStyle === 'filled' ? this.getSceneStyles().buttonColor : this.transparent)
          .border(this.getSceneStyles().buttonStyle === 'filled' ?
            { width: 0 } :
            { width: 1.5, color: this.getSceneStyles().buttonTextColor })
          .padding({ left: 32, right: 32, top: 12, bottom: 12 })
          .shadow(this.getSceneStyles().shadow)
          .opacity(this.visible ? 1.0 : 0.0)
          .translate({ y: this.visible ? 0 : 20 })
          .animation({ duration: 400, curve: Curve.EaseOut, delay: 160 })
          .onClick(() => {
            if (this.onAction !== null) {
              this.onAction!()
            }
          })
      }
    }
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .width('100%')
    .layoutWeight(1)
  }
}
