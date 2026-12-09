// Line and token comparisons used by code change widgets.
import {test} from "node:test";
import assert from "node:assert/strict";
import {diff} from "../../static/js/lib/diff.js";

test("small changes retain common items and put removals before additions", () => {
  assert.deepEqual(diff(["same", "old", "end"], ["same", "new", "end"]),
    [["same", 0], ["del", 1], ["ins", 1], ["same", 2]]);
});

test("large changes preserve all old and new items without a comparison matrix", () => {
  const old = Array.from({length: 10000}, (_, i) => `old ${i}`);
  const next = Array.from({length: 10000}, (_, i) => `new ${i}`);
  const changes = diff(old, next);
  assert.deepEqual(changes, [
    ...old.map((_, i) => ["del", i]),
    ...next.map((_, i) => ["ins", i]),
  ]);
});

test("empty lists show only additions or removals", () => {
  assert.deepEqual(diff([], []), []);
  assert.deepEqual(diff([], ["new"]), [["ins", 0]]);
  assert.deepEqual(diff(["old"], []), [["del", 0]]);
});
