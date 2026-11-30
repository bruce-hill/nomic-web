// Events between the parts of the page. Each message from the server is an event named by
// the message's type (see connection.js). The parts of the page also send each other
// events, like "edit code". An event lets a part of the page act on a part that imports
// it, without the two importing each other.
const handlers = new Map();

// Call `handler` with the detail of each event named `name`. The handlers of an event run
// in the order that they were added.
export function on(name, handler) {
  if (!handlers.has(name)) handlers.set(name, []);
  handlers.get(name).push(handler);
}

export function emit(name, detail) {
  for (const handler of handlers.get(name) || []) handler(detail);
}
