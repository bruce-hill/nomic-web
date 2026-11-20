import {element} from "./dom.js";
import {sendMenu} from "./connection.js";
import {panelPart} from "./panels.js";

// Menus that the rules define for what people click, like a message or a person (see
// Game:menu). The server is asked for a menu when it's opened, by the reference of what
// was clicked, and answers with a list of sections, each like a panel, {name, parts} or
// {name, error}, or with the problem. Each request has a number, which the answer says,
// so an answer that comes after another menu was opened is left out.
let requests = 0;
const waiting = new Map();

// Ask for the menu of something, by its reference, and fill `box` with its sections when
// the answer comes, or with `empty` if it has none. Without `empty`, like for the menu in
// a profile, it's left empty if there's nothing to show, or a problem. Menus that were
// asked for in boxes that aren't on the page any more, or the same box, aren't waited for.
export function fillMenu(box, reference, empty) {
  for (const [n, pending] of waiting) if (pending.box === box || !pending.box.isConnected) waiting.delete(n);
  const request = ++requests;
  box.replaceChildren(...(empty ? [element("div", "menu-note", "…")] : []));
  if (!sendMenu(reference, request)) {
    if (empty) box.replaceChildren(element("div", "menu-note", "Not connected."));
    return;
  }
  waiting.set(request, {box, empty});
}

// The server's answer to a request for a menu
export function showMenu(msg) {
  const pending = waiting.get(msg.request);
  if (!pending) return;
  waiting.delete(msg.request);
  const sections = Array.isArray(msg.sections) ? msg.sections : [];
  if (msg.error !== undefined && !pending.empty) return pending.box.replaceChildren();
  if (msg.error !== undefined) return pending.box.replaceChildren(element("div", "problem", String(msg.error)));
  if (!sections.length) {
    return pending.box.replaceChildren(...(pending.empty ? [element("div", "menu-note", pending.empty)] : []));
  }
  pending.box.replaceChildren(...sections.map((section) => {
    const div = element("section", "menu-section");
    div.append(element("h3", null, String(section.name)));
    if (section.error !== undefined) div.append(element("div", "problem", String(section.error)));
    else div.append(...(Array.isArray(section.parts) ? section.parts : []).map(panelPart));
    return div;
  }));
}

// The popup with a menu, beside `anchor`, what was clicked (see #menu in base.css). It's a
// popover, so clicking outside it or pressing Escape closes it, and so does clicking one
// of its sections' buttons (but not a reference in it, which can open another menu here).
let popup = null, popupAnchor = null;
export function openMenu(reference, anchor) {
  if (!popup) {
    popup = element("div");
    popup.id = "menu";
    popup.popover = "auto";
    popup.setAttribute("role", "dialog");
    popup.setAttribute("aria-label", "Menu");
    popup.tabIndex = -1;
    popup.addEventListener("click", (e) => { if (e.target.closest(".buttons button")) popup.hidePopover(); });
    document.body.append(popup);
  }
  fillMenu(popup, reference, "There's nothing to do with this.");
  if (popupAnchor) popupAnchor.style.anchorName = "";
  anchor.style.anchorName = "--menu-anchor";
  popupAnchor = anchor;
  popup.showPopover();
  popup.focus({preventScroll: true});
}
