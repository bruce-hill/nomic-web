import {indexesOfBytes} from "./lib/bytes.js";

export const $ = (id) => document.getElementById(id);

export function element(tag, cls, text) {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (text !== undefined) node.textContent = text;
  return node;
}

// Whether a click event ended a drag that selected text. A plain click or a click from a key
// returns false.
export const selectedByDrag = (click) => click.detail > 0 && !document.getSelection().isCollapsed;

// The behavior for scrolling to a place on the page. Scrolling is instant for people who
// prefer reduced motion.
export const scrollBehavior = () => matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth";

// Read and write localStorage. localStorage can be missing or refuse access, like in a
// private window.
export function load(key) {
  try { return localStorage.getItem(key); } catch { return null; }
}
export function save(key, value) {
  try { localStorage.setItem(key, value); } catch {}
}

// The Range of some text in an element, from the server's UTF-8 byte offsets in its text,
// or null
export function rangeOfBytes(node, start, stop) {
  const at = indexesOfBytes(node.textContent);
  if (!at.has(start) || !at.has(stop)) return null;
  return rangeOfIndexes(node, at.get(start), at.get(stop));
}

// The Range of some text in an element, from indexes in its text, or null
function rangeOfIndexes(node, from, to) {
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
