// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
import AudioutProtocol
@testable import AudioutCore

/// `CompanionSnapshotBuilder` is a pure mapper, but every field it maps has a
/// specific, easy-to-get-wrong source (PLAN-COMPANION-APP.md T3). These tests
/// exist to pin the traps the plan calls out — each one starts from a fixture
/// where the "obvious" (wrong) source and the real source actively disagree,
/// so a regression to the wrong source fails loudly rather than by
/// coincidence.
///
/// NOTE: every call to `CompanionSnapshotBuilder.build(...)` below is written
/// out in full rather than behind a local wrapper. A wrapper `func` would
/// have to spell `-> Snapshot` (or any `AudioutProtocol` type) as an
/// explicit return-type annotation, which requires `import AudioutProtocol`
/// — a module this test target does not (and per this task, should not)
/// depend on directly. `let snapshot = CompanionSnapshotBuilder.build(...)`
/// with no annotation, followed by plain member access, needs no such import
/// (the type is only ever inferred, never spelled).
@Suite struct CompanionSnapshotBuilderTests {

    private let isolation = TestIsolation(owner: "CompanionSnapshotBuilderTests")

    // MARK: Shared inert defaults (plain stdlib types only — see the note above)

    private let noExcludedBundleIDs: Set<String> = []
    private let noAddableApps: [(bundleID: String, displayName: String)] = []
    private let noRunningRouted: Set<String> = []
    private let noLiveRoutedAppNames: [String: [String]] = [:]
    private let defaultServerName = "Test Mac"
    private let defaultConnectVolume = 35
    private let defaultConnectVolumeMin = 5
    private let defaultConnectVolumeMax = 100
    private let defaultStartBufferMs = 1000
    private let defaultStartBufferOptionsMs = [1000, 1500, 2250]

    // MARK: Fixture fleet
    //
    // `speaker-a` bakes in `isSelected: true` / `isMuted: true` directly on
    // the `Device` value — the backend's own passthrough notions — while
    // nothing in this suite ever tells `GroupController` to select or mute
    // it. That makes the two sources disagree from the moment the fleet is
    // discovered, with no extra setup required (mirrors `.demoFleet`'s own
    // sonos-move fixture, which bakes in the same disagreement).

    private static let fixtureFleet: [Device] = [
        Device(id: "local", name: "Mac", kind: .localMac, isLocalDevice: true),
        Device(id: "speaker-a", name: "Speaker A", kind: .sonos, isMuted: true, isSelected: true),
        Device(id: "speaker-b", name: "Speaker B", kind: .homePod,
               connectionState: .failed(ConnectionFailure(cause: .refusedOrBusy))),
    ]

    /// Deterministic backend, pre-populated synchronously via a blocking
    /// discovery wait — same pattern as `GroupControllerTests.makeBackend`.
    private func makeBackend(_ fleet: [Device] = fixtureFleet) async throws -> MockBackend {
        let backend = MockBackend(fleet: fleet, staggerDiscovery: false, emitsLevels: false,
                                  simulatesDropouts: false)
        backend.start()
        await SuiteWait.until("the fleet to be discovered") { backend.devices.count >= fleet.count }
        return backend
    }

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    /// A marker icon closure — `CompanionSnapshotBuilder` never inspects the
    /// device beyond identity here, so a fixed per-id string is enough to
    /// prove the closure's return value (not some hardcoded fallback) reaches
    /// the snapshot.
    private func iconFor(_ device: Device) -> String { "icon:\(device.id)" }

    private func makeAppRouting() -> AppRoutingController {
        AppRoutingController(store: AppRouteStore(directory: tempDirectory()), loadPersisted: false)
    }

    private func makeGroupController(backend: MockBackend) -> GroupController {
        GroupController(backend: backend, store: GroupStore(directory: tempDirectory()),
                        routingStore: RoutingStore(directory: tempDirectory()), loadPersisted: false)
    }

    // MARK: Trap 1 — isSelected

    @Test func deviceIsSelectedComesFromGroupControllerNeverDeviceIsSelected() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        // Sanity: the fixture really does bake `isSelected: true` into the
        // raw Device — if this ever stops being true the test proves nothing.
        #expect(backend.devices.first { $0.id == "speaker-a" }?.isSelected == true)
        // GroupController never selected it (loadPersisted: false, no
        // ensureDefaultSelection call) — its own notion disagrees.
        #expect(controller.isSpeakerSelected("speaker-a") == false)

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        let speakerA = try #require(snapshot.devices.first { $0.id == "speaker-a" })
        #expect(speakerA.isSelected == false, "must follow GroupController.isSpeakerSelected, not Device.isSelected")

        // Deliberately selecting it brings the two into agreement — proving
        // the snapshot tracks the controller's notion, not a frozen copy.
        controller.setDeviceSelected("speaker-a", true)
        let after = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(after.devices.first { $0.id == "speaker-a" }?.isSelected == true)
    }

    // MARK: Trap 2 — isMuted

    @Test func deviceIsMutedComesFromGroupControllerNeverDeviceIsMuted() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        // Sanity: speaker-a's raw Device bakes in isMuted: true.
        #expect(backend.devices.first { $0.id == "speaker-a" }?.isMuted == true)
        #expect(controller.isMuted("speaker-a") == false)

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        let speakerA = try #require(snapshot.devices.first { $0.id == "speaker-a" })
        #expect(speakerA.isMuted == false, "must follow GroupController.isMuted, not Device.isMuted")

        // Reverse direction: mute a device via the controller. `setMuted`
        // never calls `backend.setMuted` (it zeroes the volume instead), so
        // the raw Device's `isMuted` field never moves — only the snapshot
        // built from the controller should reflect the mute.
        controller.setMuted(true, for: "speaker-b")
        #expect(backend.devices.first { $0.id == "speaker-b" }?.isMuted == false, "backend field never written")
        let after = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(after.devices.first { $0.id == "speaker-b" }?.isMuted == true)
    }

    // Turns red if `GroupController.setMuted` stops forwarding the Mac to `backend.setMuted`, or the phone snapshot stops reporting the Mac's mute.
    @Test func macRowIsMutedFollowsTheHardwareMute() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        controller.setMuted(true, for: "local")
        await SuiteWait.until("local to read muted on the backend") {
            backend.devices.first { $0.id == "local" }?.isMuted == true
        }
        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        let mac = try #require(snapshot.devices.first { $0.id == "local" })
        #expect(mac.isMuted == true)
    }

    // MARK: Trap 3 — isMainOutMember

    @Test func deviceIsMainOutMemberComesFromGroupControllerIsMainOutMemberNotSelectedDevices() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        try controller.saveGroup(Group(id: "g1", name: "Group 1", memberIDs: ["speaker-b"], memberVolumes: [:]))
        controller.setMainOut(.group(id: "g1"))
        // Composes the (independent) Selected Devices set without re-routing,
        // since Main Out currently targets the group, not `.selectedDevices`.
        controller.setDeviceSelected("speaker-a", true)

        #expect(controller.isSpeakerSelected("speaker-a") == true)
        #expect(controller.isMainOutMember("speaker-a") == false, "not a member of the active group")
        #expect(controller.isSpeakerSelected("speaker-b") == false, "never added to Selected Devices")
        #expect(controller.isMainOutMember("speaker-b") == true, "the active group's only member")

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        let speakerA = try #require(snapshot.devices.first { $0.id == "speaker-a" })
        let speakerB = try #require(snapshot.devices.first { $0.id == "speaker-b" })
        #expect(speakerA.isSelected == true)
        #expect(speakerA.isMainOutMember == false)
        #expect(speakerB.isSelected == false)
        #expect(speakerB.isMainOutMember == true)
    }

    // MARK: Trap 3b — the Mac's own volume under passthrough

    /// While nothing but the Mac sits behind Main Out, a write to the Mac's row
    /// goes to the MASTER — `setMemberVolume` redirects it — and never touches
    /// that device's stored fader. A row reporting the raw `Device.volume` there
    /// shows the phone a different number than the Mac's own popover shows for
    /// the same row (`PopoverController.applySelectionState` overlays Main onto
    /// it), and moving the phone's slider makes them disagree further.
    @Test func localDeviceVolumeReadsTheMasterWhileTheMacsRowDrivesMain() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        controller.setDeviceSelected("local", true)
        #expect(controller.localRowDrivesMain, "precondition: nothing but the Mac is behind Main Out")
        // The redirect the overlay exists for: this moves Main, not the fader.
        controller.setMemberVolume(37, for: "local")
        #expect(controller.mainOutMasterVolume == 37)
        #expect(backend.devices.first { $0.id == "local" }?.volume == 50,
                "precondition: the stored fader is untouched, so the two sources disagree")

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(snapshot.devices.first { $0.id == "local" }?.volume == 37,
                "the Mac's row must show what its own slider actually writes")
        #expect(snapshot.devices.first { $0.id == "speaker-a" }?.volume == 50,
                "and no other row is overlaid — the master is not a device level")

        // A real output behind Main Out ends the exception (the auto-swap drops
        // the Mac from the set): its row goes back to its own stored fader.
        controller.setDeviceSelected("speaker-a", true)
        #expect(controller.localRowDrivesMain == false)
        let mixed = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(mixed.devices.first { $0.id == "local" }?.volume == 50,
                "the fader the overlay left untouched is what the row returns to")
    }

    // MARK: Trap 4 — excluded apps

    @Test func excludedAppsAreAbsentFromAddableAppsAndAppRoutes() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()
        appRouting.addRoute(bundleID: "com.excluded.app", displayName: "Excluded")
        appRouting.addRoute(bundleID: "com.kept.app", displayName: "Kept")

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: ["com.excluded.app"], iconFor: iconFor,
            addableApps: [
                (bundleID: "com.excluded.app", displayName: "Excluded"),
                (bundleID: "com.addable.app", displayName: "Addable"),
            ],
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )

        #expect(!snapshot.appRoutes.contains { $0.bundleID == "com.excluded.app" })
        #expect(snapshot.appRoutes.contains { $0.bundleID == "com.kept.app" }, "non-excluded route survives")
        #expect(!snapshot.addableApps.contains { $0.bundleID == "com.excluded.app" })
        #expect(snapshot.addableApps.contains { $0.bundleID == "com.addable.app" }, "non-excluded addable app survives")
    }

    // MARK: Route destination ids

    /// A group route names WHICH group, in its own field. The phone resolves
    /// `groupID` against `Snapshot.groups`; with the id in the device slot
    /// instead it would resolve against the device list and render as a
    /// missing device, which is why the two slots are separate.
    @Test func aGroupRouteReportsItsGroupIDAndNoDeviceID() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        try controller.saveGroup(Group(id: "g1", name: "Group 1", memberIDs: ["speaker-b"], memberVolumes: [:]))
        let appRouting = makeAppRouting()
        appRouting.addRoute(bundleID: "com.example.safari", displayName: "Safari")
        appRouting.setDestination(.group(id: "g1"), for: "com.example.safari")

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: [], iconFor: iconFor, addableApps: [],
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )

        let route = try #require(snapshot.appRoutes.first { $0.bundleID == "com.example.safari" })
        #expect(route.destinationKind == "group")
        #expect(route.groupID == "g1")
        #expect(route.deviceID == nil, "a group id must never occupy the device slot")
        #expect(snapshot.groups.contains { $0.id == "g1" }, "the id the phone resolves against is in the snapshot")
    }

    /// The device arm keeps its own slot, and reports no group.
    @Test func aDeviceRouteReportsItsDeviceIDAndNoGroupID() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()
        appRouting.addRoute(bundleID: "com.example.music", displayName: "Music")
        appRouting.setDestination(.device(id: "speaker-b"), for: "com.example.music")

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: [], iconFor: iconFor, addableApps: [],
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )

        let route = try #require(snapshot.appRoutes.first { $0.bundleID == "com.example.music" })
        #expect(route.destinationKind == "device")
        #expect(route.deviceID == "speaker-b")
        #expect(route.groupID == nil)
    }

    // MARK: Connection fields (D9 full parity)

    /// Dropping `failureCause`, or sending `credentialKind` for a speaker that
    /// already has a stored password (or never sending it), turns it red;
    /// so does sending a password wait as `"failed"` or with a cause, or sending
    /// no `"onScreenCode"` credential kind for a code speaker with no pairing.
    @Test func connectionCarriesFailureHeadlineAndSuggestion() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        func build(storedPassword: Bool, awaitingPassword: Bool = false,
                   access: AirPlayAccess = .password, cause: ConnectionFailure.Cause? = nil) -> Snapshot {
            CompanionSnapshotBuilder.build(
                devices: backend.devices.map { device in
                    var device = device
                    if device.id == "speaker-b" {
                        device.airPlayAccess = access
                        device.hasStoredPassword = storedPassword
                        if awaitingPassword { device.connectionState = .awaitingPassword }
                        if let cause { device.connectionState = .failed(ConnectionFailure(cause: cause)) }
                    }
                    return device
                },
                groupController: controller, appRouting: appRouting,
                excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
                runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
                localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
                connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
                connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
                startBufferOptionsMs: defaultStartBufferOptionsMs
            )
        }
        let snapshot = build(storedPassword: false)
        let speakerB = try #require(snapshot.devices.first { $0.id == "speaker-b" })
        let failure = ConnectionFailure(cause: .refusedOrBusy)
        #expect(speakerB.connection.state == "failed")
        #expect(speakerB.connection.failureHeadline == failure.headline)
        #expect(speakerB.connection.failureSuggestion == failure.suggestion)
        #expect(speakerB.connection.failureCause == "refusedOrBusy")
        #expect(speakerB.connection.credentialKind == "password")

        // A device with no failure carries no headline/suggestion/cause.
        let local = try #require(snapshot.devices.first { $0.id == "local" })
        #expect(local.connection.state == "off")
        #expect(local.connection.failureHeadline == nil)
        #expect(local.connection.failureSuggestion == nil)
        #expect(local.connection.failureCause == nil)
        #expect(local.connection.credentialKind == nil)

        let stored = try #require(build(storedPassword: true).devices.first { $0.id == "speaker-b" })
        #expect(stored.connection.credentialKind == nil)

        let waiting = try #require(
            build(storedPassword: false, awaitingPassword: true).devices.first { $0.id == "speaker-b" })
        #expect(waiting.connection.state == "awaitingPassword")
        #expect(waiting.connection.credentialKind == "password")
        #expect(waiting.connection.access == "password")
        #expect(waiting.connection.failureHeadline == nil)
        #expect(waiting.connection.failureSuggestion == nil)
        #expect(waiting.connection.failureCause == nil)

        let code = try #require(
            build(storedPassword: false, access: .onScreenCode).devices.first { $0.id == "speaker-b" })
        #expect(code.connection.credentialKind == "onScreenCode")
        let paired = try #require(
            build(storedPassword: true, access: .onScreenCode).devices.first { $0.id == "speaker-b" })
        #expect(paired.connection.credentialKind == nil)
        let everyTime = try #require(
            build(storedPassword: false, access: .onScreenCodeEveryTime, cause: .codeEveryTimeUnsupported)
                .devices.first { $0.id == "speaker-b" })
        #expect(everyTime.connection.access == "onScreenCodeEveryTime")
        #expect(everyTime.connection.credentialKind == nil)
        #expect(everyTime.connection.failureCause == "codeEveryTimeUnsupported")
    }

    /// Dropping `access` from the `off` or `failed` state in
    /// `CompanionSnapshotBuilder.connectionInfo` turns it red.
    @Test func connectionCarriesTheSpeakersAccessKind() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices.map { device in
                var device = device
                device.airPlayAccess = device.id == "speaker-b" ? .password : .open
                return device
            },
            groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        let protected = try #require(snapshot.devices.first { $0.id == "speaker-b" })
        #expect(protected.connection.state == "failed")
        #expect(protected.connection.access == "password")
        let openSpeaker = try #require(snapshot.devices.first { $0.id == "local" })
        #expect(openSpeaker.connection.state == "off")
        #expect(openSpeaker.connection.access == "open")
    }

    // MARK: Passthrough fields

    @Test func passthroughFieldsReachTheSnapshotUnchanged() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: ["speaker-b": ["Some App"]],
            localFallbackActive: true, takeoverStatus: "taking over", serverName: "Owner's Mac",
            connectVolume: 42, connectVolumeMin: 5, connectVolumeMax: 100,
            startBufferMs: 1500, startBufferOptionsMs: [1000, 1500, 2250]
        )

        #expect(snapshot.serverName == "Owner's Mac")
        #expect(snapshot.liveRoutedAppNames == ["speaker-b": ["Some App"]])
        #expect(snapshot.localFallbackActive == true)
        #expect(snapshot.takeoverStatus == "taking over")
        // FIX-B2 finding 7a: not passed above, so the default must be the
        // safe "not double-pathed" reading, and passing true must survive.
        #expect(snapshot.systemDefaultIsAirPlayActive == false)
        #expect(snapshot.settings.connectVolume == 42)
        #expect(snapshot.settings.connectVolumeMin == 5)
        #expect(snapshot.settings.connectVolumeMax == 100)
        #expect(snapshot.settings.startBufferMs == 1500)
        #expect(snapshot.settings.startBufferOptionsMs == [1000, 1500, 2250])
        #expect(snapshot.devices.first { $0.id == "speaker-a" }?.iconSymbolName == "icon:speaker-a")
        // Not passed above: every device reads as from an older Mac, and the
        // two snapshot-level additions are empty.
        #expect(snapshot.devices.allSatisfy { $0.mixerVisibility == nil && $0.isVisibleInMixer == nil })
        #expect(snapshot.missingSpeakers == [])
        #expect(snapshot.note == nil)
    }

    /// Turns red if the builder stops copying `Device.model` onto the row, or
    /// invents one for a speaker that reported none — the phone's sync events
    /// read this to say which product a measurement was taken on, and a name
    /// must never end up in it.
    @Test func theSpeakersModelReachesTheSnapshotAndIsNeverInvented() async throws {
        let backend = try await makeBackend([
            Device(id: "speaker-m", name: "Den", kind: .homePod, model: "AudioAccessory5,1"),
            Device(id: "speaker-n", name: "Hall", kind: .sonos),
        ])
        let controller = makeGroupController(backend: backend)

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: makeAppRouting(),
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: [:],
            localFallbackActive: false, takeoverStatus: nil, serverName: "Owner's Mac",
            connectVolume: 42, connectVolumeMin: 0, connectVolumeMax: 100,
            startBufferMs: 200, startBufferOptionsMs: [200]
        )

        #expect(snapshot.devices.first { $0.id == "speaker-m" }?.model == "AudioAccessory5,1")
        #expect(snapshot.devices.first { $0.id == "speaker-n" }?.model == nil)
    }

    /// Turns red if `deviceState(for:)` stops reading the library record for
    /// `mixerVisibility`/`isVisibleInMixer`, or `build` drops, reorders or
    /// renames the missing speakers or the note it was handed.
    @Test func speakerVisibilityMissingSpeakersAndTheNoteReachTheSnapshot() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()
        let library = SpeakerLibraryController(store: SpeakerLibraryStore(directory: tempDirectory()),
                                               loadPersisted: false)
        library.update(liveDevices: backend.devices, groups: [])
        library.setVisibility(.hideWhenNotInUse, for: "speaker-b")

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs,
            speakerRecord: { library.record(for: $0.id) },
            missingSpeakers: [(id: "gone-2", name: "Garage", kind: "sonos"),
                              (id: "gone-1", name: "Attic", kind: nil)],
            note: (text: "Audiout isn't your Mac's output device.", severity: "warning")
        )

        let hidden = try #require(snapshot.devices.first { $0.id == "speaker-b" })
        #expect(hidden.mixerVisibility == "hideWhenNotInUse")
        #expect(hidden.isVisibleInMixer == false)
        let local = try #require(snapshot.devices.first { $0.id == "local" })
        #expect(local.mixerVisibility == "whenAvailable")
        #expect(local.isVisibleInMixer == true)
        #expect(snapshot.missingSpeakers == [MissingSpeakerState(id: "gone-1", name: "Attic", kind: nil),
                                             MissingSpeakerState(id: "gone-2", name: "Garage", kind: "sonos")])
        #expect(snapshot.note == NoteState(text: "Audiout isn't your Mac's output device.", severity: "warning"))
    }

    /// Turns red if `deviceState(for:)` stops matching the popover's sounding
    /// rule: Main Out membership or a live routed app, a connected session
    /// (This Mac counts at `.off`), the speaker's own mute, or Main Audio's
    /// mute for a member only.
    @Test func isPlayingNeedsAConnectedUnmutedMemberAndMainAudioUnmuted() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()
        controller.setDeviceSelected("speaker-a", true)
        controller.setDeviceSelected("speaker-b", true)
        try #require(controller.isMainOutMember("speaker-a") && controller.isMainOutMember("speaker-b"))

        func playing(_ devices: [Device], in controller: GroupController,
                     liveRoutedAppNames: [String: [String]] = [:]) -> [String: Bool?] {
            let snapshot = CompanionSnapshotBuilder.build(
                devices: devices, groupController: controller, appRouting: appRouting,
                excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
                runningRouted: noRunningRouted, liveRoutedAppNames: liveRoutedAppNames,
                localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
                connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
                connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
                startBufferOptionsMs: defaultStartBufferOptionsMs
            )
            return Dictionary(uniqueKeysWithValues: snapshot.devices.map { ($0.id, $0.isPlaying) })
        }
        let connected = [
            Device(id: "speaker-a", name: "Speaker A", kind: .sonos, connectionState: .connected),
            Device(id: "speaker-b", name: "Speaker B", kind: .homePod, connectionState: .connected),
        ]

        controller.setMuted(true, for: "speaker-b")
        let mixed = playing(connected, in: controller)
        #expect(mixed["speaker-a"] == true, "connected, unmuted member")
        #expect(mixed["speaker-b"] == false, "muted member")

        let unconnected = playing([Device(id: "speaker-a", name: "Speaker A", kind: .sonos,
                                          connectionState: .connecting)], in: controller)
        #expect(unconnected["speaker-a"] == false, "member not connected yet")

        controller.setMainOutMuted(true)
        let routedOnly = Device(id: "speaker-c", name: "Speaker C", kind: .sonos, connectionState: .connected)
        let mainMuted = playing(connected + [routedOnly], in: controller,
                                liveRoutedAppNames: ["speaker-c": ["Music"]])
        #expect(mainMuted["speaker-a"] == false, "Main Audio muted")
        #expect(mainMuted["speaker-c"] == true, "a live routed app plays whatever Main Audio does")

        let macOnly = makeGroupController(backend: backend)
        macOnly.setDeviceSelected("local", true)
        try #require(macOnly.isMainOutMember("local"))
        let mac = playing([Device(id: "local", name: "Mac", kind: .localMac, isLocalDevice: true)], in: macOnly)
        #expect(mac["local"] == true, "This Mac sits at .off while it plays Main Audio")
    }

    // MARK: Main Out target mapping

    @Test func mainOutStateReflectsSelectedDevicesOrGroupTarget() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        let selectedSnapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(selectedSnapshot.mainOut.kind == "selected")
        #expect(selectedSnapshot.mainOut.groupID == nil)

        try controller.saveGroup(Group(id: "g1", name: "Group 1", memberIDs: ["speaker-b"], memberVolumes: [:]))
        controller.setMainOut(.group(id: "g1"))
        let groupSnapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(groupSnapshot.mainOut.kind == "group")
        #expect(groupSnapshot.mainOut.groupID == "g1")
    }

    // MARK: Group mute mapping (same trap shape as device mute — GroupState.isMuted
    // must read GroupController.isGroupMuted, not a hardcoded default)

    @Test func groupStateIsMutedComesFromGroupControllerIsGroupMuted() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()
        try controller.saveGroup(Group(id: "g1", name: "Group 1", memberIDs: ["speaker-b"], memberVolumes: [:]))

        let before = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(before.groups.first { $0.id == "g1" }?.isMuted == false)

        controller.setGroupMuted(true, groupID: "g1")
        let after = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(after.groups.first { $0.id == "g1" }?.isMuted == true)
    }

    /// The group's own gain stage (volume decoupling) rides the snapshot as a
    /// stored value — never derived from members.
    @Test func groupStateCarriesTheGroupsOwnMasterVolume() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()
        try controller.saveGroup(Group(id: "g1", name: "Group 1", memberIDs: ["speaker-b"],
                                       memberVolumes: ["speaker-b": 20], masterVolume: 70))

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(snapshot.groups.first { $0.id == "g1" }?.masterVolume == 70)
    }

    // MARK: addableApps ordering (FIX-B2 finding 3 — array order is part of
    // Snapshot's Equatable, and `runningApplications` order is unspecified,
    // so an unsorted list defeats identical-snapshot suppression)

    @Test func addableAppsAreSortedByBundleIDRegardlessOfInputOrder() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor,
            addableApps: [
                (bundleID: "com.zebra.app", displayName: "Zebra"),
                (bundleID: "com.apple.Safari", displayName: "Safari"),
                (bundleID: "com.middle.app", displayName: "Middle"),
            ],
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(snapshot.addableApps.map(\.bundleID) ==
                ["com.apple.Safari", "com.middle.app", "com.zebra.app"])
    }

    // MARK: Size ceilings (FIX-A handoff — an over-1MB snapshot kills the
    // phone's connection deterministically, so the two running-app-scaled
    // lists carry documented caps applied deterministically post-sort)

    @Test func addableAppsAndLiveRoutedAppNamesAreCapped() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        let manyApps = (0..<(CompanionSnapshotBuilder.maxAddableApps + 50)).map {
            (bundleID: String(format: "com.app.%04d", $0), displayName: "App \($0)")
        }
        let manyNames = (0..<(CompanionSnapshotBuilder.maxLiveRoutedAppNamesPerDevice + 10)).map { "App \($0)" }

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor,
            addableApps: manyApps.shuffled(),
            runningRouted: noRunningRouted, liveRoutedAppNames: ["speaker-b": manyNames],
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        // Deterministic cut: the FIRST `maxAddableApps` in bundleID order,
        // regardless of input order — so a capped snapshot still suppresses
        // as identical between rebuilds.
        #expect(snapshot.addableApps.count == CompanionSnapshotBuilder.maxAddableApps)
        #expect(snapshot.addableApps.map(\.bundleID) ==
                manyApps.prefix(CompanionSnapshotBuilder.maxAddableApps).map(\.bundleID))
        #expect(snapshot.liveRoutedAppNames["speaker-b"] ==
                Array(manyNames.prefix(CompanionSnapshotBuilder.maxLiveRoutedAppNamesPerDevice)))
    }

    // MARK: systemDefaultIsAirPlayActive passthrough (FIX-B2 finding 7a)

    @Test func systemDefaultIsAirPlayActiveReachesTheSnapshot() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil,
            systemDefaultIsAirPlayActive: true, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(snapshot.systemDefaultIsAirPlayActive == true)
    }

    // MARK: Group member names (FIX-B2 finding 7b — the Groups tab must be
    // able to label a member that is not currently discovered)

    @Test func groupMemberNamesCoverOfflineMembersAndPreferLiveNames() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        // "ghost" is a saved member no longer discovered; "never-seen" has no
        // name anywhere. The caller's map also carries a STALE name for the
        // live speaker-b, which the live device list must override.
        try controller.saveGroup(Group(
            id: "g1", name: "Group 1",
            memberIDs: ["speaker-b", "ghost", "never-seen"], memberVolumes: [:]))

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil,
            knownDeviceNames: ["ghost": "Old Kitchen", "speaker-b": "Stale Name"],
            serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        let group = try #require(snapshot.groups.first { $0.id == "g1" })
        #expect(group.memberNames == ["speaker-b": "Speaker B", "ghost": "Old Kitchen"],
                "offline member keeps its last-known name; live name wins; unnamed member is absent")
    }

    /// A persisted group can list one member id twice. Turns red if memberNames
    /// is built with Dictionary(uniqueKeysWithValues:): the repeated key traps
    /// and the process dies.
    @Test func groupMemberNamesTolerateARepeatedMemberID() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        try controller.saveGroup(Group(
            id: "g1", name: "Group 1",
            memberIDs: ["dev-a", "dev-a"], memberVolumes: [:]))

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil,
            knownDeviceNames: ["dev-a": "Kitchen"],
            serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        let group = try #require(snapshot.groups.first { $0.id == "g1" })
        #expect(group.memberNames == ["dev-a": "Kitchen"])
    }

    // MARK: The Bluetooth clock verdict

    /// The Mac publishes a verdict and no number: `clockState` and `source`
    /// carry the report's raw values, `settleRemainingSeconds` goes over as
    /// nil, and a non-Bluetooth row carries none of them.
    @Test func aBluetoothRowCarriesTheClockVerdictAndTheSourceOntoTheWire() async throws {
        let backend = try await makeBackend([
            Device(id: "local", name: "Mac", kind: .localMac, isLocalDevice: true),
            Device(id: "bt-a", name: "Kitchen", kind: .bluetooth),
        ])
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs,
            alignmentFor: { device in
                guard device.kind == .bluetooth else { return nil }
                return BTSpeakerTimingReport(status: .tuned, source: .fromLastTime,
                                             clockState: .settling)
            }
        )
        let alignment = try #require(snapshot.devices.first { $0.id == "bt-a" }?.alignment)
        #expect(alignment.clockState == "settling")
        #expect(alignment.source == AlignmentSource.fromLastTime)
        #expect(alignment.settleRemainingSeconds == nil)
        #expect(snapshot.devices.first { $0.id == "local" }?.alignment == nil,
                "only Bluetooth rows ever carry an alignment")
    }

    /// The phone shows the Mac row's own number: the report's `delayMs` (trim
    /// plus measured latency, what the row prints as "286 ms") goes over as-is
    /// for a tuned speaker, and stays nil for one the row reads "Not set" on.
    /// Turns red if the builder stops copying `delayMs` onto the wire, which
    /// sends the phone back to showing only the last run's measured gap.
    @Test func aBluetoothRowCarriesTheRowsDelayOntoTheWireAndNilWhenNoneIsSet() async throws {
        let backend = try await makeBackend([
            Device(id: "local", name: "Mac", kind: .localMac, isLocalDevice: true),
            Device(id: "bt-tuned", name: "Move", kind: .bluetooth),
            Device(id: "bt-unset", name: "Flip", kind: .bluetooth),
        ])
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        let snapshot = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs,
            alignmentFor: { device in
                switch device.id {
                case "bt-tuned": return BTSpeakerTimingReport(status: .tuned, source: .measured, delayMs: 286)
                case "bt-unset": return BTSpeakerTimingReport(status: .notSet)
                default: return nil
                }
            }
        )
        #expect(snapshot.devices.first { $0.id == "bt-tuned" }?.alignment?.delayMs == 286)
        #expect(snapshot.devices.first { $0.id == "bt-unset" }?.alignment?.delayMs == nil)
    }

    /// Turns red if the published reference or its candidate list is filtered
    /// by Main Out membership again, if a non-local device enters the
    /// candidate list, or if the fallback default is dropped when the Mac
    /// exposes no hardware output.
    @Test func theReferenceIsTheMacsOwnOutputWhateverIsSelected() async throws {
        func alignment(of fleet: [Device], selecting ids: Set<String>) async throws
            -> DeviceState.AlignmentState {
            let backend = try await makeBackend(fleet)
            let controller = makeGroupController(backend: backend)
            for id in ids { controller.setDeviceSelected(id, true) }
            for device in fleet where !ids.contains(device.id) {
                controller.setDeviceSelected(device.id, false)
            }
            try #require(controller.selectedDeviceIDs == ids)
            let snapshot = CompanionSnapshotBuilder.build(
                devices: backend.devices, groupController: controller, appRouting: makeAppRouting(),
                excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
                runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
                localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
                connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
                connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
                startBufferOptionsMs: defaultStartBufferOptionsMs,
                alignmentFor: { $0.kind == .bluetooth ? BTSpeakerTimingReport(status: .tuned) : nil })
            return try #require(snapshot.devices.first { $0.id == "bt-a" }?.alignment)
        }
        let local = Device(id: "local", name: "Mac", kind: .localMac, isLocalDevice: true)
        let bt = Device(id: "bt-a", name: "Kitchen", kind: .bluetooth)
        let airPlay = Device(id: "airplay", name: "Lounge", kind: .homePod)

        let withMac = try await alignment(of: [local, bt, airPlay], selecting: ["bt-a"])
        #expect(withMac.referenceID == "local")
        #expect(withMac.referenceCandidateIDs == ["local"])

        let withoutMac = try await alignment(of: [bt, airPlay], selecting: ["bt-a", "airplay"])
        #expect(withoutMac.referenceID == "airplay")
        #expect(withoutMac.referenceCandidateIDs == [])
    }

    // MARK: The Mac's app version

    /// Turns red if the builder stops passing `macAppVersion` through to the
    /// snapshot, or starts inventing a value when the caller gives it none.
    @Test func macAppVersionIsAPassthroughAndDefaultsToNothing() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()

        let given = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs,
            macAppVersion: "1.3"
        )
        #expect(given.macAppVersion == "1.3")

        let omitted = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(omitted.macAppVersion == nil, "a caller with no version to give sends none")
    }

    // MARK: The Mac's licence state

    /// Red if any state maps to a different status or the hash stops matching
    /// the proof's `key_hash`.
    @Test func macLicenseMapsEveryLicenceStateToOneStatus() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 86_400
        let key = "AUDT-AAAAA-BBBBB-CCCCC-DDDDD"
        let h = "6f62d73e8c909255e4e316529181272822590cba0c8512748ac133d1ba141994"
        let settings = AppSettings(defaults: isolation.isolatedDefaults,
                                   licenseServerURL: URL(string: "https://license.example.com")!)
        let rows: [(String, (AppSettings) -> Void, MacLicense)] = [
            ("no key, no trial", { _ in }, MacLicense(status: .unlicensed)),
            ("local trial, no key", { TrialClock.start(settings: $0, now: now - day) },
             MacLicense(status: .trial, trialEndsAt: now + 13 * day)),
            ("active trial key", {
                $0.licenseKey = key; $0.licenseStatus = .active
                $0.trialStartedAt = now - day; $0.trialExpiresAt = now + 13 * day
            }, MacLicense(status: .trial, keyHash: h, trialEndsAt: now + 13 * day)),
            ("active trial key past its end", {
                $0.licenseKey = key; $0.licenseStatus = .active
                $0.trialStartedAt = now - day; $0.trialExpiresAt = now - 60
            }, MacLicense(status: .trialEnded, keyHash: h, trialEndsAt: now - 60)),
            ("trial key revoked as expired", {
                $0.licenseKey = key; $0.licenseStatus = .revoked; $0.licenseReason = "trial_expired"
            }, MacLicense(status: .trialEnded, keyHash: h)),
            ("paid key after a trial", {
                $0.licenseKey = key; $0.licenseStatus = .active; $0.trialStartedAt = now - 30 * day
            }, MacLicense(status: .active, keyHash: h)),
            ("refunded key", {
                $0.licenseKey = key; $0.licenseStatus = .revoked; $0.licenseReason = "refund"
            }, MacLicense(status: .revoked, keyHash: h)),
            ("unknown key", { $0.licenseKey = key; $0.licenseStatus = .unknown },
             MacLicense(status: .unlicensed, keyHash: h)),
            ("key with no verdict", { $0.licenseKey = key }, MacLicense(status: .unchecked, keyHash: h)),
            ("key typed in lower case, no verdict", { $0.licenseKey = "audt-aaaaa-bbbbb-ccccc-ddddd" },
             MacLicense(status: .unchecked, keyHash: h)),
            ("local trial ended, no key", { TrialClock.start(settings: $0, now: now - 15 * day) },
             MacLicense(status: .trialEnded, trialEndsAt: now - day)),
        ]
        for (name, setUp, expected) in rows {
            settings.licenseKey = nil
            setUp(settings)
            #expect(CompanionSnapshotBuilder.macLicense(settings: settings, now: now) == expected,
                    Comment(rawValue: name))
        }
    }

    /// Red if a running trial's recompute date were not its end, or a state the
    /// clock cannot change got one. It checks only the date: AppDelegate's
    /// timer that acts on it has no test (the app target has none).
    @Test func theLicenceIsRecomputedWhenARunningTrialEnds() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 86_400
        let key = "AUDT-AAAAA-BBBBB-CCCCC-DDDDD"
        let rows: [(String, (AppSettings) -> Void, Date?)] = [
            ("no key, no trial", { _ in }, nil),
            ("local trial, no key", { TrialClock.start(settings: $0, now: now - day) }, now + 13 * day),
            ("local trial ended, no key", { TrialClock.start(settings: $0, now: now - 15 * day) }, nil),
            ("active trial key", {
                $0.licenseKey = key; $0.licenseStatus = .active
                $0.trialStartedAt = now - day; $0.trialExpiresAt = now + 13 * day
            }, now + 13 * day),
            ("active trial key past its end", {
                $0.licenseKey = key; $0.licenseStatus = .active
                $0.trialStartedAt = now - day; $0.trialExpiresAt = now - 60
            }, nil),
            ("paid key", { $0.licenseKey = key; $0.licenseStatus = .active }, nil),
            ("refunded key", { $0.licenseKey = key; $0.licenseStatus = .revoked }, nil),
        ]
        for (name, setUp, expected) in rows {
            let settings = AppSettings(defaults: isolation.makeDefaults(),
                                       licenseServerURL: URL(string: "https://license.example.com")!)
            settings.licenseKey = nil
            setUp(settings)
            let license = CompanionSnapshotBuilder.macLicense(settings: settings, now: now)
            #expect(CompanionSnapshotBuilder.macLicenseRecomputeAt(license, now: now) == expected,
                    Comment(rawValue: name))
        }
    }

    /// Red if the builder stops passing `macLicense` through to the snapshot,
    /// or starts inventing one when the caller gives it none.
    @Test func macLicenseIsAPassthroughAndDefaultsToNothing() async throws {
        let backend = try await makeBackend()
        let controller = makeGroupController(backend: backend)
        let appRouting = makeAppRouting()
        let license = MacLicense(status: .active, keyHash: "ab12")

        let given = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs,
            macLicense: license
        )
        #expect(given.macLicense == license)

        let omitted = CompanionSnapshotBuilder.build(
            devices: backend.devices, groupController: controller, appRouting: appRouting,
            excludedBundleIDs: noExcludedBundleIDs, iconFor: iconFor, addableApps: noAddableApps,
            runningRouted: noRunningRouted, liveRoutedAppNames: noLiveRoutedAppNames,
            localFallbackActive: false, takeoverStatus: nil, serverName: defaultServerName,
            connectVolume: defaultConnectVolume, connectVolumeMin: defaultConnectVolumeMin,
            connectVolumeMax: defaultConnectVolumeMax, startBufferMs: defaultStartBufferMs,
            startBufferOptionsMs: defaultStartBufferOptionsMs
        )
        #expect(omitted.macLicense == nil, "a caller with no licence state to give sends none")
    }
}
