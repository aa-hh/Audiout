// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 ahh and contributors.

import Foundation

/// A survey set up in PostHog as an "api" survey whose `appearance.widgetLabel`
/// holds `{"audiout": …}` as JSON text (version 1) saying who on a Mac is
/// asked. PostHog's survey tools drop unknown keys, and an "api" survey never
/// draws its widget label, so the settings ride in that string. The app fetches every survey,
/// decides eligibility locally (PostHog feature flags are never fetched), and
/// builds the `survey shown` / `survey sent` / `survey dismissed` properties in
/// the shapes posthog-ios sends. An email answer goes only to the licence
/// server; PostHog receives `provided` in its place.
public struct RemoteSurvey: Equatable, Sendable {

    public enum Licence: String, Equatable, Sendable {
        case trial
        case paid
        case unlicensed
    }

    public enum Kind: Equatable, Sendable {
        case rating(scale: Int, lower: String, upper: String)
        case singleChoice(choices: [String], shuffle: Bool)
        case multipleChoice(choices: [String], shuffle: Bool)
        case open
        /// An open question named in `email_questions`.
        case email
    }

    /// Where a branch leads: a question index, or the end of the survey.
    public enum Target: Equatable, Sendable {
        case question(Int)
        case end
    }

    /// PostHog's `branching` object on a question.
    public enum Branching: Equatable, Sendable {
        case next
        case end
        case question(Int)
        /// Keyed by single-choice index (`"0"`) or rating bucket (`"promoters"`).
        case responses([String: Target])
    }

    public struct Question: Equatable, Sendable {
        public let id: String
        public let text: String
        /// PostHog's per-question `description`.
        public let subline: String?
        public let kind: Kind
        public let optional: Bool
        public let branching: Branching
    }

    public enum Answer: Equatable, Sendable {
        case rating(Int)
        case choice(String)
        case choices([String])
        case text(String)
    }

    public struct Rules: Equatable, Sendable {
        public var minDaysSinceInstall: Int?
        public var minStreamingDays: Int?
        public var licence: [Licence]?
        public var minFailures: MinFailures?
        public var minAppVersion: String?
        public var samplePercent: Int?

        /// At least `count` connection failures in the last `days` local days.
        public struct MinFailures: Equatable, Sendable {
            public var count: Int
            public var days: Int
        }
    }

    public let id: String
    public let name: String
    public let currentIteration: Int?
    public let currentIterationStartDate: String?
    public let startDate: Date
    public let questions: [Question]
    /// The note text in the popover's invite.
    public let inviteText: String
    /// `appearance.thankYouMessageHeader`, if set.
    public let thanksTitle: String?
    /// `appearance.thankYouMessageDescription`, if set.
    public let thanksBody: String?
    /// SF Symbol name by choice text.
    public let symbols: [String: String]
    public let rules: Rules
    /// `conditions.seenSurveyWaitPeriodInDays`: days after another survey's
    /// invite before this one may be offered. 0 when unset.
    public let waitDays: Int

    /// One per survey round: a new iteration is offered again.
    public var key: String { "\(id)#\(currentIteration ?? 0)" }

    // MARK: - Parsing

    private static let ruleKeys: Set<String> = ["min_days_since_install", "min_streaming_days", "licence",
                                                "min_failures", "min_app_version", "sample_percent"]

    /// How many days of failure buckets `recordFailure` keeps, and so the
    /// longest `min_failures.days` a survey may ask for.
    static let maxFailureDays = 90

    /// Every usable Mac survey in a `GET /api/surveys/` body, oldest start
    /// first. A survey is usable when it is an "api" survey with
    /// `{"audiout": {"v": 1, …}}` as JSON text in `appearance.widgetLabel`, is not the expired-trial survey, has
    /// started and not ended, and holds nothing this app cannot draw or check.
    public static func parseAll(_ data: Data, now: Date) -> [RemoteSurvey] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let surveys = root["surveys"] as? [[String: Any]] else { return [] }
        return surveys.compactMap { parse($0, now: now) }
            .sorted { ($0.startDate, $0.id) < ($1.startDate, $1.id) }
    }

    private static func parse(_ survey: [String: Any], now: Date) -> RemoteSurvey? {
        guard survey["type"] as? String == "api",
              let id = survey["id"] as? String, id != ExpiredTrialSurvey.surveyID,
              let appearance = survey["appearance"] as? [String: Any],
              let audiout = audioutSettings(in: appearance),
              audiout["v"] as? Int == 1,
              let start = (survey["start_date"] as? String).flatMap(date(from:)), start <= now
        else { return nil }
        if let endText = survey["end_date"] as? String {
            guard let end = date(from: endText), end > now else { return nil }
        }
        guard let invite = audiout["invite"] as? String, !invite.isEmpty,
              let rules = parseRules(audiout["rules"]),
              let rawQuestions = survey["questions"] as? [[String: Any]], !rawQuestions.isEmpty
        else { return nil }

        var questions: [Question] = []
        for (index, raw) in rawQuestions.enumerated() {
            guard let question = parseQuestion(raw, index: index, count: rawQuestions.count) else { return nil }
            questions.append(question)
        }

        if let emailValue = audiout["email_questions"] {
            guard let indexes = emailValue as? [Int] else { return nil }
            for index in indexes {
                guard questions.indices.contains(index), questions[index].kind == .open else { return nil }
                let q = questions[index]
                questions[index] = Question(id: q.id, text: q.text, subline: q.subline, kind: .email,
                                            optional: q.optional, branching: q.branching)
            }
        }

        var symbols: [String: String] = [:]
        if let value = audiout["symbols"] {
            guard let map = value as? [String: String] else { return nil }
            symbols = map
        }

        var waitDays = 0
        if let conditions = survey["conditions"] as? [String: Any],
           let value = conditions["seenSurveyWaitPeriodInDays"], !(value is NSNull) {
            guard let days = value as? Int else { return nil }
            waitDays = days
        }

        return RemoteSurvey(id: id,
                            name: survey["name"] as? String ?? "",
                            currentIteration: survey["current_iteration"] as? Int,
                            currentIterationStartDate: survey["current_iteration_start_date"] as? String,
                            startDate: start,
                            questions: questions,
                            inviteText: invite,
                            thanksTitle: appearance["thankYouMessageHeader"] as? String,
                            thanksBody: appearance["thankYouMessageDescription"] as? String,
                            symbols: symbols,
                            rules: rules,
                            waitDays: waitDays)
    }

    /// The `audiout` object in `appearance.widgetLabel`'s JSON text; `nil` when
    /// the label is missing, not a string, not JSON, or has no `audiout` object.
    private static func audioutSettings(in appearance: [String: Any]) -> [String: Any]? {
        guard let text = appearance["widgetLabel"] as? String,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else { return nil }
        return object["audiout"] as? [String: Any]
    }

    /// `nil` for anything unknown or mistyped; an absent `rules` is no rules.
    private static func parseRules(_ value: Any?) -> Rules? {
        var rules = Rules()
        guard let value else { return rules }
        guard let raw = value as? [String: Any], Set(raw.keys).isSubset(of: ruleKeys) else { return nil }
        for (key, value) in raw {
            switch key {
            case "min_days_since_install":
                guard let n = value as? Int else { return nil }
                rules.minDaysSinceInstall = n
            case "min_streaming_days":
                guard let n = value as? Int else { return nil }
                rules.minStreamingDays = n
            case "licence":
                guard let names = value as? [String] else { return nil }
                let licences = names.compactMap(Licence.init(rawValue:))
                guard licences.count == names.count else { return nil }
                rules.licence = licences
            case "min_failures":
                guard let inner = value as? [String: Any], Set(inner.keys) == ["count", "days"],
                      let count = inner["count"] as? Int, count >= 1,
                      let days = inner["days"] as? Int, (1...maxFailureDays).contains(days) else { return nil }
                rules.minFailures = .init(count: count, days: days)
            case "min_app_version":
                guard let version = value as? String else { return nil }
                rules.minAppVersion = version
            default: // "sample_percent"
                guard let n = value as? Int else { return nil }
                rules.samplePercent = n
            }
        }
        return rules
    }

    private static func parseQuestion(_ raw: [String: Any], index: Int, count: Int) -> Question? {
        guard let id = raw["id"] as? String, let text = raw["question"] as? String,
              let type = raw["type"] as? String else { return nil }
        let kind: Kind
        switch type {
        case "rating":
            guard let scale = raw["scale"] as? Int, scale == 5 || scale == 10 else { return nil }
            kind = .rating(scale: scale, lower: raw["lowerBoundLabel"] as? String ?? "",
                           upper: raw["upperBoundLabel"] as? String ?? "")
        case "single_choice", "multiple_choice":
            guard let choices = raw["choices"] as? [String], !choices.isEmpty,
                  raw["hasOpenChoice"] as? Bool != true else { return nil }
            let shuffle = raw["shuffleOptions"] as? Bool ?? false
            kind = type == "single_choice" ? .singleChoice(choices: choices, shuffle: shuffle)
                                           : .multipleChoice(choices: choices, shuffle: shuffle)
        case "open":
            kind = .open
        default:
            return nil
        }
        guard let branching = parseBranching(raw["branching"], index: index, count: count) else { return nil }
        return Question(id: id, text: text, subline: raw["description"] as? String, kind: kind,
                        optional: raw["optional"] as? Bool ?? false, branching: branching)
    }

    /// `nil` for an unknown type or a target that does not move forward.
    private static func parseBranching(_ value: Any?, index: Int, count: Int) -> Branching? {
        guard let value, !(value is NSNull) else { return .next }
        guard let raw = value as? [String: Any], let type = raw["type"] as? String else { return nil }
        func target(_ value: Any) -> Target? {
            if value as? String == "end" { return .end }
            guard let n = value as? Int, n > index, n < count else { return nil }
            return .question(n)
        }
        switch type {
        case "next_question":
            return .next
        case "end":
            return .end
        case "specific_question":
            guard let n = raw["index"], case .question(let i)? = target(n) else { return nil }
            return .question(i)
        case "response_based":
            guard let values = raw["responseValues"] as? [String: Any] else { return nil }
            var out: [String: Target] = [:]
            for (key, value) in values {
                guard let t = target(value) else { return nil }
                out[key] = t
            }
            return .responses(out)
        default:
            return nil
        }
    }

    private static func date(from text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let d = plain.date(from: text) { return d }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }

    /// Fetches the project's surveys. Calls `completion` on the URL session's
    /// queue; the caller hops to main. A transport error or non-2xx gives `nil`.
    public static func fetch(host: String, token: String,
                             completion: @escaping @Sendable ([RemoteSurvey]?) -> Void) {
        guard var components = URLComponents(string: host.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/surveys/")
        else { completion(nil); return }
        components.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = components.url else { completion(nil); return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { data, response, error in
            guard error == nil, let data,
                  let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status)
            else { completion(nil); return }
            completion(parseAll(data, now: Date()))
        }.resume()
    }

    // MARK: - Who is asked

    /// The plain values eligibility is decided from.
    public struct Context {
        public var now: Date
        public var installDate: Date
        public var streamingDays: Int
        public var licence: Licence?
        public var failureDays: [String: Int]
        public var appVersion: String?
        public var installID: String
        public var handledKeys: [String]
        public var lastActivityAt: Date?
        public var lastActivityKey: String?
    }

    /// Reads the context from settings. The install date is the earlier of the
    /// trial start and the first time this ran, which it stamps when unset.
    public static func context(settings: AppSettings, appVersion: String?, now: Date = Date()) -> Context {
        if settings.surveyInstallSeenAt == nil { settings.surveyInstallSeenAt = now }
        let seen = settings.surveyInstallSeenAt ?? now
        let installDate = settings.trialStartedAt.map { min($0, seen) } ?? seen
        let licence: Licence?
        if LicenseGate.limitsToOneSpeaker(settings: settings) {
            licence = .unlicensed
        } else if case .active = TrialClock.state(settings: settings, now: now) {
            licence = .trial
        } else if settings.licenseStatus == .active, !TrialClock.holdsKey(settings: settings, now: now) {
            licence = .paid
        } else {
            licence = nil
        }
        return Context(now: now, installDate: installDate, streamingDays: settings.surveyStreamingDays,
                       licence: licence, failureDays: settings.surveyFailureDays, appVersion: appVersion,
                       installID: settings.installID, handledKeys: settings.surveyHandledKeys,
                       lastActivityAt: settings.surveyLastActivityAt,
                       lastActivityKey: settings.surveyLastActivityKey)
    }

    private static let day: TimeInterval = 86_400

    /// Whether this install is asked: not yet handled, every present rule
    /// passes, and another survey's invite is not too recent.
    public func isEligible(_ context: Context) -> Bool {
        guard !context.handledKeys.contains(key) else { return false }
        if let n = rules.minDaysSinceInstall,
           Int(context.now.timeIntervalSince(context.installDate) / Self.day) < n { return false }
        if let n = rules.minStreamingDays, context.streamingDays < n { return false }
        if let allowed = rules.licence {
            guard let licence = context.licence, allowed.contains(licence) else { return false }
        }
        if let failures = rules.minFailures {
            let calendar = Calendar.current
            let total = (0..<max(failures.days, 0)).reduce(0) { sum, back in
                guard let date = calendar.date(byAdding: .day, value: -back, to: context.now) else { return sum }
                return sum + (context.failureDays[DailyActiveLatch.day(of: date, calendar: calendar)] ?? 0)
            }
            if total < failures.count { return false }
        }
        if let minimum = rules.minAppVersion {
            guard let version = context.appVersion,
                  version.compare(minimum, options: .numeric) != .orderedAscending else { return false }
        }
        if let percent = rules.samplePercent,
           Self.fnv1a("\(context.installID):\(id)") % 100 >= UInt64(max(percent, 0)) { return false }
        if let last = context.lastActivityAt, context.lastActivityKey != key,
           context.now.timeIntervalSince(last) < Double(waitDays) * Self.day { return false }
        return true
    }

    /// FNV-1a, 64-bit, over the UTF-8 bytes.
    static func fnv1a(_ text: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }

    // MARK: - Branching

    /// The question after `index`, by PostHog's branching rules; `nil` ends
    /// the survey.
    public func nextIndex(after index: Int, answer: Answer?) -> Int? {
        let following = index + 1 < questions.count ? index + 1 : nil
        let question = questions[index]
        func resolve(_ target: Target) -> Int? {
            if case .question(let n) = target { return n }
            return nil
        }
        switch question.branching {
        case .next: return following
        case .end: return nil
        case .question(let n): return n
        case .responses(let values):
            guard let answer, let bucket = Self.responseKey(question.kind, answer),
                  let target = values[bucket] else { return following }
            return resolve(target)
        }
    }

    /// The `responseValues` key an answer falls under.
    private static func responseKey(_ kind: Kind, _ answer: Answer) -> String? {
        switch (kind, answer) {
        case (.singleChoice(let choices, _), .choice(let picked)):
            return choices.firstIndex(of: picked).map { "\($0)" }
        case (.rating(5, _, _), .rating(let n)):
            return n <= 2 ? "negative" : n == 3 ? "neutral" : "positive"
        case (.rating(10, _, _), .rating(let n)):
            return n <= 6 ? "detractors" : n <= 8 ? "passives" : "promoters"
        default:
            return nil
        }
    }

    // MARK: - Event properties

    /// Properties for `survey shown`.
    public func shownProperties() -> [String: any Sendable] {
        baseProperties()
    }

    /// Properties for `survey sent`.
    public func sentProperties(_ answers: [Int: Answer]) -> [String: any Sendable] {
        answerProperties(answers)
    }

    /// Properties for `survey dismissed`, including a partly answered one.
    public func dismissedProperties(_ answers: [Int: Answer]) -> [String: any Sendable] {
        var props = answerProperties(answers)
        props["$survey_partially_completed"] = !responses(answers).isEmpty
        return props
    }

    private func baseProperties() -> [String: any Sendable] {
        var props: [String: any Sendable] = ["$survey_name": name, "$survey_id": id]
        if let currentIteration { props["$survey_iteration"] = currentIteration }
        if let currentIterationStartDate { props["$survey_iteration_start_date"] = currentIterationStartDate }
        return props
    }

    /// Each answered question's response, by index. An email question sends
    /// only `provided`, and only for a plausible address.
    private func responses(_ answers: [Int: Answer]) -> [Int: any Sendable] {
        var out: [Int: any Sendable] = [:]
        for (index, answer) in answers where questions.indices.contains(index) {
            switch (questions[index].kind, answer) {
            case (.email, .text(let text)):
                if Self.isPlausibleEmail(text) { out[index] = "provided" }
            case (.email, _):
                break
            case (_, .rating(let n)):
                out[index] = "\(n)"
            case (_, .choice(let choice)):
                out[index] = choice
            case (_, .choices(let choices)):
                if !choices.isEmpty { out[index] = choices }
            case (_, .text(let text)):
                if !text.isEmpty { out[index] = text }
            }
        }
        return out
    }

    private func answerProperties(_ answers: [Int: Answer]) -> [String: any Sendable] {
        var props = baseProperties()
        let responses = responses(answers)
        var questionList: [[String: any Sendable]] = []
        for (index, question) in questions.enumerated() {
            var entry: [String: any Sendable] = ["id": question.id, "question": question.text]
            if let response = responses[index] {
                entry["response"] = response
                props["$survey_response_\(question.id)"] = response
            }
            questionList.append(entry)
        }
        props["$survey_questions"] = questionList
        return props
    }

    // MARK: - Email

    /// The trimmed address typed into an email question, if plausible.
    public func email(in answers: [Int: Answer]) -> String? {
        for (index, question) in questions.enumerated() where question.kind == .email {
            if case .text(let text)? = answers[index], Self.isPlausibleEmail(text) {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    /// Trimmed, at most 254 characters, no whitespace, exactly one `@`, a
    /// non-empty local part, and a domain with a dot and no empty label.
    public static func isPlausibleEmail(_ text: String) -> Bool {
        let address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.count <= 254,
              address.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains(".") else { return false }
        return parts[1].split(separator: ".", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty }
    }

    /// The status code, or `nil` on a transport error.
    public typealias Send = (URLRequest, @escaping (Int?) -> Void) -> Void

    /// The licence server request for an email answer: the address and where
    /// it came from, nothing else.
    public static func subscribeRequest(email: String, server: URL) -> URLRequest {
        var request = URLRequest(url: server.appending(path: "v1/updates/subscribe"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["email": email, "source": "mac_survey"])
        request.timeoutInterval = 15
        return request
    }

    /// Posts the address, and once more at once only after a transport error
    /// or a 5xx. A 202, 400 or 429 is final.
    public static func subscribe(email: String, server: URL, send: @escaping Send = defaultSend) {
        postWithOneRetry(subscribeRequest(email: email, server: server), send: send)
    }

    /// Sends `request`, and once more at once only after a transport error or a 5xx.
    public static func postWithOneRetry(_ request: URLRequest, send: @escaping Send = defaultSend) {
        send(request) { status in
            guard status.map({ (500..<600).contains($0) }) ?? true else { return }
            send(request) { _ in }
        }
    }

    /// Where `survey sent` goes when usage statistics are off and the PostHog
    /// SDK, opted out, drops every event. `distinctID` is the id the SDK sends
    /// this install's events under; `appProperties` the app-identifying
    /// properties the SDK would stamp (`$app_namespace`, `$app_version`,
    /// `internal`, …). Owner's call, 2026-12-14.
    public struct DirectTarget {
        public var host: URL
        public var token: String
        public var distinctID: String
        public var appProperties: [String: any Sendable]

        public init(host: URL, token: String, distinctID: String, appProperties: [String: any Sendable]) {
            self.host = host
            self.token = token
            self.distinctID = distinctID
            self.appProperties = appProperties
        }
    }

    /// `survey sent` as one PostHog `/capture/` request: the project token, the
    /// install's distinct id, and the survey's answer properties over the
    /// app-identifying ones. Nothing else.
    public func directSentRequest(_ answers: [Int: Answer], target: DirectTarget) -> URLRequest {
        var properties = target.appProperties
        properties.merge(sentProperties(answers)) { _, survey in survey }
        let body: [String: Any] = ["api_key": target.token, "event": "survey sent",
                                   "distinct_id": target.distinctID, "properties": properties]
        var request = URLRequest(url: target.host.appending(path: "capture/"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 15
        return request
    }

    public static func defaultSend(_ request: URLRequest, _ completion: @escaping (Int?) -> Void) {
        URLSession.shared.dataTask(with: request) { _, response, error in
            completion(error == nil ? (response as? HTTPURLResponse)?.statusCode : nil)
        }.resume()
    }

    // MARK: - Counters

    /// One more local day audio reached a speaker.
    public static func recordStreamingDay(settings: AppSettings) {
        settings.surveyStreamingDays += 1
    }

    /// One more speaker connection failure today; buckets older than 90 days go.
    public static func recordFailure(settings: AppSettings, now: Date = Date(), calendar: Calendar = .current) {
        var days = settings.surveyFailureDays
        days[DailyActiveLatch.day(of: now, calendar: calendar), default: 0] += 1
        if let cutoff = calendar.date(byAdding: .day, value: -maxFailureDays, to: now) {
            let oldest = DailyActiveLatch.day(of: cutoff, calendar: calendar)
            days = days.filter { $0.key >= oldest }
        }
        settings.surveyFailureDays = days
    }

    /// A survey invite was shown or spent; starts the other surveys' wait.
    public static func recordActivity(key: String, settings: AppSettings, now: Date = Date()) {
        settings.surveyLastActivityAt = now
        settings.surveyLastActivityKey = key
    }

    /// Never offer this survey round again.
    public static func markHandled(key: String, settings: AppSettings) {
        guard !settings.surveyHandledKeys.contains(key) else { return }
        settings.surveyHandledKeys.append(key)
    }

    /// Counts one close with the invite up and nothing clicked. Returns
    /// whether this was the last allowed one.
    public static func recordUnansweredLook(key: String, settings: AppSettings) -> Bool {
        var looks = settings.surveyUnansweredLooks
        looks[key, default: 0] += 1
        settings.surveyUnansweredLooks = looks
        return looks[key, default: 0] >= ExpiredTrialSurvey.maxUnansweredLooks
    }
}

extension RemoteSurvey {
    /// Fetches the survey list once per launch, then again 24 hours after a
    /// successful fetch or 1 hour after a failed one, and picks the invite.
    /// Main thread only.
    public final class Fetcher {
        /// The network call. The caller must deliver `completion` on the main thread.
        public typealias Fetch = (_ completion: @escaping ([RemoteSurvey]?) -> Void) -> Void

        private let settings: AppSettings
        private let appVersion: String?
        private let now: () -> Date
        private let fetch: Fetch
        private let expiredTrialInviteAvailable: () -> Bool

        public private(set) var surveys: [RemoteSurvey] = []
        private var inFlight = false
        private var lastSuccess: Date?
        private var lastFailure: Date?

        /// Wait after a successful fetch before the next one.
        static let successWait: TimeInterval = 86_400
        /// Wait after a failed fetch before the next one; `refresh` runs on
        /// every backend event, so without it a failure retries at once.
        static let failureWait: TimeInterval = 3_600

        /// `expiredTrialInviteAvailable` says whether the expired-trial
        /// survey's invite can go up now; remote surveys wait only while it can.
        public init(settings: AppSettings, appVersion: String?, now: @escaping () -> Date = Date.init,
                    expiredTrialInviteAvailable: @escaping () -> Bool = { true },
                    fetch: @escaping Fetch) {
            self.settings = settings
            self.appVersion = appVersion
            self.now = now
            self.expiredTrialInviteAvailable = expiredTrialInviteAvailable
            self.fetch = fetch
        }

        /// Fetch when PostHog's host and token are set up, whatever the
        /// usage-statistics setting (owner's call, 2026-12-14), unless a fetch
        /// is running, one succeeded in the last 24 hours, or one failed in
        /// the last hour.
        public func refresh(analyticsAvailable: Bool) {
            guard analyticsAvailable, !inFlight else { return }
            if let lastSuccess, now().timeIntervalSince(lastSuccess) < Self.successWait { return }
            if let lastFailure, now().timeIntervalSince(lastFailure) < Self.failureWait { return }
            inFlight = true
            fetch { [weak self] surveys in
                guard let self else { return }
                self.inFlight = false
                guard let surveys else {
                    self.lastFailure = self.now()
                    return
                }
                self.surveys = surveys
                self.lastSuccess = self.now()
                self.lastFailure = nil
            }
        }

        /// The first eligible survey, whatever the usage-statistics setting;
        /// `nil` with no unhandled survey fetched, or while the expired-trial
        /// survey is owed and its invite can go up. Builds the context (a keychain read on a paid
        /// install) only when a survey could be offered.
        public var invite: RemoteSurvey? {
            let handled = settings.surveyHandledKeys
            guard surveys.contains(where: { !handled.contains($0.key) }) else { return nil }
            guard !(ExpiredTrialSurvey.isOwed(settings: settings, consent: settings.telemetryEnabled)
                    && expiredTrialInviteAvailable())
            else { return nil }
            let context = RemoteSurvey.context(settings: settings, appVersion: appVersion, now: now())
            return surveys.first { $0.isEligible(context) }
        }
    }
}
