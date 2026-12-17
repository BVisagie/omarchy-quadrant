# Process exploration contract and validation

[← Usage](USAGE.md#graphs-and-processes) · [Measurements](METRICS.md)

CPU, Memory, and Drives support a compact top-consumer view and an expanded,
searchable roster. Network and GPU retain their own attribution limits.

## Collection and presentation

| Contract | Behavior |
| --- | --- |
| Ownership | The shared Store owns one process helper and one rate-state file across viewers and modes. |
| Request lifetime | A visible expanded CPU/Memory/Drives view requests full data. Settings, an unsupported tab, Show less, and panel close release that request. The last applicable viewer closing stops scheduled work. An in-flight helper can finish. |
| Cadence | Normal panel cadence plus one bounded cold follow-up around 500 ms. The Store waits at least 400 ms after completion before another helper; the helper independently skips intervals below 400 ms without touching its baseline. |
| Compact source | At most `min(32, max(processCount × 4, 16))` candidates per metric; `processCount` displayed groups. Counts cover those candidates. Naming/PSS work stays limited to candidates. |
| Expanded source | One row for each readable process stat, carrying identity, naming hints, RSS, and nullable CPU/I/O fields. All eligible members are grouped before search and presentation limits. |
| Memory | Compact candidates use readable PSS, RSS otherwise. Expanded mode uses RSS, explicitly labelled; shared pages count per process. Mixed compact groups say PSS/RSS. A change in collected mode or accounting kind starts a new memory sparkline. |
| Identity | PID plus kernel start time. A group retains history, position, or cursor selection only while a member identity survives. A name alone cannot transfer identity. |
| Search | Local normalized group name, desktop display name, and all member PIDs. A PID match identifies the matching members without replacing the group's totals. Search does not sample. |
| Bounds | At most 1 MiB of encoded envelope JSON; an oversized sample is omitted in full and reported as unavailable coverage. Search runs before the 256-group display cap. Counts and a refinement message expose that cap. |
| Rendering | Value/name order in expanded mode, sticky/value/name in compact mode. Samples retain the first visible group and pixel offset when it moves less than one viewport; larger rank changes keep the scroll position. Selection is reconciled without scrolling to it. Filter changes and explicit cursor movement reveal the target. A ListView creates only visible delegates. One Store-owned resolver indexes desktop identities and icon files; icon URLs remain live bindings so an initial miss can recover. |
| Unknown data | Missing/reset/new CPU and I/O intervals stay null. Restricted I/O stays unavailable. Partial group totals show a lower-bound prefix and measured-member count. Sparkline gaps stay gaps. |

Name grouping describes matching process names; it does not establish
application ownership or a process tree. CPU remains a share of all machine
CPUs; I/O remains readable process `read_bytes`/`write_bytes` across all devices.
Unreadable or vanished stats are counted, rather than silently presented as
complete coverage. No names or argument hints are persisted in the counter
cache. If the state lock cannot be opened or acquired, memory/counts still
work; CPU/I/O rates are marked unavailable and shared counters are neither
read nor written unlocked. Existing helper envelopes and timeout handling
are preserved.

Keyboard and pointer behavior is described in [Usage](USAGE.md). Expansion
and queries last for the panel session; closing resets them. Settings and
other tabs suspend requests without changing process settings on disk.

## Inspecting a group

Choose **Show all** on CPU, Memory or Drives, then click a group row or
press Enter on the selected group. From the search field, Down or Enter
selects the first result. Press Enter again to inspect it. Up and Down move
through the members. **Back** or Esc restores the group list, query, sort
and scroll position. The group remains selected while its identity survives
in the displayed results. Press / to return to search or A on Drives to focus
mount actions. Tab still switches shell panels.

The header shows the group subtotal and how many members contributed.
Searching by PID highlights matches and selects the first matching member.
All siblings stay visible. Rows show the PID and short kernel process name,
which can differ from the group's application label. The largest reading
comes first, with ties in ascending PID order and unknown readings last.

- CPU shows each process's share of the whole machine.
- Memory shows RSS, including shared pages in each process.
- Drives shows read and write rates across all devices, ordered by their
  sum. These rates cannot identify which drive a process used.

Each panel inspects one group independently. The Store indexes the expanded
sample once by PID and kernel start time. Opening a group looks up just
its members and starts no helper. Command arguments stay out of member
rows. A reused PID cannot inherit selection. If a member exits, surviving
siblings remain visible. Losing the group, the matching PID identities or
all previously measured coverage returns to results. Changing tabs, opening
settings, choosing **Show less** or closing the panel also exits inspection.
A failed or oversized sample, a compact sample or the last expanded viewer
leaving discards the index.

## Application names and icons

CPU, Memory and Drives groups retain up to eight distinct executable, script
and raw process-name hints from the existing sample, separately from their
friendly label. For each retained hint, matching prefers unambiguous parsed
launcher executables, then desktop IDs, startup classes, display/icon names,
and known application aliases. Shared launcher/icon keys supply no evidence,
allowing the app's own desktop ID to resolve even when a server launcher, game
shortcut or PWA uses the same binary. Conflicting matches from the row's own
hints still stop the lookup, including matches across different metadata
fields. The friendly
label is only a fallback when the retained hints do not resolve an app.
This also handles `brave-origin` launching a process named
`brave`. A family name taken from an entry's own ID or startup class outranks
one taken only from the program it launches, so browser web apps that launch
the browser binary do not hide the browser's icon. Generic runtimes and arbitrary command-line arguments do not identify
an app. Conflicting or truncated evidence uses the generic icon. Group totals,
PID/start identities and selection behavior are unchanged. GPU and Network
continue to use the names available from their attribution helpers.

Matching uses Quickshell's visible application inventory. `NoDisplay` entries
are excluded, so hidden-only utilities retain the generic fallback. This also
prevents hidden URL handlers from claiming the process of the app they launch.
Restoring hidden-only matches would require a separate inventory source.

The resolver refreshes when a process view opens, its desktop inventory
changes, or R is pressed. Overlapping requests are coalesced. Process samples
and visible delegates do not launch scans. The optional shell icon API is used
when available; current Omarchy exposes it only to menu plugins, so Quadrant
keeps its existing manifest kinds and provides its own file index using the
same apps/devices lookup approach. Compatibility Stores and standalone process
lists retain local resolver fallbacks.

`process-icons.py` checks filesystem metadata for at most 512 requested icon
names under user/XDG icon directories and pixmaps. It returns only matching
app/device files, preferring SVG, PNG, then XPM, and creates no persistent state.
Publishing the completed index updates existing images, even when rows and
desktop entries have not changed. This allows a newly installed T3 Code icon
to appear despite a miss in the running Qt theme cache. It does not promise
to reload changed image contents at an unchanged URL after a successful load.
Failed images do retry on refresh, including a file that appears later at the
same absolute path.

## Validation performed

The Node and Python suites cover an 80-process collector, 400-row grouping
and search, mixed PSS/RSS, partial/unavailable metrics, PID reuse, overlapping
helpers, sub-400 ms baseline preservation, and transport limits. The Store
lifecycle fixture uses the real helper and two viewers: exactly one cold
sample, one warm-up, one expanded sample, and one return to compact mode.
Separate cases close the last viewer or inject an earlier valid result and
verify that the follow-up is cancelled. Oversized output preserves prior
readings; a reused member starts a new sparkline. Tests also check stateless
memory collection without a cold retry, failed lock acquisition preserving
the old baseline, and memory-history resets across modes and PSS/RSS/mixed
accounting changes.

Qt Quick Test runs inside Quickshell with the real shell key handler and
process list. It covers printable navigation letters, Space/Enter, staged
Esc, shell Tab, Down/Return/Enter handoff into filtered results, pointer
controls, search beyond the cap, cursor identity,
PID-search reuse while another group member survives, sorting in both modes,
selection after filtering, narrow-width virtualization, and scrolling the
retained target into view after clearing a filter. The UI suite runs with and
without the shell load-patch pragma. Additional regressions keep wheel/
scrollbar position across repeated samples with no cursor, a visible cursor,
an offscreen cursor, and changing value order. Nearby rank changes retain the
visible group and offset; jumps of a viewport or more in either direction
hold the scroll position while explicit navigation still reveals the cursor.
The card suite also refreshes the compact roster 100 times and scrolls an
expanded roster while checking that neither operation rescans detail controls.
The details button still expands and collapses the tab's visible disclosures.
Icon regressions use the actual T3/Brave identity mismatch, ambiguous aliases,
runtime wrappers, and bounded hint propagation. A private late icon install
updates an existing delegate without replacing its row or desktop inventory;
the same test checks optional shell-callback bindings and absence of scans on
process updates. All five resource tabs use the Store's shared resolver.

Member tests exercise two panels inspecting different groups, staged Esc,
mount actions, PID reuse with a surviving sibling, rapid rank changes,
partial and lost I/O visibility, and a 601-member group in a narrow list.
Wheel scrolling and repeated samples keep fewer than 25 delegates alive in
that fixture. The lifecycle test checks that repeated lookups leave the
shared helper launch count unchanged.

To capture a synthetic member view, the renderer opens the first group
matching the optional query. Substitute `cpu` or `disk` for `mem` to change
the metric.

```sh
QUADRANT_RENDER_DOCUMENTATION=1 QUADRANT_RENDER_MEMBERS=1 \
  QUADRANT_RENDER_QUERY=2300 QUADRANT_RENDER_FIT=1 \
  bash tests/render.sh mem /tmp/quadrant-members.png
```

The current screenshot set renders all six resource tabs, settings, expanded
Memory processes, and bar/graph comparisons with synthetic readings. Native
layout checks cover 320/720-unit content widths, larger text, and disclosure
state across resizing. Memory uses numeric readings and a separate composition
card. These checks exercise rendering and focus delivery within a test window;
they do not measure physical compositor focus across monitors or idle power.

## Performance observations

Measurements below were taken on 2026-10-19, on an Intel Core Ultra 9 185H
with roughly 480–500 processes, using the same machine and workload. The
merged baseline is `02b74a9`. Timings are local observations, not portable
budgets for all machines. No extra runtime dependency was installed.

Twelve direct helper collections per mode, with separate temporary runtime
state and a 2 s counter interval, produced:

| Mode | Median collection wall time | Median CPU time | Largest encoded envelope |
| --- | ---: | ---: | ---: |
| Baseline compact, 5 groups | 66.36 ms | 66.19 ms | 9,069 B |
| Current compact, 5 groups | 69.11 ms | 68.93 ms | 9,598 B |
| Current expanded RSS, 483 eligible processes | 13.26 ms | 13.22 ms | 115,043 B |

The preliminary profiling walk over 470 processes measured about 6 ms for
RSS/names and another 66 ms for all readable `smaps_rollup` files (105 PSS
readable). This supported choosing explicit RSS for the expanded view.
Compact collection remains within a 10 ms / 10% local regression allowance;
the expanded walk stays below a 50 ms observation target at this roster size.
The larger expanded envelope remains well below the 1 MiB safety boundary.

A second comparison ran the real Store without panel delegates, using a
1 s stream cadence and 2 s panel cadence. Each case settled for 3 s, then
was observed for 10 s. CPU includes the Store and its descendants; 100%
means one fully occupied CPU. RSS is median Store resident memory.

| Version / viewer state | CPU | Store RSS | Process helper runs | Median helper wall time |
| --- | ---: | ---: | ---: | ---: |
| Baseline / closed | 0.80% | 77.8 MiB | 0 | — |
| Current / closed | 0.80% | 78.0 MiB | 0 | — |
| Baseline / compact | 9.57% | 81.6 MiB | 5 | 87.91 ms |
| Current / compact | 9.47% | 82.0 MiB | 5 | 87.84 ms |
| Current / expanded | 8.57% | 101.6 MiB | 5 | 39.67 ms |
| Baseline / two compact viewers | 9.17% | 81.5 MiB | 5 | 85.54 ms |
| Current / two compact viewers | 9.27% | 82.6 MiB | 5 | 86.81 ms |
| Current / two expanded viewers | 8.57% | 105.7 MiB | 5 | 40.49 ms |

Both versions had at most one live descendant while closed and five during
panel sampling. Steady process samples stayed approximately 2 s apart,
including two viewers; expanded viewers did not add a helper stack. Local
review budgets are +1 CPU percentage point and +5 MiB for compact
operation, with less than 32 MiB extra Store RSS for this expanded roster.
These observations fit those limits. Expanded memory retains a full roster
and short histories; RSS is expected to exceed compact mode. UI tests
separately confirmed fewer than 25 delegates for a 256-row displayed model.
Separate [bar rendering observations](BAR_TRENDS.md#rendering-observations)
cover text and graph styles.

To repeat, use isolated runtime/state directories, the same `/proc` workload,
`processCount=5`, `barIntervalMs=1000`, and `panelIntervalMs=2000`. Compare a
fresh Store from the baseline and current tree; record `/proc` CPU/RSS and
child trees every 100 ms after settling, along with helper start/end times.
For direct collection timings, use `time.perf_counter` / `time.process_time`
around `qproc.sample`, keeping each mode's counter file separate. Run the
standard checks in [Development](DEVELOPMENT.md) before interpreting timings.
