"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const Model = require("../../lib/index.mjs");
const Released = require("../fixtures/settings-v1.mjs");
const sensorId = "hwmon:" + "a".repeat(64);
function sample(time, energy, extra = {}) {
  return { ok: true, mode: "sample", monotonicS: time, sensors: [], batteries: [],
    packages: [{ id: "package-0", label: "Package 0", source: "intel-rapl:0", energyUj: energy,
      maxEnergyUj: 100000000000, monotonicS: time, readable: true, status: "", ...extra }] };
}

test("sensor groups keep device identities, kinds, order and sparse core labels", () => {
  const sensors = [
    { id: "package", kind: "temperature", driver: "coretemp", owner: "devices/cpu0", label: "Package id 0" },
    { id: "core20", kind: "temperature", driver: "coretemp", owner: "devices/cpu0", label: "Core 20" },
    { id: "other", kind: "temperature", driver: "coretemp", owner: "devices/cpu1", label: "Package id 0" },
    { id: "fan", kind: "fan", driver: "coretemp", owner: "devices/cpu0", label: "fan1" },
    { id: "unusual", kind: "temperature", driver: "__proto__", owner: "devices/board", label: "<b>temp1</b>" }
  ];
  const before = structuredClone(sensors);
  const groups = Model.hardwareSensorGroups(sensors);
  assert.equal(groups.length, 4);
  assert.deepEqual(groups[0].sensors.map(s => s.id), ["package", "core20"]);
  assert.equal(groups[0].sensors[1].label, "Core 20");
  assert.notEqual(groups[0].key, groups[1].key);
  assert.notEqual(groups[0].key, groups[2].key);
  assert.equal(groups[0].title, "coretemp · cpu0");
  assert.equal(groups[1].title, "coretemp · cpu1");
  assert.equal(groups[3].sensors[0].label, "<b>temp1</b>");
  assert.deepEqual(sensors, before);
  assert.deepEqual(Model.hardwareSensorGroups(null), []);
  const drives = Model.hardwareSensorGroups(["0000:01:00.0", "0000:02:00.0"].map((slot, i) => ({
    id: String(i), kind: "temperature", driver: "nvme", owner: `devices/pci/${slot}/nvme/controller`, label: "Composite"
  })));
  assert.equal(drives[0].title, "nvme · 0000:01:00.0/nvme/controller");
  assert.equal(drives[1].title, "nvme · 0000:02:00.0/nvme/controller");
});

test("sensor titles distinguish owners without counting kinds as extra devices", () => {
  for (const driver of ["nct6799", "__proto__"]) {
    const sensors = ["temperature", "fan"].map((kind, i) => ({
      id: String(i), kind, driver, owner: "devices/platform/nct6775.656", label: kind
    }));
    assert.deepEqual(Model.hardwareSensorGroups(sensors).map(g => g.title), [driver, driver]);
    sensors.push({ ...sensors[0], id: "2", owner: "devices/platform/nct6775.657" });
    assert.deepEqual(Model.hardwareSensorGroups(sensors).map(g => g.title), [
      `${driver} · nct6775.656`, `${driver} · nct6775.656`, `${driver} · nct6775.657`
    ]);
  }
});

test("friendly sensor names preserve device identity and only classify recognized CPU drivers", () => {
  const drivers = ["acpitz", "coretemp", "k10temp", "nvme", "nvme", "iwlwifi_1", "unknown_cpu"];
  const groups = Model.hardwareSensorGroups(drivers.map((driver, i) => ({
    id: String(i), driver, owner: `devices/owner${i}`, kind: "temperature", label: "temp1"
  })));
  assert.deepEqual(groups.filter(g => g.processor).map(g => g.driver), ["coretemp", "k10temp"]);
  assert.deepEqual(groups.map(g => g.displayTitle), [
    "ACPI thermal zone", "coretemp", "k10temp", "NVMe · owner3", "NVMe · owner4", "Wireless", "unknown_cpu"
  ]);
  assert.deepEqual(groups.map(g => g.sensors[0].id), drivers.map((_, i) => String(i)));
});

test("friendly sensor names distinguish different drivers in the same family", () => {
  const sensors = [
    { id: "one", driver: "iwlwifi_1", owner: "devices/first", kind: "temperature" },
    { id: "two", driver: "iwlwifi_2", owner: "devices/second", kind: "temperature" },
    { id: "three", driver: "iwlwifi_2", owner: "devices/third", kind: "temperature" },
    { id: "fan", driver: "iwlwifi_2", owner: "devices/second", kind: "fan" }
  ];
  const before = structuredClone(sensors);
  const groups = Model.hardwareSensorGroups(sensors);
  assert.deepEqual(groups.map(g => g.displayTitle), [
    "Wireless · iwlwifi_1", "Wireless · iwlwifi_2 · second",
    "Wireless · iwlwifi_2 · third", "Wireless · iwlwifi_2 · second"
  ]);
  assert.deepEqual(groups.map(g => g.title), [
    "iwlwifi_1", "iwlwifi_2 · second", "iwlwifi_2 · third", "iwlwifi_2 · second"
  ]);
  assert.deepEqual(groups.map(g => g.sensors[0].id), sensors.map(s => s.id));
  assert.deepEqual(sensors, before);
});

test("collapsed core summaries preserve missing and critical readings without inventing thresholds", () => {
  const sensors = ["zero", "cold", "critical", "no-threshold", "missing", "waiting"].map(id => ({ id }));
  const readings = {
    zero: { value: 0, criticalC: 100 }, cold: { value: -5, criticalC: 100 },
    critical: { value: 100, criticalC: 100 }, "no-threshold": { value: 105, criticalC: null },
    missing: { value: null, status: "Permission denied" }
  };
  assert.deepEqual(Model.coreTemperatureSummary(sensors, readings), {
    count: 6, available: 4, missing: 2, critical: 1, min: -5, max: 105
  });
  assert.deepEqual(Model.coreTemperatureSummary(sensors, {}), {
    count: 6, available: 0, missing: 6, critical: 0, min: null, max: null
  });
  assert.deepEqual(Model.coreTemperatureSummary([], {}), {
    count: 0, available: 0, missing: 0, critical: 0, min: null, max: null
  });
});

test("temperature conversion only changes display, including zero and negative values", () => {
  assert.equal(Model.formatTemp(0), "0°C");
  assert.equal(Model.formatTemp(0, "fahrenheit"), "32°F");
  assert.equal(Model.formatTemp(-40, "fahrenheit"), "-40°F");
  assert.equal(Model.formatTemp(100, "fahrenheit"), "212°F");
  assert.equal(Model.formatTemp(null, "fahrenheit"), "--");
  const reading = { value: 90, criticalC: 100 };
  const before = structuredClone(reading);
  assert.equal(Model.sensorValue({ kind: "temperature" }, reading, "fahrenheit"), "194°F");
  assert.deepEqual(reading, before);
  assert.equal(Model.sensorValue({ kind: "fan" }, { value: 0 }), "0 RPM · stopped");
  assert.equal(Model.sensorValue({ kind: "fan" }, { value: null }), "--");
});

test("hardware settings normalize, persist, reset and survive an older writer", () => {
  assert.equal(Model.readSettings({ temperatureUnit: '"FAHRENHEIT"', sensorId }).temperatureUnit, "fahrenheit");
  assert.equal(Model.readSettings({ sensorId }).sensorId, sensorId);
  for (const value of [null, "hwmon2", "../temp1_input", "hwmon:" + "z".repeat(64)])
    assert.equal(Model.readSettings({ sensorId: value }).sensorId, "");
  assert.equal(Model.readSettings({ temperatureUnit: "kelvin" }).temperatureUnit, "celsius");
  const saved = Model.settingsPatch({ unknownFutureKey: 7 }, { temperatureUnit: "fahrenheit", sensorId });
  const downgraded = Released.settingsPatch(saved, { processCount: 8 });
  assert.equal(downgraded.temperatureUnit, "fahrenheit");
  assert.equal(downgraded.sensorId, sensorId);
  assert.equal(Model.settingsPatch(saved, { temperatureUnit: "celsius", sensorId: "" }).sensorId, undefined);
});

test("inventory identities exclude changing readings, statuses and sample times", () => {
  const raw = sample(10, 1000000000);
  raw.sensors = [{ id: sensorId, kind: "temperature", driver: "coretemp", owner: "devices/platform/cpu.0", channel: "temp1", label: "Package", value: 50, status: "" }];
  const first = Model.parseHardware(raw);
  raw.sensors[0].value = null; raw.sensors[0].status = "Permission denied";
  raw.packages[0].energyUj += 123;
  const second = Model.parseHardware(raw);
  assert.deepEqual(Model.hardwareInventory(first), Model.hardwareInventory(second));
  assert.equal(Model.sensorOptions(Model.hardwareInventory(first))[1].value, sensorId);
  assert.equal(Model.hardwareValues(second.sensors)[sensorId].value, null);
  assert.equal(Model.hardwareInventory(null), null);
});

test("malformed hardware numbers stay unavailable and caps are visible", () => {
  const raw = sample(1, true);
  raw.sensors = [{ id: sensorId, kind: "fan", value: false }];
  let parsed = Model.parseHardware(raw);
  assert.equal(parsed.packages[0].energyUj, null);
  assert.equal(parsed.sensors[0].value, null);
  for (const energy of ["12 uJ", 1.5, 1e20, -1, 100000000000]) {
    parsed = Model.parseHardware(sample(1, energy));
    assert.equal(parsed.packages[0].energyUj, null);
  }
  assert.equal(Model.parseHardware({ ok: true }), null);
  raw.sensors = Array.from({ length: 129 }, (_, i) => ({ id: "hwmon:" + i.toString(16).padStart(64, "0"), kind: "fan", value: 0 }));
  parsed = Model.parseHardware(raw);
  assert.equal(parsed.sensors.length, 128); assert.equal(parsed.truncated, true);
});

test("package watts use elapsed counter time and preserve a measured zero", () => {
  const old = Model.parseHardware(sample(10, 1000000000));
  const current = Model.parseHardware(sample(12, 1080000000));
  current.monotonicS = 40; // unrelated slow sensor reads cannot bias watts
  assert.equal(Model.packagePower(old, current)[0].watts, 40);
  assert.equal(Model.packagePower(old, old)[0].watts, null);
  assert.equal(Model.packagePower(null, current)[0].watts, null);
  assert.equal(Model.packagePower(old, Model.parseHardware(sample(12, 1000000000)))[0].watts, 0);
});

test("package access is explicit inventory metadata, not a measured value", () => {
  for (const value of [undefined, false, "true", 1, true]) {
    const parsed = Model.parseHardware(sample(1, null, { readable: value }));
    assert.equal(parsed.packages[0].readable, value === true);
    assert.equal(Model.hardwareInventory(parsed).packages[0].readable, value === true);
  }
});

test("package wrap is conservative and resets, gaps, source changes and spikes are unknown", () => {
  const before = Model.parseHardware(sample(10, 99800000000));
  assert.equal(Model.packagePower(before, Model.parseHardware(sample(12, 100000000)))[0].watts, 150);
  const old = Model.parseHardware(sample(10, 1000000000));
  const rejected = [sample(12, 500000000), sample(10, 1080000000), sample(9, 1080000000),
    sample(12, 1080000000, { source: "intel-rapl-mmio:0" }),
    sample(12, 1080000000, { maxEnergyUj: 200000000000 }),
    sample(70, 1080000000), sample(10.1, 20000000000)];
  for (const raw of rejected) assert.equal(Model.packagePower(old, Model.parseHardware(raw))[0].watts, null);
  assert.equal(Model.packagePower(old, Model.parseHardware(sample(20, 1080000000)), 5)[0].watts, null);
  const denied = Model.parseHardware(sample(12, null, { status: "Permission denied" }));
  assert.equal(Model.packagePower(old, denied)[0].status, "Permission denied");
  assert.equal(Model.totalPackageWatts([{ watts: 20 }, { watts: null }]), null);
  assert.equal(Model.totalPackageWatts([{ watts: 20 }, { watts: 30 }]), 50);
  assert.equal(Model.totalPackageWatts([]), null);
});

test("battery formatting keeps Wh and Ah distinct, including real zero power", () => {
  assert.equal(Model.batteryCapacity({ fullWh: 50, designWh: 60 }), "50.0 Wh");
  assert.equal(Model.batteryCapacity({ fullWh: 50, designWh: 60 }, true), "60.0 Wh");
  assert.equal(Model.batteryCapacity({ fullWh: null, fullAh: 3, designAh: 4 }), "3.0 Ah");
  assert.equal(Model.batteryCapacity({ healthBasis: "charge", fullWh: 50, fullAh: 3, designAh: 4 }, true), "4.0 Ah");
  assert.equal(Model.batteryCapacity(null), "--");
  assert.equal(Model.batteryPower({ powerW: 0, powerEstimated: false }), "0.0 W");
  assert.equal(Model.batteryPower({ powerW: null, powerEstimated: false }), "--");
  assert.equal(Model.batteryPower({ powerW: 12, powerEstimated: true }), "12 W · estimated");
});

test("conditional navigation and GPU overview retain identities without live telemetry", () => {
  assert.deepEqual(Model.panelTabs(false, false), ["cpu", "mem", "disk", "net"]);
  assert.equal(Model.panelTabs(true, true).length, 6);
  const integrated = { card: "card0", vendor: "intel", deviceId: "0000:00:02.0", name: "Integrated" };
  const dedicated = { card: "card2", vendor: "amd", deviceId: "0000:03:00.0", name: "Dedicated" };
  const entries = Model.gpuOverviewEntries([integrated, dedicated], [integrated], dedicated, integrated);
  assert.deepEqual(entries.map(entry => entry.integrated), [true, false]);
  assert.equal(entries[1].target, dedicated.deviceId);
  assert.ok(entries[0].label.includes("integrated"));
  assert.deepEqual(entries.map(entry => entry.actionText), ["Details", "Details"]);
  const alternate = { ...dedicated, card: "card3", deviceId: "0000:04:00.0" };
  const choices = Model.gpuOverviewEntries([integrated, dedicated, alternate], [integrated], dedicated, integrated);
  assert.deepEqual(choices.map(entry => entry.actionText), ["Details", "Details", "Select"]);
  assert.equal(choices[2].target, alternate.deviceId);
  assert.deepEqual(choices[2].gpu, alternate);
  assert.deepEqual(Model.gpuOverviewEntries([integrated], [integrated]), []);
  const raw = { card: "card2", vendor: "amd", path: "/sys/class/drm/card2/device", slot: "0000:03:00.0", telemetryAvailable: false };
  const inventory = Model.normalizeGpuInventory({ gpus: [], inventory: [raw] });
  assert.equal(inventory[0].telemetryAvailable, false);
  const topology = Model.reconcileGpuTopology(inventory, {}, "auto", "");
  assert.equal(topology.gpus[0].telemetryAvailable, false);
  assert.ok(Model.gpuOverviewEntries(topology.gpus, [])[0].unavailableReason.includes("unavailable"));
  assert.equal(Model.normalizeGpuInventory({ gpus: [raw] })[0].telemetryAvailable, false);
  assert.equal(Model.normalizeGpuInventory({ gpus: [{ ...raw, telemetryAvailable: undefined }] })[0].telemetryAvailable, true);
  assert.deepEqual(Model.normalizeGpuInventory({}), []);
});

test("GPU memory clocks have a distinct source and never derive from core clocks", () => {
  let live = Model.normalizeAmdGpu({ sclk_mhz: "2000" });
  assert.equal(live.memoryClockMhz, null); assert.equal(live.memoryClockSource, "");
  live = Model.normalizeAmdGpu({ sclk_mhz: "2000", mclk_mhz: "1000", mclk_source: "pp_dpm_mclk" });
  assert.equal(live.memoryClockMhz, 1000); assert.equal(live.memoryClockSource, "pp_dpm_mclk");
  const rows = Model.parseNvidiaCsv("0, NVIDIA Model, Laptop, 12, 1024, 8192, 50, 35, 1800, 7001\n", 8, true);
  assert.equal(rows[0].name, "NVIDIA Model, Laptop");
  assert.equal(rows[0].clockMhz, 1800); assert.equal(rows[0].memoryClockMhz, 7001);
  assert.equal(Model.parseNvidiaCsv("0, NVIDIA, 0, 0, 8192, 50, 5, 0, N/A\n", 8, true)[0].memoryClockMhz, null);
});

test("peripheral retries preserve the original expiry and prune replaced identities", () => {
  const id = "battery:" + "a".repeat(64);
  const replacement = "battery:" + "b".repeat(64);
  const row = { id, scope: "Device", chargePct: 0, bootMs: 100, sampleState: "read" };
  function reconcile(cache, battery, mode = "sample") {
    return Model.reconcilePeripherals(cache, Model.parseHardware({ ...sample(0, 0), mode, batteries: [battery] }));
  }
  const first = reconcile({}, row);
  assert.deepEqual(Model.peripheralSkips(first.cache), [id + "@100@600100"]);
  const failed = reconcile(first.cache, { ...row, chargePct: null, bootMs: 590100, sampleState: "failed" });
  assert.equal(failed.batteries[0].chargePct, 0);
  assert.equal(failed.batteries[0].retainedAgeS, 590);
  assert.deepEqual(Model.peripheralSkips(failed.cache), [id + "@590100@620100"]);
  const skipped = { ...row, chargePct: null, sampleState: "skipped" };
  const last = reconcile(failed.cache, { ...skipped, bootMs: 600099 });
  assert.equal(last.batteries[0].retainedAgeS, 599);
  assert.equal(reconcile(last.cache, { ...skipped, bootMs: 600100 }).batteries[0].chargePct, null);
  assert.deepEqual(reconcile(last.cache, { ...row, id: replacement }, "list").cache, {});
  assert.deepEqual(reconcile(last.cache, { ...row, scope: "System" }).cache, {});
  assert.deepEqual(reconcile(last.cache, { ...row, id: "../mouse" }).cache, {});
  assert.deepEqual(reconcile(first.cache, { ...skipped, bootMs: 99 }).cache, {});
  assert.deepEqual(Model.peripheralSkips(first.cache), [id + "@100@600100"]);
});

test("only a single discharging system battery with usable watts leads the overview", () => {
  const battery = { id: "BAT0", name: "BAT0", powerW: 0, status: "Discharging", powerEstimated: true };
  const mouse = { ...battery, id: "mouse", name: "mouse", scope: "Device" };
  function overview(batteries, truncated = false) {
    return Model.powerOverview({ batteries, packages: [], truncated }, Model.hardwareValues(batteries), {}, {}).rows;
  }
  assert.deepEqual(overview([]), []);
  assert.deepEqual(overview([mouse]), []);
  const [discharge] = overview([mouse, battery]);
  assert.equal(discharge.label, "Battery discharge");
  assert.equal(discharge.watts, 0);
  assert.match(discharge.note, /estimated/);
  for (const status of ["Charging", "Not charging", "Full", "Unknown", ""]) {
    const [row] = overview([{ ...battery, status }]);
    assert.equal(row.label, "BAT0");
    assert.ok(row.note.includes(status || "unknown"));
  }
  const both = overview([battery, { ...battery, name: "BAT1", id: "other", status: "Charging" }]);
  assert.deepEqual(both.map(row => row.label), ["BAT0", "BAT1"]);
  assert.match(both[0].note, /Discharging/);
  assert.match(both[1].note, /Charging/);
  assert.equal(overview([battery], true)[0].label, "BAT0");
  for (const powerW of [null, -1, "123", NaN]) {
    const [row] = overview([{ ...battery, powerW }]);
    assert.equal(row.label, "BAT0");
    assert.equal(row.watts, null);
    assert.match(row.note, /unavailable/);
  }
  assert.match(Model.powerOverview({ batteries: [battery], packages: [] }, {}, {}, {}).rows[0].note, /Waiting/);
});

test("RAPL totals require every package and APU fallback requires a matching live CPU viewer", () => {
  const packages = [0, 1].map(i => ({ id: "package-" + i, label: "Package " + i, source: "rapl:" + i, watts: i * 10 }));
  const igpu = { vendor: "amd", path: "/igpu", card: "card0", role: "integrated" };
  const live = { path: igpu.path, generation: 1, powerW: 4.8, acquiredMs: 2000 };
  const cpu = { integratedGpu: igpu, integratedGpuLive: live, cpuTabViewers: 1, integratedGpuCollectionState: "fresh",
    gpuControlGeneration: 1, gpuPolicyNowMs: 2100, panelIntervalMs: 2000 };
  function overview(readings, extra = {}, truncated = false) {
    return Model.powerOverview({ batteries: [], packages, truncated }, {}, Model.hardwareValues(readings), { ...cpu, ...extra });
  }
  assert.deepEqual(overview(packages).rows.map(r => [r.label, r.watts]), [["CPU packages total", 10]]);
  assert.equal(overview(packages, {}, true).combinedPackages, false);
  assert.equal(overview([{ ...packages[0], source: "new" }, packages[1]]).combinedPackages, false);
  const partial = [packages[0], { ...packages[1], watts: null, status: "Permission denied" }];
  const rows = overview(partial).rows;
  assert.deepEqual(rows.map(r => [r.label, r.watts]), [["Package 0", 0], ["Package 1", null], ["APU package", 4.8]]);
  assert.match(rows[1].note, /Permission denied/);
  assert.match(rows[2].note, /AMD hwmon/);
  for (const extra of [{ cpuTabViewers: 0 }, { gpuControlGeneration: 2 }, { gpuPolicyNowMs: 8001 },
    { integratedGpuError: "failed" }, { integratedGpuCollectionState: "held" },
    { integratedGpuLive: { ...live, path: "/other" } }, { integratedGpuLive: { ...live, powerW: null } }])
    assert.equal(overview(partial, extra).rows.length, 2);
  assert.deepEqual(Model.powerOverview(null, {}, {}, { ...cpu, gpu: igpu }).rows.map(r => r.label), ["APU package"]);
});

test("GPU watts follow active demand, vendor freshness and the selected device", () => {
  const gpu = { vendor: "amd", path: "/dedicated", card: "card1", name: "Radeon RX" };
  const live = { powerW: 4.8, acquiredMs: 1000, path: gpu.path, generation: 3 };
  const state = { gpu, gpuLive: live, gpuControlGeneration: 3, gpuPolicyNowMs: 2000,
    amdCollectionState: "fresh", gpuSegmentViewers: 1, barIntervalMs: 1000, gpuCollectionText: "Live · last read 1s ago" };
  function row(extra) { return Model.powerOverview(null, {}, {}, { ...state, ...extra }).rows[0]; }
  assert.equal(row().watts, 4.8);
  assert.match(row().note, /Radeon RX · AMD hwmon · Live/);
  assert.equal(row({ gpuSegmentViewers: 0 }).watts, null);
  assert.equal(row({ gpuSegmentViewers: 0, gpuPowerViewers: 1 }).watts, 4.8);
  assert.equal(row({ gpuPolicyNowMs: 7001 }).watts, null);
  assert.equal(row({ gpu: { ...gpu, path: "/other" } }).watts, null);
  assert.equal(row({ gpuLive: { ...live, generation: 2 } }).watts, null);
  for (const extra of [{ vendor: "intel" }, { role: "integrated" }, { telemetryAvailable: false }])
    assert.equal(row({ gpu: { ...gpu, ...extra } }), undefined);
  const nvidia = { gpu: { ...gpu, vendor: "nvidia", name: "RTX" }, gpuLive: { powerW: 0 },
    nvidiaCollectionState: "fresh", gpuCollectionText: "Live · last read 10s ago" };
  assert.equal(row(nvidia).watts, 0);
  assert.match(row(nvidia).note, /RTX · nvidia-smi · Live · last read 10s ago/);
  assert.match(row({ ...nvidia, gpuLive: {} }).note, /power unavailable/);
  for (const state of ["sleeping", "held", "failed", "transitioning", "waiting", "stale"]) {
    assert.equal(row({ ...nvidia, nvidiaCollectionState: state }).watts, null);
    assert.equal(row({ amdCollectionState: state }).watts, null);
  }
});
