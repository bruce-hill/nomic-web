import {$, element, load, save} from "./dom.js";
import {formatMessage} from "./format.js";
import {reactionsElement} from "./log.js";
import {nameNode} from "./people.js";
import {fullTitle} from "./refs.js";
import {threadAddress, threadSummary} from "./threads.js";

// Feeds are lists of posts that the rules define (see feed $name for $viewer in
// KERNEL.md). The home page shows a tab for each feed, in the order that the rules define
// them. The first feed is the default, and the page remembers the tab that you chose. A
// feed's order changes only when the server sends the feeds again. The counts on each
// item stay live: the reply count comes from the thread's summary (see threads.js), and
// the reactions come from the post's opening message (see markFeedMessage). A theme can
// restyle the tabs and the items, like one that looks like a forum or a link aggregator.

const SELECTED_KEY = "nomic-feed";
// The feeds as the server sent them: a list of {name, posts} or {name, error}
let feeds = [];
// The opening message of each post in the feeds, by the post's reference
const openings = new Map();
let selected = load(SELECTED_KEY);

// Set the feeds, and the opening messages of the posts in the feeds (see Game:feeds)
export function setFeeds(list, opened) {
  feeds = Array.isArray(list) ? list.filter((feed) => feed && typeof feed.name === "string") : [];
  openings.clear();
  // The openings stay out of knownMessages, since a thread's history skips the messages
  // in knownMessages (see addHistory in log.js)
  for (const [post, message] of Object.entries(opened && typeof opened === "object" ? opened : {})) {
    openings.set(post, message);
  }
  showFeeds();
}

// The feed that's showing: the feed that the person chose, or the first feed
function currentFeed() {
  return feeds.find((feed) => feed.name === selected) || feeds[0];
}

function chooseFeed(name) {
  selected = name;
  save(SELECTED_KEY, name);
  showFeeds();
}

function tabs(current) {
  const bar = element("div", "feed-tabs");
  bar.setAttribute("role", "tablist");
  for (const feed of feeds) {
    const tab = element("button", "feed-tab", feed.name);
    tab.type = "button";
    tab.setAttribute("role", "tab");
    tab.setAttribute("aria-selected", String(feed === current));
    tab.addEventListener("click", () => chooseFeed(feed.name));
    bar.append(tab);
  }
  return bar;
}

// An item for a post. The item shows the post's topic as a link to the post's thread, the
// post's starter, the number of replies, the time of the last message, the start of the
// post's body and the opening message's reactions.
function postItem(post) {
  const opening = openings.get(post), summary = threadSummary(post);
  const item = element("article", "feed-item");
  const title = element("a", "feed-title", fullTitle(post) || post);
  title.href = threadAddress(post);
  const meta = element("div", "feed-meta");
  meta.append(opening && opening.from ? nameNode(opening.from, "feed-starter") : element("span", "feed-starter", "Game"));
  const replies = summary && summary.count ? Math.max(0, summary.count - 1) : 0;
  meta.append(element("span", "feed-replies", replies === 1 ? "1 reply" : `${replies} replies`));
  if (summary && summary.time) {
    meta.append(element("time", "feed-last", new Date(summary.time).toLocaleString([],
      {month: "short", day: "numeric", hour: "numeric", minute: "2-digit"})));
  }
  item.append(title, meta);
  if (opening && typeof opening.text === "string" && opening.text !== fullTitle(post) && !opening.censored) {
    const body = element("div", "feed-body");
    body.append(formatMessage(opening.text));
    item.append(body);
  }
  const reactions = opening && reactionsElement(opening);
  if (reactions) item.append(reactions);
  return item;
}

export function showFeeds() {
  const section = $("post-feeds"), current = currentFeed();
  if (!current) return section.replaceChildren();
  const items = element("div", "feed-items");
  if (current.error) items.append(element("p", "feed-problem", `This feed failed: ${current.error}`));
  else if (!current.posts || !current.posts.length) items.append(element("p", "feed-empty", "There are no posts yet."));
  else items.append(...current.posts.map(postItem));
  section.replaceChildren(tabs(current), items);
}

// Update an opening message after it was hidden or shown again, or after its reactions
// changed, and show the feeds again. The update format is {id, text, parts, censored,
// reactions} (see markMessage in log.js).
export function markFeedMessage(update) {
  let changed = false;
  for (const message of openings.values()) {
    if (message.id !== update.id) continue;
    Object.assign(message, {text: update.text, parts: update.parts, censored: update.censored,
      reactions: update.reactions});
    changed = true;
  }
  if (changed) showFeeds();
}
