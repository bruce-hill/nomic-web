// The WebSocket to the server. The server sends JSON messages that have a `type`, and the
// page sends it code to run.
let socket = null, heartbeat = null;
// How often the page tells the server that it's still open. The server drops connections
// that send nothing for 90 seconds (see play in server.lua). Browsers can slow timers in
// background tabs down to once a minute, and that's still often enough.
const HEARTBEAT_MS = 25 * 1000;

// The handlers of the server's messages, by the messages' type (see on)
const handlers = new Map();

// Call `handler` with each message of a type from the server. The handlers of a type run
// in the order that they were added. When the connection closes, the handlers of the type
// "closed" get the close event.
export function on(type, handler) {
  if (!handlers.has(type)) handlers.set(type, []);
  handlers.get(type).push(handler);
}

function dispatch(type, message) {
  for (const handler of handlers.get(type) || []) handler(message);
}

// Connect as the person in the session cookie, or as a guest named `name`. Close the
// previous connection first, if there is one.
export function connect(name) {
  if (socket) socket.onclose = null, socket.close();
  clearInterval(heartbeat);
  const proto = location.protocol === "https:" ? "wss:" : "ws:";
  const query = name ? `?name=${encodeURIComponent(name)}` : "";
  socket = new WebSocket(`${proto}//${location.host}/ws${query}`);
  socket.onmessage = (ev) => {
    const message = JSON.parse(ev.data);
    dispatch(message.type, message);
  };
  socket.onclose = (ev) => { clearInterval(heartbeat); dispatch("closed", ev); };
  heartbeat = setInterval(() => sendJSON({ping: true}), HEARTBEAT_MS);
}

// Send a message to the server, and return whether it was sent
function sendJSON(message) {
  if (!socket || socket.readyState !== WebSocket.OPEN) return false;
  socket.send(JSON.stringify(message));
  return true;
}

// Send code or table talk to run, from a thread (see threads.js) or from the home page.
// The server shows code as "input" when it runs the code. The server announces table talk
// instead of showing it as input.
export const send = (text, thread) => sendJSON({code: text, thread: thread || undefined});

// Ask the server for a page of a thread's messages (see Game:thread_messages). The page
// has the messages before message number `before`, or the thread's latest messages if
// `before` is undefined. Return whether the request was sent.
export const sendHistory = (thread, before) => sendJSON({history: true, thread: thread || undefined, before});

// Put the game back in its state after the entry with seq `after` (see Game:revert). Only
// admins can revert the game.
export const sendRevert = (after, reason) => sendJSON({revert: after, reason});

// Ask the server for the menu of a clicked thing by its reference (see menus.js). Return
// whether the request was sent.
export const sendMenu = (reference, request) => sendJSON({menu: reference, request});

// Send a direct message to a person, by their ID (see Game:dm_send). The server answers
// with {type="dm"} to both people, or with {type="dm_problem"}. Return whether the message
// was sent.
export const sendDM = (to, text) => sendJSON({dm_send: to, text});

// Ask the server for a page of the direct messages with a person (see Game:dm_history). The
// page has the messages before the one numbered `before`, or the latest messages if `before`
// is undefined. Return whether the request was sent.
export const sendDMHistory = (person, before) => sendJSON({dm_history: person, before});

// Tell the server that the person read the direct messages from a person up to the message
// numbered `seq` (see Game:dm_read). The server answers with the person's list of direct
// messages.
export const sendDMRead = (person, seq) => sendJSON({dm_read: person, seq});

// Report the direct message numbered `seq` from a person, with a note (see
// Game:dm_report). The server answers with {type="dm_reported", with, problem}. Return
// whether the report was sent.
export const sendDMReport = (person, seq, note) => sendJSON({dm_report: person, seq, note});

// Block direct messages between the person and another person, by the other person's ID,
// or unblock them if `blocked` is false (see Game:dm_block). The server answers with the
// person's list of direct messages, or with {type="dm_problem"}. Return whether the
// request was sent.
export const sendDMBlock = (person, blocked) => sendJSON({dm_block: person, blocked});

// Tell the server that the person closed the menu that a request opened. The server then
// stops sending updates to that menu.
export const sendClosedMenu = (request) => sendJSON({closed_menu: request});
