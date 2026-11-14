// The WebSocket to the server, which sends JSON messages with a `type`, and is sent code to run
let socket = null;

// Connect as whoever the session cookie says, or as a guest named `name`, dropping any
// connection there was, and call onMessage with each message from the server, and
// onClose when the connection closes
export function connect(name, onMessage, onClose) {
  if (socket) socket.onclose = null, socket.close();
  const proto = location.protocol === "https:" ? "wss:" : "ws:";
  const query = name ? `?name=${encodeURIComponent(name)}` : "";
  socket = new WebSocket(`${proto}//${location.host}/ws${query}`);
  socket.onmessage = (ev) => onMessage(JSON.parse(ev.data));
  socket.onclose = onClose;
}

// Send a message to the server, and return whether it was sent
function sendJSON(message) {
  if (!socket || socket.readyState !== WebSocket.OPEN) return false;
  socket.send(JSON.stringify(message));
  return true;
}

// Send code (or table talk) to run.
// The server shows code as "input" when it runs it, but not table talk, which is announced.
export const send = (text) => sendJSON({code: text});

// Put the game back as it was after the entry with seq `to` (only admins can)
export const sendRevert = (to, reason) => sendJSON({revert: to, reason});
