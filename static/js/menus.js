import {$, element} from "./dom.js";
import {sendMenu, sendClosedMenu} from "./connection.js";
import {widgetElements} from "./widgets.js";

// Menus that the rules define for what people click, like a message or a person (see
// Game:open_menu). The server is asked for a menu when it's opened, by the reference of
// what was clicked, and answers with a list of sections, each like a panel, {name, parts}
// or {name, error}, or with the problem, and answers again whenever that changes, until
// it's told that the menu was closed. Each request has a number, which the answers say,
// so answers for a menu that isn't open any more are left out.
let requests = 0;
const open = new Map();
// How long a menu's buttons can't be clicked after it changes, so a click that was meant
// for what was there before doesn't land on something else
const SETTLE_MS = 300;

// Ask for the menu of something, by its reference, and fill `box` with its sections when
// the answers come, or with `empty` if it has none. Without `empty`, like for the menu in
// a profile, it's left empty if there's nothing to show, or a problem. A menu that was in
// the same box, or in a box that isn't on the page any more, isn't open any more.
export function fillMenu(box, reference, empty) {
  for (const [n, menu] of open) if (menu.box === box || !menu.box.isConnected) open.delete(n);
  const request = ++requests;
  box.replaceChildren(...(empty ? [element("div", "menu-note", "…")] : []));
  if (!sendMenu(reference, request)) {
    if (empty) box.replaceChildren(element("div", "menu-note", "Not connected."));
    return;
  }
  open.set(request, {box, empty, shown: false});
}

// Close the menus in some element, like a popup that was closed, and tell the server
export function closeMenusIn(container) {
  for (const [n, menu] of open) {
    if (container.contains(menu.box)) {
      open.delete(n);
      sendClosedMenu(n);
    }
  }
}

// The server's answer to a request for a menu, or what it shows now that it changed
export function showMenu(msg) {
  const menu = open.get(msg.request);
  if (!menu) return;
  if (!menu.box.isConnected) return void open.delete(msg.request);
  const sections = Array.isArray(msg.sections) ? msg.sections : [];
  if (msg.error !== undefined && !menu.empty) menu.box.replaceChildren();
  else if (msg.error !== undefined) menu.box.replaceChildren(element("div", "problem", String(msg.error)));
  else if (!sections.length) menu.box.replaceChildren(...(menu.empty ? [element("div", "menu-note", menu.empty)] : []));
  else {
    menu.box.replaceChildren(...sections.map((section) => {
      const div = element("section", "menu-section");
      div.append(element("h3", null, String(section.name)));
      if (section.error !== undefined) div.append(element("div", "problem", String(section.error)));
      else div.append(...widgetElements(section.parts));
      return div;
    }));
  }
  if (menu.shown) settle(menu.box);
  menu.shown = true;
}

// Keep the buttons in a menu that changed from being clicked for a moment
function settle(box) {
  const buttons = [...box.querySelectorAll(".buttons button:not(:disabled)")];
  buttons.forEach((b) => b.disabled = true);
  setTimeout(() => buttons.forEach((b) => b.disabled = $("send").disabled), SETTLE_MS);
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
    // (Toggle events come later, when it might have been opened again)
    popup.addEventListener("toggle", () => { if (!popup.matches(":popover-open")) closeMenusIn(popup); });
    document.body.append(popup);
  }
  fillMenu(popup, reference, "There's nothing to do with this.");
  if (popupAnchor) popupAnchor.style.anchorName = "";
  anchor.style.anchorName = "--menu-anchor";
  popupAnchor = anchor;
  popup.showPopover();
  popup.focus({preventScroll: true});
}
