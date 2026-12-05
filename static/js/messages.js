// The address of a thread's page (see threads.js)
export const threadAddress = (reference) => "#" + encodeURIComponent(reference);

// The address of the page for the direct messages with a person, by the person's ID (see
// direct_messages.js)
export const messagesAddress = (id) => "#messages/" + encodeURIComponent(id);
