// Copyright 2026 PrimeHack for iPad
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GameController
import QuartzCore
import UIKit

/// PrimeHack for iPad: DualSense adaptive triggers and visor/morph-ball lightbar sync in the
/// Metroid Prime games.
///
/// - R2 (fire): gentle single-shot detent that goes slack during rapid fire, and builds a vibration
///   while holding a Charge Beam (~1 s). Goes slack in Scan Visor and Morph Ball.
/// - L2 (lock-on / scan): ultra-light 1-zone feather whisper at the 0.40–0.50 lock-on point with
///   zero resistance while held down (slack in Morph Ball), plus a physical mechanical click (when
///   unheld) or recoil vibration kick (when held) whenever releasing a Charge Beam shot.
/// - Lightbar: softly tints to match the active visor or Morph Ball (dimmed for dark-cabin comfort)
///   and restores the original colour in menus, when paused, or when exiting.
///
/// Active only for player 1 during unpaused Prime gameplay with PrimeHack controls enabled for the
/// current run. Reads input by polling (30 Hz) rather than installing handlers, so the app's own
/// controller handlers are never replaced.
@MainActor
final class PrimeHackAdaptiveTriggers {
  static let shared = PrimeHackAdaptiveTriggers()

  static let enabledDefaultsKey = "primehack_adaptive_triggers"
  static let triggerStrengthDefaultsKey = "primehack_adaptive_trigger_strength"
  static let fireTriggerModeDefaultsKey = "primehack_r2_fire_mode"
  static let lockOnTriggerModeDefaultsKey = "primehack_l2_lockon_mode"
  static let lightbarDefaultsKey = "primehack_dualsense_lightbar"
  static let lightbarBrightnessDefaultsKey = "primehack_lightbar_brightness"
  static let rumbleStrengthDefaultsKey = "primehack_rumble_strength"
  static let rumbleMinPulseMsDefaultsKey = "primehack_rumble_min_pulse_ms"
  static let damageMissileCuesDefaultsKey = "primehack_damage_missile_cues"
  private static let settingsChangedNotification = Notification.Name("PrimeHackDualSenseSettingsChanged")

  nonisolated static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
    // On by default. Read without register(defaults:), which the 30 Hz poll would repeat.
    (defaults.object(forKey: enabledDefaultsKey) as? Bool) ?? true
  }

  nonisolated static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
    defaults.set(enabled, forKey: enabledDefaultsKey)
    NotificationCenter.default.post(name: settingsChangedNotification, object: nil)
  }

  /// 0 = Light (0.65x), 1 = Medium (1.0x, default), 2 = Strong (1.25x).
  nonisolated static func triggerStrengthLevel(in defaults: UserDefaults = .standard) -> Int {
    guard let raw = defaults.object(forKey: triggerStrengthDefaultsKey) as? Int else { return 1 }
    return min(max(raw, 0), 2)
  }

  nonisolated static func setTriggerStrengthLevel(_ level: Int, in defaults: UserDefaults = .standard) {
    defaults.set(min(max(level, 0), 2), forKey: triggerStrengthDefaultsKey)
    NotificationCenter.default.post(name: settingsChangedNotification, object: nil)
  }

  /// 0 = Smart Rapid-Fire (soft click; goes slack during rapid fire, default),
  /// 1 = Charge Rumble Only (no click wall; only Charge Beam hold rumbling),
  /// 2 = Classic Click (click on every shot + Charge Beam rumbling).
  nonisolated static func fireTriggerMode(in defaults: UserDefaults = .standard) -> Int {
    guard let raw = defaults.object(forKey: fireTriggerModeDefaultsKey) as? Int else { return 0 }
    return min(max(raw, 0), 2)
  }

  nonisolated static func setFireTriggerMode(_ mode: Int, in defaults: UserDefaults = .standard) {
    defaults.set(min(max(mode, 0), 2), forKey: fireTriggerModeDefaultsKey)
    NotificationCenter.default.post(name: settingsChangedNotification, object: nil)
  }

  /// 0 = Feather Whisper (ultra-light 1-zone hint at lock-on point, zero hold resistance, default),
  /// 1 = Charge Click Only (zero L2 pull resistance; only clicks/kicks on Charge Shots),
  /// 2 = Soft Cushion (gentle late-engaging continuous cushion).
  nonisolated static func lockOnTriggerMode(in defaults: UserDefaults = .standard) -> Int {
    guard let raw = defaults.object(forKey: lockOnTriggerModeDefaultsKey) as? Int else { return 0 }
    return min(max(raw, 0), 2)
  }

  nonisolated static func setLockOnTriggerMode(_ mode: Int, in defaults: UserDefaults = .standard) {
    defaults.set(min(max(mode, 0), 2), forKey: lockOnTriggerModeDefaultsKey)
    NotificationCenter.default.post(name: settingsChangedNotification, object: nil)
  }

  nonisolated static func isLightbarEnabled(in defaults: UserDefaults = .standard) -> Bool {
    (defaults.object(forKey: lightbarDefaultsKey) as? Bool) ?? true
  }

  nonisolated static func setLightbarEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
    defaults.set(enabled, forKey: lightbarDefaultsKey)
    NotificationCenter.default.post(name: settingsChangedNotification, object: nil)
  }

  /// 0 = Subtle (0.45x), 1 = Medium (1.0x, default), 2 = Bright (1.8x).
  nonisolated static func lightbarBrightnessLevel(in defaults: UserDefaults = .standard) -> Int {
    guard let raw = defaults.object(forKey: lightbarBrightnessDefaultsKey) as? Int else { return 1 }
    return min(max(raw, 0), 2)
  }

  nonisolated static func setLightbarBrightnessLevel(_ level: Int, in defaults: UserDefaults = .standard) {
    defaults.set(min(max(level, 0), 2), forKey: lightbarBrightnessDefaultsKey)
    NotificationCenter.default.post(name: settingsChangedNotification, object: nil)
  }

  /// 25...100 percent, default 100.
  nonisolated static func rumbleStrengthPercent(in defaults: UserDefaults = .standard) -> Int {
    guard let raw = defaults.object(forKey: rumbleStrengthDefaultsKey) as? Int else { return 100 }
    return min(max(raw, 25), 100)
  }

  nonisolated static func setRumbleStrengthPercent(_ percent: Int, in defaults: UserDefaults = .standard) {
    defaults.set(min(max(percent, 25), 100), forKey: rumbleStrengthDefaultsKey)
  }

  /// 0 = Off, 40/50/60 ms minimum Bluetooth rumble pulse floor (default 50).
  nonisolated static func rumbleMinPulseMs(in defaults: UserDefaults = .standard) -> Int {
    guard let raw = defaults.object(forKey: rumbleMinPulseMsDefaultsKey) as? Int else { return 50 }
    return min(max(raw, 0), 80)
  }

  nonisolated static func setRumbleMinPulseMs(_ ms: Int, in defaults: UserDefaults = .standard) {
    defaults.set(min(max(ms, 0), 80), forKey: rumbleMinPulseMsDefaultsKey)
  }

  /// Damage thump & missile-empty DualSense haptic cues (default ON).
  nonisolated static func isDamageMissileCuesEnabled(in defaults: UserDefaults = .standard) -> Bool {
    (defaults.object(forKey: damageMissileCuesDefaultsKey) as? Bool) ?? true
  }

  nonisolated static func setDamageMissileCuesEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
    defaults.set(enabled, forKey: damageMissileCuesDefaultsKey)
    NotificationCenter.default.post(name: settingsChangedNotification, object: nil)
  }

  private enum BeamFeel: Equatable {
    case power
    case heavy     // Ice / Dark
    case electric  // Wave / Annihilator
    case searing   // Plasma / Light / Phazon
    case hypermode // MP3 Hypermode
  }

  /// The trigger setup last written to R2, so a mode is only sent when it changes.
  private enum RightMode: Equatable {
    case off
    case softReady(BeamFeel, Int)
    case classicReady(BeamFeel, Int)
    /// 1...10: how far the charge has built.
    case charging(Int, BeamFeel, Int)
    case charged(BeamFeel, Int)
  }

  /// The trigger setup last written to L2 (ultra-light lock-on whisper + Charge Shot click/recoil).
  private enum LeftMode: Equatable {
    case off
    /// Single-zone (40%..50%) micro-whisper; 0.0 from 50%..100% so holding L2 has zero pushback.
    case featherWhisper(Int)
    /// Late-engaging gentle continuous cushion (optional mode 2).
    case softCushion(Int)
    /// Full-speed servo snap to 0.0 when L2 is NOT held down, producing a crisp mechanical click!
    case unheldClickSnap(Int, Int)
    /// Trigger vibration kick + settling tail when L2 IS held down during a Charge Shot.
    case heldRecoilKick(BeamFeel, Int, Int)
    case heldRecoilTail(BeamFeel, Int)
  }

  private struct LightTint: Equatable {
    let r: Float
    let g: Float
    let b: Float
  }

  private struct PadState {
    // A newly connected pad may already have a trigger effect applied.
    var right: RightMode?
    var left: LeftMode?
    var pressStart: CFTimeInterval?
    var comboFiredThisCharge = false
    var wasComboMissilePressed = false
    var leftRecoilStart: CFTimeInterval?
    var leftRecoilWasHeld = false
    var leftRecoilConvertedToClick = false
    var leftRecoilPower: Int = 3
    var leftRecoilFeel: BeamFeel = .power
    /// True after entering active gameplay while R2 was already depressed (e.g. unpausing/unmorphing),
    /// suppressing a phantom click/charge until the player releases R2.
    var wasFireActive = false
    var waitForRightRelease = false
    /// Rapid-fire relief tracking so spamming single shots goes completely slack instead of fatiguing the finger.
    var wasPastFirePoint = false
    var lastShotTime: CFTimeInterval?
    var rapidFireUntil: CFTimeInterval = 0
    var waitCleanReleaseForDetent = false
    var lightTint: LightTint?
    var originalLightColor: GCColor?
    var lastDamageCounter: UInt?
    var wasMissilePressed = false
  }

  private var states: [ObjectIdentifier: PadState] = [:]
  private var cachedPlayer1ID: ObjectIdentifier?
  private var timer: Timer?
  private var started = false

  /// Seconds R2 must be held before the charge effect starts (a tap is just a shot).
  private static let chargeDelay: CFTimeInterval = 0.3
  /// Minimum hold duration for releasing R2 to count as firing a charged shot (triggers L2 recoil kick).
  private static let minChargedShotHold: CFTimeInterval = 0.45
  /// Seconds after which a charge counts as full.
  private static let chargeFull: CFTimeInterval = 1.1
  /// Max gap between two R2 pulls that counts as rapid-fire spamming.
  private static let rapidFireInterval: CFTimeInterval = 0.65
  /// How long R2 stays slack after each rapid-fire tap before re-arming a soft detent at rest.
  private static let rapidFireHold: CFTimeInterval = 0.85
  /// Initial sharp L2 recoil flick duration when L2 is held down as a Charge Beam shot fires.
  private static let leftRecoilKickDuration: CFTimeInterval = 0.09
  /// Total held L2 recoil duration (kick + brief settling tail).
  private static let leftRecoilTotalDuration: CFTimeInterval = 0.20
  /// Forward servo-snap window when L2 is NOT held down (drives carriage 1.0 -> 0.0 for a crisp click).
  private static let leftUnheldClickSnapDuration: CFTimeInterval = 0.085
  /// Total unheld click cycle (forward snap + clean 0.0 -> 1.0 retract) before returning to baseline.
  private static let leftUnheldClickTotalDuration: CFTimeInterval = 0.175
  /// Unified L2 held threshold so haptic cues, trigger recoil mode, and mid-recoil crossover stay aligned.
  private static let leftHeldThreshold: Float = 0.12

  private init() {}

  func start() {
    guard !started else { return }
    started = true
    let center = NotificationCenter.default
    for name in [Notification.Name("DOLEmulationDidStartNotification"),
                 UIApplication.didBecomeActiveNotification,
                 Notification.Name.GCControllerDidConnect,
                 Notification.Name.GCControllerDidDisconnect,
                 Self.settingsChangedNotification] {
      center.addObserver(forName: name, object: nil, queue: .main) { notification in
        let changedID = (notification.object as? GCController).map { ObjectIdentifier($0) }
        MainActor.assumeIsolated {
          let triggers = PrimeHackAdaptiveTriggers.shared
          // A disconnect and reconnect can occur between polls.
          if let changedID {
            triggers.states.removeValue(forKey: changedID)
          }
          triggers.refreshPlayer1Cache()
          triggers.refreshTimer()
        }
      }
    }
    center.addObserver(forName: ControllerManager.assignmentsChanged, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated {
        PrimeHackAdaptiveTriggers.shared.refreshPlayer1Cache()
      }
      // Some callers post assignmentsChanged right before committing the new slot; refresh again
      // on the next main run-loop turn so the cache always reflects the final Player 1 device.
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          PrimeHackAdaptiveTriggers.shared.refreshPlayer1Cache()
        }
      }
    }
    for name in [Notification.Name("DOLEmulationDidEndNotification"),
                 UIApplication.willResignActiveNotification] {
      center.addObserver(forName: name, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated {
          PrimeHackAdaptiveTriggers.shared.switchAllOff()
          PrimeHackAdaptiveTriggers.shared.stopTimer()
        }
      }
    }
    refreshPlayer1Cache()
    refreshTimer()
  }

  private func refreshPlayer1Cache() {
    guard Self.isPrimeGameRunning() else {
      cachedPlayer1ID = nil
      return
    }
    cachedPlayer1ID = nil
    for controller in GCController.controllers() {
      guard controller.extendedGamepad is GCDualSenseGamepad else { continue }
      if ControllerManager.shared.isPlayer1OfRunningSystem(controller) {
        cachedPlayer1ID = ObjectIdentifier(controller)
        break
      }
    }
  }

  private static func hasConnectedDualSense() -> Bool {
    GCController.controllers().contains { $0.extendedGamepad is GCDualSenseGamepad }
  }

  /// Runs the 30 Hz poll only while active, a Prime game is loaded, a DualSense is connected,
  /// and at least one DualSense feature (triggers or lightbar) is enabled.
  private func refreshTimer() {
    let anyFeatureEnabled = Self.isEnabled() || Self.isLightbarEnabled() || Self.isDamageMissileCuesEnabled()
    guard UIApplication.shared.applicationState == .active,
          Self.isPrimeGameRunning(),
          anyFeatureEnabled,
          Self.hasConnectedDualSense() else {
      switchAllOff()
      stopTimer()
      return
    }
    refreshPlayer1Cache()
    guard timer == nil else { return }
    let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { _ in
      MainActor.assumeIsolated { PrimeHackAdaptiveTriggers.shared.tick() }
    }
    RunLoop.main.add(t, forMode: .common)
    timer = t
  }

  private func stopTimer() {
    timer?.invalidate()
    timer = nil
  }

  private static func isPrimeGameRunning() -> Bool {
    guard TVEmulationBridge.isRunning() else { return false }
    let id = TVEmulationBridge.currentGameID() as String
    // PrimeHack for iPad: match prime::kSupportedTitles (NTSC-U and PAL only) so unsupported
    // Japanese/other releases do not spin the 30 Hz trigger poll timer.
    return ["GM8E", "GM8P", "G2ME", "G2MP", "R3ME", "R3MP", "RM3E", "RM3P"].contains { id.hasPrefix($0) }
  }

  private static func clamp01(_ value: Float) -> Float {
    min(max(value, 0.0), 1.0)
  }

  private static func triggerStrengthScale(level: Int) -> Float {
    switch level {
    case 0: return 0.65
    case 2: return 1.25
    default: return 1.0
    }
  }

  private static func lightbarBrightnessScale(level: Int) -> Float {
    switch level {
    case 0: return 0.45
    case 2: return 1.8
    default: return 1.0
    }
  }

  private static func beamFeelFor(beamKind: Int, inHypermode: Bool) -> BeamFeel {
    if inHypermode { return .hypermode }
    switch beamKind {
    case 1, 5: return .heavy     // Ice / Dark
    case 2, 7: return .electric  // Wave / Annihilator
    case 3, 4, 6: return .searing // Plasma / Phazon / Light
    default: return .power
    }
  }

  private static func lightTintForGameplay(morphBall: Bool,
                                           visorKind: Int,
                                           beamKind: Int,
                                           inHypermode: Bool,
                                           lowHealth: Bool,
                                           brightnessLevel: Int,
                                           now: CFTimeInterval) -> LightTint {
    // Base palette softly dimmed (<= 0.48 channel) for dark-cabin comfort; scaled by brightnessLevel.
    var base: LightTint
    if morphBall {
      base = LightTint(r: 0.45, g: 0.34, b: 0.03)  // Morph Ball gold
    } else if inHypermode {
      base = LightTint(r: 0.04, g: 0.26, b: 0.50)  // MP3 Hypermode vivid Phazon blue
    } else {
      switch visorKind {
      case 1: base = LightTint(r: 0.04, g: 0.34, b: 0.45)  // Scan Visor cyan
      case 2: base = LightTint(r: 0.45, g: 0.08, b: 0.04)  // Thermal Visor crimson
      case 3: base = LightTint(r: 0.14, g: 0.18, b: 0.45)  // X-Ray Visor icy violet-blue
      case 4: base = LightTint(r: 0.28, g: 0.06, b: 0.42)  // Dark Visor deep purple
      case 5: base = LightTint(r: 0.03, g: 0.42, b: 0.30)  // Echo Visor teal
      case 6: base = LightTint(r: 0.06, g: 0.42, b: 0.14)  // Command Visor emerald
      default:
        // Combat Visor reflects the equipped beam.
        switch beamKind {
        case 1: base = LightTint(r: 0.06, g: 0.32, b: 0.45) // Ice Beam frost blue
        case 2: base = LightTint(r: 0.34, g: 0.08, b: 0.45) // Wave Beam electric violet
        case 3: base = LightTint(r: 0.45, g: 0.10, b: 0.03) // Plasma Beam fiery crimson-orange
        case 4: base = LightTint(r: 0.04, g: 0.22, b: 0.48) // Phazon Beam blue
        case 5: base = LightTint(r: 0.26, g: 0.06, b: 0.42) // Dark Beam indigo
        case 6: base = LightTint(r: 0.44, g: 0.40, b: 0.26) // Light Beam warm white-gold
        case 7: base = LightTint(r: 0.26, g: 0.34, b: 0.45) // Annihilator Beam silver-blue
        default: base = LightTint(r: 0.42, g: 0.22, b: 0.02) // Power Beam / Varia amber
        }
      }
    }

    if lowHealth {
      // Gentle 1 Hz breathing red pulse, quantized to 8 steps to keep Bluetooth HID traffic low.
      let rawWave = Float(0.5 + 0.5 * sin(now * 2.0 * .pi))
      let stepped = (rawWave * 8.0).rounded() / 8.0
      let blend: Float = 0.25 + 0.60 * stepped
      let alertR: Float = 0.46
      let alertG: Float = 0.03
      let alertB: Float = 0.02
      base = LightTint(
        r: base.r + (alertR - base.r) * blend,
        g: base.g + (alertG - base.g) * blend,
        b: base.b + (alertB - base.b) * blend
      )
    }

    let scale = lightbarBrightnessScale(level: brightnessLevel)
    return LightTint(r: clamp01(base.r * scale),
                     g: clamp01(base.g * scale),
                     b: clamp01(base.b * scale))
  }

  private func tick() {
    let triggersEnabled = Self.isEnabled()
    let lightbarEnabled = Self.isLightbarEnabled()
    let cuesEnabled = Self.isDamageMissileCuesEnabled()
    guard Self.isPrimeGameRunning(), (triggersEnabled || lightbarEnabled || cuesEnabled) else {
      switchAllOff()
      stopTimer()
      return
    }
    let now = CACurrentMediaTime()
    // Use the latched per-run PrimeHack flag so flipping Settings mid-game doesn't desync triggers.
    let inPlay = PrimeHackBridge.enabledForCurrentRun() && !TVEmulationBridge.isPaused()
      && UIApplication.shared.applicationState == .active && PrimeHackBridge.inGameplay()
    let morphBall = inPlay && PrimeHackBridge.inMorphBall()
    let scanVisor = inPlay && !morphBall && PrimeHackBridge.inScanVisor()
    let hasChargeBeam = PrimeHackBridge.hasChargeBeam()
    let inHypermode = inPlay && PrimeHackBridge.inHypermode()
    let lowHealth = inPlay && PrimeHackBridge.isLowHealth()
    let missileEmpty = inPlay && !morphBall && PrimeHackBridge.isMissileEmpty()
    let damageCounter = PrimeHackBridge.damageCounter()
    let visorKind = PrimeHackBridge.activeVisorKind()
    let beamKind = PrimeHackBridge.activeBeamKind()
    let triggerStrength = Self.triggerStrengthLevel()
    let fireMode = Self.fireTriggerMode()
    let lockOnMode = Self.lockOnTriggerMode()
    let brightnessLevel = Self.lightbarBrightnessLevel()
    let beamFeel = Self.beamFeelFor(beamKind: beamKind, inHypermode: inHypermode)

    let triggersActive = triggersEnabled && inPlay && !morphBall
    let lightTint: LightTint? = (lightbarEnabled && inPlay)
      ? Self.lightTintForGameplay(morphBall: morphBall,
                                  visorKind: visorKind,
                                  beamKind: beamKind,
                                  inHypermode: inHypermode,
                                  lowHealth: lowHealth,
                                  brightnessLevel: brightnessLevel,
                                  now: now)
      : nil

    var seen = Set<ObjectIdentifier>()
    for controller in GCController.controllers() {
      guard let pad = controller.extendedGamepad as? GCDualSenseGamepad else { continue }
      let id = ObjectIdentifier(controller)
      seen.insert(id)
      var state = states[id] ?? PadState()
      let isPlayer1 = (cachedPlayer1ID == id)
      updateTriggers(controller,
                     pad: pad,
                     state: &state,
                     active: isPlayer1 && triggersActive,
                     scanVisor: scanVisor,
                     hasChargeBeam: hasChargeBeam,
                     missileEmpty: missileEmpty,
                     cuesEnabled: cuesEnabled,
                     beamFeel: beamFeel,
                     strengthLevel: triggerStrength,
                     fireMode: fireMode,
                     lockOnMode: lockOnMode,
                     now: now)
      updateLightbar(controller, state: &state, tint: isPlayer1 ? lightTint : nil)
      updateHapticCues(controller,
                       pad: pad,
                       state: &state,
                       active: isPlayer1 && cuesEnabled && inPlay,
                       damageCounter: damageCounter,
                       missileEmpty: missileEmpty)
      states[id] = state
    }
    states = states.filter { seen.contains($0.key) }
    if seen.isEmpty {
      stopTimer()
    }
  }

  private func updateHapticCues(_ controller: GCController,
                                pad: GCDualSenseGamepad,
                                state: inout PadState,
                                active: Bool,
                                damageCounter: UInt,
                                missileEmpty: Bool) {
    guard active else {
      state.lastDamageCounter = nil
      state.wasMissilePressed = false
      return
    }
    // Damage thump on monotonic damage counter change (seeded cleanly on first active tick).
    if let prev = state.lastDamageCounter {
      if damageCounter != prev {
        state.lastDamageCounter = damageCounter
        playCueTransient(on: controller, state: &state, baseIntensity: 0.85, sharpness: 0.25)
      }
    } else {
      state.lastDamageCounter = damageCounter
    }
    // Missile-empty crisp dry click on rising edge of Triangle (buttonY) when out of missiles.
    let missilePressed = pad.buttonY.isPressed
    if missilePressed && !state.wasMissilePressed && missileEmpty {
      playCueTransient(on: controller, state: &state, baseIntensity: 0.45, sharpness: 0.90)
    }
    state.wasMissilePressed = missilePressed
  }

  private func playCueTransient(on controller: GCController,
                                state: inout PadState,
                                baseIntensity: Float,
                                sharpness: Float) {
    #if os(iOS)
    guard controller.haptics != nil else { return }
    let strengthScale = Float(Self.rumbleStrengthPercent()) / 100.0
    let intensity = Self.clamp01(baseIntensity * strengthScale)
    PrimeHackBridge.playControllerHapticCue(controller, intensity: intensity, sharpness: sharpness)
    #else
    _ = (controller, baseIntensity, sharpness)
    #endif
  }

  private static func baselineLeftMode(lockOnMode: Int, strengthLevel: Int) -> LeftMode {
    switch lockOnMode {
    case 1:
      return .off
    case 2:
      return .softCushion(strengthLevel)
    default:
      // On Light (0), even Feather Whisper drops to completely off so L2 has zero pull resistance.
      return strengthLevel == 0 ? .off : .featherWhisper(strengthLevel)
    }
  }

  private func updateTriggers(_ controller: GCController,
                              pad: GCDualSenseGamepad,
                              state: inout PadState,
                              active: Bool,
                              scanVisor: Bool,
                              hasChargeBeam: Bool,
                              missileEmpty: Bool,
                              cuesEnabled: Bool,
                              beamFeel: BeamFeel,
                              strengthLevel: Int,
                              fireMode: Int,
                              lockOnMode: Int,
                              now: CFTimeInterval) {
    guard active else {
      apply(.off, to: pad.rightTrigger, state: &state)
      applyLeft(.off, to: pad.leftTrigger, state: &state)
      state.pressStart = nil
      state.comboFiredThisCharge = false
      state.wasComboMissilePressed = false
      state.leftRecoilStart = nil
      state.leftRecoilWasHeld = false
      state.leftRecoilConvertedToClick = false
      state.wasFireActive = false
      state.waitForRightRelease = false
      state.wasPastFirePoint = false
      state.lastShotTime = nil
      state.rapidFireUntil = 0
      state.waitCleanReleaseForDetent = false
      return
    }

    let baseLeftMode = Self.baselineLeftMode(lockOnMode: lockOnMode, strengthLevel: strengthLevel)

    // In Scan Visor, R2 does not fire or charge: keep it slack while L2 uses its ultra-light scan feel.
    if scanVisor {
      apply(.off, to: pad.rightTrigger, state: &state)
      applyLeft(baseLeftMode, to: pad.leftTrigger, state: &state)
      state.pressStart = nil
      state.comboFiredThisCharge = false
      state.wasComboMissilePressed = false
      state.leftRecoilStart = nil
      state.leftRecoilWasHeld = false
      state.leftRecoilConvertedToClick = false
      state.wasFireActive = false
      state.waitForRightRelease = false
      state.wasPastFirePoint = false
      state.lastShotTime = nil
      state.rapidFireUntil = 0
      state.waitCleanReleaseForDetent = false
      return
    }

    let right = pad.rightTrigger
    if !state.wasFireActive {
      state.wasFireActive = true
      if right.value > 0.15 {
        // Trigger was already partially/fully held across unpause/unmorph/visor exit: wait for a
        // clean release below the weapon detent zone before arming R2.
        state.waitForRightRelease = true
      }
    }
    if state.waitForRightRelease {
      if right.value <= 0.15 {
        state.waitForRightRelease = false
      } else {
        apply(.off, to: right, state: &state)
        applyLeft(baseLeftMode, to: pad.leftTrigger, state: &state)
        state.pressStart = nil
        state.comboFiredThisCharge = false
        state.wasComboMissilePressed = false
        return
      }
    }

    // Track shot pulls with hysteresis (0.50 fire threshold, 0.40 reset) so spamming R2 in quick
    // succession automatically drops the mechanical click wall in Smart Rapid-Fire mode without
    // interfering with Classic Click (fireMode == 2).
    if !state.wasPastFirePoint && right.value > 0.50 {
      state.wasPastFirePoint = true
      if fireMode == 0 {
        if let prev = state.lastShotTime, (now - prev) <= Self.rapidFireInterval {
          state.rapidFireUntil = now + Self.rapidFireHold
          state.waitCleanReleaseForDetent = true
        } else if now < state.rapidFireUntil {
          state.rapidFireUntil = now + Self.rapidFireHold
          state.waitCleanReleaseForDetent = true
        }
      }
      state.lastShotTime = now
    } else if state.wasPastFirePoint && right.value < 0.40 {
      state.wasPastFirePoint = false
    }

    // Never re-engage the weapon detent underneath a partially-pressed finger after rapid fire
    // or a Charge Beam release.
    if state.waitCleanReleaseForDetent && (fireMode != 0 || now >= state.rapidFireUntil) && right.value < 0.15 {
      state.waitCleanReleaseForDetent = false
    }

    let suppressClick = (fireMode == 1) ||
      state.waitCleanReleaseForDetent ||
      (fireMode == 0 && now < state.rapidFireUntil)
    let baseIdleMode: RightMode = suppressClick
      ? .off
      : (fireMode == 2 ? .classicReady(beamFeel, strengthLevel) : .softReady(beamFeel, strengthLevel))

    // Past the fire point (the emulator's button threshold is 0.5, just after the weapon snap):
    // the shot has fired and the button is held.
    if right.value > 0.5 {
      if !hasChargeBeam {
        state.pressStart = nil
        state.comboFiredThisCharge = false
        state.wasComboMissilePressed = false
        apply(baseIdleMode, to: right, state: &state)
      } else {
        let start = state.pressStart ?? now
        state.pressStart = start
        let held = now - start
        // Super Missile / Charge Combo launch while holding a charged beam: click/kick L2 immediately.
        let missileDown = pad.buttonY.isPressed
        if missileDown && !state.wasComboMissilePressed && held >= 0.90 && !missileEmpty && !state.comboFiredThisCharge {
          state.comboFiredThisCharge = true
          let l2Held = pad.leftTrigger.value > Self.leftHeldThreshold
          state.leftRecoilStart = now
          state.leftRecoilWasHeld = l2Held
          state.leftRecoilConvertedToClick = false
          state.leftRecoilPower = 3
          state.leftRecoilFeel = beamFeel
          if cuesEnabled {
            playCueTransient(on: controller,
                             state: &state,
                             baseIntensity: l2Held ? 0.50 : 0.78,
                             sharpness: l2Held ? 0.60 : 0.95)
          }
        }
        state.wasComboMissilePressed = missileDown

        if held < Self.chargeDelay {
          apply(baseIdleMode, to: right, state: &state)
        } else if held < Self.chargeFull {
          let level = max(1, min(10, Int(((held - Self.chargeDelay) / (Self.chargeFull - Self.chargeDelay)) * 10) + 1))
          apply(.charging(level, beamFeel, strengthLevel), to: right, state: &state)
        } else {
          apply(.charged(beamFeel, strengthLevel), to: right, state: &state)
        }
      }
    } else {
      // Releasing R2 after building a Charge Beam shot fires the charged blast: physically click L2
      // when L2 is unheld (servo snap 1.0 -> 0.0 -> 1.0), or pulse L2 vibration when L2 is held.
      let wasCharging = {
        switch state.right {
        case .charging, .charged: return true
        default: return false
        }
      }()
      if wasCharging && right.value >= 0.15 {
        // Wait for finger to finish releasing past the weapon wall before re-engaging R2 detent.
        state.waitCleanReleaseForDetent = true
      }
      if let start = state.pressStart, hasChargeBeam, !state.comboFiredThisCharge {
        let held = now - start
        if held >= Self.minChargedShotHold {
          let (power, cueScale): (Int, Float)
          if held >= Self.chargeFull {
            (power, cueScale) = (3, 1.0)
          } else if held >= 0.75 {
            (power, cueScale) = (2, 0.85)
          } else {
            (power, cueScale) = (1, 0.72)
          }
          let l2Held = pad.leftTrigger.value > Self.leftHeldThreshold
          state.leftRecoilStart = now
          state.leftRecoilWasHeld = l2Held
          state.leftRecoilConvertedToClick = false
          state.leftRecoilPower = power
          state.leftRecoilFeel = beamFeel
          if cuesEnabled {
            playCueTransient(on: controller,
                             state: &state,
                             baseIntensity: (l2Held ? 0.42 : 0.74) * cueScale,
                             sharpness: l2Held ? 0.65 : 0.94)
          }
        }
      }
      state.pressStart = nil
      state.comboFiredThisCharge = false
      state.wasComboMissilePressed = false
      let releaseMode: RightMode = (state.waitCleanReleaseForDetent || suppressClick)
        ? .off
        : baseIdleMode
      apply(releaseMode, to: right, state: &state)
    }

    let leftValue = pad.leftTrigger.value
    let leftMode: LeftMode
    if let recoilStart = state.leftRecoilStart {
      var elapsed = now - recoilStart
      // Smoothly cross-over if the player presses or releases L2 mid-recoil:
      // - Pressing L2 during an active unheld snap immediately yields to held vibration (never blocks
      //   lock-on); pressing L2 during the post-click .off retract finishes recoil cleanly.
      // - Releasing L2 early during a held kick restarts as a crisp physical unheld click snap.
      if !state.leftRecoilWasHeld && leftValue > Self.leftHeldThreshold {
        if elapsed < Self.leftUnheldClickSnapDuration {
          state.leftRecoilWasHeld = true
        } else {
          state.leftRecoilStart = nil
          state.leftRecoilConvertedToClick = false
        }
      } else if state.leftRecoilWasHeld && !state.leftRecoilConvertedToClick
                  && leftValue <= 0.10 && elapsed < Self.leftRecoilKickDuration {
        state.leftRecoilWasHeld = false
        state.leftRecoilConvertedToClick = true
        state.leftRecoilStart = now
        elapsed = 0
      }

      if state.leftRecoilStart == nil {
        leftMode = baseLeftMode
      } else if state.leftRecoilWasHeld {
        if elapsed < Self.leftRecoilKickDuration {
          leftMode = .heldRecoilKick(state.leftRecoilFeel, strengthLevel, state.leftRecoilPower)
        } else if elapsed < Self.leftRecoilTotalDuration {
          leftMode = .heldRecoilTail(state.leftRecoilFeel, strengthLevel)
        } else {
          state.leftRecoilStart = nil
          state.leftRecoilConvertedToClick = false
          leftMode = baseLeftMode
        }
      } else {
        if elapsed < Self.leftUnheldClickSnapDuration {
          leftMode = .unheldClickSnap(strengthLevel, state.leftRecoilPower)
        } else if elapsed < Self.leftUnheldClickTotalDuration {
          leftMode = .off
        } else {
          state.leftRecoilStart = nil
          state.leftRecoilConvertedToClick = false
          leftMode = baseLeftMode
        }
      }
    } else if hasChargeBeam,
              !state.comboFiredThisCharge,
              right.value > 0.5,
              let start = state.pressStart,
              (now - start) >= Self.chargeDelay,
              leftValue <= 0.10 {
      // Quietly pre-park L2's worm-gear carriage at 1.0 while R2's charge rumble is active so
      // releasing R2 gets a full 100%-stroke (1.0 -> 0.0) mechanical click on L2.
      leftMode = .off
    } else {
      leftMode = baseLeftMode
    }
    applyLeft(leftMode, to: pad.leftTrigger, state: &state)
  }

  private func updateLightbar(_ controller: GCController, state: inout PadState, tint: LightTint?) {
    guard let light = controller.light else { return }
    if let tint {
      if state.originalLightColor == nil {
        state.originalLightColor = light.color
      }
      guard state.lightTint != tint else { return }
      state.lightTint = tint
      light.color = GCColor(red: tint.r, green: tint.g, blue: tint.b)
    } else if state.lightTint != nil {
      state.lightTint = nil
      if let original = state.originalLightColor {
        light.color = original
        // Re-capture on next gameplay entry so custom colors picked in Controller Lights persist.
        state.originalLightColor = nil
      }
    }
  }

  private func apply(_ mode: RightMode, to trigger: GCDualSenseAdaptiveTrigger, state: inout PadState) {
    guard mode != state.right else { return }
    state.right = mode
    switch mode {
    case .off:
      trigger.setModeOff()
    case .softReady(let feel, let strengthLevel):
      let scale = Self.triggerStrengthScale(level: strengthLevel)
      // Gentle, short-travel tactile detent for single shots (goes slack automatically during rapid fire).
      let (startPos, endPos, baseStrength): (Float, Float, Float)
      switch feel {
      case .power:     (startPos, endPos, baseStrength) = (0.30, 0.43, 0.30)
      case .heavy:     (startPos, endPos, baseStrength) = (0.28, 0.44, 0.38)
      case .electric:  (startPos, endPos, baseStrength) = (0.31, 0.43, 0.26)
      case .searing:   (startPos, endPos, baseStrength) = (0.29, 0.43, 0.34)
      case .hypermode: (startPos, endPos, baseStrength) = (0.29, 0.43, 0.38)
      }
      trigger.setModeWeaponWithStartPosition(startPos, endPosition: endPos,
                                             resistiveStrength: Self.clamp01(baseStrength * scale))
    case .classicReady(let feel, let strengthLevel):
      let scale = Self.triggerStrengthScale(level: strengthLevel)
      // Classic firm wall that gives way with a click just before the 0.5 fire point, tuned per beam.
      let (startPos, endPos, baseStrength): (Float, Float, Float)
      switch feel {
      case .power:     (startPos, endPos, baseStrength) = (0.25, 0.45, 0.60)
      case .heavy:     (startPos, endPos, baseStrength) = (0.20, 0.46, 0.78)
      case .electric:  (startPos, endPos, baseStrength) = (0.26, 0.44, 0.52)
      case .searing:   (startPos, endPos, baseStrength) = (0.24, 0.45, 0.72)
      case .hypermode: (startPos, endPos, baseStrength) = (0.22, 0.45, 0.85)
      }
      trigger.setModeWeaponWithStartPosition(startPos, endPosition: endPos,
                                             resistiveStrength: Self.clamp01(baseStrength * scale))
    case .charging(let level, let feel, let strengthLevel):
      let scale = Self.triggerStrengthScale(level: strengthLevel)
      let progress = Float(level) / 10
      let (ampMin, ampSpan, freqMin, freqSpan): (Float, Float, Float, Float)
      switch feel {
      case .power:     (ampMin, ampSpan, freqMin, freqSpan) = (0.15, 0.45, 0.12, 0.18)
      case .heavy:     (ampMin, ampSpan, freqMin, freqSpan) = (0.18, 0.50, 0.08, 0.14)
      case .electric:  (ampMin, ampSpan, freqMin, freqSpan) = (0.16, 0.46, 0.18, 0.22)
      case .searing:   (ampMin, ampSpan, freqMin, freqSpan) = (0.18, 0.48, 0.15, 0.21)
      case .hypermode: (ampMin, ampSpan, freqMin, freqSpan) = (0.22, 0.53, 0.16, 0.22)
      }
      trigger.setModeVibrationWithStartPosition(0.0,
                                                amplitude: Self.clamp01((ampMin + ampSpan * progress) * scale),
                                                frequency: Self.clamp01(freqMin + freqSpan * progress))
    case .charged(let feel, let strengthLevel):
      let scale = Self.triggerStrengthScale(level: strengthLevel)
      let (amp, freq): (Float, Float)
      switch feel {
      case .power:     (amp, freq) = (0.70, 0.32)
      case .heavy:     (amp, freq) = (0.76, 0.24)
      case .electric:  (amp, freq) = (0.72, 0.42)
      case .searing:   (amp, freq) = (0.76, 0.38)
      case .hypermode: (amp, freq) = (0.82, 0.40)
      }
      trigger.setModeVibrationWithStartPosition(0.0,
                                                amplitude: Self.clamp01(amp * scale),
                                                frequency: freq)
    }
  }

  private func applyLeft(_ mode: LeftMode, to trigger: GCDualSenseAdaptiveTrigger, state: inout PadState) {
    guard mode != state.left else { return }
    state.left = mode
    switch mode {
    case .off:
      trigger.setModeOff()
    case .featherWhisper(let strengthLevel):
      if #available(iOS 15.4, tvOS 15.4, *) {
        // Single 1-zone (40%..50%) feather whisper right at the lock-on engagement point;
        // 0.0 from 0%..40% AND 0.0 from 50%..100% so holding L2 down has zero pushback or fatigue.
        // Aligned to DualSense's 1/8 (0.125) hardware force quantization grid (step 1 / step 2).
        let s: Float = (strengthLevel >= 2) ? 0.26 : 0.13
        let strengths = GCDualSenseAdaptiveTrigger.PositionalResistiveStrengths(
          values: (0.0, 0.0, 0.0, 0.0, s, 0.0, 0.0, 0.0, 0.0, 0.0)
        )
        trigger.setModeFeedback(resistiveStrengths: strengths)
      } else {
        trigger.setModeOff()
      }
    case .softCushion(let strengthLevel):
      // Aligned to DualSense's 1/8 hardware quantization grid so Light / Medium / Strong differ.
      let (startPos, strength): (Float, Float) = switch strengthLevel {
      case 0: (0.55, 0.13)
      case 2: (0.45, 0.26)
      default: (0.45, 0.13)
      }
      trigger.setModeFeedbackWithStartPosition(startPos, resistiveStrength: strength)
    case .unheldClickSnap(let strengthLevel, let powerTier):
      // Driving ModeFeedback at startPosition 0.0 immediately spins the L2 worm-gear servo across
      // the full track into the 0.0 front stop even while L2 is untouched, creating a crisp click.
      let levelScale: Float = (strengthLevel == 0) ? 0.85 : 1.0
      let powerScale: Float = (powerTier >= 3) ? 1.0 : (powerTier == 2 ? 0.92 : 0.82)
      trigger.setModeFeedbackWithStartPosition(0.0,
                                               resistiveStrength: Self.clamp01(levelScale * powerScale))
    case .heldRecoilKick(let feel, let strengthLevel, let powerTier):
      let scale = Self.triggerStrengthScale(level: strengthLevel)
      let powerScale: Float = (powerTier >= 3) ? 1.0 : (powerTier == 2 ? 0.82 : 0.65)
      let (amp, freq): (Float, Float)
      switch feel {
      case .power:     (amp, freq) = (0.72, 0.34)
      case .heavy:     (amp, freq) = (0.82, 0.22)
      case .electric:  (amp, freq) = (0.70, 0.46)
      case .searing:   (amp, freq) = (0.78, 0.38)
      case .hypermode: (amp, freq) = (0.85, 0.42)
      }
      trigger.setModeVibrationWithStartPosition(0.0,
                                                amplitude: Self.clamp01(amp * powerScale * scale),
                                                frequency: freq)
    case .heldRecoilTail(_, let strengthLevel):
      let scale = Self.triggerStrengthScale(level: strengthLevel)
      trigger.setModeVibrationWithStartPosition(0.0,
                                                amplitude: Self.clamp01(0.28 * scale),
                                                frequency: 0.18)
    }
  }

  private func switchAllOff() {
    for controller in GCController.controllers() {
      guard let pad = controller.extendedGamepad as? GCDualSenseGamepad else { continue }
      pad.rightTrigger.setModeOff()
      pad.leftTrigger.setModeOff()
      let id = ObjectIdentifier(controller)
      if let original = states[id]?.originalLightColor, states[id]?.lightTint != nil {
        controller.light?.color = original
      }
    }
    states.removeAll()
  }
}
