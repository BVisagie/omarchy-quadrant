import { formatPct, formatWatts } from "./format.mjs"

// Pure control serialization and freshness rules shared by Store tests.
function normalizeDemand(value, allowBackground) {
  if (value === true) return 1
  if (value === false || value === null || value === undefined) return 0
  var n = Number(value)
  if (n === 2 && allowBackground) return 2
  return n === 1 ? 1 : 0
}

function nonNegIntMs(value) {
  var n = Number(value)
  return Number.isFinite(n) && n > 0 ? Math.floor(n) : 0
}

export function gpuControlSignature(gpu, igpu, wanted, integratedWanted) {
  var demand = gpu && /^(amd|intel)$/.test(gpu.vendor) ? normalizeDemand(wanted, gpu.vendor === "amd") : 0
  var integratedDemand = igpu && /^(amd|intel)$/.test(igpu.vendor) ? normalizeDemand(integratedWanted, false) : 0
  return JSON.stringify([gpu && gpu.path, gpu && gpu.vendor, gpu && gpu.deviceId,
    igpu && igpu.path, igpu && igpu.vendor, igpu && igpu.deviceId, demand, integratedDemand,
    gpu && [gpu.pciId, gpu.subsystemId, gpu.revision], igpu && [igpu.pciId, igpu.subsystemId, igpu.revision]])
}

export function gpuReadingAfterGap(reading, gapMs, gapAt) {
  return !gapMs || reading.acquiredMs > gapMs
    || (reading.acquiredMs === gapMs && reading.acquiredAt >= gapAt)
}

export function gpuActivityHint(display, collectionText) {
  var description = display && display.estimated ? "Frequency estimate · not measured busy time" : ""
  return description ? description + (collectionText ? " · " + collectionText : "")
    : collectionText || "Busy · per card"
}

export function gpuControlText(generation, expires, gpu, igpu, wanted, integratedWanted, bgNotBeforeMs, bgLastAttemptMs) {
  function fields(device, demand, allowBackground) {
    if (!device || !/^(amd|intel)$/.test(device.vendor) || !/^\/[^\s]*\/class\/drm\/card[0-9]+\/device$/.test(device.path || ""))
      return [0, "-", "-"]
    return [normalizeDemand(demand, allowBackground && device.vendor === "amd"), device.path, device.vendor]
  }
  var amdDedicated = !!(gpu && gpu.vendor === "amd" && /^\/[^\s]*\/class\/drm\/card[0-9]+\/device$/.test(gpu.path || ""))
  return [1, generation, Math.floor(expires)]
    .concat(fields(gpu, wanted, true), fields(igpu, integratedWanted, false),
      [amdDedicated ? nonNegIntMs(bgNotBeforeMs) : 0, amdDedicated ? nonNegIntMs(bgLastAttemptMs) : 0])
    .join("\t") + "\n"
}

export function gpuReadingLabel(state, pm, acquiredMs, nowMs, staleMs) {
  var clockUnavailable = acquiredMs > 0 && !(nowMs > 0)
  var age = acquiredMs > 0 && nowMs > 0 ? Math.max(0, nowMs - acquiredMs) : null
  var label = state === "sleeping" ? "Sleeping" : state === "transitioning" ? "Power transition"
    : state === "failed" ? "Collection failed" : state === "held" ? "Held"
    : state !== "fresh" ? "Waiting for a reading"
    : clockUnavailable || (age !== null && age > staleMs) ? "Stale" : "Live"
  if (pm === "disabled") label += " · runtime PM disabled"
  else if (pm === "unavailable" || pm === "unsupported") label += " · runtime PM unavailable"
  return label + (age === null ? "" : " · last read " + Math.floor(age / 1000) + "s ago")
}

// The helper owns the boot-clock comparison immediately before a pass. A
// metadata check has no deadline of its own. A missing/malformed receipt
// leaves the last vendor attempt uncertain, even for an obsolete request.
export function nvidiaReceipt(data) {
  if (!data || data.ok !== true || data.vendor !== "nvidia"
      || !Number.isSafeInteger(data.monoMs) || data.monoMs <= 0
      || !Number.isSafeInteger(data.quietMs) || data.quietMs < 0 || data.quietMs > 60000
      || !Number.isSafeInteger(data.nextMs)) return null
  if (data.nextMs === 0)
    return data.quietMs === 0 && /^(cooldown|sleeping|transitioning|blocked|unresolved|incomplete|invalid)$/.test(data.state) ? data : null
  // A second PM check can suppress detail after the first query finished.
  if (data.nextMs <= data.quietMs || data.nextMs > data.monoMs + data.quietMs || data.state === "cooldown") return null
  return data
}

export function nvidiaReadingLabel(state, pm, reading, nowMs) {
  var label = state === "blocked" ? "Held · another NVIDIA GPU is asleep, transitioning or unreadable"
    : state === "incomplete" ? "Held · PCI scan incomplete"
    : state === "unresolved" ? "Held · GPU target unavailable"
    : state === "invalid" ? "Held · runtime power state unreadable"
    : state === "stale" ? "Stale"
    : state === "timeout" ? "Collection timed out"
    : gpuReadingLabel(state, pm, 0, nowMs, 0)
  if (!reading) return label
  if (state !== "fresh") {
    var values = []
    if (reading.utilPct !== null) values.push(formatPct(reading.utilPct))
    if (reading.powerW !== null) values.push(formatWatts(reading.powerW))
    if (values.length) label += " · last " + values.join(", ")
  }
  return label + " · last read " + Math.floor(Math.max(0, nowMs - reading.acquiredMs) / 1000) + "s ago"
}
