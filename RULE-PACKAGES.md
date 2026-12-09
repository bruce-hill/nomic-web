# Rule packages

Players should be able to add a feature to the game with one proposal. Adding emoji
reactions or direct messages should not need players to write many definitions. This lets
the starting game stay small while giving players useful ways to grow it.

A package is a file of ordinary Nomsu source. Players load it into the proposal editor,
review and edit it, and publish it as a proposal. The kernel has no concept of packages.
After enactment, each definition is an ordinary rule that players can change on their own.

## How a player adopts a package

The catalog page lists the files in `packages/`. Each entry shows the file's header
comment, which describes the feature. A player selects **Load into editor**. The page puts
the file's text in the existing proposal editor, with a suggested title and description.

The player can edit everything. The player then uses the existing check and publish flow.
Loading a package does not publish a proposal or cast a vote.

The check already reports compile errors, the definitions that the code replaces, the
required approval and the effects of enacting it. It serves as the compatibility report.
No other builder, resolver or pre-check exists.

Players can also copy a file by hand. They can write and submit any proposal that the
game's rules allow.

## What a package file contains

A package is one `.nom` file in `packages/`. Its header comment has three parts:

- A description of what the feature does and who it affects.
- The definitions that the file requires, and the package that usually supplies each one.
- The definitions that the file replaces in the starting rules.

The rest of the file is plain Nomsu. It has no install scripts, network imports or code
generators. Definitions keep game data in events, so the replay and no-rule-variables
invariants hold.

A package that needs another package says so in its header. The player proposes the
required package first. A player can also paste both files into one proposal.

## Extension points in the starting rules

A package replaces definitions that the starting rules provide as small defaults. A
default does nothing useful by itself. For example, `(the reactions $viewer sees on $post)`
returns an empty list until the reactions package redefines it.

Feeds, reply views and menus call these defaults. This lets the starting game render and
play without any package. It also means that a package usually replaces a known default,
and the check shows the replacement as a diff.

Add a default only when a concrete package needs it. Do not build a general extension
framework. Keep the defaults small, so that players can redefine them one at a time.

## Packages

The first packages come from the starting rules. Line counts are estimates.

| Package | Lines removed | Left in the starting rules |
|---|---|---|
| Reactions | ~150 | A default for the reactions on a post, and menus that don't need reactions. |
| Top Posts | ~31 | Nothing. It requires reactions. |
| Direct messages | ~200 | Nothing. It requires moderation, which stays in the starting rules. |
| Scoring (points, rewards, winning) | ~60 | No-op defaults for giving points and rewards. |
| Notifications | ~78 | A no-op default for notifying a person. |

These remove about 500 lines of the starting rules' 1,464, or about 34%.

New packages can add features that the starting rules never had, such as polls, pinned
posts or tags. They need no changes to the starting rules.

### Reactions and Top Posts

The reactions package supplies the reaction events, checks, queries and menus. The
starting rules separate reaction menus from moderation menus. The starting feeds render
without reactions. Top Posts ranks posts with reaction events, so it requires reactions.

### Direct messages

Direct messages include private delivery, blocks, read markers, conversation views and
reporting through attestations. The package's description must explain three things:

- Who receives message copies.
- How blocking affects display.
- How reports disclose evidence to moderators.

The package registers a delivery hook. If the game already has another delivery hook, the
check reports the replacement. The player must adapt the package by hand. Two packages
that need different hooks conflict until the rules can compose delivery handlers. That
composition is deferred until a second package needs it.

### Later candidates

Replies (about 60 lines) and the moderation log (39 lines) could move out. Replies are
the target of hiding, reports and reactions, so extracting them changes moderation. Leave
both until the first packages work.

## What stays in the starting rules

The starting rules keep a playable governance loop and moderation.

- **The adoption path:** posts, proposals, checking, voting, approval, protection,
  deciding, timers and the voting deadline. Without these, players can't adopt a package.
- **Moderation:** moderators, hiding, bans, reports and the moderation log. Moderation
  remains a core feature, including for content that packages add.
- **Views:** the new feed, proposal pages, menus and the how-to-play page. These explain
  and expose the loop.

These are about 850 to 900 lines. Removing optional features from `rules/ORDER` also
requires updating the views and instructions. Deleting file names alone is not enough.

## Compatibility

The check is the only compatibility test. It describes the game state that it ran against.
The game can change before enactment, and the existing proposal rules decide whether the
code can be enacted. A catalog's recommendation gives a proposal no additional authority.

A package does not detect equivalent implementations in a game that players have changed.
The check shows the diff, and the player decides how to adapt the code. If a required
definition is missing, the check reports an error. Neither the catalog nor the check proves
that a feature behaves correctly in every future state.

## Source history and later changes

A package's text becomes the proposal's code. The journal stores that code. Enactment and
replay never fetch a package or consult the catalog. Changing or removing a package file
cannot change an existing game.

The suggested description names the package files that the draft came from. The submitted
code is always the authoritative content of the proposal.

There is no installed-package registry. After adoption, the game's current definitions
determine what exists. Updating a package means proposing new code against those
definitions. There are no automatic updates and no automatic uninstall. Removing a feature
needs a proposal that considers its dependents, views and existing events. Repealing
definitions does not erase history or private message copies.

## Implementation

The catalog is a page that ships with the application. It reads the files in `packages/`
as text and does not execute them. Adding a file changes what the application lists. It
does not add rules to any running game.

The page needs only a list of files, their header comments and their text. It opens the
existing editor through an event, like the other parts of the page. Existing request and
proposal limits apply. If a package is too large to submit, the check says so.

## Delivery order

1. Refactor the starting rules. Add the defaults, separate reaction menus from moderation
   menus, and make feeds render without reactions. Move reactions and Top Posts to
   `packages/`. Then move direct messages, scoring and notifications.
2. Add the catalog page and its **Load into editor** button.
3. Write one or two new packages, such as polls, to check that the format works for
   additions.

Step 1 can ship alone, because players can copy the files by hand.

## Tests

Compile and enact each supported combination through an ordinary proposal: the starting
rules alone, with reactions, with reactions and Top Posts, with direct messages, and with
all of them. Include adoption after the game has accumulated history. Render each view
without errors. The harness replays each game and checks the replay invariant.

Tests of the starting rules and the packages check that the rules compile, that a short
game runs, and that the views render. They do not assert current message wording, menu
contents or policy choices.

Run `make test` for implementation changes.

The first release is ready when a player can start from the minimal game, load and pass one
proposal for reactions, and then do the same for direct messages. No catalog access is
needed to restart or replay the game.

## Deferred

These are not part of the first version:

- Dependency resolution and version pinning.
- Manifests, digests and pre-publication conflict reports.
- External package repositories.
- Composition of delivery handlers.
- Automatic updates, merges, uninstalls and data migrations.

If players meet real conflicts that the check does not explain, add a read-only kernel
method that reports which definitions a package adds and which already exist. Reuse the
kernel's parsing for it, so that the page does not need a second interpretation of Nomsu.
