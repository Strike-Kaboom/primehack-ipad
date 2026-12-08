// Copyright 2022 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "DolphinCoreService.h"
#import "DOLConfigBridge.h"

#import "Core/Config/UISettings.h"
#import "AudioCommon/Enums.h" // DPL2Quality (MainSettings.h only forward-declares it)
#import "Core/Config/MainSettings.h"
#import "Core/Config/GraphicsSettings.h"
#import "VideoCommon/VideoConfig.h" // Defines TriState enum (GraphicsSettings.h only forward-declares it)
#import "Core/Core.h"
#import "Core/DolphinAnalytics.h"
#import "Core/HW/GCPad.h"
#import "Core/HW/Wiimote.h"
#import "Core/PowerPC/PowerPC.h"
#import "Core/System.h"
#ifdef USE_RETRO_ACHIEVEMENTS
#import "Core/AchievementManager.h"
#endif

#import "Common/FileUtil.h"
#import "Common/Logging/LogManager.h"
#import "Common/MsgHandler.h"

#import "InputCommon/ControllerInterface/ControllerInterface.h"
#import "InputCommon/InputConfig.h"

#import "UICommon/UICommon.h"

#import "Swift.h"
#import "EmulationCoordinator.h"
#import "FastmemManager.h"
#import "FoundationStringUtil.h"
#import "HostQueue.h"
#import "LocalizationUtil.h"
#import "MsgAlertManager.h"
#include "Common/Config/Config.h"

#import "PGOFlush.h"
#import "TVEmulationBridge.h"

#include <atomic>
#include <chrono>
#include <cstdlib>
#include <memory>
#include <mutex>
#include <thread>
#include <unistd.h>

namespace {
/// How long termination waits for the core to stop before saving and exiting anyway.
constexpr auto kTerminateStopTimeout = std::chrono::seconds(3);
constexpr auto kTerminateStopPoll = std::chrono::milliseconds(5);
std::atomic<bool> s_resumeSaveInFlight{false};
std::atomic<bool> s_resumeSavedSinceActive{false};

/// Runs before the C++ static destructors inside exit(), saves the config, and ends the process.
///
/// exit() is reached two ways, both while other threads still run: after willTerminate (the user
/// swiping the app away), and straight from UIKit's SIGTERM handler, which skips willTerminate and
/// can land mid-game. The static destructors that follow destroy Config's layers and mutexes; a
/// dirty Base layer saving itself from its destructor, or any thread still calling Config::Get,
/// then locks a destroyed mutex and throws "mutex lock failed: Invalid argument" (Sentry ICUBE-G
/// from willTerminate, ICUBE-FJ from SIGTERM). atexit handlers run in reverse registration order,
/// so registering this after UICommon::Init (and again in willTerminate) runs it before them.
void ExitWithoutStaticDestructors()
{
  ICubePGOFlush();
  Config::Save();
  _exit(0);
}

template <typename T>
static inline void SetBaseIfUnspecified(const Config::Info<T>& info, const T& value)
{
  // Seed the default ONLY when the key has never been written to the persisted Base layer.
  // The old check (active layer == Base) re-applied the default on EVERY launch and clobbered
  // the user's own UI changes, which also persist to Base — so any toggle the user flipped
  // (Immediate XFB, EFB-copy hacks, etc.) silently reset to this default on the next boot.
  // Checking Base-layer presence instead means: seed on genuine first-run, then respect whatever
  // the user sets. A higher-priority layer (game ini, current-run) still wins at read time.
  if (!Config::GetLayer(Config::LayerType::Base)->Exists(info.GetLocation()))
    Config::SetBase(info, value);
}
}

@implementation DolphinCoreService

+ (void)seedLaunchDefaultsWithFastmemAvailable:(BOOL)fastmemAvailable
{
  SetBaseIfUnspecified(Config::MAIN_USE_GAME_COVERS, true);

  const bool fastmem = fastmemAvailable;
  // PrimeHack for iPad: default to JIT-less Cached Interpreter so fresh or reset offline installs
  // boot straight into gameplay without presenting the touch-only "Waiting for JIT" modal. When
  // built-in JIT is enabled and acquired, EmulationCoordinator promotes CurrentRun to JITARM64.
  SetBaseIfUnspecified(Config::MAIN_CPU_CORE, PowerPC::CPUCore::CachedInterpreter);
  SetBaseIfUnspecified(Config::MAIN_FASTMEM, fastmem);
  SetBaseIfUnspecified(Config::MAIN_FASTMEM_ARENA, fastmem);
  SetBaseIfUnspecified(Config::MAIN_FAST_DISC_SPEED, true);
  SetBaseIfUnspecified(Config::MAIN_DSP_THREAD, true);
  // Dual-core: intentionally NOT set here. DEFAULT_CPU_THREAD (MainSettings.cpp) is the default,
  // ON since 2026-10-08, so no explicit seed is needed. An earlier
  // SetBaseIfUnspecified(false) was redundant AND made the dual-core toggle appear to force-reset
  // back to off — removing it lets the user's toggle persist normally. (Dual-core ON deadlocks
  // most games on the lean CachedInterpreter, so single-core is the right default — but that IS
  // the upstream default; let the user opt in if they want it.)
  // Speed-first video/CPU defaults
  SetBaseIfUnspecified(Config::GFX_HACK_SKIP_EFB_COPY_TO_RAM, true);
  SetBaseIfUnspecified(Config::GFX_HACK_SKIP_XFB_COPY_TO_RAM, true);
  SetBaseIfUnspecified(Config::GFX_HACK_IMMEDIATE_XFB, true);
  // Texture Cache Accuracy: Fast (0 samples) instead of the fork's Medium (128).
  SetBaseIfUnspecified(Config::GFX_SAFE_TEXTURE_CACHE_COLOR_SAMPLES, 0);
  // "Ignore Format Changes" off: emulate EFB format changes.
  SetBaseIfUnspecified(Config::GFX_HACK_EFB_EMULATE_FORMAT_CHANGES, true);
  // GFX_HACK_VI_SKIP: do NOT default ON on this rebaseline. VISkip lets the throttle DROP VI
  // interrupts (VideoInterface.cpp:987 early-returns before asserting IR_INT) whenever the core
  // lags >~20ms, as a catch-up. On HEAD's lean CachedInterpreter, CPU-heavy titles run
  // CHRONICALLY >20ms behind realtime, so VISkip pins PERMANENTLY on and starves the game of
  // vblank IRQs -> the main loop stalls. That is the "boot lockup": HUD freezes; pause/continue
  // fires ResetThrottle (CoreTiming.cpp:113) which clears the lag flag and unsticks it for a few
  // seconds until it drifts back past the 20ms threshold and re-wedges. Manual downclocking
  // (or the adaptive clock) fixes it by keeping the core inside the 20ms window. NOTE: the good
  // icube-testflight branch ALSO defaults this ON, but its faster custom CIR stays within the
  // window so it never wedges — so this is a lean-CIR-speed limitation, not a wrong default per se.
  SetBaseIfUnspecified(Config::GFX_HACK_VI_SKIP, false);
  // The legacy GFX_HACK_VI_SKIP bool above is NOT what the runtime reads.
  // CoreTimingManager::GetVISkip (CoreTiming.cpp:502-522) consults the tri-state
  // GFX_HACK_VI_SKIP_MODE, which "supersedes the legacy bool" (CoreTiming.cpp:507). Default it to
  // Auto: Auto is the FALLBACK catch-up for when the adaptive clock is OFF (it really helps on some
  // games). When the adaptive clock is ON (the default), the resolver forces VISkip Off at runtime
  // anyway (CoreTiming GetVISkip), so this default only takes effect in the adaptive-off case. The
  // bounded-Auto (4-skip cap) prevents hard-pinning, so it no longer permanently starves vblank
  // IRQs even on the lean CachedInterpreter.
  SetBaseIfUnspecified(Config::GFX_HACK_VI_SKIP_MODE, TriState::Auto);
  SetBaseIfUnspecified(Config::MAIN_ACCURATE_NANS, false);
  SetBaseIfUnspecified(Config::MAIN_SYNC_GPU, false);

  // Enforce safe shader compiler limits
  const int hw = (int)[[NSProcessInfo processInfo] processorCount];
  const int threads = std::max(1, std::min(2, hw - 1));
  SetBaseIfUnspecified(Config::GFX_SHADER_COMPILER_THREADS, threads);
  SetBaseIfUnspecified(Config::GFX_SHADER_PRECOMPILER_THREADS, threads);

  // Compile shaders up front (a one-time wait at boot) rather than on first
  // encounter during gameplay — far better than mid-game stutter on the jitless
  // CPU-bound path. Pairs with the on-disk Metal binary-archive (persists PSOs
  // across launches, so the boot wait shrinks on subsequent runs).
  SetBaseIfUnspecified(Config::GFX_WAIT_FOR_SHADERS_BEFORE_STARTING, true);

  // Prefer asynchronous present on iOS/tvOS by default (can be toggled in UI)
  SetBaseIfUnspecified(Config::GFX_ASYNC_PRESENT, true);

  // Prefer predictable performance on JIT-less installs. Auto fit-window may raise
  // internal resolution several steps on high-density screens; keep it opt-in.
  // SetBaseIfUnspecified preserves the user's explicit resolution selection.
  SetBaseIfUnspecified(Config::GFX_EFB_SCALE, 1);
  // PrimeHack for iPad: the surround decoder delays sound by one block. Low (1024 frames, ~21 ms)
  // instead of High (2048, ~43 ms) keeps spatial audio on AirPods in step with the picture.
  SetBaseIfUnspecified(Config::MAIN_DPL2_QUALITY, AudioCommon::DPL2Quality::Low);

  // PrimeHack for iPad: sharper graphics (3x resolution, 16x anisotropic filtering), applied once
  // as the user's own Base values instead of game INI values, so Settings → Graphics still wins
  // afterwards. The seed above wrote 1x on iCube's first run, so an untouched 1x is lifted once.
  NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
  if (![defaults boolForKey:@"primehack_graphics_defaults_v1"])
  {
    if (Config::GetBase(Config::GFX_EFB_SCALE) == 1)
      Config::SetBase(Config::GFX_EFB_SCALE, 3);
    const AnisotropicFilteringMode af = Config::GetBase(Config::GFX_ENHANCE_MAX_ANISOTROPY);
    if (af == AnisotropicFilteringMode::Default || af == AnisotropicFilteringMode::Force1x)
      Config::SetBase(Config::GFX_ENHANCE_MAX_ANISOTROPY, AnisotropicFilteringMode::Force16x);
    Config::Save();
    [defaults setBool:YES forKey:@"primehack_graphics_defaults_v1"];
  }
}

- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary<UIApplicationLaunchOptionsKey,id>*)launchOptions {
  Core::DeclareAsHostThread();

  UICommon::SetUserDirectory(FoundationToCppString([UserFolderUtil getUserFolder]));
  UICommon::CreateDirectories();

  // Ensure Logger.ini is present in user folder
  NSURL* loggerIniPath = [[NSBundle mainBundle] URLForResource:@"Logger" withExtension:@"ini"];
  if (loggerIniPath) {
    std::string loggerIniCppPath = FoundationToCppString([loggerIniPath path]);
    File::Copy(loggerIniCppPath, File::GetUserPath(F_LOGGERCONFIG_IDX));
  }
  // The copy above never overwrites, so an install made under the old all-types-on default keeps
  // it. Move it to the quiet default before the rewrite below and LogManager's init read it.
  [ICubeLoggerIniMigration
      runAtLaunchWithIniPath:CppToFoundationString(File::GetUserPath(F_LOGGERCONFIG_IDX))];

  // Configure libcurl to use bundled CA bundle for SSL
  NSString* caPath = [[NSBundle mainBundle] pathForResource:@"cacert" ofType:@"pem"];
  if (caPath.length > 0) {
    setenv("CURL_CA_BUNDLE", [caPath UTF8String], 1);
  }

  // Apply UI overrides for console logging and verbosity before logging init
  BOOL logsEnabled = [[NSUserDefaults standardUserDefaults] boolForKey:@"logger_console_enabled"];
  NSInteger verbosity = [[NSUserDefaults standardUserDefaults] integerForKey:@"logger_console_verbosity"];
  if (verbosity <= 0)
    verbosity = ICubeLoggerIniMigration.defaultVerbosity;
  {
    // [Options] keys only (a comment or another section holding the same text is not touched).
    // No window listener exists when LogManager initializes; the debug bench registers and enables
    // its own at runtime, so WriteToWindow stays off: a True here (an old default, or a saved bench
    // run) would make every enabled log line count as having a listener.
    [ICubeLoggerIniMigration
        applyLaunchOptionsToIniPath:CppToFoundationString(File::GetUserPath(F_LOGGERCONFIG_IDX))
                     consoleEnabled:logsEnabled
                          verbosity:verbosity];
  }

  UICommon::Init();
  // MainActor launch dispatch completes this migration/save before CloudSync starts its task.
  [DOLConfigBridge migrateLegacyDefaultISO];

  // Console logging is the diagnostic mode: every log type, at the verbosity chosen above. The
  // file default keeps only the types worth a warning, so widen at runtime (not in the file, which
  // would stay widened once logging is turned off again).
  if (logsEnabled)
  {
    if (auto* logManager = Common::Log::LogManager::GetInstance())
    {
      for (int type = 0; type < static_cast<int>(Common::Log::LogType::NUMBER_OF_LOGS); ++type)
        logManager->SetEnable(static_cast<Common::Log::LogType>(type), true);
    }
  }

#if TARGET_OS_IOS
  // Sweep `.importing` files left by an import that iOS killed mid-copy (see DOLImportStaging).
  [DOLImportStaging removeStaleStagedImportsInFolder:[UserFolderUtil getSoftwareFolder]];
#endif

  // Sweep what an interrupted disc patch left behind (expanded ISOs, half-written copies).
  [DOLDiscPatchSweep sweep];
  // Single-play mod descriptors (Cache/ModRuns) outlive their game only if the app was killed mid-play.
  [DOLModDescriptorStore sweepRuns];

  [[MsgAlertManager shared] registerHandler];

  Common::RegisterStringTranslator([](const char* text) {
    return FoundationToCppString(DOLCoreLocalizedString(CToFoundationString(text)));
  });

  // Default the adaptive clock ON for never-set installs. The adaptive loop in
  // EmulationCoordinator.mm gates on this NSUserDefault (EmulationCoordinator.mm:360) which
  // otherwise defaults false, so the catch-up clock never engaged out of the box. registerDefaults
  // does NOT override a user's explicit choice — only the never-set case — so this is safe for both
  // fresh and existing installs.
  [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"adaptive_clock_enable": @YES}];

  // One-time repair of settings older builds saved by mistake (SettingsRepair.swift). Before the
  // seeds below, so a key it deletes is seeded again where the launch has a value for it.
  const bool fastmemAvailable = [FastmemManager shared].fastmemAvailable;
  [ICubeSettingsRepair runAtLaunchWithFastmemAvailable:fastmemAvailable];

  // Move the old CoreAudio effect chain from UserDefaults into Config. Needs the Base layer, which
  // UICommon::Init() creates above; run from AppDelegate it crashed every launch (ICUBE-FS).
  [DOLConfigBridge migrateLegacyAudioEffectDefaults];

  [DolphinCoreService seedLaunchDefaultsWithFastmemAvailable:fastmemAvailable];

  WindowSystemInfo wsi;
  wsi.type = WindowSystemType::iOS;

  UICommon::InitControllers(wsi);

  // This technically doesn't send any reports since we disabled analytics...
  // However, it initializes DolphinAnalytics, which we need to do before starting any Wii games.
  DolphinAnalytics::Instance().ReportDolphinStart("ios");

#ifdef USE_RETRO_ACHIEVEMENTS
  AchievementManager::GetInstance().Init(nullptr);
  // 2512: SetUpdateCallback became a HookableEvent; the hook must outlive registration.
  static Common::EventHook s_raUpdateHook =
      AchievementManager::GetInstance().update_event.Register([](const AchievementManager::UpdatedItems& items) {
    if (items.failed_login_code != 0) {
      [[NSNotificationCenter defaultCenter] postNotificationName:@"DOLRAFailedLogin" object:nil userInfo:@{ @"code": @(items.failed_login_code) }];
    }
  });
#endif

  // PGO (Profile-Guided Optimization) profile capture. Only active when the linked core was
  // built with DOL_PGO=generate (the weak __llvm_profile_* symbols resolved); a normal shipping
  // build returns 0 from ICubePGOAvailable() and this whole block is skipped. Point the
  // instrumented runtime at <Software>/pgo/icube-%m.profraw — the Software folder is what the
  // in-app web server already serves for download, and %m gives a cross-run merged profile.
  if (ICubePGOAvailable()) {
    NSString* pgoDir = [[UserFolderUtil getSoftwareFolder] stringByAppendingPathComponent:@"pgo"];
    NSError* dirErr = nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:pgoDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:&dirErr];
    if (dirErr) {
      NSLog(@"[PGO] failed to create profile dir %@: %@", pgoDir, dirErr);
    } else {
      NSString* pgoPath = [pgoDir stringByAppendingPathComponent:@"icube-%m.profraw"];
      ICubePGOSetPath([pgoPath UTF8String]);
      NSLog(@"[PGO] instrumented core detected; profiles -> %@", pgoPath);
    }
  }

  // After UICommon::Init created Config's layers, so this runs before their destructors when a
  // SIGTERM sends UIKit straight to exit() mid-game (ICUBE-FJ). See ExitWithoutStaticDestructors.
  std::atexit(ExitWithoutStaticDestructors);

  return YES;
}

- (void)applicationDidBecomeActive:(UIApplication*)application {
  (void)application;
  [TVEmulationBridge setVideoAppInBackground:NO];
  s_resumeSavedSinceActive.store(false, std::memory_order_relaxed);
}

// Pause and resume on resign/become-active belong to PauseArbiter (MainDisplaySceneDelegate): a second
// resume path here ran the game behind the pause menu or Settings after an app switch.
- (void)applicationWillResignActive:(UIApplication*)application {
  DOLHostQueueRunAsync(^{
    // Write out the configuration in case we don't get a chance later
    Config::Save();
  });

  // "Resume Where I Left Off" snapshots GPU state (EFB/texture cache/bbox) via Metal inside
  // State::SaveAsWithResult. Trigger it here in willResignActive while UIApplicationState is still
  // .inactive (foreground) so Metal command buffers are permitted; the background task then keeps
  // the process alive while CPU-only LZ4 compression and atomic temp-file rename finish if the app
  // transitions to background.
  if (!Core::IsRunning(Core::System::GetInstance()))
    return;
  if (s_resumeSavedSinceActive.load(std::memory_order_acquire))
    return;
  if (s_resumeSaveInFlight.exchange(true, std::memory_order_acq_rel))
    return;

  __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
  void (^endTask)(void) = ^{
    void (^finish)(void) = ^{
      if (task == UIBackgroundTaskInvalid)
        return;
      [application endBackgroundTask:task];
      task = UIBackgroundTaskInvalid;
    };
    // UIKit invokes expirationHandler on the main thread and requires endBackgroundTask: to be
    // called synchronously before expirationHandler returns to avoid a watchdog kill.
    if ([NSThread isMainThread])
      finish();
    else
      dispatch_async(dispatch_get_main_queue(), finish);
  };
  task = [application beginBackgroundTaskWithName:@"Save resume state" expirationHandler:endTask];
  struct CancelGate {
    std::mutex mutex;
    bool cancel_requested = false;
    bool capture_committed = false;
  };
  auto gate = std::make_shared<CancelGate>();
  dispatch_semaphore_t snapshotDone = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    const BOOL saved = [TVEmulationBridge
        saveResumeStateKeepingGameRunningWithSnapshotSignal:^{
          dispatch_semaphore_signal(snapshotDone);
        }
                                           tryCommitCapture:^BOOL {
                                             std::lock_guard<std::mutex> lk(gate->mutex);
                                             if (gate->cancel_requested)
                                               return NO;
                                             gate->capture_committed = true;
                                             return YES;
                                           }
                                               shouldCancel:^BOOL {
                                                 std::lock_guard<std::mutex> lk(gate->mutex);
                                                 return gate->cancel_requested ? YES : NO;
                                               }];
    if (saved)
      s_resumeSavedSinceActive.store(true, std::memory_order_release);
    s_resumeSaveInFlight.store(false, std::memory_order_release);
    endTask();
  });

  // Wait briefly while still .inactive (foreground) so Metal GPU readback inside
  // State::SaveAsWithResult completes before UIKit transitions to .background. If the CPU thread
  // is blocked (e.g. an alert), cancel atomically before GPU submission; if GPU readback already
  // committed inside CPUThreadGuard right before the deadline, allow a short drain window.
  if (dispatch_semaphore_wait(snapshotDone,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(500 * NSEC_PER_MSEC))) != 0)
  {
    bool waitDrain = false;
    {
      std::lock_guard<std::mutex> lk(gate->mutex);
      gate->cancel_requested = true;
      waitDrain = gate->capture_committed;
    }
    [TVEmulationBridge notifyResumeSnapshotCancel];
    if (waitDrain)
    {
      dispatch_semaphore_wait(snapshotDone,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)));
    }
  }
}

- (void)applicationDidEnterBackground:(UIApplication*)application {
  // Settle core pause + Dual-Core GPU FIFO quiescing and suppress any background Metal command
  // buffer commits before UIKit revokes GPU access (`gpusReturnNotPermittedKillClient`).
  [TVEmulationBridge quiesceForBackgroundWithTimeoutMs:400];
  // Flush raw GC memory cards and any in-flight save-state writes under a short background task
  // so iOS suspending or reclaiming the app never loses a recent in-game save (GCMemcardRaw's
  // background flush timer only wakes every 15s).
  __block UIBackgroundTaskIdentifier flushTask = UIBackgroundTaskInvalid;
  void (^endFlushTask)(void) = ^{
    void (^finish)(void) = ^{
      if (flushTask == UIBackgroundTaskInvalid)
        return;
      [application endBackgroundTask:flushTask];
      flushTask = UIBackgroundTaskInvalid;
    };
    if ([NSThread isMainThread])
      finish();
    else
      dispatch_async(dispatch_get_main_queue(), finish);
  };
  flushTask = [application beginBackgroundTaskWithName:@"Flush unsaved game data"
                                     expirationHandler:endFlushTask];
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    UICommon::FlushUnsavedData();
    // Kill-safe PGO flush point. A long-running emulator force-killed by iOS while backgrounded
    // never runs willTerminate/atexit, so background is the reliable place to persist counters.
    // No-op on a non-instrumented (shipping) core.
    ICubePGOFlush();
    endFlushTask();
  });
}

- (void)applicationWillTerminate:(UIApplication*)application {
  // Flush PGO counters before anything else (no-op on a shipping build).
  ICubePGOFlush();

  // Save what must survive and stop the core, but tear nothing down. The process is about to die
  // and the system reclaims everything; what it does NOT do is stop our other threads first. The
  // old handler ran Core::Shutdown and UICommon::Shutdown here, which destroy Config's layers and
  // the LogManager while controller, library, web server and Swift timer threads still call
  // Config::Get and log. Those threads then locked destroyed mutexes and threw
  // "mutex lock failed: Invalid argument" (Sentry ICUBE-G: app in the background, main thread in
  // -[UIApplication _terminateWithStatus:]). The same race followed in exit(), whose C++ static
  // destructors run while those threads are alive; see ExitWithoutStaticDestructors.
  DOLHostQueueRunSync(^{
    auto& system = Core::System::GetInstance();

    if (Core::IsRunning(system)) {
      // Stopping flushes memory cards and the save-state worker. iOS allows willTerminate only a
      // few seconds, so never wait past kTerminateStopTimeout: a core that cannot stop in time
      // loses nothing it would not lose to the system's own kill.
      Core::Stop(system);
      const auto deadline = std::chrono::steady_clock::now() + kTerminateStopTimeout;
      while (Core::GetState(system) != Core::State::Uninitialized &&
             std::chrono::steady_clock::now() < deadline)
      {
        std::this_thread::sleep_for(kTerminateStopPoll);
      }
    }

    Config::Save();
  });

  // Every other service's willTerminate and Sentry's termination bookkeeping still run: they come
  // after this method returns. Registered last, this handler is the first to run inside exit(),
  // so the process ends before any C++ static destructor can race a live thread. The next launch
  // is a cold start either way.
  std::atexit(ExitWithoutStaticDestructors);
}

@end
