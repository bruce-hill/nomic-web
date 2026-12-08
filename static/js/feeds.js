import {$, element, load, save, tabKeys, tabStops} from "./dom.js";
import {on} from "./events.js";
import {send} from "./connection.js";
import {formatMessage, withReferences} from "./format.js";
import {nameNode} from "./people.js";
import {fullTitle} from "./refs.js";
import {pageAddress} from "./address.js";
import {patchChildren} from "./widgets.js";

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
  announceFeed();
}

// Tell screen readers which feed the person chose, and how many posts the feed has
function announceFeed() {
  const current = currentFeed();
  if (!current) return;
  const count = current.items ? current.items.length : 0;
  $("feed-status").textContent = `${current.name}: ${count === 1 ? "1 post" : `${count} posts`}`;
}

function tabs(current) {
  const bar = element("div", "feed-tabs", {role: "tablist", "aria-label": "Feeds"});
  for (const feed of feeds) {
    bar.append(element("button", "feed-tab", feed.name, {role: "tab", "aria-controls": "feed-items",
      "aria-selected": String(feed === current), onclick: () => chooseFeed(feed.name)}));
  }
  tabKeys(bar);
  tabStops(bar);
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
  patchReactions(list, reactions, reference);
  return list;
}

// Change the buttons in a list of reactions to show `reactions`. A button for an emoji
// stays the same element, so a button that someone clicked keeps its focus.
function patchReactions(list, reactions, reference) {
  patchChildren(list, reactions.filter((r) => r && typeof r.emoji === "string"),
    (reaction) => fillReaction(element("button"), reaction, reference), (reaction) => reaction.emoji,
    (button, _, reaction) => fillReaction(button, reaction, reference));
}

// Make a button show a reaction, and return the button
function fillReaction(button, {emoji, count, mine}, reference) {
  const shown = [element("span", "reaction-emoji", emoji)];
  if (count > 0) shown.push(element("span", "reaction-count", String(count)));
  const code = `${mine ? "take back" : "react"} ${JSON.stringify(emoji)} ${mine ? "from" : "to"} ${reference}`;
  button.className = "reaction" + (mine ? " mine" : "");
  button.replaceChildren(...shown);
  button.setAttribute("aria-pressed", String(!!mine));
  button.title = mine ? `Take back ${emoji}` : `React with ${emoji}`;
  button.dataset.emoji = emoji;
  button.onclick = () => send(code);
  return button;
}

// An item for a post in a feed. The item shows the post's topic as a link to the post's
// page, the post's starter, the number of replies, the start of the post's body and the
// post's reactions. A post with a proposal also has the proposal's pill and status, and the
// item has the class "has-proposal" and the status as data-status, so that themes can style
// the item.
function postItem({post, author, body: bodyText, reactions: reacted, replies: count, proposal, status}) {
  const item = element("article", "feed-item");
  if (typeof proposal === "string") {
    item.classList.add("has-proposal");
    if (typeof status === "string") item.dataset.status = status;
  }
  const title = element("a", "feed-title", fullTitle(post) || post, {href: pageAddress(post), dataset: {post}});
  const meta = element("div", "feed-meta");
  const authorId = typeof author === "string" && author.match(PERSON)?.[1];
  meta.append(authorId ? nameNode(authorId, "feed-starter") : element("span", "feed-starter", "Game"));
  if (Number.isInteger(count)) {
    meta.append(element("span", "feed-replies", count === 1 ? "1 reply" : `${count} replies`));
  }
  if (typeof proposal === "string") {
    const badge = element("span", "feed-proposal", withReferences(proposal));
    if (typeof status === "string") badge.append(element("span", "feed-status", status));
    meta.prepend(badge);
  }
  item.append(title, meta);
  if (typeof bodyText === "string") item.append(element("div", "feed-body", [formatMessage(bodyText)]));
  const reactions = reactionsElement(reacted, post);
  if (reactions) item.append(reactions);
  return item;
}

// Change a post's item to show `item`. When only the reactions changed, the item keeps
// its element and its reaction buttons.
function updatePostItem(node, old, item) {
  const list = node.querySelector(":scope > .reactions");
  const rest = (it) => JSON.stringify({...it, reactions: undefined});
  if (!list || !Array.isArray(item.reactions) || !item.reactions.length || rest(old) !== rest(item)) {
    return postItem(item);
  }
  patchReactions(list, item.reactions, item.post);
  return node;
}

// Show the chosen feed. A post that stays in the feed keeps its item's element.
function showFeeds() {
  const section = $("post-feeds"), current = currentFeed();
  if (!current) return section.replaceChildren();
  let items = section.querySelector(":scope > .feed-items");
  const bar = tabs(current);
  // Replacing the bar would drop the focus from a tab that the person is using
  const focused = section.querySelector(":scope > .feed-tabs [role=tab]:focus");
  if (items) section.querySelector(":scope > .feed-tabs").replaceWith(bar);
  else section.replaceChildren(bar, items = element("div", "feed-items", {id: "feed-items", role: "tabpanel"}));
  items.setAttribute("aria-label", current.name);
  if (focused) bar.querySelector("[aria-selected=true]").focus();
  if (current.error) items.replaceChildren(element("p", "feed-problem", `This feed failed: ${current.error}`));
  else if (!current.items || !current.items.length) items.replaceChildren(element("p", "feed-empty", "There are no posts yet."));
  else patchChildren(items, current.items, postItem, (item) => item.post, updatePostItem);
}

// Show the current titles of the posts in the feed. An item that didn't change keeps its
// element, so the item's title doesn't change by itself.
function retitlePosts() {
  for (const link of $("post-feeds").querySelectorAll(".feed-title[data-post]")) {
    link.textContent = fullTitle(link.dataset.post) || link.dataset.post;
  }
}

export function initFeeds() {
  on("feeds", (msg) => setFeeds(msg.feeds));
  // The pages keep the titles, and pages.js handles "titles" first (see main.js)
  on("titles", retitlePosts);
}
