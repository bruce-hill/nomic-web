import {$, element} from "./dom.js";
import {on, emit} from "./events.js";
import {fillStandingMenu} from "./menus.js";
import {showPage} from "./sidebar.js";
import {referenceAt} from "./lib/references.js";
import {setTitles, fullTitle, displayText} from "./refs.js";
import {renameReferences} from "./format.js";
import {pageAddress, ruleNumber} from "./address.js";
import {profileElements} from "./profile.js";
import {hueOf} from "./people.js";

// A reference's page, like the page of "(Post 7)", comes from the rules. The rules define
// the page as the reference's menu followed by the page's own sections. A post's page
// ends with the post's replies and a box to reply (see rules/32-post-pages.nom). The
// address of a reference's page is "#" and the reference, like "#(Post%207)".
//
// The page has two kinds of pages, and the body's data-page says which one is showing.
// "home" is the page at "#", which shows the feeds (see feeds.js). "reference" is the
// page of a reference, like a post or a person. A person's page has the direct messages
// with the person (see rules/27-direct-messages.nom).

// The reference whose page is showing, or null for the home page
export let pageReference = null;

// Set the titles of references (see Game:titles), like the titles of posts. References
// show as their titles everywhere, like in the editor. The server sends every title when
// the page connects, and then each title that changes.
function receiveTitles(titles, all) {
  setTitles(Object.entries(titles && typeof titles === "object" ? titles : {}), all === true);
  renameReferences();
  showBreadcrumb();
}

// The name of a reference's page, like "📝 Proposal 7". The page can come before the
// clickable actions that the rules define (see setClickables in lib/references.js). Until
// then, the reference's kind is its first word.
function pageName(reference) {
  const ref = referenceAt(reference, 0) || {text: reference, kind: reference.slice(1).split(" ")[0], args: []};
  return displayText(ref);
}

// The breadcrumb above the page: the home page, and the reference's page that's showing,
// by its title. A "›" separates the two.
function showBreadcrumb() {
  const tab = (label, title, address, current) => {
    const link = element("a", "crumb", label, {href: address || "#", title});
    if (current) link.setAttribute("aria-current", "page");
    return link;
  };
  const tabs = [tab("Home", "The home page", "", !pageReference)];
  if (pageReference) tabs.push(element("span", "crumb-separator", "›", {"aria-hidden": "true"}),
    tab(fullTitle(pageReference) || pageName(pageReference), pageName(pageReference), pageAddress(pageReference), true));
  $("breadcrumb").replaceChildren(...tabs);
}

// A person's page starts with the person's profile, above the person's menu. Other pages
// have no profile.
function showPageProfile() {
  const box = $("page-profile"), m = pageReference && /^\(Person "([^"]+)"\)$/.exec(pageReference);
  const id = m ? m[1] : null;
  box.hidden = !id;
  if (!id) return box.replaceChildren();
  box.style.setProperty("--hue", hueOf(id));
  box.replaceChildren(...profileElements(id));
}

// Set the reference and the kind of page that the address names. Returns the address,
// without the "#".
function readAddress() {
  let address;
  try { address = decodeURIComponent(location.hash.slice(1)); } catch { address = ""; }
  pageReference = /^\(.+\)$/.test(address) && !ruleNumber(address) ? address : null;
  document.body.dataset.page = pageReference ? "reference" : "home";
  return address;
}

// Show the page that the address names: the home page or a reference's page. Going to a
// page shows the posts page if the rules page is showing.
function showReferencePage(going = true) {
  const address = readAddress(), rule = ruleNumber(address);
  fillStandingMenu($("page-menu"), pageReference);
  showBreadcrumb();
  showPageProfile();
  if (rule) emit("rule address", rule);
  else if (going) showPage("posts");
}

// After connecting, show the page that the address names
function pagesConnected() {
  // The server has no open menus for a new connection, so ask for the menu again
  fillStandingMenu($("page-menu"), null);
  showReferencePage(false);
}

export function initPages() {
  on("welcome", pagesConnected);
  on("titles", (msg) => receiveTitles(msg.titles, msg.all));
  // The profiles come with the list of people. The breadcrumb shows a person's page by
  // the person's name.
  on("users", () => {
    showBreadcrumb();
    showPageProfile();
  });
  window.addEventListener("hashchange", () => showReferencePage());
  // The site title goes to the home page, even from the rules page or the home page
  // itself
  $("site-title").addEventListener("click", (e) => {
    e.preventDefault();
    if (location.hash.length > 1) location.hash = "";
    else showReferencePage();
  });
  readAddress();
  showBreadcrumb();
}
