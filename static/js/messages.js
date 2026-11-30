// The messages that the server sent the page, keyed by their number in the chat. Each
// value is the message as the server sent it (see messageRow in log.js). Quotes of a
// message show it from this map (see format.js). A quote can't show a message that the
// server didn't send the page, like a message from before the ones that the server sent
// when the page connected.
export const knownMessages = new Map();

// The address of a thread's page (see threads.js)
export const threadAddress = (reference) => "#" + encodeURIComponent(reference);

// The address of the page for the direct messages with a person, by the person's ID (see
// direct_messages.js)
export const messagesAddress = (id) => "#messages/" + encodeURIComponent(id);

// The row of a message in the log, or null if the log doesn't have the row
export const messageRowOf = (id) => document.querySelector(`.feed .row[data-id="${Number(id)}"]`);
