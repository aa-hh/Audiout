import AudioutCore
import Foundation

/// Pure decision logic for the menu-bar status item. AppKit-free by design (no
/// `NSImage`/`NSColor`/`NSStatusItem`) so it is unit-testable without a real
/// status bar. `StatusItemIcon.make` (same target) turns a ``State`` into the
/// `NSImage`, always a template image, and `AudioutApp.StatusItemController`
/// is the only caller of either.
///
/// Five states, first match wins:
/// - **failure** — a speaker the user asked for is `.failed`. A broken speaker
///   must never look like a paused one, so failure outranks everything and
///   carries whether anything else is still streaming. "The user asked for
///   this speaker" means Main Out membership (`GroupController.isMainOutMember`),
///   never `Device.isSelected`: the backend clears `isSelected` in the same
///   update that fails a speaker, while membership lasts until the user
///   deselects it. Deselecting a broken speaker clears the failure look.
/// - **needsPassword** — a Main Out member is `.awaitingPassword`. It needs the
///   user just as a failure does, so it ranks next and is drawn the same way.
/// - **streaming** — ANY audio is currently leaving the Mac by ANY mechanism
///   (``isStreaming(devices:liveRoutedAppNames:)``): a `.connected` device, or
///   a per-app route with a live stream (`BackendEvent.routedApps`'s confirmed
///   map; see `PopoverController.applyRoutedApps` for why that is the live
///   signal rather than routing intent).
/// - **connecting** — nothing streams and a Main Out member is `.connecting`
///   or `.reconnecting`. A speaker connecting while others stream leaves the
///   streaming look alone.
/// - **idle** — everything else.
///
/// Mute is not a state: it is a flag; the drawn icon then slides its rings
/// away, moves the speaker to the middle and draws a slash through it. Volume is the Main Out master as the integer percent the panel
/// shows (`GroupController.mainOutMasterVolume`), mapped to lit rings by
/// ``ringLevel(percent:)``.
public enum MenuBarStatus {

    /// What the menu-bar icon is saying right now; see the type doc for each rule.
    public enum State: Equatable {
        case idle
        case connecting
        case streaming
        case failure(whileStreaming: Bool)
        case needsPassword(whileStreaming: Bool)
    }

    /// Everything the status button shows for one moment: the icon's state,
    /// the tooltip and the VoiceOver value.
    public struct Presentation: Equatable {
        public let state: State
        public let toolTip: String
        public let accessibilityValue: String
    }

    /// The five-state decision. `isMainOutMember` answers whether a device id
    /// is in Main Out; `Device.isSelected` is never read (see the type doc).
    public static func state(
        devices: [Device],
        liveRoutedAppNames: [String: [String]],
        isMainOutMember: (String) -> Bool
    ) -> State {
        let members = devices.filter { isMainOutMember($0.id) }
        let streaming = isStreaming(devices: devices, liveRoutedAppNames: liveRoutedAppNames)
        if members.contains(where: { isFailed($0.connectionState) }) {
            return .failure(whileStreaming: streaming)
        }
        if members.contains(where: { $0.connectionState == .awaitingPassword }) {
            return .needsPassword(whileStreaming: streaming)
        }
        if streaming { return .streaming }
        if members.contains(where: { isConnecting($0.connectionState) }) {
            return .connecting
        }
        return .idle
    }

    /// `true` iff at least one device is actually `.connected` (the main
    /// Audio Out / Main Out signal) or at least one entry in
    /// `liveRoutedAppNames` is non-empty (the per-app redirect signal).
    /// `liveRoutedAppNames` is keyed by device id, mirroring
    /// `BackendEvent.routedApps(deviceID:appNames:)` / `PopoverController`'s
    /// own `liveRoutedAppNames` map — an empty `appNames` for a device means
    /// nothing is confirmed streaming there, so entries with an empty array
    /// (if any survive into the caller's map) don't count.
    public static func isStreaming(
        devices: [Device],
        liveRoutedAppNames: [String: [String]]
    ) -> Bool {
        if devices.contains(where: { $0.connectionState == .connected }) {
            return true
        }
        return liveRoutedAppNames.values.contains { !$0.isEmpty }
    }

    /// How many rings are lit for a Main Out percent: none at 0, the inner
    /// ring for 1-32, two for 33-65, all three from 66.
    public static func ringLevel(percent: Int) -> Int {
        switch percent {
        case ..<1: return 0
        case 1...32: return 1
        case 33...65: return 2
        default: return 3
        }
    }

    /// One sweep of the connecting pulse, inner ring to outer ring, in seconds.
    public static let connectingPulsePeriod: TimeInterval = 1.8

    /// How strongly a ring is lit by the connecting pulse, 0 to 1, `elapsed`
    /// seconds after the pulse began. Ring `ring` (0 inner, 1 middle, 2 outer)
    /// peaks at `ring × 0.6` s in each sweep; its bump is a raised cosine
    /// 1.2 s wide, so at any moment the three rings add up to 1.
    public static func connectingPulse(ring: Int, elapsed: TimeInterval) -> Double {
        let period = connectingPulsePeriod
        let sincePeak = (elapsed - Double(ring) * 0.6).truncatingRemainder(dividingBy: period)
        let wrapped = sincePeak < 0 ? sincePeak + period : sincePeak
        let distance = min(wrapped, period - wrapped)
        return distance < 0.6 ? 0.5 * (1 + cos(2 * .pi * distance / 1.2)) : 0
    }

    /// How far each changeable part of the drawn icon is turned on, each 0 to
    /// 1: the three rings (inner first), the speaker's fill (0 outline, 1
    /// solid), the mute slash through the speaker, and how far a mute has
    /// moved things (0 in place; 1 the rings gone and the speaker centred). `resting` is where a state settles;
    /// `between` is the fade from one to another, so a volume step, playback
    /// starting or a mute never snaps.
    public struct IconBlend: Equatable, Sendable {
        public var rings: [Double]
        public var solidity: Double
        public var slash: Double
        public var ringsAway: Double

        public init(rings: [Double], solidity: Double, slash: Double, ringsAway: Double = 0) {
            self.rings = rings
            self.solidity = solidity
            self.slash = slash
            self.ringsAway = ringsAway
        }

        /// Where `state` settles. Rings stay dark when idle; the connecting
        /// pulse draws over them, so they rest dark there too. A mute slides
        /// the rings away and slashes the speaker, as macOS's own mute icon
        /// does; the rings keep their volume so an unmute brings them back lit.
        /// Under a failure's "!" a mute only dims the rings.
        public static func resting(state: State, percent: Int, isMuted: Bool) -> IconBlend {
            var solid = false, rings = true, slash = isMuted
            switch state {
            case .streaming: solid = true
            case .failure(let whileStreaming), .needsPassword(let whileStreaming):
                // The "!" alone draws no rings; keeping them dark underneath
                // stops them flashing lit when the failure clears.
                solid = whileStreaming
                rings = whileStreaming
                slash = false
            case .idle, .connecting: rings = false
            }
            let lit = rings && (slash || !isMuted) ? ringLevel(percent: percent) : 0
            return IconBlend(rings: (0..<3).map { $0 < lit ? 1 : 0 },
                             solidity: solid ? 1 : 0, slash: slash ? 1 : 0,
                             ringsAway: slash ? 1 : 0)
        }

        static let ringLightDuration: TimeInterval = 0.18
        static let ringDimDuration: TimeInterval = 0.12
        static let ringStagger: TimeInterval = 0.06
        static let fillDuration: TimeInterval = 0.24
        static let drainDuration: TimeInterval = 0.16
        static let ringsWaitForFill: TimeInterval = 0.12
        static let slashInDuration: TimeInterval = 0.15
        static let slashOutDuration: TimeInterval = 0.1
        static let ringsSlideDuration: TimeInterval = 0.2
        static let slashWaitsForRings: TimeInterval = 0.12

        /// When each part starts and how long it takes, going from `from` to
        /// `to`. Rings lighting go outward, rings dimming go inward, 0.06 s
        /// apart, like sound leaving the speaker and dying back into it; when
        /// the speaker is filling, the rings wait the first 0.12 s of its fill.
        /// A part already part-way (a fade restarted mid-run) carries on at
        /// once rather than waiting its turn. Reduce Motion keeps the fades but
        /// drops the stagger, and the speaker's fill, the mute slash and the
        /// rings' slide, which all move, switch at once.
        private static func timings(from: IconBlend, to: IconBlend,
                                    reduceMotion: Bool) -> [(delay: TimeInterval, length: TimeInterval)] {
            let lighting = (0..<3).filter { to.rings[$0] > from.rings[$0] }
            let dimming = (0..<3).filter { to.rings[$0] < from.rings[$0] }.reversed()
            let lead = !reduceMotion && to.solidity > from.solidity ? ringsWaitForFill : 0
            var out = Array(repeating: (delay: 0.0, length: 0.0), count: 6)
            func stagger(_ rings: [Int], wait: TimeInterval, length: TimeInterval) {
                var order = 0
                for ring in rings {
                    if from.rings[ring] > 0 && from.rings[ring] < 1 {
                        out[ring] = (0, length)
                    } else {
                        out[ring] = (wait + (reduceMotion ? 0 : Double(order) * ringStagger), length)
                        order += 1
                    }
                }
            }
            stagger(lighting, wait: lead, length: ringLightDuration)
            stagger(Array(dimming), wait: 0, length: ringDimDuration)
            out[3] = (0, reduceMotion ? 0 : to.solidity > from.solidity ? fillDuration : drainDuration)
            // A mute: the rings slide away, then the slash draws. An unmute:
            // the slash withdraws, then the rings slide back.
            let muting = to.ringsAway > from.ringsAway
            out[4] = reduceMotion ? (0, 0)
                : to.slash > from.slash ? (slashWaitsForRings, slashInDuration) : (0, slashOutDuration)
            out[5] = reduceMotion ? (0, 0)
                : muting ? (0, ringsSlideDuration) : (slashOutDuration, ringsSlideDuration)
            return out
        }

        /// The blend `elapsed` seconds into the fade from `from` to `to`. Each
        /// part eases out (fast start, gentle landing) and never overshoots;
        /// the speaker's fill eases more gently, so its rise stays visible, and
        /// the mute's slide eases in and out, as the speaker travels to the
        /// middle and back.
        public static func between(_ from: IconBlend, _ to: IconBlend, elapsed: TimeInterval,
                                   reduceMotion: Bool) -> IconBlend {
            let timing = timings(from: from, to: to, reduceMotion: reduceMotion)
            func part(_ index: Int, _ start: Double, _ end: Double) -> Double {
                guard start != end else { return end }
                let (delay, length) = timing[index]
                let t = length == 0 ? 1 : min(max((elapsed - delay) / length, 0), 1)
                let eased = index == 5
                    ? (t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2)
                    : 1 - pow(1 - t, index == 3 ? 2 : 3)
                return start + (end - start) * eased
            }
            return IconBlend(rings: (0..<3).map { part($0, from.rings[$0], to.rings[$0]) },
                             solidity: part(3, from.solidity, to.solidity),
                             slash: part(4, from.slash, to.slash),
                             ringsAway: part(5, from.ringsAway, to.ringsAway))
        }

        /// How long the fade from `from` to `to` runs.
        public static func duration(from: IconBlend, to: IconBlend,
                                    reduceMotion: Bool) -> TimeInterval {
            let starts = from.rings + [from.solidity, from.slash, from.ringsAway]
            let ends = to.rings + [to.solidity, to.slash, to.ringsAway]
            return zip(timings(from: from, to: to, reduceMotion: reduceMotion), zip(starts, ends))
                .filter { $1.0 != $1.1 }
                .map { $0.0.delay + $0.0.length }
                .max() ?? 0
        }
    }

    /// The icon's fade between resting looks: what it shows now, where the
    /// running fade began and where it is heading. It owns no timer; the
    /// caller ticks it with its own clock while `isFading`.
    public struct IconFader: Equatable, Sendable {
        public private(set) var shown: IconBlend
        public private(set) var isFading = false
        private var from: IconBlend
        private var target: IconBlend
        private var startedAt: TimeInterval?

        public init(resting: IconBlend) {
            shown = resting
            from = resting
            target = resting
        }

        /// Heads for the look of `toState`. Leaving an unmuted connecting
        /// state, the rings start from `pulseShowing`, the frame the pulse was
        /// drawing over them, so leaving connecting never snaps, and a fade
        /// still running continues from those rings rather than from where it
        /// began. A change mid-fade starts over from what is showing, so a
        /// quick run of changes never jumps. `animated` false snaps (the
        /// Speaker style has nothing to fade). Returns whether a fade runs.
        @discardableResult
        public mutating func change(fromState: State, fromMuted: Bool,
                                    toState: State, percent: Int, isMuted: Bool,
                                    pulseShowing: [Double], animated: Bool) -> Bool {
            let wasPulsing = fromState == .connecting && !fromMuted
            let stillPulsing = toState == .connecting && !isMuted
            if wasPulsing && !stillPulsing {
                shown.rings = pulseShowing
                if isFading {
                    from = shown
                    startedAt = nil
                }
            }
            let next = IconBlend.resting(state: toState, percent: percent, isMuted: isMuted)
            // Same target, but rings just restarted from the pulse: fade them
            // home too, or they would freeze part-lit.
            guard next != target || (!isFading && shown != next) else { return isFading }
            from = shown
            target = next
            startedAt = nil
            guard animated else {
                shown = next
                isFading = false
                return false
            }
            isFading = true
            return true
        }

        /// Moves the fade to clock time `now`; the first tick starts it.
        /// Returns whether it is still running.
        @discardableResult
        public mutating func tick(now: TimeInterval, reduceMotion: Bool) -> Bool {
            guard isFading else { return false }
            let start = startedAt ?? now
            startedAt = start
            let elapsed = now - start
            if elapsed >= IconBlend.duration(from: from, to: target, reduceMotion: reduceMotion) {
                shown = target
                isFading = false
                startedAt = nil
            } else {
                shown = IconBlend.between(from, target, elapsed: elapsed, reduceMotion: reduceMotion)
            }
            return isFading
        }
    }

    /// How far the connecting pulse has taken over the rings `elapsed`
    /// seconds after it began: it eases in (cubic) over its first 0.3 s from
    /// whatever the rings showed. Reduce Motion holds the pulse's first frame,
    /// which then shows at once.
    public static func connectingPulseWeight(elapsed: TimeInterval, reduceMotion: Bool) -> Double {
        if reduceMotion { return 1 }
        let t = min(max(elapsed / 0.3, 0), 1)
        return 1 - pow(1 - t, 3)
    }

    /// The rings drawn while connecting: `rings` moved toward the pulse's
    /// frame at `elapsed` by `weight` (0 shows only `rings`, 1 only the pulse).
    public static func connectingRings(_ rings: [Double], elapsed: TimeInterval,
                                       weight: Double) -> [Double] {
        rings.indices.map { ring in
            rings[ring] + (connectingPulse(ring: ring, elapsed: elapsed) - rings[ring]) * weight
        }
    }

    /// Whether the icon should run the connecting pulse: only the Audiout
    /// style, only while connecting, never under mute or Reduce Motion.
    public static func animatesConnectingPulse(state: State, style: MenuBarIconStyle,
                                               isMuted: Bool, reduceMotion: Bool) -> Bool {
        state == .connecting && style == .audiout && !isMuted && !reduceMotion
    }

    /// The stock SF Symbol for a state, used by the Speaker icon style.
    public static func symbolName(for state: State) -> String {
        switch state {
        case .idle, .connecting: return "speaker.wave.3"
        case .streaming: return "speaker.wave.3.fill"
        case .failure, .needsPassword: return "speaker.badge.exclamationmark"
        }
    }

    /// The state, tooltip and VoiceOver value for the status button.
    public static func presentation(
        devices: [Device],
        liveRoutedAppNames: [String: [String]],
        isMainOutMember: (String) -> Bool,
        masterVolumePercent: Int,
        isMuted: Bool
    ) -> Presentation {
        let state = Self.state(devices: devices,
                               liveRoutedAppNames: liveRoutedAppNames,
                               isMainOutMember: isMainOutMember)
        let members = devices.filter { isMainOutMember($0.id) }
        func names(_ devices: [Device]) -> [String] { devices.map(\.name) }

        let spokenLevel = isMuted ? "muted" : "\(masterVolumePercent)%"
        let shownLevel = isMuted ? "muted (\(masterVolumePercent)%)" : "\(masterVolumePercent)%"
        let failedNames = names(members.filter { isFailed($0.connectionState) })
        let passwordNames = names(members.filter { $0.connectionState == .awaitingPassword })
        let connectingNames = names(members.filter { isConnecting($0.connectionState) })
        let streamingNames = names(devices.filter { $0.connectionState == .connected })
        let mainOutStreamingNames = names(members.filter { $0.connectionState == .connected })

        // "Den is streaming" / "Den and Kitchen are streaming", or nothing.
        func streamingSentence() -> String {
            guard !streamingNames.isEmpty else { return "" }
            let verb = streamingNames.count == 1 ? "is" : "are"
            return ". \(nameList(streamingNames)) \(verb) streaming"
        }
        func passwordClause() -> String {
            "\(nameList(passwordNames)) \(passwordNames.count == 1 ? "needs" : "need") a password"
        }

        let toolTip: String
        let spoken: String
        switch state {
        case .idle:
            spoken = spokenLevel
            toolTip = "Audiout: \(shownLevel), not streaming"
        case .connecting:
            spoken = "\(spokenLevel), connecting"
            toolTip = "Audiout: connecting to \(nameList(connectingNames))"
        case .streaming:
            spoken = "\(spokenLevel), streaming"
            if !mainOutStreamingNames.isEmpty {
                toolTip = "Audiout: \(shownLevel), streaming to \(nameList(mainOutStreamingNames))"
            } else {
                let namesByID = Dictionary(devices.map { ($0.id, $0.name) },
                                           uniquingKeysWith: { first, _ in first })
                let clauses = liveRoutedAppNames
                    .compactMap { id, apps -> (device: String, apps: [String])? in
                        guard !apps.isEmpty, let name = namesByID[id] else { return nil }
                        return (name, apps)
                    }
                    .sorted { $0.device.localizedStandardCompare($1.device) == .orderedAscending }
                    .map { "\(nameList($0.apps)) to \($0.device)" }
                toolTip = clauses.isEmpty
                    ? "Audiout: \(shownLevel), streaming"
                    : "Audiout: " + clauses.joined(separator: "; ")
            }
        case .failure(let whileStreaming):
            spoken = whileStreaming ? "speaker connection failed, streaming" : "speaker connection failed"
            toolTip = "Audiout: \(nameList(failedNames)) failed"
                + (whileStreaming ? streamingSentence() : "")
        case .needsPassword(let whileStreaming):
            spoken = whileStreaming ? "\(passwordClause()), streaming" : passwordClause()
            toolTip = "Audiout: \(passwordClause())"
                + (whileStreaming ? streamingSentence() : "")
        }
        return Presentation(state: state, toolTip: toolTip, accessibilityValue: spoken)
    }

    /// Names sorted the way Finder sorts them and joined the English way:
    /// "Den", "Den and Kitchen", "Den, Kitchen, and Office".
    private static func nameList(_ names: [String]) -> String {
        let formatter = ListFormatter()
        formatter.locale = Locale(identifier: "en_US")
        let sorted = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return formatter.string(from: sorted) ?? sorted.joined(separator: ", ")
    }

    private static func isFailed(_ state: ConnectionState) -> Bool {
        if case .failed = state { return true }
        return false
    }

    private static func isConnecting(_ state: ConnectionState) -> Bool {
        state == .connecting || state == .reconnecting
    }
}
