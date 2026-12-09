# Rule packages

Players should be able to choose a feature from a catalog and propose its rules together.
Adding emoji reactions or direct messages should take one proposal, even when the feature
needs many definitions. This lets the starting game stay small while giving players useful
ways to grow it.

A package supplies the source for an ordinary proposal. Players review and vote on the
expanded code. After enactment, each definition is an ordinary rule that players can change
independently. The kernel needs no concept of packages.

## Existing support

The game already accepts proposals with many definitions. The proposal editor can receive
a title, description and code, and the check request shows the changes, required approval
and effects of enacting the code. Enactment is atomic: a failure leaves none of its changes
in force. Definition events record each new rule and the proposal responsible for it.

Packages can use this path without introducing another way to enact code. The current
approval and protection rules govern every change, including changes to dependencies and
shared helpers. A catalog's recommendation gives a proposal no additional authority.

The starting files are useful source material, but they are not independent packages yet.
For example, `rules/posts.nom` calls reaction helpers when building feed items, and
`rules/top-feed.nom` ranks posts using reaction events. Reaction menus also live in
`rules/post-actions.nom`. Moving `rules/reactions.nom` alone would leave dependencies behind.

## Player experience

The catalog describes each feature, its behavior, its dependencies and any changes it
makes to existing rules. A player chooses a release and selects **Prepare proposal**.

The builder compares the release's requirements with the game's current public rules. It
shows which dependencies are already satisfied, which would be added, and which definitions
conflict. Dependencies that would be added appear in the same review as the chosen feature.
The player must be able to see the full scope before opening the proposal editor.

When the requirements match, the builder fills the existing editor with a suggested title,
description and the complete code. The player can edit everything, check the proposal and
publish it through the existing flow. Choosing a package does not publish a proposal or
cast a vote.

For example, choosing emoji reactions in a game with posts but no reactions produces one
proposal containing the reaction events, checks, queries and menus. Choosing a Top Posts
feed as well includes its rules after the reaction rules. The preview shows both features
and all replacements.

If the game has incompatible local changes, the builder explains which definitions need
adaptation and offers the package source for manual drafting. It does not silently overwrite
those changes. Players can still write and submit any proposal that the game's rules allow.

## Package contents

Keep the initial collection in this repository under `packages/`. Each release contains a
manifest, a short description and ordered Nomsu source files. Releases have a stable package
ID and an immutable version. A catalog entry identifies the repository revision and a
digest of the manifest and source files, so the builder can verify the exact release.

The manifest describes:

- The package ID, version, title, summary and source license.
- The kernel contract and starting rules baseline it targets.
- Exact dependency releases, with no version ranges in the first version.
- Source files in enactment order.
- Definitions it adds and definitions it deliberately replaces.
- The expected current source of definitions it requires or replaces.

The builder uses the same definition identities as the kernel, including actions, events,
handlers, listeners, menus, panels and registration hooks. It must account for the kernel's
shared identity for an action and an event with the same name. Human titles and file names
are insufficient for detecting collisions.

Expected source is compared using a specified canonical representation: normalized line
endings and the project's Nomsu formatter. Formatting differences alone should not make a
game incompatible. A matching source digest establishes an exact supported definition;
it does not establish that all behavior reachable from that definition is unchanged.

Package releases contain plain Nomsu. They have no install scripts, network imports or code
generators. The builder concatenates verified source in a deterministic order, with comments
marking package and file boundaries. The initial version supports definitions and required
registrations only; one-time data migrations need a separately written proposal.

## Dependencies and compatibility

Resolve the complete dependency graph before preparing code. Reject cycles, incompatible
requests for the same dependency, duplicate definition ownership and undeclared
replacements. Put dependencies before their dependents and use manifest order within each
release. The same releases and game snapshot must produce the same draft.

A dependency is satisfied by matching current definitions, rather than by finding a record
that its package was once adopted. Players may have changed or repealed those definitions.
If only some definitions match, report a partial match as a conflict; do not reinstall the
rest automatically. When a dependency matches fully, omit its source from the proposal.

An addition conflicts if its definition already exists. A declared replacement is allowed
only when its expected current source matches. A missing required definition or an unknown
kernel contract also prevents automatic preparation. These are limits of the builder, not
new restrictions on what players may propose.

The first catalog targets the supported minimal baseline and tested combinations of its
packages. It does not promise to recognize equivalent implementations in divergent games.
Exact checks catch known incompatibilities; the normal dry run remains necessary to find
compilation errors, unmet requirements, effects and broken views. Neither check proves
that a feature behaves correctly in every future state.

The game can change between preparation, checking, voting and enactment. A check describes
the state it ran against. The existing proposal rules continue to decide whether code can
be enacted later. Compatibility results are drafting advice and do not reserve definitions
or freeze the game while a vote is open.

## A smaller starting game

Keep a playable governance loop: player requests, proposal posts, checking, voting,
decisions, deadlines, protection, and views that explain and expose those actions. Keep
moderator appointment, bans, reports, hiding and the moderation log. Moderation remains a
core feature, including for the content introduced by optional packages.

The first extraction should be emoji reactions. Separate reaction menus from moderation
menus and let baseline feeds render without reactions. The Top Posts feed becomes a
separate package that depends on reactions. Keep small helpers that players can redefine
individually, and use the existing named menus and views where they allow features to
compose. Do not introduce a general extension framework before a concrete feature needs it.

Direct messages are the second package. Include private delivery, blocks, read markers,
conversation views and reporting through attestations. Its description must explain who
receives message copies, how blocking affects display, and how reports disclose evidence
to moderators. Its dependency on moderation is part of the feature.

Direct messages currently register a delivery hook. A package must declare that registration
as a replacement when another hook exists. Until there is a rule-defined way to compose
delivery handlers, two packages that require different hooks conflict. The builder must
not resolve this by letting whichever package runs last win.

Points, rewards, winning and extra notifications are candidates for later extraction.
Decide their boundaries after the first two features work independently. Removing optional
features from `rules/ORDER` also requires updating the baseline's views and instructions;
deleting file names alone is insufficient.

## Source history and later changes

The prepared proposal includes the exact package IDs, versions, source revision and digests
in its suggested description and source comments. This records where an unedited draft
came from. If a player edits the code, describe it as adapted from those releases. The
submitted code is always the authoritative content of the proposal.

The journal stores the expanded proposal code. Enactment and replay never fetch a package
or consult the catalog. Removing a catalog entry or changing a repository cannot change an
existing game. Packages create definitions through the existing definition events and keep
game data in events, preserving the replay and no-rule-variables invariants.

There is no installed-package registry in the first version. After adoption, the game's
current definitions determine what exists. Updating a package means preparing another
proposal against those definitions. Locally modified rules require explicit adaptation.
There are no automatic updates.

There is also no automatic uninstall. Removing a feature needs a proposal that considers
its dependents, views and existing events. Repealing definitions does not erase history or
private message copies. A package may document a removal approach, but reversing its
original source changes is not generally sufficient.

## Catalog and implementation boundary

Start with a curated catalog shipped with the application. Players can inspect its sources
in the repository and copy code manually before the catalog UI exists. Adding a catalog
entry changes what the application recommends; it does not add rules to any running game.

Keep manifest parsing, source verification, dependency resolution and draft assembly outside
the kernel. A browser library under `static/js/lib/` can handle the pure parts, with the
catalog UI opening the existing proposal editor. Reuse the kernel's parsing and definition
analysis through a narrow read-only interface where needed, rather than maintaining a
second interpretation of Nomsu definitions in JavaScript.

The builder needs only public current definitions and the kernel contract version. It
does not read private events or call the AI drafting helper. Serve catalog files as text
and data; do not execute repository code to discover package metadata. Use existing request
and proposal limits, and report when the expanded code is too large to submit.

External repositories can follow later. Resolve them to immutable, verified releases before
opening the editor. Repository access and trust remain outside the game's sandbox and
replay path. Version solving, automatic merging, package registries in game events and
automatic migrations are deferred.

## Delivery and validation

1. Extract a reaction package and its dependent Top Posts package. Make the baseline render
   and support proposals without either. Document the required definitions and replacements.
2. Extract direct messages with its moderation support. Confirm that the baseline works
   without the delivery registration and conversation views.
3. Add manifests and an offline builder that verifies sources, checks the dependency graph
   and produces deterministic proposal code. This makes the format reviewable before a UI.
4. Add the curated catalog and compatibility report, then connect preparation to the
   existing editor, check and publish flow.

Test the builder's guarantees with small fixtures: deterministic assembly, dependency
deduplication, conflicts, cycles, source tampering and partial matches. Test any new
read-only kernel interface with the small test rules and name the guarantee it provides.

Package integration tests should compile each supported combination, enact it through an
ordinary proposal and render its views without errors. Include adoption after the game has
already accumulated history. The harness should replay each game and verify the existing
replay invariant. Starting-rule and package tests should avoid assertions about current
message wording, menu contents or policy choices.

Run `make test` for implementation changes. The first release is ready when a player can
start from the minimal game, prepare and pass one proposal for reactions, and then do the
same for direct messages, with conflicts explained before publication and no catalog access
needed to restart or replay the game.
