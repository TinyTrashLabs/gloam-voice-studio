import XCTest
import NewsKit

final class BriefingPlannerTests: XCTestCase {
    let dot = BriefingVoice(slug: "dot", name: "Dot", isOwnClone: false)
    let cruz = BriefingVoice(slug: "cruz", name: "Cruz", isOwnClone: false)
    let me = BriefingVoice(slug: "me", name: "My voice", isOwnClone: true)
    let now = ISO8601DateFormatter().date(from: "2026-10-10T07:00:00Z")!
    var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }

    func items(_ n: Int, topic: String, outlet: String, text: Bool) -> [BriefingInput.Item] {
        (0..<n).map { .init(storyID: "\(topic)\($0)", title: "Story number \($0) about \(topic) things", outlet: outlet,
                            topicID: topic, hasSourceText: text, published: now.addingTimeInterval(Double(-$0) * 600)) }
    }
    func input(_ items: [BriefingInput.Item], seconds: Int, ai: Bool) -> BriefingInput {
        BriefingInput(items: items, topics: [.init(id: "space", name: "Space", voice: cruz), .init(id: "science", name: "Science", voice: dot)],
                      mainVoice: dot, seconds: seconds, summariesAvailable: ai, now: now, lastBriefing: now.addingTimeInterval(-3600),
                      wordsPerMinute: [:], variant: 0, leftoverCount: 0, calendar: utc)
    }
    func input(_ items: [BriefingInput.Item], topics: [BriefingInput.TopicInfo], seconds: Int = 120,
               lastBriefing: Date?, variant: Int = 0, leftover: Int = 0) -> BriefingInput {
        BriefingInput(items: items, topics: topics, mainVoice: dot, seconds: seconds, summariesAvailable: false, now: now,
                      lastBriefing: lastBriefing, wordsPerMinute: [:], variant: variant, leftoverCount: leftover, calendar: utc)
    }
    enum LineKind { case opening, handoffOut, handoffIn, closing }
    func speeches(_ p: BriefingPlan) -> [(String, String, LineKind)] {
        p.segments.compactMap {
            switch $0 {
            case let .opening(text, voice): (text, voice.slug, .opening)
            case let .handoff(text, voice, direction): (text, voice.slug, direction == .outgoing ? .handoffOut : .handoffIn)
            case let .closing(text, voice): (text, voice.slug, .closing)
            default: nil
            }
        }
    }

    // MARK: Brief tests

    func testHandoffToADifferentVoiceIsTwoLinesInTwoVoices() {
        let p = BriefingPlanner.plan(input(items(3, topic: "space", outlet: "NASA", text: true), seconds: 120, ai: true))
        let speech = speeches(p)
        XCTAssertTrue(speech.contains { $0.0 == "Over to Cruz for Space." && $0.1 == "dot" && $0.2 == .handoffOut })
        XCTAssertTrue(speech.contains { $0.0 == "Thanks, Dot. Three new in Space." && $0.1 == "cruz" })
    }
    func testHeadlinesOnlyFitsLengthWithoutAI() {
        let all = items(30, topic: "space", outlet: "NASA", text: false) + items(30, topic: "science", outlet: "NIH", text: false)
        let p = BriefingPlanner.plan(input(all, seconds: 120, ai: false))
        XCTAssertFalse(p.segments.contains { if case .story(_, .summary, _, _) = $0 { return true }; return false })
        XCTAssertLessThanOrEqual(p.estimatedSeconds, 132)
        XCTAssertGreaterThanOrEqual(p.estimatedSeconds, 90)
    }
    func testSummariesGoToNewestOfEachTopicFirst() {
        let all = items(4, topic: "space", outlet: "NASA", text: true) + items(4, topic: "science", outlet: "NIH", text: true)
        let p = BriefingPlanner.plan(input(all, seconds: 120, ai: true))
        let summarized = p.segments.compactMap { if case let .story(id, .summary, _, _) = $0 { return id } else { return nil } }
        XCTAssertTrue(summarized.contains("space0")); XCTAssertTrue(summarized.contains("science0"))
    }
    func testOutletLeads() {
        var its = items(2, topic: "space", outlet: "NASA", text: false)
        its.append(.init(storyID: "esa", title: "ESA thing happened today", outlet: "ESA", topicID: "space", hasSourceText: false, published: now.addingTimeInterval(-7200)))
        let p = BriefingPlanner.plan(input(its, seconds: 120, ai: false))
        let leads = p.segments.compactMap { if case let .story(_, _, _, lead) = $0 { return lead } else { return nil } }
        XCTAssertEqual(leads, ["From NASA: ", "", "And from ESA: "])
    }
    func testCleanTitle() {
        XCTAssertEqual(BriefingPlanner.cleanTitle("Is it safe? - NPR", outlet: "NPR"), "Is it safe?")
        XCTAssertEqual(BriefingPlanner.cleanTitle("Webb spots a burst | NASA", outlet: "NASA"), "Webb spots a burst.")
    }

    // MARK: Added tests

    func testCloneHandoffIsSpokenInYourOwnVoice() {
        let topics: [BriefingInput.TopicInfo] = [.init(id: "space", name: "Space", voice: dot), .init(id: "science", name: "Science", voice: me)]
        let its = items(2, topic: "space", outlet: "NASA", text: false)
            + items(2, topic: "science", outlet: "NIH", text: false).map {
                .init(storyID: $0.storyID, title: $0.title, outlet: $0.outlet, topicID: $0.topicID, hasSourceText: false,
                      published: $0.published.addingTimeInterval(-60)) }
        let s = speeches(BriefingPlanner.plan(input(its, topics: topics, lastBriefing: nil)))
        XCTAssertTrue(s.contains { $0 == ("First, Space.", "dot", .handoffIn) })
        XCTAssertTrue(s.contains { $0 == ("Over to your own voice for Science.", "dot", .handoffOut) })
        XCTAssertTrue(s.contains { $0 == ("And now, in your own voice: Science.", "me", .handoffIn) })
        XCTAssertFalse(s.contains { $0.0.hasPrefix("Thanks") })
    }
    func testSameVoiceTopicChangeIsNowTopic() {
        let topics: [BriefingInput.TopicInfo] = [.init(id: "space", name: "Space", voice: cruz), .init(id: "science", name: "Science", voice: cruz)]
        let its = items(2, topic: "space", outlet: "NASA", text: false)
            + items(2, topic: "science", outlet: "NIH", text: false).map {
                .init(storyID: $0.storyID, title: $0.title, outlet: $0.outlet, topicID: $0.topicID, hasSourceText: false,
                      published: $0.published.addingTimeInterval(-60)) }
        let p = BriefingPlanner.plan(input(its, topics: topics, lastBriefing: nil))
        let s = speeches(p)
        XCTAssertTrue(s.contains { $0 == ("Over to Cruz for Space.", "dot", .handoffOut) })
        XCTAssertTrue(s.contains { $0 == ("Thanks, Dot. Two new in Space.", "cruz", .handoffIn) })
        XCTAssertTrue(s.contains { $0 == ("Now, Science.", "cruz", .handoffIn) })
        // Every topic is preceded by the chime pause.
        XCTAssertEqual(p.segments.filter { $0 == .chime(seconds: 1.2) }.count, 2)
        XCTAssertEqual(p.storyIDs, ["space0", "space1", "science0", "science1"])
    }
    func testTopicsFollowTheListenersOrderNotTheNewestItem() {
        // Science has the newest story, but the listener follows Space first.
        let its = items(2, topic: "space", outlet: "NASA", text: false).map {
            BriefingInput.Item(storyID: $0.storyID, title: $0.title, outlet: $0.outlet, topicID: $0.topicID, hasSourceText: false,
                               published: $0.published.addingTimeInterval(-3600)) } + items(2, topic: "science", outlet: "NIH", text: false)
        let p = BriefingPlanner.plan(input(its, seconds: 120, ai: false))
        XCTAssertEqual(p.storyIDs, ["space0", "space1", "science0", "science1"])
    }
    func testOpeningVariants() {
        let its = items(1, topic: "space", outlet: "NASA", text: false)
        let topics: [BriefingInput.TopicInfo] = [.init(id: "space", name: "Space", voice: dot), .init(id: "science", name: "Science", voice: dot),
                                                 .init(id: "health", name: "Health", voice: dot)]
        let all = its + items(1, topic: "science", outlet: "NIH", text: false) + items(1, topic: "health", outlet: "CDC", text: false)
        let recent = now.addingTimeInterval(-3600)
        XCTAssertEqual(speeches(BriefingPlanner.plan(input(all, topics: topics, seconds: 300, lastBriefing: recent))).first?.0,
                       "Good morning. Five minutes on Space, Science and Health.")
        XCTAssertEqual(speeches(BriefingPlanner.plan(input(all, topics: topics, seconds: 300, lastBriefing: recent, variant: 1))).first?.0,
                       "Morning. Here's what's new in Space, Science and Health.")
        // Only topics with a planned story are named.
        XCTAssertEqual(speeches(BriefingPlanner.plan(input(its, topics: topics, lastBriefing: recent))).first?.0,
                       "Good morning. Two minutes on Space.")
    }
    func testWelcomeBackAfterMoreThanADay() {
        let its = items(1, topic: "space", outlet: "NASA", text: false) + items(1, topic: "science", outlet: "NIH", text: false)
        let topics: [BriefingInput.TopicInfo] = [.init(id: "space", name: "Space", voice: dot), .init(id: "science", name: "Science", voice: dot)]
        let first = speeches(BriefingPlanner.plan(input(its, topics: topics, lastBriefing: now.addingTimeInterval(-25 * 3600)))).first
        XCTAssertEqual(first?.0, "Welcome back. Here's the latest on Space and Science.")
        XCTAssertEqual(first?.1, "dot"); XCTAssertEqual(first?.2, .opening)
    }
    func testClosingVariants() {
        let its = items(1, topic: "space", outlet: "NASA", text: false)
        let topics: [BriefingInput.TopicInfo] = [.init(id: "space", name: "Space", voice: cruz)]
        func closing(_ variant: Int, _ leftover: Int) -> BriefingPlan {
            BriefingPlanner.plan(input(its, topics: topics, lastBriefing: nil, variant: variant, leftover: leftover))
        }
        XCTAssertEqual(speeches(closing(0, 0)).last?.0, "That's the briefing. Have a good morning.")
        XCTAssertEqual(speeches(closing(1, 0)).last?.0, "That's all for now. See you next time.")
        XCTAssertEqual(speeches(closing(0, 4)).last?.0, "That's your briefing. Four more are waiting in News.")
        XCTAssertEqual(speeches(closing(1, 1)).last?.0, "That's your briefing. One more is waiting in News.")
        XCTAssertEqual(speeches(closing(0, 14)).last?.0, "That's your briefing. 14 more are waiting in News.")
        let p = closing(0, 0)
        XCTAssertEqual(speeches(p).last?.1, "dot"); XCTAssertEqual(speeches(p).last?.2, .closing)
        XCTAssertEqual(p.segments[p.segments.count - 2], .silence(seconds: 0.8))
    }
    func testGreetingByHour() {
        func at(_ h: Int) -> String {
            BriefingPlanner.greeting(at: utc.date(bySettingHour: h, minute: 0, second: 0, of: now)!, calendar: utc)
        }
        XCTAssertEqual(at(7), "Good morning"); XCTAssertEqual(at(12), "Good afternoon")
        XCTAssertEqual(at(18), "Good evening"); XCTAssertEqual(at(23), "Hello")
    }
    func testCleanTitleEdgeCases() {
        XCTAssertEqual(BriefingPlanner.cleanTitle("Big news!! — The Guardian", outlet: "the guardian"), "Big news!")
        XCTAssertEqual(BriefingPlanner.cleanTitle("Rates rise again..", outlet: "BBC"), "Rates rise again.")
        // A long tail that isn't the outlet stays.
        XCTAssertEqual(BriefingPlanner.cleanTitle("Mars rover - what it found under the dusty red surface", outlet: "NASA"),
                       "Mars rover - what it found under the dusty red surface.")
    }
    func testSummaryEstimateCountsTitleOutletAndWords() {
        let its = items(1, topic: "space", outlet: "NASA", text: true)
        let topics: [BriefingInput.TopicInfo] = [.init(id: "space", name: "Space", voice: dot)]
        var i = input(its, topics: topics, seconds: 300, lastBriefing: nil)
        i = BriefingInput(items: i.items, topics: i.topics, mainVoice: dot, seconds: 300, summariesAvailable: true, now: now,
                          lastBriefing: nil, wordsPerMinute: [:], variant: 0, leftoverCount: 0, calendar: utc)
        let p = BriefingPlanner.plan(i)
        XCTAssertTrue(p.segments.contains(.story(storyID: "space0", mode: .summary(words: 45), voice: dot, lead: "")))
        // "Good morning. Five minutes on Space." 6 + "First, Space." 2 + title line 8 + summary 45
        // + closing 7 = 68 words at 150 wpm = 27.2 s; pauses 1.2 + 0.8 and the 0.4 s summary gap = 2.4 s.
        XCTAssertEqual(p.estimatedSeconds, 29.6, accuracy: 0.001)
    }
    func testCleanTitleShortTailRules() {
        XCTAssertEqual(BriefingPlanner.cleanTitle("Ukraine - Russia talks resume", outlet: "BBC"), "Ukraine - Russia talks resume.")
        XCTAssertEqual(BriefingPlanner.cleanTitle("Breaking: - NPR", outlet: "NPR"), "Breaking.")
        XCTAssertEqual(BriefingPlanner.cleanTitle("Breaking: - Live updates", outlet: "NPR"), "Breaking: - Live updates.")
        XCTAssertEqual(BriefingPlanner.cleanTitle("Probe finds water on the moon - Science desk", outlet: "AP"), "Probe finds water on the moon.")
        XCTAssertEqual(BriefingPlanner.cleanTitle("Wait... what happened to Voyager", outlet: "NASA"), "Wait, what happened to Voyager.")
        XCTAssertEqual(BriefingPlanner.cleanTitle("And then…", outlet: "NASA"), "And then.")
        XCTAssertEqual(BriefingPlanner.cleanTitle(" ,,, ", outlet: "NASA"), ",,,")  // nothing left: fall back to the raw title
    }
    func busyDay(_ seconds: Int, leftover: Int = 0) -> BriefingPlan {
        let all = items(30, topic: "space", outlet: "NASA", text: true) + items(30, topic: "science", outlet: "NIH", text: true)
        return BriefingPlanner.plan(BriefingInput(items: all, topics: [.init(id: "space", name: "Space", voice: cruz), .init(id: "science", name: "Science", voice: dot)],
                                                  mainVoice: dot, seconds: seconds, summariesAvailable: true, now: now,
                                                  lastBriefing: now.addingTimeInterval(-3600), wordsPerMinute: [:], variant: 0,
                                                  leftoverCount: leftover, calendar: utc))
    }
    func summarySeconds(_ p: BriefingPlan) -> Double {
        // Each test story's summary: 6-word title + "From NxxA." 2 + 45 = 53 words at 150 wpm, + 0.4 s gap.
        Double(p.segments.filter { if case .story(_, .summary, _, _) = $0 { return true }; return false }.count) * (53.0 / 150 * 60 + 0.4)
    }
    func testBusyDayStillGetsSummariesAndFitsTwoMinutes() {
        let p = busyDay(120)
        let summarized = p.segments.compactMap { if case let .story(id, .summary, _, _) = $0 { return id } else { return nil } }
        XCTAssertGreaterThanOrEqual(summarized.count, 2)
        XCTAssertTrue(summarized.contains("space0")); XCTAssertTrue(summarized.contains("science0"))
        XCTAssertGreaterThanOrEqual(p.estimatedSeconds, 108); XCTAssertLessThanOrEqual(p.estimatedSeconds, 132)
        XCTAssertLessThanOrEqual(summarySeconds(p), 120 * 0.6)
    }
    func testBusyDaySummariesStayWithinSixtyPercentAtFiveMinutes() {
        let p = busyDay(300)
        XCTAssertGreaterThan(summarySeconds(p), 0)
        XCTAssertLessThanOrEqual(summarySeconds(p), p.estimatedSeconds * 0.6)
        XCTAssertLessThanOrEqual(p.estimatedSeconds, 330)
    }
    func testClosingCountsStoriesLeftOut() {
        let p = busyDay(120)
        XCTAssertLessThan(p.storyIDs.count, 60)
        XCTAssertEqual(speeches(p).last?.0, "That's your briefing. \(60 - p.storyIDs.count) more are waiting in News.")
        let q = busyDay(120, leftover: 5)
        XCTAssertEqual(speeches(q).last?.0, "That's your briefing. \(65 - q.storyIDs.count) more are waiting in News.")
    }

    // MARK: Gentler running order

    func item(_ id: String, _ title: String, topic: String, outlet: String = "NASA", minutesAgo: Double,
              text: Bool = false) -> BriefingInput.Item {
        .init(storyID: id, title: title, outlet: outlet, topicID: topic, hasSourceText: text,
              published: now.addingTimeInterval(-minutesAgo * 60))
    }
    func leads(_ p: BriefingPlan) -> [String: String] {
        Dictionary(uniqueKeysWithValues: p.segments.compactMap {
            if case let .story(id, _, _, lead) = $0 { return (id, lead) } else { return nil } })
    }
    let spaceAndScience: [BriefingInput.TopicInfo] = [
        .init(id: "space", name: "Space", voice: BriefingVoice(slug: "cruz", name: "Cruz", isOwnClone: false)),
        .init(id: "science", name: "Science", voice: BriefingVoice(slug: "dot", name: "Dot", isOwnClone: false))]

    func testSensitiveHeadlinesAreMatchedOnWholeWords() {
        XCTAssertTrue(BriefingPlanner.isSensitive("Two killed in crash"))
        XCTAssertTrue(BriefingPlanner.isSensitive("WAR in the north"))
        XCTAssertTrue(BriefingPlanner.isSensitive("Actor dies at 80"))
        XCTAssertTrue(BriefingPlanner.isSensitive("New cancer drug approved"))
        XCTAssertTrue(BriefingPlanner.isSensitive("Police: man shot outside bar"))
        XCTAssertFalse(BriefingPlanner.isSensitive("Warm week ahead"))
        XCTAssertFalse(BriefingPlanner.isSensitive("Deadline looms for budget"))
        XCTAssertFalse(BriefingPlanner.isSensitive("Webb snapshot of a nebula"))
        XCTAssertFalse(BriefingPlanner.isSensitive("Software warranty rules change"))
    }
    func testBriefingNeverOpensOnASensitiveStory() {
        let its = [item("hard", "Two killed in a crash on the highway", topic: "space", minutesAgo: 1),
                   item("soft", "Webb spots a new galaxy cluster", topic: "space", minutesAgo: 30),
                   item("sci", "Bees learn to count to five", topic: "science", outlet: "NIH", minutesAgo: 10)]
        let p = BriefingPlanner.plan(input(its, topics: spaceAndScience, lastBriefing: nil))
        XCTAssertEqual(p.storyIDs, ["soft", "hard", "sci"])
    }
    func testATopicOfOnlySensitiveStoriesMovesLater() {
        let its = [item("hard1", "Two killed in a crash on the highway", topic: "space", minutesAgo: 1),
                   item("hard2", "Shooting at the launch site", topic: "space", minutesAgo: 2),
                   item("sci", "Bees learn to count to five", topic: "science", outlet: "NIH", minutesAgo: 10)]
        let p = BriefingPlanner.plan(input(its, topics: spaceAndScience, lastBriefing: nil))
        XCTAssertEqual(p.storyIDs, ["sci", "hard1", "hard2"])
        XCTAssertEqual(speeches(p).first?.0, "Good morning. Two minutes on Science and Space.")
    }
    func testOnlySensitiveStoriesKeepTheirOrder() {
        let its = [item("hard1", "Two killed in a crash on the highway", topic: "space", minutesAgo: 1),
                   item("hard2", "Shooting at the launch site", topic: "science", minutesAgo: 2)]
        let p = BriefingPlanner.plan(input(its, topics: spaceAndScience, lastBriefing: nil))
        XCTAssertEqual(p.storyIDs, ["hard1", "hard2"])
    }
    func testHeavierStoryAfterALighterOneGetsItsOwnLead() {
        let its = [item("soft", "Webb spots a new galaxy cluster", topic: "space", minutesAgo: 1),
                   item("hard", "Astronaut dies in training accident", topic: "space", minutesAgo: 2),
                   item("hard2", "Shooting at the launch site", topic: "space", minutesAgo: 3),
                   item("soft2", "Moon rock goes on display", topic: "space", outlet: "ESA", minutesAgo: 4)]
        let p = BriefingPlanner.plan(input(its, topics: [spaceAndScience[0]], seconds: 300, lastBriefing: nil))
        XCTAssertEqual(p.storyIDs, ["soft", "hard", "hard2", "soft2"])
        let l = leads(p)
        XCTAssertEqual(l["soft"], "From NASA: ")
        XCTAssertEqual(l["hard"], "Next, a heavier one. From NASA: ")
        XCTAssertEqual(l["hard2"], "")  // already heavy: no second warning
        XCTAssertEqual(l["soft2"], "And from ESA: ")
    }
    func testHeavierSummaryAfterALighterOneIsAnnouncedToo() {
        let its = [item("soft", "Webb spots a new galaxy cluster", topic: "space", minutesAgo: 1, text: true),
                   item("hard", "Astronaut dies in training accident", topic: "space", minutesAgo: 2, text: true)]
        let i = BriefingInput(items: its, topics: [spaceAndScience[0]], mainVoice: dot, seconds: 300, summariesAvailable: true,
                              now: now, lastBriefing: nil, wordsPerMinute: [:], variant: 0, leftoverCount: 0, calendar: utc)
        let p = BriefingPlanner.plan(i)
        XCTAssertTrue(p.segments.contains(.story(storyID: "hard", mode: .summary(words: 45), voice: cruz, lead: "Next, a heavier one. ")))
        XCTAssertTrue(p.segments.contains(.story(storyID: "soft", mode: .summary(words: 45), voice: cruz, lead: "")))
    }
    func testSignOffFollowsTheHour() {
        func closing(hour: Int, variant: Int = 0) -> String? {
            let at = utc.date(bySettingHour: hour, minute: 0, second: 0, of: now)!
            let its = [item("a", "Webb spots a new galaxy cluster", topic: "space", minutesAgo: 1)]
            let i = BriefingInput(items: its, topics: [spaceAndScience[0]], mainVoice: dot, seconds: 120, summariesAvailable: false,
                                  now: at, lastBriefing: nil, wordsPerMinute: [:], variant: variant, leftoverCount: 0, calendar: utc)
            return speeches(BriefingPlanner.plan(i)).last?.0
        }
        XCTAssertEqual(closing(hour: 7), "That's the briefing. Have a good morning.")
        XCTAssertEqual(closing(hour: 12), "That's the briefing. Have a good afternoon.")
        XCTAssertEqual(closing(hour: 16), "That's the briefing. Have a good afternoon.")
        XCTAssertEqual(closing(hour: 17), "That's the briefing. Have a good evening.")
        XCTAssertEqual(closing(hour: 21), "That's the briefing. Have a good evening.")
        XCTAssertEqual(closing(hour: 22), "That's the briefing. Sleep well.")
        XCTAssertEqual(closing(hour: 22, variant: 1), "That's all for now. See you next time.")
    }
    func testBusyDayFitsTenMinutesAndAddsMoreSummaries() {
        let plan = busyDay(600)
        XCTAssertLessThanOrEqual(plan.estimatedSeconds, 660)
        XCTAssertGreaterThan(summarySeconds(plan), summarySeconds(busyDay(300)))
    }

    func testSummaryAllocationAndSpacingInPlaybackOrder() {
        let plan = busyDay(120)
        let summarized = plan.segments.compactMap { segment -> String? in
            if case let .story(id, .summary(words: 45), _, _) = segment { return id }
            return nil
        }
        XCTAssertEqual(summarized, ["space0", "space1", "science0"])
        for (segment, next) in zip(plan.segments, plan.segments.dropFirst()) {
            switch segment {
            case .chime(seconds: 1.2):
                guard case .handoff = next else { return XCTFail("Expected a topic introduction after the chime") }
            case .story(_, .summary, _, _):
                XCTAssertEqual(next, .silence(seconds: 0.8))
            case .story(_, .headline, _, _):
                XCTAssertTrue([.silence(seconds: 0.4), .silence(seconds: 0.8), .chime(seconds: 1.2)].contains(next))
            default: break
            }
        }
    }

    func testOversizedHeadlineCannotHideALaterStoryOrItsSummary() {
        let oversizedTitle = Array(repeating: "word", count: 400).joined(separator: " ")
        let stories = [item("oversized", oversizedTitle, topic: "space", minutesAgo: 1, text: true),
                       item("short", "A comet returns", topic: "space", minutesAgo: 2, text: true)]
        for ai in [false, true] {
            let plan = BriefingPlanner.plan(input(stories, seconds: 120, ai: ai))
            XCTAssertEqual(plan.storyIDs, ["short"])
            XCTAssertLessThanOrEqual(plan.estimatedSeconds, 132)
            if ai {
                XCTAssertTrue(plan.segments.contains(.story(storyID: "short", mode: .summary(words: 45),
                                                            voice: cruz, lead: "")))
            }
        }
    }

    func testOversizedSecondHeadlineCannotHideThirdAfterATopicHasAlreadyFit() {
        let oversized = Array(repeating: "word", count: 400).joined(separator: " ")
        let stories = [item("first", "First headline", topic: "space", minutesAgo: 1),
                       item("second", oversized, topic: "space", minutesAgo: 2),
                       item("third", "Third headline", topic: "space", minutesAgo: 3)]
        let plan = BriefingPlanner.plan(input(stories, seconds: 120, ai: false))
        XCTAssertEqual(plan.storyIDs, ["first", "third"])
        XCTAssertLessThanOrEqual(plan.estimatedSeconds, 132)
    }

    func testEvenMandatoryTopicHeadlinesCannotExceedOverrun() {
        let topics = (0..<40).map { BriefingInput.TopicInfo(id: "t\($0)", name: "Topic \($0)", voice: dot) }
        let stories = topics.flatMap { items(1, topic: $0.id, outlet: "News", text: false) }
        let plan = BriefingPlanner.plan(input(stories, topics: topics, lastBriefing: nil))
        XCTAssertFalse(plan.storyIDs.isEmpty)
        XCTAssertLessThan(plan.storyIDs.count, topics.count)
        XCTAssertLessThanOrEqual(plan.estimatedSeconds, 132)
    }
}

extension BriefingPlannerTests {
    func testSnapshotBuildsEligibleStoriesAndVoicesForFollowedTopicsAndOwnSites() {
        let url = URL(string: "https://example.org/")!
        let source = NewsSource(id: "site", title: "The Site", site: url, feed: url, summaries: true)
        let own = NewsSource(id: "own", title: "Own Site", site: url, feed: url, summaries: true, addedByUser: true)
        let restricted = NewsSource(id: "restricted", title: "Other", site: url, feed: url)
        let radio = NewsSource(id: "radio", title: "Radio", site: url, feed: url, playerOnly: true)
        func story(_ id: String, _ source: String = "site", age: Double = 0,
                   title: String = "News today", characters: Int = 600) -> NewsStory {
            NewsStory(id: id, sourceID: source, title: title, fullText: String(repeating: "a", count: characters),
                      fetched: now.addingTimeInterval(-age))
        }
        var syndicatedRadio = story("syndicated")
        syndicatedRadio.link = URL(string: "https://www.npr.org/story")
        let snapshot = NewsSnapshot(
            topics: [.init(id: "followed", name: "Space", sourceIDs: ["site", "restricted", "radio"],
                           voiceSlug: "cruz", followed: true)],
            sources: [source, own, restricted, radio],
            stories: [story("eligible"), story("short", characters: 599), story("own", "own", characters: 0),
                      story("restricted", "restricted"), story("radio", "radio"), story("segment"),
                      story("heard"), story("old", age: 8_000), story("cjk", title: "科学新闻"),
                      story("link", NewsSource.linksSourceID), syndicatedRadio],
            states: ["heard": .init(id: "heard", heard: true), "segment": .init(id: "segment", radio: true)],
            lastBriefing: now.addingTimeInterval(-7_200))
        let input = BriefingInput(snapshot: snapshot, mainVoice: dot, voicesBySlug: ["cruz": cruz],
                                  seconds: 120, summariesAvailable: true, now: now, calendar: utc)
        XCTAssertEqual(input.topics.map(\.name), ["Space", "your sites"])
        XCTAssertEqual(input.topics.map(\.voice), [cruz, dot])
        XCTAssertEqual(input.items.map(\.storyID), ["eligible", "own", "restricted", "short"])
        XCTAssertEqual(input.items.map(\.hasSourceText), [true, true, false, false])
        XCTAssertEqual(input.variant, 283)
    }
}
