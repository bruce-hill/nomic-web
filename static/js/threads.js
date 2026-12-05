import {$, element} from "./dom.js";
import {on} from "./events.js";
import {fillStandingMenu} from "./menus.js";
import {showPage} from "./sidebar.js";
import {referenceAt} from "./lib/references.js";
import {setTitles, fullTitle, displayText} from "./refs.js";
import {renameReferences} from "./format.js";
import {personInAddress, showMessages, leftMessages} from "./direct_messages.js";
import {threadAddress} from "./messages.js";

// A thread is the page of a reference, like "(Post 7)". The page is the reference's menu,
// which the rules define, and which ends with the thread's messages and a box to reply
// (see rules/32-threads.nom). The address of a thread's page is "#" and the reference,
// like "#(Post%207)".
//
// The page has three kinds of pages, and the body's data-page says which one is showing.
// "home" is the page at "#", which shows the feeds (see feeds.js). "thread" is a thread's
// page. "messages" is the Messages page, at an address that starts with "#messages" (see
// direct_messages.js).

// The thread that's showing, or null for the home page
export let thread = null;

// Set the titles of references (see Game:titles), like the titles of posts. References
// show as their titles everywhere, like in the editor. The server sends the titles again
// when a title changes.
function receiveTitles(titles) {
  setTitles(Object.entries(titles && typeof titles === "object" ? titles : {}));
  renameReferences();
  showThreadList();
}

// The name of a thread, like "📝 Proposal 7". The thread can come before the clickable
// actions that the rules define (see setClickables in lib/references.js). Until then, the
// reference's kind is its first word.
function threadName(reference) {
  const ref = referenceAt(reference, 0) || {text: reference, kind: reference.slice(1).split(" ")[0], args: []};
  return displayText(ref);
}

// The list above the page: the home page, and the thread that's showing, by its title
function showThreadList() {
  const tab = (label, title, address, current) => {
    const link = element("a", "thread-tab", label, {href: address || "#", title});
    if (current) link.setAttribute("aria-current", "page");
    return link;
  };
  const tabs = [tab("Home", "The home page", "", !thread)];
  if (thread) tabs.push(tab(fullTitle(thread) || threadName(thread), threadName(thread), threadAddress(thread), true));
  $("thread-list").replaceChildren(...tabs);
}

// Set the thread and the kind of page that the address names. Returns the address, without
// the "#".
function readAddress() {
  let address;
  try { address = decodeURIComponent(location.hash.slice(1)); } catch { address = ""; }
  thread = /^\(.+\)$/.test(address) ? address : null;
  document.body.dataset.page = personInAddress(address) !== null ? "messages" : thread ? "thread" : "home";
  return address;
}

// Leave the Messages page for another page that a button in the header shows. The address
// goes back to the home page's address without showing the home page.
function leaveMessages() {
  if (personInAddress(readAddress()) === null) return;
  history.replaceState(null, "", location.pathname + location.search);
  readAddress();
  leftMessages();
}

// Show the page that the address names: the home page, a thread's page or the Messages page.
// Going to a page shows the chat page if the rules page is showing.
function showThread(going = true) {
  const address = readAddress();
  if (personInAddress(address) !== null) return showMessages(address);
  leftMessages();
  fillStandingMenu($("thread-menu"), thread);
  showThreadList();
  if (going) showPage("chat");
}

// After connecting, show the page that the address names
function threadsConnected() {
  // The server has no open menus for a new connection, so ask for the menu again
  fillStandingMenu($("thread-menu"), null);
  showThread(false);
}

export function initThreads() {
  on("welcome", threadsConnected);
  // The views in the header don't include the Messages page (see sidebar.js)
  on("view chosen", leaveMessages);
  on("titles", (msg) => receiveTitles(msg.titles));
  window.addEventListener("hashchange", () => showThread());
  // The site title goes to the home page, even from the rules page or the home page
  // itself
  $("site-title").addEventListener("click", (e) => {
    e.preventDefault();
    if (location.hash.length > 1) location.hash = "";
    else showThread();
  });
  readAddress();
  showThreadList();
}
