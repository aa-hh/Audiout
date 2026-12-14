// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 ahh and contributors.

import Foundation
import Testing
@testable import AudioutCore

/// The first remote survey as the owner sets it up in PostHog, as JSON, so a
/// test can vary one part of it.
enum RemoteSurveyFixture {
    static let id = "01a15300-0000-0000-0000-000000000001"
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static let rules: [String: Any] = [
        "min_days_since_install": 14,
        "min_streaming_days": 5,
        "licence": ["trial", "paid", "unlicensed"],
        "min_failures": ["count": 1, "days": 30],
        "min_app_version": "1.4.0",
        "sample_percent": 50,
    ]

    static let questions: [[String: Any]] = [
        ["id": "q1", "type": "rating", "question": "How likely are you to recommend Audiout to a friend?",
         "scale": 10, "lowerBoundLabel": "Not likely", "upperBoundLabel": "Very likely"],
        ["id": "q2", "type": "rating", "question": "How reliable has Audiout been for you?",
         "scale": 5, "lowerBoundLabel": "Not reliable", "upperBoundLabel": "Very reliable"],
        ["id": "q3", "type": "open", "question": "What should we fix first?", "optional": true],
        ["id": "q4", "type": "open", "question": "What's the next big thing you'd like Audiout to do?", "optional": true],
        ["id": "q5", "type": "open", "question": "Want occasional updates? Leave your email.", "optional": true],
    ]

    /// `{"audiout": settings}` as the JSON text PostHog keeps in `appearance.widgetLabel`.
    static func widgetLabel(_ settings: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: ["audiout": settings]), as: UTF8.self)
    }

    static func json(id: String = id, rules: [String: Any] = rules, questions: [[String: Any]] = questions,
                     emailQuestions: [Int] = [4], iteration: Int? = nil) -> [String: Any] {
        [
            "id": id, "name": "Mac: how is it working", "type": "api",
            "start_date": "2026-01-01T00:00:00Z", "end_date": NSNull(),
            "current_iteration": iteration ?? NSNull(),
            "current_iteration_start_date": iteration == nil ? NSNull() : "2026-02-01T00:00:00Z",
            "conditions": ["seenSurveyWaitPeriodInDays": 30],
            "appearance": [
                "thankYouMessageHeader": "Thanks.",
                "thankYouMessageDescription": "That helps decide what we build next.",
                "widgetLabel": widgetLabel([
                    "v": 1,
                    "invite": "How is Audiout working for you? Five quick questions.",
                    "rules": rules,
                    "email_questions": emailQuestions,
                ]),
            ] as [String: Any],
            "questions": questions,
        ]
    }

    static func payload(_ surveys: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["surveys": surveys])
    }

    static let nps: RemoteSurvey = RemoteSurvey.parseAll(payload([json()]), now: now)[0]
}

/// `RemoteSurvey`: which PostHog surveys a Mac can use, who is asked, PostHog's
/// branching, the event properties, and where an email answer goes.
@Suite struct RemoteSurveyTests {

    private let isolation = TestIsolation(owner: "RemoteSurveyTests")

    private static let now = RemoteSurveyFixture.now
    private static let server = URL(string: "https://license.example.com")!
    private static let day: TimeInterval = 86_400

    /// A context in which the fixture's every rule passes.
    private static func passing(installID: String? = nil) -> RemoteSurvey.Context {
        let survey = RemoteSurveyFixture.nps
        let id = installID ?? (0..<1000).map { "install-\($0)" }
            .first { RemoteSurvey.fnv1a("\($0):\(survey.id)") % 100 < 50 }!
        return RemoteSurvey.Context(now: now, installDate: now.addingTimeInterval(-20 * day),
                                    streamingDays: 5, licence: .trial,
                                    failureDays: [DailyActiveLatch.day(of: now, calendar: .current): 1],
                                    appVersion: "1.4.0", installID: id, handledKeys: [],
                                    lastActivityAt: nil, lastActivityKey: nil)
    }

    /// Red if `parseAll` stops requiring readable `{"audiout": …}` JSON text in
    /// `appearance.widgetLabel`, reads an `appearance.audiout` object again, or
    /// stops skipping `ExpiredTrialSurvey.surveyID`: a survey not set up for
    /// the Mac would be offered by the new invite.
    @Test func parseKeepsOnlyMacSurveys() {
        var phone = RemoteSurveyFixture.json(id: "01a150ee-0000-0000-0000-000000000000")
        phone["appearance"] = NSNull()
        let expired = RemoteSurveyFixture.json(id: ExpiredTrialSurvey.surveyID)
        var asObject = RemoteSurveyFixture.json(id: "01a150ee-0000-0000-0000-000000000002")
        asObject["appearance"] = ["audiout": ["v": 1, "invite": "Hi"] as [String: Any]]
        var unparseable = RemoteSurveyFixture.json(id: "01a150ee-0000-0000-0000-000000000003")
        unparseable["appearance"] = ["widgetLabel": "{\"audiout\": {\"v\": 1,"]
        let data = RemoteSurveyFixture.payload([phone, RemoteSurveyFixture.json(), expired, asObject, unparseable])
        #expect(RemoteSurvey.parseAll(data, now: Self.now).map(\.id) == [RemoteSurveyFixture.id])
    }

    /// Red if any one fail-closed check in `parseAll` is dropped, including the
    /// `min_failures` bounds (count at least 1, days 1 to 90): a survey the card
    /// cannot draw, or whose rules it cannot check, would be offered.
    @Test func parseRejectsWhatItCannotDraw() {
        var unknownRule = RemoteSurveyFixture.rules
        unknownRule["country"] = "DE"
        var scale7 = RemoteSurveyFixture.questions
        scale7[1]["scale"] = 7
        var openChoice = RemoteSurveyFixture.questions
        openChoice[2] = ["id": "q3", "type": "single_choice", "question": "Pick", "choices": ["A", "Other"],
                         "hasOpenChoice": true]
        var backward = RemoteSurveyFixture.questions
        backward[1]["branching"] = ["type": "specific_question", "index": 0]
        let failures: [[String: Any]] = [["count": 0, "days": 30], ["count": 1, "days": 0],
                                         ["count": 1, "days": 91], ["count": 1, "days": 30.5]]
        let badFailureRules = failures.map { failure -> [String: Any] in
            var rules = RemoteSurveyFixture.rules
            rules["min_failures"] = failure
            return rules
        }
        let cases = badFailureRules.map { RemoteSurveyFixture.json(rules: $0) } + [
            RemoteSurveyFixture.json(rules: unknownRule),
            RemoteSurveyFixture.json(questions: scale7),
            RemoteSurveyFixture.json(questions: openChoice),
            RemoteSurveyFixture.json(questions: backward),
            RemoteSurveyFixture.json(emailQuestions: [0]),
        ]
        for survey in cases {
            #expect(RemoteSurvey.parseAll(RemoteSurveyFixture.payload([survey]), now: Self.now).isEmpty)
        }
    }

    /// Red if the invite, thank-you texts, wait or email question stop being
    /// read from where PostHog keeps them.
    @Test func parseReadsTextsAndWait() {
        let survey = RemoteSurveyFixture.nps
        #expect(survey.inviteText == "How is Audiout working for you? Five quick questions.")
        #expect(survey.thanksTitle == "Thanks.")
        #expect(survey.thanksBody == "That helps decide what we build next.")
        #expect(survey.waitDays == 30)
        #expect(survey.questions[4].kind == .email)
        #expect(survey.questions[0].kind == .rating(scale: 10, lower: "Not likely", upper: "Very likely"))
    }

    /// Red if any one rule check in `isEligible` is dropped or loosened.
    @Test func eachRuleBlocksAlone() {
        let survey = RemoteSurveyFixture.nps
        #expect(survey.isEligible(Self.passing()))
        var young = Self.passing(); young.installDate = Self.now.addingTimeInterval(-13 * Self.day)
        var fewDays = Self.passing(); fewDays.streamingDays = 4
        var noLicence = Self.passing(); noLicence.licence = nil
        var noFailures = Self.passing(); noFailures.failureDays = [:]
        var oldVersion = Self.passing(); oldVersion.appVersion = "1.3.9"
        var waiting = Self.passing()
        waiting.lastActivityAt = Self.now.addingTimeInterval(-10 * Self.day)
        waiting.lastActivityKey = "another#0"
        for context in [young, fewDays, noLicence, noFailures, oldVersion, waiting] {
            #expect(!survey.isEligible(context))
        }
    }

    /// Red if the sample stops hashing install and survey ids together
    /// deterministically (two separate parses and contexts disagree, or a fixed
    /// install lands outside its precomputed bucket), or the percent
    /// comparison is off.
    @Test func sampleBucketIsStableAndSplits() {
        let survey = RemoteSurveyFixture.nps
        let reparsed = RemoteSurvey.parseAll(RemoteSurveyFixture.payload([RemoteSurveyFixture.json()]), now: Self.now)[0]
        // FNV-1a of "install-fixed:<fixture id>" modulo 100, computed outside Swift: 85, outside a 50 % sample.
        #expect(RemoteSurvey.fnv1a("install-fixed:\(survey.id)") % 100 == 85)
        #expect(!survey.isEligible(Self.passing(installID: "install-fixed")))
        #expect(!reparsed.isEligible(Self.passing(installID: "install-fixed")))
        let eligible = (0..<1000).filter { survey.isEligible(Self.passing(installID: "id-\($0)")) }.count
        #expect((400...600).contains(eligible))
    }

    /// Red if `key` drops the iteration or `markHandled` stops persisting it:
    /// a handled survey would return, or a new round never would.
    @Test func handledSurveyReturnsOnNewIteration() {
        let settings = AppSettings(defaults: isolation.makeDefaults())
        let round1 = RemoteSurvey.parseAll(RemoteSurveyFixture.payload([RemoteSurveyFixture.json(iteration: 1)]), now: Self.now)[0]
        let round2 = RemoteSurvey.parseAll(RemoteSurveyFixture.payload([RemoteSurveyFixture.json(iteration: 2)]), now: Self.now)[0]
        RemoteSurvey.markHandled(key: round1.key, settings: settings)
        var context = Self.passing()
        context.handledKeys = settings.surveyHandledKeys
        #expect(!round1.isEligible(context))
        #expect(round2.isEligible(context))
    }

    /// Red if `nextIndex` departs from posthog-js `survey-branching.ts`: the
    /// choice-index keys, the rating buckets, or the fallback to the next question.
    @Test func branchingFollowsPostHog() throws {
        let questions: [[String: Any]] = [
            ["id": "a", "type": "single_choice", "question": "A", "choices": ["A", "B", "C"],
             "branching": ["type": "response_based", "responseValues": ["0": 4, "1": "end"]]],
            ["id": "b", "type": "rating", "question": "B", "scale": 10,
             "branching": ["type": "response_based", "responseValues": ["detractors": 2, "passives": 3, "promoters": "end"]]],
            ["id": "c", "type": "rating", "question": "C", "scale": 5,
             "branching": ["type": "response_based", "responseValues": ["negative": 3, "neutral": 4, "positive": "end"]]],
            ["id": "d", "type": "single_choice", "question": "D", "choices": ["X", "Y"], "optional": true,
             "branching": ["type": "response_based", "responseValues": ["0": "end"]]],
            ["id": "e", "type": "open", "question": "E"],
        ]
        let survey = try #require(RemoteSurvey.parseAll(
            RemoteSurveyFixture.payload([RemoteSurveyFixture.json(questions: questions, emailQuestions: [])]),
            now: Self.now).first)
        #expect(survey.nextIndex(after: 0, answer: .choice("A")) == 4)
        #expect(survey.nextIndex(after: 0, answer: .choice("B")) == nil)
        #expect(survey.nextIndex(after: 0, answer: .choice("C")) == 1)
        #expect(survey.nextIndex(after: 1, answer: .rating(6)) == 2)
        #expect(survey.nextIndex(after: 1, answer: .rating(7)) == 3)
        #expect(survey.nextIndex(after: 1, answer: .rating(9)) == nil)
        #expect(survey.nextIndex(after: 2, answer: .rating(2)) == 3)
        #expect(survey.nextIndex(after: 2, answer: .rating(3)) == 4)
        #expect(survey.nextIndex(after: 2, answer: .rating(4)) == nil)
        #expect(survey.nextIndex(after: 3, answer: nil) == 4)
        #expect(survey.nextIndex(after: 4, answer: .text("x")) == nil)
    }

    /// Red if the email question's response carries the address anywhere, a
    /// rating stops going as a string, or an invalid address reads as provided.
    @Test func sentPropertiesNeverCarryTheEmail() {
        let survey = RemoteSurveyFixture.nps
        let props = survey.sentProperties([0: .rating(9), 1: .rating(4), 2: .text("Bluetooth drops"),
                                           4: .text(" me@example.com ")])
        #expect(props["$survey_response_q1"] as? String == "9")
        #expect(props["$survey_response_q3"] as? String == "Bluetooth drops")
        #expect(props["$survey_response_q5"] as? String == "provided")
        #expect(!String(describing: props).contains("me@example"))
        #expect(survey.email(in: [4: .text(" me@example.com ")]) == "me@example.com")
        let invalid = survey.sentProperties([4: .text("me@example")])
        #expect(invalid["$survey_response_q5"] == nil)
        #expect(survey.email(in: [4: .text("me@example")]) == nil)
    }

    /// Red if `$survey_partially_completed` stops following whether anything
    /// was answered, counting an invalid email as an answer.
    @Test func dismissedMarksPartialCompletion() {
        let survey = RemoteSurveyFixture.nps
        #expect(survey.dismissedProperties([:])["$survey_partially_completed"] as? Bool == false)
        #expect(survey.dismissedProperties([4: .text("nope")])["$survey_partially_completed"] as? Bool == false)
        let partial = survey.dismissedProperties([0: .rating(3)])
        #expect(partial["$survey_partially_completed"] as? Bool == true)
        #expect(partial["$survey_response_q1"] as? String == "3")
    }

    /// Red if the subscribe request gains a field or header (an install id
    /// would join the address to the analytics identity) or moves off its route.
    @Test func subscribeRequestCarriesOnlyEmailAndSource() throws {
        let request = RemoteSurvey.subscribeRequest(email: "me@example.com", server: Self.server)
        #expect(request.url?.absoluteString == "https://license.example.com/v1/updates/subscribe")
        #expect(request.httpMethod == "POST")
        #expect(request.allHTTPHeaderFields == ["Content-Type": "application/json"])
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: String])
        #expect(body == ["email": "me@example.com", "source": "mac_survey"])
    }

    /// Red if `subscribe` retries after a 202, 400 or 429, retries more than
    /// once, or stops retrying after a transport error or a 5xx.
    @Test func subscribeRetriesOnceOnFailureOnly() {
        func sends(_ statuses: [Int?]) -> Int {
            var remaining = statuses
            var count = 0
            RemoteSurvey.subscribe(email: "me@example.com", server: Self.server) { _, done in
                count += 1
                done(remaining.removeFirst())
            }
            return count
        }
        #expect(sends([nil, 202]) == 2)
        #expect(sends([500, 500]) == 2)
        #expect(sends([202]) == 1)
        #expect(sends([429]) == 1)
        #expect(sends([400]) == 1)
    }

    /// Red if the direct `survey sent` request moves off PostHog's capture
    /// route, sends under any id but the injected one, drops an answer or an
    /// app stamp, or gains a field or header (a licence key, device hash or
    /// `$process_person_profile` would ride along).
    @Test func directSentRequestCarriesOnlyAnswersAndAppStamps() throws {
        let survey = RemoteSurveyFixture.nps
        let answers: [Int: RemoteSurvey.Answer] = [0: .rating(9), 2: .text("Drops"), 4: .text("me@example.com")]
        let target = RemoteSurvey.DirectTarget(
            host: URL(string: "https://eu.i.posthog.com")!, token: "phc_test", distinctID: "0190-install",
            appProperties: ["$app_namespace": "com.audiout.Audiout", "$app_version": "1.4.0", "internal": true])
        let request = survey.directSentRequest(answers, target: target)
        #expect(request.url?.absoluteString == "https://eu.i.posthog.com/capture/")
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 15)
        #expect(request.allHTTPHeaderFields == ["Content-Type": "application/json"])
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(body.keys) == ["api_key", "event", "distinct_id", "properties"])
        #expect(body["api_key"] as? String == "phc_test")
        #expect(body["event"] as? String == "survey sent")
        #expect(body["distinct_id"] as? String == "0190-install")
        let props = try #require(body["properties"] as? [String: Any])
        let expectedKeys = Set(survey.sentProperties(answers).keys).union(target.appProperties.keys)
        #expect(Set(props.keys) == expectedKeys)
        #expect(props["$survey_response_q1"] as? String == "9")
        #expect(props["$survey_response_q3"] as? String == "Drops")
        #expect(props["$survey_response_q5"] as? String == "provided")
        #expect(props["$app_namespace"] as? String == "com.audiout.Audiout")
        #expect(props["internal"] as? Bool == true)
        #expect(!String(decoding: data, as: UTF8.self).contains("me@example"))
    }

    /// Red if `recordFailure` stops bucketing by day or pruning past 90 days,
    /// or the failure rule stops summing only the last `days` days.
    @Test func failureBucketsCountAndPrune() {
        let settings = AppSettings(defaults: isolation.makeDefaults())
        let survey = RemoteSurveyFixture.nps
        let old = Self.now.addingTimeInterval(-100 * Self.day)
        RemoteSurvey.recordFailure(settings: settings, now: old)
        RemoteSurvey.recordFailure(settings: settings, now: Self.now.addingTimeInterval(-40 * Self.day))
        var context = Self.passing()
        context.failureDays = settings.surveyFailureDays
        #expect(!survey.isEligible(context))
        RemoteSurvey.recordFailure(settings: settings, now: Self.now)
        RemoteSurvey.recordFailure(settings: settings, now: Self.now)
        #expect(settings.surveyFailureDays[DailyActiveLatch.day(of: Self.now, calendar: .current)] == 2)
        #expect(settings.surveyFailureDays[DailyActiveLatch.day(of: old, calendar: .current)] == nil)
        #expect(settings.surveyFailureDays.count == 2)
        context.failureDays = settings.surveyFailureDays
        #expect(survey.isEligible(context))
    }

    private static let unruled = RemoteSurvey.parseAll(
        RemoteSurveyFixture.payload([RemoteSurveyFixture.json(rules: [:])]), now: now)[0]

    /// Red if the fetcher stops fetching or inviting with usage statistics
    /// off, offers its survey while the expired-trial survey is owed and its
    /// invite can go up, holds it back while that invite cannot, or builds the
    /// eligibility context (it reads `now`) with no survey fetched.
    @Test func fetcherYieldsToExpiredTrialNotConsent() {
        var count = 0
        var nowReads = 0
        func fetcher(_ settings: AppSettings, trialInviteUp: @escaping () -> Bool = { true },
                     surveys: [RemoteSurvey] = [Self.unruled]) -> RemoteSurvey.Fetcher {
            RemoteSurvey.Fetcher(settings: settings, appVersion: "1.4.0", now: { nowReads += 1; return Self.now },
                                 expiredTrialInviteAvailable: trialInviteUp) { completion in
                count += 1
                completion(surveys)
            }
        }
        let settings = AppSettings(defaults: isolation.makeDefaults(), licenseServerURL: Self.server)
        let empty = fetcher(settings, surveys: [])
        empty.refresh(analyticsAvailable: true)
        let readsBefore = nowReads
        #expect(empty.invite == nil)
        #expect(nowReads == readsBefore)
        count = 0
        let plain = fetcher(settings)
        plain.refresh(analyticsAvailable: true)
        #expect(plain.invite == Self.unruled)
        settings.telemetryAsked = true
        #expect(!settings.telemetryEnabled)
        #expect(plain.invite == Self.unruled)
        let noConsent = fetcher(settings)
        noConsent.refresh(analyticsAvailable: true)
        #expect(count == 2)
        #expect(noConsent.invite == Self.unruled)

        let owed = AppSettings(defaults: isolation.makeDefaults(), licenseServerURL: Self.server)
        TrialClock.start(settings: owed, now: Date().addingTimeInterval(-30 * Self.day))
        owed.trialEndedStreamingDays = 2
        let yielding = fetcher(owed)
        yielding.refresh(analyticsAvailable: true)
        #expect(yielding.invite == nil)
        let noTrialInvite = fetcher(owed, trialInviteUp: { false })
        noTrialInvite.refresh(analyticsAvailable: true)
        #expect(noTrialInvite.invite == Self.unruled)
        owed.expiredTrialSurveyDone = true
        #expect(yielding.invite == Self.unruled)
    }

    /// Red if a failed fetch leaves the in-flight flag set, the fetcher retries
    /// inside an hour of a failure or not at the hour, or refetches inside 24
    /// hours of a success or never after.
    @Test func fetcherRefetchesAfterADay() {
        let settings = AppSettings(defaults: isolation.makeDefaults())
        var clock = Self.now
        var count = 0
        let fetcher = RemoteSurvey.Fetcher(settings: settings, appVersion: "1.4.0", now: { clock }) { completion in
            count += 1
            completion(count == 1 ? nil : [Self.unruled])
        }
        fetcher.refresh(analyticsAvailable: true)
        #expect(count == 1)
        clock += 59 * 60
        fetcher.refresh(analyticsAvailable: true)
        #expect(count == 1)
        clock += 60
        fetcher.refresh(analyticsAvailable: true)
        #expect(count == 2)
        clock += 23 * 3600
        fetcher.refresh(analyticsAvailable: true)
        #expect(count == 2)
        clock += 2 * 3600
        fetcher.refresh(analyticsAvailable: true)
        #expect(count == 3)
    }
}
