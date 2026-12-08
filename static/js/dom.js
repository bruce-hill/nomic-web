import {indexesOfBytes} from "./lib/bytes.js";

export const $ = (id) => document.getElementById(id);

// A new element with the class `cls` and the contents `text`. Both can be left out.
// `text` is text or a list of children. `props` sets the element's properties, like
// {type: "submit"} or {onclick}. A key that isn't a property, like "aria-label", sets an
// attribute, and `dataset` sets data attributes. `props` can take the place of `text`. A
// button's type is "button" unless `props` sets it.
export function element(tag, cls, text, props) {
  if (text !== null && typeof text === "object" && !Array.isArray(text)) [text, props] = [undefined, text];
  const node = document.createElement(tag);
  if (tag === "button") node.type = "button";
  if (cls) node.className = cls;
  if (Array.isArray(text)) node.append(...text);
  else if (text !== undefined) node.textContent = text;
  for (const [key, value] of Object.entries(props || {})) {
    if (key === "dataset") Object.assign(node.dataset, value);
    else if (key in node) node[key] = value;
    else node.setAttribute(key, value);
  }
  return node;
}

// Make a textarea grow to fit its text, in a browser without "field-sizing: content" (like
// iOS before 26). The CSS gives the textarea's least and greatest heights. autoGrow returns
// a function that fits the textarea, for after code changes its text. The textarea also
// fits when it gets focus, since a hidden textarea can't measure its text.
export function autoGrow(box) {
  if (CSS.supports("field-sizing", "content")) return () => {};
  const fit = () => {
    box.style.height = "auto";
    const height = box.scrollHeight + box.offsetHeight - box.clientHeight;
    box.style.height = box.scrollHeight ? height + "px" : "";
  };
  box.addEventListener("input", fit);
  box.addEventListener("focus", fit);
  return fit;
}

// Whether a click event ended a drag that selected text. A plain click or a click from a key
// returns false.
export const selectedByDrag = (click) => click.detail > 0 && !document.getSelection().isCollapsed;

// The behavior for scrolling to a place on the page. Scrolling is instant for people who
// prefer reduced motion.
export const scrollBehavior = () => matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth";

// Make a bar of tabs work with the keyboard. Only the selected tab is in the Tab order.
// The arrow keys, Home and End move to another tab and select it, and the arrow keys wrap
// around. The tabs are the elements with role "tab" in `bar`. Call tabStops(bar) again
// after the selected tab changes.
export function tabKeys(bar) {
  bar.addEventListener("keydown", (e) => {
    const tabs = [...bar.querySelectorAll("[role=tab]")], at = tabs.indexOf(document.activeElement);
    const to = {ArrowRight: at + 1, ArrowLeft: at - 1, Home: 0, End: tabs.length - 1}[e.key];
    if (at < 0 || to === undefined) return;
    e.preventDefault();
    const next = tabs[(to + tabs.length) % tabs.length];
    next.focus();
    next.click();
  });
}

// Put only the selected tab of a bar in the Tab order (see tabKeys)
export function tabStops(bar) {
  for (const tab of bar.querySelectorAll("[role=tab]")) tab.tabIndex = tab.getAttribute("aria-selected") === "true" ? 0 : -1;
}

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
