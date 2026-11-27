# Redesign of the chat and proposals

This document describes a new layout for the page and a new flow for writing proposals.
The goal is a site that looks like a familiar social network, where the rules define the
site's places and what they show. Nomic is one set of rules on that platform. The site has
to work with a few hundred people and a long history, and the code has to stay simple
enough for one person to maintain.

The first version comes first in this document. "Later" lists the parts that wait.

## Problems with the current design

- Typed text can be a chat message or code, so people who don't read code see code.
- The general chat is also the game's record. Proposals, announcements, replies to commands
  and conversation all share one feed.
- Information is split between the general chat and the side panel.
- A proposal's only description is its `#` comments, and its title is its first line of
  code.
- Panels are the only part of the site's structure that the rules define.
- After every change, the game works out every online person's panels again.

## Events, handlers and views

The game has three layers.

- The event log is the game's data. Events never change.
- Handlers are the actions that players say, like `when $person says (propose: $code)`.
  Handlers check requests and make events happen. Handlers are the only code that changes
  the game. The command bar and the widgets both call handlers.
- Views show the game. Places, panels, menus, titles and the replies to a request are all
  views. A view runs in a transaction that's always rolled back, so a view can't change
  anything (the rolled-back-views invariant).

A view is a pure function of the event log. A view for one person also depends on the
viewer. Nothing else is an input, so working out a view again with the same events always
gives the same result.

- Views don't read the clock. A view that shows when something happened queries the event
  and reads the time with `(the time of $handle)`.
- Views don't use randomness. The kernel gives views none.
- A view shows a time with a `(Timestamp $seconds)` widget. The page draws a past time like
  "3 hours ago" and a future time like "closes in 12 minutes", and the page keeps the text
  up to date. So a countdown never needs the server.
- A deadline that passes changes the game only through an event, like the timer that
  decides a proposal. That event is what makes views change.

### Time in handlers

The kernel removes `(now)`. Code that needs the time gets the time from the request or the
event that the code handles.

- `(the event that's happening)` is the handle of the event that a listener runs after,
  like `(the time of (the event that's happening))`. A timer's action runs after the
  timer's ($timer went off at $time) event, so the action gets that event's handle.
- `(the time of the request)` is the time of the request that a handler handles.
- Both are errors in a view. Each one is the time of the entry that the game is handling,
  so a replay gets the same times.
- A helper that needs a time takes the time as an argument, like `(voting on $prop has
  ended by $time)`.

The rules keep each feature's events, handlers and views together in one file, like
`rules/03-proposals.nom`. Players read and change rules one feature at a time.

The page only draws views and sends requests. Game logic stays out of the JavaScript.

## Layout

The page has three columns.

- The left rail lists places. The starting rules define two chat channels (#general and
  #off-topic) and two forums (Proposals and Topics). Each place shows an unread badge.
- The middle column shows the place that's open. A chat channel is one stream of messages.
  A forum is a list of threads, and each thread is about a reference, like (Proposal 8). A
  thread's page shows the reference's menu at the top and the discussion below.
- The right panel shows the rules' panels, like the scores and the actions that a player
  can take. In a community that's mostly social, the panel shows the group's information.

Every message belongs to a thread. The general chat is the thread of `(Channel "general")`.

A card in the Proposals forum shows the proposal's title, author, status, vote bar, number
of comments and unread mark.

### Places

A place is a view with a view kind. The rules define the places and the rail's order of
them. A place's query, `(the threads in $place)`, gives the same items to everyone. The
kernel shows each person only the items that the person can read.

A place's query gives one page of items, like the first 50. The kernel gives the rules
indexed orderings of threads, like newest first and by latest activity. So a page is cheap
to read however long the history is. A ranking that the rules compute has to look at every
item. That's fine for a small place.

The first view kinds are a stream, a forum and a page of widgets. Today's panels become
pages of widgets. The page draws each kind on wide screens and on phones.

### Notices

The bell in the header opens an activity feed of notices, like "Proposal 8 passed" and
"alice got 3 points (Rule 12)". Each notice can link to a reference. A new notice also
shows as a toast. The rules send notices with a new action, and the rules decide who gets
each notice. Notices don't go in the general chat.

A proposal's outcome also appears as a short system line in the proposal's thread.

### The page's own chrome

The page owns the rail, the header, the bell, the composer, the command bar and the
proposal editor. The rules decide what goes in the rail, but they can't remove the rail.

- The game has to stay fixable. A proposal can break the place where people vote. The
  command bar and the proposal editor always work, so players can still propose a fix.
- Each message always shows a moderation control. The rules decide what moderation does.
- Fixed view kinds keep a proposal from imitating a login form or hiding the "only you"
  mark.
- Each community gets an accessible, fast site that works on phones.

Themes stay CSS that the server's operator installs.

## Input

The chat input only sends text. Text is never run as code.

The command bar runs code. Ctrl-K or a leading `/` opens the command bar, which has the
current completion and highlighting. The command bar calls the same handlers that the
widgets call, like `vote yes on (Proposal 8)`. The command bar sends code from the thread on
screen, so `(the thread of the request)` still works.

The server's replies to a person's input are only for that person. The page shows each reply
in the thread where the person typed it, with an "only you" mark. A reply is the code that
ran, an error or a view. For example, `propose:` typed in #general shows "You made Proposal
8" with a link, and #general gets nothing else. Replies stay out of the history, as they do
now.

Because chat messages are events, a group can still play a purely verbal game. A rule can
react to a message like "vote yes" and record a vote.

## Proposals

### The editor

"New proposal" opens the editor on its own page. The editor's page has an address, so a
reload keeps the draft.

- The editor has a title field, a description field and a code editor. The description
  uses the same formatting as chat messages.
- "Draft code" asks the drafting helper to write code from the description. This button
  replaces the separate AI dialog.
- The Check button checks the code. The check pane shows the rules' report: the problems,
  the changes to the rules, what the proposal needs and the events that it would cause.
- A compile error underlines its line in the code. "Go to" moves the cursor to the line.
  "Fix with AI" sends the code and the problem to the drafting helper. A problem without a
  location shows in the check pane only.
- Preview shows the proposal as voters will see it. Publish is available once the check
  finds no problem. After publishing, the page opens the proposal's thread.
- The editor saves drafts in the browser's storage as people type. "My drafts" lists the
  drafts in that browser.
- "Revise" on a published proposal opens a new draft with the proposal's title, description
  and code. The rules decide whether publishing a revision withdraws the old proposal.

### The proposal event

The event becomes `($author proposed $code titled $title in $thread: $description)`.

- Voters approve a fixed title, description and code, because events never change. A
  description that is a message could be edited or hidden after the votes.
- `$thread` is the thread where the author proposed, like a topic, or nil. A topic shows a
  card for each proposal that was made in the topic, so an idea and its revisions stay in
  one place. Each proposal still has its own thread for discussion.
- The proposal's title comes from `$title`, not from the first line of the code.
- `#` comments keep their current job. The kernel saves each definition's comment with its
  rule. The description explains the change, and the comments explain the rules.

### What the kernel builds in and what the rules decide

The kernel and the page build in the editor, its problem markers, the drafts and the
drafting helper.

The rules decide the rest.

- The rules name the handler that Publish calls. The starting rules use `propose`, and its
  checks decide whether a person can publish.
- The rules name the action that a check calls. That action returns the report as a view,
  like `show the dry run report` does now.
- A widget like `button "New proposal" opens the proposal editor` puts the button where the
  rules want it.
- A rule can require a description, change the report or rename the actions without a
  change to the page.

## Performance

The event log is in SQLite, and each argument position has an index. So one query stays
fast as the history grows. Today the cost is in `Game:show_panels`, which works out every
online person's panels again after every change, without limits. With 100 people online,
one chat message makes 100 complete recomputes.

A view is a pure function of the event log, so a view changes only after an event that
the view reads. The kernel uses that fact and caches nothing else.

1. While a view runs, the kernel records the event stubs that the view's queries read.
   Every query goes through `query` in `lib/sandbox.lua`, so the kernel records the stubs
   there. The set comes from the code that ran, so the set can't miss a stub after a rule
   change. A different code path in the view needs an event that the view read first.
2. When an event happens, the kernel marks the open views that read the event's stub. The
   kernel works out the marked views again at the next tick. An enactment marks every view,
   because an enactment can change any view's code.
3. The kernel pushes each new message to the open feeds of the message's thread, for the
   people who can read the message. A new message makes no view run. Only hiding a
   message, or a revert, changes older messages, and `chat_stale` already handles those.
4. The kernel works out only the places that people have open. A place is the same for
   everyone, so the kernel works out each open place once. Per-person panels are worked
   out for each person who is online.
5. Views have an instruction limit. Views aren't part of the history, so a limit can't
   break the replay invariant. A view that runs out of instructions shows an error, so a
   slow view can't stall the server.
6. The kernel works out views at most once each second, and it combines the changes in
   between.

The kernel doesn't match events' arguments, and the rules don't declare what their views
read. Either one would let a view go stale after a rule change.

For example, take 300 players with 50 online, and a busy minute with 30 chat messages and
2 votes. Today that's about 1,600 recomputes of every panel. With these changes, each
message is a push with no rule code, except for the views that show messages. Each vote
works out again the views that read votes, and an open place is worked out once. That's a
few dozen views in the minute.

## Work to be done in the first version

### Kernel and server

1. Replace `(now)` with `(the event that's happening)` and `(the time of the request)`, and
   make both errors in views. Document that views are pure functions of the event log and
   the viewer.
2. Record the event stubs that each view reads, and work out a view again only after an
   event with one of those stubs, or after an enactment.
3. Push new messages to the open feeds of their thread.
4. Give views an instruction limit, and work out views at most once each second.
5. Give every message a thread, and make the general chat `(Channel "general")`. Update
   `Game:threads`, `Game:thread_messages` and KERNEL.md.
6. Let the rules define places with view kinds. Work out only the places that people have
   open.
7. Give the rules indexed orderings of threads, like newest first and by latest activity,
   with a page size.
8. Add notices. A notice is an event with an audience, a text and an optional reference.
   Send notices to the page as their own message type.
9. Return a compile error's location with checks as {line, column}.
10. Add the widget that opens the proposal editor. The widget names the publish handler and
    the check action.
11. Let the drafting helper take a description, existing code and a problem to fix.

### Rules

1. Define the places #general, #off-topic, Proposals and Topics, with their view kinds.
2. Change the proposal event to the new arguments in `rules/03-proposals.nom`, and take the
   proposal's title from the event.
3. Replace announcements in the general chat with notices in `rules/02-points.nom`,
   `rules/03-proposals.nom`, `rules/04-voting.nom` and `rules/06-winning.nom`.
4. Move topics into the Topics forum in `rules/08-topics.nom`, and show the proposals that
   were made in each topic.
5. Show times in views with `(Timestamp $seconds)`, like the deadline of a proposal.
   Change the two uses of `(now)` in `rules/04-voting.nom` to take the time of the timer's
   event.
6. Add the "New proposal" button to a panel.

### Page

1. Build the left rail, the forum view with proposal cards, and the thread page.
2. Build the view kinds: stream, forum and page of widgets.
3. Show future timestamps as countdowns.
4. Build the activity feed and the toasts.
5. Move the rules' panels into the right panel as pages of widgets.
6. Make the chat input send only text, and add the command bar.
7. Show replies in the thread where the person typed, with an "only you" mark.
8. Build the proposal editor and the "My drafts" list.
9. Update the themes for the new layout.

### Tests

Test places, view kinds, notices and the new proposal event. Test that a view isn't worked
out again after an event that the view doesn't read, and that a view that runs out of
instructions shows an error. Test that reading the time in a view is an error. The harness
checks the replay invariant for each new event.

## Order

1. Views as pure functions, recording what views read, pushing messages, and limits on
   views. These changes help the current page too.
2. Messages in threads, and places with view kinds.
3. Notices.
4. The command bar and replies in place.
5. The proposal event and the editor.

## Later

- Places that differ for each viewer, like a home feed of the people that the viewer
  follows: `(the threads in $place for $viewer)`.
- More view kinds, like profiles.
- Menus on messages and on forum cards, so upvotes, reactions and pins can be rules.
- Direct message threads in place of private messages in public threads, and mentions that
  send notices.
- Drafts stored on the server, so drafts follow a person between devices.
- Checks as people type.
- Locations of runtime errors in checks.
- Rules that pick a theme or set its color tokens.

## Open questions

- Existing games record proposals with the old event. The kernel needs a plan for those
  games, or the redesign starts new games.
- Moderation might need a way to hide a whole proposal's text.
- A page of past events could be useful, but many events are private. If the game has one,
  the rules define which events it shows and to whom.
- Recording only stubs might still recompute too often. A busy event, like votes during a
  close vote, would recompute every view that reads votes.
