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
// item stay live: the reply count comes from the thread's summary (see threads.js). The
// server sends the feeds again when a post's reactions or body change. A theme can
// restyle the tabs and the items, like one that looks like a forum or a link aggregator.

const SELECTED_KEY = "nomic-feed";
// The feeds as the server sent them: a list of {name, posts, authors, bodies, reactions}
// or {name, error} (see Game:feeds). `authors`, `bodies` and `reactions` are by the
// post's reference.
let feeds = [];
let selected = load(SELECTED_KEY);

export function setFeeds(list) {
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

// An item for a post in a feed. The item shows the post's topic as a link to the post's
// thread, the post's starter, the number of replies, the time of the last message, the
// start of the post's body and the post's reactions.
function postItem(feed, post) {
  const summary = threadSummary(post), bodyText = feed.bodies && feed.bodies[post];
  const item = element("article", "feed-item");
  const title = element("a", "feed-title", fullTitle(post) || post);
  title.href = threadAddress(post);
  const meta = element("div", "feed-meta");
  const author = feed.authors && feed.authors[post];
  meta.append(author ? nameNode(author, "feed-starter") : element("span", "feed-starter", "Game"));
  const replies = summary && summary.count ? summary.count : 0;
  meta.append(element("span", "feed-replies", replies === 1 ? "1 reply" : `${replies} replies`));
  if (summary && summary.time) {
    meta.append(element("time", "feed-last", new Date(summary.time).toLocaleString([],
      {month: "short", day: "numeric", hour: "numeric", minute: "2-digit"})));
  }
  item.append(title, meta);
  if (typeof bodyText === "string") {
    const body = element("div", "feed-body");
    body.append(formatMessage(bodyText));
    item.append(body);
  }
  const reactions = reactionsElement(feed.reactions && feed.reactions[post], post);
  if (reactions) item.append(reactions);
  return item;
}

export function showFeeds() {
  const section = $("post-feeds"), current = currentFeed();
  if (!current) return section.replaceChildren();
  const items = element("div", "feed-items");
  if (current.error) items.append(element("p", "feed-problem", `This feed failed: ${current.error}`));
  else if (!current.posts || !current.posts.length) items.append(element("p", "feed-empty", "There are no posts yet."));
  else items.append(...current.posts.map((post) => postItem(current, post)));
  section.replaceChildren(tabs(current), items);
}
