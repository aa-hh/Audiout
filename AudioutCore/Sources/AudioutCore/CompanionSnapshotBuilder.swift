// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation
import AudioutProtocol

/// Pure mapper from the existing controllers' live state to the wire
/// `AudioutProtocol.Snapshot` the companion iPhone app renders
/// (PLAN-COMPANION-APP.md T3). No AppKit import — `AudioutCore` stays
/// AppKit-free (see `AudioutCore/AGENTS.md`); anything that would otherwise
/// need `NSImage`/`DeviceIconController` (AppKit-importing, lives in
/// `AudioutSharedUI`) is taken as the injected `iconFor` closure instead.
///
/// `build(...)` never mutates anything it's handed — it only reads. The
/// coordinating layer (`AppDelegate`, T7) calls this after any change that
/// could affect the snapshot and broadcasts the result.
public enum CompanionSnapshotBuilder {

    // MARK: Size ceilings (FIX-A handoff — snapshot bounding is builder-side)
    //
    // The iOS client caps inbound frames at 1 MB (`CompanionServer.
    // iosInboundCapBytes`); an over-cap snapshot deterministically kills the
    // phone's connection, which then reconnect-loops on the same snapshot.
    // Everything else in the snapshot is bounded by reality (device fleet) or
    // by the dispatcher's input caps — only these two lists scale with the
    // Mac's running-app count, so they get documented ceilings. Truncation is
    // deterministic (sorted prefix / stable prefix), so a capped snapshot
    // still compares Equatable-identical between rebuilds and the server's
    // identical-snapshot suppression keeps working.

    /// Ceiling on `Snapshot.addableApps` — applied AFTER the bundleID sort,
    /// so which apps survive the cut is stable. ~100 bytes per entry keeps
    /// even the cap far under the frame budget; no real Mac runs anywhere
    /// near this many `.regular` apps.
    public static let maxAddableApps = 100

    /// Ceiling on names per device in `Snapshot.liveRoutedAppNames`
    /// (stable prefix of the backend's confirmed-streaming list).
    public static let maxLiveRoutedAppNamesPerDevice = 20

    /// The Mac's licence state for the phone. Unsigned and used for wording
    /// only; the phone never unlocks on it. Reads the keychain, so the
    /// coordinator caches it.
    public static func macLicense(settings: AppSettings, now: Date = Date()) -> MacLicense {
        let keyHash = settings.licenseKey.flatMap(LicenseValidator.canonicalKey).map {
            SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        switch settings.licenseStatus {
        case .active:
            guard let expiresAt = settings.trialExpiresAt else {
                return MacLicense(status: .active, keyHash: keyHash)
            }
            return MacLicense(status: now < expiresAt ? .trial : .trialEnded,
                              keyHash: keyHash, trialEndsAt: expiresAt)
        case .revoked:
            if settings.licenseReason == "trial_expired" {
                return MacLicense(status: .trialEnded, keyHash: keyHash, trialEndsAt: settings.trialExpiresAt)
            }
            return MacLicense(status: .revoked, keyHash: keyHash)
        case .unknown, .invalid:
            return MacLicense(status: .unlicensed, keyHash: keyHash)
        case nil:
            switch TrialClock.state(settings: settings, now: now) {
            case .active(_, let expiresAt, _):
                return MacLicense(status: .trial, keyHash: keyHash, trialEndsAt: expiresAt)
            case .expired(let expiresAt):
                return MacLicense(status: .trialEnded, keyHash: keyHash, trialEndsAt: expiresAt)
            case .none:
                return MacLicense(status: settings.hasLicenseKey ? .unchecked : .unlicensed, keyHash: keyHash)
            }
        }
    }

    /// When `license`, computed by ``macLicense(settings:now:)``, next changes
    /// with nothing but the clock moving: the end of a running trial. Nil for
    /// every other state, which changes only when the stored licence does.
    /// Takes the computed licence rather than settings so callers read the
    /// keychain once.
    public static func macLicenseRecomputeAt(_ license: MacLicense, now: Date = Date()) -> Date? {
        guard license.status == .trial, let end = license.trialEndsAt, end > now else { return nil }
        return end
    }

    /// - Parameters:
    ///   - devices: the live device list (already resolved by the caller —
    ///     this mapper never talks to a backend directly).
    ///   - groupController: source of truth for every group/Main-Out/mute
    ///     query below. **Trap:** `DeviceState.isSelected`/`isMainOutMember`/
    ///     `isMuted` MUST read `groupController.isSpeakerSelected(_:)` /
    ///     `.isMainOutMember(_:)` / `.isMuted(_:)` — never the passthrough
    ///     `Device.isSelected`/`Device.isMuted`, which the backend seam
    ///     leaves at their construction-time defaults and which disagree with
    ///     the controller-level notion (see `GroupController.swift`'s doc
    ///     comments on `isSpeakerSelected`/`isMainOutMember`/`setMuted`).
    ///     `DeviceState.volume` is the raw `Device.volume` with ONE overlay —
    ///     the Mac's own row under `localRowDrivesMain` reads the master (see
    ///     `deviceState(for:groupController:iconFor:)`).
    ///   - appRouting: source of the per-app redirect table.
    ///   - excludedBundleIDs: apps on the exclusion denylist
    ///     (`ExcludedAppsController.excludedBundleIDs`). **Trap:** an excluded
    ///     bundle ID must never appear in the returned `addableApps` or
    ///     `appRoutes`, even if the caller's raw `addableApps`/`appRouting`
    ///     input still names it (the coordinating layer is expected to prune
    ///     routes on exclusion, but this is the last-line guarantee).
    ///   - iconFor: resolves a device's display icon, including any Mac-side
    ///     override (`DeviceIconController.symbolName(for:)` on the caller's
    ///     side) — injected because that type imports AppKit.
    ///   - addableApps: candidate running apps the phone may offer to add a
    ///     route for (already computed by the caller from the running-app
    ///     list minus already-routed apps); this function still filters
    ///     `excludedBundleIDs` out of it. Plain `(bundleID, displayName)`
    ///     tuples rather than the wire `Snapshot.AddableApp` type, so this
    ///     file is the only place in `AudioutCore` that needs to
    ///     `import AudioutProtocol` (the test target doesn't otherwise).
    ///   - runningRouted: bundle IDs of ALREADY-ROUTED apps that are
    ///     currently running, backing each `AppRouteState.isRunning`.
    ///   - liveRoutedAppNames: passthrough to `Snapshot.liveRoutedAppNames`.
    ///   - localFallbackActive: passthrough to `Snapshot.localFallbackActive`.
    ///   - takeoverStatus: passthrough to `Snapshot.takeoverStatus`.
    ///   - systemDefaultIsAirPlayActive: passthrough to
    ///     `Snapshot.systemDefaultIsAirPlayActive` (FIX-B2 finding 7a — the
    ///     caller caches it from `BackendEvent.systemDefaultIsAirPlayActive`
    ///     like `localFallbackActive`).
    ///   - knownDeviceNames: last-known display name per `Device.id`,
    ///     INCLUDING devices no longer discovered (FIX-B2 finding 7b — the
    ///     caller keeps names across `deviceRemoved`). Backs each
    ///     `GroupState.memberNames` so the phone can label an offline group
    ///     member; the live `devices` list's names win over this map.
    ///   - serverName: passthrough to `Snapshot.serverName`.
    ///   - connectVolume/connectVolumeMin/connectVolumeMax/startBufferMs/
    ///     startBufferOptionsMs: the Mac-authoritative settings slice —
    ///     passed through as-is so the phone always renders the Mac's
    ///     current range/options (`Snapshot.settings`).
    ///   - alignmentFor: what the Mac publishes about a Bluetooth device's
    ///     timing (`BTSpeakerTiming.report(uid:)` on the caller's side,
    ///     because the store and the connect edges live in the backend). `nil` — the default, and every non-native backend
    ///     — leaves `DeviceState.alignment` unset, which the phone reads as
    ///     "not reported". The reference half of that wire struct is NOT
    ///     injected: it is a function of the whole live device list, so
    ///     ``alignmentReferenceID(forTarget:among:isAudible:)`` computes it
    ///     here and the phone's CTA and the Mac's staging can never disagree
    ///     about which speaker a run would measure against.
    ///   - speakerRecord: the speaker library's record for a device
    ///     (`SpeakerLibraryController.record(for:)` on the caller's side),
    ///     backing each `DeviceState.mixerVisibility` and `isVisibleInMixer`.
    ///     `nil` leaves both unset, which the phone reads as an older Mac.
    ///   - missingSpeakers: the speakers the Mac remembers but cannot find
    ///     right now, backing `Snapshot.missingSpeakers`; sorted by id here.
    ///   - note: the Mac's note slot, backing `Snapshot.note`; `severity` is
    ///     `"info"` or `"warning"`.
    ///   - macAppVersion: passthrough to `Snapshot.macAppVersion`, the Mac
    ///     app's `CFBundleShortVersionString`. `nil` from a dev run with no
    ///     bundle to read; the phone only names it in a problem report.
    ///   - macLicense: passthrough to `Snapshot.macLicense`.
    public static func build(
        devices: [Device],
        groupController: GroupController,
        appRouting: AppRoutingController,
        excludedBundleIDs: Set<String>,
        iconFor: (Device) -> String,
        addableApps: [(bundleID: String, displayName: String)],
        runningRouted: Set<String>,
        liveRoutedAppNames: [String: [String]],
        localFallbackActive: Bool,
        takeoverStatus: String?,
        systemDefaultIsAirPlayActive: Bool = false,
        knownDeviceNames: [String: String] = [:],
        serverName: String,
        connectVolume: Int,
        connectVolumeMin: Int,
        connectVolumeMax: Int,
        startBufferMs: Int,
        startBufferOptionsMs: [Int],
        alignmentFor: (Device) -> BTSpeakerTimingReport? = { _ in nil },
        speakerRecord: (Device) -> SpeakerPresentationRecord? = { _ in nil },
        missingSpeakers: [(id: String, name: String, kind: String?)] = [],
        note: (text: String, severity: String)? = nil,
        macAppVersion: String? = nil,
        macLicense: MacLicense? = nil
    ) -> Snapshot {
        let deviceStates = devices.map { device in
            deviceState(for: device, groupController: groupController, iconFor: iconFor,
                        alignment: alignmentState(for: device, among: devices,
                                                  groupController: groupController,
                                                  alignmentFor: alignmentFor),
                        record: speakerRecord(device),
                        hasLiveApps: !(device.isLocalDevice
                            ? appRouting.routedAppNames(for: device.id, isLocalDevice: true)
                            : liveRoutedAppNames[device.id] ?? []).isEmpty)
        }

        // Live names win over the caller's last-known map — a rename arriving
        // via `deviceUpdated` must not be shadowed by a stale cached name.
        var deviceNames = knownDeviceNames
        for device in devices { deviceNames[device.id] = device.name }

        let groupStates = groupController.groups.map { group in
            GroupState(
                id: group.id,
                name: group.name,
                memberIDs: group.memberIDs,
                memberVolumes: group.memberVolumes,
                iconSymbolName: group.iconSymbolName,
                isMuted: groupController.isGroupMuted(group.id),
                // FIX-B2 finding 7b: names for members that are NOT currently
                // discovered come from `knownDeviceNames`; a member with no
                // known name at all is simply absent from the map.
                // A persisted group can repeat a member id; keep the first.
                memberNames: Dictionary(group.memberIDs.compactMap { id in
                    deviceNames[id].map { (id, $0) }
                }, uniquingKeysWith: { first, _ in first }),
                // The group's own gain stage (volume decoupling): a stored
                // value, not derived from members.
                masterVolume: group.masterVolume
            )
        }

        let appRouteStates = appRouting.appRoutes
            .filter { !excludedBundleIDs.contains($0.bundleID) }
            .map { route -> AppRouteState in
                let (kind, deviceID, groupID) = destination(route.destination)
                return AppRouteState(
                    bundleID: route.bundleID,
                    displayName: route.displayName,
                    destinationKind: kind,
                    deviceID: deviceID,
                    groupID: groupID,
                    volume: route.volume,
                    isRunning: runningRouted.contains(route.bundleID)
                )
            }

        return Snapshot(
            serverName: serverName,
            devices: deviceStates,
            mainOut: mainOutState(groupController.mainOut),
            mainOutMasterVolume: groupController.mainOutMasterVolume,
            mainOutMuted: groupController.isMainOutMuted,
            groups: groupStates,
            activeGroupID: groupController.activeGroupID,
            appRoutes: appRouteStates,
            liveRoutedAppNames: liveRoutedAppNames.mapValues {
                $0.count > maxLiveRoutedAppNamesPerDevice
                    ? Array($0.prefix(maxLiveRoutedAppNamesPerDevice)) : $0
            },
            // Sorted by bundleID (FIX-B2 finding 3): `runningApplications`
            // order is documented as unspecified, and array order is part of
            // `Snapshot`'s Equatable — an order flap would defeat the
            // server's identical-snapshot suppression AND reshuffle the
            // phone's add-app list under the user's finger.
            addableApps: addableApps
                .filter { !excludedBundleIDs.contains($0.bundleID) }
                .sorted { $0.bundleID < $1.bundleID }
                .prefix(maxAddableApps)
                .map { Snapshot.AddableApp(bundleID: $0.bundleID, displayName: $0.displayName) },
            localFallbackActive: localFallbackActive,
            takeoverStatus: takeoverStatus,
            systemDefaultIsAirPlayActive: systemDefaultIsAirPlayActive,
            // Sorted by id for the same Equatable-stability reason as
            // `addableApps` above.
            missingSpeakers: missingSpeakers
                .sorted { $0.id < $1.id }
                .map { MissingSpeakerState(id: $0.id, name: $0.name, kind: $0.kind) },
            note: note.map { NoteState(text: $0.text, severity: $0.severity) },
            macAppVersion: macAppVersion,
            macLicense: macLicense,
            settings: SettingsState(
                connectVolume: connectVolume,
                connectVolumeMin: connectVolumeMin,
                connectVolumeMax: connectVolumeMax,
                startBufferMs: startBufferMs,
                startBufferOptionsMs: startBufferOptionsMs
            )
        )
    }

    /// The Mac's own hardware outputs a sync-calibration run for `targetID`
    /// may be measured against, in list order. The phone shows a picker only
    /// when this holds more than one entry.
    public static func alignmentReferenceCandidateIDs(
        forTarget targetID: String,
        among devices: [Device]
    ) -> [String] {
        devices.filter { $0.id != targetID && $0.isAvailable && $0.isLocalDevice }.map(\.id)
    }

    /// The speaker a sync-calibration run for `targetID` is measured against
    /// by default, or `nil` when there is nothing usable — which is what turns
    /// the phone's "Fix timing" CTA off.
    ///
    /// Mirrors the Mac wizard's own rule
    /// (`PopoverController.btWizardDefaultReference`): the Mac's own hardware
    /// output first; else, when exactly one other speaker is audible, that
    /// one; else the first. Cast is never offered — a Cast receiver plays
    /// seconds behind live, which no ±500 ms correction can resolve against.
    ///
    /// Nothing here asks what is playing: `CompanionCoordinator` selects the
    /// comparison output and the target for the run itself, so the choice
    /// never depends on what is selected. `isAudible` only breaks the tie in
    /// the fallback and must be `GroupController.isMainOutMember(_:)`, the
    /// group-aware read.
    public static func alignmentReferenceID(
        forTarget targetID: String,
        among devices: [Device],
        isAudible: (String) -> Bool
    ) -> String? {
        if let local = alignmentReferenceCandidateIDs(forTarget: targetID, among: devices).first {
            return local
        }
        let fallback = devices.filter { $0.id != targetID && $0.isAvailable && !$0.isCast }
        let audible = fallback.filter { isAudible($0.id) }
        if audible.count == 1 { return audible[0].id }
        return fallback.first?.id
    }

    /// The wire alignment struct for one device: the caller's timing report
    /// plus the reference this builder computes. `nil` for every non-Bluetooth
    /// device, and for a Bluetooth one the caller has no report for.
    private static func alignmentState(
        for device: Device,
        among devices: [Device],
        groupController: GroupController,
        alignmentFor: (Device) -> BTSpeakerTimingReport?
    ) -> DeviceState.AlignmentState? {
        guard device.kind == .bluetooth, let report = alignmentFor(device) else { return nil }
        return DeviceState.AlignmentState(
            status: report.status.rawValue,
            staleReason: report.staleReason,
            referenceID: alignmentReferenceID(
                forTarget: device.id, among: devices,
                isAudible: groupController.isMainOutMember),
            referenceCandidateIDs: alignmentReferenceCandidateIDs(
                forTarget: device.id, among: devices),
            settleRemainingSeconds: report.settleRemainingSeconds,
            clockState: report.clockState.rawValue,
            source: report.source?.rawValue,
            delayMs: report.delayMs)
    }

    private static func deviceState(
        for device: Device,
        groupController: GroupController,
        iconFor: (Device) -> String,
        alignment: DeviceState.AlignmentState?,
        record: SpeakerPresentationRecord?,
        hasLiveApps: Bool
    ) -> DeviceState {
        let isMember = groupController.isMainOutMember(device.id)
        // The popover's sounding-row rule (`PopoverController.refreshCardHeaderLiveness`
        // with `drawsConnected`) is the reference, and a change there must change this too.
        let connectedForPlayback = device.connectionState == .connected
            || (device.isLocalDevice && device.isAvailable && device.connectionState == .off
                && (isMember || hasLiveApps))
        let isPlaying = (isMember || hasLiveApps) && connectedForPlayback
            && !groupController.isMuted(device.id)
            && (isMember ? !groupController.isMainOutMuted : true)
        return DeviceState(
            id: device.id,
            name: device.name,
            kind: device.kind.rawValue,
            iconSymbolName: iconFor(device),
            isAvailable: device.isAvailable,
            supportsAirPlay2: device.supportsAirPlay2,
            isLocalDevice: device.isLocalDevice,
            // Passthrough overlay, mirroring `PopoverController.applySelectionState`:
            // with no real output behind the current Main Out target, the Mac's row
            // WRITES Main (`setMemberVolume` redirects a local-row write to
            // `setMainOutMasterVolume`), so it has to READ Main too. Without this the
            // phone showed the Mac's stored fader for a row whose slider moved the
            // master — a different number from the Mac's own row for the same thing.
            // The stored fader underneath is deliberately untouched: it is what the
            // row goes back to showing the moment an AirPlay device joins.
            volume: device.isLocalDevice && groupController.localRowDrivesMain
                ? groupController.mainOutMasterVolume : device.volume,
            isMuted: groupController.isMuted(device.id),
            isSelected: groupController.isSpeakerSelected(device.id),
            isMainOutMember: groupController.isMainOutMember(device.id),
            connection: connectionInfo(device),
            alignment: alignment,
            mixerVisibility: record?.visibility.rawValue,
            isVisibleInMixer: record?.isVisibleInMixer,
            isPlaying: isPlaying,
            model: device.model
        )
    }

    /// `credentialKind` is `"password"` in every state while a password
    /// speaker has none on file, and `"onScreenCode"` while a speaker that
    /// shows a code has no pairing on file, so the phone can offer to enter one.
    /// An every-time code receiver takes no code (`.codeEveryTimeUnsupported`), so it has none.
    /// A password wait is `"awaitingPassword"` with no failure fields: it is
    /// not a failure; a refused password is `"failed"` with its cause.
    private static func connectionInfo(_ device: Device) -> DeviceState.ConnectionInfo {
        let credentialKind: String?
        switch device.airPlayAccess {
        case .password where !device.hasStoredPassword: credentialKind = "password"
        case .onScreenCode where !device.hasStoredPassword: credentialKind = "onScreenCode"
        default: credentialKind = nil
        }
        let access = device.airPlayAccess.rawValue
        switch device.connectionState {
        case .off:
            return DeviceState.ConnectionInfo(state: "off", credentialKind: credentialKind, access: access)
        case .connecting:
            return DeviceState.ConnectionInfo(state: "connecting", credentialKind: credentialKind, access: access)
        case .connected:
            return DeviceState.ConnectionInfo(state: "connected", credentialKind: credentialKind, access: access)
        case .reconnecting:
            return DeviceState.ConnectionInfo(state: "reconnecting", credentialKind: credentialKind, access: access)
        case .awaitingPassword:
            return DeviceState.ConnectionInfo(state: "awaitingPassword", credentialKind: credentialKind, access: access)
        case .failed(let failure):
            return DeviceState.ConnectionInfo(
                state: "failed",
                failureHeadline: failure.headline,
                failureSuggestion: failure.suggestion,
                failureCause: String(describing: failure.cause),
                credentialKind: credentialKind,
                access: access
            )
        }
    }

    private static func mainOutState(_ target: MainOutTarget) -> MainOutState {
        switch target {
        case .selectedDevices: return MainOutState(kind: "selected")
        case .group(let id):   return MainOutState(kind: "group", groupID: id)
        }
    }

    /// Flattens `AppRouteDestination` to the wire kind plus whichever id that
    /// kind uses — same idiom `AppRouteStore.PersistedRoute` already uses on
    /// disk, and the reason the two ids sit in separate slots: a group id read
    /// as a device id resolves against the device list and renders as a
    /// missing device.
    private static func destination(
        _ destination: AppRouteDestination
    ) -> (kind: String, deviceID: String?, groupID: String?) {
        switch destination {
        case .noRedirect:     return ("noRedirect", nil, nil)
        case .currentDevice:  return ("currentDevice", nil, nil)
        case .device(let id): return ("device", id, nil)
        case .group(let id):  return ("group", nil, id)
        }
    }
}
