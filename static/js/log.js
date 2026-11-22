import {$, element, keepPinned} from "./dom.js";
import {myId, amAdmin, hueOf, mentionsMe, avatarNode, nameNode, fullNameOf} from "./people.js";
import {formatMessage, withReferences, quoteNode} from "./format.js";
import {editAgain} from "./input.js";
import {sendRevert} from "./connection.js";
import {knownMessages, messageRowOf} from "./messages.js";
import {messageReference, replyIn} from "./refs.js";
import {openMenu} from "./menus.js";
import {widgetElements} from "./widgets.js";

const log = $("log"), general = $("feed");

// The log has a feed for the general chat, and one for each thread whose messages the page
// has (see threads.js), which have three kinds of rows: messages from the game and chat from
// people (addMessage), problems with code you ran, with the code (startRun, addProblem,
// finishRun), and notes about the connection (addSystem).
const GROUP_SECONDS = 5 * 60;
// Each feed, by its thread (see threads.js), or "" for the general chat, and the one that's
// showing, which what you run and notes about the connection go in
const feeds = new Map([["", general]]);
let shown = general;
export const feedOf = (thread) => feeds.get(thread || "");
// The last message's sender and time, and its row, in each feed, which the next message
// from the same sender joins if it comes soon after and nothing else came between them
const lastGroups = new WeakMap();
// The code you're running, from when the server shows it as "input" until it says it's
// "done", and its problems, as {code, problems}
let run = null;

// Make a change to a feed, keeping the log scrolled to the bottom if it was, and the feed's
// length limited. The messages in rows that go are forgotten, so quotes of them say they
// aren't in the log.
function changeLog(feed, change) {
  keepPinned(log, () => {
    change();
    while (feed.children.length > 2000) {
      // (A block of messages that were undone has rows in it)
      const first = feed.firstElementChild;
      for (const row of [first, ...first.querySelectorAll(".row")]) {
        if (row.dataset.id) knownMessages.delete(Number(row.dataset.id));
      }
      first.remove();
    }
  });
}

// A time (in seconds), like "4:05 PM", with the date if it isn't today
function timeElement(seconds) {
  const date = new Date(seconds * 1000), node = element("time");
  node.dateTime = date.toISOString();
  node.title = date.toLocaleString();
  node.textContent = date.toLocaleTimeString([], {hour: "numeric", minute: "2-digit"});
  if (date.toDateString() !== new Date().toDateString()) {
    node.textContent = date.toLocaleDateString([], {month: "short", day: "numeric"}) + ", " + node.textContent;
  }
  return node;
}

// A button for admins that puts the game back as it was before the entry with this seq
function revertButton(seq) {
  const button = element("button", "revert", "Revert");
  button.type = "button";
  button.title = "Put the game back as it was before this";
  button.addEventListener("click", () => {
    const reason = prompt("Put the game back as it was before this, for everyone? Why:");
    // As it was before this entry is as it was after the one before it
    if (reason !== null) sendRevert(seq - 1, reason.trim() || undefined);
  });
  return button;
}

// A button that opens a message's menu (see menus.js), which shows when its row is hovered
function menuButton(id) {
  const button = element("button", "message-menu", "⋯");
  button.type = "button";
  button.title = "What you can do with this message";
  button.setAttribute("aria-haspopup", "dialog");
  button.addEventListener("click", () => openMenu(messageReference(id), button));
  return button;
}

// The reactions to a message (see Chat:marks in lib/chat.lua), as a list of {reaction,
// people}, each of which shows how many people reacted that way, and who when it's
// hovered, and opens the message's menu when it's clicked
function reactionsElement(id, reactions) {
  const div = element("div", "reactions");
  for (const {reaction, people} of reactions) {
    if (typeof reaction !== "string" || !Array.isArray(people) || !people.length) continue;
    const button = element("button", "reaction" + (people.includes(myId) ? " mine" : ""), `${reaction} ${people.length}`);
    button.type = "button";
    button.title = people.map(fullNameOf).join(", ");
    button.addEventListener("click", () => openMenu(messageReference(id), button));
    div.append(button);
  }
  return div;
}

// The messages that rows show, so that a row can be made again with a header (see
// withHeader)
const messageOf = new WeakMap();

// The sender of a message, which a group of messages shares
function senderOf(msg) {
  return msg.from ? (msg.private ? "private " : "chat ") + msg.from : "game";
}

// The server's times are in milliseconds, and the log's are in seconds
function timeOf(msg) {
  return (msg.time || Date.now()) / 1000;
}

// A row for a message from the server, {text, from, private, time, id, seq, parts,
// reactions, hidden}: chat that the person `from` said (just to some people, if it's
// private, which its text starts with), or a message from the game if there's no `from`,
// which shows its widgets (see widgets.js) in place of its text if it has them. Only the
// game's messages show widgets, so nobody's chat has buttons that do something that it
// doesn't say. People are their IDs. A message that starts with another one is a reply
// to it, which shows a quote of it first. A hidden one shows why in place of its text. A row that's `grouped` with the
// one before it has no header, only its time.
function messageRow(msg, grouped) {
  const time = timeOf(msg);
  const row = element("div", "row " + (msg.from ? "chat" : "game"));
  row.classList.toggle("private", !!msg.private);
  row.classList.toggle("mentioned", mentionsMe(msg.text));
  if (msg.from) row.style.setProperty("--hue", hueOf(msg.from));
  const gutter = element("div", "gutter"), body = element("div", "body");
  if (grouped) {
    gutter.append(timeElement(time));
  } else {
    row.classList.add("first");
    if (msg.from) gutter.append(avatarNode(msg.from));
    else {
      const avatar = element("div", "avatar", "§");
      avatar.setAttribute("aria-hidden", "true");
      gutter.append(avatar);
    }
    const head = element("div", "head");
    head.append(msg.from ? nameNode(msg.from, "name") : element("span", "name", "Game"));
    if (msg.private) head.append(element("span", "tag", "private"));
    head.append(timeElement(time));
    body.append(head);
  }
  const text = element("div", "text");
  if (typeof msg.hidden === "string") {
    text.classList.add("hidden-message");
    text.append("Hidden: ", ...withReferences(msg.hidden));
  } else if (!msg.from && Array.isArray(msg.parts)) {
    text.className = "widgets";
    text.append(...widgetElements(msg.parts));
  } else {
    const reply = replyIn(msg.text);
    if (reply) body.append(quoteNode(reply.id, messageReference(reply.id)));
    text.append(formatMessage(reply ? msg.text.slice(reply.length) : msg.text));
  }
  body.append(text);
  if (Array.isArray(msg.reactions) && msg.reactions.length) body.append(reactionsElement(msg.id, msg.reactions));
  row.append(gutter, body);
  if (msg.id !== undefined) row.append(menuButton(msg.id));
  if (amAdmin && msg.seq) row.append(revertButton(msg.seq));
  if (msg.seq) row.dataset.seq = msg.seq;
  if (msg.id !== undefined) row.dataset.id = msg.id;
  messageOf.set(row, msg);
  return row;
}

// Show a message from the server (see messageRow) in its thread's feed, in the group of the
// one before it if it's from the same sender, soon after, with nothing else between them.
// If the page doesn't have the thread's messages yet, it gets this one with them.
export function addMessage(msg) {
  if (msg.id !== undefined) knownMessages.set(msg.id, msg);
  const feed = feedOf(msg.thread);
  if (feed) changeLog(feed, () => appendMessage(feed, msg));
}

function appendMessage(feed, msg) {
  const time = timeOf(msg), sender = senderOf(msg), last = lastGroups.get(feed);
  const grouped = last && last.sender === sender && time - last.time < GROUP_SECONDS
    && last.row === feed.lastElementChild;
  const row = messageRow(msg, grouped);
  feed.append(row);
  lastGroups.set(feed, {sender, time, row});
}

// Replace a row, and the last group's row, if it's that
function replaceRow(row, remade) {
  const last = lastGroups.get(row.closest(".feed"));
  row.replaceWith(remade);
  if (last && last.row === row) last.row = remade;
}

// A message's row, made again with a header if it was grouped under one that it's no
// longer beside (see showUndone)
function withHeader(row) {
  const msg = messageOf.get(row);
  if (!msg || row.classList.contains("first")) return row;
  const headed = messageRow(msg, false);
  replaceRow(row, headed);
  return headed;
}

// The messages in a thread, from the server (see Game:recent), in place of what its feed
// had, which is made if the page doesn't have it
export function showHistory(thread, messages) {
  let feed = feedOf(thread);
  if (!feed) {
    feed = element("div", "feed hidden");
    feed.dataset.thread = thread;
    log.append(feed);
    feeds.set(thread, feed);
  }
  changeLog(feed, () => {
    feed.replaceChildren();
    lastGroups.delete(feed);
    for (const msg of messages) {
      if (msg.id !== undefined) knownMessages.set(msg.id, msg);
      appendMessage(feed, msg);
    }
  });
}

// Show a thread's feed (see threads.js), or the general chat's
export function showFeed(thread) {
  shown = feedOf(thread) || general;
  for (const feed of feeds.values()) feed.classList.toggle("hidden", feed !== shown);
  log.scrollTop = log.scrollHeight;
}

// What a message shows now, after someone reacted to it, or it was hidden or shown again,
// as {id, text, parts, reactions, hidden} (see Game:marks), which its row, and quotes of
// it, are made again with, if it changed
export function markMessage(update) {
  const msg = knownMessages.get(update.id);
  if (!msg) return;
  const changed = {text: update.text, parts: update.parts, reactions: update.reactions || [], hidden: update.hidden};
  const before = {text: msg.text, parts: msg.parts, reactions: msg.reactions || [], hidden: msg.hidden};
  if (JSON.stringify(changed) === JSON.stringify(before)) return;
  Object.assign(msg, changed);
  const row = messageRowOf(update.id);
  changeLog(row ? row.closest(".feed") : shown, () => {
    if (row) replaceRow(row, messageRow(msg, !row.classList.contains("first")));
    for (const quote of document.querySelectorAll(`button.quote[data-id="${Number(update.id)}"]`)) {
      quote.replaceWith(quoteNode(update.id, messageReference(update.id)));
    }
  });
}

// Forget the messages that the log has, which are from a game that the server doesn't
// have any more, so that the new game's messages, which are numbered again, aren't taken
// for them. Their rows stay, but what's in them that would do something with them doesn't.
export function forgetMessages() {
  knownMessages.clear();
  for (const row of document.querySelectorAll(".feed .row[data-id]")) {
    delete row.dataset.id;
    row.querySelectorAll("button.message-menu").forEach((button) => button.remove());
    row.querySelectorAll("button.quote, button.reaction").forEach((button) => button.disabled = true);
  }
  for (const quote of document.querySelectorAll("button.quote[data-id]")) {
    // Without its number, so that markMessage doesn't remake it for the new game's message
    // with that number
    quote.disabled = true;
    delete quote.dataset.id;
  }
}

// Code that you ran, which the server shows back to you before it runs it. Nothing shows
// it unless it has a problem (see finishRun).
export function startRun(msg) {
  finishRun();
  run = {code: msg.text, problems: []};
}

// The server is done running some code. If it had a problem, that shows in a row that's
// just for you, after what the game said while it ran, with the code, and a button that
// puts it in the editor again.
export function finishRun() {
  if (!run) return;
  const {code, problems} = run;
  run = null;
  if (!problems.length) return;
  changeLog(shown, () => {
    const row = element("div", "row private first run"), gutter = element("div", "gutter");
    const body = element("div", "body"), head = element("div", "head"), text = element("div", "text");
    row.style.setProperty("--hue", hueOf(myId));
    gutter.append(avatarNode(myId));
    head.append(element("span", "name", "Your code"), element("span", "tag", "just you"), timeElement(Date.now() / 1000));
    text.append(formatMessage("```nomsu\n" + code + "\n```"));
    const edit = element("button", "edit-run", "Edit");
    edit.type = "button";
    edit.title = "Put this code in the editor";
    edit.addEventListener("click", () => editAgain(code));
    body.append(head, text, ...problems.map(problemElement), edit);
    row.append(gutter, body);
    shown.append(row);
  });
}

function problemElement(text) {
  const problem = element("div", "out error");
  problem.append(...withReferences(text));
  return problem;
}

// A problem with what you sent, which waits to show with the code you're running (see
// finishRun), or shows on its own if there isn't any (like a problem with table talk)
export function addProblem(text) {
  if (run) return run.problems.push(text);
  changeLog(shown, () => {
    const row = element("div", "row first"), body = element("div", "body");
    body.append(problemElement(text));
    row.append(element("div", "gutter"), body);
    shown.append(row);
  });
}

// Whether a message from entry `seq` is on a timeline that was undone, which `spans` says
// as [after, before] pairs: the entries after `after` and before the revert `before` (see
// Chat:undone in lib/chat.lua)
function isUndone(spans, seq) {
  return spans.some(([after, before]) => seq > after && seq < before);
}

// Fold away the messages that were undone: each run of them, and whatever came between
// them (like what your code printed), goes in a block that's closed until it's opened, just before the
// announcement of the revert that undid them. A revert can put messages back, so what
// was folded is unfolded first. Only messages from the game have a seq. The first message
// in a block, and the first after one, each have a header, so it's clear who said them.
export function showUndone(spans) {
  for (const feed of feeds.values()) changeLog(feed, () => {
    const wasOpen = new Set();
    for (const block of feed.querySelectorAll(":scope > details.undone")) {
      const rows = [...block.querySelectorAll(":scope > .row")];
      if (block.open) rows.forEach((row) => wasOpen.add(row));
      block.replaceWith(...rows);
    }
    let run = [], between = [];
    const fold = () => {
      if (run.length === 0) return;
      const count = run.filter((row) => row.dataset.seq).length;
      const block = element("details", "undone"), summary = element("summary");
      summary.append(element("span", "who", "Undone timeline"),
        element("span", "note", `${count} message${count === 1 ? "" : "s"}`));
      block.open = run.some((row) => wasOpen.has(row));
      run[0].before(block);
      block.append(summary, ...run);
      run = [];
    };
    for (const row of [...feed.children]) {
      if (!row.dataset.seq) {
        if (run.length) between.push(row);
      } else if (isUndone(spans, Number(row.dataset.seq))) {
        run.push(...between, run.length ? row : withHeader(row));
        between = [];
      } else {
        if (run.length) withHeader(row);
        fold();
        between = [];
      }
    }
    fold();
  });
}

export function addSystem(text) {
  finishRun();
  changeLog(shown, () => shown.append(element("div", "row system", text)));
}
