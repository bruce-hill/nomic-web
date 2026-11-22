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

// Make a change to a scrolling box, like the log. If the box was scrolled to the bottom
// before the change, keep it scrolled there.
export function keepPinned(box, change) {
  const atBottom = box.scrollHeight - box.scrollTop - box.clientHeight < 40;
  change();
  if (atBottom) box.scrollTop = box.scrollHeight;
}

// Read and write localStorage. localStorage can be missing or refuse access, like in a
// private window.
export function load(key) {
  try { return localStorage.getItem(key); } catch { return null; }
}
export function save(key, value) {
  try { localStorage.setItem(key, value); } catch {}
}
