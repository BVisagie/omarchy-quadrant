// Shared measurement and time geometry for every graph layout. Mirroring is
// a drawing choice: stored rates and summaries remain positive magnitudes.
import { num } from "./core.mjs"

export function graphValue(point, key) {
  if (point && point.gap === 1) return null
  var value = num(point && typeof point === "object" ? point[key] : null, null)
  return value !== null && value >= 0 ? value : null
}

export function graphWindow(points, windowSeconds) {
  if (!Array.isArray(points)) return []
  var end = null
  for (var i = points.length - 1; i >= 0 && end === null; i--) end = num(points[i] && points[i].t, null)
  if (end === null) return []
  var start = end - Math.max(1, num(windowSeconds, 60))
  return points.filter(function (point) {
    var t = num(point && point.t, null)
    return t !== null && t >= start && t <= end
  })
}

function totalAt(point, keys) {
  var total = 0
  if (!keys.length) return null
  for (var i = 0; i < keys.length; i++) {
    var value = graphValue(point, keys[i])
    if (value === null) return null
    total += value
  }
  return total
}

export function graphStats(points, keys) {
  var count = 0, sum = 0, peak = 0
  for (var i = 0; i < points.length; i++) {
    var value = totalAt(points[i], keys)
    if (value === null) continue
    count++
    sum += value
    peak = Math.max(peak, value)
  }
  return count ? { avg: sum / count, peak: peak } : null
}

function niceCeiling(value) {
  if (!(value > 0)) return 1
  var power = Math.pow(10, Math.floor(Math.log(value) / Math.LN10))
  var m = value / power
  return (m <= 1 ? 1 : m <= 2 ? 2 : m <= 2.5 ? 2.5 : m <= 5 ? 5 : 10) * power
}

export function graphAxis(points, keys, options) {
  var cfg = options || {}
  var lo = Infinity, hi = -Infinity
  for (var i = 0; i < points.length; i++) {
    var values = cfg.stacked ? [totalAt(points[i], keys)] : keys.map(function (key) { return graphValue(points[i], key) })
    for (var j = 0; j < values.length; j++) {
      if (values[j] === null) continue
      lo = Math.min(lo, values[j])
      hi = Math.max(hi, values[j])
    }
  }
  if (hi === -Infinity) { lo = 0; hi = 0 }
  var fixed = Math.max(0, num(cfg.fixedMax, 0))
  var min = 0, max = fixed || Math.max(niceCeiling(hi), num(cfg.minimumMax, 0))
  if (cfg.band && hi > lo) {
    var pad = Math.max(hi - lo, Math.max(1e-9, hi) * 0.03) * 0.25
    min = Math.max(0, lo - pad)
    max = fixed > 0 ? Math.min(fixed, hi + pad) : hi + pad
  }
  if (!(max > min)) max = min + 1
  return { min: min, max: max, lo: lo, hi: hi }
}

function cadenceGap(point) {
  var c = point && typeof point === "object" ? num(point._cadenceS, null) : null
  return c !== null && c > 0 ? c * 2.5 + 1 : 0
}

function edgeBroken(prev, curr, gap) {
  if (!prev || !curr) return true
  if (prev.gap === 1 || curr.gap === 1 || prev.ba === 1 || curr.bb === 1) return true
  var pt = num(prev.t, null), ct = num(curr.t, null)
  if (pt === null || ct === null || ct < pt) return true
  var limit = Math.max(gap, cadenceGap(prev), cadenceGap(curr))
  return ct - pt > limit
}

// Inclusive index ranges. Missing fields, backwards time, explicit boundary
// markers, and long gaps break a run; a lone measured point remains visible as a dot.
export function graphRuns(points, keys, gapSeconds) {
  var runs = [], start = -1, prevIndex = -1
  var gap = Math.max(0, num(gapSeconds, 30))
  for (var i = 0; i < points.length; i++) {
    var t = num(points[i] && points[i].t, null)
    var valid = t !== null && totalAt(points[i], keys) !== null
    if (start >= 0 && (!valid || edgeBroken(points[prevIndex], points[i], gap))) {
      runs.push({ start: start, end: i - 1 })
      start = -1
    }
    if (valid && start < 0) start = i
    if (valid) prevIndex = i
  }
  if (start >= 0) runs.push({ start: start, end: points.length - 1 })
  return runs
}

// Hover follows connected samples, with a small snap radius around isolated
// endpoints. Explicit gap timestamps and marked break intervals stay blank.
export function graphHoverIndex(points, timestamp, gapSeconds, snapSeconds) {
  var target = num(timestamp, null)
  if (target === null || !Array.isArray(points) || !points.length) return -1
  var gap = Math.max(0, num(gapSeconds, 30))
  var exactMeasured = -1, exactGap = false
  var i, t, prevT
  for (i = 0; i < points.length; i++) {
    t = num(points[i] && points[i].t, null)
    if (t !== target) continue
    if (points[i].gap === 1) exactGap = true
    else exactMeasured = i
  }
  if (exactMeasured >= 0) return exactMeasured
  if (exactGap) return -1
  for (i = 1; i < points.length; i++) {
    prevT = num(points[i - 1] && points[i - 1].t, null)
    t = num(points[i] && points[i].t, null)
    if (prevT !== null && t !== null && prevT < target && target < t) {
      if (points[i - 1].gap === 1 || points[i].gap === 1 || points[i - 1].ba === 1 || points[i].bb === 1)
        return -1
    }
  }
  var best = -1, distance = Infinity, connected = false
  for (i = 0; i < points.length; i++) {
    t = num(points[i] && points[i].t, null)
    if (t === null) continue
    if (points[i].gap !== 1) {
      var delta = Math.abs(t - target)
      if (delta < distance) { best = i; distance = delta }
    }
    if (i > 0) {
      prevT = num(points[i - 1] && points[i - 1].t, null)
      if (prevT !== null && prevT <= target && target <= t && !edgeBroken(points[i - 1], points[i], gap))
        connected = true
    }
  }
  return best >= 0 && (connected || distance <= Math.max(0, num(snapSeconds, 0))) ? best : -1
}

// The compact bar uses the same minute history as the panel. Percentage
// plots match their text (CPU includes iowait/steal, Drives uses busy), and
// network retains both positive directions on one shared rate scale.
export function barTrendPoints(points, metric) {
  var visible = graphWindow(points, 60)
  if (metric === "net") return visible
  var keys = metric === "cpu" ? ["u", "s", "io", "st"] : metric === "mem" ? ["u"]
    : metric === "gpu" || metric === "disk" ? ["b"] : metric === "temp" ? ["c"] : []
  if (!keys.length) return []
  return visible.map(function (point) {
    var out = { t: point.t, v: totalAt(point, keys) }
    if (point && point.gap === 1) out.gap = 1
    if (point && point.bb === 1) out.bb = 1
    if (point && point.ba === 1) out.ba = 1
    if (metric === "gpu" && point && point._cadenceS > 0) out._cadenceS = point._cadenceS
    return out
  })
}

// Both histories use the same stream timestamps (or aligned ten-second
// buckets). Keep unmatched points so a gap in either plot stays visible.
export function pairedTimeline(activity, pressure, windowSeconds) {
  var rows = [], a = 0, p = 0
  while (a < activity.length || p < pressure.length) {
    var left = activity[a], right = pressure[p]
    if (!right || (left && left.t < right.t)) { rows.push(left); a++ }
    else if (!left || right.t < left.t) { rows.push(right); p++ }
    else {
      rows.push(Object.assign({}, left, right))
      a++; p++
    }
  }
  return graphWindow(rows, windowSeconds)
}
