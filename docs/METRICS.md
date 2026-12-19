# Measurement sources and limits

[← README](../README.md)

## CPU

User time (including nice), system time (including irq/softirq), iowait,
and steal have separate stacked graph series. The live steal legend is
shown only when non-zero. The bar percentage is non-idle time, including
iowait, so a disk-bound machine is not shown as idle.

Topology comes from sysfs: online cores keyed by package and core ID,
Intel `cpu_core`/`cpu_atom` lists, or capacity/max-frequency clusters.
The core grid collapses SMT siblings and keys load by CPU ID so offline
cores do not shift other cores' readings. Frequency is the mean of the
readable cpufreq policies. Pressure uses PSI CPU `some` avg10 (Linux leaves
system-wide CPU `full` undefined; legacy `cf10` records are accepted and
ignored).

Process CPU is the interval change in `/proc/<pid>/stat`, expressed as a
share of the whole machine; the tooltip shows the one-core figure.
Counter snapshots are keyed by PID **and start time** so a reused PID
cannot inherit old counters. CPU and I/O rates need two samples after a
cold start. One shared follow-up runs around 500 ms after a cold opening;
requests within 400 ms never replace the baseline. Long gaps, counter resets,
and new PID/start-time identities require another interval. Interpreter rows can use the script basename (`worker.py`);
wrapper applications use a fixed name map, and same-name rows are summed.

CPU package watts use readable powercap energy deltas and per-counter monotonic
time. Aliases/subdomains are excluded; unavailable packages make a total
unknown. APU power stays labelled as package data. See
[package watts and memory clocks](HARDWARE.md#package-watts-and-memory-clocks)
for baseline, wrap, reset, and source rules.

## Memory

The **Memory usage** card and bar use `(MemTotal − MemAvailable) / MemTotal`.
The card also shows the corresponding used and available byte counts. The
composition bar separates Applications, Kernel unreclaimable slab,
Cache (page cache + Buffers + SReclaimable), and Free. These slices use a
different calculation from used memory and need not match that percentage.

Pressure displays PSI memory `some` (at least one task waiting) and `full`
(all non-idle tasks waiting simultaneously) avg10 values in the paired **MEMORY
WAITS** plot and bar tooltip. The used-memory graph
follows its own range when usage varies; a flat series uses the full scale.
Composition's Applications slice is an estimate of the remaining physical
RAM, not a sum of process PSS or RSS. Swap and compressed-swap details are
shown in a separate card.

Compact process memory uses proportional set size (PSS) from `smaps_rollup` where
readable, apportioning shared pages across the processes that map them;
otherwise it uses resident set size (RSS). Rows label PSS, RSS, or mixed
PSS/RSS accounting and show both size and percentage. The row percentage is its KiB value
divided by usable RAM. Candidates are selected by RSS before PSS is read,
so the list is not an exhaustive ranking of every process by PSS.

Expanded memory reads RSS for every readable process stat, avoiding an
exhaustive `smaps_rollup` walk at panel cadence. Shared pages count for each
process; summing these rows can exceed physical RAM. This mode is labelled
RSS in the rows and scope note. CPU/memory/I/O name groups are formed over
all eligible source members before search or the 256-group display cap.
Unknown members are omitted from the known subtotal, marked `≥` with measured
member coverage. Completely unknown fields remain unavailable. A PID search
keeps the group's full subtotal and identifies the matching member. Memory
sparklines restart on collection-mode or PSS/RSS/mixed accounting changes.

DIMM identity comes from unprivileged udev DMI data; swap devices come
from `/proc/swaps`. Missing firmware details are omitted.

## GPU

The GPU segment and tab follow a dedicated card. Integrated AMD/Intel
metrics appear on the CPU tab. Automatic role detection uses positive
hardware/name evidence; [device settings](SETTINGS.md) can override it.

- **AMD:** `amdgpu` sysfs supplies busy, memory busy, per-engine busy,
  VRAM, edge/junction temperature, fractional power (`power1_average` formatted
  with literal decimals), and separate active core/memory DPM clocks when
  readable. Direct sysfs busy takes priority over a DRM overlay.
- **NVIDIA:** serialized, timeout-bounded `gpu-nvidia.py` passes invoke
  `nvidia-smi` for utilization, VRAM, temperature, power, and separate
  core/memory clocks. Bar segments and Hardware's opt-in **Include GPU**
  request `summary` mode (one query); only a visible GPU tab requests `detail`
  mode (adding `--query-compute-apps`). It does not run in the streaming
  sampler. Before **each** vendor call, the helper scans `/sys/bus/pci/devices`
  (bounded at 1024 entries) for all NVIDIA display/3D devices (`0x03*`),
  including cards without a DRM node, and skips calls when any device is
  suspended, transitioning, unreadable, or the scan/target is incomplete
  (distinguishing selected sleep from peer suppression). For active cards with
  `power/control=auto`, the Store enforces a shared boot-time quiet period
  `Q = max(contribution)` across cards after each vendor attempt: negative
  `autosuspend_delay_ms` or `control=on` contributes `0`, a missing/malformed
  delay contributes `6 s`, and a nonnegative delay contributes
  `min(delay + 1000, 60000)` ms. At the `60 s` cap, a longer driver autosuspend
  delay can still be prevented from suspending. Metadata-only checks continue
  at panel cadence without extending `Q`; timeouts or interrupted passes start
  a conservative `60 s` guard from termination. A valid reading stays fresh
  throughout its scheduled quiet period (`E = P + Q`, staleness after
  `max(6000, 3 × E)` ms) while showing its original acquisition age. Physical
  runtime-suspend preservation has not been verified on NVIDIA hardware here.
- **Intel:** DRM fdinfo engine time supplies busy, with the selected
  card's RC6 / xe `gtidle` residency as a fallback. Both are presented as
  busy without an estimate prefix. The frequency-ratio fallback is an
  estimate of clock activity, not measured utilization; it gets a `~`
  prefix in the bar and GPU tab, or a frequency-estimate label on the CPU
  tab's integrated-GPU card. Multi-engine capacity is honored so
  multi-instance engines still read 0–100 %.

AMD/Intel process rows use DRM fdinfo busy and resident memory. A DRM
client shared across fork is attributed once, to the first PID found.
Rows depend on readable fdinfo and may be incomplete. NVIDIA process
rows use `nvidia-smi --query-compute-apps`: memory only, covering compute
apps rather than all graphics clients. Same-name GPU rows are grouped,
with busy and resident memory summed and the lowest PID used in the
tooltip. Multiple dedicated cards get a picker with model names where
available.

AMD model names come from libdrm's `amdgpu.ids`, matched by PCI device ID
and revision, because one device ID can cover several retail cards
(`1002:7550` is the RX 9070 XT, 9070 GRE, and 9070). Without a match the
`lspci` name is shown, listing every model that shares the ID rather than
guessing one. NVIDIA names come from `nvidia-smi`.

## Drives

Whole-device counters come from `/proc/diskstats`, excluding partitions
and `loop*`, `ram*`, `zram*`, `fd*`, `nbd*`, and `sr*`. Device-mapper and
md RAID with one physical parent fold onto it (a LUKS root can show as
`nvme0n1`); arrays spanning multiple disks stay selectable as `md0`.
Busy percentage is `io_ticks` over elapsed boot time (from `/proc/uptime`),
not a throughput percentage. **Mean read/write time** is
`(Δread_ms + Δwrite_ms) / (Δreads + Δwrites)` in milliseconds from `diskstats`
fields 4 and 8 after the device name, excluding flushes and discards; it is
unavailable (`--`) when no reads or writes completed. **Average outstanding
I/O** is `Δweighted_ms / elapsed_ms` from field 11 (including requests in
service and other operation types; a measured idle zero is valid). Counters are
validated independently as nonnegative safe integers and rebaseline on the
first observation, missing device, replacement, selection change, stream
restart, counter reset, invalid elapsed time, or gap beyond the cadence-aware
graph limit. System-wide I/O waits use `/proc/pressure/io` `some` and `full`
avg10; Quadrant never attributes a system-wide wait spike to a single drive or
PID.

Mounts come from `df -P -B1 -T`; bind mounts collapse to the shortest path.
The tab lists mounts on the selected device with capacity bars and Open actions.
Complete target strings are retained up to 4096 characters, including literal
spaces and backslashes; a clipped target cannot be launched. The helper limits
`df` output to 65,536 characters and drops a partial final row. Mount inventory
includes directory read/search access for the current user; known inaccessible
volumes have disabled Open buttons. Activation rechecks the exact target in
`/proc/self/mountinfo` and directory access.
It does not change mount discovery or mount a volume. Drive temperature comes
only from the device's `nvme` hwmon sensor.

Process I/O comes from readable `/proc/<pid>/io` counters, normally those
of your own processes. The panel reports how many it could not read.
These rows report total process I/O across devices; they are **not scoped
to the selected drive** and need not sum to its throughput.

## Network

The stream supplies selected-interface rates and received/sent totals.
Identity adds link speed, Ethernet/Wi-Fi/virtual type, MAC, and global
addresses, using sysfs and an `ip -j addr` call when system identity is
refreshed (startup, `R`, and GPU-tab refresh). It retains up to eight
global-scope IPv4/IPv6 addresses per interface. Copy rows show each host address
without its CIDR prefix and send exactly that displayed value from the same
inventory snapshot.

Process attribution uses established TCP socket counters from `ss`,
matched against the interface's local addresses when available. Each
poll separately asks `ip` for those addresses. This is address-based
attribution rather than tracing each packet's route; VPNs and virtual
interfaces can make it approximate. UDP, other users' sockets, and
closed-socket remainders fall into **Other traffic** (keyed on PID 0).

The interface picker pins `networkInterface`; `auto` follows the lowest
metric default route across IPv4 and IPv6, preferring IPv4 on ties. With
no default route, it uses the first non-loopback interface. See
[Settings](SETTINGS.md) for rate units and the compact bar's behavior.

## History

Graphs keep a 60 s window at the stream cadence and an hour of 10 s mean
buckets. Each bucket tracks transient per-field sample counts while open so
missing values between valid readings do not bias the mean (for example,
`[2, null, 8]` averages to `5`). Counts are stripped on save; loaded buckets
are treated as closed and replaced by a live bucket in the same 10-second
interval on restart. The hour survives a shell restart when the state directory
is writable (see [stored data](../SECURITY.md#stored-data)). History is saved
every 30 s and when the store is destroyed; a crash can lose recent
samples. Minute history and process sparklines are not persisted.
Minute history is trimmed by timestamp, with a fixed 242-point safety cap
covering the fastest supported 250 ms cadence. Slowing collection keeps
previous-cadence points until they age out of the 60 s window.

The duration buttons and uppercase `H` switch all graphs in one panel;
each monitor's panel keeps its own session choice. Average and peak name
their series: the CPU stack total, used memory, GPU busy and VRAM, disk read
and write, or network down and up. Summaries cover only the visible window.
Unknown and negative/unavailable readings are excluded; a partial CPU stack
is unknown rather than a smaller total. In the hour view, both average and
peak operate on the 10 s means, so peak is the highest bucket average.

GPU's overlay and aligned plots use the same fixed 0–100% scale. Network
and Drives use a shared zero-based scale for both series with a minimum
ceiling of 1024 B/s, preserving small activity as small activity. Above that
floor the ceiling rounds up to include either series' peak. Mirroring
changes the drawing direction only; stored values, summaries and hover
readings remain positive magnitudes. Network unit conversion happens at
display time. Memory's band still frames its visible range.

The time axis and hover show local clock time for the stored sample, never
an assertion that a stale sample is current. All layouts share the same time
window and cadence-dependent gap threshold. Missing values break their
series, measured zeros remain real points, and hovering a long blank gap
produces no readout. Aligned GPU readouts follow the same timestamp. Hover
readings replace the summary in space reserved above the plot; they never
cover its curves.

### Bar trends

The optional graph-plus-text bar projects the same shared minute samples used
by the panel; it adds no collection or independent history. CPU is the complete
non-idle total (user + system + iowait + steal), Memory is used percentage,
GPU is busy percentage, and Drives is busy percentage, not throughput. Each
uses a fixed 0–100% scale matching its numeric value. An incomplete CPU total
is unknown. Estimated GPU readings retain the live `~` prefix.

Network draws download and upload as positive rates on one shared scale,
with a minimum ceiling of 1024 B/s. The tooltip names the minute window and
its current scale ceiling in the chosen tooltip unit. Compact values always
use bytes with binary `B/K/M/G/T/P/E` markers, at most four characters including
the marker; rounding promotes before overflowing the slot. Beyond the last
unit's range, `>99E` is a bounded lower bound. Full rates remain in tooltips
and the panel. Direction colours match the two curves.

Bar trends end at the last retained sample and use the existing
cadence-dependent gap threshold. Unknown values break a series; measured
zeros remain points. Stopping collection does not turn the retained trend
into a current reading; the tooltip reports an offline sampler. Trends do
not acquire any panel viewer flags and do not change device selection,
history persistence, or the panel's selected window.

### Retained device history

GPU graphs include VRAM only when the selected card has a current or retained
percentage measurement. Bytes without a total do not establish a percentage.
Retained history keeps an established series through a failed poll without
inventing a current reading. A different hardware identity resets that history.

Saved GPU, interface, and disk histories are adopted only when their
device tags match. Disk tags use whole-disk by-id names; GPU tags use PCI
location plus hardware fingerprint. Renumbering a matched device keeps
its history. A new identity starts fresh, and its first sample seeds new
counter baselines. The store waits for disk inventory before adopting
disk history, even when stream rates arrived first.

Old history files with only `cardN` or disk names are adopted only if
their save time is within the current boot, checked against `/proc/stat`
`btime`. Missing boot/save metadata discards that device history. CPU, memory, and system-wide `pressure` (`cs10`, `ms10`, `mf10`, `is10`,
`if10`) history are untagged and unaffected by disk or GPU switches; network
history still follows the interface name. Version 2 history files carry
`pressure` additively and retire the unused `mem.p` field for new writes. Older
v2 readers ignore `pressure` and may drop it on save; older Quadrant releases
before v2 ignore the file version. Legacy `mem.p` values are never promoted
into `pressure`. See [Settings](SETTINGS.md) for replacement hardware and
missing-ID limits.

Graphs leave breaks between samples beyond a cadence-dependent gap
threshold; shorter interruptions may still be joined. The hour view's
bucket averages cannot preserve every brief spike's size or exact timing.

AMD GPU telemetry skips collection whenever runtime PM reports sleep or a
transition, and stops completely while hidden if `amdBackgroundHistory` is
disabled or the session is locked. By default (`amdBackgroundHistory: true`),
an unlocked session with hidden AMD views collects lightweight busy and VRAM
history at a PM-safe target cadence of `max(10 s, autosuspend_delay_ms + 2 s)`
(subject to the effective stream interval, including 5 s idle ticks) whenever
runtime PM positively confirms `active` status and a valid bounded delay
(`≤ 58 s`), never launching `gpu-stats`/`gpu-drm` or leaking background reads
into live displays or Hardware watts. Partial background readings (VRAM-only or
busy-only) are recorded with missing fields kept null and measured zero kept
zero; all-unreadable attempts emit a failure and gap. Native busy feeds history
from actual stream acquisitions; the DRM helper supplies genuinely acquired
points when native busy is unavailable. Cached readings are not reinserted on
CPU ticks. Held values retain acquisition age, while explicit gap markers and
additive v2 bucket-boundary flags (`bb`/`ba`) break plots and hover across
suppression without erasing real opening/closing bucket measurements; suppression
between two measurements in the same 10 s bucket permanently omits that bucket
(`gap: 1`). Older v2 readers ignore `bb`/`ba` and may connect across them.
Transient per-edge cadence metadata connects background-to-live transitions in
memory without widening live-to-live gap thresholds or persisting to
`history.json`. See the [AMD collection policy and hardware limits](AMD_RUNTIME_POWER.md).
NVIDIA stays strictly visibility-gated (even when `amdBackgroundHistory` is
enabled) and records each accepted acquisition once at its acquisition time
(never replayed on stream ticks), feeding effective interval `E = P + Q` into
graph and bar-trend gap thresholds. Normal quiet periods emit neither synthetic
samples nor gaps (long quiet intervals may leave empty 10 s buckets); actual
demand loss, sleep, transition, peer blocking, invalid targets, failures, or
expiry insert explicit gap markers. Intel GPU history that relies on on-demand
polling stops collecting once its last poll becomes stale.

## Temperature and missing values

CPU sensors are restricted to `k10temp`, `coretemp`, `zenpower`, and
`cpu_thermal`; drive sensors to `nvme`. Quadrant shows `--` rather than
substituting an unrelated sensor. Available identity and metrics depend
on the firmware, driver, and current user's read permissions; missing
fields may be omitted or shown as `--`.

The Hardware detail tab adds non-GPU hwmon channels without changing those
summary sensor choices. Every panel temperature uses the selected Celsius or
Fahrenheit unit; stored values and thresholds remain Celsius. The opt-in `temp`
bar segment shows the same CPU sensor from the stream at no extra cost, turns
urgent at 90 °C (leaving below 80 °C), and is hidden on machines without one of
those sensors. A fan's measured
zero is distinct from an unreadable channel. Battery diagnostics retain
per-device scope and matching Wh/Ah capacity pairs. See [Hardware diagnostics](HARDWARE.md).

Process and network helper envelopes are limited to 1 MiB of encoded JSON.
An over-limit sample is omitted in full and the panel shows a process-coverage
error. Network interface graphs and totals continue independently; discarded
socket counters are not used as a baseline for subsequent process rates.
