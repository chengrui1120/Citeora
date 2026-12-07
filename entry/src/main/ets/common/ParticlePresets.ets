/**
 * ParticlePresets — delete particle animation configuration constants.
 *
 * Defines the visual parameters for the red spark burst effect played
 * when a user confirms a delete operation.  All values are tuned for
 * a 600-1000 ms animation that simulates sparks scattering from the
 * deleted item's position.
 */

// ── Colour palette ──────────────────────────────────────────────────
/** Red-to-orange colour range for delete spark particles (tuple of 2). */
export const DELETE_PARTICLE_COLOR_START: string = 'rgb(255, 60, 30)'
export const DELETE_PARTICLE_COLOR_END: string = 'rgb(255, 160, 20)'

// ── Emitter ─────────────────────────────────────────────────────────
/** Number of particles emitted per burst animation. */
export const DELETE_PARTICLE_COUNT: number = 40

/** Emitter rate (particles per second) — controls burst density. */
export const DELETE_EMIT_RATE: number = 500

// ── Lifetime ────────────────────────────────────────────────────────
/** Single particle lifetime in milliseconds. */
export const DELETE_LIFETIME: number = 800

/** Lifetime jitter range (±ms). */
export const DELETE_LIFETIME_RANGE: number = 100

// ── Velocity ────────────────────────────────────────────────────────
/** Speed range [min, max] in px/s — burst outward. */
export const DELETE_SPEED_RANGE_MIN: number = 80
export const DELETE_SPEED_RANGE_MAX: number = 200

/** Angle range [min, max] in degrees — all-direction burst. */
export const DELETE_ANGLE_RANGE_MIN: number = 0
export const DELETE_ANGLE_RANGE_MAX: number = 360

// ── Acceleration ────────────────────────────────────────────────────
/** Acceleration speed range [min, max] — simulates gravity pull. */
export const DELETE_ACCEL_SPEED_MIN: number = 40
export const DELETE_ACCEL_SPEED_MAX: number = 80

/** Acceleration angle range [min, max] — mostly downward (270°). */
export const DELETE_ACCEL_ANGLE_MIN: number = 250
export const DELETE_ACCEL_ANGLE_MAX: number = 290

// ── Opacity ─────────────────────────────────────────────────────────
/** Start opacity — fully visible. */
export const DELETE_OPACITY_FROM: number = 1.0

/** End opacity — fully transparent. */
export const DELETE_OPACITY_TO: number = 0.0

// ── Scale ───────────────────────────────────────────────────────────
/** Start scale — normal size. */
export const DELETE_SCALE_FROM: number = 1.0

/** End scale — shrinks to near-nothing. */
export const DELETE_SCALE_TO: number = 0.2

// ── Point radius ────────────────────────────────────────────────────
/** Radius for ParticleType.POINT particles. */
export const DELETE_POINT_RADIUS: number = 3

// ── Emitter size ────────────────────────────────────────────────────
/** Emitter area size width. */
export const DELETE_EMITTER_SIZE_WIDTH: number = 6

/** Emitter area size height. */
export const DELETE_EMITTER_SIZE_HEIGHT: number = 6
