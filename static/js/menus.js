import {element} from "./dom.js";
import {on} from "./events.js";
import {online, sendJSON} from "./connection.js";
import {widgetElements, patchChildren, patchWidgets} from "./widgets.js";
import {pageAddress, ruleNumber} from "./address.js";
import {fullTitle} from "./refs.js";

// Menus that the rules define for clicked things, like a message or a person (see
// Game:open_menu). When a menu opens, the page asks the server for the menu by the
// clicked thing's reference. The server answers with a list of sections or with a
// problem. Each section is like a panel, and the section format is {name, parts, page} or
// {name, error, page}. `page` is true only for the sections of a page that aren't in the
// menu. The server answers again whenever the menu changes, until the page says that it
// was closed. The server keeps one open menu for each person, so opening another menu
// replaces the open one. Each request has a number, and the answers include it. So the
// page ignores answers for a menu that isn't open any more.
let requests = 0;
// The open menu, or null. The format is {request, box, empty, shown}.
let current = null;
// The menu at the top of a reference's page (see pages.js), or null. The format is {box,
// reference}. The server keeps one open menu for each person, so closeMenuIn asks for
// this menu again when a popup's menu closes.
let standing = null;
// How long a menu's buttons stay disabled after it changes. The delay keeps a click that
// was meant for the old buttons from landing on a new button.
const SETTLE_MS = 300;

// Ask for the menu of something by the thing's reference. Fill `box` with the menu's
// sections when the answers come, or with `empty` if it has none. Without `empty`, like
// for the menu in a profile, the box stays empty if the menu has nothing to show or has a
// problem. With `settleFirst`, the menu's buttons settle (see settle) when it first
// shows, not only when it changes.
export function fillMenu(box, reference, empty, settleFirst = false) {
  box.replaceChildren(...(empty ? [element("div", "menu-note", "…")] : []));
  askForMenu(box, reference, empty, settleFirst);
}

// Ask for the menu of something like fillMenu does, but keep the box's contents until the
// answers come. The box at the top of a reference's page gets the thing's page, which has
// the menu's sections and then the page's own sections (see Kernel:menu).
function askForMenu(box, reference, empty, settleFirst = false) {
  const request = ++requests;
  current = null;
  const page = Boolean(standing && standing.box === box);
  // The server answers with {type="menu", request} (see showMenu)
  if (!sendJSON({menu: reference, request, page})) {
    if (empty) box.replaceChildren(element("div", "menu-note", "Not connected."));
    return;
  }
  current = {request, box, empty, shown: settleFirst};
}

// If the open menu is inside `container`, like a popup that was closed, close it and tell
// the server. The menu at the top of a reference's page keeps its old contents while the
// page asks for the menu again. Emptying the menu would shrink the log, and then Firefox
// would lose the log's scroll position.
function closeMenuIn(container) {
  if (!current || !container.contains(current.box)) return;
  // The server stops sending updates to the menu, and doesn't answer
  sendJSON({closed_menu: current.request});
  current = null;
  if (standing && standing.box.isConnected) askForMenu(standing.box, standing.reference);
}

// Show the menu of a page's topic at the top of the page. Show nothing if the page has no
// topic.
export function fillStandingMenu(box, reference) {
  if (standing && standing.box === box && standing.reference === reference) return;
  standing = reference ? {box, reference} : null;
  if (standing) return fillMenu(box, reference);
  // Tell the server to stop sending updates to the old menu
  closeMenuIn(box);
  box.replaceChildren();
}

// A section of a menu, with its name above its widgets
function sectionElement(section) {
  const shown = section.error !== undefined
    ? [element("div", "problem", String(section.error))] : widgetElements(section.parts);
  return element("section", "menu-section", [element("h3", null, String(section.name)), ...shown]);
}

// Show a reference's page. The page doesn't show the sections' names. A run of sections
// that have only buttons, like a post's reactions and its other actions, is one row of
// buttons. The other sections are blocks of their own, like a post's byline and body, and
// the page's replies with the box to reply. Each block keeps its element, and the element
// keeps the widgets that didn't change, so the text that someone is typing in the box to
// reply survives a new message.
function showPageMenu(box, sections) {
  const blocks = [];
  let actions = null;
  for (const section of sections) {
    const parts = Array.isArray(section.parts) ? section.parts : [];
    if (section.error === undefined && parts.length && parts.every((part) => part.kind === "button")) {
      if (!actions) blocks.push(actions = {key: `actions ${blocks.length}`, cls: "menu-actions", parts: []});
      actions.parts.push(...parts);
      continue;
    }
    actions = null;
    const shown = section.error !== undefined ? [{kind: "text", text: String(section.error)}] : parts;
    blocks.push({key: `${section.page ? "page" : "menu"} ${section.name}`, cls: "menu-section", parts: shown});
  }
  const fill = (node, block) => {
    patchWidgets(node, block.parts);
    return node;
  };
  patchChildren(box, blocks, (block) => fill(element(block.cls === "menu-section" ? "section" : "div", block.cls),
    block), (block) => block.key, (node, _old, block) => fill(node, block));
}

// Go to the page that a section of the standing page redirects to. Returns true if the page
// is going. A redirect to the page that's showing does nothing.
function redirectTo(sections) {
  for (const section of sections) {
    for (const part of Array.isArray(section.parts) ? section.parts : []) {
      if (part.kind !== "redirect" || typeof part.reference !== "string") continue;
      const address = pageAddress(part.reference);
      if (location.hash === address) return false;
      location.replace(address);
      return true;
    }
  }
  return false;
}

// Show the server's answer to a request for a menu, or the menu's new contents after a
// change
function showMenu(msg) {
  const menu = current;
  if (!menu || menu.request !== msg.request) return;
  if (!menu.box.isConnected) return void (current = null);
  const sections = Array.isArray(msg.sections) ? msg.sections : [];
  const replace = (...nodes) => menu.box.replaceChildren(...nodes);
  if (msg.error !== undefined && !menu.empty) replace();
  else if (msg.error !== undefined) replace(element("div", "problem", String(msg.error)));
  else if (!sections.length) replace(...(menu.empty ? [element("div", "menu-note", menu.empty)] : []));
  else if (standing && menu.box === standing.box && redirectTo(sections)) return;
  else if (standing && menu.box === standing.box) showPageMenu(menu.box, sections);
  // A changed menu keeps the sections that didn't change
  else patchChildren(menu.box, sections, sectionElement);
  if (menu.shown) settle(menu.box);
  menu.shown = true;
}

// Disable the buttons in a changed menu for a moment. The buttons keep their normal look
// (see .settling in base.css), since they aren't unavailable.
function settle(box) {
  const buttons = [...box.querySelectorAll(".buttons button:not(:disabled)")];
  buttons.forEach((b) => { b.disabled = true; b.classList.add("settling"); });
  setTimeout(() => buttons.forEach((b) => {
    b.disabled = !online && "needsConnection" in b.dataset;
    b.classList.remove("settling");
  }), SETTLE_MS);
}

// The open popup, or null. Popups are popovers, and popovers close each other, so only one
// popup is open at a time. The format is {node, anchor, byHover}. `anchor` is the element
// that the popup is beside. `byHover` is whether hovering opened the popup (see onHover).
// hoverTimer is the timer that opens or closes a popup for hovering.
let shown = null, hoverTimer = 0;

// A popup with the id `id` (see #menu and #profile in base.css). show(anchor, hover) puts
// the popup beside the clicked or hovered element by the anchor name `anchorName`. The
// popup is a popover, so clicking outside it or pressing Escape closes it. Clicking a
// button inside the popup that `closers` selects also closes it. Closing the popup closes
// the menu inside it. A popup that hovering opened closes when the pointer leaves both the
// popup and the anchor, unless a click opened it again.
export function popup(id, anchorName, closers) {
  const node = element("div", null, {id, popover: "auto", role: "dialog", tabIndex: -1});
  node.addEventListener("click", (e) => { if (e.target.closest(closers)) node.hidePopover(); });
  // Toggle events come later, when the popup might have opened again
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

// HOVER_MS is how long the pointer has to stay over an element before its popup opens.
// LEAVE_MS is how long the popup stays open after the pointer leaves both the element and
// the popup.
const HOVER_MS = 400, LEAVE_MS = 300;

// Close the popup soon, if hovering opened it
function closeSoon() {
  if (!shown || !shown.byHover) return;
  clearTimeout(hoverTimer);
  const {node} = shown;
  hoverTimer = setTimeout(() => node.hidePopover(), LEAVE_MS);
}

// Call open(node) to open a popup beside a node that `selector` selects when a mouse hovers
// over the node. Clicking the node still opens the popup, like on a touch screen. A node
// inside a popup, like a menu, only opens a popup when clicked, so that a popup doesn't
// move while the pointer crosses it.
export function onHover(selector, open) {
  // The node that a pointer event entered or left, or null if the pointer only moved
  // between the node's children
  const crossed = (e) => {
    const node = e.target.closest(selector);
    return e.pointerType === "mouse" && node && !node.contains(e.relatedTarget) ? node : null;
  };
  document.addEventListener("pointerover", (e) => {
    const node = crossed(e);
    if (!node || node.closest("[popover]")) return;
    clearTimeout(hoverTimer);
    if (!isShownBeside(node)) hoverTimer = setTimeout(() => open(node), HOVER_MS);
  });
  document.addEventListener("pointerout", (e) => {
    if (!crossed(e)) return;
    clearTimeout(hoverTimer);
    closeSoon();
  });
}

// The popup with a menu, beside `anchor`. `anchor` is the clicked or hovered element. The
// menu's sections come first. A link to the reference's page comes last if the reference
// has a title, like a post, or is a person, whose page has the direct messages (see
// pages.js). The buttons in the menu's sections and the link close the popup. The buttons
// settle when hovering opens the popup, since it can open under a pointer that's passing
// by.
let menuPopup = null, menuBox = null, discussLink = null;
export function openMenu(reference, anchor, hover = false) {
  if (!menuPopup) {
    menuPopup = popup("menu", "--menu-anchor", ".buttons button, .discuss");
    menuPopup.node.setAttribute("aria-label", "Menu");
    menuBox = element("div", "menu-box");
    discussLink = element("a", "discuss", "");
    discussLink.addEventListener("click", () => showAgain(discussLink.getAttribute("href")));
    menuPopup.node.append(menuBox, discussLink);
  }
  if (!isShownBeside(anchor)) {
    fillMenu(menuBox, reference, "There's nothing to do with this.", hover);
    discussLink.href = pageAddress(reference);
    discussLink.textContent = ruleNumber(reference) ? "📜 Show in the rules"
      : reference.startsWith("(Person ") ? "✉️ Send a message" : "💬 Read and reply";
    discussLink.classList.toggle("hidden", fullTitle(reference) === undefined && !reference.startsWith("(Person "));
  }
  menuPopup.show(anchor, hover);
  if (!hover) menuPopup.node.focus({preventScroll: true});
}

const OPENS_MENU = ".ref-pill, .opens-menu";

// A reference inside a popup's menu goes to the reference's page, since a menu that opens
// over a menu would only stack previews. A page's standing menu is the page's own content,
// like a post and its replies, so a reference there opens a menu.
const INSIDE_MENU = ".menu-box, .profile-menu";

// Show the page of an address again, if the address is the one that's showing. Setting the
// same address doesn't make the browser say that the address changed.
const showAgain = (address) => location.hash === address && window.dispatchEvent(new window.Event("hashchange"));

// Go to a reference's page and close the popup that has the reference
function goToPage(pill) {
  const address = pageAddress(pill.dataset.ref);
  if (!showAgain(address)) location.hash = address;
  pill.closest("[popover]")?.hidePopover();
}

export function initMenus() {
  on("menu", showMenu);
  // A reference's pill (see referenceNode in format.js) opens the reference's menu when
  // it's clicked or hovered over, or when Enter or Space is pressed on it. So do a
  // message's time and the message's "⋯" button (see message in widgets.js). Inside a
  // menu, clicking or pressing a key goes to the reference's page, and hovering does
  // nothing.
  const activate = (pill) => pill.closest(INSIDE_MENU) ? goToPage(pill) : openMenu(pill.dataset.ref, pill);
  document.addEventListener("click", (e) => {
    const pill = e.target.closest(OPENS_MENU);
    if (pill) activate(pill);
  });
  document.addEventListener("keydown", (e) => {
    const pill = (e.key === "Enter" || e.key === " ") && e.target.closest(OPENS_MENU);
    if (!pill) return;
    e.preventDefault();
    activate(pill);
  });
  onHover(OPENS_MENU, (pill) => { if (!pill.closest(INSIDE_MENU)) openMenu(pill.dataset.ref, pill, true); });
}
