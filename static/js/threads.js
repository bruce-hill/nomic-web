import {$, element, load, save} from "./dom.js";
import {feedOf, showFeed, showHistory} from "./log.js";
import {sendHistory} from "./connection.js";
import {fillStandingMenu} from "./menus.js";
import {showPage} from "./sidebar.js";
import {setTitles, fullTitle, displayText, referenceAt} from "./refs.js";
import {renameReferences} from "./format.js";

// Threads are discussions apart from the general chat. Each thread is about a reference,
// like "(Proposal 7)" (see (post $message to $people in $thread) in KERNEL.md). Each
// thread has a page. The top of the page shows the reference's menu, like the proposal
// and the vote on it. The thread's messages come below the menu, and typed text goes to
// the thread. The list above the log has the general chat and the threads, with the most
// recently active ones first. The list marks the threads with unseen messages. The address
// of a thread's page is "#" and the reference, like "#(Proposal%207)".

// The last message in each thread that the person can read, keyed by the thread's
// reference (see Game:threads)
const last = new Map();
// The thread that's showing, or null for the general chat
export let thread = null;
// The last seen message in each thread, keyed by the thread
const seen = JSON.parse(load("nomic-seen-threads") || "{}");

// The address of a thread's page
export const threadAddress = (reference) => "#" + encodeURIComponent(reference);

// Set the threads and the titles of references (see Game:titles), like the titles of
// proposals. References show as their titles everywhere, like in the editor. The server
// sends the threads and titles again when a title changes.
export function setThreads(list, titles) {
  last.clear();
  for (const t of Array.isArray(list) ? list : []) last.set(t.thread, t.last);
  setTitles(Object.entries(titles && typeof titles === "object" ? titles : {}));
  renameReferences();
  showThreadList();
}

// Record that a message came in a thread. The message is now the thread's last message. If
// the thread is showing, the person has seen the message.
export function threadMessage(msg) {
  if (!Number.isInteger(msg.id)) return;
  last.set(msg.thread, Math.max(last.get(msg.thread) || 0, msg.id));
  if (msg.thread === thread) markSeen();
  showThreadList();
}

function markSeen() {
  if (!thread || !last.has(thread)) return;
  seen[thread] = last.get(thread);
  save("nomic-seen-threads", JSON.stringify(seen));
}

// The name of a thread, like "📝 Proposal 7"
function threadName(reference) {
  const ref = referenceAt(reference, 0);
  return ref ? displayText(ref) : reference;
}

// The list above the log. The list has the general chat and then the threads, with the
// most recently active ones first. A thread that's showing is in the list even before it
// has messages. The list marks the threads with unseen messages. The reference's title
// shows when someone hovers over a thread's name.
function showThreadList() {
  const tab = (label, title, address, current, unseen) => {
    const link = element("a", "thread-tab" + (unseen ? " unseen" : ""), label);
    link.href = address || "#";
    link.title = title;
    if (current) link.setAttribute("aria-current", "page");
    return link;
  };
  const threads = [...last.keys()];
  if (thread && !last.has(thread)) threads.unshift(thread);
  threads.sort((a, b) => (last.get(b) || Infinity) - (last.get(a) || Infinity));
  $("thread-list").replaceChildren(tab("General", "The general chat", "", !thread, false),
    ...threads.map((t) => tab(threadName(t), fullTitle(t) || threadName(t), threadAddress(t),
      t === thread, last.get(t) > (seen[t] || 0))));
}

// Show the thread that the address names, or the general chat. Ask for the thread's
// messages if the page doesn't have them. Going to a thread shows the chat page if the
// rules page is showing.
function showThread(going = true) {
  // The server checks that the thread is about something clickable (see Game:submit)
  try { thread = decodeURIComponent(location.hash.slice(1)); } catch { thread = ""; }
  if (!/^\(.+\)$/.test(thread)) thread = null;
  if (thread && !feedOf(thread)) {
    showHistory(thread, []);
    sendHistory(thread);
  }
  fillStandingMenu($("thread-menu"), thread);
  $("code").placeholder = thread ? "Say something in this thread, or run code" : "Say something or run code";
  showFeed(thread);
  markSeen();
  showThreadList();
  if (going) showPage("chat");
}

// After connecting, ask again for the messages of each thread that the page has, since it
// could have missed some. Then show the thread that the address names.
export function threadsConnected() {
  for (const feed of document.querySelectorAll(".feed[data-thread]")) sendHistory(feed.dataset.thread);
  // The server has no open menus for a new connection, so ask for the menu at the top again
  fillStandingMenu($("thread-menu"), null);
  showThread(false);
}

export function initThreads() {
  window.addEventListener("hashchange", () => showThread());
}
