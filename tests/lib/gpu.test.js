"use strict";

// Quadrant Model.js test suite — run with `node --test`.
// Fixtures are captured real tool outputs plus hostile variants.

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const Model = require("../../lib/index.mjs");

function fixture(name) {
  return fs.readFileSync(path.join(__dirname, "..", "fixtures", name), "utf8");
}

// ---------------------------------------------------------- stream parsing

test("parseNvidiaCsv parses multiple GPUs", () => {
  const rows = Model.parseNvidiaCsv(fixture("nvidia.csv"));
  assert.equal(rows.length, 2);
  assert.deepEqual(rows[0], {
    index: 0, name: "NVIDIA GeForce RTX 4070", utilPct: 12,
    memUsedM: 1024, memTotalM: 12282, tempC: 52, powerW: 35.5, clockMhz: 1800
  });
  assert.equal(rows[1].utilPct, 0);
});

test("parseNvidiaCsv maps N/A and [Not Supported] to null", () => {
  const rows = Model.parseNvidiaCsv(fixture("nvidia-na.csv"));
  assert.equal(rows.length, 1);
  assert.equal(rows[0].utilPct, null);
  assert.equal(rows[0].powerW, null);
  assert.equal(rows[0].clockMhz, null);
  assert.equal(rows[0].memUsedM, 1024);
  assert.equal(Model.parseNvidiaCsv("").length, 0);
  assert.equal(Model.parseNvidiaCsv("garbage line").length, 0);
});

test("parseNvidiaCsv rejoins comma-containing GPU names", () => {
  const rows = Model.parseNvidiaCsv(fixture("nvidia-comma.csv"));
  assert.equal(rows.length, 2);
  assert.equal(rows[0].name, "NVIDIA RTX 4070, Laptop GPU");
  assert.equal(rows[0].utilPct, 12);
  assert.equal(rows[0].clockMhz, 1800);
  assert.equal(rows[1].name, "NVIDIA GeForce GT 1030");
  assert.equal(rows[1].utilPct, 0);
});

test("parseKeyValues reads key=value payloads", () => {
  const kv = Model.parseKeyValues("a=1\nb=two words\nBAD-KEY=3\n=4\n");
  assert.equal(kv.a, "1");
  assert.equal(kv.b, "two words");
  assert.equal(kv["BAD-KEY"], undefined);
});

test("normalizeAmdGpu converts sysfs units", () => {
  const g = Model.normalizeAmdGpu(Model.parseKeyValues(fixture("amd-sysfs.txt")));
  assert.equal(g.busy, 34);
  assert.equal(g.vramUsed, 4294967296);
  assert.equal(g.vramTotal, 12884901888);
  assert.equal(g.tempC, 52);
  assert.equal(g.tempJunctionC, 61);
  assert.equal(g.powerW, 85);
  assert.equal(g.clockMhz, 1800);
  assert.equal(g.memBusy, 22);
  assert.deepEqual(g.engines, [
    { id: "comp_1_0_0", busy: 5 },
    { id: "gfx", busy: 40 }
  ]);
});

test("normalizeAmdGpu tolerates missing files", () => {
  const g = Model.normalizeAmdGpu(Model.parseKeyValues("gpu_busy_percent=7\n"));
  assert.equal(g.busy, 7);
  assert.equal(g.vramUsed, null);
  assert.equal(g.tempC, null);
  assert.equal(g.memBusy, null);
  assert.deepEqual(g.engines, []);
});

test("normalizeIntelGpu reports a labeled frequency estimate, never busy", () => {
  const g = Model.normalizeIntelGpu(Model.parseKeyValues(fixture("intel-sysfs.txt")));
  assert.equal(g.busy, null);
  assert.equal(g.freqEstimate, 50);
  assert.equal(g.tempC, 48);
  assert.equal(Model.normalizeIntelGpu(Model.parseKeyValues("")).freqEstimate, null);
});

test("normalizeGpuList validates entries", () => {
  const list = Model.normalizeGpuList({
    gpus: [
      { card: "card0", vendor: "amd", path: "/sys/class/drm/card0/device", boot: true },
      { card: "card1", vendor: "nvidia", path: "/sys/class/drm/card1/device", boot: false },
      { card: "evil", vendor: "amd", path: "/sys/x", boot: false },
      { card: "card2", vendor: "mali", path: "/sys/class/drm/card2/device", boot: false }
    ]
  });
  assert.equal(list.length, 2);
});

test("pickGpu auto prefers the boot card, then card0", () => {
  const gpus = [
    { card: "card1", vendor: "nvidia", path: "/sys/1", boot: false },
    { card: "card0", vendor: "amd", path: "/sys/0", boot: true }
  ];
  assert.equal(Model.pickGpu(gpus, "auto").card, "card0");
  assert.equal(Model.pickGpu(gpus, "card1").card, "card1");
  assert.equal(Model.pickGpu(gpus, "card9"), null);
  assert.equal(Model.pickGpu([], "auto"), null);
  const noBoot = [
    { card: "card1", vendor: "amd", path: "/sys/1", boot: false },
    { card: "card0", vendor: "intel", path: "/sys/0", boot: false }
  ];
  assert.equal(Model.pickGpu(noBoot, "auto").card, "card0");
});

test("classifyGpuRole uses positive evidence and conservative defaults", () => {
  assert.equal(Model.classifyGpuRole({ card: "card1", vendor: "intel", slot: "0000:00:02.0" }, "auto"), "integrated");
  assert.equal(Model.classifyGpuRole({ card: "card0", vendor: "intel", slot: "0000:01:00.0" }, "auto"), "discrete");
  assert.equal(Model.classifyGpuRole({ card: "card0", vendor: "nvidia", slot: "0000:01:00.0" }, "auto"), "discrete");
  assert.equal(Model.classifyGpuRole({ card: "card0", vendor: "amd" }, "auto", "Navi 31 [Radeon RX 7900 XTX]"), "discrete");
  assert.equal(Model.classifyGpuRole({ card: "card0", vendor: "amd" }, "auto", "Phoenix3 [Radeon 780M]"), "integrated");
  assert.equal(Model.classifyGpuRole({ card: "card0", vendor: "amd" }, "auto", ""), "discrete");
  assert.equal(Model.classifyGpuRole({ card: "card1", vendor: "intel", slot: "0000:00:02.0" }, "none"), "discrete");
  assert.equal(Model.classifyGpuRole({ card: "card0", vendor: "amd" }, "card0", "Navi 31"), "integrated");
  assert.equal(Model.classifyGpuRole({ card: "card1", vendor: "amd" }, "card0", "Phoenix"), "discrete");
});

test("reconcileGpuTopology waits for names and never infers siblings as iGPU", () => {
  const intelIgpu = {
    card: "card1", vendor: "intel", path: "/sys/class/drm/card1/device",
    boot: true, slot: "0000:00:02.0"
  };
  const nvidia = {
    card: "card0", vendor: "nvidia", path: "/sys/class/drm/card0/device",
    boot: false, slot: "0000:01:00.0"
  };
  const hybrid = Model.reconcileGpuTopology([intelIgpu, nvidia], null, "auto");
  assert.equal(hybrid.integratedGpu.card, "card1");
  assert.equal(hybrid.discreteGpus.length, 1);
  assert.equal(hybrid.discreteGpus[0].card, "card0");
  assert.equal(Model.pickGpu(hybrid.discreteGpus, "auto").card, "card0");
  assert.match(Model.gpuDevicePinMessage(hybrid.gpus, "card1"), /integrated/);
  assert.equal(Model.gpuDevicePinMessage(hybrid.gpus, "auto"), "");

  const twoDgpu = Model.reconcileGpuTopology([
    { card: "card0", vendor: "amd", path: "/sys/a", boot: true, slot: "0000:03:00.0" },
    { card: "card1", vendor: "nvidia", path: "/sys/n", boot: false, slot: "0000:01:00.0" }
  ], {
    gpusByCard: {
      card0: { name: "Navi 31 [Radeon RX 7900 XTX]" },
      card1: { name: "GeForce RTX 4090" }
    }
  }, "auto");
  assert.equal(twoDgpu.integratedGpu, null);
  assert.equal(twoDgpu.discreteGpus.length, 2);

  const amdFirst = Model.reconcileGpuTopology([
    { card: "card0", vendor: "amd", path: "/sys/a", boot: true }
  ], null, "auto");
  assert.equal(amdFirst.integratedGpu, null);
  const amdNamed = Model.reconcileGpuTopology([
    { card: "card0", vendor: "amd", path: "/sys/a", boot: true }
  ], { gpusByCard: { card0: { name: "Phoenix [Radeon Graphics]" } } }, "auto");
  assert.equal(amdNamed.integratedGpu.card, "card0");

  const empty = Model.reconcileGpuTopology([], null, "auto");
  assert.equal(empty.integratedGpu, null);
  assert.equal(empty.discreteGpus.length, 0);
});

test("gpuIdentityEqual ignores object identity and extra fields", () => {
  const a = Model.normalizeGpuListEntry({ card: "card1", vendor: "intel", path: "/sys/class/drm/card1/device", boot: true, slot: "0000:00:02.0", pciId: "8086:1234" });
  const b = { ...a, name: "UHD Graphics" };
  assert.equal(Model.gpuIdentityEqual(a, b), true);
  assert.equal(Model.gpuIdentityEqual(a, a), true);
  assert.equal(Model.gpuIdentityEqual(null, null), true);
  assert.equal(Model.gpuIdentityEqual(a, null), false);
  assert.equal(Model.gpuIdentityEqual(null, a), false);
  assert.equal(Model.gpuIdentityEqual(a, { card: "card0", vendor: "intel", path: a.path }), false);
  assert.equal(Model.gpuIdentityEqual(a, { card: a.card, vendor: "amd", path: a.path }), false);
  assert.equal(Model.gpuIdentityEqual(a, { card: a.card, vendor: a.vendor, path: "/sys/other" }), false);
  const rebuilt = Model.reconcileGpuTopology([a], {
    gpusByCard: { card1: { name: "Intel UHD Graphics", slot: "0000:00:02.0", pciId: "8086:1234" } }
  }, "auto").integratedGpu;
  assert.equal(Model.gpuIdentityEqual(a, rebuilt), true);
});

test("GPU control stays stable across same-card topology rebuilds", () => {
  const raw = { card: "card1", vendor: "amd", path: "/sys/class/drm/card1/device", boot: true };
  const first = Model.pickGpu(
    Model.reconcileGpuTopology([raw], null, "auto").discreteGpus, "auto");
  const rebuilt = Model.pickGpu(
    Model.reconcileGpuTopology([raw], {
      gpusByCard: { card1: { name: "Radeon RX 7900 XT" } }
    }, "auto").discreteGpus, "auto");
  assert.ok(first);
  assert.ok(rebuilt);
  assert.notEqual(first, rebuilt);
  assert.equal(Model.gpuControlSignature(first, null, true, false), Model.gpuControlSignature(rebuilt, null, true, false));
});

test("GPU control changes for new paths and vendors and excludes NVIDIA telemetry", () => {
  const amd = { vendor: "amd", path: "/sys/class/drm/card0/device" };
  assert.notEqual(Model.gpuControlSignature(amd, null, true, false),
    Model.gpuControlSignature({ ...amd, path: "/sys/class/drm/card1/device" }, null, true, false));
  assert.notEqual(Model.gpuControlSignature(amd, null, true, false),
    Model.gpuControlSignature({ ...amd, vendor: "intel" }, null, true, false));
  assert.equal(Model.gpuControlText(1, 100, { ...amd, vendor: "nvidia" }, null, true, false),
    "1\t1\t100\t0\t-\t-\t0\t-\t-\t0\t0\n");
});

test("normalizeGpuList keeps slot and pci identity", () => {
  const list = Model.normalizeGpuList({
    gpus: [{
      card: "card1", vendor: "intel", path: "/sys/class/drm/card1/device",
      boot: true, slot: "0000:00:02.0", pciClass: "0x030000",
      pciId: "8086:7d55", driver: "i915"
    }]
  });
  assert.equal(list.length, 1);
  assert.equal(list[0].slot, "0000:00:02.0");
  assert.equal(list[0].pciId, "8086:7d55");
  assert.equal(list[0].driver, "i915");
  assert.equal(list[0].pciClass, "0x030000");
});

test("cleanGpuName prefers the marketing name inside brackets", () => {
  // A shared PCI ID lists every SKU; choosing one would be a guess.
  assert.equal(Model.cleanGpuName("Navi 31 [Radeon RX 7900 XT/7900 XTX/7900 GRE/7900M]"), "Radeon RX 7900 XT/7900 XTX/7900 GRE/7900M");
  assert.equal(Model.cleanGpuName("Navi 48 [Radeon RX 9070/9070 XT/9070 GRE] (rev c0)"), "Radeon RX 9070/9070 XT/9070 GRE");
  assert.equal(Model.cleanGpuName("Navi 31 [Radeon RX 7900 XTX]"), "Radeon RX 7900 XTX");
  assert.equal(Model.cleanGpuName("AD102 [GeForce RTX 4090]"), "GeForce RTX 4090");
  assert.equal(Model.cleanGpuName("Raptor Lake-P [Iris Xe Graphics]"), "Iris Xe Graphics");
  assert.equal(Model.cleanGpuName("Meteor Lake-P [Intel Arc Graphics]"), "Intel Arc Graphics");
  assert.equal(Model.cleanGpuName("NVIDIA GeForce RTX 4070"), "NVIDIA GeForce RTX 4070");
  assert.equal(Model.cleanGpuName("Intel Corporation Ice Lake-LP GT2 [Iris Plus Graphics G1]"), "Iris Plus Graphics G1");
  assert.equal(Model.cleanGpuName(""), "");
});

const AMDGPU_IDS = [
  "# List of AMDGPU IDs",
  "#",
  "1.0.0",
  "7550,\tC0,\tAMD Radeon RX 9070 XT",
  "7550,\tC2,\tAMD Radeon RX 9070 GRE",
  "7550,\tC3,\tAMD Radeon RX 9070",
  "7481,   C7,     AMD Steam Machine",
  "15BF,\tC1,\tAMD Radeon(TM) 780M Graphics",
  ""
].join("\n");

test("parseAmdgpuIds keys product names by device and revision", () => {
  const ids = Model.parseAmdgpuIds(AMDGPU_IDS);
  assert.equal(ids["7550:c0"], "AMD Radeon RX 9070 XT");
  assert.equal(ids["7550:c2"], "AMD Radeon RX 9070 GRE");
  assert.equal(ids["7550:c3"], "AMD Radeon RX 9070");
  assert.equal(ids["7481:c7"], "AMD Steam Machine", "space-separated rows parse too");
  assert.equal(Object.keys(ids).length, 5);
  assert.deepEqual(Model.parseAmdgpuIds(""), {});
  assert.deepEqual(Model.parseAmdgpuIds(null), {});
});

test("parseAmdgpuIds keeps the first row of a repeated key, like libdrm", () => {
  const ids = Model.parseAmdgpuIds([
    "15D8,\tDB,\tAMD Radeon Vega 3 Graphics",
    "743F,\tC3,\tAMD Radeon RX 6500",
    "15D8,\tdb,\tAMD Radeon Vega 8 Graphics",
    "743F,\tC3,\tAMD Radeon RX 6500M",
    "6808,\t00,\t<bad>",
    "6808,\t00,\tATI FirePro V (FireGL V) Graphics Adapter"
  ].join("\n"));
  assert.equal(ids["15d8:db"], "AMD Radeon Vega 3 Graphics");
  assert.equal(ids["743f:c3"], "AMD Radeon RX 6500");
  assert.equal(ids["6808:00"], "ATI FirePro V (FireGL V) Graphics Adapter", "first valid row");
  assert.equal(Object.keys(ids).length, 3);
  // Duplicates do not use up the row cap.
  assert.equal(Object.keys(Model.parseAmdgpuIds([
    "743F,\tC3,\tAMD Radeon RX 6500",
    "743F,\tC3,\tAMD Radeon RX 6500M",
    "743F,\tC1,\tAMD Radeon RX 6500 XT"
  ].join("\n"), 2)).length, 2);
});

test("parseAmdgpuIds drops malformed and hostile rows", () => {
  const ids = Model.parseAmdgpuIds([
    "7550,\tC0,\t<b>Radeon</b>",
    "7550,\tC2,\tAMD Radeon $(id)",
    "755,\tC0,\tAMD Radeon short id",
    "7550,\tC,\tAMD Radeon short rev",
    "7550 C3 AMD Radeon no commas",
    "7550,\tC3,\t   ",
    "7550,\tC4,\tAMD Radeon " + "X".repeat(200)
  ].join("\n"));
  assert.deepEqual(Object.keys(ids), ["7550:c4"]);
  assert.equal(ids["7550:c4"].length, 64, "names are clipped");
  const capped = Model.parseAmdgpuIds(AMDGPU_IDS, 2);
  assert.equal(Object.keys(capped).length, 2);
});

test("parseSystemGpus names shared-PCI-ID AMD SKUs by revision", () => {
  const ids = Model.parseAmdgpuIds(AMDGPU_IDS);
  const lspci = { "0000:03:00.0": { device: "Navi 48 [Radeon RX 9070/9070 XT/9070 GRE]" } };
  const card = (revision) => Model.parseSystemGpus([{
    card: "card0", vendor: "amd", slot: "0000:03:00.0", driver: "amdgpu", pciId: "1002:7550", revision: revision
  }], lspci, ids)[0];
  assert.equal(Model.gpuDisplayName(card("c0")), "Radeon RX 9070 XT");
  assert.equal(Model.gpuDisplayName(card("C2")), "Radeon RX 9070 GRE");
  assert.equal(Model.gpuDisplayName(card("c3")), "Radeon RX 9070");
  assert.equal(card("c0").revision, "c0");
  // Unknown revision, no revision, or no table: the lspci list, unguessed.
  assert.equal(card("c9").marketingName, "");
  assert.equal(Model.gpuDisplayName(card("c9")), "Radeon RX 9070/9070 XT/9070 GRE");
  assert.equal(Model.gpuDisplayName(card("")), "Radeon RX 9070/9070 XT/9070 GRE");
  assert.equal(card("0xc0").revision, "", "revision must be two hex digits");
  const noTable = Model.parseSystemGpus([{
    card: "card0", vendor: "amd", slot: "0000:03:00.0", pciId: "1002:7550", revision: "c0"
  }], lspci)[0];
  assert.equal(Model.gpuDisplayName(noTable), "Radeon RX 9070/9070 XT/9070 GRE");
  // The table is AMD's: another vendor with a colliding device ID is ignored.
  const other = Model.parseSystemGpus([{
    card: "card1", vendor: "intel", slot: "0000:00:02.0", pciId: "8086:7550", revision: "c0"
  }], {}, ids)[0];
  assert.equal(other.marketingName, "");
});

test("gpuDisplayName tidies amdgpu.ids names and falls back to lspci", () => {
  assert.equal(Model.gpuDisplayName({ marketingName: "AMD Radeon(TM) 780M Graphics", name: "Phoenix1" }), "Radeon 780M Graphics");
  assert.equal(Model.gpuDisplayName({ marketingName: "ATI FirePro W5000" }), "ATI FirePro W5000");
  assert.equal(Model.gpuDisplayName({ marketingName: "", name: "AD102 [GeForce RTX 4090]" }), "GeForce RTX 4090");
  assert.equal(Model.gpuDisplayName({ name: "" }), "");
  assert.equal(Model.gpuDisplayName(null), "");
});

test("reconcileGpuTopology carries the marketing name for panel titles", () => {
  const topo = Model.reconcileGpuTopology([{
    card: "card0", vendor: "amd", path: "/sys/class/drm/card0/device", boot: true,
    slot: "0000:03:00.0", pciClass: "0x030000", pciId: "1002:7550", driver: "amdgpu"
  }], { gpusByCard: { card0: { slot: "0000:03:00.0", pciId: "1002:7550", name: "Navi 48 [Radeon RX 9070/9070 XT/9070 GRE]", marketingName: "AMD Radeon RX 9070 XT" } } }, "auto");
  assert.equal(topo.discreteGpus.length, 1);
  assert.equal(Model.gpuDisplayName(topo.discreteGpus[0]), "Radeon RX 9070 XT");
});

test("gpuVramPct understands stream, DRM and nvidia shapes", () => {
  assert.equal(Model.gpuVramPct({ vramUsed: 2, vramTotal: 8 }), 25);
  assert.equal(Model.gpuVramPct({ memUsedM: 512, memTotalM: 2048 }), 25);
  assert.equal(Model.gpuVramPct({ vramUsed: 2, vramTotal: 0 }), null);
  assert.equal(Model.gpuVramPct({ busy: 3 }), null);
  assert.equal(Model.gpuVramPct(null), null);
});

test("parseNvidiaApps reads pid, memory and comm rows", () => {
  const rows = Model.parseNvidiaApps("1234\t512\tblender\n77\tx\tbad\n\n9\t0\t\n");
  assert.deepEqual(rows, [{ pid: 1234, memUsedM: 512, comm: "blender" }, { pid: 9, memUsedM: 0, comm: "" }]);
  assert.deepEqual(Model.parseNvidiaApps(""), []);
  assert.deepEqual(Model.parseNvidiaApps(null), []);
});

test("rankGpuRows ranks by busy then memory before applying the limit", () => {
  // NVIDIA rows carry no busy figure: the biggest memory user must survive a limit of 1.
  const rows = Model.rankGpuRows([
    { pid: 100, comm: "small", value: 0, vram: 1 * 1024 * 1024 },
    { pid: 999, comm: "blender", value: 0, vram: 8000 * 1024 * 1024 }
  ], 1);
  assert.deepEqual(rows.map((r) => r.pid), [999]);
  // Same app collapses before ranking; busy beats memory.
  const drm = Model.rankGpuRows([
    { pid: 10, comm: "Hyprland", value: 3, vram: 10 },
    { pid: 11, comm: "Hyprland", value: 2, vram: 10 },
    { pid: 20, comm: "game", value: 4, vram: 999 },
    { pid: 30, comm: "idle", value: 0, vram: 5000 }
  ], 2);
  assert.deepEqual(drm.map((r) => [r.comm, r.value, r.vram]), [["Hyprland", 5, 20], ["game", 4, 999]]);
  assert.deepEqual(Model.rankGpuRows(null, 3), []);
});

test("NVIDIA receipts distinguish a vendor attempt from a metadata-only check", () => {
  const valid = { ok: true, vendor: "nvidia", state: "fresh", monoMs: 12000, quietMs: 11000, nextMs: 23000 };
  assert.equal(Model.nvidiaReceipt(valid), valid);
  const check = { ...valid, state: "cooldown", quietMs: 0, nextMs: 0 };
  assert.equal(Model.nvidiaReceipt(check), check);
  for (const patch of [{ monoMs: NaN }, { nextMs: 0 }, { quietMs: 60001 }, { quietMs: -1 }, { nextMs: 23001 },
                        { vendor: "amd" }, { state: "cooldown" }, { monoMs: "12000" }])
    assert.equal(Model.nvidiaReceipt({ ...valid, ...patch }), null);
});

test("NVIDIA held and live labels age from the acquisition and distinguish peer suppression", () => {
  const reading = { acquiredMs: 1000, utilPct: 0, powerW: 0 };
  const label = (state, pm = "active") => Model.nvidiaReadingLabel(state, pm, reading, 11000);
  assert.equal(label("fresh"), "Live · last read 10s ago");
  assert.match(label("fresh", "unavailable"), /runtime PM unavailable/);
  assert.match(label("blocked"), /another NVIDIA GPU/);
  for (const state of ["sleeping", "transitioning", "waiting", "stale", "failed", "timeout", "held", "invalid"])
    assert.match(label(state), /last 0%, 0.0 W · last read 10s ago/);
});
