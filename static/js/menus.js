import {$, element} from "./dom.js";
import {sendMenu, sendClosedMenu} from "./connection.js";
import {widgetElements} from "./widgets.js";

// Menus that the rules define for what people click, like a message or a person (see
// Game:open_menu). The server is asked for a menu when it's opened, by the reference of
// what was clicked, and answers with a list of sections, each like a panel, {name, parts}
// or {name, error}, or with the problem, and answers again whenever that changes, until
// it's told that the menu was closed. The server keeps one menu open for each person, so
// opening another replaces it. Each request has a number, which the answers say, so
// answers for a menu that isn't open any more are left out.
let requests = 0;
// The menu that's open, as {request, box, empty, shown}, or null
let current = null;
// How long a menu's buttons can't be clicked after it changes, so a click that was meant
// for what was there before doesn't land on something else
const SETTLE_MS = 300;

// Ask for the menu of something, by its reference, and fill `box` with its sections when
// the answers come, or with `empty` if it has none. Without `empty`, like for the menu in
// a profile, it's left empty if there's nothing to show, or a problem.
export function fillMenu(box, reference, empty) {
  const request = ++requests;
  current = null;
  box.replaceChildren(...(empty ? [element("div", "menu-note", "…")] : []));
  if (!sendMenu(reference, request)) {
    if (empty) box.replaceChildren(element("div", "menu-note", "Not connected."));
    return;
  }
  current = {request, box, empty, shown: false};
}

// Close the menu if it's in some element, like a popup that was closed, and tell the server
function closeMenuIn(container) {
  if (!current || !container.contains(current.box)) return;
  sendClosedMenu(current.request);
  current = null;
}

// The server's answer to a request for a menu, or what it shows now that it changed
export function showMenu(msg) {
  const menu = current;
  if (!menu || menu.request !== msg.request) return;
  if (!menu.box.isConnected) return void (current = null);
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

// A popup with the id `id` (see #menu and #profile in base.css), which show(anchor) puts
// beside what was clicked, by the anchor name `anchorName`. It's a popover, so clicking
// outside it or pressing Escape closes it, and so does clicking a button in it that
// `closers` selects (but not a reference in it, which can open another menu). Closing it
// closes the menu in it.
export function popup(id, anchorName, closers) {
  const node = element("div");
  node.id = id;
  node.popover = "auto";
  node.setAttribute("role", "dialog");
  node.tabIndex = -1;
  node.addEventListener("click", (e) => { if (e.target.closest(closers)) node.hidePopover(); });
  // (Toggle events come later, when it might have been opened again)
  node.addEventListener("toggle", () => { if (!node.matches(":popover-open")) closeMenuIn(node); });
  document.body.append(node);
  let anchored = null;
  const show = (anchor) => {
    if (anchored) anchored.style.anchorName = "";
    anchor.style.anchorName = anchorName;
    anchored = anchor;
    node.showPopover();
  };
  return {node, show};
}

// The popup with a menu, beside `anchor`, what was clicked, which its sections' buttons close
let menuPopup = null;
export function openMenu(reference, anchor) {
  if (!menuPopup) {
    menuPopup = popup("menu", "--menu-anchor", ".buttons button");
    menuPopup.node.setAttribute("aria-label", "Menu");
  }
  fillMenu(menuPopup.node, reference, "There's nothing to do with this.");
  menuPopup.show(anchor);
  menuPopup.node.focus({preventScroll: true});
}
