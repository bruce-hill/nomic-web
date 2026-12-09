// How one list, like a text's lines, becomes another list, by their longest common
// subsequence. The result is a list of [kind, index]. The kind is "same" for an item in
// both lists, with the item's index in b. The kind is "del" for an item only in a, and
// "ins" for an item only in b. Removed items come before the ones that replace them.
// Keep the comparison matrix small enough for the browser's main thread. Larger
// changes show the removed items followed by the added items.
const MAX_DIFF_CELLS = 250000;

export function diff(a, b) {
  if ((a.length + 1) * (b.length + 1) > MAX_DIFF_CELLS) {
    return [...a.map((_, i) => ["del", i]), ...b.map((_, i) => ["ins", i])];
  }
  const longest = Array.from({length: a.length + 1}, () => new Array(b.length + 1).fill(0));
  for (let i = a.length - 1; i >= 0; i--) {
    for (let j = b.length - 1; j >= 0; j--) {
      longest[i][j] = a[i] === b[j] ? longest[i + 1][j + 1] + 1 : Math.max(longest[i + 1][j], longest[i][j + 1]);
    }
  }
  const out = [];
  let i = 0, j = 0;
  while (i < a.length || j < b.length) {
    if (i < a.length && j < b.length && a[i] === b[j]) { out.push(["same", j]); i++; j++; }
    else if (i < a.length && (j === b.length || longest[i + 1][j] >= longest[i][j + 1])) out.push(["del", i++]);
    else out.push(["ins", j++]);
  }
  return out;
}
