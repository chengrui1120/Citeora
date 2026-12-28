// Original single-line lettering in a 620 x 230 view box. Each segment holds its
// cumulative length (per mille), two cubic controls and its end point.
const SCRIPT: number[][] = [
  [66, 198, 50, 162, 23, 113, 54],
  [159, 55, 90, 23, 174, 76, 179],
  [236, 111, 182, 168, 135, 186, 108],
  [316, 148, 178, 194, 187, 235, 112],
  [357, 257, 72, 267, 41, 253, 62],
  [422, 239, 84, 199, 162, 225, 163],
  [475, 250, 164, 308, 116, 289, 109],
  [532, 267, 101, 229, 185, 290, 158],
  [579, 315, 147, 333, 110, 355, 110],
  [632, 392, 107, 347, 186, 322, 159],
  [673, 308, 142, 346, 99, 358, 111],
  [709, 365, 131, 392, 128, 405, 101],
  [728, 409, 114, 432, 111, 427, 121],
  [787, 384, 188, 438, 162, 460, 130],
  [819, 474, 109, 498, 101, 504, 118],
  [851, 498, 101, 475, 108, 460, 130],
  [918, 429, 174, 473, 180, 510, 111],
  [1000, 469, 189, 533, 162, 575, 108]
]
const CROSS: number[][] = [[1000, 240, 85, 276, 84, 300, 85]]

export class SignatureInk {
  private static trace(c: CanvasRenderingContext2D, curves: number[][], x: number, y: number,
    amount: number, tip: number[]): void {
    c.moveTo(x, y)
    let start = 0
    for (const s of curves) {
      if (amount < s[0]) {
        // Split the live cubic at the pen tip. No SVG parsing, path sampling or bitmap masks per frame.
        const t = Math.max(0, (amount - start) / (s[0] - start))
        const u = 1 - t
        const ax = u * x + t * s[1]
        const ay = u * y + t * s[2]
        const bx = u * s[1] + t * s[3]
        const by = u * s[2] + t * s[4]
        const cx = u * ax + t * bx
        const cy = u * ay + t * by
        x = u * cx + t * (u * bx + t * (u * s[3] + t * s[5]))
        y = u * cy + t * (u * by + t * (u * s[4] + t * s[6]))
        c.bezierCurveTo(ax, ay, cx, cy, x, y)
        break
      }
      c.bezierCurveTo(s[1], s[2], s[3], s[4], s[5], s[6])
      start = s[0]
      x = s[5]
      y = s[6]
    }
    tip[0] = x
    tip[1] = y
  }

  private static light(c: CanvasRenderingContext2D, x: number, y: number, intensity: number, dark: boolean): void {
    if (intensity <= 0) return
    c.globalAlpha = intensity
    const glow = c.createRadialGradient(x, y, 0, x, y, 33)
    glow.addColorStop(0, dark ? '#E1F9FF' : '#D4ECFF')
    glow.addColorStop(0.28, dark ? 'rgba(126,207,255,0.52)' : 'rgba(96,148,255,0.38)')
    glow.addColorStop(1, 'rgba(99,130,255,0)')
    c.fillStyle = glow
    c.fillRect(x - 33, y - 33, 66, 66)
    c.fillStyle = '#FFFFFF'
    c.beginPath()
    c.arc(x, y, 3.8, 0, Math.PI * 2)
    c.fill()
    c.globalAlpha = 1
  }

  static draw(c: CanvasRenderingContext2D, progress: number, dark: boolean): void {
    const w = c.width
    const h = c.height
    if (w <= 0 || h <= 0) return
    const zoom = Math.min(w / 620, h / 230)
    const p = Math.min(1, Math.max(0, progress))
    const tip: number[] = [156, 95]
    c.clearRect(0, 0, w, h)
    c.save()
    try {
      c.translate((w - 620 * zoom) / 2, (h - 230 * zoom) / 2)
      c.scale(zoom, zoom)
      const color = c.createLinearGradient(53, 160, 554, 63)
      color.addColorStop(0, dark ? '#37E6F7' : '#009DC9')
      color.addColorStop(0.35, dark ? '#609FFF' : '#2458EB')
      color.addColorStop(0.64, dark ? '#AB94FF' : '#803BE6')
      color.addColorStop(1, dark ? '#FF8CBE' : '#E73588')
      c.lineCap = 'round'
      c.lineJoin = 'round'
      c.strokeStyle = color
      c.beginPath()
      const stroke = 1 - Math.pow(1 - Math.min(1, p / 0.76), 1.1)
      SignatureInk.trace(c, SCRIPT, 156, 95, 16 + 984 * stroke, tip)
      if (p > 0.77) SignatureInk.trace(c, CROSS, 219, 89, 1000 * (p - 0.77) / 0.09, tip)
      c.globalAlpha = dark ? 0.10 : 0.045
      c.lineWidth = 18
      c.stroke()
      c.globalAlpha = 1
      c.lineWidth = 12.4
      c.stroke()
      if (p < 0.86) {
        SignatureInk.light(c, tip[0], tip[1], Math.min(1, Math.abs(p - 0.77) * 36, (0.86 - p) * 32), dark)
      } else {
        const t = Math.min(1, (p - 0.86) / 0.1)
        const size = 8.8 * (1 - Math.pow(1 - t, 3) + 0.23 * Math.sin(t * Math.PI))
        c.fillStyle = color
        c.beginPath()
        c.arc(197, 78, size, 0, Math.PI * 2)
        c.fill()
        SignatureInk.light(c, 197, 78, Math.sin((p - 0.86) / 0.14 * Math.PI), dark)
      }
    } finally {
      c.restore()
    }
  }
}
