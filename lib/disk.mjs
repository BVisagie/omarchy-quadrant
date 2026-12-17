// Block devices: diskstats rates, df parsing, mapper/RAID folding and
// disk selection.

import { clamp, clipStr, num } from "./core.mjs"
import { normalizeDeviceSetting, normalizeDiskDeviceId } from "./settings.mjs"

// Virtual / memory-backed names the stream also drops. zram is memory and
// already lives on the Memory tab.
export function isExcludedDiskName(name) {
  var n = String(name || "")
  return /^(loop|ram|zram|fd|nbd|sr)[0-9]/.test(n) || n === "loop" || n === "ram"
}

// Partition names as the kernel spells them. Whole devices (sda, nvme0n1,
// mmcblk0, vda, dm-0) return false. Used when /sys/block is unavailable
// (unit tests) and as a second filter on stream JSON.
export function isPartitionName(name) {
  var n = String(name || "")
  if (/^nvme[0-9]+n[0-9]+p[0-9]+$/.test(n)) return true
  if (/^mmcblk[0-9]+p[0-9]+$/.test(n)) return true
  if (/^(sd|hd|vd|xvd)[a-z]+[0-9]+$/.test(n)) return true
  return false
}

export function parentDiskName(name) {
  var n = String(name || "")
  if (/^nvme[0-9]+n[0-9]+p[0-9]+$/.test(n)) return n.replace(/p[0-9]+$/, "")
  if (/^mmcblk[0-9]+p[0-9]+$/.test(n)) return n.replace(/p[0-9]+$/, "")
  if (/^(sd|hd|vd|xvd)[a-z]+[0-9]+$/.test(n)) return n.replace(/[0-9]+$/, "")
  return n
}

// Device-mapper and md RAID whole devices. Folded onto a unique physical
// parent when disk-info can name one; kept as their own disk otherwise.
export function isVirtualDiskName(name) {
  var n = String(name || "")
  return /^dm-/.test(n) || /^md[0-9]/.test(n)
}

export function diskSourceBase(sourceOrName) {
  var s = String(sourceOrName || "")
  if (s.indexOf("/dev/") === 0) s = s.slice(5)
  if (s.indexOf("mapper/") === 0) s = s.slice(7)
  return s
}

// Map a df source or sysfs name through disk-info's backing table onto
// the whole disk the Drives tab should follow.
export function resolveBackingDisk(sourceOrName, backing) {
  var base = diskSourceBase(sourceOrName)
  if (!base) return ""
  var map = (backing && typeof backing === "object" && !Array.isArray(backing)) ? backing : {}
  if (typeof map[base] === "string" && map[base]) return map[base]
  var parent = parentDiskName(base)
  if (typeof map[parent] === "string" && map[parent]) return map[parent]
  return parent
}

export function diskNamePresent(name, disks, rates) {
  if (!name) return false
  var i
  if (Array.isArray(disks)) {
    for (i = 0; i < disks.length; i++)
      if (disks[i] && disks[i].name === name) return true
  }
  if (Array.isArray(rates)) {
    for (i = 0; i < rates.length; i++)
      if (rates[i] && rates[i].name === name) return true
  }
  return false
}

function counter(raw) {
  if (typeof raw === "string" && /^(0|[1-9][0-9]*)$/.test(raw)) raw = Number(raw)
  return Number.isSafeInteger(raw) && raw >= 0 ? raw : null
}

// Both diskstats text and streamed JSON follow the same counter contract.
// Optional read, write and weighted I/O times are cumulative milliseconds.
export function diskCounters(row) {
  var name = row.n
  if (typeof name !== "string" || !/^[A-Za-z0-9._+-]+$/.test(name)
      || isExcludedDiskName(name) || isPartitionName(name)) return null
  var disk = { n: name, rd: counter(row.rd), rs: counter(row.rs), wr: counter(row.wr), ws: counter(row.ws),
               io: counter(row.io), rt: counter(row.rt), wt: counter(row.wt), weighted: counter(row.weighted) }
  return disk.rd === null || disk.wr === null || disk.rs === null || disk.ws === null ? null : disk
}

export function parseDiskstats(text) {
  var out = []
  if (typeof text !== "string" || text.length === 0) return out
  var lines = text.split("\n")
  for (var i = 0; i < lines.length && out.length < 16; i++) {
    var line = lines[i].replace(/^\s+/, "")
    if (line === "") continue
    var f = line.split(/\s+/)
    if (f.length < 11) continue
    var disk = diskCounters({ n: f[2], rd: f[3], rs: f[5], rt: f[6], wr: f[7], ws: f[9],
                              wt: f[10], io: f[12], weighted: f[13] })
    if (disk) out.push(disk)
  }
  return out
}

function elapsedCounter(before, after) {
  var b = counter(before), a = counter(after)
  return b !== null && a !== null && a >= b ? a - b : null
}

function meanRequestMs(p, c) {
  var reads = elapsedCounter(p.rd, c.rd), writes = elapsedCounter(p.wr, c.wr)
  var rt = elapsedCounter(p.rt, c.rt), wt = elapsedCounter(p.wt, c.wt)
  if (reads === null || writes === null || rt === null || wt === null || reads + writes === 0) return null
  return (rt + wt) / (reads + writes)
}

// Per-device rates from cumulative diskstats. A counter that moved
// backwards reports 0 for the tick rather than a garbage spike. Sectors
// are 512-byte units (kernel iostats). utilPct is io_ticks-ms / wall-ms.
export function diskRates(prevDisk, currDisk, dtS) {
  if (!Array.isArray(currDisk) || !Number.isFinite(dtS) || !(dtS > 0)) return []
  var prev = Object.create(null)
  if (Array.isArray(prevDisk)) {
    for (var i = 0; i < prevDisk.length; i++) prev[prevDisk[i].n] = prevDisk[i]
  }
  var out = []
  for (var j = 0; j < currDisk.length; j++) {
    var c = currDisk[j]
    var p = prev[c.n]
    var readBps = 0, writeBps = 0, readIops = 0, writeIops = 0, utilPct = null, outstanding = null
    if (p) {
      readBps = Math.max(0, c.rs - p.rs) * 512 / dtS
      writeBps = Math.max(0, c.ws - p.ws) * 512 / dtS
      readIops = Math.max(0, c.rd - p.rd) / dtS
      writeIops = Math.max(0, c.wr - p.wr) / dtS
      var ioMs = elapsedCounter(p.io, c.io)
      if (ioMs !== null) utilPct = clamp(100 * ioMs / (dtS * 1000), 0, 100)
      var weighted = elapsedCounter(p.weighted, c.weighted)
      if (weighted !== null) outstanding = weighted / (dtS * 1000)
    }
    out.push({
      name: c.n,
      readBps: readBps,
      writeBps: writeBps,
      readIops: readIops,
      writeIops: writeIops,
      requestMs: p ? meanRequestMs(p, c) : null,
      outstanding: outstanding,
      utilPct: utilPct
    })
  }
  return out
}

export var DF_SKIP_TYPES = {
  tmpfs: 1, devtmpfs: 1, overlay: 1, squashfs: 1, proc: 1, sysfs: 1,
  cgroup: 1, cgroup2: 1, devpts: 1, securityfs: 1, pstore: 1, bpf: 1,
  debugfs: 1, tracefs: 1, fusectl: 1, mqueue: 1, hugetlbfs: 1, configfs: 1,
  nsfs: 1, binfmt_misc: 1, autofs: 1, efivarfs: 1, ramfs: 1, rpc_pipefs: 1,
  iso9660: 1
}

// Parse `df -P -B1 -T`. Virtual filesystems are dropped; remaining rows
// keep source, type, byte sizes, use percent, and the complete mount target
// within Linux's path bound. Never launch a display-sanitized/clipped path.
export function parseDf(text, mountAccess) {
  var out = []
  if (typeof text !== "string" || text.length === 0) return out
  var lines = text.split("\n")
  for (var i = 0; i < lines.length && out.length < 32; i++) {
    var line = lines[i]
    if (line === "" || /^Filesystem\b/.test(line)) continue
    var m = line.match(/^(\S+)\s+(\S+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)%\s+(\/.*)$/)
    if (!m) continue
    var source = clipStr(m[1], 128)
    var fstype = clipStr(m[2], 32)
    if (fstype === "" || DF_SKIP_TYPES[fstype]) continue
    if (/^\/dev\/(loop|zram|fd|sr)/.test(source)) continue
    var size = num(m[3], null), used = num(m[4], null), avail = num(m[5], null)
    var pct = num(m[6], null)
    if (size === null || used === null || avail === null || pct === null) continue
    if (size < 0 || used < 0 || avail < 0) continue
    out.push({
      source: source,
      fstype: fstype,
      size: size,
      used: used,
      avail: avail,
      pct: clamp(pct, 0, 1000),
      target: m[7].slice(0, 4096),
      targetComplete: m[7].length <= 4096,
      accessible: mountAccess && typeof mountAccess[m[7]] === "boolean" ? mountAccess[m[7]] : null
    })
  }
  return collapseMounts(out)
}

// Bind mounts and subvolumes of the same filesystem share size+used.
// Keep the shortest path ("/" wins) so the Drives tab does not list the
// same fill four times.
export function collapseMounts(list) {
  if (!Array.isArray(list) || list.length < 2) return Array.isArray(list) ? list.slice() : []
  var groups = {}
  var order = []
  var i
  for (i = 0; i < list.length; i++) {
    var m = list[i]
    if (!m) continue
    var key = String(m.size) + "\t" + String(m.used) + "\t" + String(m.fstype || "")
    if (!groups[key]) {
      groups[key] = []
      order.push(key)
    }
    groups[key].push(m)
  }
  var out = []
  for (i = 0; i < order.length; i++) {
    var rows = groups[order[i]]
    var best = rows[0]
    var j
    for (j = 1; j < rows.length; j++) {
      var t = String(rows[j].target || "")
      var b = String(best.target || "")
      if (t === "/") best = rows[j]
      else if (b !== "/" && t.length > 0 && t.length < b.length) best = rows[j]
    }
    out.push(best)
  }
  return out
}

export function parseDiskInfoDisks(list) {
  var out = []
  if (!Array.isArray(list)) return out
  for (var i = 0; i < list.length && out.length < 16; i++) {
    var e = list[i]
    if (!e || typeof e !== "object") continue
    if (typeof e.name !== "string" || !/^[A-Za-z0-9._+-]+$/.test(e.name)) continue
    if (isExcludedDiskName(e.name) || isPartitionName(e.name)) continue
    var rot = e.rotational
    var rotational = (rot === true || rot === false) ? rot : null
    var sizeBytes = num(e.sizeBytes, null)
    if (sizeBytes !== null && sizeBytes < 0) sizeBytes = null
    var tempC = num(e.tempC, null)
    var ids = []
    var candidates = Array.isArray(e.deviceIds) ? e.deviceIds.slice(0, 64) : []
    if (e.deviceId) candidates.unshift(e.deviceId)
    for (var j = 0; j < candidates.length; j++) {
      var id = normalizeDiskDeviceId(candidates[j])
      if (id && ids.indexOf(id) < 0) ids.push(id)
    }
    out.push({
      name: e.name,
      deviceId: "",
      deviceIds: ids,
      model: clipStr(e.model, 64),
      rotational: rotational,
      sizeBytes: sizeBytes,
      tempC: tempC
    })
  }
  // A duplicate identifier cannot establish ownership. Keep other unique
  // aliases, or fall back to the kernel name if there are none.
  var owners = {}
  for (var d = 0; d < out.length; d++) {
    for (var a = 0; a < out[d].deviceIds.length; a++) {
      var key = "id:" + out[d].deviceIds[a]
      owners[key] = (owners[key] || 0) + 1
    }
  }
  for (var n = 0; n < out.length; n++) {
    out[n].deviceIds = out[n].deviceIds.filter(function (id) { return owners["id:" + id] === 1 })
    out[n].deviceIds.sort(function (a, b) {
      var rank = diskIdRank(a) - diskIdRank(b)
      return rank || (a < b ? -1 : a > b ? 1 : 0)
    })
    out[n].deviceId = out[n].deviceIds[0] || ""
  }
  return out
}

function diskIdRank(id) {
  if (/^(wwn-|nvme-eui\.|nvme-uuid\.)/.test(id)) return 0
  if (/^(ata-|scsi-|mmc-)/.test(id)) return 1
  // The NVMe model/serial alias with a namespace suffix distinguishes
  // namespaces; the older controller-only alias does not.
  if (/^nvme-.*_[0-9]+$/.test(id)) return 2
  if (/^usb-/.test(id)) return 3
  return 4
}

export function diskDeviceById(disks, deviceId) {
  var id = normalizeDiskDeviceId(deviceId)
  if (!id || !Array.isArray(disks)) return null
  var found = null
  for (var i = 0; i < disks.length; i++) {
    var d = disks[i]
    if (!d || !Array.isArray(d.deviceIds) || d.deviceIds.indexOf(id) < 0) continue
    if (found) return null
    found = d
  }
  return found
}

export function diskHistoryTag(disk, name) {
  if (disk && disk.deviceId) return "by-id:" + disk.deviceId
  return name ? "name:" + name : ""
}

export function parseDiskInfoBacking(obj) {
  var out = {}
  if (!obj || typeof obj !== "object" || Array.isArray(obj)) return out
  for (var k in obj) {
    if (!Object.prototype.hasOwnProperty.call(obj, k)) continue
    if (!/^[A-Za-z0-9._+-]+$/.test(k)) continue
    var v = obj[k]
    if (typeof v !== "string" || !/^[A-Za-z0-9._+-]+$/.test(v)) continue
    out[k] = v
  }
  return out
}

export function parseDiskInfo(env) {
  if (!env || typeof env !== "object" || env.ok !== true) return null
  var backing = parseDiskInfoBacking(env.backing)
  var disks = parseDiskInfoDisks(env.disks)
  var listed = {}
  var i
  for (i = 0; i < disks.length; i++) listed[disks[i].name] = true
  var visible = []
  for (i = 0; i < disks.length; i++) {
    var mapped = backing[disks[i].name]
    if (mapped && mapped !== disks[i].name && listed[mapped]) continue
    visible.push(disks[i])
  }
  return {
    disks: visible,
    mounts: parseDf(env.dfPayload, env.mountAccess),
    backing: backing
  }
}

// `disk-info usage` envelope → { mounts, temps } merged onto the identity.
export function parseDiskUsage(env) {
  if (!env || typeof env !== "object" || env.ok !== true) return null
  var temps = {}
  var t = env.temps && typeof env.temps === "object" ? env.temps : {}
  for (var k in t) {
    if (!Object.prototype.hasOwnProperty.call(t, k)) continue
    if (!/^[A-Za-z0-9._+-]+$/.test(k)) continue
    var v = num(t[k], null)
    if (v !== null) temps[k] = v
  }
  return { mounts: parseDf(env.dfPayload, env.mountAccess), temps: temps }
}

export function mergeDiskUsage(info, usage) {
  if (!info) return info
  if (!usage) return info
  var disks = []
  for (var i = 0; i < info.disks.length; i++) {
    var d = info.disks[i]
    var copy = { name: d.name, deviceId: d.deviceId, deviceIds: d.deviceIds,
                 model: d.model, rotational: d.rotational, sizeBytes: d.sizeBytes, tempC: d.tempC }
    if (Object.prototype.hasOwnProperty.call(usage.temps, d.name)) copy.tempC = usage.temps[d.name]
    disks.push(copy)
  }
  return { disks: disks, mounts: usage.mounts, backing: info.backing }
}

// diskDevice setting: "auto" prefers the disk backing `/`, then the
// largest by sizeBytes, then the first in the rate list. A specific name
// must exist in `disks` (identity) or `rates` (live counters). Mapper
// aliases in `backing` remap onto the physical parent.
// A persistent ID overrides the name and must resolve uniquely in inventory.
export function pickDisk(disks, mounts, rates, setting, backing, deviceId) {
  if (normalizeDiskDeviceId(deviceId)) {
    var pinned = diskDeviceById(disks, deviceId)
    return pinned ? pinned.name : null
  }
  var wanted = normalizeDeviceSetting(typeof setting === "string" ? setting : "auto")
  if (wanted !== "auto") {
    var remapped = resolveBackingDisk(wanted, backing)
    if (remapped) wanted = remapped
  }
  var names = {}
  var i
  if (Array.isArray(rates)) {
    for (i = 0; i < rates.length; i++) if (rates[i] && rates[i].name) names[rates[i].name] = true
  }
  if (Array.isArray(disks)) {
    for (i = 0; i < disks.length; i++) if (disks[i] && disks[i].name) names[disks[i].name] = true
  }
  function present(n) { return n && names[n] === true }

  if (wanted !== "auto" && wanted !== "")
    return present(wanted) ? wanted : null

  if (Array.isArray(mounts)) {
    for (i = 0; i < mounts.length; i++) {
      if (!mounts[i] || mounts[i].target !== "/") continue
      var resolved = resolveBackingDisk(mounts[i].source, backing)
      if (present(resolved)) return resolved
    }
  }

  var hasPhysical = false
  if (Array.isArray(disks)) {
    for (i = 0; i < disks.length; i++) {
      if (disks[i] && present(disks[i].name) && !isVirtualDiskName(disks[i].name)) {
        hasPhysical = true
        break
      }
    }
  }

  var bestName = ""
  var bestSize = -1
  if (Array.isArray(disks)) {
    for (i = 0; i < disks.length; i++) {
      var d = disks[i]
      if (!d || !present(d.name)) continue
      if (hasPhysical && isVirtualDiskName(d.name)) continue
      var sz = num(d.sizeBytes, 0)
      if (sz > bestSize) { bestSize = sz; bestName = d.name }
    }
  }
  if (bestName) return bestName
  if (Array.isArray(rates) && rates.length > 0) {
    for (i = 0; i < rates.length; i++) {
      if (!rates[i] || !rates[i].name) continue
      if (hasPhysical && isVirtualDiskName(rates[i].name)) continue
      return rates[i].name
    }
    if (rates[0] && rates[0].name) return rates[0].name
  }
  return null
}
