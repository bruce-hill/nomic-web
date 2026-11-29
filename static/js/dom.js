export const $ = (id) => document.getElementById(id);

export const escapeHTML = (text) =>
  text.replace(/[&<>"]/g, (c) => ({"&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;"})[c]);

// An element with a class and some children. A child is a node or text. A null, undefined
// or empty child is left out.
export function element(tag, cls, ...children) {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  for (const child of children) if (child !== null && child !== undefined && child !== "") node.append(child);
  return node;
}

// A button that calls `onClick` when clicked. The button's title is `title`, if it's
// given.
export function button(cls, text, onClick, title) {
  const node = element("button", cls, text);
  node.type = "button";
  if (title) node.title = title;
  if (onClick) node.addEventListener("click", onClick);
  return node;
}

// Make an element that isn't a button act like one. Enter and Space call `activate`.
export function actAsButton(node, activate) {
  node.tabIndex = 0;
  node.setAttribute("role", "button");
  node.addEventListener("keydown", (e) => {
    if (e.key !== "Enter" && e.key !== " ") return;
    e.preventDefault();
    activate();
  });
}

// Hide an element from screen readers, and return the element
export function hidden(node) {
  node.setAttribute("aria-hidden", "true");
  return node;
}

// A link that opens in a new tab
export function newTabLink(url, text, rel = "noopener") {
  const a = element("a", null, text);
  Object.assign(a, {href: url, target: "_blank", rel});
  return a;
}

// Whether a click event ended a drag that selected text. A plain click or a click from a key
// returns false.
export const selectedByDrag = (click) => click.detail > 0 && !document.getSelection().isCollapsed;

// The behavior for scrolling to a place on the page. Scrolling is instant for people who
// prefer reduced motion.
export const scrollBehavior = () => matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth";

// Whether the browser can highlight ranges of text (see CSS.highlights)
export const canHighlight = () => !!(window.CSS && CSS.highlights);

// Read and write localStorage. localStorage can be missing or refuse access, like in a
// private window.
export function load(key) {
  try { return localStorage.getItem(key); } catch { return null; }
}
export function save(key, value) {
  try { localStorage.setItem(key, value); } catch {}
}
