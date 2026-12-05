import {$, element, load, save} from "./dom.js";
import {on} from "./events.js";
import {send} from "./connection.js";
import {formatMessage} from "./format.js";
import {nameNode} from "./people.js";
import {fullTitle} from "./refs.js";
import {threadAddress} from "./messages.js";

// Feeds are lists of posts that the rules define (see feed $name for $viewer in
// KERNEL.md). The home page shows a tab for each feed, in the order that the rules define
// them. The first feed is the default, and the page remembers the tab that you chose. A
// feed's order changes only when the server sends the feeds again. The server sends the
// feeds again when a post's replies, reactions or body change. A theme can
// restyle the tabs and the items, like one that looks like a forum or a link aggregator.

const SELECTED_KEY = "nomic-feed";
// A person as the server sends the person, like (Person "guest:alice")
const PERSON = /^\(Person "([^"]+)"\)$/;
// The feeds as the server sent them: a list of {name, items} or {name, error} (see
// Game:feeds). An item is {post, author, body, reactions, replies}. The rules decide an item's
// fields (see rules/06-posts.nom), and only `post` is required.
let feeds = [];
let selected = load(SELECTED_KEY);

function setFeeds(list) {
  feeds = Array.isArray(list) ? list.filter((feed) => feed && typeof feed.name === "string") : [];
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
  const bar = element("div", "feed-tabs", {role: "tablist"});
  for (const feed of feeds) {
    bar.append(element("button", "feed-tab", feed.name,
      {role: "tab", "aria-selected": String(feed === current), onclick: () => chooseFeed(feed.name)}));
  }
  return bar;
}

// The reactions on a post, as small buttons with an emoji and a count, or null for no
// reactions. `reactions` is a list of {emoji, count, mine}, and `reference` is the post's
// reference. A button with a count of 0 shows only the emoji. Clicking a button reacts
// with the emoji, or takes the reaction back if the person reacted with it (see
// rules/04-reactions.nom). Themes style the buttons.
function reactionsElement(reactions, reference) {
  if (!Array.isArray(reactions) || !reactions.length) return null;
  const list = element("div", "reactions");
  for (const {emoji, count, mine} of reactions.filter((r) => r && typeof r.emoji === "string")) {
    const shown = [element("span", "reaction-emoji", emoji)];
    if (count > 0) shown.push(element("span", "reaction-count", String(count)));
    const code = `${mine ? "take back" : "react"} ${JSON.stringify(emoji)} ${mine ? "from" : "to"} ${reference}`;
    list.append(element("button", "reaction" + (mine ? " mine" : ""), shown, {
      "aria-pressed": String(!!mine),
      title: mine ? `Take back ${emoji}` : `React with ${emoji}`,
      dataset: {emoji},
      onclick: () => send(code),
    }));
  }
  return list;
}

// An item for a post in a feed. The item shows the post's topic as a link to the post's
// thread, the post's starter, the number of replies, the start of the post's body and
// the post's reactions.
function postItem({post, author, body: bodyText, reactions: reacted, replies: count}) {
  const item = element("article", "feed-item");
  const title = element("a", "feed-title", fullTitle(post) || post, {href: threadAddress(post)});
  const meta = element("div", "feed-meta");
  const authorId = typeof author === "string" && author.match(PERSON)?.[1];
  meta.append(authorId ? nameNode(authorId, "feed-starter") : element("span", "feed-starter", "Game"));
  if (Number.isInteger(count)) {
    meta.append(element("span", "feed-replies", count === 1 ? "1 reply" : `${count} replies`));
  }
  item.append(title, meta);
  if (typeof bodyText === "string") item.append(element("div", "feed-body", [formatMessage(bodyText)]));
  const reactions = reactionsElement(reacted, post);
  if (reactions) item.append(reactions);
  return item;
}

function showFeeds() {
  const section = $("post-feeds"), current = currentFeed();
  if (!current) return section.replaceChildren();
  const items = element("div", "feed-items");
  if (current.error) items.append(element("p", "feed-problem", `This feed failed: ${current.error}`));
  else if (!current.items || !current.items.length) items.append(element("p", "feed-empty", "There are no posts yet."));
  else items.append(...current.items.map(postItem));
  section.replaceChildren(tabs(current), items);
}

export function initFeeds() {
  on("feeds", (msg) => setFeeds(msg.feeds));
}
