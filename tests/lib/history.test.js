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

test("pushTimedWindow preserves 60 seconds at custom cadences", () => {
  var h = [];
  for (var i = 0; i <= 280; i++) {
    h = Model.pushTimedWindow(h, { value: i }, 1000 + i * 0.25, 60, 242);
  }
  assert.equal(h.length, 241);
  assert.equal(h[0].t, 1010);
  assert.equal(h.at(-1).t, 1070);
  assert.equal(h.at(-1).value, 280);

  const point = { value: 1 };
  const reset = Model.pushTimedWindow(h, point, 5, 60, 242);
  assert.equal(reset.length, 1);
  assert.equal(reset[0].t, 5);
  assert.equal(point.t, undefined); // pure: input point is not mutated
});

test("pushBucket averages samples inside a bucket and keeps gaps", () => {
  let h = [];
  h = Model.pushBucket(h, { u: 10, p: null }, 1000.2, 10, 3600);
  h = Model.pushBucket(h, { u: 30, p: 4 }, 1004.9, 10, 3600);
  assert.equal(h.length, 1);
  assert.equal(h[0].t, 1000);
  assert.equal(h[0].n, 2);
  assert.equal(h[0].u, 20);
  assert.equal(h[0].p, 4);           // null samples do not drag the mean down
  h = Model.pushBucket(h, { u: 50 }, 1035, 10, 3600);
  assert.equal(h.length, 2);         // 1010 and 1020 are simply absent
  assert.deepEqual(h.map((b) => b.t), [1000, 1030]);
  // Window trim: a sample an hour later drops the first bucket.
  h = Model.pushBucket(h, { u: 1 }, 1000 + 3600 + 5, 10, 3600);
  assert.deepEqual(h.map((b) => b.t), [1030, 4600]);
  // Clock going backwards resets rather than corrupting order.
  h = Model.pushBucket(h, { u: 1 }, 500, 10, 3600);
  assert.deepEqual(h.map((b) => b.t), [500]);
  assert.deepEqual(Model.pushBucket([{ t: 1 }], { u: 1 }, "nope", 10, 60), [{ t: 1 }]);
});

test("mergeBuckets keeps only loaded buckets older than live data", () => {
  const older = [{ t: 100, u: 1 }, { t: 110, u: 2 }, { t: 120, u: 3 }];
  const live = [{ t: 110, u: 9 }, { t: 130, u: 8 }];
  assert.deepEqual(Model.mergeBuckets(older, live).map((b) => [b.t, b.u]), [[100, 1], [110, 9], [130, 8]]);
  assert.deepEqual(Model.mergeBuckets(older, []), older);
  assert.deepEqual(Model.mergeBuckets(null, live), live);
});

test("loadHistoryFile validates a persisted file", () => {
  const now = 10000;
  const good = Model.loadHistoryFile({
    v: 1, tags: { gpu: "card1", iface: "wlan0", disk: "nvme0n1" },
    cpu: [
      { t: 9990, n: 3, u: 12.5, s: 1 },
      { t: 9980, n: 1, u: "oops", s: 2 },           // bad field dropped, bucket kept
      { t: 1, n: 1, u: 5 },                          // too old
      { t: 99999, n: 1, u: 5 },                      // from the future
      { t: 9990, n: 1, u: 99 },                      // duplicate t: later wins
      { t: 9970, n: 1, u: 3, "x y": 4, verylongkeynamethatisbad: 1 },
      "junk", null, 7
    ],
    mem: "not a list"
  }, now, 3600, 10);
  assert.deepEqual(good.tags, { gpu: "card1", iface: "wlan0", disk: "nvme0n1" });
  assert.deepEqual(good.series.cpu.map((b) => [b.t, b.u]), [[9970, 3], [9980, undefined], [9990, 99]]);
  assert.equal("x y" in good.series.cpu[0], false);
  assert.deepEqual(good.series.mem, []);
  assert.equal(good.any, true);
  assert.equal(Model.loadHistoryFile({ v: 99 }, now, 3600, 10), null);
  assert.equal(Model.loadHistoryFile("[]", now, 3600, 10), null);
  const payload = Model.historyFilePayload({ cpu: [{ t: 1, u: 2 }] }, { iface: "eth0" }, now);
  assert.equal(payload.v, 2);
  assert.deepEqual(payload.cpu, [{ t: 1, u: 2 }]);
  assert.deepEqual(payload.tags, { gpu: "", iface: "eth0", disk: "" });
  assert.deepEqual(payload.gpu, []);
  // Round trip.
  assert.deepEqual(Model.loadHistoryFile(JSON.parse(JSON.stringify(payload)), 100, 3600, 10).series.cpu, [{ t: 1, n: 1, u: 2 }]);
});

test("graphGapSeconds scales with the stream cadence", () => {
  assert.equal(Model.graphGapSeconds(1, false), 8);
  assert.equal(Model.graphGapSeconds(10, false), 26);      // 10 s bar refresh: consecutive points stay joined
  assert.equal(Model.graphGapSeconds(1, true), 45);
  assert.equal(Model.graphGapSeconds(60, true), 151);
  assert.equal(Model.graphGapSeconds("x", false), 8);
});

test("sparse fields have independent denominators and transient counts", () => {
  let h = [];
  for (const [i, p] of [2, null, 8].entries())
    h = Model.pushBucket(h, { p, u: i, v: i === 1 ? 0 : null, b: null }, 100 + i, 10, 3600);
  const saved = Model.historyFilePayload({ mem: h }, {}, 102);
  assert.deepEqual(saved.mem, [{t: 100, n: 3, p: 5, u: 1, v: 0}]);
  assert.equal(Model.pushBucket(h, {p: 11}, 103, 10, 3600)[0].p, 7);
  const live = Model.pushBucket([], {p: 12}, 104, 10, 3600);
  assert.deepEqual(Model.pushBucket(saved.mem, {p: 12}, 104, 10, 3600), live);
  assert.deepEqual(Model.mergeBuckets(saved.mem, live), live);
  const savedGap = [{ t: 100, gap: 1, n: 3, p: 50 }];
  // A permanently omitted saved bucket stays omitted on a coincident live sample.
  assert.deepEqual(Model.historyFilePayload({ mem: Model.pushBucket(savedGap, { p: 12 }, 104, 10, 3600) }, {}, 104).mem,
    [{ t: 100, n: 1, gap: 1, p: 12 }]);
  // Resuming into an empty gap placeholder clears gap and marks bb:1 so real samples stay visible.
  const gapped = Model.pushBucket(Model.pushBucketGap(live, 112, 10, 3600), { p: 9 }, 114, 10, 3600);
  assert.deepEqual(Model.historyFilePayload({ mem: gapped }, {}, 114).mem, [{ t: 100, n: 1, p: 12 }, { t: 110, n: 1, bb: 1, p: 9 }]);
});

test("persisted boundary markers survive mergeBuckets, sanitizeBuckets, and slow-cadence in-memory closure", () => {
  // Closing an open bucket preserves _cadenceS in memory while stripping _counts/_gapAfter;
  // historyFilePayload strips _cadenceS before persistence.
  let slow = [];
  for (const t of [100, 160, 220])
    slow = Model.pushBucket(slow, { b: t / 10, _cadenceS: 60 }, t, 10, 3600);
  assert.equal(slow.length, 3);
  assert.ok(slow.every(b => b._cadenceS === 60), "closed in-memory buckets retain _cadenceS");
  assert.equal("_counts" in slow[0], false);
  assert.deepEqual(Model.graphRuns(slow, ["b"], 45), [{ start: 0, end: 2 }]);
  assert.equal(Model.graphHoverIndex(slow, 130, 45, 5), 0);
  const persisted = Model.historyFilePayload({ gpu: slow }, { gpu: "pci:test" }, 225);
  assert.ok(persisted.gpu.every(b => !("_cadenceS" in b) && !("_counts" in b) && !("_gapAfter" in b)));

  // _gapAfter is stripped even when _counts is absent (e.g. gap on loaded closed bucket).
  const loadedClosed = [{ t: 100, n: 4, b: 25 }];
  const withCloseGap = Model.pushBucketGap(loadedClosed, 105, 10, 3600);
  assert.equal(withCloseGap[0].ba, 1);
  assert.equal(withCloseGap[0]._gapAfter, 1);
  const advanced = Model.pushBucket(withCloseGap, { b: 40 }, 112, 10, 3600);
  assert.equal("_gapAfter" in advanced[0], false);
  assert.equal(advanced[0].ba, 1);

  // mergeBuckets preserves permanent omission when saved gap:1,n>0 overlaps empty live gap:1,n:0.
  const mergedPerm = Model.mergeBuckets([{ t: 100, n: 3, b: 50, gap: 1 }], [{ t: 100, n: 0, gap: 1 }]);
  assert.equal(mergedPerm[0].gap, 1);
  assert.ok(mergedPerm[0].n > 0);
  const afterLive = Model.pushBucket(mergedPerm, { b: 10 }, 106, 10, 3600);
  assert.equal(afterLive[0].gap, 1, "permanent omission survives next measurement");

  // mergeBuckets carries saved ba:1 / bb:1 onto coincident live bucket.
  const mergedBa = Model.mergeBuckets([{ t: 100, n: 2, b: 10, ba: 1 }], [{ t: 100, n: 1, b: 20 }]);
  assert.equal(mergedBa[0].gap, 1);
  const mergedBb = Model.mergeBuckets([{ t: 100, n: 2, b: 10, bb: 1 }], [{ t: 100, n: 1, b: 20 }]);
  assert.equal(mergedBb[0].bb, 1);
  assert.equal(mergedBb[0].gap, undefined);

  // sanitizeBuckets validates gap/bb/ba as binary 1 only and drops underscore keys.
  const sanitized = Model.sanitizeBuckets([
    { t: 100, n: 2, b: 10, bb: 1, ba: 2, gap: 0, _cadenceS: 60 },
    { t: 110, n: 0, gap: 1, bb: 0 }
  ], 120, 3600, 10, "gpu");
  assert.deepEqual(sanitized, [{ t: 100, n: 2, b: 10, bb: 1 }, { t: 110, n: 0, gap: 1 }]);
});

test("system pressure survives disk switches and ignores invalid or legacy fields", () => {
  let h = [];
  for (let t = 0; t < 7200; t++)
    h = Model.pushBucket(h, {cs10: 0, is10: t % 2 ? 10 : null}, t, 10, 3600);
  const saved = Model.historyFilePayload({ pressure: h }, {disk: "by-id:old"}, 7200);
  assert.equal(saved.pressure.length, 360);
  assert.ok(saved.pressure.every(p => p.is10 === 10 && p.cs10 === 0 && !p._counts));
  Object.assign(saved.pressure.at(-1), {ms10: -1, mf10: 101, p: 7, if10: false});
  const loaded = Model.loadHistoryFile(saved, 7200, 3600, 10);
  assert.deepEqual(loaded.series.pressure.at(-1), {t: 7190, n: 10, cs10: 0, is10: 10});
  assert.ok(Model.historySeriesMatches(loaded, "pressure", "by-id:new"));
  assert.deepEqual(Model.loadHistoryFile({v: 2, mem: [{t: 7190, p: 4}]}, 7200, 3600, 10).series.pressure, []);
});
