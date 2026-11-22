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
// The menu at the top of a thread's page (see threads.js), as {box, reference}, or null,
// which is asked for again when a popup's menu closes, since the server keeps one open
let standing = null;
// How long a menu's buttons can't be clicked after it changes, so a click that was meant
// for what was there before doesn't land on something else
const SETTLE_MS = 300;

// Ask for the menu of something, by its reference, and fill `box` with its sections when
// the answers come, or with `empty` if it has none. Without `empty`, like for the menu in
// a profile, it's left empty if there's nothing to show, or a problem. With `settleFirst`,
// its buttons settle (see settle) when it's first shown, not only when it changes.
export function fillMenu(box, reference, empty, settleFirst = false) {
  const request = ++requests;
  current = null;
  box.replaceChildren(...(empty ? [element("div", "menu-note", "…")] : []));
  if (!sendMenu(reference, request)) {
    if (empty) box.replaceChildren(element("div", "menu-note", "Not connected."));
    return;
  }
  current = {request, box, empty, shown: settleFirst};
}

// Close the menu if it's in some element, like a popup that was closed, and tell the server
function closeMenuIn(container) {
  if (!current || !container.contains(current.box)) return;
  sendClosedMenu(current.request);
  current = null;
  if (standing && standing.box.isConnected) fillMenu(standing.box, standing.reference);
}

// Show the menu of what a thread is about at the top of its page, or nothing if it isn't
// about anything
export function fillStandingMenu(box, reference) {
  if (standing && standing.box === box && standing.reference === reference) return;
  standing = reference ? {box, reference} : null;
  if (standing) return fillMenu(box, reference);
  // The server stops working out the menu that was there
  closeMenuIn(box);
  box.replaceChildren();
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

// The popup that's open (popups are popovers, which close each other, so only one is), as
// {node, anchor, byHover}: what it's beside, and whether hovering opened it (see onHover),
// or null; and the timer that opens or closes one for hovering
let shown = null, hoverTimer = 0;

// A popup with the id `id` (see #menu and #profile in base.css), which show(anchor, hover)
// puts beside what was clicked or hovered over, by the anchor name `anchorName`. It's a
// popover, so clicking outside it or pressing Escape closes it, and so does clicking a
// button in it that `closers` selects (but not a reference in it, which can open another
// menu). Closing it closes the menu in it. One that hovering opened closes when the pointer
// leaves it and what it's beside, unless it's clicked open.
export function popup(id, anchorName, closers) {
  const node = element("div");
  node.id = id;
  node.popover = "auto";
  node.setAttribute("role", "dialog");
  node.tabIndex = -1;
  node.addEventListener("click", (e) => { if (e.target.closest(closers)) node.hidePopover(); });
  // (Toggle events come later, when it might have been opened again)
  node.addEventListener("toggle", () => {
    if (node.matches(":popover-open")) return;
    closeMenuIn(node);
    if (shown && shown.node === node) shown = null;
  });
  node.addEventListener("pointerenter", () => clearTimeout(hoverTimer));
  node.addEventListener("pointerleave", (e) => { if (e.pointerType === "mouse") closeSoon(); });
  document.body.append(node);
  let anchored = null;
  const show = (anchor, hover = false) => {
    clearTimeout(hoverTimer);
    const again = isShownBeside(anchor);
    if (anchored) anchored.style.anchorName = "";
    anchor.style.anchorName = anchorName;
    anchored = anchor;
    if (!node.matches(":popover-open")) node.showPopover();
    shown = {node, anchor, byHover: hover && (!again || shown.byHover)};
  };
  return {node, show};
}

// Whether a popup is open beside something
export const isShownBeside = (anchor) => !!shown && shown.anchor === anchor && shown.node.matches(":popover-open");

// How long the pointer has to stay over something before its popup opens, and how long
// after it leaves that and the popup that the popup closes
const HOVER_MS = 400, LEAVE_MS = 300;

// Close the popup soon, if hovering opened it
function closeSoon() {
  if (!shown || !shown.byHover) return;
  clearTimeout(hoverTimer);
  const {node} = shown;
  hoverTimer = setTimeout(() => node.hidePopover(), LEAVE_MS);
}

// Call open() to open a popup beside `node` when a mouse hovers over it, which still opens
// it when it's clicked, like on a touch screen. One in a popup, like a menu, only opens
// when it's clicked, so that a popup doesn't move while the pointer crosses it.
export function onHover(node, open) {
  node.addEventListener("pointerenter", (e) => {
    if (e.pointerType !== "mouse" || node.closest("[popover]")) return;
    clearTimeout(hoverTimer);
    if (!isShownBeside(node)) hoverTimer = setTimeout(open, HOVER_MS);
  });
  node.addEventListener("pointerleave", (e) => {
    if (e.pointerType !== "mouse") return;
    clearTimeout(hoverTimer);
    closeSoon();
  });
}

// The popup with a menu, beside `anchor`, what was clicked or hovered over, which its
// sections' buttons close. Its buttons settle when hovering opens it, since it can open
// under a pointer that's passing by.
let menuPopup = null;
export function openMenu(reference, anchor, hover = false) {
  if (!menuPopup) {
    menuPopup = popup("menu", "--menu-anchor", ".buttons button");
    menuPopup.node.setAttribute("aria-label", "Menu");
  }
  if (!isShownBeside(anchor)) fillMenu(menuPopup.node, reference, "There's nothing to do with this.", hover);
  menuPopup.show(anchor, hover);
  if (!hover) menuPopup.node.focus({preventScroll: true});
}

// Open the menu of something (by its reference) when a mouse hovers over `node`
export const menuOnHover = (node, reference) => onHover(node, () => openMenu(reference, node, true));
