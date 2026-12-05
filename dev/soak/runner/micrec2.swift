// Native microphone recorder with a built-in integrity check.
// usage: micrec OUT.wav SECONDS
// Records the default input device (built-in microphone) with AVAudioEngine at the
// device's own format, writes 32-bit float WAV, and OUT.wav.json with: wall-clock
// time of the first sample, frames written, frames expected from the device's own
// sample clock, and every discontinuity (a tap buffer whose sample time does not
// follow the previous one). Exit 1 when any audio was lost.
import AVFoundation
import Foundation

let args = CommandLine.arguments
guard args.count >= 3, let seconds = Double(args[2]) else { fputs("usage: micrec OUT.wav SECONDS\n", stderr); exit(2) }
let outURL = URL(fileURLWithPath: args[1])

let engine = AVAudioEngine()
let input = engine.inputNode
let fmt = input.outputFormat(forBus: 0)
let file = try AVAudioFile(forWriting: outURL, settings: [
    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: fmt.sampleRate, AVNumberOfChannelsKey: 1,
    AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
], commonFormat: .pcmFormatFloat32, interleaved: false)
let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fmt.sampleRate, channels: 1, interleaved: false)!

var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
func hostSeconds(_ t: UInt64) -> Double { Double(t) * Double(tb.numer) / Double(tb.denom) / 1e9 }

let lock = NSLock()
var frames: Int64 = 0
var firstSample: Int64 = -1, lastEnd: Int64 = -1
var firstWall: Double = 0
var gaps: [[String: Any]] = []
var peak: Float = 0

input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { buf, when in
    lock.lock(); defer { lock.unlock() }
    let n = Int64(buf.frameLength)
    if when.isSampleTimeValid {
        if firstSample < 0 {
            firstSample = when.sampleTime
            // wall clock of this buffer's first sample = now - (host now - host time of buffer)
            let nowHost = hostSeconds(mach_absolute_time())
            firstWall = Date().timeIntervalSince1970 - (nowHost - hostSeconds(when.hostTime))
        } else if when.sampleTime != lastEnd {
            gaps.append(["at_frame": frames, "missing_frames": when.sampleTime - lastEnd])
        }
        lastEnd = when.sampleTime + n
    }
    guard let src = buf.floatChannelData, let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buf.frameLength) else { return }
    out.frameLength = buf.frameLength
    memcpy(out.floatChannelData![0], src[0], Int(n) * MemoryLayout<Float>.size)
    var p: Float = 0
    for i in 0..<Int(n) { p = max(p, abs(src[0][i])) }
    peak = max(peak, p)
    try? file.write(from: out)
    frames += n
}
// The engine stops by itself when the audio hardware changes (a headset connecting, a rate switch).
// Note each such change, restart when the input format is unchanged, and fail the recording either way.
var configChanges: [[String: Any]] = []
let startWall = Date().timeIntervalSince1970
let obs = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
    lock.lock(); let at = frames; lock.unlock()
    let nf = input.outputFormat(forBus: 0)
    var restarted = false
    if nf.sampleRate == fmt.sampleRate && nf.channelCount == fmt.channelCount { restarted = (try? engine.start()) != nil }
    lock.lock(); configChanges.append(["at_frame": at, "wall": Date().timeIntervalSince1970, "new_sr": nf.sampleRate, "restarted": restarted]); lock.unlock()
    fputs("micrec: audio hardware changed at frame \(at); restarted=\(restarted)\n", stderr)
}
try engine.start()
Thread.sleep(forTimeInterval: seconds)
NotificationCenter.default.removeObserver(obs)
engine.stop(); input.removeTap(onBus: 0)
lock.lock()
file.close()
let span = lastEnd - firstSample
let missing = gaps.reduce(Int64(0)) { $0 + (($1["missing_frames"] as? Int64) ?? 0) }
let meta: [String: Any] = [
    "out": args[1], "sr": fmt.sampleRate, "channels_in": fmt.channelCount, "first_sample_wallclock": firstWall,
    "frames": frames, "device_clock_span_frames": span, "missing_frames": missing, "gaps": gaps, "peak": peak,
    "config_changes": configChanges, "wall_seconds": Date().timeIntervalSince1970 - startWall,
]
let short = Double(frames) < (seconds - 1.0) * fmt.sampleRate
lock.unlock()
try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: args[1] + ".json"))
let ok = gaps.isEmpty && frames == span && frames > 0 && configChanges.isEmpty && !short
print(String(format: "micrec %@: sr=%.0f frames=%lld span=%lld gaps=%d missing=%lld peak=%.4f first=%.3f %@",
             args[1], fmt.sampleRate, frames, span, gaps.count, missing, peak, firstWall, ok ? "OK" : "LOSSY")
      + " hardwareChanges=\(configChanges.count) short=\(short)")
exit(ok ? 0 : 1)
