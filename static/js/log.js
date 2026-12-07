import {$, element} from "./dom.js";
import {myId, amAdmin, hueOf, avatarNode} from "./people.js";
import {formatMessage, withReferences} from "./format.js";
import {on, emit} from "./events.js";
import {sendJSON} from "./connection.js";
import {widgetElements} from "./widgets.js";

// The log shows notices from the game, like a revert's announcement, and notes about the
// connection (addSystem). The console's log shows what the code that you run does: your
// code's problems and the rules' replies to it (startRun, addProblem, addReply,
// finishRun). The console opens to show them (see input.js). Only you see your logs.
// Messages are in the threads, which the rules show on each post's page (see threads.js).
const log = $("feed"), results = $("console-log");

// The code that you're running and its problems. `run` is set from when the server shows
// the code as "input" until it says that the code is "done". The format is {code,
// problems, replies, done}. `done` is non-nil only for a run that another part of the
// page sent (see captureRun).
let run = null;
// The code that another part of the page sent, and the function that gets the code's
// result in place of the log, or null. The format is {code, done}.
let captured = null;

// Give the result of some code that the page is sending to `done`, in place of showing
// the result in the log. The result format is {problems, replies}. A problem with no code
// running, like a problem with parsing the code, is the code's result too. Call
// captureRun(null) to stop waiting for the result.
export function captureRun(code, done) {
  captured = code === null ? null : {code: code.trim(), done};
}

// Add a row to a log, and keep the log's length limited. A row in the console's log opens
// the console, and the console's log scrolls to the row.
function addRow(row, to = log) {
  to.append(row);
  while (to.children.length > 500) to.firstElementChild.remove();
  if (to !== results) return;
  emit("show console");
  results.scrollTop = results.scrollHeight;
}

// A time (in seconds), like "4:05 PM", with the date if it isn't today
export function timeElement(seconds) {
  const date = new Date(seconds * 1000), node = element("time");
  node.dateTime = date.toISOString();
  node.title = date.toLocaleString();
  node.textContent = date.toLocaleTimeString([], {hour: "numeric", minute: "2-digit"});
  if (date.toDateString() !== new Date().toDateString()) {
    node.textContent = date.toLocaleDateString([], {month: "short", day: "numeric"}) + ", " + node.textContent;
  }
  return node;
}

// A row with a gutter and a body. The row's classes are "row", `cls` and "first" if `who`
// is given. `hue` is the ID of the person whose hue the row has, if any. `seconds` is the
// row's time. A row that starts a group has `who`, a list of an avatar and then the names
// for the head, like the sender's name and a tag. Then the avatar goes in the gutter, and
// the head with the names and the time starts the body. Another row has only the time in
// its gutter. Returns {row, body}.
export function rowFrame(cls, hue, seconds, who) {
  const row = element("div", `row ${cls}${who ? " first" : ""}`), body = element("div", "body");
  const time = timeElement(seconds), [avatar, ...names] = who || [];
  if (hue) row.style.setProperty("--hue", hueOf(hue));
  if (who) body.append(element("div", "head", [...names, time]));
  row.append(element("div", "gutter", [who ? avatar : time]), body);
  return {row, body};
}

// Code that you ran. The server shows the code back to you before it runs the code. The
// log shows the code only if it has a problem (see finishRun).
function startRun(msg) {
  finishRun();
  run = {code: msg.text, problems: [], replies: []};
  if (captured && captured.code === msg.text.trim()) {
    run.done = captured.done;
    captured = null;
  }
}

// The server is done running some code. The rules' replies and the code's problems show
// in rows that are just for you. If the code had no problem, each reply has its own row
// with the reply's title. Otherwise, one row has the code, the replies, the problems and
// a button that puts the code in the editor again.
function finishRun() {
  if (!run) return;
  const {code, problems, replies, done} = run;
  run = null;
  if (done) return done({problems, replies});
  if (!problems.length) {
    for (const reply of replies) justYouRow(reply.title, replyElement(reply));
    return;
  }
  const text = element("div", "text", [formatMessage("```nomsu\n" + code + "\n```")]);
  const edit = element("button", "edit-run", "Edit",
    {title: "Put this code in the editor", onclick: () => emit("edit code", code)});
  justYouRow("Your code", text, ...replies.map(replyElement), ...problems.map(problemElement), edit);
}

// A row that's just for you, with a name in its header
function justYouRow(name, ...contents) {
  const {row, body} = rowFrame("just-you run", myId, Date.now() / 1000,
    [avatarNode(myId), element("span", "name", name), element("span", "tag", "just you")]);
  body.append(...contents);
  addRow(element("div", "group", [row]), results);
}

// A reply's view. The reply format is {title, parts}.
const replyElement = (reply) => element("div", "widgets", widgetElements(reply.parts));
const problemElement = (text) => element("div", "out error", withReferences(text));

// A problem with text that you sent. The problem waits to show with the code that you're
// running (see finishRun). If no code is running, the problem shows on its own.
function addProblem(text) {
  if (run) return run.problems.push(text);
  if (captured) {
    const {done} = captured;
    captured = null;
    return done({problems: [text], replies: []});
  }
  addRow(element("div", "row first", [element("div", "gutter"), element("div", "body", [problemElement(text)])]),
    results);
}

// A view that the rules sent back for code that you ran. The reply format is {title,
// parts}. The reply waits to show with the code (see finishRun). If no code is running,
// the reply shows in a row of its own.
function addReply(reply) {
  if (run) return run.replies.push(reply);
  justYouRow(reply.title, replyElement(reply));
}

export function addSystem(text, ...extra) {
  finishRun();
  addRow(element("div", "row system", [text, ...extra]));
}

// A button for admins that puts the game back as it was after an earlier entry of its
// history (see Game:revert). `entries` is the number of entries in the history.
function revertButton(entries) {
  return element("button", "revert", "Revert…", {title: "Put the game back as it was after an earlier entry",
    onclick: () => {
      const to = Number(prompt(`Put the game back as it was after which entry, for everyone? (0 to ${entries - 1})`));
      if (!Number.isInteger(to)) return;
      const reason = prompt("Why?");
      // The server answers with an error if the revert fails
      if (reason !== null) sendJSON({revert: to, reason: reason.trim() || undefined});
    }});
}

// Show a message from the server in the log: your code, a problem, a reply or a notice
function receiveMessage(msg) {
  if (msg.kind === "input") startRun(msg);
  else if (msg.kind === "error") addProblem(msg.text);
  else if (msg.kind === "view" && Array.isArray(msg.parts)) addReply(msg);
  else if (msg.kind === "notice") addSystem(element("span", null, withReferences(msg.text)));
}

export function initLog() {
  on("welcome", (msg) => {
    if (amAdmin && Number.isInteger(msg.entries)) addSystem("You can put the game back as it was. ",
      revertButton(msg.entries));
  });
  on("message", receiveMessage);
  on("done", finishRun);
}
