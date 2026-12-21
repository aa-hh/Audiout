// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import CoreAudio
import Testing
@testable import AudioutCore

/// Coverage for the fast-path gate `CoreAudioTonePermissionProbe.runProbe()`
/// uses to decide whether it can trust a fast `.granted` TCC read or must run
/// the audible functional probe again (T8).
///
/// WHY THIS EXISTS: a stale, cdhash-pinned TCC grant can read `.granted` for a
/// rebuilt binary that macOS will actually refuse to honor — Settings shows
/// "on," capture silently fails. `functionalGrantProbe()` is the self-test
/// that catches this for real, but it plays an audible ~440 Hz tone, so it
/// can't run on every check. `shouldRunFunctionalProbe(tccStatus:storedIdentity:currentIdentity:)`
/// is the pure decision the fast path is gated on — asserted directly here,
/// with no Core Audio, no TCC, no tone, mirroring how
/// `SystemAudioCaptureTCCTests` covers `combine(audio:screen:)` in isolation.
///
/// `@available` sits on each `@Test` (not the `@Suite` type) because the
/// `Suite` macro rejects a type-level `@available` — the same convention
/// `NativeCaptureCoordinatorTests` uses for its own 14.2+ cases.
@Suite struct AudioCapturePermissionProbeTests {

    // MARK: - .denied is out of scope (short-circuited by the caller)

    /// `.denied` never reaches this function in `runProbe()` — it's handled
    /// before the identity comparison — but the function's own contract still
    /// says "run the probe" for it, so a caller that mistakenly routed denied
    /// through here fails safe rather than trusting a denial as a skip signal.
    @available(macOS 14.2, *)
    @Test func deniedStatus_stillSaysRunTheProbe() {
        #expect(CoreAudioTonePermissionProbe.shouldRunFunctionalProbe(
            tccStatus: .denied, storedIdentity: "same", currentIdentity: "same"))
    }

    // MARK: - .undetermined / nil always need the functional probe

    @available(macOS 14.2, *)
    @Test func undeterminedStatus_alwaysRunsTheFunctionalProbe() {
        #expect(CoreAudioTonePermissionProbe.shouldRunFunctionalProbe(
            tccStatus: .undetermined, storedIdentity: "same", currentIdentity: "same"))
    }

    @available(macOS 14.2, *)
    @Test func noTCCReadAtAll_alwaysRunsTheFunctionalProbe() {
        #expect(CoreAudioTonePermissionProbe.shouldRunFunctionalProbe(
            tccStatus: nil, storedIdentity: "same", currentIdentity: "same"))
    }

    // MARK: - .granted: gated on identity match — the actual bug fix

    /// The fast path: TCC says granted AND the running binary is the exact one
    /// that already proved it out loud. No tone plays.
    @available(macOS 14.2, *)
    @Test func granted_unchangedIdentity_takesTheFastPath() {
        #expect(!CoreAudioTonePermissionProbe.shouldRunFunctionalProbe(
            tccStatus: .granted, storedIdentity: "cdhash-abc", currentIdentity: "cdhash-abc"))
    }

    /// The bug this task fixes: TCC says granted, but the binary running now
    /// is NOT the one that proved it (a rebuild). Must re-run the functional
    /// probe rather than trusting the stale grant.
    @available(macOS 14.2, *)
    @Test func granted_changedIdentity_runsTheFunctionalProbe() {
        #expect(CoreAudioTonePermissionProbe.shouldRunFunctionalProbe(
            tccStatus: .granted, storedIdentity: "cdhash-old", currentIdentity: "cdhash-new"))
    }

    /// No fingerprint has ever been proven yet (first launch after this fix
    /// ships, or a `.granted` reached from some path that never latched one).
    /// Must not trust the fast path on an absent proof.
    @available(macOS 14.2, *)
    @Test func granted_noStoredIdentity_runsTheFunctionalProbe() {
        #expect(CoreAudioTonePermissionProbe.shouldRunFunctionalProbe(
            tccStatus: .granted, storedIdentity: nil, currentIdentity: "cdhash-new"))
    }

    /// The mirror case: a stored identity exists but the CURRENT read failed
    /// (unsigned build, API error). Can't prove a match against nothing, so
    /// this must not silently take the fast path.
    @available(macOS 14.2, *)
    @Test func granted_noCurrentIdentity_runsTheFunctionalProbe() {
        #expect(CoreAudioTonePermissionProbe.shouldRunFunctionalProbe(
            tccStatus: .granted, storedIdentity: "cdhash-old", currentIdentity: nil))
    }

    @available(macOS 14.2, *)
    @Test func granted_bothIdentitiesNil_runsTheFunctionalProbe() {
        #expect(CoreAudioTonePermissionProbe.shouldRunFunctionalProbe(
            tccStatus: .granted, storedIdentity: nil, currentIdentity: nil))
    }

    // MARK: - Tap peak scan

    /// Turns red if `tapPeak` counts the output sub-device's own input (mic)
    /// buffer, which reads room noise as a granted capture.
    @available(macOS 14.2, *)
    @Test func micNoiseBesideSilentTap_readsZeroPeak_inEitherStreamOrder() {
        let mic = (channels: UInt32(1), samples: [Float](repeating: 0.03, count: 512))
        let tap = (channels: UInt32(2), samples: [Float](repeating: 0, count: 1024))
        #expect(Self.tapPeak(of: [mic, tap], subDeviceInputChannels: [1]) == 0)
        #expect(Self.tapPeak(of: [tap, mic], subDeviceInputChannels: [1]) == 0)
    }

    /// Turns red if `tapPeak` scans the sub-device's buffers instead of the
    /// tap's, which reads a real grant as denied.
    @available(macOS 14.2, *)
    @Test func toneInTap_isRead_whenSubDeviceMicIsSilent_inEitherStreamOrder() {
        let mic = (channels: UInt32(1), samples: [Float](repeating: 0, count: 512))
        let tap = (channels: UInt32(2), samples: [Float](repeating: 0.1, count: 1024))
        #expect(Self.tapPeak(of: [mic, tap], subDeviceInputChannels: [1]) == Float(0.1))
        #expect(Self.tapPeak(of: [tap, mic], subDeviceInputChannels: [1]) == Float(0.1))
    }

    /// Turns red if `tapPeak` drops a buffer when the channel layout cannot
    /// tell the tap from the sub-device, which could hide the tone and read a
    /// real grant as denied.
    @available(macOS 14.2, *)
    @Test func layoutThatDoesNotSingleOutTheTap_scansEveryBuffer() {
        let silentStereo = (channels: UInt32(2), samples: [Float](repeating: 0, count: 1024))
        let toneStereo = (channels: UInt32(2), samples: [Float](repeating: 0.1, count: 1024))
        let silentMono = (channels: UInt32(1), samples: [Float](repeating: 0, count: 512))
        #expect(Self.tapPeak(of: [silentStereo, toneStereo], subDeviceInputChannels: [2]) == Float(0.1))
        #expect(Self.tapPeak(of: [toneStereo, silentStereo], subDeviceInputChannels: [2]) == Float(0.1))
        #expect(Self.tapPeak(of: [toneStereo], subDeviceInputChannels: []) == Float(0.1))
        #expect(Self.tapPeak(of: [silentMono, toneStereo], subDeviceInputChannels: [4]) == Float(0.1))
    }

    /// Builds an AudioBufferList over `buffers` (each sample array kept alive
    /// for the whole call) and returns `tapPeak` of it.
    @available(macOS 14.2, *)
    private static func tapPeak(
        of buffers: [(channels: UInt32, samples: [Float])],
        subDeviceInputChannels: [UInt32]
    ) -> Float {
        let storage = buffers.map { $0.samples }
        let abl = AudioBufferList.allocate(maximumBuffers: buffers.count)
        defer { free(abl.unsafeMutablePointer) }
        return fill(abl, from: storage, channels: buffers.map { $0.channels }, at: 0) {
            CoreAudioTonePermissionProbe.tapPeak(in: abl, subDeviceInputChannels: subDeviceInputChannels)
        }
    }

    /// Points `abl[index...]` at `storage[index...]` one nested
    /// `withUnsafeMutableBufferPointer` at a time, so every pointer is valid
    /// when `body` runs.
    private static func fill(
        _ abl: UnsafeMutableAudioBufferListPointer,
        from storage: [[Float]],
        channels: [UInt32],
        at index: Int,
        body: () -> Float
    ) -> Float {
        guard index < storage.count else { return body() }
        var samples = storage[index]
        return samples.withUnsafeMutableBufferPointer { pointer in
            abl[index] = AudioBuffer(
                mNumberChannels: channels[index],
                mDataByteSize: UInt32(pointer.count * MemoryLayout<Float>.size),
                mData: pointer.baseAddress)
            return fill(abl, from: storage, channels: channels, at: index + 1, body: body)
        }
    }
}
