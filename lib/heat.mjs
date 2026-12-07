// Severity colours follow the active theme. The heat ramp uses evenly spaced
// stops from muted through accent and optional warning to urgent. Hysteresis
// keeps threshold colours steady when readings hover around a boundary.

import { clamp, num } from "./core.mjs"

function hexByte(n) {
  var v = Math.round(clamp(n, 0, 255))
  return (v < 16 ? "0" : "") + v.toString(16)
}

// "#rgb" / "#rrggbb" / "#aarrggbb" (Qt) → { r, g, b } or null.
export function parseHex(color) {
  var s = String(color || "").trim()
  if (!/^#[0-9a-fA-F]+$/.test(s)) return null
  var hex = s.slice(1)
  if (hex.length === 8) hex = hex.slice(2)          // Qt writes #aarrggbb
  if (hex.length === 3) hex = hex.charAt(0) + hex.charAt(0) + hex.charAt(1) + hex.charAt(1) + hex.charAt(2) + hex.charAt(2)
  if (hex.length !== 6) return null
  return { r: parseInt(hex.slice(0, 2), 16), g: parseInt(hex.slice(2, 4), 16), b: parseInt(hex.slice(4, 6), 16) }
}

export function mixHex(a, b, t) {
  var ca = parseHex(a)
  var cb = parseHex(b)
  if (!ca || !cb) return ca ? String(a) : String(b)
  var k = clamp(num(t, 0), 0, 1)
  return "#" + hexByte(ca.r + (cb.r - ca.r) * k) + hexByte(ca.g + (cb.g - ca.g) * k) + hexByte(ca.b + (cb.b - ca.b) * k)
}

function sameRgb(a, b) {
  return b && a.r === b.r && a.g === b.g && a.b === b.b
}

// value 0..100 → colour string. At or below `floor` the colour is `muted`
// so a quiet machine reads quiet. Above it the ramp runs through accent and
// reaches urgent at 100, in two even segments, or three when the theme's
// warning colour is distinct from accent and urgent.
export function heatColor(value, muted, accent, urgent, floor, warning) {
  var v = clamp(num(value, 0), 0, 100)
  var lo = clamp(num(floor, 5), 0, 99)
  if (v <= lo) return String(muted)
  var span = 100 - lo
  var frac = (v - lo) / span
  var w = parseHex(warning)
  if (w && !sameRgb(w, parseHex(accent)) && !sameRgb(w, parseHex(urgent))) {
    if (frac <= 1 / 3) return mixHex(muted, accent, frac * 3)
    if (frac <= 2 / 3) return mixHex(accent, warning, frac * 3 - 1)
    return mixHex(warning, urgent, frac * 3 - 2)
  }
  if (frac <= 0.5) return mixHex(muted, accent, frac * 2)
  return mixHex(accent, urgent, (frac - 0.5) * 2)
}

// Hysteresis: returns the new band state given the previous one.
export function band(wasHot, value, enter, exit) {
  var v = num(value, null)
  if (v === null) return false
  var on = num(enter, 90)
  var off = num(exit, on - 10)
  if (off > on) off = on
  return wasHot ? v > off : v >= on
}
