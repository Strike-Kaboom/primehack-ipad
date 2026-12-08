// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import CoreHaptics
import GameController
import Foundation

/// The Test Rumble pulse: buzzes every connected controller and the device, then toasts what fired.
enum RumbleTest {
  static func run() {
    let rawPct = UserDefaults.standard.object(forKey: "primehack_rumble_strength") as? Int ?? 100
    let strength = Float(min(max(rawPct, 25), 100)) / 100.0
    var controllersTestedCount = 0
    var deviceTested = false
    for controller in GCController.controllers() {
      guard controller.haptics != nil else { continue }
      // Route through Motor's serialized HapticsQueue engine so test pulses never get torn down
      // prematurely by ARC or contend with live DualSense haptics.
      PrimeHackBridge.playControllerHapticCue(controller, intensity: 0.9 * strength, sharpness: 0.8)
      controllersTestedCount += 1
    }
    if CHHapticEngine.capabilitiesForHardware().supportsHaptics {
      deviceTested = true
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let engine = try CHHapticEngine()
          try engine.start()
          let pattern = try CHHapticPattern(events: [
            CHHapticEvent(eventType: .hapticTransient, parameters: [
              CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0 * strength),
              CHHapticEventParameter(parameterID: .hapticSharpness, value: 1.0),
            ], relativeTime: 0),
          ], parameters: [])
          let player = try engine.makePlayer(with: pattern)
          try player.start(atTime: 0)
          // Retain engine + player past the transient before stopping so ARC does not cancel it.
          DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.4) {
            _ = player
            engine.stop(completionHandler: nil)
          }
        } catch {}
      }
    }
    let message: String
    if controllersTestedCount > 0 && deviceTested {
      message = String(format: L("Tested %d controller(s) + device rumble"), controllersTestedCount)
    } else if controllersTestedCount > 0 {
      message = String(format: L("Tested %d controller(s) rumble"), controllersTestedCount)
    } else if deviceTested {
      message = L("Tested device rumble")
    } else {
      message = L("No haptic feedback available")
    }
    EmulationToast.post(message)
  }
}
#endif
