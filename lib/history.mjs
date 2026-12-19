// Fine 60 s history windows, 10 s mean buckets over one hour, and the
// persisted history file format.

import { clipStr, hasOwn, num } from "./core.mjs"

// Append a timestamped point while preserving a real time window even when
// barIntervalMs is customized. A clock/counter reset starts a fresh window.
export function pushTimedWindow(history, point, timestamp, windowSeconds, maxLen) {
  var ts = num(timestamp, null)
  if (ts === null) return Array.isArray(history) ? history.slice() : []
  var seconds = Math.max(1, num(windowSeconds, 60))
  var limit = Math.max(2, Math.round(num(maxLen, 242)))
  var next = Array.isArray(history) ? history.slice() : []
  if (next.length > 0 && num(next[next.length - 1].t, ts) > ts) next = []
  var stamped = {}
  if (point && typeof point === "object") {
    for (var key in point)
      if (Object.prototype.hasOwnProperty.call(point, key)) stamped[key] = point[key]
  }
  stamped.t = ts
  next.push(stamped)
  var cutoff = ts - seconds
  while (next.length > 0 && num(next[0].t, ts) < cutoff) next.shift()
  while (next.length > limit) next.shift()
  return next
}

export function pushBucket(history, point, timestamp, bucketSeconds, windowSeconds) {
  var ts = num(timestamp, null)
  var next = Array.isArray(history) ? history.slice() : []
  if (ts === null) return next
  var width = Math.max(1, num(bucketSeconds, 10))
  var span = Math.max(width, num(windowSeconds, 3600))
  var start = Math.floor(ts / width) * width
  if (next.length > 0 && num(next[next.length - 1].t, ts) > ts) next = []
  var last = next.length > 0 ? next[next.length - 1] : null
  // Only the open bucket has counts. A loaded mean has no denominators,
  // so replace a coincident saved bucket instead of guessing its weight,
  // while preserving saved discontinuities.
  var same = last && last.t === start
  if (last && !same) next[next.length - 1] = closeOpenBucket(last)
  var bucket
  if (!same) {
    bucket = { t: start, n: 0 }
  } else if (last.gap === 1 && !(last.n > 0)) {
    // Resuming into an empty gap placeholder clears gap while marking bb
    // so the preceding break stays intact without hiding real samples.
    bucket = { t: start, n: 0, bb: 1 }
  } else if (last.gap === 1 && last.n > 0) {
    // A bucket conservatively omitted after mid-bucket suppression stays omitted.
    bucket = last._counts ? Object.assign({}, last) : { t: start, n: 0, gap: 1 }
  } else if (last._gapAfter === 1 || (!last._counts && last.ba === 1)) {
    // Suppression occurred between two measurements inside the same bucket.
    bucket = last._counts ? Object.assign({}, last, { gap: 1 }) : { t: start, n: 0, gap: 1 }
    delete bucket._gapAfter
    delete bucket.ba
  } else if (last._counts) {
    bucket = Object.assign({}, last)
  } else {
    bucket = last.bb === 1 ? { t: start, n: 0, bb: 1 } : { t: start, n: 0 }
  }
  var counts = Object.assign({}, bucket._counts)
  var src = point && typeof point === "object" ? point : {}
  for (var key in src) {
    if (!hasOwn(src, key) || key === "n" || key === "t" || key === "gap" || key === "bb" || key === "ba"
        || key === "_counts" || key === "_gapAfter" || key === "_cadenceS") continue
    var value = num(src[key], null)
    if (value === null) continue
    var n = counts[key] || 0
    bucket[key] = n ? (bucket[key] * n + value) / (n + 1) : value
    counts[key] = n + 1
  }
  var cadence = num(src._cadenceS, null)
  if (cadence !== null && cadence > 0)
    bucket._cadenceS = Math.max(num(bucket._cadenceS, 0), cadence)
  bucket.n++
  bucket._counts = counts
  if (same) next[next.length - 1] = bucket
  else next.push(bucket)
  var cutoff = start - span
  while (next.length > 0 && num(next[0].t, start) <= cutoff) next.shift()
  var limit = Math.ceil(span / width) + 2
  while (next.length > limit) next.shift()
  return next
}

// In-memory closure strips only open-bucket accumulators, keeping transient
// _cadenceS so sequential slow-cadence background buckets remain connected.
function closeOpenBucket(bucket) {
  if (!bucket || (!hasOwn(bucket, "_counts") && !hasOwn(bucket, "_gapAfter"))) return bucket
  var closed = Object.assign({}, bucket)
  delete closed._counts
  delete closed._gapAfter
  return closed
}

// Persistence cleanup strips every underscore-prefixed transient field.
function persistBucket(bucket) {
  if (!bucket || typeof bucket !== "object") return bucket
  var clean = {}
  for (var k in bucket) {
    if (!hasOwn(bucket, k) || k.charAt(0) === "_") continue
    clean[k] = bucket[k]
  }
  return clean
}

export function pushHistoryGap(history, timestamp, windowSeconds, maxLen) {
  var list = Array.isArray(history) ? history.filter(function (p) { return p.t >= timestamp - windowSeconds }) : []
  if (!list.length) return []
  if (list[list.length - 1].t > timestamp) return []
  if (list.length && list[list.length - 1].gap === 1) {
    // Keep the suppression boundary and one moving endpoint. The endpoint
    // advances the plot's clock without manufacturing cached measurements.
    var end = { t: timestamp, gap: 1, n: 0 }
    if (list.length > 1 && list[list.length - 2].gap === 1) list[list.length - 1] = end
    else list.push(end)
    return list.slice(-maxLen)
  }
  return pushTimedWindow(list, { gap: 1, n: 0 }, timestamp, windowSeconds, maxLen)
}

// Mark suppression on the hour timeline without erasing already-measured
// closing buckets: an open measured bucket gets ba:1/_gapAfter:1 (breaking
// the run after it, and upgrading to gap:1 if another sample arrives in the
// same bucket), while empty/subsequent buckets carry gap:1.
export function pushBucketGap(history, timestamp, bucketSeconds, windowSeconds) {
  var ts = num(timestamp, null)
  var next = Array.isArray(history) ? history.slice() : []
  if (ts === null || !next.length) return next
  var width = Math.max(1, num(bucketSeconds, 10))
  var span = Math.max(width, num(windowSeconds, 3600))
  var start = Math.floor(ts / width) * width
  var last = next[next.length - 1]
  if (last.t > start) return []
  if (last.t === start) {
    if (last.gap === 1) {
      // already omitted
    } else if (last.n > 0) {
      next[next.length - 1] = Object.assign({}, last, { ba: 1, _gapAfter: 1 })
    } else {
      next[next.length - 1] = { t: start, gap: 1, n: 0, _counts: {} }
    }
  } else {
    next[next.length - 1] = closeOpenBucket(last)
    next.push({ t: start, gap: 1, n: 0, _counts: {} })
  }
  return next.filter(function (point) { return point.t > start - span }).slice(-Math.ceil(span / width) - 2)
}

// Buckets from a previous run, prepended to what the live run has already
// collected. Only buckets older than the first live bucket survive, while
// discontinuities on a coincident saved bucket are carried onto live[0].
export function mergeBuckets(older, newer) {
  var live = Array.isArray(newer) ? newer : []
  var old = Array.isArray(older) ? older : []
  if (old.length === 0) return live.slice()
  var firstLive = live.length > 0 ? num(live[0].t, null) : null
  var out = []
  var coincident = null
  for (var i = 0; i < old.length; i++) {
    var ot = num(old[i] && old[i].t, firstLive)
    if (firstLive !== null && ot >= firstLive) {
      if (ot === firstLive) coincident = old[i]
      break
    }
    out.push(old[i])
  }
  if (!coincident || live.length === 0) return out.concat(live)
  var first = Object.assign({}, live[0])
  if ((coincident.gap === 1 && coincident.n > 0) || coincident.ba === 1) {
    if (first.gap === 1 && !(first.n > 0)) {
      first.n = Math.max(1, num(coincident.n, 1))
    } else {
      first.gap = 1
      delete first.bb
      delete first.ba
      delete first._gapAfter
    }
  } else if (coincident.gap === 1 || coincident.bb === 1) {
    if (first.gap !== 1) first.bb = 1
  }
  return out.concat([first], live.slice(1))
}

export var HISTORY_FILE_VERSION = 2

export var HISTORY_SERIES = ["cpu", "mem", "gpu", "net", "disk", "pressure"]

// One persisted series: only objects with a finite `t` inside the window
// and finite numeric fields survive; order by t, duplicate t keeps the
// later entry, length capped to the window.
export function sanitizeBuckets(list, nowTs, windowSeconds, bucketSeconds, series) {
  if (!Array.isArray(list)) return []
  var now = num(nowTs, null)
  if (now === null) return []
  var span = Math.max(1, num(windowSeconds, 3600))
  var width = Math.max(1, num(bucketSeconds, 10))
  var byT = {}
  var ts = []
  for (var i = 0; i < list.length && i < 4096; i++) {
    var e = list[i]
    if (!e || typeof e !== "object") continue
    var t = num(e.t, null)
    if (t === null || t < now - span || t > now + 60) continue
    var clean = { t: t, n: Math.max(e.gap === 1 ? 0 : 1, Math.round(num(e.n, e.gap === 1 ? 0 : 1))) }
    for (var k in e) {
      if (!hasOwn(e, k) || k === "t" || k === "n") continue
      if (!/^[a-z][a-zA-Z0-9]{0,15}$/.test(k)) continue
      if (k === "gap" || k === "bb" || k === "ba") {
        if (series !== "pressure" && e[k] === 1) clean[k] = 1
        continue
      }
      var v = num(e[k], null)
      if (v === null) continue
      if (series === "pressure" && (!/^(cs10|ms10|mf10|is10|if10)$/.test(k)
          || typeof e[k] !== "number" || v < 0 || v > 100)) continue
      clean[k] = v
    }
    if (!hasOwn(byT, String(t))) ts.push(t)
    byT[String(t)] = clean
  }
  ts.sort(function (a, b) { return a - b })
  var out = []
  for (var j = 0; j < ts.length; j++) out.push(byT[String(ts[j])])
  var limit = Math.ceil(span / width) + 2
  while (out.length > limit) out.shift()
  return out
}

// v1 named kernel devices; v2 tags stable identities (or an explicit
// name: fallback). An older release rejects v2 rather than mistaking an
// identity for a kernel name. Retain the save time for safe v1 migration.
export function loadHistoryFile(data, nowTs, windowSeconds, bucketSeconds) {
  if (!data || typeof data !== "object") return null
  if (data.v !== 1 && data.v !== HISTORY_FILE_VERSION) return null
  var series = {}
  var any = false
  for (var i = 0; i < HISTORY_SERIES.length; i++) {
    var name = HISTORY_SERIES[i]
    series[name] = sanitizeBuckets(data[name], nowTs, windowSeconds, bucketSeconds, name)
    if (series[name].length > 0) any = true
  }
  var tags = data.tags && typeof data.tags === "object" ? data.tags : {}
  return {
    version: data.v,
    saved: num(data.saved, 0) <= num(nowTs, 0) + 60 ? num(data.saved, 0) : 0,
    series: series,
    tags: {
      gpu: clipStr(tags.gpu, 384),
      iface: clipStr(tags.iface, 64),
      disk: clipStr(tags.disk, 384)
    },
    any: any
  }
}

export function historyFilePayload(series, tags, nowTs) {
  var out = { v: HISTORY_FILE_VERSION, saved: num(nowTs, 0), tags: {} }
  var t = tags && typeof tags === "object" ? tags : {}
  out.tags.gpu = clipStr(t.gpu, 384)
  out.tags.iface = clipStr(t.iface, 64)
  out.tags.disk = clipStr(t.disk, 384)
  var src = series && typeof series === "object" ? series : {}
  for (var i = 0; i < HISTORY_SERIES.length; i++) {
    var name = HISTORY_SERIES[i]
    out[name] = Array.isArray(src[name]) ? src[name].map(persistBucket) : []
  }
  return out
}

export function parseBootTime(text) {
  var match = typeof text === "string" ? text.match(/(?:^|\n)btime ([0-9]+)(?:\n|$)/) : null
  return match ? num(match[1], 0) : 0
}

export function historySeriesMatches(loaded, series, tag, legacyName, bootTime) {
  if (!loaded || !loaded.tags) return false
  if (series === "cpu" || series === "mem" || series === "pressure") return true
  if (series === "net") return loaded.tags.iface === tag
  var savedTag = loaded.tags[series]
  if (!savedTag || !tag) return false
  if (loaded.version === 2 && /^(pci:|by-id:)/.test(savedTag)) return savedTag === tag
  // A kernel name alone cannot identify a device across a boot. Missing
  // boot/save timestamps, including old files without saved, fail closed.
  var boot = num(bootTime, 0)
  if (!(boot > 0) || !(loaded.saved >= boot)) return false
  if (loaded.version === 1) return savedTag === legacyName
  if (savedTag === tag || savedTag === "name:" + legacyName) return true
  if (series === "gpu" && /^name:[a-z]+:/.test(tag)) {
    var unvendored = "name:" + tag.replace(/^name:[a-z]+:/, "")
    if (savedTag === unvendored) return true
  }
  return false
}

// Two consecutive graph points further apart than this are not joined. The
// minute view scales with the stream cadence (2.5 ticks plus jitter) so a
// 10 s bar refresh still draws a line; the hour view uses 10 s buckets,
// so its threshold only needs to exceed a bucket plus a missed one.
export function graphGapSeconds(sampleSeconds, longWindow) {
  var s = num(sampleSeconds, null)
  if (s === null || !(s > 0)) s = 1
  if (longWindow) return Math.max(45, s * 2.5 + 1)
  return Math.max(8, s * 2.5 + 1)
}
