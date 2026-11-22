import {$, element, load, save} from "./dom.js";
import {feedOf, showFeed, showHistory} from "./log.js";
import {sendHistory} from "./connection.js";
import {fillStandingMenu} from "./menus.js";
import {showPage} from "./sidebar.js";
import {setTitles, fullTitle} from "./refs.js";
import {renameReferences} from "./format.js";

// Threads are discussions apart from the general chat. The rules start threads (see (new
// thread $title) in KERNEL.md), like a thread for each proposal. Each thread has a page.
// The top of the page shows the menu of the thread's topic, like the proposal and the
// vote on it. The thread's messages come below the menu, and typed text goes to the
// thread. The list above the log has the general chat and the threads, with the most
// recently active ones first. So quiet threads fall to the end of the list. The list
// marks the threads with unseen messages. A thread is a reference, like "(Thread 3)", and
// the address of the thread's page is like "#thread-3".

// The threads (see Game:threads) by number. The format is a list of
// {thread, title, topic, last, started}.
let threads = [];
// The thread that's showing, or null for the general chat
export let thread = null;
// The last seen message in each thread, keyed by the thread
const seen = JSON.parse(load("nomic-seen-threads") || "{}");

const threadOf = (reference) => threads[Number((/^\(Thread (\d+)\)$/.exec(reference) || [])[1]) - 1];

// The address of a thread's page
export const threadAddress = (reference) => "#thread-" + reference.slice("(Thread ".length, -1);

// Set the threads and the titles of references (see Game:titles), like the titles of
// threads and proposals. References show as their titles everywhere, like in the editor. The
// server sends the threads and titles again when a thread starts or a title changes.
export function setThreads(list, titles) {
  threads = Array.isArray(list) ? list : [];
  setTitles(Object.entries(titles && typeof titles === "object" ? titles : {}),
    threads.filter((t) => t.topic).map((t) => [t.thread, t.topic]));
  renameReferences();
  if (thread && !threadOf(thread)) location.hash = "";
  showThreadHead();
  showThreadList();
}

// Show the top of the thread's page. A thread with a topic shows the topic's menu, like a
// proposal and the vote on it. A thread without a topic shows its title. The list of
// threads says whether a thread has a topic. The page might not have the list until the
// threads come (see setThreads).
function showThreadHead() {
  const data = thread && threadOf(thread);
  $("thread-head").classList.toggle("hidden", !data);
  $("thread-title").classList.toggle("hidden", !data || !!data.topic);
  $("thread-title").textContent = data && !data.topic ? fullTitle(thread) || data.title : "";
  fillStandingMenu($("thread-menu"), data ? data.topic : null);
}

// Record that a message came in a thread. The message is now the thread's last message. If
// the thread is showing, the person has seen the message.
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

// The list above the log. The list has the general chat and then the threads, with the
// most recently active ones first. The list marks the threads with unseen messages. A
// thread with a topic is named for the topic, like "Proposal 1: (winning points) means
// 100". That name is shorter than the thread's title. The title shows when someone hovers
// over the name.
function showThreadList() {
  const tab = (label, title, address, current, unseen) => {
    const link = element("a", "thread-tab" + (unseen ? " unseen" : ""), label);
    link.href = address || "#";
    link.title = title;
    if (current) link.setAttribute("aria-current", "page");
    return link;
  };
  const sorted = [...threads].sort((a, b) => b.last - a.last);
  // Only messages in a thread count as new, not the thread's start
  const unseen = (t) => t.last > (seen[t.thread] || 0) && t.last > (t.started || 0);
  $("thread-list").replaceChildren(tab("General", "The general chat", "", !thread, false),
    ...sorted.map((t) => tab((t.topic && fullTitle(t.topic)) || fullTitle(t.thread) || t.thread,
      fullTitle(t.thread) || t.thread, threadAddress(t.thread),
      t.thread === thread, unseen(t))));
}

// Show the thread that the address names, or the general chat. Ask for the thread's
// messages if the page doesn't have them. Going to a thread shows the chat page if the
// rules page is showing.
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
