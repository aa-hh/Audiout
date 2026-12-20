// Copyright (C) 2026 ahh and contributors.
//
// LICENSE-CLEAN by design (same posture as `BTAlignmentPosterior.swift`
// / `BTSyncedSink.swift`): NO GPL SPDX header — fresh Foundation-only code. Do
// not add a GPL header or copy code in from GPL-headered siblings.

import Foundation
import ProbeKit

/// Which affordance opened a wizard run — carried into
/// `bt_sync:wizard_started` so the four doors can be told apart.
public enum BTAlignmentWizardDoor: String {
    case chip, note, drawer, menu
}

/// One run of the alignment wizard for one device (W2): owns the
/// ``BTAlignmentPosterior`` loop end to end and drives the backend through
/// three injected closures — candidate trims as LIVE PREVIEWS (relative to the
/// device's trim at session start, never persisted mid-run), the wizard-shaped
/// tick (continuous, keep-alive bed + wake preamble), and the end-of-preview
/// commit/restore. UI-framework-free: the panel renders ``screen`` and calls
/// the intents; every exit path — Sounds right, the bow-outs, cancel, deinit —
/// restores or persists explicitly and always switches the tick off.
public final class BTAlignmentWizardSession {

    public enum Answer: Equatable {
        /// The target device (the one being aligned) ticked first.
        case target
        /// The reference ticked first.
        case reference
        /// Both at once — evidence that the residual is inside the ear's
        /// fusion window, not a dead end.
        case together
    }

    public enum Screen: Equatable {
        case intro
        /// The mic probe is running: the Mac is listening to both speakers
        /// before it asks the user anything. `isRealignment` is true when the
        /// run opened with a stored value, which the measurement is about to
        /// replace.
        case listening(isRealignment: Bool)
        /// `progress` feeds the narrowing indicator, `credibleIntervalMs` the
        /// confidence line (already in VALUE space — the panel never does the
        /// sign conversion), and `answersSoFar` — every answer this run, across
        /// rejected proposals — drives the click count and the note only the
        /// first question carries. The candidate ms
        /// is deliberately NOT for display: the number is named once, on the
        /// proposal.
        case question(progress: Double, credibleIntervalMs: ClosedRange<Double>,
                      answersSoFar: Int)
        /// The estimator is confident enough to name a value. It is applied
        /// live and the tick KEEPS RUNNING — the whole question is whether the
        /// clicks now land as one, which there is nothing to judge without.
        case proposal(valueMs: Double)
        /// The proposal accepted and persisted. Terminal for the run's audio,
        /// but the panel stays up so the row's chip can be seen flipping.
        case kept(valueMs: Double)
        /// The answers never settled on one value. Prior trim restored.
        case unsettled(bestGuessMs: Double)
        /// The belief piled against the end of the usable range: the offset
        /// the user is hearing is not one this control can reach. Prior trim
        /// restored.
        case unreachable
        /// A LATENCY run whose proposal is meaningfully negative: the speaker
        /// measured as playing EARLIER than the Mac, which the Mac being the
        /// zero makes physically implausible. Nothing is persisted — storing a
        /// negative latency, or silently flooring it to 0, would both dress a
        /// bad reading up as a measurement.
        case macIsLate
    }

    /// The speaker the target is compared against. Identity, not just a
    /// display string: the host has to engage it (make it audible) for the
    /// run and put the selection back afterwards.
    public struct Reference: Equatable {
        public let id: String
        public let name: String
        /// Which fan-out this speaker plays through, and so WHICH SOUND it
        /// makes during the run: the Bluetooth fan-out carries the higher
        /// (660 Hz) mallet note, the engine feed (AirPlay, and the Mac's own
        /// output) the lower (440 Hz) one. See
        /// ``BTAlignmentWizardSession/pairSoundsDiffer``.
        public let isBluetooth: Bool
        public init(id: String, name: String, isBluetooth: Bool = false) {
            self.id = id
            self.name = name
            self.isBluetooth = isBluetooth
        }
    }

    public let deviceID: String
    /// Display name for the target's which-side button — the ACTUAL device,
    /// resolved by the host at launch.
    public let targetName: String
    /// `nil` when the host could not establish a second audible speaker: the
    /// run is refused (``start()`` is inert) until the host picks one.
    public private(set) var reference: Reference?

    /// Whether the target plays through the Bluetooth fan-out — see
    /// ``Reference/isBluetooth``.
    public let targetIsBluetooth: Bool

    /// Whether the two speakers really do make DIFFERENT sounds this run. The
    /// tick's two timbres are split by TRANSPORT, not by role
    /// (`AlignmentTickInjector.mixWizardVariants` → the capture coordinator's
    /// fan-outs), so a Bluetooth target against the Mac differs while
    /// Bluetooth-against-Bluetooth plays one identical click on both sides. The
    /// panel names the two sounds only when this is true — copy that promised a
    /// cue the run isn't giving would be worse than saying nothing.
    public var pairSoundsDiffer: Bool {
        guard let reference else { return false }
        return reference.isBluetooth != targetIsBluetooth
    }

    /// Repainted on every transition (also fired by ``start()``).
    public var onScreenChange: ((Screen) -> Void)?

    /// When the current listen's probe began playing into the feed, nil until
    /// ``probeDidStart(pipelineDelaySeconds:)`` and again at each new listen.
    public private(set) var probeStartedAt: Date?
    /// How long this listen's microphone runs from the gate opening: lead,
    /// probe, and the wait for the slowest lane. Nil when `probeStartedAt` is.
    public private(set) var probeListeningSeconds: TimeInterval?
    /// The room delay ``probeDidStart(pipelineDelaySeconds:)`` reported for
    /// this listen; nil until then and again at each new listen.
    public private(set) var probePipelineDelaySeconds: TimeInterval?
    /// Fired by ``probeDidStart(pipelineDelaySeconds:)`` — the listening screen's cue to start its
    /// progress bar.
    public var onProbeStarted: (() -> Void)?

    /// The host's report that the probe's arm gate opened and the probe is
    /// playing.
    public func probeDidStart(pipelineDelaySeconds: TimeInterval) {
        probeStartedAt = Date()
        probePipelineDelaySeconds = pipelineDelaySeconds
        probeListeningSeconds = MicProbeSession.probeLeadSeconds + SyncProbe.Layout.totalSeconds
            + MicProbeSession.listeningTailSeconds(pipelineDelaySeconds: pipelineDelaySeconds)
        onProbeStarted?()
    }

    /// The two speakers of a listen, as the probe's lane checks name them.
    public enum ProbeSpeaker: Hashable, Sendable { case target, reference }

    /// Whether each speaker's probe sound was recognised during the current
    /// listen. Advisory: the measurement never reads it. Empty again at each
    /// new listen.
    public private(set) var probeSpeakerVerdicts: [ProbeSpeaker: Bool] = [:]
    /// Fired by ``probeLaneChecked(_:heard:)`` once per checked speaker.
    public var onProbeSpeakerChecked: ((_ speaker: ProbeSpeaker, _ heard: Bool) -> Void)?

    /// The host's report of one probe lane's check. Lanes are split by
    /// transport, so the Bluetooth lane is the target's when the target is
    /// Bluetooth and the reference's otherwise. The Bluetooth lane always
    /// sounds first, so a Mac-target run hears its reference first.
    public func probeLaneChecked(_ lane: MicProbeSession.Lane, heard: Bool) {
        guard case .listening = screen, !ended else { return }
        let speaker = speaker(for: lane)
        probeSpeakerVerdicts[speaker] = heard
        onProbeSpeakerChecked?(speaker, heard)
    }

    private func speaker(for lane: MicProbeSession.Lane) -> ProbeSpeaker {
        switch lane {
        case .bluetooth: targetIsBluetooth ? .target : .reference
        case .engine: targetIsBluetooth ? .reference : .target
        }
    }

    /// The speaker whose probe turn covers `elapsedSeconds` after the gate
    /// opened, or nil between turns and before ``probeDidStart(pipelineDelaySeconds:)``.
    /// This is the play schedule offset by the slowest lane's room delay, not a
    /// heard event; the per-speaker verdicts in ``probeSpeakerVerdicts`` are
    /// the heard events.
    public func probeSpeakerPlaying(at elapsedSeconds: TimeInterval) -> ProbeSpeaker? {
        guard let delay = probePipelineDelaySeconds else { return nil }
        for lane in [MicProbeSession.Lane.bluetooth, .engine] {
            let start = MicProbeSession.probeLeadSeconds
                + MicProbeSession.laneIndex(lane) * SyncProbe.Layout.laneSpacingSeconds + delay
            if elapsedSeconds >= start, elapsedSeconds < start + SyncProbe.Layout.laneSeconds {
                return speaker(for: lane)
            }
        }
        return nil
    }

    /// Host-assigned live read for the listening screen: how far the newest
    /// mic level sits above the room, in dB. Nil when no probe is live.
    public var probeLevelAboveRoomDB: (() -> Double?)?

    /// Asks the host to get the microphone ready — the system prompt when the
    /// permission is undecided — and answers whether the run may listen.
    /// `nil` means this host has no probe to run at all.
    public var requestListening: ((_ proceed: @escaping (Bool) -> Void) -> Void)?

    /// Whether a listening pass is even on the table: a host that can run the
    /// probe, and two speakers making DIFFERENT sounds for it to tell apart.
    public var listeningIsPossible: Bool { requestListening != nil && pairSoundsDiffer }

    /// Whether the proposal on screen is the stored value from a previous run,
    /// recalled rather than measured or earned — the one case the panel asks
    /// "still right?" instead of naming a fresh result.
    public var proposalIsRecalled: Bool {
        guard case .proposal = screen else { return false }
        return estimator.openingProposalStands
    }

    /// Whether the proposal on screen is one the mic MEASURED this run — the
    /// only proposal whose rejection listens again instead of dropping to the
    /// by-ear questions. A proposal earned from answers or recalled from the
    /// store is false.
    public var proposalIsMeasured: Bool {
        guard case .proposal = screen else { return false }
        return proposalCameFromMic
    }

    /// Whether rejecting the on-screen proposal re-runs the mic rather than
    /// falling to the questions: a measured proposal, until the mic has spent
    /// its per-run budget (``maxMicAttempts``). Read by both the view (the
    /// reject plate's title) and ``rejectProposal()``.
    public var rejectReRunsMic: Bool { proposalIsMeasured && micAttempts < Self.maxMicAttempts }

    /// How many times one run may listen: the opening pass plus one retry,
    /// earned by the opening pass hearing nothing, by rejecting a measured
    /// proposal, or by Try again on an implausible reading. All three share
    /// this one budget, so after the retry any of them falls to the by-ear
    /// questions.
    public static let maxMicAttempts = 2

    /// How many listening passes this run has started so far.
    public private(set) var micAttempts = 0

    /// The mic spent its budget without a read and the run fell to the by-ear
    /// questions — the one case the questions say why they are there.
    public private(set) var listeningFailed = false

    /// The mic path was open but the microphone was refused (now, or earlier
    /// in System Settings), so the run went to the by-ear questions without
    /// listening — the other case the questions say why they are there.
    public private(set) var micRefused = false

    public private(set) var screen: Screen = .intro

    /// Whether the current on-screen proposal came from a mic measurement. Set
    /// by ``presentEstimatorPhase(measured:)``; read (screen-guarded) through
    /// ``proposalIsMeasured``.
    private var proposalCameFromMic = false

    /// Set between ``start()`` and the host's permission answer, so a second
    /// Start does nothing and a ``cancel()`` in between voids the answer.
    private var startPending = false

    /// The wizard's wide tempo and its close-quarters one. A run that is still
    /// hundreds of milliseconds wide walks an unknown 150–700 ms Bluetooth
    /// latency, and at 72 BPM a 650 ms lag aliases into an apparent ~180 ms
    /// LEAD — a whole beat wrong. One tick every 3 s is wider than anything the
    /// run can be uncertain about; once the interval closes up, so does the
    /// tempo.
    public static let searchTickBPM: Double = 20
    public static let blocksTickBPM: Double = 72
    /// The credible half-width at which the tempo closes up.
    public static let fineTempoHalfWidthMs: Double = 250

    /// The credible half-width at which the posterior proposes a result
    /// (wizard-stage v2 spec §5 — the `threshold` rung's own boundary lives
    /// here so the view never retypes it). Forwards `BTAlignmentPosterior`'s
    /// internal `proposeHalfWidthMs`, single-owned there.
    public static var proposeHalfWidthMs: Double { BTAlignmentPosterior.proposeHalfWidthMs }

    /// The floor a LATENCY result has to clear to be believable. Below it the
    /// run reports ``Screen/macIsLate`` and persists nothing; between it and 0
    /// the reading stands and accepting floors the stored value at 0. −4 ms is
    /// the confirm step's own fusion window — inside that, a negative result is
    /// measurement dust, not a claim about the hardware.
    public static let implausibleLatencyMs: Double = -BTAlignmentPosterior.fusedHalfWindowMs

    /// Whether this run measures a device LATENCY (a Bluetooth row) rather
    /// than the Mac's own sync offset. The panel picks its kept-screen copy
    /// off it: the two runs write different things in different places.
    public var measuresLatency: Bool { invertsEstimate }

    /// The values a result may take, in VALUE space — the stage's wire is a
    /// window onto this range, so the view never has to guess how far the
    /// interval could travel.
    public var candidateRange: ClosedRange<Double> { candidateRangeMs }

    /// The value this run is measuring, at the moment it opened. For a
    /// Bluetooth target that is the device's MEASURED LATENCY; for the Mac's
    /// own row it is the user's sync offset.
    private let baseValueMs: Double
    /// What the measured value may be set to. Past it the sink's own ≥ 0 delay
    /// clamp eats the change and a trial would present a difference that is not
    /// there.
    private let candidateRangeMs: ClosedRange<Double>
    /// Whether a RISING estimate means a FALLING candidate. It does for a
    /// Bluetooth latency: `.target` means the target was heard first, so it is
    /// early and needs MORE delay — and a larger latency feeds the speaker
    /// EARLIER (`SyncTiming.totalDelayNanos` subtracts it), so the latency must
    /// come DOWN. A trim is the mirror: it is added to the delay, so it rises
    /// with the estimate.
    private let invertsEstimate: Bool
    private var estimator: BTAlignmentPosterior
    /// The tempo last pushed, so an unchanged one costs nothing.
    private var lastTempoBPM: Double?
    private let applyPreviewTrim: (_ ms: Double, _ halfWidthMs: Double?) -> Void
    private let endPreview: (_ keepMs: Double?) -> Void
    private let setTick: (Bool) -> Void
    private let setTempo: (Double) -> Void
    /// Set once the run is over — a terminal intent (accept/cancel) OR a
    /// terminal SCREEN (unsettled / unreachable / macIsLate), all of which have
    /// already put the tick off and the prior value back. The panel's Done
    /// button still calls ``cancel()``, and without this those screens fired a
    /// SECOND tick-off edge, which the backend pays for as a full re-anchor of
    /// every sink.
    private var ended = false

    /// - Parameters:
    ///   - baseValueMs: the measured value when the wizard opened — the anchor
    ///     every candidate is relative to, and what cancel restores.
    ///   - candidateRangeMs: the values a candidate may actually take.
    ///   - invertsEstimate: see ``invertsEstimate``.
    ///   - openingProposalMs: the stored value from a previous run. A run
    ///     that can listen measures over it and never shows it; it is RECALLED
    ///     as the opening proposal only when listening never starts (no probe,
    ///     or the mic refused). Deliberately NOT kept across a restart:
    ///     ``tryAgain()`` means "that value was wrong", so re-offering it would
    ///     be the one useless thing a restart could do. A mic measurement
    ///     landing before the user has judged it
    ///     (``offerMeasuredProposal(valueMs:)``) replaces it.
    ///   - applyPreviewTrim: live, non-persisting trim push (absolute ms),
    ///     carrying the belief's current half-width for the run's telemetry.
    ///   - endPreview: commit (`keepMs`) or restore (`nil`) — see
    ///     ``BTOutputControlling/endBTWizardTrimPreview(forDevice:keepMs:)``.
    ///   - setTick: the wizard tick gate.
    public init(
        deviceID: String,
        targetName: String,
        reference: Reference?,
        targetIsBluetooth: Bool = false,
        baseValueMs: Double,
        candidateRangeMs: ClosedRange<Double> = -BTSyncTrim.rangeMs...BTSyncTrim.rangeMs,
        invertsEstimate: Bool = false,
        openingProposalMs: Double? = nil,
        applyPreviewTrim: @escaping (_ ms: Double, _ halfWidthMs: Double?) -> Void,
        endPreview: @escaping (_ keepMs: Double?) -> Void,
        setTick: @escaping (Bool) -> Void,
        setTempo: @escaping (Double) -> Void = { _ in }
    ) {
        self.deviceID = deviceID
        self.targetName = targetName
        self.reference = reference
        self.targetIsBluetooth = targetIsBluetooth
        self.baseValueMs = Swift.min(Swift.max(baseValueMs, candidateRangeMs.lowerBound),
                                     candidateRangeMs.upperBound)
        self.candidateRangeMs = candidateRangeMs
        self.invertsEstimate = invertsEstimate
        self.applyPreviewTrim = applyPreviewTrim
        self.endPreview = endPreview
        self.setTick = setTick
        self.setTempo = setTempo
        let estimateRange = Self.estimateRange(base: self.baseValueMs,
                                               candidates: candidateRangeMs,
                                               inverted: invertsEstimate)
        let anchor = self.baseValueMs
        var opening: Double?
        if let openingProposalMs {
            opening = invertsEstimate ? anchor - openingProposalMs : openingProposalMs - anchor
        }
        // `invertsEstimate` IS the latency run, and the latency run is the wide
        // grid — which is the one that still needs the wide listener model.
        self.estimator = BTAlignmentPosterior(range: estimateRange,
                                              measuresLatency: invertsEstimate,
                                              openingProposalMs: opening)
    }

    /// The estimator works in ESTIMATE space (`E`, relative to the base); the
    /// candidate range is in VALUE space. This is the one conversion between
    /// them, so a run can never present a level the sink would clamp away.
    private static func estimateRange(base: Double, candidates: ClosedRange<Double>,
                                      inverted: Bool) -> ClosedRange<Double> {
        inverted
            ? (base - candidates.upperBound)...(base - candidates.lowerBound)
            : (candidates.lowerBound - base)...(candidates.upperBound - base)
    }

    /// One estimate turned into the value that goes on the wire.
    private func candidate(for estimateMs: Double) -> Double {
        let raw = invertsEstimate ? baseValueMs - estimateMs : baseValueMs + estimateMs
        return Swift.min(Swift.max(raw, candidateRangeMs.lowerBound),
                         candidateRangeMs.upperBound).rounded()
    }

    deinit {
        // A dropped session (panel torn down without an explicit intent)
        // behaves as cancel: prior trim back, tick off.
        cancel()
    }

    /// A fresh estimator over a flat prior. Deliberately WITHOUT the opening
    /// proposal: every caller here is a restart, and a restart's whole point is
    /// that the value it would open on was rejected.
    private func makeEstimator() -> BTAlignmentPosterior {
        BTAlignmentPosterior(range: Self.estimateRange(base: baseValueMs,
                                                       candidates: candidateRangeMs,
                                                       inverted: invertsEstimate),
                             measuresLatency: invertsEstimate)
    }

    // MARK: Intents (host-called, main thread by convention)

    /// A different speaker to compare against, chosen mid-flight. Every answer
    /// so far was given against the OLD reference, so they are not evidence
    /// about this one — the run restarts rather than folding them in.
    public func setReference(_ reference: Reference?) {
        guard !ended, reference != self.reference else { return }
        self.reference = reference
        switch screen {
        case .intro:
            // Nothing to reset yet; repaint the names and the Start gate.
            transition(to: .intro)
        case .question:
            estimator = makeEstimator()
            presentEstimatorPhase()
        case .listening, .proposal, .kept, .unsettled, .unreachable, .macIsLate:
            break
        }
    }

    /// Intro's Start: the mic permission is asked for here, because the intro
    /// is where the panel said the Mac would listen. Granted, the run opens on
    /// ``Screen/listening(isRealignment:)`` and the probe measures before
    /// anyone is asked anything; refused (or impossible), it opens the way it
    /// always did. Refused outright without a reference — there would be
    /// nothing to compare the target against.
    ///
    /// A run carrying an opening proposal that cannot listen goes straight to
    /// it: the device has been measured before, so the honest first question
    /// is "still right?".
    public func start() {
        guard case .intro = screen, !ended, !startPending, reference != nil else { return }
        guard listeningIsPossible, let requestListening else {
            beginRun(listening: false)
            return
        }
        startPending = true
        requestListening { [weak self] granted in
            guard let self, self.startPending, !self.ended else { return }
            self.startPending = false
            Analytics.capture("bt_sync:mic_permission_answered", ["granted": granted ? "true" : "false"])
            self.micRefused = !granted
            // The reference can be swapped while the prompt is up, and a pair
            // on one transport has no probe the host will run.
            self.beginRun(listening: granted && self.listeningIsPossible)
        }
    }

    /// The tick gate goes on either way: the backend plays the probe in place
    /// of the first ticks and re-arms the ticks itself afterwards.
    private func beginRun(listening: Bool) {
        // A fresh injector comes up with a fresh beat clock, so whatever tempo
        // the session pushed before is void.
        lastTempoBPM = nil
        setTick(true)
        guard listening else {
            presentEstimatorPhase()
            return
        }
        enterListening()
    }

    /// Show the listening screen and count the pass. Shared by the run's start
    /// and a measured proposal's first rejection. The probe measures against
    /// whatever the device is playing at, so the base value is what has to be on
    /// the wire while the probe plays.
    private func enterListening() {
        probeStartedAt = nil
        probeListeningSeconds = nil
        probePipelineDelaySeconds = nil
        probeSpeakerVerdicts = [:]
        applyPreviewTrim(baseValueMs, nil)
        micAttempts += 1
        transition(to: .listening(isRealignment: estimator.openingProposalStands))
    }

    /// The probe is over — it landed (``offerMeasuredProposal(valueMs:)``
    /// already moved the run on) or it failed. A failed listen on a
    /// REALIGNMENT drops the stored value rather than proposing it: the mic
    /// just tried and could not confirm it, so asking "still right?" would be
    /// leaning on the one thing that was checked and not confirmed.
    ///
    /// A failed FIRST listen plays the probe once more before giving up. The
    /// commonest reason nothing was heard is a Bluetooth speaker that had not
    /// played since it connected and was still waking when the probe
    /// arrived; the first pass woke it, so the second is heard. That spends
    /// the run's second mic attempt, so a measurement the retry produces is
    /// judged by ear if rejected, never listened to a third time.
    public func endListening() {
        guard case .listening = screen, !ended else { return }
        let missed = [ProbeSpeaker.target, .reference].filter { probeSpeakerVerdicts[$0] == false }
        Telemetry.log(.localPlayback, "wizard_listen_failed", [
            "uid": deviceID,
            "attempt": String(micAttempts),
            "missed": missed.isEmpty ? "none"
                : missed.map { $0 == .target ? "target" : "reference" }.joined(separator: ","),
            "checked": String(probeSpeakerVerdicts.count),
        ])
        Analytics.capture("bt_sync:listening_ended", ["outcome": "failed", "attempt": String(micAttempts),
                                                      "probe_sound": SyncProbe.Layout.analyticsName])
        if micAttempts < Self.maxMicAttempts, let requestListening {
            replaySweeps()
            listenAgain(requestListening)
            return
        }
        if estimator.openingProposalStands { estimator = makeEstimator() }
        listeningFailed = true
        presentEstimatorPhase()
    }

    /// A fresh injector (a tick off→on edge) is the only way to replay the
    /// sweeps — the same cost ``tryAgain()`` pays — and its fresh beat clock
    /// voids the pushed tempo.
    private func replaySweeps() {
        setTick(false)
        lastTempoBPM = nil
        setTick(true)
    }

    /// The retry listen shared by a silent first listen, a rejected
    /// measurement and an implausible one's Try again, under the run's mic
    /// budget. The caller has already put the tick on a fresh edge. The host
    /// stages the probe from its `requestListening` answer; a refusal there
    /// ends the listen the ordinary way.
    private func listenAgain(_ requestListening: (@escaping (Bool) -> Void) -> Void) {
        enterListening()
        requestListening { [weak self] granted in
            guard let self, !self.ended, granted == false,
                  case .listening = self.screen else { return }
            self.endListening()
        }
    }

    /// One which-side (or they-sound-together) answer folded in.
    public func answer(_ answer: Answer) {
        guard case .question = screen, !ended else { return }
        estimator.record(estimatorAnswer(answer))
        presentEstimatorPhase()
    }

    /// A mic-probe measurement landing mid-run (roadmap 064): present it as
    /// the proposal to confirm by ear. `valueMs` is in VALUE space (a
    /// Bluetooth run's measured latency in ms). Meaningful while questions are
    /// running, and ALSO while the run is still showing its OPENING proposal
    /// (the stored value, unjudged) — a measurement replaces that one number
    /// because the user has not weighed in on it yet. A proposal the run
    /// earned from answers, or an earlier measurement, is never shoved aside;
    /// a run ended or still on the intro keeps its state, and the probe result
    /// is simply dropped (the by-ear machinery owes it nothing). The
    /// estimator's belief is untouched: the measurement feeds the proposal,
    /// never the prior.
    public func offerMeasuredProposal(valueMs: Double) {
        guard !ended else { return }
        let wasListening: Bool
        switch screen {
        case .question:
            wasListening = false
        case .listening:
            wasListening = true
        case .proposal:
            guard estimator.openingProposalStands else { return }
            wasListening = false
        default:
            return
        }
        let estimate = invertsEstimate ? baseValueMs - valueMs : valueMs - baseValueMs
        estimator.offerProposal(estimate)
        Telemetry.log(.localPlayback, "wizard_mic_proposal", [
            "uid": deviceID,
            "valueMs": String(Int(valueMs.rounded())),
        ])
        presentEstimatorPhase(measured: true)
        if wasListening {
            let outcome: String
            if case .macIsLate = screen { outcome = "implausible" } else { outcome = "measured" }
            Analytics.capture("bt_sync:listening_ended", [
                "outcome": outcome,
                "attempt": String(micAttempts),
                "value_ms_bucket": Self.valueMsBucket(valueMs),
                "probe_sound": SyncProbe.Layout.analyticsName,
            ])
        }
    }

    /// The measured value as a coarse band for analytics — a raw number never
    /// leaves the Mac. The labels are an external contract
    /// (`docs/analytics-events.md` in audiout-shared).
    static func valueMsBucket(_ valueMs: Double) -> String {
        switch valueMs {
        case ..<(-4): "below_-4"
        case ..<0: "-4_to_0"
        case ..<10: "0-9"
        case ..<40: "10-39"
        case ..<100: "40-99"
        case ..<200: "100-199"
        default: "200+"
        }
    }

    /// The proposal's "Sounds right": accepting IS keeping. The value the user
    /// just heard is the value persisted — the preview and the commit can never
    /// name different numbers.
    ///
    /// A LATENCY result is floored at 0 on the way out: the run can present
    /// negative candidates (it has to, or a fresh speaker's first answer
    /// dead-ends — see the range's floor), but a negative latency is not a
    /// physical quantity to store. Anything far enough below 0 to be a claim
    /// rather than dust never reached a proposal at all.
    public func acceptProposal() {
        guard case .proposal(let valueMs) = screen, !ended else { return }
        logProposal(valueMs: valueMs, accepted: true)
        estimator.acceptProposal()
        let keptMs = invertsEstimate ? Swift.max(0, valueMs) : valueMs
        ended = true
        setTick(false)
        endPreview(keptMs)
        transition(to: .kept(valueMs: keptMs))
    }

    /// The proposal's reject. A MEASURED proposal escalates: its first
    /// rejection folds the correction in and LISTENS again; its second (the mic
    /// budget spent, ``rejectReRunsMic`` false) falls to the by-ear questions. A
    /// proposal earned from answers or recalled from the store always goes back
    /// to the questions. Either way the correction is folded into the belief,
    /// and rejecting never ends a run — only the estimator's own stop rules do.
    public func rejectProposal() {
        guard case .proposal(let valueMs) = screen, !ended else { return }
        logProposal(valueMs: valueMs, accepted: false)
        let reRunMic = rejectReRunsMic
        estimator.rejectProposal()
        guard reRunMic, let requestListening else {
            presentEstimatorPhase()
            return
        }
        replaySweeps()
        Analytics.capture("bt_sync:mic_retried")
        listenAgain(requestListening)
    }

    /// Try again: a fresh run from a flat prior. Reachable from the proposal
    /// and from every screen the run can bow out on, and the two arrive in
    /// opposite states — hence the split. Either way a SECOND edge of the tick
    /// or the preview costs the backend a re-anchor of every sink for nothing.
    /// A mic reading that landed on ``Screen/macIsLate`` listens once more
    /// while the mic budget (``maxMicAttempts``) allows, instead of dropping
    /// to the by-ear questions.
    public func tryAgain() {
        switch screen {
        case .proposal, .unsettled, .unreachable, .macIsLate: break
        case .intro, .listening, .question, .kept: return
        }
        if case .macIsLate = screen, proposalCameFromMic,
           micAttempts < Self.maxMicAttempts, let requestListening {
            ended = false
            lastTempoBPM = nil
            setTick(true)
            estimator = makeEstimator()
            Analytics.capture("bt_sync:mic_retried")
            listenAgain(requestListening)
            return
        }
        if ended {
            // A bow-out already restored the prior value and silenced the tick;
            // the fresh run needs it back, and a fresh injector comes up with a
            // fresh beat clock, so the pushed tempo is void.
            ended = false
            lastTempoBPM = nil
            setTick(true)
        } else {
            // Straight from the proposal: the tick never stopped, so only the
            // previewed value has to go back.
            endPreview(nil)
        }
        estimator = makeEstimator()
        presentEstimatorPhase()
    }

    /// The kept screen's Done. The run is already over — this exists so the
    /// panel has one close intent that is not "cancel"; the HOST's `onFinished`
    /// does the teardown.
    public func done() {}

    /// Any abandonment (close button, popover closing, row vanishing): prior
    /// trim back, tick off. Idempotent; a no-op once the run has ended.
    public func cancel() {
        guard !ended else { return }
        ended = true
        setTick(false)
        // After a bow-out the restore already ran, but `endPreview(nil)` is a
        // stored-trim re-push — repeating it is harmless and keeps this path
        // unconditional.
        endPreview(nil)
    }

    // MARK: Internals

    /// Put whatever the estimator is now on, on screen — the ONE place a
    /// candidate is applied and a screen is chosen, so every intent
    /// (start/answer/reject/restart) lands on identical behaviour.
    /// `measured` records whether a proposal reached here from a mic
    /// measurement, so a later earned or recalled proposal clears the flag.
    private func presentEstimatorPhase(measured: Bool = false) {
        proposalCameFromMic = measured
        switch estimator.phase {
        case .asking(let estimateMs):
            applyPreviewTrim(candidate(for: estimateMs), estimator.credibleHalfWidthMs)
            transition(to: questionScreen())
        case .proposing(let estimateMs):
            let valueMs = candidate(for: estimateMs)
            // A proposal below this measured the speaker as EARLIER than the
            // reference — with the Mac as the zero that is not a thing a
            // speaker does, so the honest answer is "no clean reading", not a
            // value to confirm.
            guard !invertsEstimate || valueMs >= Self.implausibleLatencyMs else {
                endRun()
                transition(to: .macIsLate)
                return
            }
            // The tick STAYS ON: the user judges the proposal by listening to
            // it, and re-firing the gate would cost a full re-anchor.
            applyPreviewTrim(valueMs, estimator.credibleHalfWidthMs)
            transition(to: .proposal(valueMs: valueMs))
        case .unsettled(let estimateMs):
            let bestGuessMs = candidate(for: estimateMs)
            endRun()
            transition(to: .unsettled(bestGuessMs: bestGuessMs))
        case .unreachable:
            endRun()
            transition(to: .unreachable)
        case .converged:
            // Reached only through `acceptProposal()`, which owns the exit.
            break
        }
    }

    /// The bow-out screens' shared exit: tick off, prior value back, and the
    /// run marked over so the panel's Done (``cancel()``) is inert.
    private func endRun() {
        ended = true
        setTick(false)
        endPreview(nil)
    }

    private func estimatorAnswer(_ answer: Answer) -> BTAlignmentPosterior.Answer {
        switch answer {
        case .target: .target
        case .reference: .reference
        case .together: .together
        }
    }

    private func questionScreen() -> Screen {
        .question(progress: estimator.progress,
                  credibleIntervalMs: valueSpaceCredibleInterval(),
                  answersSoFar: estimator.answerCount)
    }

    /// The credible interval the panel shows, converted once here so the view
    /// never has to know about the sign flip — an inverted run's interval comes
    /// out reversed, and both ends are clamped into the usable range, so the
    /// line can never claim more spread than the run ever had.
    private func valueSpaceCredibleInterval() -> ClosedRange<Double> {
        let interval = estimator.credibleIntervalMs
        let first = candidate(for: interval.lowerBound)
        let second = candidate(for: interval.upperBound)
        return Swift.min(first, second)...Swift.max(first, second)
    }

    private func logProposal(valueMs: Double, accepted: Bool) {
        Telemetry.log(.localPlayback, "wizard_proposal", [
            "uid": deviceID,
            "valueMs": String(Int(valueMs.rounded())),
            "answers": String(estimator.answerCount),
            "halfWidthMs": String(format: "%.1f", estimator.credibleHalfWidthMs),
            "accepted": accepted ? "true" : "false",
        ])
    }

    private func transition(to newScreen: Screen) {
        // The tempo follows how sure the run is, and moves only when a level is
        // being PRESENTED — never between a level and its answer, or the user
        // would be judging one thing and answering about another.
        switch newScreen {
        case .question, .proposal, .listening:
            let bpm = estimator.credibleHalfWidthMs > Self.fineTempoHalfWidthMs
                ? Self.searchTickBPM : Self.blocksTickBPM
            if lastTempoBPM != bpm {
                lastTempoBPM = bpm
                setTempo(bpm)
            }
        case .intro, .kept, .unsettled, .unreachable, .macIsLate:
            break
        }
        screen = newScreen
        onScreenChange?(newScreen)
    }
}
