import {$, element} from "./dom.js";
import {on} from "./events.js";
import {fillStandingMenu} from "./menus.js";
import {showPage} from "./sidebar.js";
import {referenceAt} from "./lib/references.js";
import {setTitles, fullTitle, displayText} from "./refs.js";
import {renameReferences} from "./format.js";
import {threadAddress} from "./messages.js";
import {profileElements} from "./profile.js";
import {hueOf} from "./people.js";

// A thread is the page of a reference, like "(Post 7)". The rules define the page as the
// reference's menu followed by the page's own sections. A post's page ends with the
// thread's messages and a box to reply (see rules/32-threads.nom). The address of a
// thread's page is "#" and the reference, like "#(Post%207)".
//
// The page has two kinds of pages, and the body's data-page says which one is showing.
// "home" is the page at "#", which shows the feeds (see feeds.js). "thread" is the page of a
// reference, like a post or a person. A person's page has the direct messages with the
// person (see rules/27-direct-messages.nom).

// The thread that's showing, or null for the home page
export let thread = null;

// Set the titles of references (see Game:titles), like the titles of posts. References
// show as their titles everywhere, like in the editor. The server sends every title when
// the page connects, and then each title that changes.
function receiveTitles(titles, all) {
  setTitles(Object.entries(titles && typeof titles === "object" ? titles : {}), all === true);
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

// The breadcrumb above the page: the home page, and the thread that's showing, by its
// title. A "›" separates the two.
function showThreadList() {
  const tab = (label, title, address, current) => {
    const link = element("a", "thread-tab", label, {href: address || "#", title});
    if (current) link.setAttribute("aria-current", "page");
    return link;
  };
  const tabs = [tab("Home", "The home page", "", !thread)];
  if (thread) tabs.push(element("span", "thread-separator", "›", {"aria-hidden": "true"}),
    tab(fullTitle(thread) || threadName(thread), threadName(thread), threadAddress(thread), true));
  $("thread-list").replaceChildren(...tabs);
}

// A person's page starts with the person's profile, above the person's menu. Other pages
// have no profile.
function showThreadProfile() {
  const box = $("thread-profile"), m = thread && /^\(Person "([^"]+)"\)$/.exec(thread);
  const id = m ? m[1] : null;
  box.hidden = !id;
  if (!id) return box.replaceChildren();
  box.style.setProperty("--hue", hueOf(id));
  box.replaceChildren(...profileElements(id));
}

// Set the thread and the kind of page that the address names. Returns the address, without
// the "#".
function readAddress() {
  let address;
  try { address = decodeURIComponent(location.hash.slice(1)); } catch { address = ""; }
  thread = /^\(.+\)$/.test(address) ? address : null;
  document.body.dataset.page = thread ? "thread" : "home";
  return address;
}

// Show the page that the address names: the home page or a reference's page. Going to a page
// shows the posts page if the rules page is showing.
function showThread(going = true) {
  readAddress();
  fillStandingMenu($("thread-menu"), thread);
  showThreadList();
  showThreadProfile();
  if (going) showPage("posts");
}

// After connecting, show the page that the address names
function threadsConnected() {
  // The server has no open menus for a new connection, so ask for the menu again
  fillStandingMenu($("thread-menu"), null);
  showThread(false);
}

export function initThreads() {
  on("welcome", threadsConnected);
  on("titles", (msg) => receiveTitles(msg.titles, msg.all));
  // The profiles come with the list of people. The breadcrumb shows a person's page by
  // the person's name.
  on("users", () => {
    showThreadList();
    showThreadProfile();
  });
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
