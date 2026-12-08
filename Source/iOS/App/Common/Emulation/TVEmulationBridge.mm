// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "TVEmulationBridge.h"
#import "AudioVolumeRuntime.h"

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "EmulationCoordinator.h"
#import "EmulationBootParameter.h"
#import "EmulationBootType.h"
#import "iCube-Swift.h"
#import "HostQueue.h"

#import "TVControllerMappingBridge.h"

// C++ Core host messaging
#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <future>
#include <memory>
#include <mutex>
#include <cerrno>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include "Core/HW/ProcessorInterface.h"
#include "Core/HW/DVD/DVDInterface.h"
#include "DiscIO/VolumeDisc.h"
#include "Core/Host.h"
#include "Core/Core.h"
#include "Core/System.h"
#include "Core/State.h"
#include "Core/ConfigManager.h"
#include "Core/TimePlayed.h"
#include "Common/FileUtil.h"
#include "Common/Version.h"
#include "Common/HookableEvent.h"
#include "Core/Config/MainSettings.h"
#include "Core/Config/GraphicsSettings.h"
#include "Common/Config/Config.h"
#include "VideoCommon/AbstractGfx.h"
#include "VideoCommon/Present.h"
#include "VideoCommon/FramebufferManager.h"
#include "VideoCommon/FrameDumper.h"
#include "VideoCommon/PostProcessing.h"
#include "VideoCommon/VideoConfig.h"
#include "UICommon/UICommon.h"
#include "WiimoteEmu/WiimoteEmu.h"
#include "InputCommon/ControllerEmu/ControllerEmu.h"
#import "Core/Config/WiimoteSettings.h"
#import "Core/HW/GCPad.h"
#import "Core/HW/SI/SI_Device.h"
#import "Core/HW/Wiimote.h"

extern std::unique_ptr<VideoCommon::Presenter> g_presenter;
extern std::unique_ptr<FramebufferManager> g_framebuffer_manager;

// Fast-forward: file-scope (not function-local) so both +toggleFastForward and
// +setFastForwardSpeedPercent: can share them — a speed change while FF is already
// running needs to re-apply the multiplier live without toggling isFastForwarding.
static float g_fastForwardOriginalSpeed = 1.0f;
static bool g_isFastForwarding = false;
static NSString * const kFastForwardSpeedPercentDefaultsKey = @"fast_forward_speed_percent";

// Reads the configured fast-forward speed and applies it to the live config.
// 0 = unlimited (throttler disabled). Uses -objectForKey: rather than
// -integerForKey: so an explicit 0 (Unlimited) is distinguishable from the key
// never having been set (which also reads back as 0 from -integerForKey:) —
// otherwise Unlimited could never actually take effect.
static void ApplyConfiguredFastForwardSpeed() {
  NSNumber* stored = [[NSUserDefaults standardUserDefaults] objectForKey:kFastForwardSpeedPercentDefaultsKey];
  NSInteger ffSpeedPercent = stored ? stored.integerValue : 300; // Default to 3x speed
  if (ffSpeedPercent < 0) {
    ffSpeedPercent = 300;
  }

  if (ffSpeedPercent == 0) {
    // Unlimited speed - use throttler disable
    Core::SetIsThrottlerTempDisabled(true);
  } else {
    // Use configured speed multiplier
    Core::SetIsThrottlerTempDisabled(false);
    float speedMultiplier = (float)ffSpeedPercent / 100.0f;
    Config::SetCurrent(Config::MAIN_EMULATION_SPEED, speedMultiplier);
  }
}

// Save-state operations need a running core. Core::IsRunning covers a user pause too: pausing only
// sets the CPU stepping flag. While the core is Starting or Stopping, State::LoadAs/SaveAs run their
// work inline on the calling thread instead of the CPU thread (State's load check accepts Starting,
// SaveAs checks nothing), and the subsystems' DoState assert they are on the CPU thread — DVDThread
// "Condition: Core::IsCPUThread()", Sentry ICUBE-9Y, reached from the Load State menu while a game
// boots. Answering "No" to that dialog crashes the app; "Yes" serializes a core that isn't running.
// Mirrors SaveStateService.resumeDefaultsKey (Swift owns the setting).
static NSString* const kResumeWhereLeftOffDefaultsKey = @"resume_where_left_off";

static bool StateOperationAllowed(Core::System& system, const char* operation)
{
  if (Core::IsRunning(system))
    return true;
  NSLog(@"[SaveState] Ignoring %s: the core is not running (state %d)", operation,
        static_cast<int>(Core::GetState(system)));
  return false;
}

// Core transitions fire synchronously, before a new boot can reuse the same game ID. App-level
// DidStart notifications run later on main and cannot safely distinguish a pending same-title save.
static std::atomic<uint64_t> s_stateSessionIdentifier{1};
static uint64_t CurrentStateSessionIdentifier() {
  static const auto hook = Core::AddOnStateChangedCallback([](Core::State state) {
    if (state == Core::State::Starting || state == Core::State::Stopping || state == Core::State::Uninitialized) {
      s_stateSessionIdentifier.fetch_add(1);
      if (state == Core::State::Stopping || state == Core::State::Uninitialized) {
        g_isFastForwarding = false;
        g_fastForwardOriginalSpeed = 1.0f;
        Core::SetIsThrottlerTempDisabled(false);
      }
    }
  });
  (void)hook;
  return s_stateSessionIdentifier.load();
}

// PrimeHack for iPad: the state session in which the player last asked for a load (a slot, Quick
// Load, the save browser). The boot-time "Resume Where I Left Off" load fills State's undo buffer
// too, with the cold-boot state, and Undo Load must never offer to rewind to that: one press would
// put the game back at its boot logos, and the next auto-save would then overwrite the resume state
// with it. 0 matches no session.
static std::atomic<uint64_t> s_userLoadSession{0};
static std::atomic<double> s_userLoadTime{0.0};
static constexpr double kUndoLoadMaxAgeSeconds = 600.0;

static void RecordUserLoadSession(uint64_t session) {
  s_userLoadTime.store(CACurrentMediaTime(), std::memory_order_relaxed);
  s_userLoadSession.store(session, std::memory_order_release);
}

static void ClearUserLoadSession() {
  s_userLoadTime.store(0.0, std::memory_order_relaxed);
  s_userLoadSession.store(0, std::memory_order_release);
}

static bool IsUserLoadUndoValid() {
  if (s_userLoadSession.load(std::memory_order_acquire) != CurrentStateSessionIdentifier())
    return false;
  const double loaded_at = s_userLoadTime.load(std::memory_order_relaxed);
  if (loaded_at <= 0.0)
    return false;
  const double age = CACurrentMediaTime() - loaded_at;
  return age >= 0.0 && age < kUndoLoadMaxAgeSeconds;
}

// Accept direct StateSaves children only. Resolve the parent to honor configured root symlinks,
// but reject a file symlink so a selected state cannot redirect reads/writes outside that root.
static NSString* CheckedStateSavesPath(NSString* path) {
  if (path.length == 0 || !path.isAbsolutePath || [path.pathComponents containsObject:@".."])
    return nil;
  NSString* root = [NSString stringWithUTF8String:File::GetUserPath(D_STATESAVES_IDX).c_str()];
  root = root.stringByStandardizingPath.stringByResolvingSymlinksInPath;
  NSString* standardized = path.stringByStandardizingPath;
  NSString* parent = standardized.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath;
  if (root.length == 0 || ![parent isEqualToString:root] ||
      [[NSFileManager defaultManager] destinationOfSymbolicLinkAtPath:standardized error:nil] != nil)
    return nil;
  return [parent stringByAppendingPathComponent:standardized.lastPathComponent];
}

// A failed lookup is not absence. Reject symlinks/directories even when replacement was approved.
static bool ClassicSlotDestinationPermitted(NSString* path, bool allowOverwrite) {
  struct stat info;
  if (lstat(path.fileSystemRepresentation, &info) == 0)
    return allowOverwrite && S_ISREG(info.st_mode);
  return errno == ENOENT;
}

static bool IsHistoryPathForGame(NSString* path, NSString* gameID) {
  NSString* name = path.lastPathComponent;
  NSRange marker = [name rangeOfString:@".quick-" options:NSBackwardsSearch];
  if (gameID.length == 0 || [gameID isEqualToString:@"."] || [gameID isEqualToString:@".."] ||
      [gameID rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
      [gameID containsString:@"/"] || [gameID containsString:@"\\"] ||
      marker.location == NSNotFound || ![name hasSuffix:@".s01"] ||
      ![[name substringToIndex:marker.location] isEqualToString:gameID])
    return false;
  NSString* uuid = [[name substringFromIndex:NSMaxRange(marker)] stringByDeletingPathExtension];
  return uuid.length == 36 && [[NSUUID alloc] initWithUUIDString:uuid] != nil;
}

@interface TVSaveStateSnapshot ()
@property (nonatomic, readwrite, copy) NSString* filePath;
@property (nonatomic, readwrite, copy) NSString* gameID;
@property (nonatomic, readwrite) NSInteger playTimeSeconds;
@property (nonatomic, readwrite, copy) NSDate* savedAt;
@property (nonatomic, readwrite) uint64_t sessionIdentifier;
@end

@implementation TVSaveStateSnapshot
@end

@implementation TVEmulationBridge

+ (void)runWithBootParameter:(EmulationBootParameter*)param {
  [[EmulationCoordinator shared] runEmulationWithBootParameter:param];
}

+ (void)stop {
  // Programmatic replacement/debug stops keep their stop-always behavior. User Quit uses the
  // result-bearing entrypoint below so a failed auto-save can be retried or explicitly discarded.
  if ([[NSUserDefaults standardUserDefaults] boolForKey:kResumeWhereLeftOffDefaultsKey]) {
    NSString* autoPath = [self autoStateFilePath];
    if (autoPath.length > 0 && StateOperationAllowed(Core::System::GetInstance(), "auto-state save")) {
      if (![self saveStateToPath:autoPath wait:YES])
        NSLog(@"[SaveState] Auto-state save failed during programmatic stop");
    }
  }
  [self stopWithoutSaving];
}

+ (void)stopWithoutSaving {
  g_isFastForwarding = false;
  g_fastForwardOriginalSpeed = 1.0f;
  Core::SetIsThrottlerTempDisabled(false);
  [BootWatchdog clear];
  Host_Message(HostMessageID::WMUserStop);
}

+ (BOOL)stopWithoutSavingForUserExpectedSessionIdentifier:(uint64_t)session {
  const Core::CPUThreadGuard guard(Core::System::GetInstance());
  if (session != CurrentStateSessionIdentifier())
    return NO;
  [self stopWithoutSaving];
  return YES;
}

+ (BOOL)stopForUserWithSavedStatePath:(NSString*)savedStatePath {
  return [self stopForUserWithSavedStatePath:savedStatePath expectedGameID:nil];
}

+ (BOOL)stopForUserWithSavedStatePath:(NSString*)savedStatePath expectedGameID:(NSString*)expectedGameID {
  return [self stopForUserWithSavedStatePath:savedStatePath expectedGameID:expectedGameID expectedSessionIdentifier:CurrentStateSessionIdentifier()];
}

+ (uint64_t)currentSessionIdentifier {
  return CurrentStateSessionIdentifier();
}

namespace {
struct InFlightResumeSave {
  bool snapshot_captured = false;
  std::shared_future<bool> disk_result;
};
}  // namespace

static std::mutex s_resumeSnapshotMutex;
static std::condition_variable s_resumeSnapshotCV;
static bool s_resumeSnapshotActive = false;
static std::shared_ptr<InFlightResumeSave> s_inFlightResumeSave;

namespace {
struct ResumeSnapshotActiveScope {
  bool released = false;
  void Release() {
    if (released)
      return;
    released = true;
    std::lock_guard<std::mutex> lk(s_resumeSnapshotMutex);
    s_resumeSnapshotActive = false;
    s_inFlightResumeSave.reset();
    s_resumeSnapshotCV.notify_all();
  }
  ~ResumeSnapshotActiveScope() { Release(); }
};

static bool SyncFilePathToDisk(const char* path) {
  if (!path || path[0] == '\0')
    return false;
  const int fd = open(path, O_RDONLY);
  if (fd < 0)
    return false;
  const bool ok = (fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0);
  close(fd);
  return ok;
}
}  // namespace

+ (BOOL)stopForUserWithSavedStatePath:(NSString*)savedStatePath expectedGameID:(NSString*)expectedGameID expectedSessionIdentifier:(uint64_t)session {
  auto& system = Core::System::GetInstance();
  NSString* autoPath = nil;
  std::future<bool> completion;
  {
    const Core::CPUThreadGuard guard(system);
    if (session != CurrentStateSessionIdentifier() ||
        (expectedGameID.length > 0 && ![[self currentGameID] isEqualToString:expectedGameID]))
      return NO;
    if ([[NSUserDefaults standardUserDefaults] boolForKey:kResumeWhereLeftOffDefaultsKey] && Core::IsRunning(system)) {
      autoPath = [self autoStateFilePath];
      if (autoPath.length > 0 && savedStatePath.length == 0)
        completion = State::SaveAsWithResult(system, std::string(autoPath.fileSystemRepresentation));
    }
  } // The CPU is free while the worker commits or a confirmed snapshot is copied.
  if (completion.valid() && !completion.get())
    return NO;
  NSString* temporary = nil;
  if (autoPath.length > 0 && savedStatePath.length > 0 && ![savedStatePath isEqualToString:autoPath]) {
    temporary = [autoPath stringByAppendingFormat:@".%@.tmp", NSUUID.UUID.UUIDString];
    if (!File::CopyRegularFile(savedStatePath.fileSystemRepresentation, temporary.fileSystemRepresentation) ||
        !SyncFilePathToDisk(temporary.fileSystemRepresentation)) {
      if (File::Exists(temporary.fileSystemRepresentation))
        File::Delete(temporary.fileSystemRepresentation);
      return NO;
    }
  }
  // Block any new .auto checkpoint and drain all in-flight state compression workers + memcard
  // flushes OUTSIDE CPUThreadGuard (never call FlushUnsavedData inside CPUThreadGuard, which would
  // invert s_state_saves_in_progress -> s_core_mutex lock order).
  {
    std::unique_lock<std::mutex> lk(s_resumeSnapshotMutex);
    s_resumeSnapshotCV.wait(lk, [] { return !s_resumeSnapshotActive; });
    s_resumeSnapshotActive = true;
  }
  ResumeSnapshotActiveScope stopSnapshotScope;
  UICommon::FlushUnsavedData();

  const Core::CPUThreadGuard guard(system);
  if (session != CurrentStateSessionIdentifier() ||
      (expectedGameID.length > 0 && ![[self currentGameID] isEqualToString:expectedGameID])) {
    if (temporary && File::Exists(temporary.fileSystemRepresentation))
      File::Delete(temporary.fileSystemRepresentation);
    return NO;
  }
  if (temporary && !File::Rename(temporary.fileSystemRepresentation, autoPath.fileSystemRepresentation)) {
    File::Delete(temporary.fileSystemRepresentation);
    return NO;
  }
  [self stopWithoutSaving];
  return YES;
}

// Generation of the newest pause/resume request. An async job runs only if it is still the newest, so a
// request made later (a claim's pause, a release's resume) supersedes one still waiting on a busy host queue.
//
// The async entry points bump the generation lock-free: they run on main at resign/become-active and must
// never wait behind a job that is inside SetState (which waits for the CPU thread, and for an alert main
// has to answer). The mutex only orders a job's "compare, then SetState" against a SYNC pause/resume's
// "bump, then SetState", and the sync path already waits on Core's own locks behind an in-flight SetState.
static std::atomic<uint64_t> s_pauseRequestGeneration{0};
// Newest generation whose request has been applied or dropped. Behind s_pauseRequestGeneration while an
// async job is still waiting on the host queue (or inside its SetState).
static std::atomic<uint64_t> s_pauseSettledGeneration{0};
static std::mutex s_pauseRequestMutex;

static void SettlePauseGeneration(uint64_t generation) {
  uint64_t settled = s_pauseSettledGeneration.load();
  while (settled < generation && !s_pauseSettledGeneration.compare_exchange_weak(settled, generation)) {
  }
}

// The caller applies the request itself right after this returns, which supersedes every queued job.
static void BumpPauseGenerationSync() {
  std::lock_guard<std::mutex> lock(s_pauseRequestMutex);
  SettlePauseGeneration(s_pauseRequestGeneration.fetch_add(1) + 1);
}

static void RunPauseRequestAsync(Core::State from, Core::State to) {
  const uint64_t generation = s_pauseRequestGeneration.fetch_add(1) + 1;
  DOLHostQueueRunAsync(^{
    std::lock_guard<std::mutex> lock(s_pauseRequestMutex);
    auto& system = Core::System::GetInstance();
    // PrimeHack for iPad: while another thread holds CPUThreadGuard (e.g. a background resume
    // save), Core::GetState temporarily reports Paused. For pause requests, check IsRunning() so
    // SetState waits behind the guard on s_core_mutex instead of silently dropping the pause.
    const bool eligible = (to == Core::State::Paused)
        ? Core::IsRunning(system)
        : (Core::GetState(system) == from);
    if (generation == s_pauseRequestGeneration.load() && eligible) {
      Core::SetState(system, to);
    }
    SettlePauseGeneration(generation);
  });
}

+ (void)pause {
  BumpPauseGenerationSync();
  Core::SetState(Core::System::GetInstance(), Core::State::Paused);
}

+ (void)resume {
  BumpPauseGenerationSync();
  Core::SetState(Core::System::GetInstance(), Core::State::Running);
}

+ (void)pauseAsync {
  RunPauseRequestAsync(Core::State::Running, Core::State::Paused);
}

+ (void)resumeAsync {
  RunPauseRequestAsync(Core::State::Paused, Core::State::Running);
}

+ (void)resetSystem {
  const uint64_t generation = s_pauseRequestGeneration.fetch_add(1) + 1;
  DOLHostQueueRunAsync(^{
    std::lock_guard<std::mutex> lock(s_pauseRequestMutex);
    auto& system = Core::System::GetInstance();
    // A game can be booted but Paused (e.g. from the pause menu), not just Running.
    // Guard on "no game booted at all" instead of "not currently Running", otherwise
    // Reset System silently no-ops whenever it's invoked from the pause menu.
    if (!Core::IsUninitialized(system)) {
      system.GetProcessorInterface().ResetButton_Tap();
      if (generation == s_pauseRequestGeneration.load() &&
          Core::GetState(system) == Core::State::Paused) {
        Core::SetState(system, Core::State::Running);
      }
    }
    SettlePauseGeneration(generation);
  });
}

+ (BOOL)isPaused {
  return Core::GetState(Core::System::GetInstance()) == Core::State::Paused;
}

+ (TVDiscChangeResult)changeDiscAtPath:(NSString*)path {
  // Never eject before validating: stale library entries and non-disc launchers must leave the
  // current disc untouched. The Swift picker filters first; this is the authoritative recheck.
  BOOL directory = NO;
  NSFileManager* files = NSFileManager.defaultManager;
  if (!path.isAbsolutePath || ![files fileExistsAtPath:path isDirectory:&directory] || directory ||
      ![files isReadableFileAtPath:path]) {
    return TVDiscChangeResultFileUnavailable;
  }
  const std::string disc_path(path.fileSystemRepresentation);
  const auto disc = DiscIO::CreateDisc(disc_path);
  if (!disc || (disc->GetVolumeType() != DiscIO::Platform::GameCubeDisc &&
                disc->GetVolumeType() != DiscIO::Platform::WiiDisc)) {
    return TVDiscChangeResultInvalidDisc;
  }

  auto& system = Core::System::GetInstance();
  if (!Core::IsRunning(system))
    return TVDiscChangeResultNoRunningGame;

  // Upstream's Qt frontend uses this guard too. It locks the CPU/core, temporarily assumes CPU
  // thread ownership and restores the prior stepping state; it does not resume behind the menu.
  const Core::CPUThreadGuard guard(system);
  if (!Core::IsRunning(system))
    return TVDiscChangeResultNoRunningGame;
  if ((disc->GetVolumeType() == DiscIO::Platform::WiiDisc) != system.IsWii())
    return TVDiscChangeResultIncompatibleSystem;

  auto& dvd = system.GetDVDInterface();
  if (dvd.HasPendingDiscChange(guard))
    return TVDiscChangeResultPendingInsertion;

  // The string overload retains the core's auto-disc list/index when this is one of its discs,
  // and follows upstream's normal invalidation when manually inserting a different title.
  dvd.ChangeDisc(guard, disc_path);
  return TVDiscChangeResultScheduled;
}

+ (BOOL)hasQueuedPauseRequest {
  return s_pauseSettledGeneration.load() < s_pauseRequestGeneration.load();
}

+ (void)registerMainDisplayView:(UIView*)view {
  [[EmulationCoordinator shared] registerMainDisplayView:view];
}

+ (void)launchGameAtPath:(NSString*)path {
  if (path.length == 0) return;
  EmulationBootParameter* p = [EmulationBootParameter new];
  p.bootType = EmulationBootTypeFile;
  p.path = path;
  NSString* lower = path.lowercaseString;
  p.isNKit = [lower hasSuffix:@".nkit.iso"] || [lower hasSuffix:@".nkit.gcz"] || [lower hasSuffix:@".nkit"]; // best-effort
  [[EmulationCoordinator shared] runEmulationWithBootParameter:p];
}

+ (BOOL)isRunning {
  Core::State s = Core::GetState(Core::System::GetInstance());
  return s == Core::State::Running || s == Core::State::Paused || s == Core::State::Starting;
}

+ (BOOL)saveStateToSlot:(NSInteger)slot wait:(BOOL)wait {
  (void)wait;  // Success always means committed, including callers of the old wait:NO API.
  return [self saveStateSnapshotToSlot:slot] != nil;
}

+ (TVSaveStateSnapshot*)saveStateSnapshotToSlot:(NSInteger)slot {
  return [self saveStateSnapshotToSlot:slot expectedGameID:nil];
}

+ (TVSaveStateSnapshot*)saveStateSnapshotToSlot:(NSInteger)slot expectedGameID:(NSString*)expectedGameID {
  return [self saveStateSnapshotToSlot:slot expectedGameID:expectedGameID expectedSessionIdentifier:CurrentStateSessionIdentifier()];
}

+ (TVSaveStateSnapshot*)saveStateSnapshotToSlot:(NSInteger)slot expectedGameID:(NSString*)expectedGameID expectedSessionIdentifier:(uint64_t)session {
  return [self saveStateSnapshotToSlot:slot expectedGameID:expectedGameID expectedSessionIdentifier:session expectedPath:nil allowOverwrite:YES];
}

+ (TVSaveStateSnapshot*)saveStateSnapshotToSlot:(NSInteger)slot expectedGameID:(NSString*)expectedGameID expectedSessionIdentifier:(uint64_t)session expectedPath:(NSString*)expectedPath allowOverwrite:(BOOL)allowOverwrite {
  auto& system = Core::System::GetInstance();
  if (slot <= 0 || static_cast<uint64_t>(slot) > UINT32_MAX ||
      !StateOperationAllowed(system, "slot save"))
    return nil;
  TVSaveStateSnapshot* snapshot = nil;
  std::future<bool> completion;
  {
    const Core::CPUThreadGuard guard(system);
    if (!StateOperationAllowed(system, "slot save"))
      return nil;
    NSString* gameID = [self currentGameID];
    if (session != CurrentStateSessionIdentifier() ||
        (expectedGameID.length > 0 && ![gameID isEqualToString:expectedGameID]))
      return nil;
    NSString* path = [self stateFilePathForSlot:slot];
    if (path.length == 0 || gameID.length == 0)
      return nil;
    if (expectedPath && (![path isEqualToString:expectedPath] || !ClassicSlotDestinationPermitted(path, allowOverwrite)))
      return nil;
    snapshot = [TVSaveStateSnapshot new];
    snapshot.filePath = path;
    snapshot.gameID = gameID;
    snapshot.savedAt = NSDate.date;
    snapshot.sessionIdentifier = session;
    snapshot.playTimeSeconds = [self currentGamePlayTimeSeconds];
    completion = State::SaveAsWithResult(system, std::string(path.fileSystemRepresentation));
  } // Metadata capture and serialization were atomic; waiting for disk never holds the CPU lock.
  return completion.get() ? snapshot : nil;
}

+ (BOOL)isStateOperationAllowed {
  return Core::IsRunning(Core::System::GetInstance());
}

+ (TVSaveStateSnapshot*)saveStateSnapshotToPath:(NSString*)path expectedGameID:(NSString*)expectedGameID expectedSessionIdentifier:(uint64_t)session {
  auto& system = Core::System::GetInstance();
  NSString* checkedPath = CheckedStateSavesPath(path);
  if (!checkedPath || !IsHistoryPathForGame(checkedPath, expectedGameID) ||
      [DOLModdedBoot isCurrentBootModded] ||
      !StateOperationAllowed(system, "history save"))
    return nil;
  TVSaveStateSnapshot* snapshot = nil;
  std::future<bool> completion;
  {
    const Core::CPUThreadGuard guard(system);
    if (!StateOperationAllowed(system, "history save") || session != CurrentStateSessionIdentifier() ||
        ![[self currentGameID] isEqualToString:expectedGameID] ||
        [[NSFileManager defaultManager] fileExistsAtPath:checkedPath] ||
        ![CheckedStateSavesPath(checkedPath) isEqualToString:checkedPath])
      return nil;
    snapshot = [TVSaveStateSnapshot new];
    snapshot.filePath = checkedPath;
    snapshot.gameID = expectedGameID;
    snapshot.savedAt = NSDate.date;
    snapshot.sessionIdentifier = session;
    snapshot.playTimeSeconds = [self currentGamePlayTimeSeconds];
    completion = State::SaveAsWithResult(system, std::string(checkedPath.fileSystemRepresentation));
  }
  return completion.get() ? snapshot : nil;
}

+ (void)loadStateFromSlot:(NSInteger)slot {
  int s = (int)slot;
  Core::QueueHostJob([s](Core::System& system) {
    // Checked when the job runs, not when it is queued: the core may still be booting then.
    if (!StateOperationAllowed(system, "slot load"))
      return;
    const uint64_t session = CurrentStateSessionIdentifier();
    NSString* slotPath = [TVEmulationBridge stateFilePathForSlot:s];
    if (slotPath.length == 0)
      return;
    const Core::CPUThreadGuard guard(system);
    if (!StateOperationAllowed(system, "slot load") || session != CurrentStateSessionIdentifier())
      return;
    if (State::LoadAsAndWait(system, std::string(slotPath.fileSystemRepresentation))) {
      RecordUserLoadSession(session);
    }
  });
}

+ (NSString*)currentGameID {
  const std::string game_id = SConfig::GetInstance().GetGameID();
  return [NSString stringWithUTF8String:game_id.c_str()];
}

+ (nullable NSString*)stateFilePathForSlot:(NSInteger)slot {
  const std::string game_id = SConfig::GetInstance().GetGameID();
  if (game_id.empty())
    return nil;
  // Mirror Core/State.cpp MakeStateFilename: "{StateSavesDir}{GameID}.s{NN}".
  NSString* dir = [NSString stringWithUTF8String:File::GetUserPath(D_STATESAVES_IDX).c_str()];
  NSString* gid = [NSString stringWithUTF8String:game_id.c_str()];
  return [NSString stringWithFormat:@"%@%@.s%02ld", dir, gid, (long)slot];
}

+ (NSInteger)currentGamePlayTimeSeconds {
  const std::string game_id = SConfig::GetInstance().GetGameID();
  if (game_id.empty())
    return 0;
  const std::chrono::milliseconds ms = TimePlayed().GetTimePlayed(game_id);
  return static_cast<NSInteger>(ms.count() / 1000);
}

+ (nullable NSString*)autoStateFilePath {
  // A modded disc shares its base game's ID, so it must neither load nor overwrite the vanilla
  // game's resume state (see ModdedBoot). nil skips both the save in `stop` and the load on boot.
  if ([DOLModdedBoot isCurrentBootModded])
    return nil;
  const std::string game_id = SConfig::GetInstance().GetGameID();
  if (game_id.empty())
    return nil;
  NSString* dir = [NSString stringWithUTF8String:File::GetUserPath(D_STATESAVES_IDX).c_str()];
  NSString* gid = [NSString stringWithUTF8String:game_id.c_str()];
  return [NSString stringWithFormat:@"%@%@.auto", dir, gid];
}

+ (BOOL)saveStateToPath:(NSString*)path wait:(BOOL)wait {
  (void)wait;
  auto& system = Core::System::GetInstance();
  if (path.length == 0 || !StateOperationAllowed(system, "path save"))
    return NO;
  std::future<bool> completion;
  {
    const Core::CPUThreadGuard guard(system);
    if (!StateOperationAllowed(system, "path save"))
      return NO;
    completion = State::SaveAsWithResult(system, std::string(path.fileSystemRepresentation));
  }
  return completion.valid() ? completion.get() : NO;
}

// The state session whose boot-time resume has been applied. 0 matches no session.
static std::atomic<uint64_t> s_resumeSettledSession{0};

+ (void)setVideoAppInBackground:(BOOL)inBackground {
  SetVideoAppInBackground(inBackground ? true : false);
}

+ (void)quiesceForBackgroundWithTimeoutMs:(NSInteger)timeoutMs {
  const int64_t clampedMs = std::max<int64_t>(50, static_cast<int64_t>(timeoutMs));
  {
    std::unique_lock<std::mutex> lk(s_resumeSnapshotMutex);
    s_resumeSnapshotCV.wait_for(lk, std::chrono::milliseconds(clampedMs), [] {
      return !s_resumeSnapshotActive;
    });
  }

  auto& system = Core::System::GetInstance();
  if (Core::IsRunning(system)) {
    // Capture generation BEFORE dispatch_async (matching RunPauseRequestAsync) and fence against
    // timeout so a delayed worker after a foreground resumeAsync() can never pause an active game.
    const uint64_t generation = s_pauseRequestGeneration.fetch_add(1) + 1;
    auto timedOut = std::make_shared<std::atomic<bool>>(false);
    dispatch_semaphore_t settled = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
      {
        std::lock_guard<std::mutex> lock(s_pauseRequestMutex);
        auto& sys = Core::System::GetInstance();
        if (!timedOut->load(std::memory_order_acquire) &&
            generation == s_pauseRequestGeneration.load() && Core::IsRunning(sys)) {
          Core::SetState(sys, Core::State::Paused);
        }
        SettlePauseGeneration(generation);
      }
      auto& sys = Core::System::GetInstance();
      if (!timedOut->load(std::memory_order_acquire) &&
          generation == s_pauseRequestGeneration.load() && Core::IsRunning(sys) &&
          Core::GetState(sys) == Core::State::Paused) {
        // Core::SetState(Paused) only sets s_stepping on the CPU thread; briefly acquiring
        // CPUThreadGuard while already Paused runs Fifo::PauseAndLock() to drain and park the
        // Dual-Core GPU thread. Re-verify all guards INSIDE CPUThreadGuard so concurrent stop or
        // foreground resume cannot UAF g_gfx or freeze foreground rendering.
        const Core::CPUThreadGuard guard(sys);
        if (!timedOut->load(std::memory_order_acquire) &&
            generation == s_pauseRequestGeneration.load() && Core::IsRunning(sys) &&
            Core::GetState(sys) == Core::State::Paused) {
          SetVideoAppInBackground(true);
          if (g_gfx)
            g_gfx->WaitForGPUIdleForBackground();
        }
      }
      dispatch_semaphore_signal(settled);
    });
    if (dispatch_semaphore_wait(
            settled, dispatch_time(DISPATCH_TIME_NOW, clampedMs * (int64_t)NSEC_PER_MSEC)) != 0) {
      timedOut->store(true, std::memory_order_release);
    }
  }

  SetVideoAppInBackground(true);
}

+ (void)markResumeSettledAfterRequestedLoads {
  // Host jobs queued from one thread run in order, so this runs after a load requested just
  // before it, and State::LoadAs has finished by the time its job returns.
  Core::QueueHostJob([](Core::System& system) {
    if (Core::IsRunning(system))
      s_resumeSettledSession.store(CurrentStateSessionIdentifier());
  });
}

+ (void)notifyResumeSnapshotCancel {
  std::lock_guard<std::mutex> lk(s_resumeSnapshotMutex);
  s_resumeSnapshotCV.notify_all();
}

+ (void)flushUnsavedData {
  if (Core::IsRunning(Core::System::GetInstance())) {
    UICommon::FlushUnsavedData();
  }
}

+ (BOOL)saveResumeStateKeepingGameRunning {
  return [self saveResumeStateKeepingGameRunningWithSnapshotSignal:nil tryCommitCapture:nil shouldCancel:nil];
}

+ (BOOL)saveResumeStateKeepingGameRunningWithSnapshotSignal:(nullable void (^)(void))onSnapshotCaptured
                                               shouldCancel:(nullable BOOL (^)(void))shouldCancel {
  return [self saveResumeStateKeepingGameRunningWithSnapshotSignal:onSnapshotCaptured
                                                  tryCommitCapture:nil
                                                      shouldCancel:shouldCancel];
}

+ (BOOL)saveResumeStateKeepingGameRunningWithSnapshotSignal:(nullable void (^)(void))onSnapshotCaptured
                                           tryCommitCapture:(nullable BOOL (^)(void))tryCommitCapture
                                               shouldCancel:(nullable BOOL (^)(void))shouldCancel {
  void (^copiedSignal)(void) = [onSnapshotCaptured copy];
  BOOL (^copiedTryCommit)(void) = [tryCommitCapture copy];
  auto signalOnce = [signaled = false, copiedSignal]() mutable {
    if (!signaled) {
      signaled = true;
      if (copiedSignal)
        copiedSignal();
    }
  };
  auto& system = Core::System::GetInstance();
  // Checked before the CPU lock too: with no game, backgrounding the library must cost nothing.
  if ((shouldCancel && shouldCancel()) ||
      ![[NSUserDefaults standardUserDefaults] boolForKey:kResumeWhereLeftOffDefaultsKey] ||
      !Core::IsRunning(system)) {
    signalOnce();
    return NO;
  }

  std::shared_ptr<InFlightResumeSave> inFlight;
  {
    std::unique_lock<std::mutex> lk(s_resumeSnapshotMutex);
    if (s_resumeSnapshotActive) {
      if (!copiedSignal) {
        // Periodic or battery checkpoint while another .auto snapshot is already capturing: skip.
        return NO;
      }
      auto existing = s_inFlightResumeSave;
      s_resumeSnapshotCV.wait_for(lk, std::chrono::milliseconds(600), [&] {
        return !s_resumeSnapshotActive || (existing && existing->snapshot_captured) ||
               (shouldCancel && shouldCancel());
      });
      if (existing && existing->snapshot_captured && existing->disk_result.valid()) {
        std::shared_future<bool> sharedDiskResult = existing->disk_result;
        lk.unlock();
        signalOnce();
        // Keep caller's UIBackgroundTask alive until the coalesced disk commit finishes.
        return sharedDiskResult.get() ? YES : NO;
      }
      if (s_resumeSnapshotActive || (shouldCancel && shouldCancel())) {
        signalOnce();
        return NO;
      }
    }
    s_resumeSnapshotActive = true;
    inFlight = std::make_shared<InFlightResumeSave>();
    s_inFlightResumeSave = inFlight;
  }

  ResumeSnapshotActiveScope activeScope;

  std::shared_future<bool> sharedCompletion;
  {
    const Core::CPUThreadGuard guard(system);
    if ((shouldCancel && shouldCancel()) || !Core::IsRunning(system) ||
        s_resumeSettledSession.load() != CurrentStateSessionIdentifier()) {
      activeScope.Release();
      signalOnce();
      return NO;
    }
    NSString* autoPath = [self autoStateFilePath];
    if (autoPath.length == 0) {
      activeScope.Release();
      signalOnce();
      return NO;
    }
    if (copiedTryCommit && !copiedTryCommit()) {
      activeScope.Release();
      signalOnce();
      return NO;
    }
    std::future<bool> rawCompletion =
        State::SaveAsWithResult(system, std::string(autoPath.fileSystemRepresentation));
    if (rawCompletion.valid()) {
      sharedCompletion = rawCompletion.share();
      std::lock_guard<std::mutex> lk(s_resumeSnapshotMutex);
      inFlight->disk_result = sharedCompletion;
      inFlight->snapshot_captured = true;
      s_resumeSnapshotCV.notify_all();
    }
  } // The CPU/Metal snapshot is captured; waiting for LZ4 + disk never holds the CPU lock.
  activeScope.Release();
  signalOnce();
  return sharedCompletion.valid() ? (sharedCompletion.get() ? YES : NO) : NO;
}

+ (void)loadStateFromPath:(NSString*)path {
  if (path.length == 0)
    return;
  std::string p(path.UTF8String);
  Core::QueueHostJob([p](Core::System& system) {
    // Checked when the job runs, not when it is queued: the core may still be booting then.
    // Load synchronously under the CPU guard so markResumeSettledAfterRequestedLoads (queued next)
    // never unlocks resume saves while LoadFromBuffer is still running on the CPU thread.
    if (StateOperationAllowed(system, "path load"))
      State::LoadAsAndWait(system, p);
  });
}

+ (BOOL)loadStateFromPath:(NSString*)path expectedGameID:(NSString*)expectedGameID expectedSessionIdentifier:(uint64_t)session {
  NSString* checkedPath = CheckedStateSavesPath(path);
  if (!checkedPath || expectedGameID.length == 0 || ![self isStateOperationAllowed] ||
      session != CurrentStateSessionIdentifier() || ![[self currentGameID] isEqualToString:expectedGameID] ||
      ![[NSFileManager defaultManager] fileExistsAtPath:checkedPath])
    return NO;
  std::string filename(checkedPath.fileSystemRepresentation);
  std::string expected(expectedGameID.UTF8String);
  Core::QueueHostJob([filename, expected, session](Core::System& system) {
    // Check before the guard: Starting Wii boots can hold the CPU lock for a long time.
    if (!StateOperationAllowed(system, "checked path load"))
      return;
    const Core::CPUThreadGuard guard(system);
    if (!StateOperationAllowed(system, "checked path load") || session != CurrentStateSessionIdentifier() ||
        SConfig::GetInstance().GetGameID() != expected)
      return;
    NSString* pathNow = [NSString stringWithUTF8String:filename.c_str()];
    if (![CheckedStateSavesPath(pathNow) isEqualToString:pathNow] ||
        ![TVEmulationBridge stateFileIsCompatibleAtPath:pathNow])
      return;
    if (State::LoadAsAndWait(system, filename)) {
      RecordUserLoadSession(session);
    }
  });
  return YES;
}

+ (void)loadStateFromPath:(NSString*)path expectedGameID:(NSString*)expectedGameID expectedSessionIdentifier:(uint64_t)session completion:(void (^)(BOOL loaded))completion {
  void (^callback)(BOOL) = [completion copy];
  auto finish = [callback](bool loaded) {
    dispatch_async(dispatch_get_main_queue(), ^{ callback(loaded); });
  };
  NSString* checkedPath = CheckedStateSavesPath(path);
  if (!checkedPath || expectedGameID.length == 0 || ![self isStateOperationAllowed] ||
      session != CurrentStateSessionIdentifier() || ![[self currentGameID] isEqualToString:expectedGameID] ||
      ![[NSFileManager defaultManager] fileExistsAtPath:checkedPath]) {
    finish(false);
    return;
  }
  std::string filename(checkedPath.fileSystemRepresentation);
  std::string expected(expectedGameID.UTF8String);
  Core::QueueHostJob([filename, expected, session, finish](Core::System& system) {
    bool loaded = false;
    if (StateOperationAllowed(system, "completed path load")) {
      {
        const Core::CPUThreadGuard guard(system);
        if (StateOperationAllowed(system, "completed path load") && session == CurrentStateSessionIdentifier() &&
            SConfig::GetInstance().GetGameID() == expected) {
          NSString* pathNow = [NSString stringWithUTF8String:filename.c_str()];
          if ([CheckedStateSavesPath(pathNow) isEqualToString:pathNow] &&
              [TVEmulationBridge stateFileIsCompatibleAtPath:pathNow]) {
            loaded = State::LoadAsAndWait(system, filename);
            if (loaded) {
              RecordUserLoadSession(session);
            }
          }
        }
      }
    }
    // Queue completion only after CPUThreadGuard restored the pre-load pause state.
    finish(loaded);
  }, true);
}

+ (BOOL)canUndoLoadState {
  // Only after a load the player asked for in this session, within the 10-minute expiry window.
  return Core::IsRunning(Core::System::GetInstance()) && State::HasUndoLoadState() &&
         IsUserLoadUndoValid();
}

+ (void)undoLoadState {
  [self undoLoadStateWithCompletion:nil];
}

+ (void)undoLoadStateWithCompletion:(nullable void (^)(BOOL restored))completion {
  void (^callback)(BOOL) = [completion copy];
  auto finish = [callback](bool restored) {
    if (!callback)
      return;
    dispatch_async(dispatch_get_main_queue(), ^{ callback(restored ? YES : NO); });
  };
  if (![self canUndoLoadState]) {
    finish(false);
    return;
  }
  Core::QueueHostJob([finish](Core::System& system) {
    bool restored = false;
    if (StateOperationAllowed(system, "undo load")) {
      const Core::CPUThreadGuard guard(system);
      if (StateOperationAllowed(system, "undo load") && State::HasUndoLoadState() &&
          IsUserLoadUndoValid()) {
        State::UndoLoadState(system);
        ClearUserLoadSession();
        restored = true;
      }
    }
    finish(restored);
  });
}

+ (BOOL)stateFileIsCompatibleAtPath:(NSString*)path {
  if (path.length == 0)
    return NO;
  // 2603 made State::ReadHeader file-local. Only the two fixed-size header structs at the start
  // of the file are needed here, so read them directly instead of carrying a fork patch on State.
  State::StateHeader header;
  {
    FILE* f = fopen(path.UTF8String, "rb");
    if (!f)
      return NO;
    const bool ok = fread(&header.legacy_header, sizeof(header.legacy_header), 1, f) == 1 &&
                    fread(&header.version_header, sizeof(header.version_header), 1, f) == 1;
    fclose(f);
    if (!ok)
      return NO;
  }
  // Match the loader's ACTUAL acceptance test (State.cpp ValidateHeaders): a state loads iff its
  // version cookie decodes to the current STATE_VERSION. The old SCM-revision-string compare was far
  // stricter than the loader — the rev string churns on every rebaseline build, so every prior save
  // read as "Incompatible" even though it loads fine. COOKIE_BASE (0xBAADBABE) is the loader's fixed
  // magic base (State.cpp, file-local), mirrored here since the bridge can't see the constant.
  static constexpr uint32_t kCookieBase = 0xBAADBABEu;
  const uint32_t loadedVersion = header.version_header.version_cookie - kCookieBase;
  return loadedVersion == State::GetVersion() ? YES : NO;
}

+ (void)captureScreenshotToPath:(NSString*)path {
  if (path.length == 0)
    return;
  // Non-blocking request; FrameDumper writes the PNG on the next presented frame.
  if (g_frame_dumper)
    g_frame_dumper->SaveScreenshot(std::string(path.UTF8String));
}

+ (BOOL)isOverscanCompensationApplicable {
  return [[EmulationCoordinator shared] isOverscanCompensationApplicable];
}

+ (BOOL)overscanFullscreenEnabled {
  return [[EmulationCoordinator shared] overscanFullscreenEnabled];
}

+ (void)setOverscanFullscreenEnabled:(BOOL)enabled {
  [[EmulationCoordinator shared] setOverscanFullscreenEnabled:enabled];
}

// Display / Orientation helpers
+ (void)resizeSurfaceNow {
  if (g_presenter) {
    g_presenter->ResizeSurface();
  }
}

+ (void)reloadShadersNow {
  if (g_framebuffer_manager) {
    g_framebuffer_manager->RecompileShaders();
  }
}

+ (NSInteger)internalResolution {
  return Config::Get(Config::GFX_EFB_SCALE);
}

+ (void)setInternalResolution:(NSInteger)scale {
  Config::SetCurrent(Config::GFX_EFB_SCALE, static_cast<int>(std::max<NSInteger>(scale, 0)));
}

+ (NSInteger)audioVolumePercent {
  return Config::Get(Config::MAIN_AUDIO_VOLUME);
}

+ (void)setAudioVolumePercent:(NSInteger)percent {
  Config::SetCurrent(Config::MAIN_AUDIO_VOLUME, static_cast<int>(std::clamp<NSInteger>(percent, 0, 100)));
  ICubeUpdateAudioVolumeAsync();
}

// Fast-forward (configurable speed multiplier)
+ (BOOL)toggleFastForward {
  // Ensure the session state-change hook is installed so fast-forward always resets on stop.
  (void)CurrentStateSessionIdentifier();
  if (!g_isFastForwarding) {
    // Store original speed and enable fast forward
    g_fastForwardOriginalSpeed = Config::Get(Config::MAIN_EMULATION_SPEED);
    ApplyConfiguredFastForwardSpeed();

    // Mute audio if configured
    if (!Config::Get(Config::MAIN_AUDIO_MUTED) &&
        Config::Get(Config::MAIN_AUDIO_MUTE_ON_DISABLED_SPEED_LIMIT)) {
      Config::SetCurrent(Config::MAIN_AUDIO_MUTED, true);
    }

    g_isFastForwarding = true;
  } else {
    // Restore original speed and disable fast forward
    Core::SetIsThrottlerTempDisabled(false);
    Config::SetCurrent(Config::MAIN_EMULATION_SPEED, g_fastForwardOriginalSpeed);

    // Unmute audio if we muted it
    if (Config::Get(Config::MAIN_AUDIO_MUTED) &&
        Config::GetActiveLayerForConfig(Config::MAIN_AUDIO_MUTED) == Config::LayerType::CurrentRun) {
      Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_AUDIO_MUTED);
    }

    g_isFastForwarding = false;
  }

  // Fast-forward may add/remove the runtime mute override; apply its effective
  // gain as well as the Config flag so normal playback becomes audible again.
  ICubeUpdateAudioVolumeAsync();

  dispatch_async(dispatch_get_main_queue(), ^{
    [[NSNotificationCenter defaultCenter] postNotificationName:@"DOLFastForwardToggled" object:nil userInfo:@{ @"enabled": @(g_isFastForwarding) }];
  });
  return g_isFastForwarding;
}

+ (BOOL)isFastForwardEnabled {
  // Check if current emulation speed is different from base speed or throttler is disabled
  float currentSpeed = Config::Get(Config::MAIN_EMULATION_SPEED);
  float baseSpeed = Config::GetBase(Config::MAIN_EMULATION_SPEED);
  return (currentSpeed != baseSpeed) || Core::GetIsThrottlerTempDisabled();
}

+ (void)setFastForwardSpeedPercent:(NSInteger)percent {
  [[NSUserDefaults standardUserDefaults] setInteger:percent forKey:kFastForwardSpeedPercentDefaultsKey];
  if (g_isFastForwarding) {
    ApplyConfiguredFastForwardSpeed();
  }
}

+ (BOOL)isCurrentSystemWii {
  return Core::System::GetInstance().IsWii();
}

+ (float)currentDrawAspectRatio {
  if (g_presenter)
    return (float)g_presenter->CalculateDrawAspectRatio();
  return 4.0f / 3.0f;
}

+ (void)setWiiIMUPointEnabled:(BOOL)enabled forWiimote:(NSInteger)wiimote {
  // Enable/disable Wiimote IMUPoint group to avoid fighting with touch IR.
  //
  // This used to be Core::RunOnCPUThread(..., wait_for_completion = true) and was
  // the only blocking CPU-thread call in the app layer. It runs on the MAIN thread
  // from SwiftUI (.onAppear/.onDisappear of the Wii touch pads, and again at
  // emulation-screen setup), so on every Wii boot the UI thread sat in
  // PauseAndLock waiting for the CPU thread to acknowledge Stepping. When that
  // acknowledgement never came the app was exactly as reported: emulation kept
  // rendering and playing audio, every native control was dead, force-quit only.
  // GameCube titles never call this, which is why only Wii games hung.
  //
  // Pausing the core was never needed: emulated-controller settings are guarded
  // by the ControllerEmu state lock, which is how DolphinQt's mapping UI flips
  // the same groups from its own UI thread. Take the lock, set, return.
  //
  // `wiimote` is zero-based (0-3) and must match whichever emulated Wii Remote
  // the on-screen overlay is currently bound to (ControllerManager.touchscreenSlot),
  // not always slot 0 -- otherwise a port-aware overlay bound to Wii Remote 2-4
  // leaves that pad's own IMU pointer fighting the app's IR while slot 0's pointer
  // (which nothing is driving) gets silenced instead.
  if (wiimote < 0 || wiimote > 3)
    return;
  // Never ON for a slot bound to the Touchscreen: the app writes that slot's IR, and the motion it
  // feeds into the IMU axes would aim the camera off-screen as soon as the phone is held upright.
  // Only a physical motion controller owns the core's IMU pointer.
  if (enabled && [TVControllerMappingBridge wiimoteUsesTouchscreen:wiimote + 1])
    enabled = NO;
  const auto lock = ControllerEmu::EmulatedController::GetStateLock();
  auto* group = Wiimote::GetWiimoteGroup((int)wiimote, WiimoteEmu::WiimoteGroup::IMUPoint);
  if (group)
    group->enabled.SetValue(enabled);
}

+ (CGRect)currentVideoContentRect {
  UIView* view = [[EmulationCoordinator shared] mainDisplayView];
  if (!view) return CGRectZero;
  const CGFloat w = view.bounds.size.width;
  const CGFloat h = view.bounds.size.height;
  if (w <= 0 || h <= 0) return CGRectZero;
  const CGFloat ar = (CGFloat)[self currentDrawAspectRatio];
  // Aspect-fit the video inside view.bounds
  CGFloat contentW = w;
  CGFloat contentH = w / ar;
  if (contentH > h) {
    contentH = h;
    contentW = h * ar;
  }
  const CGFloat x = (w - contentW) * 0.5;
  const CGFloat y = (h - contentH) * 0.5;
  return CGRectMake(x, y, contentW, contentH);
}

@end
