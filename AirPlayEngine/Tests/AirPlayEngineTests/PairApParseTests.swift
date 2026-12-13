// Malformed pairing replies fed through pair_ap's public client API.
//
// pair_setup_response1() hands the speaker's reply to pair_homekit.c's
// message_process(), which parses it with pair_tlv_parse() and then checks
// for an Error entry, so one entry point reaches all three defects pair_ap
// 1.2 fixed: a zero-length entry that made the parser loop forever on the
// engine thread, a truncated entry it read past the end of, and an empty
// Error entry whose missing value it dereferenced.
//
// Nested under `SerializedEngineState`: engine_crypto_init() is libgcrypt's
// process-global one-time init (ShimUnitTests has the full story).

import Foundation
import Testing
import CAirPlayEngine

/// Runs one client setup-response-1 step over `bytes` and returns the error
/// message pair_ap set, or nil if the step succeeded or no context was made.
private func setupResponse1Errmsg(_ bytes: [UInt8]) -> String? {
    guard engine_crypto_init() == 0,
          let ctx = pair_setup_new(PAIR_CLIENT_HOMEKIT_TRANSIENT, nil, nil, nil, nil)
    else { return nil }
    defer { pair_setup_free(ctx) }

    let ret = bytes.withUnsafeBufferPointer { pair_setup_response1(ctx, $0.baseAddress, $0.count) }
    guard ret < 0, let msg = pair_setup_errmsg(ctx) else { return nil }
    return String(cString: msg)
}

extension SerializedEngineState {

    @Suite struct PairApParseTests {

        // Both replies hold a zero-length entry, so both run in a child
        // process with a hang ceiling: a regression there must fail the test,
        // not freeze the run.
        // Turns red if pair_tlv_parse() loses the `i += 2` step past a
        // zero-length entry (it loops forever on either reply and the alarm
        // kills the child), or the `error->size == 0` branch leaves
        // message_process() (it dereferences the empty Error entry's NULL
        // value and the child crashes).
        @Test func zeroLengthEntriesParseAndReturn() async {
            await #expect(processExitsWith: .success) {
                alarm(10) // real-time-ok: hang ceiling for a parser that must return
                // A zero-length State entry parses; the step then fails only
                // because the reply has no public key.
                let state = setupResponse1Errmsg([0x06, 0x00])
                let error = setupResponse1Errmsg([0x06, 0x01, 0x02, 0x07, 0x00])
                exit(state == "Setup response 1: Missing or invalid public key"
                     && error == "Device returned an empty error" ? 0 : 1)
            }
        }

        // Turns red if the `chunk_size > length - i - 2` check leaves
        // pair_tlv_parse(): it copies 5 bytes out of a 3-byte reply and
        // succeeds, so the message becomes the missing-public-key one.
        @Test func truncatedEntryIsRejected() {
            #expect(setupResponse1Errmsg([0x06, 0x05, 0x01]) == "Could not parse TLV\n")
        }
    }
}
