# macOS News Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add the full iOS-style News experience to Gloam Voice Studio for macOS while extracting portable news rules into a public `NewsKit` Swift package product for reuse by other Gloam apps.

**Architecture:** `NewsKit` owns `Sendable` models, feed parsing/discovery, source and story rules, search, briefing planning, engine compatibility, durable job transitions and retention. The macOS app owns sandbox storage, network execution, article extraction, model orchestration, progressive audio, playback and SwiftUI; it injects platform capabilities into the shared core and never puts AppKit/WebKit/AVFoundation/AppModel dependencies into `NewsKit`.

**Tech Stack:** Swift 6.2, Swift Package Manager, SwiftUI, Observation, Foundation/XMLParser, WebKit, AVFAudio/MediaPlayer, XcodeGen, XCTest.

**Spec:** `docs/superpowers/specs/2026-11-22-macos-news-design.md`

## Global Constraints

- macOS deployment target remains 14.0; the existing package remains iOS 17 compatible.
- Morning briefings and all scheduled/unattended News creation are out of scope.
- One episode uses one persisted common compatible speech backend; never swap models between chapters.
- Treat feed/page text as untrusted data; only fetch/open HTTP(S), cap responses, harden XML parsing and use safe filenames.
- Keep outlet attribution visible and spoken; label AI summaries and preview-only content honestly.
- News audio is private app data, has no share/export action, and does not enter Studio render history.
- No new third-party dependencies.
- Preserve unrelated dirty-tree changes in packs, signing scripts, spike code and marketing.
- Do not sign or notarize. If signing becomes necessary, stop and ask before every run.
- Test output must be filtered through `grep -E "error:|failed|Executed|passed after|skipped" | tail -30`.

## Review Focus

- A malicious or oversized feed must fail that source without hanging refresh or damaging other source state; Task 2 adds hostile XML and byte-limit tests.
- A voice or model disappearing after a queued job was persisted must fail visibly without silently changing speaker/backend; Task 4 and Task 7 pin recovery behavior.
- App-wide memory work must not deadlock through nested gate acquisition or starve cancellation; Task 7 tests FIFO, cancellation and explicit non-reentrancy.
- Progressive playback must never read uncommitted/truncated frames or jump backward when finalization swaps files; Task 8 spikes and tests the append/read/finalize contract first.
- Low disk space must never auto-delete starred or unplayed episodes; Task 4 and Task 9 test pruning order and quota refusal.

---

## File map

### Shared package

- `Sources/NewsKit/NewsModels.swift` — public topics, sources, stories, state and versioned snapshots.
- `Sources/NewsKit/FeedParser.swift` — RSS 2.0, Atom and RDF parsing into `NewsFeed`.
- `Sources/NewsKit/FeedDiscovery.swift` — pure discovery candidates and bounded fetch protocol.
- `Sources/NewsKit/StarterPacks.swift` — starter-pack decoding and validation.
- `Sources/NewsKit/Resources/StarterPacks.json` — shared source/topic catalog ported from iOS.
- `Sources/NewsKit/StoryRules.swift` — canonical IDs, dedupe, freshness and state-preserving merges.
- `Sources/NewsKit/NewsSearch.swift` — local search scopes and URL-query classification.
- `Sources/NewsKit/BriefingPlanner.swift` — deterministic briefing segments, phrasing and budgets.
- `Sources/NewsKit/NewsJobs.swift` — durable job payload/state reducer and recovery decisions.
- `Sources/NewsKit/EngineCompatibility.swift` — string-ID backend intersection and conflicts.
- `Sources/NewsKit/Retention.swift` — 14-day/5-GB pruning decisions without filesystem access.
- `Tests/NewsKitTests/*Tests.swift` — all portable behavior and fixtures.

### macOS adapters and services

- `App/News/NewsStorage.swift` — app-private paths, atomic JSON, backup exclusion and working cleanup.
- `App/News/NewsHTTPClient.swift` — bounded conditional HTTP fetches.
- `App/News/NewsStore.swift` — observable topics/sources/stories and refresh orchestration.
- `App/News/HeardStore.swift` — episode index/files, pruning and Trash deletion.
- `App/News/AppWorkGate.swift` — cancellation-aware global memory-work serialization.
- `App/News/NewsBackendResolver.swift` — VoiceLibrary/BackendID adapter to `NewsKit` compatibility rules.
- `App/News/ProgressiveEpisodeFile.swift` — committed-frame append/read/finalize boundary.
- `App/News/NewsMaker.swift` — durable queue, text phase, synthesis phase and recovery.
- `App/News/AudioFocusCoordinator.swift` — weak focus clients shared by every speech player.
- `App/News/NewsPlayer.swift` — chapter playback, rate, progress, Now Playing and remote commands.
- `App/News/NewsCoordinator.swift` — selected route, filters, search and commands.
- `App/News/Views/*.swift` — sidebar, first visit, home, site/story, making, Heard, voices and players.

### Existing integration points

- `Package.swift` — public `NewsKit` product/target/tests and resources.
- `project.yml` — app dependency, host unit-test target and News resources.
- `App/AppModel.swift` — service ownership, work-gate use and shutdown.
- `App/Views/ContentView.swift` — `.news`, conditional sidebar, mini-player and section picker.
- `App/GloamVoiceStudioApp.swift` — `⌘5` News command and Lab moves to `⌘6`.
- `App/PreviewPlayer.swift`, `App/ChatSpeechQueue.swift`, `App/DialogueComposer.swift` — audio focus.
- `App/ArticleImportModel.swift` and synthesis/chat entry points — leaf-level work gate.
- `UITests/NewsUITests.swift` — deterministic News fixtures and keyboard/accessibility smoke coverage.
- `docs/app-guide.md` — News user documentation and privacy/storage behavior.

---

### Task 1: Create the reusable `NewsKit` product and versioned models

**Files:**
- Modify: `Package.swift`
- Create: `Sources/NewsKit/NewsModels.swift`
- Create: `Tests/NewsKitTests/NewsModelsTests.swift`

**Interfaces:**
- Consumes: Foundation only.
- Produces: public `NewsTopic`, `NewsSource`, `NewsStory`, `NewsStoryState`, `NewsSnapshot`, `NewsSnapshot.decodeMigrating(_:)`, stable `NewsStory.makeID(guid:link:title:sourceID:)`, and a public `NewsKit` library product.

- [ ] **Step 1: Add failing package-surface and snapshot tests**

  In `NewsModelsTests`, assert a v1 fixture round-trips topics/sources/stories/states, missing optional fields decode to documented defaults, a future schema version throws `NewsModelError.unsupportedSchema`, canonical links remove fragments and `utm_*`, and IDs prefer GUID → canonical URL → deterministic title/source hash.

- [ ] **Step 2: Run the focused test and confirm it fails because `NewsKit` does not exist**

  Run: `set -o pipefail; swift test --filter NewsModelsTests 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: non-zero with missing product/module/type errors.

- [ ] **Step 3: Declare the product, target and test target**

  Add `.library(name: "NewsKit", targets: ["NewsKit"])`, a `NewsKit` target with `.process("Resources")`, and `NewsKitTests` in `Package.swift`. Keep dependencies empty so other Gloam apps can import it without EngineKit or StudioKit.

- [ ] **Step 4: Implement the public versioned models**

  Use value types conforming to `Codable`, `Hashable`, `Identifiable`, and `Sendable`. `NewsSnapshot.currentSchema` is `1`; migrations accept schema `1` and reject greater values. Use stable string IDs, not UUID regeneration during decode.

- [ ] **Step 5: Run model tests and the package manifest check**

  Run: `set -o pipefail; swift test --filter NewsModelsTests 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: `NewsModelsTests` passes.

- [ ] **Step 6: Commit the shared package spine**

  ```bash
  git add Package.swift Sources/NewsKit Tests/NewsKitTests/NewsModelsTests.swift
  git commit -m "feat(news): add reusable NewsKit models"
  ```

### Task 2: Port portable feed parsing, discovery and starter packs

**Files:**
- Create: `Sources/NewsKit/FeedParser.swift`
- Create: `Sources/NewsKit/FeedDiscovery.swift`
- Create: `Sources/NewsKit/StarterPacks.swift`
- Create: `Sources/NewsKit/Resources/StarterPacks.json`
- Create: `Tests/NewsKitTests/Fixtures/{rss,atom,rdf,hostile,discovery}.xml`
- Create: `Tests/NewsKitTests/FeedParserTests.swift`
- Create: `Tests/NewsKitTests/FeedDiscoveryTests.swift`
- Create: `Tests/NewsKitTests/StarterPacksTests.swift`

**Interfaces:**
- Consumes: Task 1 `NewsSource`/`NewsStory` IDs.
- Produces: `NewsFeedParser.parse(data:sourceID:fetchedAt:) throws -> NewsFeed`, `FeedDiscovery.init(fetcher:limits:)`, `FeedDiscovery.discover(_:) async throws -> DiscoveredFeed`, `FeedDiscoveryPolicy.candidateURLs(for:)`, and `StarterPackCatalog.load()`.

- [ ] **Step 1: Add failing parser tests from the pinned iOS fixtures**

  Assert RSS/Atom/RDF title/link/date/full-text/image/language behavior, CDATA handling, the 120-word full-text floor, external-entity rejection, depth/item caps, malformed-feed errors, and that an injected 4 MB response limit rejects before parsing while another source can still succeed.

- [ ] **Step 2: Run parser tests and confirm missing APIs fail**

  Run: `set -o pipefail; swift test --filter FeedParserTests 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: non-zero with missing parser types.

- [ ] **Step 3: Implement `NewsFeedParser` with Foundation `XMLParser`**

  Disable external entity resolution, cap nesting/items/text accumulation, normalize markup through small Foundation-only helpers, and return typed errors naming the source stage without including feed body content.

- [ ] **Step 4: Add failing discovery and starter-catalog tests**

  Assert direct-feed success, HTML `<link rel="alternate">`, conservative `/feed`, `/rss`, `/rss.xml`, `/atom.xml`, `/index.xml`, `/feed.xml` order, HTTP(S)-only URLs, redirect final URL, cancellation, unique topic/source IDs, HTTPS starter URLs and non-empty licensing notes.

- [ ] **Step 5: Implement injected discovery and the bundled catalog**

  Define `public protocol NewsFetching: Sendable { func fetch(_ request: NewsFetchRequest) async throws -> NewsFetchResponse }`; `FeedDiscovery` stores an existential fetcher plus `FeedFetchLimits`, while apps own URLSession execution. Port the current iOS `StarterPacks.json` and its license/player-only fields into the package resource.

- [ ] **Step 6: Run all feed/catalog tests**

  Run: `set -o pipefail; swift test --filter 'FeedParserTests|FeedDiscoveryTests|StarterPacksTests' 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: all selected tests pass.

- [ ] **Step 7: Commit portable feeds**

  ```bash
  git add Sources/NewsKit Tests/NewsKitTests
  git commit -m "feat(news): share feed discovery and parsing"
  ```

### Task 3: Share story merge, link intake and search rules

**Files:**
- Create: `Sources/NewsKit/StoryRules.swift`
- Create: `Sources/NewsKit/NewsSearch.swift`
- Create: `Tests/NewsKitTests/StoryRulesTests.swift`
- Create: `Tests/NewsKitTests/NewsSearchTests.swift`
- Create: `Tests/NewsKitTests/LinkIntakeTests.swift`

**Interfaces:**
- Consumes: Tasks 1–2 models and parsed items.
- Produces: `StoryRules.merge(existing:incoming:now:limits:)`, `StoryRules.newStories(_:states:lastBriefing:now:)`, `NewsSearch.query(_:scope:snapshot:episodes:)`, `NewsQuery.classify(_:)`, and `LinkIntakeDecision`.

- [ ] **Step 1: Write failing merge/filter tests**

  Pin seven-day/200-per-source limits, canonical-link dedupe, ≥50% significant-title-word overlap, `also` source IDs, state preservation across refresh, deleted-story suppression, deterministic ordering, and the 36-hour briefing freshness window using an injected `Date`.

- [ ] **Step 2: Run story tests and confirm failure**

  Run: `set -o pipefail; swift test --filter StoryRulesTests 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: non-zero with missing `StoryRules`.

- [ ] **Step 3: Implement pure story rules**

  Port behavior from iOS `StoryFiltersTests`/`FeedStoreTests`; take all limits and `now` as arguments and avoid locale-dependent ordering.

- [ ] **Step 4: Write failing search/link tests**

  Assert All/Stories/Sites/Heard scope matching across title/outlet/domain/topic, diacritic/case folding, URL-shaped query classification, `http`/`https` acceptance, rejection of `file:`, `javascript:` and credential-bearing URLs, canonical Your-links IDs, and player-only decisions for NPR sources.

- [ ] **Step 5: Implement search and link-intake decisions**

  Keep link intake pure: it classifies/normalizes and returns an action (`pasteStory`, `addSite`, `openPlayerOnly`, `reject`) while the host app performs discovery, article reads or browser opening.

- [ ] **Step 6: Run all rule tests**

  Run: `set -o pipefail; swift test --filter 'StoryRulesTests|NewsSearchTests|LinkIntakeTests' 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: all selected tests pass.

- [ ] **Step 7: Commit shared story rules**

  ```bash
  git add Sources/NewsKit Tests/NewsKitTests
  git commit -m "feat(news): share story and link rules"
  ```

### Task 4: Share briefing plans, durable jobs, backend compatibility and retention

**Files:**
- Create: `Sources/NewsKit/BriefingPlanner.swift`
- Create: `Sources/NewsKit/NewsJobs.swift`
- Create: `Sources/NewsKit/EngineCompatibility.swift`
- Create: `Sources/NewsKit/Retention.swift`
- Create: `Tests/NewsKitTests/BriefingPlannerTests.swift`
- Create: `Tests/NewsKitTests/NewsJobsTests.swift`
- Create: `Tests/NewsKitTests/EngineCompatibilityTests.swift`
- Create: `Tests/NewsKitTests/RetentionTests.swift`

**Interfaces:**
- Consumes: Task 1–3 models/rules.
- Produces: `BriefingPlanner.plan(_:) -> BriefingPlan`, `NewsJob.reducing(_:) throws -> NewsJob`, `EngineCompatibility.resolve(voices:support:installed:preference:) -> EngineResolution`, and `Retention.plan(items:now:maxAge:maxBytes:pendingBytes:) -> RetentionPlan`.

- [ ] **Step 1: Add failing briefing parity tests**

  Port the pinned iOS `BriefingPlannerTests` and assert 120/300/600-second budgets, ≤10% overrun, topic/newest ordering, first-per-topic then round-robin summaries, headlines-only fallback, two-voice handoffs, same-voice phrasing, outlet transitions, 0.4/0.8/1.2-second pauses, chime placement and deterministic greeting from injected date/calendar.

- [ ] **Step 2: Run planner tests and confirm failure**

  Run: `set -o pipefail; swift test --filter BriefingPlannerTests 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: non-zero with missing planner.

- [ ] **Step 3: Implement the deterministic planner**

  Model segments as public enum cases (`opening`, `handoff`, `story`, `silence`, `chime`, `closing`) carrying stable story/voice IDs and requested summary words; keep all copy templates in this file so every app speaks the same script.

- [ ] **Step 4: Add failing job/backend/retention tests**

  Assert allowed job transitions, active-job relaunch recovery, persisted backend immutability, visible failure when that backend disappears, current-backend preference inside the common intersection, conflicts when intersection is empty, 14-day pruning, 5 GB configurable quota, expired then oldest-played order, and never auto-pruning starred or unplayed items.

- [ ] **Step 5: Implement reducers and decisions**

  Store engine IDs as opaque strings in `NewsKit`; `EngineResolution` returns either `.resolved(String)` or `.conflict([VoiceEngineConflict])`. `Retention` returns IDs to remove or `.insufficientSpace(required:availableAfterPrune:)` and never touches disk.

- [ ] **Step 6: Run the shared core suite**

  Run: `set -o pipefail; swift test --filter NewsKitTests 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: all `NewsKitTests` pass.

- [ ] **Step 7: Commit shared planning/state rules**

  ```bash
  git add Sources/NewsKit Tests/NewsKitTests
  git commit -m "feat(news): share briefing and episode rules"
  ```

### Task 5: Add macOS storage, HTTP and observable feed state

**Files:**
- Modify: `project.yml`
- Modify: `Sources/EngineKit/StoragePaths.swift`
- Create: `App/News/NewsStorage.swift`
- Create: `App/News/NewsHTTPClient.swift`
- Create: `App/News/NewsStore.swift`
- Create: `Tests/GloamVoiceStudioTests/NewsStorageTests.swift`
- Create: `Tests/GloamVoiceStudioTests/NewsStoreTests.swift`

**Interfaces:**
- Consumes: public `NewsKit` snapshot/feed/story rules.
- Produces: `StoragePaths.news`, `NewsStorage.loadSnapshot() throws -> NewsSnapshot`, `NewsStorage.saveSnapshot(_:) throws`, `NewsHTTPClient: NewsFetching`, and `@MainActor @Observable NewsStore` with `refreshAll() async`, `refresh(sourceID:) async`, `follow(topicID:)`, `addSite(_:) async throws`, `removeSource(_:)`, and `updateStoryState(id:_:)`.

- [ ] **Step 1: Add the host app-test target and failing storage tests**

  Add `NewsKit` to the app target dependencies and add a host-based `GloamVoiceStudioTests` target using `@testable import GloamVoiceStudio`. Test atomic round-trip, corrupt-primary recovery from temporary/backup state, unsupported schema surfaced without overwrite, backup exclusion, safe child paths, orphan sweep preserving referenced working files, and injected root directories.

- [ ] **Step 2: Regenerate the project and run the storage tests to confirm failure**

  Run: `xcodegen generate`

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' -only-testing:GloamVoiceStudioTests/NewsStorageTests CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: non-zero with missing storage APIs.

- [ ] **Step 3: Implement private News paths and atomic storage**

  Put News under app-private `Application Support/News`, not the shared Models/Voices app group. Use sibling temporary files plus atomic replace, explicit schema decode, backup exclusion and injectable roots.

- [ ] **Step 4: Add failing HTTP/store tests**

  With injected `URLProtocol`/fetcher and clock, assert HTTP(S)-only, 20-second request timeout, 4 MB cap, ETag/Last-Modified request/response persistence, four concurrent source maximum, one-source failure isolation, cancellation, merge/state preservation and stale-refresh decisions.

- [ ] **Step 5: Implement bounded HTTP and observable store orchestration**

  `NewsHTTPClient` returns data/status/headers/final URL; `NewsStore` calls `NewsFeedDiscovering`/parser/rules and persists after each source settles so a crash cannot discard successful siblings.

- [ ] **Step 6: Run storage/store tests**

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' -only-testing:GloamVoiceStudioTests/NewsStorageTests -only-testing:GloamVoiceStudioTests/NewsStoreTests CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: selected app tests pass.

- [ ] **Step 7: Commit the macOS feed store**

  ```bash
  git add project.yml GloamVoiceStudio.xcodeproj Sources/EngineKit/StoragePaths.swift App/News Tests/GloamVoiceStudioTests
  git commit -m "feat(news): persist and refresh desktop feeds"
  ```

### Task 6: Add News navigation, onboarding and browsing UI

**Files:**
- Modify: `App/Views/ContentView.swift`
- Modify: `App/GloamVoiceStudioApp.swift`
- Modify: `App/AppModel.swift`
- Create: `App/News/NewsCoordinator.swift`
- Create: `App/News/Views/NewsSidebarView.swift`
- Create: `App/News/Views/NewsRootView.swift`
- Create: `App/News/Views/TopicPickerView.swift`
- Create: `App/News/Views/NewsHomeView.swift`
- Create: `App/News/Views/SiteView.swift`
- Create: `App/News/Views/StoryView.swift`
- Create: `App/News/Views/AddSiteView.swift`
- Create: `App/News/Views/PasteLinkView.swift`
- Create: `Tests/GloamVoiceStudioTests/NewsCoordinatorTests.swift`

**Interfaces:**
- Consumes: Task 5 `NewsStore`; Task 3 search/link decisions.
- Produces: `StudioSection.news`, `@MainActor @Observable NewsCoordinator`, deterministic fixture injection, and accessible browse/follow/link UI without making audio yet.

- [ ] **Step 1: Add failing coordinator/route tests**

  Assert first visit vs Home, topic follow/unfollow, sidebar site mapping, Home/More/Site/Story/Heard/Making routes, search scopes, URL query action, browser-open HTTP(S) guard, and selection survival when a source disappears.

- [ ] **Step 2: Run coordinator tests and confirm failure**

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' -only-testing:GloamVoiceStudioTests/NewsCoordinatorTests CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: non-zero with missing coordinator/routes.

- [ ] **Step 3: Implement service ownership and section navigation**

  `AppModel` lazily owns storage/store/coordinator. Add `.news`; show `NewsSidebarView` only in News; add News to the segmented picker and `⌘5`; move conditional Lab to `⌘6`. Do not construct/feed-load News before first selection or fixture launch.

- [ ] **Step 4: Implement first-visit, Home, site and story views**

  Match the design hierarchy and copy, support minimum 960×620 and wide windows, expose refresh/search/add/paste/follow/remove, show offline/failed/headlines-only states, and give primary controls stable `news-*` accessibility IDs.

- [ ] **Step 5: Add deterministic fixture launch decoding**

  Implement `--section news`, `--news-fixture empty|home|offline|failed|making|heard`, and `--news-story <fixture-id>` without network/model access. Fixture storage must be in-memory or a test temp root.

- [ ] **Step 6: Run coordinator tests and an unsigned fixture build**

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' -only-testing:GloamVoiceStudioTests/NewsCoordinatorTests CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`

  Run: `set -o pipefail; xcodebuild build -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: tests and unsigned build pass.

- [ ] **Step 7: Commit the browsing shell**

  ```bash
  git add App project.yml GloamVoiceStudio.xcodeproj Tests/GloamVoiceStudioTests
  git commit -m "feat(news): add desktop news browsing"
  ```

### Task 7: Add one-backend resolution and the app-wide work gate

**Files:**
- Create: `App/News/AppWorkGate.swift`
- Create: `App/News/NewsBackendResolver.swift`
- Modify: `App/AppModel.swift`
- Modify: `App/ArticleImportModel.swift`
- Modify: `App/ChatController.swift`
- Modify: `App/DialogueComposer.swift`
- Modify: `Sources/StudioKit/Server/APIRouter.swift`
- Create: `Tests/GloamVoiceStudioTests/AppWorkGateTests.swift`
- Create: `Tests/GloamVoiceStudioTests/NewsBackendResolverTests.swift`

**Interfaces:**
- Consumes: Task 4 opaque engine resolution; `VoiceLibrary.capabilities`; installed/downloaded `BackendID` order.
- Produces: `actor AppWorkGate` with `withPermit<T: Sendable>(owner: WorkOwner, operation: String, _ body: @Sendable () async throws -> T) async throws -> T`, `NewsBackendResolver.resolve(voiceSlugs:) -> Result<BackendID, NewsBackendConflict>`, and one gate instance injected into all memory-heavy leaf operations.

- [ ] **Step 1: Add failing gate tests**

  Assert FIFO acquisition, cancelled waiter removal, permit release after throw/cancel, visible owner/operation snapshot, and fail-fast `AppWorkGateError.reentrant` when the same task explicitly attempts nested acquisition.

- [ ] **Step 2: Run gate tests and confirm failure**

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' -only-testing:GloamVoiceStudioTests/AppWorkGateTests CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: non-zero with missing gate.

- [ ] **Step 3: Implement the non-reentrant gate and wire leaf operations**

  Acquire only immediately around local chat/summarize or speech engine calls; never around downloads, UI waits, network fetches, storage or high-level workflows. Thread the shared gate through API dependencies instead of using a new singleton.

- [ ] **Step 4: Add failing backend-resolution tests**

  Assert current installed backend wins inside the intersection, normal preference fallback, uninstalled engines excluded, conflicts identify exact voices, selected backend persists in `NewsJob`, and recovery with a missing model returns a user-facing failure without re-resolution.

- [ ] **Step 5: Implement `NewsBackendResolver`**

  Adapt `VoiceCapabilities.supports(_:)` into `[slug: Set<backend.rawValue>]`, call `NewsKit.EngineCompatibility`, and return `BackendID` only after validating download/license readiness. Keep pure selection in `NewsKit`.

- [ ] **Step 6: Run gate/backend tests and affected fast suites**

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' -only-testing:GloamVoiceStudioTests/AppWorkGateTests -only-testing:GloamVoiceStudioTests/NewsBackendResolverTests CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`

  Run: `set -o pipefail; swift test --filter 'GloamEngineLLMTests|InterleavedSynthesisTests|ChatStreamedSpeechTests' 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: selected tests pass with no deadlock.

- [ ] **Step 7: Commit global work coordination**

  ```bash
  git add App Sources/StudioKit/Server Tests/GloamVoiceStudioTests
  git commit -m "feat(news): coordinate app-wide model work"
  ```

### Task 8: Prove progressive audio and build the durable maker

**Files:**
- Create: `App/News/ProgressiveEpisodeFile.swift`
- Create: `App/News/NewsMaker.swift`
- Create: `App/News/NewsTextPreparer.swift`
- Create: `App/News/NewsAudioAssembler.swift`
- Create: `Tests/GloamVoiceStudioTests/ProgressiveEpisodeFileTests.swift`
- Create: `Tests/GloamVoiceStudioTests/NewsMakerTests.swift`

**Interfaces:**
- Consumes: briefing/job plans, `ReadabilityArticleReader`, local chat, `AppModel.synthesizeLine(... backendOverride:recordHistory:false)`, `AppWorkGate`.
- Produces: `ProgressiveEpisodeWriter.append(samples:chapter:) throws -> CommittedEpisodeState`, `ProgressiveEpisodeReader.snapshot() throws -> ProgressiveAudioSnapshot`, committed chapter manifest, and `@MainActor @Observable NewsMaker` commands `enqueue(_:)`, `cancel(jobID:)`, `retry(jobID:)`, and `recover()`.

- [ ] **Step 1: Write the progressive-file acceptance tests before choosing a container**

  Assert writer append + fsync manifest, reader sees only committed frames during concurrent append, truncated tail recovers to last commit, chapter offsets remain sample-accurate, and switching to finalized `.m4a` preserves elapsed time within 50 ms.

- [ ] **Step 2: Run the acceptance tests and confirm failure**

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' -only-testing:GloamVoiceStudioTests/ProgressiveEpisodeFileTests CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: non-zero because progressive APIs do not exist.

- [ ] **Step 3: Implement the smallest format that passes append/read/finalize semantics**

  Prefer raw interleaved Float32 PCM plus an atomically replaced manifest over a container whose header length mutates during append. The manifest is the sole committed-frame boundary. Finalization transcodes through AVFoundation to `.m4a` and returns a time mapping.

- [ ] **Step 4: Add failing maker tests with fake article/chat/speech adapters**

  Assert text phase completes before synthesis, fetch/summary failure falls back per source rules, first playable signal after opening + first story commit, one persisted backend for all segments, per-segment progress, cancel cleanup, active-partial retention, relaunch recovery, missing-backend visible failure, no Studio history writes and no overlap between summarize/synthesize permits.

- [ ] **Step 5: Implement `NewsTextPreparer` and `NewsMaker`**

  Persist before work and after every transition/committed chapter. Keep fetch/network outside the gate; acquire the gate independently for each local summary and synthesis leaf call. Apply source labels, AI-summary labels, pauses/chime and voice IDs from the shared plan rather than reconstructing policy in App code.

  `NewsAudioAssembler` generates the same deterministic soft two-tone chime as iOS (`880 Hz` then `1320 Hz`, `0.3 s` each, `10 ms` fades, peak `−20 dB`) instead of adding a binary asset.

- [ ] **Step 6: Run progressive/maker tests**

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' -only-testing:GloamVoiceStudioTests/ProgressiveEpisodeFileTests -only-testing:GloamVoiceStudioTests/NewsMakerTests CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: selected tests pass.

- [ ] **Step 7: Commit the maker**

  ```bash
  git add App/News Tests/GloamVoiceStudioTests
  git commit -m "feat(news): make durable progressive episodes"
  ```

### Task 9: Add Heard retention, playback and shared audio focus

**Files:**
- Create: `App/News/HeardStore.swift`
- Create: `App/News/AudioFocusCoordinator.swift`
- Create: `App/News/NewsPlayer.swift`
- Modify: `App/PreviewPlayer.swift`
- Modify: `App/ChatSpeechQueue.swift`
- Modify: `App/DialogueComposer.swift`
- Modify: other playback owners found by `rg 'AVAudioPlayer|VoicePlayer|\.play\(' App`
- Create: `Tests/GloamVoiceStudioTests/HeardStoreTests.swift`
- Create: `Tests/GloamVoiceStudioTests/AudioFocusCoordinatorTests.swift`
- Create: `Tests/GloamVoiceStudioTests/NewsPlayerTests.swift`

**Interfaces:**
- Consumes: Task 4 retention plans; Task 8 progressive/finalized episodes.
- Produces: `@MainActor @Observable HeardStore` with `save`, `star`, `markPlayed`, `delete`, `prune`; `@MainActor AudioFocusCoordinator.acquire(client:) -> AudioFocusToken`; and `@MainActor @Observable NewsPlayer` with `load`, `play`, `pause`, `seek`, `skip`, `setRate`, `previousChapter`, and `nextChapter`.

- [ ] **Step 1: Add failing Heard tests**

  Assert atomic index round-trip, 14-day prune, configurable 5 GB quota, expired then oldest-played removal, starred/unplayed protection, insufficient-space refusal before synthesis, orphan working cleanup and recoverable Trash deletion.

- [ ] **Step 2: Implement `HeardStore` around shared retention decisions**

  Keep filesystem size/accounting and Trash operations in the app; keep order/eligibility in `NewsKit.Retention`. Store position, played/starred state, chapters, source IDs, voices, bytes and summary labels.

- [ ] **Step 3: Add failing focus/player tests**

  Assert acquiring focus pauses the prior weak client, released clients deallocate, Studio/Chat/Dialogue/News never mix, chapter previous/next boundaries, ±15 seek clamps, 0.75–2× rate clamp, progressive waiting/resume, final-file handoff within 50 ms, and Now Playing metadata contains episode/chapter/outlet/voice.

- [ ] **Step 4: Implement and wire `AudioFocusCoordinator`**

  Define a weak-client registration token with pause/stop callback; inject one coordinator from `AppModel`. Update every speech playback owner discovered by the repository search before considering the task complete.

- [ ] **Step 5: Implement `NewsPlayer` and system controls**

  Use AVAudioEngine only where rate/progressive needs it; keep command/state logic injectable and testable without an output device. Add MediaPlayer Now Playing/remote commands behind macOS availability checks.

- [ ] **Step 6: Run Heard/focus/player tests**

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' -only-testing:GloamVoiceStudioTests/HeardStoreTests -only-testing:GloamVoiceStudioTests/AudioFocusCoordinatorTests -only-testing:GloamVoiceStudioTests/NewsPlayerTests CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: selected tests pass without requiring audio hardware.

- [ ] **Step 7: Commit playback and library**

  ```bash
  git add App Tests/GloamVoiceStudioTests
  git commit -m "feat(news): play and retain news episodes"
  ```

### Task 10: Complete making, Heard, voices and player UI

**Files:**
- Modify: `App/News/Views/NewsHomeView.swift`
- Modify: `App/News/Views/StoryView.swift`
- Create: `App/News/Views/MakingView.swift`
- Create: `App/News/Views/HeardView.swift`
- Create: `App/News/Views/WhoReadsView.swift`
- Create: `App/News/Views/NewsMiniPlayer.swift`
- Create: `App/News/Views/NewsPlayerView.swift`
- Create: `App/News/Views/NewsSettingsView.swift`
- Modify: `App/Views/ContentView.swift`
- Create: `Tests/GloamVoiceStudioTests/NewsPresentationTests.swift`

**Interfaces:**
- Consumes: Tasks 6–9 coordinator/maker/library/player/backend resolver.
- Produces: complete News UI, app-wide mini-player, voice conflict resolution and deterministic `--news-player`/`--news-progressive` fixtures.

- [ ] **Step 1: Add failing presentation-state tests**

  Assert allowed story lengths, player-only source actions, queue progress/error/cancel/retry copy, voice conflict rows, fallback labels, Ready/Making/Latest grouping, Heard filters/search/star/delete, incomplete episode label and mini-player visibility outside News.

- [ ] **Step 2: Run presentation tests and confirm failure**

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' -only-testing:GloamVoiceStudioTests/NewsPresentationTests CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: non-zero with missing presentation types.

- [ ] **Step 3: Implement Making, voice assignment and episode actions**

  Let users queue/cancel/retry, choose 2/5/10 briefings and allowed Whole/1/2/5 story forms, assign main/topic voices, see the resolved common engine/conflicts, and never start while conflicts remain.

- [ ] **Step 4: Implement Heard and full player**

  Add All/Briefings/Stories filtering, search, star, Trash delete, storage footer, chapter list, play/pause, ±15, previous/next, seek and 0.75–2× speed. Closing the player leaves audio running.

- [ ] **Step 5: Add the app-wide mini-player and fixture hooks**

  Pin it above the detail column whenever News has a loaded episode, including other sections. Implement `--news-player` and `--news-progressive` with fake files/state and no engine/network.

- [ ] **Step 6: Run presentation tests and unsigned build**

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' -only-testing:GloamVoiceStudioTests/NewsPresentationTests CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`

  Run: `set -o pipefail; xcodebuild build -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: tests and build pass.

- [ ] **Step 7: Commit complete News UI**

  ```bash
  git add App/News App/Views/ContentView.swift Tests/GloamVoiceStudioTests GloamVoiceStudio.xcodeproj
  git commit -m "feat(news): complete desktop news experience"
  ```

### Task 11: Accessibility, UI verification and documentation

**Files:**
- Create: `UITests/NewsUITests.swift`
- Modify: `UITests/SmokeTests.swift`
- Modify: `docs/app-guide.md`
- Modify: `docs/superpowers/specs/2026-11-22-macos-news-design.md` only if implementation deliberately differs
- Modify: `docs/superpowers/plans/2026-11-22-macos-news.md` checkboxes during execution

**Interfaces:**
- Consumes: the complete feature and fixture hooks.
- Produces: keyboard/VoiceOver-stable UI coverage, user documentation and final verification evidence.

- [ ] **Step 1: Add failing deterministic UI tests**

  Cover empty first visit, populated Home, site/story navigation, offline/failed source, Paste a link, Making cancellation, Heard replay, voice conflict, mini-player across section change and full player. Run at the minimum window and a wide desktop window without network/models.

- [ ] **Step 2: Run News UI tests and record only filtered failures**

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' -only-testing:GloamVoiceStudioUITests/NewsUITests CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: failures identify missing accessibility IDs/behavior, not timing-dependent network/model work.

- [ ] **Step 3: Complete accessibility and keyboard behavior**

  Ensure one VoiceOver element per story row with Hear/Open/Mark actions, ≥44-point controls, meaningful progress announcements, full keyboard traversal, labelled source/AI/preview state, Reduce Motion handling and readable contrast at increased text sizes.

- [ ] **Step 4: Document News**

  Add setup, topics/sites/links, episode lengths, voice compatibility, Making, Heard retention/quota, privacy/network behavior, AI-summary/source limitations and the explicit absence of morning scheduling to `docs/app-guide.md`.

- [ ] **Step 5: Run shared, app and UI test suites**

  Run: `set -o pipefail; swift test 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`

  Run: `set -o pipefail; xcodebuild test -project GloamVoiceStudio.xcodeproj -scheme GloamVoiceStudio -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: all default package, host and UI tests pass; expected slow Qwen skips remain skips.

- [ ] **Step 6: Launch the unsigned app through the repo workflow and smoke-test fixtures plus one real feed/page**

  Use the `run-app` skill. Verify empty/home/making/heard/player fixtures, then follow one real feed, open one real article, make a short episode, play it, leave News and replay from Heard. Do not sign.

- [ ] **Step 7: Run the optimized full Qwen ANE suite only if engine code changed**

  Run when applicable: `set -o pipefail; QWEN_SLOW_TESTS=1 QWEN_ANE_MODELS="$HOME/Library/Application Support/GloamVoiceStudio/Models/qwen3-0.6b-ane" GLOAM_QWEN_ANE_MODELS="$HOME/Library/Application Support/GloamVoiceStudio/Models/qwen3-0.6b-ane" swift test -c release --filter QwenANE 2>&1 | grep -E "error:|failed|Executed|passed after|skipped" | tail -30`
  Expected: full Qwen ANE suite passes. If no engine code changed, record that the suite was not required by repo policy.

- [ ] **Step 8: Commit docs and verification coverage**

  ```bash
  git add UITests docs/app-guide.md
  git add -f docs/superpowers/specs/2026-11-22-macos-news-design.md docs/superpowers/plans/2026-11-22-macos-news.md
  git commit -m "test(news): verify desktop news workflows"
  ```

- [ ] **Step 9: Request final whole-branch review**

  Review from the merge base through `HEAD`, prioritizing source/licensing boundaries, recovery/cancellation, work-gate deadlocks, progressive-file safety, audio focus, retention and accessibility. Fix all accepted findings and rerun the owning task's tests before declaring completion.
