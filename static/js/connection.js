// The WebSocket to the server, which sends JSON messages with a `type`, and is sent code to run
let socket = null, heartbeat = null;
// How often to tell the server that the page is still here, which drops connections that
// say nothing for 90 seconds (see play in server.lua). Browsers can slow timers in
// background tabs down to once a minute, which is still often enough.
const HEARTBEAT_MS = 25 * 1000;

// Connect as whoever the session cookie says, or as a guest named `name`, dropping any
// connection there was, and call onMessage with each message from the server, and
// onClose when the connection closes
export function connect(name, onMessage, onClose) {
  if (socket) socket.onclose = null, socket.close();
  clearInterval(heartbeat);
  const proto = location.protocol === "https:" ? "wss:" : "ws:";
  const query = name ? `?name=${encodeURIComponent(name)}` : "";
  socket = new WebSocket(`${proto}//${location.host}/ws${query}`);
  socket.onmessage = (ev) => onMessage(JSON.parse(ev.data));
  socket.onclose = (ev) => { clearInterval(heartbeat); onClose(ev); };
  heartbeat = setInterval(() => sendJSON({ping: true}), HEARTBEAT_MS);
}

// Send a message to the server, and return whether it was sent
function sendJSON(message) {
  if (!socket || socket.readyState !== WebSocket.OPEN) return false;
  socket.send(JSON.stringify(message));
  return true;
}

// Send code (or table talk) to run, from a thread (see threads.js), or the general chat.
// The server shows code as "input" when it runs it, but not table talk, which is announced.
export const send = (text, thread) => sendJSON({code: text, thread: thread || undefined});

// Ask for the messages in a thread, which come as {type: "history", thread, messages}
export const sendHistory = (thread) => sendJSON({history: thread});

// Put the game back as it was after the entry with seq `after` (see Game:revert), which
// only admins can do
export const sendRevert = (after, reason) => sendJSON({revert: after, reason});

// Ask for the menu of something that was clicked, by its reference (see menus.js), and
// return whether it was asked
export const sendMenu = (reference, request) => sendJSON({menu: reference, request});

// Say that the menu that a request opened was closed, so the server stops working it out
export const sendClosedMenu = (request) => sendJSON({closed_menu: request});
