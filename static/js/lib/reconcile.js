// Keyed reconciliation: how the page changes a list of shown items into a new list
// without making the items that stay again. An item that keeps its key keeps its node, so
// its scroll position, its focus and the text that someone is typing in it survive. This
// file doesn't touch the page. The caller gives the operations on the nodes, so Node can
// test the reconciler with fake nodes (see tests/js/reconcile.test.js).

// The keys of some items, made unique. The second item with the key "a" gets "a#2", and
// so on. keyOf(item) gives each item's key.
export function uniqueKeys(items, keyOf) {
  const seen = new Map();
  return items.map((item) => {
    const key = String(keyOf(item));
    const count = (seen.get(key) || 0) + 1;
    seen.set(key, count);
    return count === 1 ? key : `${key}#${count}`;
  });
}

// Change the shown list `old` into a list for `items`, and return the new shown list. The
// format of a shown list is a list of {key, item, node}. `ops` has the operations:
//   keyOf(item): the item's key. Items with the same key and an equal item keep their
//   node. create(item): a new node for the item.
//   update(node, oldItem, item): optional. A node for an item whose key stayed and whose
//                                item changed. The result can be the same node. Without
//                                `update`, the item gets a new node.
//   equal(a, b): optional. Whether two items are the same. The default compares the items
//                as JSON.
//   insert(node, before): put a node before another node, or at the end if `before` is
//                         null. A node that's already shown moves.
//   remove(node): take a node away.
// The nodes end up in the order of `items`. Nodes that are already in order don't move.
export function reconcile(old, items, ops) {
  const equal = ops.equal || ((a, b) => JSON.stringify(a) === JSON.stringify(b));
  const byKey = new Map(old.map((shown) => [shown.key, shown]));
  const keys = uniqueKeys(items, ops.keyOf);
  const next = items.map((item, i) => {
    const kept = byKey.get(keys[i]);
    if (!kept) return {key: keys[i], item, node: ops.create(item)};
    byKey.delete(keys[i]);
    if (equal(kept.item, item)) return {key: keys[i], item, node: kept.node};
    const node = ops.update ? ops.update(kept.node, kept.item, item) : ops.create(item);
    if (node !== kept.node) ops.remove(kept.node);
    return {key: keys[i], item, node};
  });
  for (const gone of byKey.values()) ops.remove(gone.node);
  // The old nodes that stay, in their old order. A node that follows the longest run of
  // them that's already in order stays put, and the others move.
  const oldNodes = old.map((shown) => shown.node);
  const position = new Map(oldNodes.map((node, i) => [node, i]));
  const staying = new Set(longestIncreasing(next.map((shown) => position.get(shown.node))
    .filter((i) => i !== undefined)).map((i) => oldNodes[i]));
  let before = null;
  for (let i = next.length - 1; i >= 0; i--) {
    const node = next[i].node;
    if (!staying.has(node)) ops.insert(node, before);
    before = node;
  }
  return next;
}

// The longest increasing subsequence of a list of numbers, as the numbers
function longestIncreasing(list) {
  const tails = [], previous = new Array(list.length), tailIndex = [];
  list.forEach((value, i) => {
    let low = 0, high = tails.length;
    while (low < high) {
      const middle = (low + high) >> 1;
      if (tails[middle] < value) low = middle + 1; else high = middle;
    }
    tails[low] = value;
    tailIndex[low] = i;
    previous[i] = low > 0 ? tailIndex[low - 1] : -1;
  });
  const out = [];
  for (let i = tailIndex[tails.length - 1]; i !== undefined && i >= 0; i = previous[i]) out.push(list[i]);
  return out.reverse();
}
