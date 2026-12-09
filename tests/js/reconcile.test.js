// Tests of the page's keyed reconciler (see static/js/lib/reconcile.js), with fake nodes.
// Run with: node --test tests/js/
import {test} from "node:test";
import assert from "node:assert/strict";
import {reconcile, uniqueKeys} from "../../static/js/lib/reconcile.js";

// A fake parent whose children are nodes like {item, made}. `made` counts the nodes that
// the reconciler made, and `moves` counts the nodes that it moved.
function fakeParent() {
  const parent = {children: [], made: 0, moves: 0, removed: 0};
  parent.ops = {
    keyOf: (item) => item.key,
    create: (item) => { parent.made++; return {item}; },
    update: (node, _old, item) => { node.item = item; return node; },
    insert: (node, before) => {
      const at = parent.children.indexOf(node);
      if (at >= 0) { parent.children.splice(at, 1); parent.moves++; }
      const i = before ? parent.children.indexOf(before) : parent.children.length;
      parent.children.splice(i, 0, node);
    },
    remove: (node) => { parent.children.splice(parent.children.indexOf(node), 1); parent.removed++; },
  };
  parent.keys = () => parent.children.map((node) => node.item.key);
  return parent;
}

const items = (...keys) => keys.map((key) => ({key, text: key}));

test("a new list makes a node for each item", () => {
  const parent = fakeParent();
  reconcile([], items("a", "b", "c"), parent.ops);
  assert.deepEqual(parent.keys(), ["a", "b", "c"]);
  assert.equal(parent.made, 3);
});

test("items that stay keep their nodes", () => {
  const parent = fakeParent();
  const shown = reconcile([], items("a", "b", "c"), parent.ops);
  const b = parent.children[1];
  reconcile(shown, items("a", "b", "c", "d"), parent.ops);
  assert.deepEqual(parent.keys(), ["a", "b", "c", "d"]);
  assert.equal(parent.made, 4);
  assert.equal(parent.children[1], b);
  assert.equal(parent.moves, 0);
});

test("prepended items don't move the others", () => {
  const parent = fakeParent();
  const shown = reconcile([], items("c", "d"), parent.ops);
  reconcile(shown, items("a", "b", "c", "d"), parent.ops);
  assert.deepEqual(parent.keys(), ["a", "b", "c", "d"]);
  assert.equal(parent.moves, 0);
});

test("removed items go, and a moved item moves once", () => {
  const parent = fakeParent();
  const shown = reconcile([], items("a", "b", "c", "d"), parent.ops);
  reconcile(shown, items("d", "a", "c"), parent.ops);
  assert.deepEqual(parent.keys(), ["d", "a", "c"]);
  assert.equal(parent.removed, 1);
  assert.equal(parent.moves, 1);
});

test("a changed item keeps its node through update", () => {
  const parent = fakeParent();
  const shown = reconcile([], items("a", "b"), parent.ops);
  const a = parent.children[0];
  reconcile(shown, [{key: "a", text: "new"}, {key: "b", text: "b"}], parent.ops);
  assert.equal(parent.children[0], a);
  assert.equal(a.item.text, "new");
});

test("duplicate keys are made unique", () => {
  const keys = uniqueKeys(["x", "y", "x", "x"], (k) => k);
  assert.equal(new Set(keys).size, 4);
  const parent = fakeParent();
  const shown = reconcile([], items("x", "x"), parent.ops);
  reconcile(shown, items("x", "x", "x"), parent.ops);
  assert.equal(parent.children.length, 3);
  assert.equal(parent.made, 3);
});

test("duplicate keys don't collide with literal suffixes or encoded keys", () => {
  const parent = fakeParent();
  const list = items("x", "x", "x#2", '["x",2]');
  let shown = reconcile([], list, parent.ops);
  const nodes = [...parent.children];
  for (let i = 0; i < 3; i++) shown = reconcile(shown, list, parent.ops);
  assert.deepEqual(parent.children, nodes);
  assert.equal(parent.made, 4);
  assert.equal(parent.moves, 0);
  reconcile(shown, [], parent.ops);
  assert.equal(parent.children.length, 0);
});
