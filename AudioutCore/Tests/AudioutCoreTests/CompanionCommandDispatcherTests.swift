// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
import AudioutProtocol
@testable import AudioutCore

/// Coverage for `CompanionCommandDispatcher` (PLAN-COMPANION-APP.md T4): one
/// case per command, plus every refusal the plan calls out. `MockBackend`-backed
/// real `GroupController`/`AppRoutingController` (temp-dir stores, via
/// `IsolatedSuite.scratchDir`) — the same construction pattern
/// `MixerWindowControllerTests`/`GroupControllerTests` use — so this exercises
/// the actual controller methods, not a mock of them.
@MainActor
@Suite final class CompanionCommandDispatcherTests: IsolatedSuite {

    @Test func interceptedTickUsesTheExistingAlignmentIDLimit() {
        #expect(CompanionCommandDispatcher.alignmentTargetIDRefusal("") == "Unknown speaker.")
        #expect(CompanionCommandDispatcher.alignmentTargetIDRefusal(
            String(repeating: "a", count: 128)) == nil)
        #expect(CompanionCommandDispatcher.alignmentTargetIDRefusal(
            String(repeating: "a", count: 129)) == "Unknown speaker.")
    }

    /// A cancel that does not carry the asking client cannot tell one phone's
    /// run from another's, so the wiring layer had no way to stop phone B's
    /// cancel ending phone A's.
    @Test func cancelProbeReceivesTheAskingClient() async throws {
        let seen = DispatcherCancelSpy()
        let actions = CompanionAlignmentActions(
            prepareProbe: { _, _, _ in nil },
            startProbe: { _, _, _ in nil },
            cancelProbe: { targetID, clientID in
                seen.calls.append((targetID, clientID))
                return nil
            },
            reportMeasurement: { _, _, _ in nil },
            setTick: { _, _, _ in nil },
            nudgeTrim: { _, _ in nil },
            revertNudge: { _ in nil },
            clearTuning: { _ in nil },
            playDemo: { _, _ in nil })
        let context = try await makeContext(alignmentActions: actions)
        let phone = UUID()
        let result = context.dispatcher.execute(
            .cancelAlignmentProbe(targetID: "speaker-1"), clientID: phone)
        #expect(result.applied)
        #expect(seen.calls.count == 1)
        #expect(seen.calls.first?.0 == "speaker-1")
        #expect(seen.calls.first?.1 == phone,
                "the wiring layer needs the caller to refuse another phone's cancel")
    }

    /// Turns red if the dispatcher drops the reference the phone named
    /// before it reaches the wiring layer's `startProbe`.
    @Test func startProbeReceivesTheNamedReference() async throws {
        let seen = DispatcherStartSpy()
        let actions = CompanionAlignmentActions(
            prepareProbe: { _, _, _ in nil },
            startProbe: { targetID, referenceID, _ in
                seen.calls.append((targetID, referenceID))
                return nil
            },
            cancelProbe: { _, _ in nil },
            reportMeasurement: { _, _, _ in nil },
            setTick: { _, _, _ in nil },
            nudgeTrim: { _, _ in nil },
            revertNudge: { _ in nil },
            clearTuning: { _ in nil },
            playDemo: { _, _ in nil })
        let context = try await makeContext(alignmentActions: actions)
        let result = context.dispatcher.execute(
            .startAlignmentProbe(targetID: "speaker-1", referenceID: "mac"), clientID: UUID())
        #expect(result.applied)
        #expect(seen.calls.count == 1)
        #expect(seen.calls.first?.0 == "speaker-1")
        #expect(seen.calls.first?.1 == "mac")
    }

    /// Turns red if the dispatcher drops the reference the phone named
    /// before it reaches the wiring layer's `prepareProbe`, or routes
    /// `prepareAlignmentProbe` anywhere else.
    @Test func prepareProbeReceivesTheNamedReference() async throws {
        let seen = DispatcherStartSpy()
        let actions = CompanionAlignmentActions(
            prepareProbe: { targetID, referenceID, _ in
                seen.calls.append((targetID, referenceID))
                return nil
            },
            startProbe: { _, _, _ in nil },
            cancelProbe: { _, _ in nil },
            reportMeasurement: { _, _, _ in nil },
            setTick: { _, _, _ in nil },
            nudgeTrim: { _, _ in nil },
            revertNudge: { _ in nil },
            clearTuning: { _ in nil },
            playDemo: { _, _ in nil })
        let context = try await makeContext(alignmentActions: actions)
        let result = context.dispatcher.execute(
            .prepareAlignmentProbe(targetID: "speaker-1", referenceID: "mac"), clientID: UUID())
        #expect(result.applied)
        #expect(seen.calls.count == 1)
        #expect(seen.calls.first?.0 == "speaker-1")
        #expect(seen.calls.first?.1 == "mac")
    }

    private final class DispatcherStartSpy {
        var calls: [(String, String?)] = []
    }

    private final class DispatcherCancelSpy {
        var calls: [(String, UUID?)] = []
    }

    /// Records everything the two injected closures were called with, so tests
    /// can assert on them without a mock framework.
    private final class Spy {
        var excludedBundleIDs: Set<String> = []
        var localPlaybackCalls: [(volume: Int, bundleID: String)] = []
        var appliedStartBufferMs: [Int] = []
        /// While true, the applyStartBuffer closure spins (yielding) instead of
        /// returning — simulates the real ~3-5s teardown/reconnect so tests can
        /// observe the dispatcher's in-flight serialization.
        var holdStartBuffer = false
        /// How many applyStartBuffer calls have returned. The dispatcher clears
        /// its in-flight flag on the main actor straight after the call returns,
        /// so a test that sees this count has also seen the flag clear.
        var finishedStartBufferApplies = 0
    }

    private struct Context {
        let dispatcher: CompanionCommandDispatcher
        let groupController: GroupController
        let appRouting: AppRoutingController
        let settings: AppSettings
        let backend: MockBackend
        let spy: Spy
        let speakerLibrary: SpeakerLibraryController
    }

    private func makeContext(fleet: [Device] = .demoFleet,
                            alignmentActions: CompanionAlignmentActions? = nil) async throws -> Context {
        let backend = MockBackend(fleet: fleet, staggerDiscovery: false,
                                  emitsLevels: false, simulatesDropouts: false)
        try await waitForFleet(backend, count: fleet.count)

        let groupController = GroupController(backend: backend, store: GroupStore(directory: scratchDir),
                                              routingStore: RoutingStore(directory: scratchDir),
                                              loadPersisted: false)
        let appRouting = AppRoutingController(store: AppRouteStore(directory: scratchDir), loadPersisted: false)
        let settings = AppSettings(defaults: isolatedDefaults)
        let spy = Spy()
        let speakerLibrary = SpeakerLibraryController(store: SpeakerLibraryStore(directory: scratchDir),
                                                      loadPersisted: false)
        speakerLibrary.update(liveDevices: backend.devices, groups: [])

        let dispatcher = CompanionCommandDispatcher(
            groupController: groupController,
            appRouting: appRouting,
            settings: settings,
            isExcluded: { spy.excludedBundleIDs.contains($0) },
            setLocalPlaybackVolume: { volume, bundleID in
                spy.localPlaybackCalls.append((volume, bundleID))
            },
            applyStartBuffer: { ms in
                spy.appliedStartBufferMs.append(ms)
                while spy.holdStartBuffer {
                    await Task.yield()
                }
                spy.finishedStartBufferApplies += 1
            },
            alignmentActions: alignmentActions,
            speakerLibrary: speakerLibrary
        )
        return Context(dispatcher: dispatcher, groupController: groupController, appRouting: appRouting,
                       settings: settings, backend: backend, spy: spy, speakerLibrary: speakerLibrary)
    }

    private func waitForFleet(_ backend: MockBackend, count: Int) async throws {
        backend.start()
        await SuiteWait.until("the fleet to be discovered") { backend.devices.count >= count }
    }

    /// Wait until `count` fire-and-forget `setStartBufferMs` apply Tasks have
    /// returned, before asserting on their side effect.
    private func waitForFinishedApplies(_ ctx: Context, count: Int) async {
        await SuiteWait.until("\(count) start-buffer applies to finish") {
            ctx.spy.finishedStartBufferApplies >= count
        }
    }

    // MARK: setDeviceSelected — round-trips SelectionResult, incl. auto-swap

    @Test func setDeviceSelectedRoundTripsPlainOk() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.setDeviceSelected(id: "office", selected: true))
        #expect(result.applied)
        #expect(result.refusalReason == nil)
        #expect(!result.autoSwappedCurrentDevice)
        #expect(ctx.groupController.isSpeakerSelected("office"))
    }

    @Test func setDeviceSelectedRoundTripsAutoSwap() async throws {
        let ctx = try await makeContext()
        ctx.groupController.ensureDefaultSelection() // {local}
        let result = ctx.dispatcher.execute(.setDeviceSelected(id: "office", selected: true))
        #expect(result.applied)
        #expect(result.autoSwappedCurrentDevice, "local was the sole member — dropped by the auto-swap")
        #expect(ctx.groupController.selectedDeviceIDs == ["office"])
    }

    // MARK: retryConnection

    @Test func retryConnectionRoundTripsOk() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.retryConnection(id: "office"))
        #expect(result.applied)
        #expect(ctx.groupController.isSpeakerSelected("office"), "falls back to setDeviceSelected(_, true)")
    }

    // MARK: submitSpeakerPassword

    /// Dropping the trim-and-empty check sends a blank password to the
    /// speaker instead of refusing it; this turns red.
    @Test func submitSpeakerPasswordRefusesABlankPassword() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.submitSpeakerPassword(id: "office", password: "  "))
        #expect(!result.applied)
        #expect(result.refusalReason == "Enter the speaker's password.")
        #expect(!ctx.groupController.isSpeakerSelected("office"))
    }

    /// Turns red if a password submitted from the phone selects a speaker the
    /// user never joined; the phone's submit must match the Mac sheet's, which
    /// retries without inventing membership.
    @Test func submitSpeakerPasswordRetriesTheSpeaker() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.submitSpeakerPassword(id: "office", password: "secret"))
        #expect(result.applied)
        #expect(!ctx.groupController.isSpeakerSelected("office"), "the retry never selects; membership stays the checkbox's job")
    }

    // MARK: setSpeakerVisibility / forgetSpeakers

    /// Turns red if `setSpeakerVisibility` stops writing the speaker library,
    /// or lets the phone change This Mac's Show in Mixer choice.
    @Test func setSpeakerVisibilityWritesTheLibraryAndRefusesThisMac() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.setSpeakerVisibility(id: "office", visibility: "hideWhenNotInUse"))
        #expect(result.applied)
        #expect(ctx.speakerLibrary.visibility(for: "office") == .hideWhenNotInUse)

        let mac = ctx.dispatcher.execute(.setSpeakerVisibility(id: "local-mac", visibility: "hideWhenNotInUse"))
        #expect(!mac.applied)
        #expect(mac.refusalReason == "This Mac is always shown in the Mixer.")
    }

    /// Turns red if `forgetSpeakers` stops reaching the speaker library, or a
    /// speaker Main Audio names gets forgotten along with the missing one.
    @Test func forgetSpeakersForgetsARememberedSpeakerAndSkipsARoutedOne() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office", "garage"],
                                                memberVolumes: [:]))
        try ctx.groupController.saveGroup(Group(id: "g2", name: "Upstairs", memberIDs: ["office", "attic"],
                                                memberVolumes: [:]))
        ctx.speakerLibrary.update(liveDevices: ctx.backend.devices, groups: ctx.groupController.groups,
                                  mainOut: .group(id: "g2"), selectedDeviceIDs: [], appRouteDestinations: [],
                                  routedAppNamesByDeviceID: [:], recoveryIDs: [])

        let result = ctx.dispatcher.execute(.forgetSpeakers(ids: ["garage", "attic"]))
        #expect(result.applied)
        #expect(ctx.speakerLibrary.record(for: "garage") == nil)
        #expect(ctx.groupController.groups.first { $0.id == "g1" }?.memberIDs == ["office"])
        #expect(ctx.speakerLibrary.record(for: "attic") != nil, "Main Audio names it, so Forget skips it")
        #expect(ctx.groupController.groups.first { $0.id == "g2" }?.memberIDs == ["office", "attic"])
    }

    // MARK: setMainOut — selected / group / refusals

    @Test func setMainOutSelectedDevices() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: [:]))
        ctx.groupController.setMainOut(.group(id: "g1"))
        let result = ctx.dispatcher.execute(.setMainOut(MainOutState(kind: "selected")))
        #expect(result.applied)
        #expect(ctx.groupController.mainOut == .selectedDevices)
    }

    @Test func setMainOutKnownGroup() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: [:]))
        let result = ctx.dispatcher.execute(.setMainOut(MainOutState(kind: "group", groupID: "g1")))
        #expect(result.applied)
        #expect(ctx.groupController.mainOut == .group(id: "g1"))
    }

    /// Red if the phone could turn a group on for an install limited to one
    /// speaker, or refused it without saying why.
    @Test func setMainOutGroupIsRefusedUnderTheOneSpeakerLimit() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: [:]))
        ctx.groupController.limitsToOneSpeaker = true
        let result = ctx.dispatcher.execute(.setMainOut(MainOutState(kind: "group", groupID: "g1")))
        #expect(!result.applied)
        #expect(result.refusalReason == "Scenes need more than one speaker. Buy Audiout to use them.")
        #expect(ctx.groupController.mainOut == .selectedDevices)
    }

    /// Red if the phone shows the analytics code `one_speaker_limit` as the
    /// reason a second speaker was refused.
    @Test func setDeviceSelectedRefusalUnderTheOneSpeakerLimitIsASentence() async throws {
        let ctx = try await makeContext()
        _ = ctx.groupController.setDeviceSelected("office", true)
        ctx.groupController.limitsToOneSpeaker = true
        let result = ctx.dispatcher.execute(.setDeviceSelected(id: "homepod-bed", selected: true))
        #expect(!result.applied)
        #expect(result.refusalReason == "Audiout plays on one speaker at a time until you buy.")
        #expect(ctx.groupController.selectedDeviceIDs == ["office"])
    }

    @Test func setMainOutUnknownGroupIsRefused() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.setMainOut(MainOutState(kind: "group", groupID: "does-not-exist")))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        #expect(ctx.groupController.mainOut == .selectedDevices, "never applied the dangling target")
    }

    @Test func setMainOutUnknownKindIsRefused() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.setMainOut(MainOutState(kind: "bogus")))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
    }

    // MARK: setDeviceVolume / setDeviceMuted

    @Test func setDeviceVolumeAppliesToBackend() async throws {
        let ctx = try await makeContext()
        _ = ctx.dispatcher.execute(.setDeviceSelected(id: "office", selected: true)) // mock connects synchronously
        let result = ctx.dispatcher.execute(.setDeviceVolume(id: "office", volume: 77))
        #expect(result.applied)
        #expect(ctx.backend.devices.first { $0.id == "office" }?.volume == 77)
    }

    @Test func setDeviceMutedStashesAndZeroes() async throws {
        let ctx = try await makeContext()
        _ = ctx.dispatcher.execute(.setDeviceSelected(id: "office", selected: true))
        let result = ctx.dispatcher.execute(.setDeviceMuted(id: "office", muted: true))
        #expect(result.applied)
        #expect(ctx.groupController.isMuted("office"))
        #expect(ctx.backend.devices.first { $0.id == "office" }?.volume == 0)
    }

    // MARK: setDeviceVolume / setDeviceMuted — honest refusals (finding 8)

    @Test func setDeviceVolumeRefusedWhenDeviceNotConnected() async throws {
        let ctx = try await makeContext()
        // "office" is undiscovered→off: NativeBackend would drop the write.
        let result = ctx.dispatcher.execute(.setDeviceVolume(id: "office", volume: 77))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        #expect(ctx.backend.devices.first { $0.id == "office" }?.volume == 50, "the demo volume never moved")
    }

    @Test func setDeviceVolumeRefusedForUnknownDevice() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.setDeviceVolume(id: "no-such-device", volume: 10))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
    }

    @Test func setDeviceMutedRefusedWhenDeviceNotConnected() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.setDeviceMuted(id: "office", muted: true))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        #expect(!ctx.groupController.isMuted("office"), "no recorded mute the backend never honored")
        #expect(ctx.backend.devices.first { $0.id == "office" }?.volume == 50)
    }

    @Test func setDeviceVolumeOnLocalDeviceAppliesWithoutConnection() async throws {
        let ctx = try await makeContext()
        // The Mac itself has no engine output, so its write is always accepted,
        // connected or not. With nothing else in Main Out this is passthrough,
        // where `localRowDrivesMain`: the write moves MAIN (the row and Main
        // are the same physical control) and the Mac's own stored fader is
        // deliberately left untouched (GroupController.setMemberVolume).
        let storedBefore = ctx.backend.devices.first { $0.id == "local-mac" }?.volume
        let result = ctx.dispatcher.execute(.setDeviceVolume(id: "local-mac", volume: 33))
        #expect(result.applied)
        #expect(ctx.groupController.mainOutMasterVolume == 33)
        #expect(ctx.backend.devices.first { $0.id == "local-mac" }?.volume == storedBefore)
    }

    // MARK: Main Out master — a stateless set (volume decoupling)

    @Test func setMainOutMasterVolumeIsAStatelessSetThatNeverTouchesMemberLevels() async throws {
        let ctx = try await makeContext()
        _ = ctx.dispatcher.execute(.setDeviceSelected(id: "office", selected: true))
        _ = ctx.dispatcher.execute(.setDeviceSelected(id: "sonos-move", selected: true))
        _ = ctx.dispatcher.execute(.setDeviceVolume(id: "office", volume: 50))
        _ = ctx.dispatcher.execute(.setDeviceVolume(id: "sonos-move", volume: 40))

        #expect(ctx.dispatcher.execute(.setMainOutMasterVolume(volume: 60)).applied)

        #expect(ctx.groupController.mainOutMasterVolume == 60)
        // Main is its own gain stage — no member level is rewritten.
        #expect(ctx.backend.devices.first { $0.id == "office" }?.volume == 50)
        #expect(ctx.backend.devices.first { $0.id == "sonos-move" }?.volume == 40)
    }

    // MARK: setMainOutMuted

    @Test func setMainOutMutedMutesEveryMember() async throws {
        let ctx = try await makeContext()
        _ = ctx.dispatcher.execute(.setDeviceSelected(id: "office", selected: true))
        _ = ctx.dispatcher.execute(.setDeviceSelected(id: "sonos-move", selected: true))

        let result = ctx.dispatcher.execute(.setMainOutMuted(muted: true))
        #expect(result.applied)
        #expect(ctx.groupController.isMainOutMuted)
    }

    // MARK: createGroup — success + emptyMembership refusal

    @Test func createGroupSucceeds() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.createGroup(name: "Downstairs", memberIDs: ["office"], iconSymbolName: nil))
        #expect(result.applied)
        #expect(ctx.groupController.groups.contains { $0.name == "Downstairs" })
    }

    @Test func createGroupWithEmptyMembershipIsRefused() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.createGroup(name: "Empty", memberIDs: [], iconSymbolName: nil))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        #expect(ctx.groupController.groups.isEmpty)
    }

    // MARK: updateGroup — success + emptyMembership refusal

    @Test func updateGroupSavesEditedFields() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Old Name", memberIDs: ["office"], memberVolumes: [:]))
        let state = GroupState(id: "g1", name: "New Name", memberIDs: ["office", "sonos-move"],
                               memberVolumes: ["office": 40, "sonos-move": 50], isMuted: false)
        let result = ctx.dispatcher.execute(.updateGroup(state))
        #expect(result.applied)
        let saved = ctx.groupController.groups.first { $0.id == "g1" }
        #expect(saved?.name == "New Name")
        #expect(saved?.memberIDs == ["office", "sonos-move"])
    }

    /// The group's own gain stage (volume decoupling) must survive a phone
    /// edit that doesn't send it — `Group.init`'s default of 100 must never
    /// clobber it — and must apply when the phone does send one.
    @Test func updateGroupPreservesMasterVolumeWhenAbsentAndAppliesItWhenSent() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"],
                                                memberVolumes: [:], masterVolume: 70))

        _ = ctx.dispatcher.execute(.updateGroup(GroupState(
            id: "g1", name: "Renamed", memberIDs: ["office"], memberVolumes: [:], isMuted: false)))
        #expect(ctx.groupController.groups.first { $0.id == "g1" }?.masterVolume == 70,
                "an edit that doesn't send masterVolume preserves the Mac's value")

        _ = ctx.dispatcher.execute(.updateGroup(GroupState(
            id: "g1", name: "Renamed", memberIDs: ["office"], memberVolumes: [:], isMuted: false,
            masterVolume: 55)))
        #expect(ctx.groupController.groups.first { $0.id == "g1" }?.masterVolume == 55,
                "a sent masterVolume is applied")
    }

    @Test func updateGroupWithEmptyMembershipIsRefused() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: [:]))
        let state = GroupState(id: "g1", name: "Pair", memberIDs: [], memberVolumes: [:], isMuted: false)
        let result = ctx.dispatcher.execute(.updateGroup(state))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        #expect(ctx.groupController.groups.first { $0.id == "g1" }?.memberIDs == ["office"], "rejected save left the group untouched")
    }

    // MARK: deleteGroup

    @Test func deleteGroupRemovesIt() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: [:]))
        let result = ctx.dispatcher.execute(.deleteGroup(id: "g1"))
        #expect(result.applied)
        #expect(!ctx.groupController.groups.contains { $0.id == "g1" })
    }

    // MARK: setGroupMuted

    @Test func setGroupMutedMutesEveryMember() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office", "sonos-move"], memberVolumes: [:]))
        let result = ctx.dispatcher.execute(.setGroupMuted(id: "g1", muted: true))
        #expect(result.applied)
        #expect(ctx.groupController.isGroupMuted("g1"))
    }

    /// Defect this catches: the dispatcher replied "applied" for a scene mute
    /// on a group the Mac doesn't have, so the phone showed a mute that never happened.
    @Test func setGroupMutedRefusesUnknownGroup() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.setGroupMuted(id: "nope", muted: true))
        #expect(!result.applied)
        #expect(result.refusalReason == "That scene no longer exists on the Mac.")
    }

    // MARK: addAppRoute — success + excluded refusal

    @Test func addAppRouteSucceeds() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.addAppRoute(bundleID: "com.apple.Music", displayName: "Music"))
        #expect(result.applied)
        #expect(ctx.appRouting.appRoutes.contains { $0.bundleID == "com.apple.Music" })
    }

    @Test func addAppRouteRefusesExcludedBundle() async throws {
        let ctx = try await makeContext()
        ctx.spy.excludedBundleIDs.insert("com.apple.Music")
        let result = ctx.dispatcher.execute(.addAppRoute(bundleID: "com.apple.Music", displayName: "Music"))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        #expect(!ctx.appRouting.appRoutes.contains { $0.bundleID == "com.apple.Music" })
    }

    // MARK: removeAppRoute

    @Test func removeAppRouteRemovesIt() async throws {
        let ctx = try await makeContext()
        ctx.appRouting.addRoute(bundleID: "com.apple.Music", displayName: "Music")
        let result = ctx.dispatcher.execute(.removeAppRoute(bundleID: "com.apple.Music"))
        #expect(result.applied)
        #expect(!ctx.appRouting.appRoutes.contains { $0.bundleID == "com.apple.Music" })
    }

    /// Defect this catches: a removal for a bundle with no route replied
    /// "applied" though nothing was removed.
    @Test func removeAppRouteRefusesUnknownBundle() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.removeAppRoute(bundleID: "com.apple.Music"))
        #expect(!result.applied)
        #expect(result.refusalReason == "That app identifier isn't valid.")
    }

    // MARK: setAppDestination — noRedirect / currentDevice / device + refusals

    @Test func setAppDestinationNoRedirect() async throws {
        let ctx = try await makeContext()
        ctx.appRouting.addRoute(bundleID: "com.apple.Music", displayName: "Music")
        ctx.appRouting.setDestination(.device(id: "office"), for: "com.apple.Music")
        let result = ctx.dispatcher.execute(.setAppDestination(bundleID: "com.apple.Music", kind: "noRedirect", deviceID: nil))
        #expect(result.applied)
        #expect(ctx.appRouting.appRoutes.first?.destination == .noRedirect)
    }

    @Test func setAppDestinationCurrentDevice() async throws {
        let ctx = try await makeContext()
        ctx.appRouting.addRoute(bundleID: "com.apple.Music", displayName: "Music")
        let result = ctx.dispatcher.execute(.setAppDestination(bundleID: "com.apple.Music", kind: "currentDevice", deviceID: nil))
        #expect(result.applied)
        #expect(ctx.appRouting.appRoutes.first?.destination == .currentDevice)
    }

    @Test func setAppDestinationKnownDevice() async throws {
        let ctx = try await makeContext()
        ctx.appRouting.addRoute(bundleID: "com.apple.Music", displayName: "Music")
        let result = ctx.dispatcher.execute(.setAppDestination(bundleID: "com.apple.Music", kind: "device", deviceID: "office"))
        #expect(result.applied)
        #expect(ctx.appRouting.appRoutes.first?.destination == .device(id: "office"))
    }

    @Test func setAppDestinationUnknownDeviceIsRefused() async throws {
        let ctx = try await makeContext()
        ctx.appRouting.addRoute(bundleID: "com.apple.Music", displayName: "Music")
        let result = ctx.dispatcher.execute(.setAppDestination(bundleID: "com.apple.Music", kind: "device", deviceID: "no-such-device"))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        #expect(ctx.appRouting.appRoutes.first?.destination == .noRedirect, "unresolved — never applied")
    }

    @Test func setAppDestinationMainOutMemberIsRefused() async throws {
        // One-role-per-speaker from the wire: the popover picker and the
        // phone's own picker filter Main Out members out, but the dispatcher
        // is the trust boundary — an arbitrary client sending the command
        // must get an honest refusal, not a silently-demoted route.
        let ctx = try await makeContext()
        _ = ctx.dispatcher.execute(.setDeviceSelected(id: "office", selected: true))
        ctx.appRouting.addRoute(bundleID: "com.apple.Music", displayName: "Music")
        let result = ctx.dispatcher.execute(.setAppDestination(bundleID: "com.apple.Music", kind: "device", deviceID: "office"))
        #expect(!result.applied)
        #expect(result.refusalReason?.contains("Main Audio") == true)
        #expect(ctx.appRouting.appRoutes.first?.destination == .noRedirect, "never applied")
    }

    @Test func setAppDestinationUnknownKindIsRefused() async throws {
        let ctx = try await makeContext()
        ctx.appRouting.addRoute(bundleID: "com.apple.Music", displayName: "Music")
        let result = ctx.dispatcher.execute(.setAppDestination(bundleID: "com.apple.Music", kind: "bogus", deviceID: nil))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
    }

    // MARK: setAppVolume — plain device route vs. .currentDevice mirror

    @Test func setAppVolumeOnDeviceRouteDoesNotTouchLocalPlayback() async throws {
        let ctx = try await makeContext()
        ctx.appRouting.addRoute(bundleID: "com.apple.Music", displayName: "Music")
        ctx.appRouting.setDestination(.device(id: "office"), for: "com.apple.Music")
        let result = ctx.dispatcher.execute(.setAppVolume(bundleID: "com.apple.Music", volume: 30))
        #expect(result.applied)
        #expect(ctx.appRouting.appRoutes.first?.volume == 30)
        #expect(ctx.spy.localPlaybackCalls.isEmpty)
    }

    @Test func setAppVolumeOnCurrentDeviceRouteAlsoMirrorsLocalPlayback() async throws {
        let ctx = try await makeContext()
        ctx.appRouting.addRoute(bundleID: "com.apple.Music", displayName: "Music")
        ctx.appRouting.setDestination(.currentDevice, for: "com.apple.Music")
        let result = ctx.dispatcher.execute(.setAppVolume(bundleID: "com.apple.Music", volume: 30))
        #expect(result.applied)
        #expect(ctx.appRouting.appRoutes.first?.volume == 30)
        #expect(ctx.spy.localPlaybackCalls.count == 1)
        #expect(ctx.spy.localPlaybackCalls.first?.volume == 30)
        #expect(ctx.spy.localPlaybackCalls.first?.bundleID == "com.apple.Music")
    }

    // MARK: setConnectVolume — clamped write, no push

    @Test func setConnectVolumeWritesClampedSetting() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.setConnectVolume(volume: 500))
        #expect(result.applied)
        #expect(ctx.settings.connectVolume == AppSettings.maxConnectVolume, "clamped by AppSettings' own setter")
    }

    // MARK: setStartBufferMs — validated against options, fire-and-forget apply

    @Test func setStartBufferMsAppliesAValidOption() async throws {
        let ctx = try await makeContext()
        let ms = AppSettings.startBufferOptionsMs[1]
        let result = ctx.dispatcher.execute(.setStartBufferMs(ms: ms))
        #expect(result.applied)
        await waitForFinishedApplies(ctx, count: 1)
        #expect(ctx.spy.appliedStartBufferMs == [ms])
    }

    @Test func setStartBufferMsRefusesAnOffListValue() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.setStartBufferMs(ms: 42))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        // A valid apply queued after the rejected one: once it has run, any
        // apply the rejected value had queued would have run before it.
        let later = AppSettings.startBufferOptionsMs[1]
        #expect(ctx.dispatcher.execute(.setStartBufferMs(ms: later)).applied)
        await waitForFinishedApplies(ctx, count: 1)
        #expect(ctx.spy.appliedStartBufferMs == [later], "never fired for a rejected value")
    }

    // MARK: createGroup — trust-boundary validation (findings 1, 6, 7)

    private var maxGroups: Int { CompanionCommandDispatcher.Limits.maxGroups }
    private var maxGroupNameChars: Int { CompanionCommandDispatcher.Limits.maxGroupNameChars }
    private var maxGroupMembers: Int { CompanionCommandDispatcher.Limits.maxGroupMembers }
    private var maxAppRoutes: Int { CompanionCommandDispatcher.Limits.maxAppRoutes }

    @Test func createGroupAtNameLimitApplies() async throws {
        let ctx = try await makeContext()
        let name = String(repeating: "n", count: maxGroupNameChars)
        let result = ctx.dispatcher.execute(.createGroup(name: name, memberIDs: ["office"], iconSymbolName: nil))
        #expect(result.applied)
        #expect(ctx.groupController.groups.first?.name == name)
    }

    @Test func createGroupOverNameLimitIsRefused() async throws {
        let ctx = try await makeContext()
        let name = String(repeating: "n", count: maxGroupNameChars + 1)
        let result = ctx.dispatcher.execute(.createGroup(name: name, memberIDs: ["office"], iconSymbolName: nil))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        #expect(ctx.groupController.groups.isEmpty)
    }

    @Test func createGroupBlankNameIsRefused() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.createGroup(name: "   ", memberIDs: ["office"], iconSymbolName: nil))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        #expect(ctx.groupController.groups.isEmpty)
    }

    @Test func createGroupTrimsName() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.createGroup(name: "  Den  ", memberIDs: ["office"], iconSymbolName: nil))
        #expect(result.applied)
        #expect(ctx.groupController.groups.first?.name == "Den")
    }

    @Test func createGroupAtMemberLimitApplies() async throws {
        let ctx = try await makeContext()
        let members = (0..<maxGroupMembers).map { "m\($0)" }
        let result = ctx.dispatcher.execute(.createGroup(name: "Big", memberIDs: members, iconSymbolName: nil))
        #expect(result.applied)
        #expect(ctx.groupController.groups.first?.memberIDs.count == maxGroupMembers)
    }

    @Test func createGroupOverMemberLimitIsRefused() async throws {
        let ctx = try await makeContext()
        let members = (0..<(maxGroupMembers + 1)).map { "m\($0)" }
        let result = ctx.dispatcher.execute(.createGroup(name: "Too Big", memberIDs: members, iconSymbolName: nil))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        #expect(ctx.groupController.groups.isEmpty)
    }

    @Test func createGroupBeyondGroupCapIsRefused() async throws {
        let ctx = try await makeContext()
        for i in 0..<maxGroups {
            let result = ctx.dispatcher.execute(.createGroup(name: "G\(i)", memberIDs: ["m\(i)"], iconSymbolName: nil))
            #expect(result.applied, "group \(i) is within the cap")
        }
        let over = ctx.dispatcher.execute(.createGroup(name: "One Too Many", memberIDs: ["m-over"], iconSymbolName: nil))
        #expect(!over.applied)
        #expect(over.refusalReason != nil)
        #expect(ctx.groupController.groups.count == maxGroups, "the cap held")
    }

    @Test func createGroupDuplicateMemberSetIsRefused() async throws {
        let ctx = try await makeContext()
        #expect(ctx.dispatcher.execute(.createGroup(name: "A", memberIDs: ["office"], iconSymbolName: nil)).applied)
        // Dedup-by-member-set makes NOTHING — the reply must not claim success.
        let dup = ctx.dispatcher.execute(.createGroup(name: "B", memberIDs: ["office"], iconSymbolName: nil))
        #expect(!dup.applied)
        #expect(dup.refusalReason != nil)
        #expect(ctx.groupController.groups.count == 1)
        #expect(!ctx.groupController.groups.contains { $0.name == "B" })
    }

    /// Turns red if `groupShapeRefusal` stops refusing a member list that repeats an id (without the guard the process traps in `GroupController.createGroup`).
    @Test func createGroupRepeatedMemberIsRefused() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.createGroup(name: "B", memberIDs: ["office", "office"], iconSymbolName: nil))
        #expect(!result.applied)
        #expect(result.refusalReason == "That scene names a speaker twice.")
        #expect(ctx.groupController.groups.isEmpty)
    }

    // MARK: updateGroup — trust-boundary validation (findings 1, 4, 5, 7)

    @Test func updateGroupUnknownIDIsRefused() async throws {
        let ctx = try await makeContext()
        // A phone acting on a ≤50ms-stale snapshot must not resurrect a group
        // the Mac just deleted (saveGroup would happily append).
        let state = GroupState(id: "ghost", name: "Ghost", memberIDs: ["office"],
                               memberVolumes: [:], isMuted: false)
        let result = ctx.dispatcher.execute(.updateGroup(state))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        #expect(ctx.groupController.groups.isEmpty, "nothing was created")
    }

    @Test func updateGroupBlankNameIsRefused() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: [:]))
        let state = GroupState(id: "g1", name: "  ", memberIDs: ["office"], memberVolumes: [:], isMuted: false)
        let result = ctx.dispatcher.execute(.updateGroup(state))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
        #expect(ctx.groupController.groups.first { $0.id == "g1" }?.name == "Pair")
    }

    @Test func updateGroupOverNameLimitIsRefused() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: [:]))
        let state = GroupState(id: "g1", name: String(repeating: "n", count: maxGroupNameChars + 1),
                               memberIDs: ["office"], memberVolumes: [:], isMuted: false)
        let result = ctx.dispatcher.execute(.updateGroup(state))
        #expect(!result.applied)
        #expect(ctx.groupController.groups.first { $0.id == "g1" }?.name == "Pair")
    }

    @Test func updateGroupOverMemberLimitIsRefused() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: [:]))
        let state = GroupState(id: "g1", name: "Pair", memberIDs: (0..<(maxGroupMembers + 1)).map { "m\($0)" },
                               memberVolumes: [:], isMuted: false)
        let result = ctx.dispatcher.execute(.updateGroup(state))
        #expect(!result.applied)
        #expect(ctx.groupController.groups.first { $0.id == "g1" }?.memberIDs == ["office"])
    }

    /// Turns red if `groupShapeRefusal` stops refusing a member list that repeats an id (without the guard the duplicate persists and traps the next snapshot build).
    @Test func updateGroupRepeatedMemberIsRefused() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: [:]))
        let state = GroupState(id: "g1", name: "Pair", memberIDs: ["office", "office"], memberVolumes: [:], isMuted: false)
        let result = ctx.dispatcher.execute(.updateGroup(state))
        #expect(!result.applied)
        #expect(result.refusalReason == "That scene names a speaker twice.")
        #expect(ctx.groupController.groups.first { $0.id == "g1" }?.memberIDs == ["office"])
    }

    @Test func updateGroupBackfillsMissingMemberVolumes() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: ["office": 33]))
        let state = GroupState(id: "g1", name: "Pair", memberIDs: ["office", "sonos-move"],
                               memberVolumes: ["office": 33], isMuted: false)
        let result = ctx.dispatcher.execute(.updateGroup(state))
        #expect(result.applied)
        let saved = ctx.groupController.groups.first { $0.id == "g1" }
        #expect(saved?.memberVolumes["office"] == 33)
        #expect(saved?.memberVolumes["sonos-move"] == 40,
                "seeded from the device's current level, mirroring the Mac's own editor")
    }

    @Test func updateGroupDropsNonMemberVolumes() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: ["office": 33]))
        let state = GroupState(id: "g1", name: "Pair", memberIDs: ["office"],
                               memberVolumes: ["office": 33, "ghost": 10], isMuted: false)
        let result = ctx.dispatcher.execute(.updateGroup(state))
        #expect(result.applied)
        #expect(ctx.groupController.groups.first { $0.id == "g1" }?.memberVolumes["ghost"] == nil)
    }

    @Test func updateGroupAppliesMuteState() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: [:]))
        // isMuted rides the wire but Group has no mute field — it must reach
        // the controller's group-mute API, not be silently discarded.
        var state = GroupState(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: [:], isMuted: true)
        #expect(ctx.dispatcher.execute(.updateGroup(state)).applied)
        #expect(ctx.groupController.isGroupMuted("g1"))
        state.isMuted = false
        #expect(ctx.dispatcher.execute(.updateGroup(state)).applied)
        #expect(!ctx.groupController.isGroupMuted("g1"))
    }

    // MARK: addAppRoute — trust-boundary validation (finding 2)

    @Test func addAppRouteRefusesMalformedBundleID() async throws {
        let ctx = try await makeContext()
        for bad in ["", "   ", "not a bundle id!", "com.example/../escape ", String(repeating: "a", count: 129)] {
            let result = ctx.dispatcher.execute(.addAppRoute(bundleID: bad, displayName: "App"))
            #expect(!result.applied, "\(bad.prefix(20))… must be refused")
            #expect(result.refusalReason != nil)
        }
        #expect(ctx.appRouting.appRoutes.isEmpty)
    }

    @Test func addAppRouteAcceptsAtBundleIDLimit() async throws {
        let ctx = try await makeContext()
        let bundleID = String(repeating: "a", count: 128)
        #expect(ctx.dispatcher.execute(.addAppRoute(bundleID: bundleID, displayName: "App")).applied)
        #expect(ctx.appRouting.appRoutes.contains { $0.bundleID == bundleID })
    }

    @Test func addAppRouteRefusesBlankOrOverlongDisplayName() async throws {
        let ctx = try await makeContext()
        for bad in ["   ", String(repeating: "d", count: 129)] {
            let result = ctx.dispatcher.execute(.addAppRoute(bundleID: "com.apple.Music", displayName: bad))
            #expect(!result.applied)
            #expect(result.refusalReason != nil)
        }
        #expect(ctx.appRouting.appRoutes.isEmpty)
    }

    @Test func addAppRouteBeyondRouteCapIsRefused() async throws {
        let ctx = try await makeContext()
        for i in 0..<maxAppRoutes {
            #expect(ctx.dispatcher.execute(.addAppRoute(bundleID: "com.app\(i)", displayName: "App \(i)")).applied)
        }
        let over = ctx.dispatcher.execute(.addAppRoute(bundleID: "com.app.over", displayName: "Over"))
        #expect(!over.applied)
        #expect(over.refusalReason != nil)
        #expect(ctx.appRouting.appRoutes.count == maxAppRoutes)
        // Re-adding an EXISTING route at the cap stays a no-op success.
        #expect(ctx.dispatcher.execute(.addAppRoute(bundleID: "com.app0", displayName: "App 0")).applied)
        #expect(ctx.appRouting.appRoutes.count == maxAppRoutes)
    }

    // MARK: setStartBufferMs — replay/no-op + in-flight serialization (finding 3)

    @Test func setStartBufferMsNoOpsWhenAlreadyCurrent() async throws {
        let ctx = try await makeContext()
        ctx.settings.startBufferMs = AppSettings.startBufferOptionsMs[2]
        let result = ctx.dispatcher.execute(.setStartBufferMs(ms: AppSettings.startBufferOptionsMs[2]))
        #expect(result.applied)
        // A different value queued after the no-op: once its apply has run, any
        // apply the no-op had queued would have run before it.
        let later = AppSettings.startBufferOptionsMs[1]
        #expect(ctx.dispatcher.execute(.setStartBufferMs(ms: later)).applied)
        await waitForFinishedApplies(ctx, count: 1)
        #expect(ctx.spy.appliedStartBufferMs == [later], "no ~3-5s stream teardown for a value already in effect")
    }

    @Test func setStartBufferMsRefusesWhileApplyInFlight() async throws {
        let ctx = try await makeContext()
        ctx.spy.holdStartBuffer = true
        let first = ctx.dispatcher.execute(.setStartBufferMs(ms: AppSettings.startBufferOptionsMs[1]))
        #expect(first.applied)
        let second = ctx.dispatcher.execute(.setStartBufferMs(ms: AppSettings.startBufferOptionsMs[2]))
        #expect(!second.applied, "overlapping applies would keep audio dead for the whole flood")
        #expect(second.refusalReason != nil)
        ctx.spy.holdStartBuffer = false
        await waitForFinishedApplies(ctx, count: 1)
        #expect(ctx.spy.appliedStartBufferMs == [AppSettings.startBufferOptionsMs[1]], "the refused value never fired")
        let third = ctx.dispatcher.execute(.setStartBufferMs(ms: AppSettings.startBufferOptionsMs[2]))
        #expect(third.applied, "a fresh apply is allowed once the previous one finished")
        await waitForFinishedApplies(ctx, count: 2)
        #expect(ctx.spy.appliedStartBufferMs == [AppSettings.startBufferOptionsMs[1], AppSettings.startBufferOptionsMs[2]])
    }

    // MARK: store failures — all-or-nothing + sanitized refusals (findings 9, 10)

    private static let sanitizedStoreRefusal = "The Mac couldn't save that change."

    /// Make every subsequent `GroupStore.save` throw (the directory refuses new
    /// writes). PAIR with `restoreStoreWritable()` so scratch-dir cleanup works.
    private func makeStoreReadOnly() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: scratchDir.path)
    }

    private func restoreStoreWritable() {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratchDir.path)
    }

    @Test func createGroupStoreFailureLeavesNothingBehind() async throws {
        let ctx = try await makeContext()
        try makeStoreReadOnly()
        defer { restoreStoreWritable() }
        let result = ctx.dispatcher.execute(.createGroup(name: "Doomed", memberIDs: ["office"], iconSymbolName: nil))
        #expect(!result.applied)
        #expect(ctx.groupController.groups.isEmpty, "the half-made group was rolled back")
        #expect(result.refusalReason == Self.sanitizedStoreRefusal)
        #expect(result.refusalReason?.contains(scratchDir.path) != true, "no local paths leak to a LAN peer")
    }

    @Test func updateGroupStoreFailureRollsBack() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Old", memberIDs: ["office"], memberVolumes: [:]))
        try makeStoreReadOnly()
        defer { restoreStoreWritable() }
        let state = GroupState(id: "g1", name: "New", memberIDs: ["office"], memberVolumes: [:], isMuted: false)
        let result = ctx.dispatcher.execute(.updateGroup(state))
        #expect(!result.applied)
        #expect(ctx.groupController.groups.first { $0.id == "g1" }?.name == "Old",
                "the refused edit is not visible in the next snapshot")
        #expect(result.refusalReason == Self.sanitizedStoreRefusal)
    }

    @Test func deleteGroupStoreFailureRollsBack() async throws {
        let ctx = try await makeContext()
        try ctx.groupController.saveGroup(Group(id: "g1", name: "Pair", memberIDs: ["office"], memberVolumes: [:]))
        ctx.groupController.setMainOut(.group(id: "g1"))
        try makeStoreReadOnly()
        defer { restoreStoreWritable() }
        let result = ctx.dispatcher.execute(.deleteGroup(id: "g1"))
        #expect(!result.applied)
        #expect(ctx.groupController.groups.contains { $0.id == "g1" }, "the group survived the refused delete")
        #expect(ctx.groupController.mainOut == .group(id: "g1"), "Main Out was not left re-targeted")
        #expect(result.refusalReason == Self.sanitizedStoreRefusal)
    }

    // MARK: unknown

    @Test func unknownCommandIsRefused() async throws {
        let ctx = try await makeContext()
        let result = ctx.dispatcher.execute(.unknown(name: "somethingFromANewerPhone"))
        #expect(!result.applied)
        #expect(result.refusalReason != nil)
    }

    // MARK: requestAppIcons — wiring layer responsibility

    @Test func requestAppIconsReturnsSuccessWithoutMutatingState() async throws {
        let ctx = try await makeContext()
        // Capture initial state to verify immutability.
        let groupsBefore = ctx.groupController.groups.count
        let appRoutesBefore = ctx.appRouting.appRoutes.count
        let selectedBefore = ctx.groupController.selectedDeviceIDs

        let result = ctx.dispatcher.execute(.requestAppIcons(bundleIDs: ["com.example.app"]))

        // Should succeed (not a refusal).
        #expect(result.applied)
        #expect(result.refusalReason == nil)
        // Verify immutability: no state was modified by the dispatcher.
        #expect(ctx.groupController.groups.count == groupsBefore)
        #expect(ctx.appRouting.appRoutes.count == appRoutesBefore)
        #expect(ctx.groupController.selectedDeviceIDs == selectedBefore)
    }
}
