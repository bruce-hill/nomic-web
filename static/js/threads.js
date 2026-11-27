import {$, element, load, save} from "./dom.js";
import {showFeed} from "./log.js";
import {fillStandingMenu} from "./menus.js";
import {showPage} from "./sidebar.js";
import {nameNode} from "./people.js";
import {setTitles, fullTitle, displayText, referenceAt} from "./refs.js";
import {renameReferences} from "./format.js";

// Threads are discussions apart from the general chat. Each thread is about a reference,
// like "(Proposal 7)" (see (post $message to $people in $thread) in KERNEL.md). Each
// thread has a page. The top of the page shows the reference's menu, like the proposal
// and the vote on it. The thread's messages come below the menu, and typed text goes to
// the thread. The list above the log has the general chat and the threads, with the most
// recently active ones first. The list marks the threads with unseen messages. The address
// of a thread's page is "#" and the reference, like "#(Proposal%207)".
//
// The page has three kinds of pages for the log, and the body's data-page says which one
// is showing. "home" is the page at "#". "general" is the general chat's page at
// "#general". "thread" is a thread's page. The home page shows the general chat and the
// index of threads (#thread-index). The core stylesheets hide the index, and a theme can
// show the index in place of the general chat, like a forum's list of topics.

// A summary of the messages in the general chat and in each thread that the person can
// read, keyed by the thread's reference, or by null for the general chat (see
// Game:threads). The summary format is {last, count, time, first_from, last_from}.
const summaries = new Map();
// The thread that's showing, or null for the general chat
export let thread = null;
// The last seen message in each thread, keyed by the thread
const seen = JSON.parse(load("nomic-seen-threads") || "{}");

// The address of a thread's page
export const threadAddress = (reference) => "#" + encodeURIComponent(reference);

// Set the summaries of the threads and of the general chat, and the titles of references
// (see Game:titles), like the titles of proposals. References show as their titles
// everywhere, like in the editor. The server sends the threads and titles again when a
// title changes.
export function setThreads(list, general, titles) {
  summaries.clear();
  for (const t of Array.isArray(list) ? list : []) summaries.set(t.thread, t);
  if (general) summaries.set(null, general);
  setTitles(Object.entries(titles && typeof titles === "object" ? titles : {}));
  renameReferences();
  showThreadList();
}

// Record that a message came in a thread or in the general chat. The message is now the
// thread's last message. A message for everyone also counts in the thread's summary, if
// the summary doesn't count it yet. If the thread is showing, the person has seen the
// message.
export function threadMessage(msg) {
  if (!Number.isInteger(msg.id)) return;
  const key = msg.thread || null;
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

const unseen = (t) => t !== null && summaries.get(t).last > (seen[t] || 0);

// The name of a thread, like "📝 Proposal 7". The threads can come before the clickable
// actions that the rules define (see setClickables in refs.js). Until then, the reference's
// kind is its first word.
function threadName(reference) {
  const ref = referenceAt(reference, 0) || {text: reference, kind: reference.slice(1).split(" ")[0], args: []};
  return displayText(ref);
}

// The threads to list, with the most recently active ones first. A thread without a title
// isn't listed, since the rules hid it (see Game:has_thread). A thread that's showing is
// listed even before it has messages.
function listedThreads() {
  const threads = [...summaries.keys()].filter((t) => t !== null && (fullTitle(t) !== undefined || t === thread));
  if (thread && !summaries.has(thread)) threads.unshift(thread);
  const last = (t) => summaries.has(t) ? summaries.get(t).last : Infinity;
  return threads.sort((a, b) => last(b) - last(a));
}

// The list above the log. The list has the general chat and then the threads (see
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
  $("thread-list").replaceChildren(tab("General", "The general chat", "", !thread, false),
    ...threads.map((t) => tab(fullTitle(t) || threadName(t), threadName(t), threadAddress(t),
      t === thread, summaries.has(t) && unseen(t))));
  showThreadIndex(threads);
}

// The index of threads: a table with a row for the general chat and a row for each listed
// thread. Each row has the thread's title, the person who started the thread, the number
// of replies, and the last message's time and sender. A message from the game has no
// person. The row of a thread with unseen messages is marked.
function showThreadIndex(threads) {
  const table = element("table"), head = element("thead"), headings = element("tr"), body = element("tbody");
  for (const name of ["Topic", "Started by", "Replies", "Last post"]) {
    const th = element("th", null, name);
    th.scope = "col";
    headings.append(th);
  }
  head.append(headings);
  const sender = (id) => id ? nameNode(id, "") : element("span", "game-name", "Game");
  const row = (t, label, address) => {
    const summary = summaries.get(t), tr = element("tr", t !== null && summary && unseen(t) ? "unseen" : null);
    const topic = element("td", "topic"), link = element("a", null, label);
    link.href = address;
    topic.append(link);
    const starter = element("td", "starter"), replies = element("td", "replies"), latest = element("td", "latest");
    if (summary && summary.count) {
      starter.append(sender(summary.first_from));
      replies.textContent = Math.max(0, summary.count - 1);
      latest.append(element("time", null, new Date(summary.time).toLocaleString([],
        {month: "short", day: "numeric", hour: "numeric", minute: "2-digit"})), " by ", sender(summary.last_from));
    }
    tr.append(topic, starter, replies, latest);
    return tr;
  };
  body.append(row(null, "General chat", "#general"),
    ...threads.map((t) => row(t, fullTitle(t) || threadName(t), threadAddress(t))));
  table.append(head, body);
  $("thread-index").replaceChildren(table);
}

// Set the thread and the kind of page that the address names
function readAddress() {
  // The server checks that the thread is about something clickable (see Game:submit)
  let address;
  try { address = decodeURIComponent(location.hash.slice(1)); } catch { address = ""; }
  thread = /^\(.+\)$/.test(address) ? address : null;
  document.body.dataset.page = thread ? "thread" : address === "general" ? "general" : "home";
}

// Show the page that the address names: the home page, the general chat's page or a
// thread's page. Going to a page shows the chat page if the rules page is showing.
function showThread(going = true) {
  readAddress();
  fillStandingMenu($("thread-menu"), thread);
  $("code").placeholder = thread ? "Say something in this thread, or run code" : "Say something or run code";
  showFeed(thread);
  markSeen();
  showThreadList();
  if (going) showPage("chat");
}

// After connecting, show the page that the address names. The server sends the recent
// messages of every thread with the general chat's (see Game:recent).
export function threadsConnected() {
  // The server has no open menus for a new connection, so ask for the menu at the top again
  fillStandingMenu($("thread-menu"), null);
  showThread(false);
}

export function initThreads() {
  window.addEventListener("hashchange", () => showThread());
  readAddress();
  showThreadList();
}
