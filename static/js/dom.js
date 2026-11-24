export const $ = (id) => document.getElementById(id);

export const escapeHTML = (text) =>
  text.replace(/[&<>"]/g, (c) => ({"&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;"})[c]);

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
