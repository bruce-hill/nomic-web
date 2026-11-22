import {$, element, load, save} from "./dom.js";
import {feedOf, showFeed, showHistory} from "./log.js";
import {sendHistory} from "./connection.js";
import {fillStandingMenu} from "./menus.js";
import {showPage} from "./sidebar.js";
import {setTitles, fullTitle} from "./refs.js";
import {renameReferences} from "./format.js";

// Threads: discussions apart from the general chat, which the rules start (see (new thread
// $title) in KERNEL.md), like one for each proposal. Each has a page, with the menu of what
// it's about at its top, like the proposal and the vote on it, above what's been said in
// it, where what's typed is said. The list above the log has the general chat and the
// threads, the ones where something was said last first, so the ones that have gone quiet
// fall to the end of it, and it marks the ones with messages that haven't been seen.
// A thread is a reference, like "(Thread 3)", and its page's address is like "#thread-3".

// The threads (see Game:threads), as a list of {thread, title, topic, last, started}, by
// number
let threads = [];
// The thread that's showing, or null for the general chat
export let thread = null;
// The last message that's been seen in each thread, by the thread
const seen = JSON.parse(load("nomic-seen-threads") || "{}");

const threadOf = (reference) => threads[Number((/^\(Thread (\d+)\)$/.exec(reference) || [])[1]) - 1];

// The address of a thread's page
export const threadAddress = (reference) => "#thread-" + reference.slice("(Thread ".length, -1);

// The threads, and the titles of references (see Game:titles), like threads' and
// proposals', which they show as everywhere, like in the editor, from the server, which
// come again when a thread is started or a title changes
export function setThreads(list, titles) {
  threads = Array.isArray(list) ? list : [];
  setTitles(Object.entries(titles && typeof titles === "object" ? titles : {}),
    threads.filter((t) => t.topic).map((t) => [t.thread, t.topic]));
  renameReferences();
  if (thread && !threadOf(thread)) location.hash = "";
  showThreadHead();
  showThreadList();
}

// The top of the thread's page: the menu of what it's about, like a proposal and the vote on
// it, or its title, if it isn't about anything (the list of threads says which it is), which
// the page might not know yet, until the threads come (see setThreads)
function showThreadHead() {
  const data = thread && threadOf(thread);
  $("thread-head").classList.toggle("hidden", !data);
  $("thread-title").classList.toggle("hidden", !data || !!data.topic);
  $("thread-title").textContent = data && !data.topic ? fullTitle(thread) || data.title : "";
  fillStandingMenu($("thread-menu"), data ? data.topic : null);
}

// A message in a thread came, so it's the last thing said there, which was seen if the
// thread is showing
export function threadMessage(msg) {
  const data = threadOf(msg.thread);
  if (!data || !Number.isInteger(msg.id)) return;
  data.last = Math.max(data.last, msg.id);
  if (msg.thread === thread) markSeen();
  showThreadList();
}

function markSeen() {
  const data = threadOf(thread);
  if (!data) return;
  seen[thread] = data.last;
  save("nomic-seen-threads", JSON.stringify(seen));
}

// The list above the log: the general chat, then the threads, the most recently active
// first, with a mark on the ones where something hasn't been seen. A thread that's about
// something is named for it, like "Proposal 1: (winning points) means 100", which is
// shorter than the thread's title, which shows when it's hovered.
function showThreadList() {
  const tab = (label, title, address, current, unseen) => {
    const link = element("a", "thread-tab" + (unseen ? " unseen" : ""), label);
    link.href = address || "#";
    link.title = title;
    if (current) link.setAttribute("aria-current", "page");
    return link;
  };
  const sorted = [...threads].sort((a, b) => b.last - a.last);
  // (Only what's said in a thread is new, not that it was started)
  const unseen = (t) => t.last > (seen[t.thread] || 0) && t.last > (t.started || 0);
  $("thread-list").replaceChildren(tab("General", "The general chat", "", !thread, false),
    ...sorted.map((t) => tab((t.topic && fullTitle(t.topic)) || fullTitle(t.thread) || t.thread,
      fullTitle(t.thread) || t.thread, threadAddress(t.thread),
      t.thread === thread, unseen(t))));
}

// Show the thread that the address says, or the general chat, and ask for its messages if
// the page doesn't have them. Going to one shows the chat's page, if the rules' is showing.
function showThread(going = true) {
  const number = (/^#thread-(\d+)$/.exec(location.hash) || [])[1];
  thread = number ? `(Thread ${number})` : null;
  if (thread && !feedOf(thread)) {
    showHistory(thread, []);
    sendHistory(thread);
  }
  showThreadHead();
  $("code").placeholder = thread ? "Say something in this thread, or run code" : "Say something or run code";
  showFeed(thread);
  markSeen();
  showThreadList();
  if (going) showPage("chat");
}

// After connecting, ask again for the messages of each thread the page has, which it
// could have missed, and show the thread the address says
export function threadsConnected() {
  for (const feed of document.querySelectorAll(".feed[data-thread]")) sendHistory(feed.dataset.thread);
  // The server has no menus open for a new connection, so the one at the top is asked for again
  fillStandingMenu($("thread-menu"), null);
  showThread(false);
}

export function initThreads() {
  window.addEventListener("hashchange", () => showThread());
}
