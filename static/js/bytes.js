// Converting between the UTF-8 byte offsets that the server uses and places in the page's text

// Where each UTF-8 byte offset in some text is, as a Map to its index in the text
export function indexesOfBytes(text) {
  const at = new Map();
  let bytes = 0;
  for (let i = 0; i < text.length; ) {
    at.set(bytes, i);
    const c = text.codePointAt(i);
    bytes += c < 0x80 ? 1 : c < 0x800 ? 2 : c < 0x10000 ? 3 : 4;
    i += c > 0xFFFF ? 2 : 1;
  }
  at.set(bytes, text.length);
  return at;
}

// The Range of some text in an element, from byte offsets in its text, or null
export function rangeOfBytes(node, start, stop) {
  const at = indexesOfBytes(node.textContent);
  if (!at.has(start) || !at.has(stop)) return null;
  return rangeOfIndexes(node, at.get(start), at.get(stop));
}

// The Range of some text in an element, from indexes in its text, or null
export function rangeOfIndexes(node, from, to) {
  const range = document.createRange(), walker = document.createTreeWalker(node, NodeFilter.SHOW_TEXT);
  let text;
  while ((text = walker.nextNode())) {
    const length = text.data.length;
    if (from >= 0 && from <= length) range.setStart(text, from);
    if (to >= 0 && to <= length) { range.setEnd(text, to); return range; }
    from -= length;
    to -= length;
  }
  return null;
}
