import {$, element, load, save} from "./dom.js";
import {on} from "./events.js";
import {showFeed} from "./log.js";
import {fillStandingMenu} from "./menus.js";
import {showPage} from "./sidebar.js";
import {referenceAt} from "./lib/references.js";
import {setTitles, fullTitle, displayText} from "./refs.js";
import {renameReferences} from "./format.js";
import {personInAddress, showMessages, leftMessages} from "./direct_messages.js";
import {threadAddress} from "./messages.js";

// Threads are discussions. Each thread is about a reference, like "(Post 7)" (see (post
// $message to $people in $thread) in KERNEL.md). Each thread has a page. The top of the
// page shows the reference's menu, like the post and the vote on its proposal. The
// thread's messages come below the menu, and typed text goes to the thread. The list
// above the log has the home page and the threads, with the most recently active ones
// first. The list marks the threads with unseen messages. The address of a thread's page
// is "#" and the reference, like "#(Post%207)".
//
// The page has three kinds of pages, and the body's data-page says which one is showing.
// "home" is the page at "#", which shows the feeds (see feeds.js). "thread" is a thread's
// page. "messages" is the Messages page, at an address that starts with "#messages" (see
// direct_messages.js).

// A summary of the messages in each thread that the person can read, keyed by the
// thread's reference (see Game:threads). The summary format is {last, count, time,
// first_from, last_from}.
const summaries = new Map();
// The thread that's showing, or null for the home page
export let thread = null;
// The last seen message in each thread, keyed by the thread
const seen = JSON.parse(load("nomic-seen-threads") || "{}");

// The summary of a thread's messages, or undefined (see Game:threads)
export const threadSummary = (reference) => summaries.get(reference);

// Set the summaries of the threads, and the titles of references (see Game:titles), like
// the titles of posts. References show as their titles everywhere, like in the editor.
// The server sends the threads and titles again when a title changes.
function setThreads(list, titles) {
  summaries.clear();
  for (const t of Array.isArray(list) ? list : []) summaries.set(t.thread, t);
  setTitles(Object.entries(titles && typeof titles === "object" ? titles : {}));
  renameReferences();
  showThreadList();
}

// Record that a message came in a thread. The message is now the thread's last message. A
// message for everyone also counts in the thread's summary, if the summary doesn't count
// it yet. If the thread is showing, the person has seen the message.
function threadMessage(msg) {
  if (!Number.isInteger(msg.id)) return;
  const key = msg.thread;
  if (!key) return;
  if (!summaries.has(key)) summaries.set(key, {last: 0, count: 0});
  const summary = summaries.get(key);
  if (msg.id > summary.last) {
    summary.last = msg.id;
    if (!msg.private) {
      if (!summary.count) summary.first_from = msg.from;
      Object.assign(summary, {count: summary.count + 1, time: msg.time, last_from: msg.from});
    }
  }
  if (key === thread) markSeen();
  showThreadList();
}

function markSeen() {
  if (!thread || !summaries.has(thread)) return;
  seen[thread] = summaries.get(thread).last;
  save("nomic-seen-threads", JSON.stringify(seen));
}

// A thread without messages, like a post without a body, has nothing to see
const unseen = (t) => summaries.get(t).count > 0 && summaries.get(t).last > (seen[t] || 0);

// The name of a thread, like "📝 Proposal 7". The threads can come before the clickable
// actions that the rules define (see setClickables in lib/references.js). Until then, the
// reference's kind is its first word.
function threadName(reference) {
  const ref = referenceAt(reference, 0) || {text: reference, kind: reference.slice(1).split(" ")[0], args: []};
  return displayText(ref);
}

// The threads to list, with the most recently active ones first. A thread without a title
// isn't listed, since the rules hid it (see Game:has_thread). A thread that's showing is
// listed even before it has messages.
function listedThreads() {
  const threads = [...summaries.keys()].filter((t) => fullTitle(t) !== undefined || t === thread);
  if (thread && !summaries.has(thread)) threads.unshift(thread);
  const last = (t) => summaries.has(t) ? summaries.get(t).last : Infinity;
  return threads.sort((a, b) => last(b) - last(a));
}

// The list above the log. The list has the home page and then the threads (see
// listedThreads). Each thread shows as the title of its reference. The list marks the
// threads with unseen messages. The short name of the reference shows when someone hovers
// over a thread's title.
function showThreadList() {
  const tab = (label, title, address, current, isUnseen) => {
    const link = element("a", "thread-tab" + (isUnseen ? " unseen" : ""), label);
    link.href = address || "#";
    link.title = title;
    if (current) link.setAttribute("aria-current", "page");
    return link;
  };
  const threads = listedThreads();
  $("thread-list").replaceChildren(tab("Home", "The home page", "", !thread, false),
    ...threads.map((t) => tab(fullTitle(t) || threadName(t), threadName(t), threadAddress(t),
      t === thread, summaries.has(t) && unseen(t))));
}

// Set the thread and the kind of page that the address names. Returns the address, without
// the "#".
function readAddress() {
  // The server checks that the thread is about something clickable (see Game:submit)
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
  showFeed(thread);
  markSeen();
  showThreadList();
  if (going) showPage("chat");
}

// After connecting, show the page that the address names. The server sends the recent
// messages of every thread (see Game:recent).
function threadsConnected() {
  // The server has no open menus for a new connection, so ask for the menu at the top again
  fillStandingMenu($("thread-menu"), null);
  showThread(false);
}

export function initThreads() {
  on("welcome", threadsConnected);
  // The views in the header don't include the Messages page (see sidebar.js)
  on("view chosen", leaveMessages);
  on("threads", (msg) => setThreads(msg.threads, msg.titles));
  on("message", (msg) => { if (msg.kind === "chat" || msg.kind === "announce") threadMessage(msg); });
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
