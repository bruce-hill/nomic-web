// The messages that the page has been sent, by their number in the chat, as the server
// sent them (see messageRow in log.js), which quotes of them show (see format.js). A
// message that the page wasn't sent, or that's from before the ones it was sent when it
// connected, can't be quoted.
export const knownMessages = new Map();

// The row of a message in the log, if it's there
export const messageRowOf = (id) => document.querySelector(`.feed .row[data-id="${Number(id)}"]`);
