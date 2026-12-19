# Changelog

## 1.4.1 — 2026-12-19

### Added

- **Background AMD GPU history**: dedicated AMD GPUs now keep recording 1-hour
  busy and VRAM history while the GPU bar segment is off or the bar is
  auto-hidden, using the zero-fork stream at a target 10-second cadence (or
  `autosuspend_delay_ms + 2 s`, up to 58 s delay) without launching `gpu-stats`
  or touching power/clock/sensor files. Controlled by the new **Background AMD
  GPU history** toggle (`amdBackgroundHistory`, on by default) in **Settings**.
  Collection skips reads whenever runtime PM reports sleep, transition,
  unknown/missing status, or an unsupported delay, and pauses on screen lock.
  NVIDIA GPUs remain visibility-gated.
- **GPU history status notice**: the **GPU** tab displays a concise note when
  background history is off, paused by runtime-PM policy, or visibility-gated
  (such as on NVIDIA).

### Fixed

- **Sparse GPU 1-hour histogram**: suppression boundaries now use additive v2
  `bb`/`ba` bucket boundary markers instead of poisoning whole 10-second
  buckets, preserving real opening and closing readings from short GPU visits
  while keeping graph runs and hover snapping cleanly broken across gaps and
  explicit breaks, and surviving history reloads and merges across all load
  orders.
- **Restart-safe AMD cooldown & fail-closed control**: extended the AMD control
  protocol to 11 columns with synchronous writes (`blockWrites`), carrying
  boot-time cooldown deadlines and last-attempt timestamps across stream
  restarts, helper settlements, and dynamic PM delay changes; holds background
  demand while an in-flight helper settles; fails closed immediately if a
  restrictive control write fails or the boot clock becomes unavailable; and
  recovers automatically once writes succeed or the prior lease expires.
- **Atomic viewer transitions, packet filtering & helper isolation**: made
  viewer and helper demand reconciliation atomic to prevent false generation
  churn and gaps; centralized vendor/generation/path GPU packet filtering and
  vendor-qualified fallback GPU history tags (preserving same-boot legacy
  migration); cleared outgoing helper state before card switches; prevented
  watchdog timeouts from being misclassified as intentional cancellations;
  unified helper receipt validation across cooldown accounting and live/history
  publication; and isolated helper failures and `drm: null` snapshots when the
  native stream is fresh.

## 1.4.0 — 2026-12-17

### Added

- **Drive latency and queue depth**: **Drives** now reports **Mean read/write
  time** (ms) beside Busy and **Average outstanding I/O** under **I/O details**,
  derived from cumulative `/proc/diskstats` timing counters and elapsed boot
  time with zero added stream forks.
- **Pressure indicators and history**: CPU, Memory, and Drives tooltips append
  10-second system wait percentages (`any task` and, for memory and I/O,
  `all active tasks`). Each resource tab displays a compact aligned **System
  waits** plot backed by an additive, untagged `pressure` series in `history.json`
  with synchronized timestamp hover across both plots.
- **Process group member inspection**: in **Show all** on CPU, Memory, and
  Drives, click a group row or press `Enter` to inspect its individual PIDs,
  short names, and metrics (machine CPU share, RSS, or cross-device read/write
  rates) with PID-search highlights and full group subtotal. **Back** or `Esc`
  restores query, selection, sort, and scroll position.
- **NVIDIA power-aware polling**: serialized `gpu-nvidia.py` passes separate
  summary queries (bar and Hardware power opt-in) from compute-process detail
  queries (visible GPU tab only), inspect runtime PM metadata across all NVIDIA
  display/3D PCI devices (including 32-bit PCI domains such as Intel VMD) before
  each vendor call, enforce a bounded quiet
  period derived from `autosuspend_delay_ms` (capped at 60 s) using Linux boot
  time, and record GPU history only at actual acquisitions.
- **Peripheral battery caching**: **Hardware** reuses successful `scope=Device`
  battery charge readings for 10 minutes (retrying missing/failed reads after
  30 seconds) using helper-verified boot-time expiry windows, kept strictly in
  memory and invalidated on `R`.
- **Hardware power overview**: a live **Power overview** card at the top of
  **Hardware** shows battery discharge or individual flows, CPU RAPL package
  watts (or an active AMD APU fallback when RAPL is incomplete), and the
  selected dedicated AMD/NVIDIA GPU via a default-off, session-scoped
  **Include GPU** toggle. Opening **Hardware** also works when only a
  power-capable dedicated GPU is present.

### Changed

- AMD GPU stream readings preserve fractional wattage (`power1_average`) using
  fork-free, locale-independent decimal formatting.
- Removed the undefined system-wide CPU `full` pressure readout from the stream,
  model, and UI (legacy `cf10` records are ignored). Replaced duplicate memory
  pressure labels with the paired **System waits** legend.
- Retired the unused `mem.p` field from newly written history buckets while
  keeping older v1/v2 history files readable.
- Normalized panel typography onto Omarchy's named font tokens (`heading` for
  headline readouts, `body` bold for card titles, `bodySmall` for stat,
  process, and action rows, and `caption` for notes, sub-headers, charts, and
  inline controls).
- Added optional muted secondary notes to stat rows (used for power overview
  entries, sensor status lines, peripheral battery status, and swap paths or
  algorithms) and top-aligned labels against wrapped multi-line values.
- Split the GPU **Device** card's junction temperature into its own
  **Junction** row and moved the separate detail-sensor freshness timestamp to
  a single shared `last read` footer line naming only the visible detail-only
  fields, instead of repeating it inline on **Temperature** and
  **Memory clock**.

### Fixed

- Sparse 10-second history buckets now track transient per-field sample counts
  so missing samples between valid readings do not skew means (e.g.
  `[2, null, 8]` averages to `5`). Counts are stripped on save, and loaded
  buckets are treated as closed on restart.
- `Sampler` now waits for both process exit and stdout completion (`settled`)
  before reporting serialized collectors idle, avoiding an early launch race
  during concurrent `gpu-stats list` refreshes.
- Hovering a process row no longer leaves its highlight and tooltip stuck after
  moving the pointer away from the list, into the scrollbar, or when hiding the
  tab (such as opening settings); keyboard-owned selection stays intact.

## 1.3.1 — 2026-12-14

### Fixed

- The system sampler, process list, per-process network and GPU samples
  work again when the session uses a comma decimal separator, such as after
  `omarchy region formats pt-BR` or with `LC_ALL=de_DE.UTF-8`. The sampler no
  longer loops on "System sampler stopped producing data; restarting"
  ([#45](https://github.com/BVisagie/omarchy-quadrant/issues/45)).
- Disk and system information no longer fail to find tools like `readlink`,
  `ip` and `lspci` under a Turkish locale.

## 1.3.0 — 2026-12-07

### Added

- On Omarchy 4.6 and later, the bar's theme and vivid palettes use the
  theme's amber warning colour for warm readings. The heat palette adds a
  warning stop when that colour differs from accent and urgent.

### Changed

- Quadrant now requires Omarchy 4.5 or later.
- When every bar is hidden or locked and no panel is active, system sampling
  slows to a five-second interval or longer and keeps recording history.
  Hidden bars drop GPU segment polling demand. Locking also pauses panel
  polling.
- Panel IPC uses Omarchy's `ShellIpc`. The `setBarSegment` method accepts
  the strings `true` and `false` in any letter case.

### Fixed

- Muted labels, quiet values and grey trends retain contrast on Omarchy
  4.6's clear bar by following the foreground sampled against the wallpaper.
- On Omarchy 4.6 and later, multiple monitors no longer produce duplicate
  Quadrant IPC handler warnings.

## 1.2.2 — 2026-12-02

### Fixed

- The process search field no longer accepts paste, from shortcuts,
  middle-click or a right-click menu. Qt read the whole clipboard before
  trimming it to the field's 128 characters, so a large clipboard could cost
  the shell memory.

## 1.2.1 — 2026-11-20

### Fixed

- The process search field exists only while you are searching on the open
  panel. Hidden tabs no longer keep a text field that, on some Qt builds,
  reads the clipboard each time it changes and could stall the shell.

## 1.2.0 — 2026-11-13

An icon-only bar by default, an opt-in temperature segment, a panel that
keeps its shape across tabs, and motion that follows Omarchy's animation
setting.

### Added

- An opt-in **Temperature** bar segment with the CPU temperature, in Celsius or
  Fahrenheit. It is off unless you turn it on from Hardware's **Show in bar**
  switch or in settings, and it is hidden without a supported CPU sensor.
- A hardware report issue template for missing or wrong GPU, sensor, drive
  and battery readings.

### Changed

- The bar starts as a single Quadrant icon; turn readouts on with each tab's
  **Show in bar** switch or in settings. If you never chose segments, the bar
  becomes the icon after updating. To restore the previous four readouts:
  `omarchy-shell dev.bvisagie.quadrant set segments '["cpu","gpu","memory","network"]'`.
- The **Show in bar** switch keeps its place on every tab and in settings, so
  the tab strip no longer reflows on Hardware.
- Animations follow Omarchy's animation setting.

### Fixed

- Hardware no longer grows and collapses lines while its first readings
  arrive.
- Browser processes keep their icon when browser web apps (Brave or Chrome
  "install as app" shortcuts) launch through the same browser binary.

## 1.1.0 — 2026-10-20

Process exploration, hardware diagnostics, panel actions, optional graph
and bar trend layouts, and a grouped, wider panel.

### Added

- **Show all** on CPU, Memory and Drives collects the full process roster
  while a viewer requests it, with name, desktop-name and member-PID search,
  group counts and a virtualized list. Compact collection stays bounded and
  labels its coverage; expanded memory uses explicitly labelled RSS.
- Conditional Hardware diagnostics: device-owned temperature/fan inventory,
  stable sensor pins, Celsius/Fahrenheit across panels, readable CPU package
  watts, and individual system/peripheral battery health, capacity, cycles,
  and power. A measured stopped fan remains distinct from unavailable input.
- Separate AMD/NVIDIA memory clocks and a metadata-only GPU overview with
  Details actions, including detected cards without telemetry. Live hardware
  reads are shared across monitors and stop with the last relevant viewer.
- Copy buttons for collected local IPv4/IPv6 and MAC values, plus Open actions
  for mounted volumes. A/arrow/Enter navigation keeps shell Tab and staged Esc;
  success, missing tools, inaccessible/unmounted paths, and timeouts have visible
  feedback. Copied bytes use stdin and mount URIs use literal argument lists.
  Known inaccessible volumes have disabled buttons with explanatory tooltips;
  file-manager requests use `uwsm-app` when available.
- Optional graph-plus-text bar with bounded minute trends from shared history;
  text remains the default. Segment switches now have ordering arrows, and
  disabled or absent devices retain their saved positions.
- Optional aligned GPU and mirrored Network/Drives plots, saved independently
  in Panel graphs settings. Overlays remain the default. Each series has a
  named average/peak summary; hour plots label their 10 s mean buckets.
- Labelled `1 min` / `1 hour` controls switch the panel's graphs together,
  retaining uppercase `H`, summary clicks, and the graph wheel. Summaries
  name their series, and missing readings remain excluded.
- Equal tab slots wrap on narrow panels, device choices keep full names in
  tooltips, and the bar switch names its resource. Hardware details adapt to
  narrow widths; memory explains used/composition accounting.

- AMD telemetry follows device/view demand and runtime power state:
  hidden or sleeping cards are not woken for sampling, and changing the GPU
  no longer restarts unrelated collection. Retained readings show their
  age, and hour history omits buckets touched by suppression.

### Changed

- Group all six resource tabs into theme-aware cards with an **Expand details /
  Collapse details** control matching `D`. CPU core activity and Hardware core
  temperatures start collapsed; missing and critical core counts stay visible.
- Refresh the documentation, native screenshots and README artwork for the
  grouped panels. Public captures use synthetic data with a repeatable renderer.
- Prefer a wider, theme-scaled 720-unit panel with graphs and details beside
  processes. Header controls share a row when they fit; narrow screens stack
  the same content without resetting search, selection or disclosures.
- CPU, GPU and Memory show compact overview values; Memory pressure is numeric
  without an empty gauge. Hardware groups sensors by device, uses a core
  temperature grid and keeps battery/power/fan details alongside it. Repeated
  device paths and measurement explanations expand on demand; `D` toggles
  the current tab's visible details without taking over the shell's Tab key.
- Network addresses appear as individual Copy rows in the Interface section,
  replacing the first two addresses previously shown in the hero summary.
- Bar styles reserve fixed slots through 100%, estimated GPU prefixes, and
  compact network rate changes. Vertical trends fit within the strip, with
  complete download/upload rates beneath them. Drives fallback follows its
  saved position, after Memory in the default order, without duplicate cells.
- Graphs show a time axis ending at the last sample's local clock time,
  explicit floor labels, and timestamped hover readings in reserved summary
  space above the plot. Hovering leaves the curves visible and the layout steady.
- Network and Drives share a scale across both series with a minimum 1 KiB/s
  ceiling. At standard style and 408 px graph width, default graph blocks grow
  from 162 to 182 px for CPU/Memory and from 162 to 196 px for two-series
  GPU/Network/Drives. Narrow or larger-text layouts can reserve more readout space.

### Fixed

- Process-list refreshes and scrolling no longer trigger repeated details
  scans. Hardware distinguishes colliding friendly sensor names, separates
  waiting battery readings from unavailable charge, and shows singular or
  equal-temperature core summaries without redundant ranges.
- Hardware accepts converted thermistor temperatures and orders numbered
  channels naturally, with chip order stable across hwmon renumbering.
- CPU-only package polling skips unreadable counters, whose access errors
  remain visible in Hardware. R refreshes access; incomplete package totals
  stay hidden. GPU Details preserves automatic selection, with an explicit
  Select action for changing the shared card. Battery labels default to
  system scope without `scope=Device`, and counts use singular wording.
- Mount paths retain up to 4096 characters, including spaces, backslashes and
  trailing whitespace, replacing the previous 128-character display limit.
- Horizontal bar values stay beside their own labels and trends within fixed
  slots. Only Intel reserves the GPU estimate prefix, and visible vertical
  percentage values share a font size without shrinking AMD/NVIDIA needlessly.
- Compact network rates promote before rounding exceeds their reserved width.
  Typed QML list settings are read correctly during initial object creation.
  The Drives switch can enable an explicit segment when GPU is disabled.
- Unknown graph values remain gaps instead of becoming zero. Incomplete CPU
  stacks are unknown, and hovering a long collection gap shows no old reading.
- Cards without a VRAM percentage show only the busy series. A retained
  percentage measurement keeps the VRAM plot through a failed poll, with
  missing current values shown as `--`.
- Changing stream cadence preserves the existing minute history until its
  samples age out, instead of discarding them to fit the slower point count.
- GPU and disk pins use persistent hardware identities when available,
  with legacy settings and best-effort downgrade selection preserved. `R`
  refreshes GPU inventory as well as drives. Renumbering keeps matching
  history; previous-boot name-only history and in-flight readings from a
  different device are discarded.
- Failed GPU inventory refreshes keep the last successful topology and
  readings while showing the error. Changing a device policy to `auto` or
  integrated graphics to `none` clears the pin without a second CLI command.
- Shell palette and style references are namespaced for Qt 6.12. The
  offscreen renderer and local QML lint gate work with the current Qt tools.
  Captures retain the desktop icon theme when a session socket is available.
- Process helpers stream payloads instead of passing them as command-line
  arguments, so large TCP socket lists no longer fail at the argument-size
  limit. Samples above the 1 MiB envelope limit show an explicit coverage
  error; incomplete socket counters never become a rate baseline.
- A cold Drives process sample shows its measuring state. Settings help uses
  the visible tab count and names Esc for closing settings. The bar reserves
  enough space for 100%, and documentation describes the Drives fallback's
  position after Memory.
- AMD cards that share a PCI device ID with other models are named
  exactly: an RX 9070 XT no longer shows as "Radeon RX 9070", nor an RX
  7900 XTX as "7900 XT". The name comes from libdrm's `amdgpu.ids` by
  device ID and revision; without a match the panel lists every model
  that shares the ID instead of the first one.
  ([#24](https://github.com/BVisagie/omarchy-quadrant/issues/24))
- Process rows resolve app icons and names through launcher executables,
  desktop IDs, startup classes and known aliases, and pick up icons
  installed after an initial miss. Shared launchers no longer hide the main
  app; generic runtimes and `xdg-open` remain unresolved.
- A sampler that stalls after startup or a settings change is restarted by
  the watchdog.

## 1.0.0 — 2026-10-02

A rebuilt system monitor with a shared data store, saved history, and
updated tabs.

### Fixed

- The stream really forks nothing per tick; a killed sampler's FIFO
  directory is swept at the next start and SIGTERM cleans up.
- Per-core usage is keyed by cpu id (offline cores no longer shift the
  grid); physical cores are counted per package.
- DRM engine capacity is honoured; idle residency is read for the selected
  card only; a card change clears everything sampled for the old one; the
  stream's sysfs busy wins over the DRM overlay.
- Settings persist typed through the shell's writer instead of as quoted
  strings; old entries are migrated on first save; `omarchy bar set` takes
  effect at once (no more stale local copies).
- The process list no longer empties for good when `panelIntervalMs` is
  long; per-process CPU is a share of the machine, and memory uses PSS
  where readable, with RSS as a fallback.
- Muted text and graph colours follow the theme on light and dark themes.
- `barPalette: vivid` does what the manifest promised.
- History follows one interface and one disk.

### Added

- One store per shell (service kind): a two-monitor desktop runs one
  sampler, not two.
- One hour of persisted history per graph, with graph breaks for gaps
  beyond the cadence-dependent threshold.
- Per-process GPU rows (DRM fdinfo / NVIDIA compute apps), per-process
  disk I/O for readable processes across devices, and sparklines on CPU,
  Memory, Drives, and attributed Network rows.
- Labelled time graphs with average and peak and a 60 s / 1 h toggle;
  memory framed on its own range; hover readout.
- Network identity (type, link speed, addresses), an interface picker, a
  bits/bytes rate unit; a disk picker with model names; mount usage bars.
- Bar: per-segment click targets and tooltips, right-click btop, wheel
  tab switching, hysteresis on hot colouring, a heat palette.
- Panel: settings view for every manifest key, keyboard cursor over
  process rows, typed IPC with `settings`, `setBarSegment` and `set`.
- Tests: python helpers against fake `/proc` and `/sys`, a stream
  fork-count test, a headless store smoke test, an offscreen tab renderer,
  a qmllint gate.

### Changed

- Requires Omarchy 4.0.3 or later.
- `Model.js` is now `lib/*.mjs`; `process-cpu` and `process-memory` are
  `process-sample`; `Theme.js` is gone.
