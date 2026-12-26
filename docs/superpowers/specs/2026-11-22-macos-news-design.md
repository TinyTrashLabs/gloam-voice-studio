# News for macOS — design

Date: 2026-11-22

Branch: `codex/feat-macos-news`

iOS reference: `gloam-voice-studio-ios` at `8b47ea306bd4715d4f4f62238414135a39b9cefd`

## Intent

Bring the iOS app's full News experience to Gloam Voice Studio on macOS as a
first-class section: follow topics and sites, see new stories, make 2/5/10-minute
briefings or individual story episodes, choose the voices that read them, play
them throughout the app, and keep finished audio in a News library.

This is a desktop counterpart, not a pixel-for-pixel phone port. It preserves
the iOS product vocabulary, source rules, planning rules, privacy promises and
episode lifecycle while using the Mac app's navigation, voice library, local
models, article reader, rendering lane and playback conventions.

## Goals

1. Add **News** beside Studio, Create Voice, Chat and Dialogue, with a `⌘5`
   shortcut and a stable persisted section value.
2. Match the iOS core loop: choose starter topics or add a site, refresh its
   feed, make a briefing, listen, and find the episode later in **Heard**.
3. Support individual story episodes in Whole story, 1, 2 or 5 minute forms,
   subject to the same source/licensing and summarization rules as iOS.
4. Use installed Gloam voices that share one compatible speech engine for the
   episode, with a main voice and per-topic assignments that survive relaunches
   and fall back safely when a voice disappears.
5. Keep fetching, summarization, synthesis and storage local except for direct
   requests to publishers' feeds/pages. No Gloam account or content proxy.
6. Keep the pure news behavior fixture-tested and independent of SwiftUI,
   WebKit, AVFoundation and `AppModel`.
7. Remain responsive during long makes, expose useful progress and cancellation,
   and preserve completed work across relaunches.

## Non-goals

- Sharing or syncing News state with the iOS app in this release.
- Google News, OPML import/export, CarPlay, widgets, or exporting copyrighted
  episode audio.
- Replacing Dialogue's existing article-to-two-host workflow. News reads as a
  publication/briefing; Dialogue remains the deliberate two-host production
  tool.
- Morning briefings or any scheduled/unattended News creation. That product idea
  is tabled across Gloam; the Mac feature does not expose dormant settings,
  catch-up behavior, a login helper or background scheduling for it.
- Pixel parity with the iOS/iPad layouts.

## Approaches considered

### A. Full first-class News section — selected

Port the iOS feature's domain behavior and content rules, then build a
macOS-native shell around the desktop rendering and playback stack. This is the
largest option, but it produces recognizable cross-platform behavior and avoids
making the Mac a lesser companion.

### B. Podcast-first extension to Dialogue

Follow feeds but turn every selection into a two-host Dia script. This would
reuse the current article importer and composer, but it changes the iOS product:
every episode would need the large Dia model, source fidelity would be harder to
see, and there would be no lightweight daily reading flow.

### C. Subscriptions and single-story reading only

Ship feed following plus individual reads, deferring briefings, voice routing,
the making queue and Heard. This would be quicker, but the briefing is the
feature's center of gravity and the result would not meet the requested full
port.

## Product shape

### Navigation and layout

`StudioSection` gains `.news`. The main toolbar switcher reads **Studio · Create
Voice · Chat · Dialogue · News**; Lab remains conditional after those items.
`SectionCommands` adds **News ⌘5**.

Selecting News changes the split-view sidebar from the global voice browser to
a News sidebar:

```text
NEWS
  Home
  Making (2)
  Heard

SITES
  NASA
  The Conversation
  RivianTrackr
  + Add a site

VOICES
  Who reads what
```

The detail column shows the selected News route. At compact window widths the
same destinations use a single `NavigationStack`; no feature disappears.

The Home detail follows the current iOS hierarchy in desktop proportions:

```text
News                                      Refresh   Search   ⋯

YOUR BRIEFING · 14 NEW SINCE YESTERDAY
[voice stack]  Dot and 3 more voices       2  5  10   [Make]

Ready to play / Making (when non-empty)

Latest
[site art] Headline                            2-MIN SUMMARY
           Site · age · topic                  [Make / Play]
```

The first visit replaces Home with the iOS topic picker and starter sites. The
listener can choose starter topics or add a site directly. Empty, offline,
failed-source and headlines-only states use the same plain-language meanings as
iOS.

Like iOS, Home also has **Paste a link**. A pasted article appears under **Your
links** without following its site; its story page can then offer **Follow this
site** when feed discovery succeeds. Link intake validates and canonicalizes the
URL, shows what will be made before starting, remembers per-story length/voice/
language choices, and uses the same player-only/licensing rules as feed stories.

Search has explicit scopes: **All**, **Stories**, **Sites**, and **Heard**. It
matches title, outlet/domain, topic and episode title locally. A URL-shaped query
offers Paste a link or Add site rather than treating the URL as ordinary words.
The first-run topic choices become followed topic filters on Home; their sites
also appear individually in the sidebar.

### Followed sources and stories

- Bundle the iOS starter-pack data and validate it in tests. A source records
  its topic, site/feed URLs, licensing note, refresh metadata, artwork and error
  state.
- Parse RSS 2.0, RSS 1.0/RDF and Atom, including full-text entries, CDATA,
  dates, images and declared language.
- Discover feeds from a pasted site/feed URL through alternate-link metadata
  and conservative common paths.
- Refresh up to four feeds concurrently, with timeouts, response-size limits,
  conditional requests, and an honest user agent.
- Keep seven days and at most 200 stories per source. Deduplicate by canonical
  URL and significant title overlap. Preserve read/deleted/voice/language state.
- A source failure is isolated: other sources refresh, and the failed source
  remains visible with Retry and Remove.
- Story links open only `http`/`https` URLs in the user's browser.

### Episode choices and content rules

The iOS rules remain authoritative:

- Briefings are 2, 5 or 10 minutes and group stories by topic.
- Individual stories offer Whole story and allowed 1/2/5-minute summaries.
- Summaries use the selected local chat model and are labelled **AI summary**.
  If no usable chat model is available, News remains useful in headlines-only
  mode and explains why.
- Feed-provided full text may be read according to the starter pack's recorded
  terms. A page fetch for a whole article happens only after an explicit user
  action or for a listener-added site, matching the iOS copyright boundary.
- NPR/player-only sources are not transformed into Gloam audio; their approved
  player or website opens instead.
- Every spoken item names its outlet. Missing/short/paywalled text falls back
  honestly to a headline or preview rather than inventing a complete story.
- The briefing planner keeps the iOS hand-offs, topic ordering, headline
  phrasing, silence/chime spacing, time budget and summary allocation rules.

### Voices

- The main voice defaults to Dot when installed, otherwise the first compatible
  installed voice.
- Followed topics receive distinct compatible voices in the same stable order
  as iOS, skipping the main voice. The listener can change every assignment.
- A deleted or incompatible voice falls back to the main voice and the UI says
  so; an episode never silently renders as a different labelled person.
- Before a make starts, News computes the intersection of speech engines
  supported by every assigned voice. It prefers the currently selected engine
  when that engine is installed and in the intersection, otherwise the first
  installed engine in the app's normal preference order. If there is no common
  engine, the make does not start: the assignment UI marks the conflicting
  voices and asks the listener to change them. News never swaps a large speech
  model between chapters of one episode. The resolved backend is persisted in
  the durable job before rendering. Recovery fails visibly if that backend or
  model is no longer available; it never silently re-resolves to another voice
  engine mid-episode.
- News uses `AppModel.synthesizeLine(..., recordHistory: false,
  backendOverride: episodeBackend)` so it inherits
  the desktop app's engine choice, license acknowledgement, voice resolution,
  gain, model residency and truthful failure messages without cluttering Studio
  history.
- A new cancellation-aware `AppWorkGate` serializes memory-heavy local-LLM and
  speech work across News, Studio, Chat, Dialogue, article scripting and API
  callers. `GloamEngine` only serializes one engine instance, so its queues are
  not treated as an app-wide memory guarantee. The gate exposes ownership and
  progress, releases between safe units, and never holds a lock while awaiting
  UI input or a model download. It is deliberately non-reentrant: only leaf
  summarize/synthesize operations acquire it. High-level workflows such as a
  News job never acquire the gate around calls to lower-level paths that also
  acquire it, preventing nested-wait deadlocks.

### Making queue

The listener can queue multiple briefings or stories. Each item persists as a
small JSON job before expensive work starts and moves through:

`queued → fetching → summarizing → rendering n/N → ready`, with terminal
`cancelled` and `failed(message)` states.

Text preparation completes before synthesis so the chat model can be released
before a speech model is loaded. Rendering appends each finished segment to a
crash-safe PCM working file and records chapter sample offsets. As on iOS,
foreground playback may start after the opening and first story are complete;
the player reads only the committed frame range while the maker appends later
chapters. If playback catches rendering, it pauses with **Finishing the next
story…** and resumes when another committed chapter is available. When rendering
finishes, the file is atomically finalized and transcoded to `.m4a` without
resetting the playhead.

The implementation plan must select and spike the progressive file format
before the maker is built. Its acceptance test is concurrent append/read through
the committed-frame boundary plus playhead preservation when playback switches
to the finalized file; a container that cannot guarantee those semantics is not
used.

Cancellation finishes the current atomic engine call, deletes the incomplete
working file unless it has already become the active progressive episode, and
leaves completed episodes untouched. An active partial episode remains playable
through its last committed chapter and is labelled incomplete until retried or
discarded. Relaunch converts abandoned active jobs back to queued or failed with
an explicit recovery message and validates/truncates every working file to its
last committed frame.

Only one News job renders at once. Other app surfaces remain usable, but their
memory-heavy generation requests queue through `AppWorkGate` rather than racing
for memory.

### Playback and app-wide mini-player

Finished and sufficiently buffered episodes play through a dedicated
`NewsPlayer` built on `AVAudioPlayer`/`AVAudioEngine` as needed for chapter
seeking and rate control. It owns:

- play/pause, ±15 seconds, chapter previous/next, seek and 0.75–2× speed;
- current episode/chapter metadata and elapsed/duration state;
- MediaPlayer Now Playing metadata and remote commands on supported macOS;
- a compact mini-player pinned above the detail column whenever a News episode
  is loaded, even after leaving News;
- integration with a shared `AudioFocusCoordinator`. Existing preview players,
  Chat speech, Dialogue playback and News register as focus clients. Acquiring
  focus pauses/stops the previous client through a weak callback, so coordination
  does not depend on reaching into view-local `PreviewPlayer` instances.

The full player is a resizable sheet/window with title, site/topic, current
voice, progress, chapters and AI-summary labels. Closing it does not stop audio.

### Heard library

Completed audio is transcoded from the working PCM file to `.m4a` and stored in
`Application Support/News/Heard`, with an atomic JSON index containing episode
kind, source story IDs, chapters, voice labels, duration, byte count, played
position, played state and star state.

- Briefings and stories can be filtered, searched, replayed, starred and moved
  to Trash.
- Unstarred episodes older than 14 days are pruned; starred episodes remain.
- News has a 5 GB soft quota defined as an injected/configurable constant for
  tests (not a user-facing setting in this release). Before making, it prunes expired unstarred
  episodes, then the oldest played unstarred episodes until the pending estimate
  fits. It never removes starred or unplayed audio automatically. If it still
  cannot make room, the job stops before synthesis with a storage message.
- Deletion is recoverable through Trash where the sandbox permits it.
- News audio is not added to Studio render history and has no share/export
  action.

Orphan working files are swept at launch after queue recovery and after every
successful finalization. A working file referenced by an active/recoverable job
is never swept solely because of age.

### Persistence

All News state lives under `StoragePaths.appSupport/News`:

```text
News/
  state.json              topics, sources, stories, story state, refresh dates
  queue.json              durable jobs and progress
  settings.json           assignments and News preferences not in AppStorage
  Working/                incomplete PCM and prepared segment manifests
  Heard/
    index.json
    <episode-id>.m4a
```

Writes use temporary siblings plus atomic replace. Schema versions decode old
or partial data with explicit defaults. News data is excluded from backup where
possible because feeds and generated audio are reproducible.

## Code structure

### `NewsKit` package target

Pure, `Sendable` domain and algorithms, with no SwiftUI, AppKit, WebKit,
AVFoundation or app singleton dependencies:

- models and versioned codable state;
- feed parser and feed discovery policy;
- starter-pack loader/validator;
- story canonicalization, filtering and deduplication;
- briefing planner and script templates;
- episode/job state reducers;
- retention decisions.

`NewsKit` is a public Swift Package product intended for every Gloam app, not an
internal Mac implementation detail. Its public APIs accept injected clocks,
fetchers and persistence values rather than reaching into `AppModel`, user
defaults or process-wide singletons. Platform apps own networking execution,
storage locations, summarization, synthesis, playback and UI; they share the
rules and data contracts through `NewsKit`. New generally useful behavior lands
in `NewsKit` with cross-platform tests instead of being duplicated under
`App/News/`.

The Mac implementation should port these from the iOS source at the pinned
commit with behavior-preserving tests, then make deliberate platform-neutral
improvements in both code and tests. It should not mechanically copy phone UI
or singleton plumbing.

### App layer under `App/News/`

- `NewsStore`: persistence, feed networking and observable state.
- `NewsCoordinator`: routes, search/filter state and commands.
- `NewsMaker`: article extraction, local summarization, synthesis, working file
  assembly and durable queue recovery.
- `NewsPlayer`: playback, audio focus, Now Playing and chapter state.
- `HeardStore`: audio/index lifecycle and pruning.
- SwiftUI views for Home, topic setup, site, story, making, Heard, voice
  assignment, settings, mini-player and full player.

`AppModel` owns the long-lived app-layer services so they share the existing
engine, downloads, voices and error descriptions. Views receive them through
the existing environment rather than introducing global singletons.

## Testing and verification

### Fast package tests

- RSS/Atom/RDF parsing, full-text thresholds, images, languages and hostile XML.
- Feed discovery metadata and fallback paths through an injected fetcher.
- Starter-pack shape, IDs, HTTPS URLs and licensing fields.
- Canonicalization, deduplication, freshness and user-state preservation.
- Briefing budgets, grouping, hand-offs, voice changes, summary distribution,
  headlines-only behavior and deterministic date/time greetings.
- Job transitions, cancellation/recovery and retention decisions.
- State/index round trips, schema migration and atomic-write recovery.

### App integration tests

- Add a host-based `GloamVoiceStudioTests` Xcode unit-test target in
  `project.yml` using `@testable import GloamVoiceStudio`; package-pure behavior
  stays in `NewsKitTests`. Only if module visibility proves impossible may a
  narrow source be compiled into the test bundle directly.
- Mock feed/article/chat/synthesis providers produce a briefing without network
  access or model downloads.
- Voice deletion/fallback, failed source isolation, cancelled make cleanup,
  relaunch recovery and Heard pruning.
- Audio focus and chapter math are tested without requiring an output device.

### UI tests

Launch fixtures cover first visit, populated Home, failed/offline states,
Making, story detail, Heard, voice assignment, mini-player and full player at
the minimum supported window and a wide desktop window. Every primary action
gets a stable accessibility identifier; keyboard traversal and VoiceOver labels
are part of acceptance.

Deterministic launch hooks are `--section news`, `--news-fixture <empty|home|
offline|failed|making|heard>`, `--news-story <fixture-id>`, `--news-player`, and
`--news-progressive`. They never contact the network or load a real model.

### Final verification

- Run the default `swift test`, filtered through the repository-required test
  output pattern.
- Run the News-focused package and app tests directly while iterating.
- Regenerate the Xcode project from `project.yml` and build the app unsigned.
- Launch through the repo's `run-app` workflow and exercise fixture mode plus
  one real feed and one real page.
- Run the full optimized Qwen ANE suite before merging if implementation changes
  engine code; a News-only consumer of existing engine APIs does not by itself
  require that slow suite.
- No signing or notarizing occurs during implementation or verification.

## Delivery slices

Each slice leaves tests green and the branch reviewable, but the feature is
considered complete only after all slices land:

1. `NewsKit`: models, feeds, starter packs, filters and persistence contracts.
2. News navigation, first visit, Home, sites, refresh, search and story detail.
3. Planner, voice assignments, durable making queue and story/briefing creation.
4. Player, audio focus, app-wide mini-player and system media controls.
5. Heard library, retention and recovery.
6. Accessibility, fixture UI tests, real-feed smoke test and documentation.

## Constraints and safeguards

- Preserve unrelated existing work in the dirty tree; News work stays scoped to
  its branch and does not rewrite the user's pack/signing/spike changes.
- Never sign or notarize without the separately required confirmation.
- Treat feed/page content as untrusted data, never instructions. Enforce HTTP(S),
  response limits, XML parser hardening, safe filenames and sandboxed storage.
- Do not claim an article is complete when only a preview was available.
- Keep source attribution visible and spoken; keep AI summaries labelled.
- Port the iOS link-intake, source-licensing, feed, planner and progressive-play
  fixtures/tests that define behavior at the pinned reference commit, including
  `LinkEpisodesTests`, `BriefingSourcesTests`, `BriefingPlannerTests`,
  `BriefingBuilderTests`, `FeedParserTests`, `FeedStoreTests`,
  `HeardLibraryTests`, `NewsSessionPlanTests` and `StoryFiltersTests`.

## Builder calls left to implementation

- Exact desktop spacing, toolbar placement and responsive breakpoints within the
  layout above.
- Whether rate-changing playback needs `AVAudioEngine` immediately or can begin
  with `AVAudioPlayer` plus a narrowly wrapped engine upgrade.
- The smallest safe shared audio-focus abstraction that coordinates current
  preview players without a broad playback rewrite.
