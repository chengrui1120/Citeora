import {
  DELETE_PARTICLE_COUNT,
  DELETE_EMIT_RATE,
  DELETE_LIFETIME,
  DELETE_LIFETIME_RANGE,
  DELETE_SPEED_RANGE_MIN,
  DELETE_SPEED_RANGE_MAX,
  DELETE_ANGLE_RANGE_MIN,
  DELETE_ANGLE_RANGE_MAX,
  DELETE_ACCEL_SPEED_MIN,
  DELETE_ACCEL_SPEED_MAX,
  DELETE_ACCEL_ANGLE_MIN,
  DELETE_ACCEL_ANGLE_MAX,
  DELETE_OPACITY_FROM,
  DELETE_OPACITY_TO,
  DELETE_SCALE_FROM,
  DELETE_SCALE_TO,
  DELETE_POINT_RADIUS,
  DELETE_EMITTER_SIZE_WIDTH,
  DELETE_EMITTER_SIZE_HEIGHT
} from '../common/ParticlePresets'

/**
 * DeleteParticleAnimation — reusable component that renders a red spark
 * burst particle effect at a given position within a Stack overlay.
 *
 * Usage:
 *   Place inside a Stack as the second child (on top of the real content).
 *   Control via @Prop isActive / positionX / positionY / animationKey.
 *   Listen for animation completion via onAnimationEnd.
 *
 * The `animationKey` is incremented by the parent on each trigger so that
 * ArkUI treats it as a new Particle instance, ensuring a fresh burst even
 * if the previous animation hasn't fully finished.
 */
@Component
export struct DeleteParticleAnimation {
  /** Whether the particle animation is currently active. */
  @Prop isActive: boolean = false

  /** X position (px) relative to the Stack container for the emitter. */
  @Prop positionX: number = 0

  /** Y position (px) relative to the Stack container for the emitter. */
  @Prop positionY: number = 0

  /** Monotonically increasing key — changes force a fresh Particle render. */
  @Prop animationKey: number = 0

  /** Callback invoked when the particle animation has ended. */
  onAnimationEnd: () => void = () => {}

  /** Internal timer ID for onAnimationEnd scheduling. */
  @State private timerId: number = -1

  aboutToDisappear(): void {
    if (this.timerId !== -1) {
      clearTimeout(this.timerId)
      this.timerId = -1
    }
  }

  build() {
    if (this.isActive) {
      Stack() {
        Particle({
          particles: [
            {
              emitter: {
                particle: {
                  type: ParticleType.POINT,
                  config: { radius: DELETE_POINT_RADIUS },
                  count: DELETE_PARTICLE_COUNT,
                  lifetime: DELETE_LIFETIME,
                  lifetimeRange: DELETE_LIFETIME_RANGE
                },
                emitRate: DELETE_EMIT_RATE,
                position: [this.positionX, this.positionY],
                shape: ParticleEmitterShape.CIRCLE,
                size: [DELETE_EMITTER_SIZE_WIDTH, DELETE_EMITTER_SIZE_HEIGHT]
              },
              color: {
                range: ['rgb(255, 60, 30)', 'rgb(255, 160, 20)'],
                updater: {
                  type: ParticleUpdater.RANDOM,
                  config: { r: [255, 60], g: [60, 160], b: [30, 20], a: [255, 255] }
                }
              },
              opacity: {
                range: [DELETE_OPACITY_FROM, DELETE_OPACITY_FROM],
                updater: {
                  type: ParticleUpdater.CURVE,
                  config: [{
                    from: DELETE_OPACITY_FROM,
                    to: DELETE_OPACITY_TO,
                    startMillis: 0,
                    endMillis: DELETE_LIFETIME,
                    curve: Curve.EaseOut
                  }]
                }
              },
              scale: {
                range: [DELETE_SCALE_FROM, DELETE_SCALE_FROM],
                updater: {
                  type: ParticleUpdater.CURVE,
                  config: [{
                    from: DELETE_SCALE_FROM,
                    to: DELETE_SCALE_TO,
                    startMillis: 0,
                    endMillis: DELETE_LIFETIME,
                    curve: Curve.EaseOut
                  }]
                }
              },
              velocity: {
                speed: [DELETE_SPEED_RANGE_MIN, DELETE_SPEED_RANGE_MAX],
                angle: [DELETE_ANGLE_RANGE_MIN, DELETE_ANGLE_RANGE_MAX]
              },
              acceleration: {
                speed: {
                  range: [DELETE_ACCEL_SPEED_MIN, DELETE_ACCEL_SPEED_MAX],
                  updater: {
                    type: ParticleUpdater.RANDOM,
                    config: [DELETE_ACCEL_SPEED_MIN, DELETE_ACCEL_SPEED_MAX]
                  }
                },
                angle: {
                  range: [DELETE_ACCEL_ANGLE_MIN, DELETE_ACCEL_ANGLE_MAX],
                  updater: {
                    type: ParticleUpdater.RANDOM,
                    config: [DELETE_ACCEL_ANGLE_MIN, DELETE_ACCEL_ANGLE_MAX]
                  }
                }
              }
            }
          ]
        })
          .width('100%')
          .height('100%')
          .hitTestBehavior(HitTestMode.Transparent)
      }
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.Transparent)
      .onAppear(() => {
        // Schedule onAnimationEnd after the particle lifetime elapses
        if (this.timerId !== -1) {
          clearTimeout(this.timerId)
        }
        this.timerId = setTimeout(() => {
          this.timerId = -1
          this.onAnimationEnd()
        }, DELETE_LIFETIME + DELETE_LIFETIME_RANGE)
      })
    }
  }
}
