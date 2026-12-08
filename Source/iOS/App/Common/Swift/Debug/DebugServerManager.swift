// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later
//
// TARGET PATH (when integrated):
//   Source/iOS/App/Common/Swift/Debug/DebugServerManager.swift
//
// Lifecycle owner for the debug/benchmark HTTP server, and self-gating. DEBUG builds start it on loopback
// (USB `iproxy 8723 8723`). Release sideload builds start it only after the user turns on Settings → Debug →
// Perf Test Bench, and then accept LAN clients that present the bearer token (`allowsNonLoopbackClients`).
// The App Store build never starts it (`isEnabled`).
//
// ObjC visibility: this is `@objc`/NSObject so EmulationCoordinator.mm (ObjC++)
// can call `[DebugServerManager.shared start]` through the generated
// iCube-Swift.h.

import Foundation
import Security
import PVWebServer
#if canImport(UIKit)
import UIKit
#endif

/// Reference-counted wrapper around `UIApplication.isIdleTimerDisabled`.
///
/// Two independent features need the device awake, and the flag is a single global: a game on
/// screen, and the debug/bench HTTP server. Setting the flag directly meant whoever finished
/// last re-enabled sleep for the other — exiting a game to the library re-armed auto-lock even
/// though a remote test session was still driving the app over `iproxy`, and the phone then
/// locked, iOS suspended the app, and every later request failed with a connection reset.
/// Game Mode does not inhibit auto-lock; only this flag does.
/// Swift-only on purpose: `release` is a reserved Objective-C selector, so this type is never
/// exposed to ObjC. ObjC++ callers should go through `DebugServerManager` instead.
///
/// Deliberately NOT `@MainActor`: the emulation reason is dropped from `deinit`, which is a
/// nonisolated context. The reason set is guarded by a lock and the UIKit flag is only ever
/// touched on the main thread.
enum KeepAwake {
  enum Reason: Hashable {
    case emulation
    case debugServer
    case dsuController
  }

  private static let lock = NSLock()
  // Refcounted per reason so overlapping lifecycles (e.g. view recreation or nested callers)
  // never prematurely re-enable auto-lock while a reason is still held.
  private static var reasonCounts: [Reason: Int] = [:]
  // PrimeHack for iPad: reasons that are held but do not count for now (idle sleep protection:
  // nobody has touched the controller for a while, so Auto-Lock may take the screen). Guarded by
  // `lock` like `reasonCounts`; the holds themselves stay balanced.
  private static var suspendedReasons: Set<Reason> = []

  /// Keep the device awake for `reason` until the matching `release`.
  static func acquire(_ reason: Reason) {
    update { counts in
      let previous = counts[reason, default: 0]
      counts[reason] = previous + 1
      if previous == 0 {
        _ = suspendedReasons.remove(reason)
      }
    }
  }

  /// Drop `reason`; the device may sleep again once no reason remains.
  static func release(_ reason: Reason) {
    update { counts in
      guard let current = counts[reason] else { return }
      if current <= 1 {
        counts.removeValue(forKey: reason)
        // The next holder of this reason starts awake.
        _ = suspendedReasons.remove(reason)
      } else {
        counts[reason] = current - 1
      }
    }
  }

  /// While suspended, a held `reason` stops keeping the device awake; its holds are untouched, and
  /// the suspension ends with the reason's last `release`.
  static func setSuspended(_ reason: Reason, _ suspended: Bool) {
    update { counts in
      if suspended {
        if counts[reason] != nil {
          _ = suspendedReasons.insert(reason)
        }
      } else {
        _ = suspendedReasons.remove(reason)
      }
    }
  }

  private static func update(_ body: (inout [Reason: Int]) -> Void) {
    lock.lock()
    body(&reasonCounts)
    let disabled = reasonCounts.keys.contains { !suspendedReasons.contains($0) }
    let count = reasonCounts.values.reduce(0, +)
    lock.unlock()

    if Thread.isMainThread {
      apply(disabled, count)
    } else {
      // Re-read the latest state under lock on the main thread so an earlier off-main update
      // cannot overwrite a newer synchronous main-thread acquire/release.
      DispatchQueue.main.async {
        lock.lock()
        let latestDisabled = reasonCounts.keys.contains { !suspendedReasons.contains($0) }
        let latestCount = reasonCounts.values.reduce(0, +)
        lock.unlock()
        apply(latestDisabled, latestCount)
      }
    }
  }

  private static func apply(_ disabled: Bool, _ count: Int) {
    #if canImport(UIKit)
    guard UIApplication.shared.isIdleTimerDisabled != disabled else { return }
    UIApplication.shared.isIdleTimerDisabled = disabled
    NSLog("[KeepAwake] idle timer disabled = \(disabled) (reasons held: \(count))")
    #endif
  }
}

@objc(DebugServerManager)
@MainActor
final class DebugServerManager: NSObject {
  @objc(sharedManager) static let shared = DebugServerManager()

  /// Set by POST /api/debug/boot (default true) and consumed once by EmulationScreen: skip the
  /// "Waiting for JIT" prompt and go straight to the no-JIT path, exactly as tapping
  /// "Use No JIT Mode (Slow)" would. Main-thread only. Never set by any user-facing path.
  static var skipJITPromptOnce = false

  private(set) var isRunning = false
  private var routesRegistered = false
  private(set) var serverURL: String = ""

  /// Port for the loopback debug API. Reach it over USB with:
  ///   iproxy 8723 8723
  static let port: UInt16 = 8723

  /// True when the server is running because the user explicitly asked for it,
  /// rather than because this is a DEBUG build where it is always on. An explicit
  /// opt-in earns LAN reachability: usbmux TCP forwarding to an ordinary app port
  /// does not reach a Release (AppStore) build on iOS 26, so a loopback-only bench
  /// there is a toggle that silently does nothing.
  private static var isExplicitOptIn: Bool {
    #if DEBUG
    return false
    #else
    return UserDefaults.standard.bool(forKey: DebugServerManager.enabledDefaultsKey)
    #endif
  }

  /// UserDefaults key holding the LAN bench token.
  nonisolated static let tokenDefaultsKey = "ICubeBenchServerToken"

  /// The token a LAN client must present. Generated once and persisted, so
  /// tooling configured with it keeps working across launches; rotating it is a
  /// matter of clearing this key. 256 bits from the system CSPRNG.
  ///
  /// Only meaningful when the bench is LAN-reachable — loopback callers (USB via
  /// iproxy, and anything on-device) are exempt.
  static var lanToken: String {
    let d = UserDefaults.standard
    if let existing = d.string(forKey: tokenDefaultsKey), !existing.isEmpty { return existing }
    var bytes = [UInt8](repeating: 0, count: 32)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    let token = bytes.map { String(format: "%02x", $0) }.joined()
    d.set(token, forKey: tokenDefaultsKey)
    return token
  }

  private let server = NativeWebServer(
    port: DebugServerManager.port,
    allowsNonLoopbackClients: DebugServerManager.isExplicitOptIn,
    requiredToken: DebugServerManager.isExplicitOptIn ? DebugServerManager.lanToken : nil)
  private let routes = DebugAPIRoutes()

  override private init() { super.init() }

  /// UserDefaults key for the Release-build opt-in. Default OFF.
  nonisolated static let enabledDefaultsKey = "ICubeBenchServerEnabled"

  /// Whether the server is permitted to run. Always true in DEBUG; in Release
  /// only when the user has opted in via the "Perf Test Bench (HTTP)" toggle;
  /// never in the App Store build.
  private var isEnabled: Bool {
    #if APPSTORE
    // The App Store build never runs the bench server; the Debug leaf that toggles it is not shown there.
    return false
    #elseif DEBUG
    return true
    #else
    return UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey)
    #endif
  }

  private var isStarting = false
  private var keepAwakeAcquired = false
  private var startGeneration: UInt64 = 0

  /// Start the server. No-op unless permitted (see `isEnabled`).
  @objc func start() {
    guard isEnabled else { return }
    guard !isRunning && !isStarting else { return }
    isStarting = true
    startGeneration &+= 1
    let gen = startGeneration
    if !routesRegistered {
      routesRegistered = true
      server.webSocketHandler = { path, socket in
        guard path == "/ws/events" else { return false }
        DebugEventBus.shared.attach(socket)
        return true
      }
      DebugEventBus.shared.startProducers()
      routes.registerRoutes(on: server)
      // Listener died after it was up (seen after ~100 loopback connections on iOS 26): mark
      // stopped and bring it back, otherwise every later request is reset with no log line.
      server.onListenerLost = { [weak self] _ in
        Task { @MainActor in
          guard let self else { return }
          self.isRunning = false
          if self.keepAwakeAcquired {
            self.keepAwakeAcquired = false
            KeepAwake.release(.debugServer)
          }
          try? await Task.sleep(for: .seconds(1))
          self.start()
        }
      }
    }
    Task {
      do {
        try await server.start()
        guard self.startGeneration == gen, self.isStarting else {
          self.server.stop()
          return
        }
        self.isStarting = false
        self.isRunning = true
        // A remote session drives the app with no touches, so the phone would otherwise
        // auto-lock and iOS would suspend the app out from under the test.
        if !self.keepAwakeAcquired {
          self.keepAwakeAcquired = true
          KeepAwake.acquire(.debugServer)
        }
        self.serverURL = self.server.serverURL?.absoluteString ?? "http://127.0.0.1:\(Self.port)/"
        if self.server.allowsNonLoopbackClients {
          // Say the LAN address, because that is the one that will actually work:
          // this path exists precisely because USB forwarding does not reach here.
          let lan = PVWebServer.shared.ipAddress.map { "http://\($0):\(Self.port)/" } ?? "(no LAN address yet)"
          NSLog("[DebugServer] listening on \(self.serverURL) and \(lan) "
                + "(LAN reachable: Perf Test Bench is on in a non-DEBUG build; "
                + "LAN requests need Authorization: Bearer <token> — see Settings > Debug)")
        } else {
          NSLog("[DebugServer] listening on \(self.serverURL) (loopback only; iproxy to reach over USB)")
        }
      } catch {
        if self.startGeneration == gen {
          self.isStarting = false
          self.isRunning = false
        }
        NSLog("[DebugServer] failed to start: \(error.localizedDescription)")
      }
    }
  }

  @objc func stop() {
    guard isRunning || isStarting else { return }
    startGeneration &+= 1
    DebugEventBus.shared.stopProducers()
    server.stop()
    isStarting = false
    isRunning = false
    if keepAwakeAcquired {
      keepAwakeAcquired = false
      KeepAwake.release(.debugServer)
    }
    serverURL = ""
  }
}
