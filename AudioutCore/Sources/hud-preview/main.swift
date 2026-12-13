// SPDX-License-Identifier: GPL-2.0-or-later
//
// hud-preview — puts the real volume HUD on screen so its glass can be
// screenshotted. Usage: hud-preview <percent> [muted] [light|dark] [seconds]
// (defaults 50, not muted, the system appearance, 20 s). Re-shows every second so the 1.5 s hold
// never dismisses it, then quits. Prints the panel's window number and its
// frame in screencapture's top-left-origin coordinates.
//
// Leaves AIRPLAY_HEADLESS unset on purpose: with it set, `HeadlessRuntime`
// would stop the panel ever ordering front.

import AppKit
import AudioutSharedUI

let args = Array(CommandLine.arguments.dropFirst())
let percent = args.first.flatMap { Int($0) } ?? 50
let rest = args.dropFirst()
let muted = rest.contains("muted")
let seconds = rest.compactMap { Double($0) }.first ?? 20
let appearance: NSAppearance? = rest.contains("light") ? NSAppearance(named: .aqua)
    : rest.contains("dark") ? NSAppearance(named: .darkAqua) : nil

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let panel = VolumeHUDPanel()
    panel.appearance = appearance
    panel.show(volumePercent: percent, isMuted: muted, on: NSScreen.main)

    let frame = panel.frame
    let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
    print("HUD window=\(panel.windowNumber) frame=\(Int(frame.minX)),\(Int(primaryHeight - frame.maxY)),\(Int(frame.width)),\(Int(frame.height))")
    fflush(stdout)

    Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
        MainActor.assumeIsolated {
            panel.show(volumePercent: percent, isMuted: muted, on: NSScreen.main)
        }
    }
    Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in exit(0) }
    app.run()
}
