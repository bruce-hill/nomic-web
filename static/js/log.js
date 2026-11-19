import {$, element, keepPinned} from "./dom.js";
import {myId, amAdmin, hueOf, mentionsMe, avatarNode, nameNode} from "./people.js";
import {highlightNomsu} from "./nomsu.js";
import {formatMessage, withReferences} from "./format.js";
import {editAgain} from "./input.js";
import {sendRevert} from "./connection.js";

const log = $("log"), feed = $("feed");

// The log has three kinds of rows: messages from the game and chat from people (addMessage),
// cells with code you ran and its output (addCell, addOutput), and notes about the connection
// (addSystem).
const GROUP_SECONDS = 5 * 60;
// The last message's sender and time, and its row, which the next message from the same
// sender joins if it comes soon after and nothing else came between them
let lastGroup = null;
// The cell that replies to code go in, from when the server shows it as "input" until it
// says it's "done", as {row, out}
let openCell = null;

// Make a change to the log, keeping it scrolled to the bottom if it was, and its length limited
function changeLog(change) {
  keepPinned(log, () => {
    change();
    while (feed.children.length > 2000) feed.firstElementChild.remove();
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

// A row for a message from the server, {text, from, private, time, id, seq}: chat that
// the person `from` said (just to some people, if it's private, which its text starts
// with), or a message from the game if there's no `from`. People are their IDs. A row
// that's `grouped` with the one before it has no header, only its time.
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
  text.append(formatMessage(msg.text));
  body.append(text);
  row.append(gutter, body);
  if (amAdmin && msg.seq) row.append(revertButton(msg.seq));
  if (msg.seq) row.dataset.seq = msg.seq;
  messageOf.set(row, msg);
  return row;
}

// Show a message from the server (see messageRow), in the group of the one before it if
// it's from the same sender, soon after, with nothing else between them
export function addMessage(msg) {
  const time = timeOf(msg), sender = senderOf(msg);
  changeLog(() => {
    const grouped = lastGroup && lastGroup.sender === sender && time - lastGroup.time < GROUP_SECONDS
      && lastGroup.row === feed.lastElementChild;
    const row = messageRow(msg, grouped);
    feed.append(row);
    lastGroup = {sender, time, row};
  });
}

// A message's row, made again with a header if it was grouped under one that it's no
// longer beside (see showUndone)
function withHeader(row) {
  const msg = messageOf.get(row);
  if (!msg || row.classList.contains("first")) return row;
  const headed = messageRow(msg, false);
  row.replaceWith(headed);
  if (lastGroup && lastGroup.row === row) lastGroup.row = headed;
  return headed;
}

// Code that you ran, which the server shows back to you, in a cell that its output goes under
export function addCell(msg) {
  finishCell();
  const text = msg.text;
  changeLog(() => {
    const row = element("div", "row cell running"), body = element("div", "body");
    row.style.setProperty("--hue", hueOf(myId));
    const input = element("details", "cell-in"), summary = element("summary"), out = element("div", "cell-out");
    const lines = text.split("\n"), snippet = element("span", "snippet");
    snippet.innerHTML = highlightNomsu(lines[0]);
    summary.append(element("span", "who", "You"), snippet);
    if (lines.length > 1) summary.append(element("span", "note", `+${lines.length - 1} lines`));
    summary.append(element("span", "note status", "running…"));
    const edit = element("button", "cell-edit", "Edit");
    edit.type = "button";
    edit.title = "Put this code in the editor";
    edit.addEventListener("click", () => editAgain(text));
    const pre = element("pre");
    pre.innerHTML = highlightNomsu(text);
    input.append(summary, pre);
    body.append(input, out);
    // Beside the summary, not in it, since a summary is a button and can't have one in it
    row.append(element("div", "gutter"), body, edit);
    feed.append(row);
    openCell = {row, out};
  });
}

// The server is done running some code
export function finishCell() {
  if (!openCell) return;
  openCell.row.classList.remove("running");
  openCell = null;
}

// A reply to what you sent, like what your code printed ("result") or a problem ("error"),
// which goes in the cell for your code, or on its own if there isn't one (like a problem
// with table talk), or if other rows came after it (like what your code said), so that
// it isn't out of sight above them
export function addOutput(text, kind) {
  changeLog(() => {
    const out = element("div", "out " + kind);
    out.append(...withReferences(text));
    if (openCell && openCell.row === feed.lastElementChild) return openCell.out.append(out);
    const row = element("div", "row first"), body = element("div", "body");
    body.append(out);
    row.append(element("div", "gutter"), body);
    feed.append(row);
  });
}

// Whether a message from entry `seq` is on a timeline that was undone, which `spans` says
// as [after, before] pairs: the entries after `after` and before the revert `before` (see
// Chat:undone in lib/chat.lua)
function isUndone(spans, seq) {
  return spans.some(([after, before]) => seq > after && seq < before);
}

// Fold away the messages that were undone: each run of them, and whatever came between
// them (like a cell), goes in a block that's closed until it's opened, just before the
// announcement of the revert that undid them. A revert can put messages back, so what
// was folded is unfolded first. Only messages from the game have a seq. The first message
// in a block, and the first after one, each have a header, so it's clear who said them.
export function showUndone(spans) {
  changeLog(() => {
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
  finishCell();
  changeLog(() => feed.append(element("div", "row system", text)));
}
