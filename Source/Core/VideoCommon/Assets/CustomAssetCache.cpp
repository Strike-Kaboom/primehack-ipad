// Copyright 2025 Dolphin Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include "VideoCommon/Assets/CustomAssetCache.h"

#include <algorithm>

#ifdef IPHONEOS
#include <os/proc.h>
#endif

#include "Common/Logging/Log.h"
#include "Common/MemoryUtil.h"

#include "UICommon/UICommon.h"

#include "VideoCommon/Assets/CustomAsset.h"

namespace VideoCommon
{
void CustomAssetCache::Initialize()
{
  // Use half of available system memory but leave at least 2GiB unused for system stability.
  constexpr size_t must_keep_unused = 2 * size_t(1024 * 1024 * 1024);

  const size_t sys_mem = Common::MemPhysical();
  const size_t keep_unused_mem = std::max(sys_mem / 2, std::min(sys_mem, must_keep_unused));

  m_max_ram_available = sys_mem - keep_unused_mem;
#ifdef IPHONEOS
  // PrimeHack for iPad: iOS unified memory counts both CustomAssetCache CPU buffers and
  // TextureCacheBase MTLTextures against os_proc_available_memory(), so cap CPU asset staging
  // at 1/4 of available process memory to stay well clear of Jetsam during multi-hour sessions.
  const size_t proc_avail = os_proc_available_memory();
  if (proc_avail > 0)
    m_max_ram_available = std::min<u64>(m_max_ram_available, static_cast<u64>(proc_avail / 4));
#endif

  if (m_max_ram_available == 0)
    ERROR_LOG_FMT(VIDEO, "Not enough system memory for custom resources.");

  m_asset_loader.Initialize();
  PublishStats();
}

void CustomAssetCache::Shutdown()
{
  Reset(/*restart_worker_threads=*/false);

  m_asset_loader.Shutdown();
}

void CustomAssetCache::Reset(bool restart_worker_threads)
{
  m_asset_loader.Reset(restart_worker_threads);

  m_active_assets = {};
  m_pending_assets = {};
  m_asset_handle_to_data.clear();
  m_asset_id_to_handle.clear();
  m_dirty_assets.clear();
  m_ram_used = 0;
  m_eviction_count = 0;
  PublishStats();
}

void CustomAssetCache::PublishStats()
{
  m_stat_ram_used.store(m_ram_used, std::memory_order_relaxed);
  m_stat_ram_cap.store(m_max_ram_available, std::memory_order_relaxed);
  m_stat_active_assets.store(m_active_assets.Size(), std::memory_order_relaxed);
  m_stat_pending_assets.store(m_pending_assets.Size(), std::memory_order_relaxed);
  m_stat_evictions.store(m_eviction_count, std::memory_order_relaxed);
}

CustomAssetCache::Stats CustomAssetCache::GetStats() const
{
  Stats s;
  s.ram_used = m_stat_ram_used.load(std::memory_order_relaxed);
  s.ram_cap = m_stat_ram_cap.load(std::memory_order_relaxed);
  s.active_assets = m_stat_active_assets.load(std::memory_order_relaxed);
  s.pending_assets = m_stat_pending_assets.load(std::memory_order_relaxed);
  s.evictions = m_stat_evictions.load(std::memory_order_relaxed);
  return s;
}

void CustomAssetCache::MarkAssetDirty(const CustomAssetLibrary::AssetID& asset_id)
{
  std::lock_guard guard(m_dirty_mutex);
  m_dirty_assets.insert(asset_id);
}

void CustomAssetCache::MarkAssetPending(CustomAsset* asset)
{
  m_pending_assets.MakeAssetHighestPriority(asset->GetHandle(), asset);
}

void CustomAssetCache::MarkAssetActive(CustomAsset* asset)
{
  const auto it = m_asset_handle_to_data.find(asset->GetHandle());
  if (it == m_asset_handle_to_data.end() ||
      it->second.load_status != AssetData::LoadStatus::LoadFinished)
  {
    return;
  }
  m_active_assets.MakeAssetHighestPriority(asset->GetHandle(), asset);
}

void CustomAssetCache::EvictAssets(std::span<const std::size_t> handles)
{
  ApplyLoadResults(m_asset_loader.QuiesceAndReset());
  for (const std::size_t handle : handles)
  {
    m_pending_assets.RemoveAsset(handle);
    m_active_assets.RemoveAsset(handle);
    const auto it = m_asset_handle_to_data.find(handle);
    if (it == m_asset_handle_to_data.end())
      continue;
    AssetData& asset_data = it->second;
    for (const auto& listener : asset_data.listeners)
      listener->AssetUnloaded();
    const std::size_t bytes_unloaded = asset_data.asset->Unload();
    m_ram_used = (bytes_unloaded <= m_ram_used) ? (m_ram_used - bytes_unloaded) : 0;
    asset_data.load_status = AssetData::LoadStatus::Unloaded;
    asset_data.load_request_time = {};
  }
  PublishStats();
}

void CustomAssetCache::Update()
{
  ProcessDirtyAssets();
  ProcessLoadedAssets();

  if (m_ram_used > m_max_ram_available)
  {
    RemoveAssetsUntilBelowMemoryLimit();
  }

  if (m_pending_assets.IsEmpty() || m_ram_used > m_max_ram_available)
  {
    PublishStats();
    return;
  }

  const u64 allowed_memory = m_max_ram_available - m_ram_used;
  m_asset_loader.ScheduleAssetsToLoad(m_pending_assets.Elements(), allowed_memory);
  PublishStats();
}

void CustomAssetCache::ProcessDirtyAssets()
{
  decltype(m_dirty_assets) dirty_assets;

  if (const auto lk = std::unique_lock{m_dirty_mutex, std::try_to_lock})
    std::swap(dirty_assets, m_dirty_assets);

  const auto now = CustomAsset::ClockType::now();
  for (const auto& asset_id : dirty_assets)
  {
    if (const auto it = m_asset_id_to_handle.find(asset_id); it != m_asset_id_to_handle.end())
    {
      const auto asset_handle = it->second;
      AssetData& asset_data = m_asset_handle_to_data[asset_handle];
      asset_data.load_status = AssetData::LoadStatus::PendingReload;
      asset_data.load_request_time = now;

      // Asset was reloaded, clear any errors we might have
      asset_data.has_load_error = false;

      m_pending_assets.InsertAsset(it->second, asset_data.asset.get());

      DEBUG_LOG_FMT(VIDEO, "Dirty asset pending reload: {}", asset_data.asset->GetAssetId());
    }
  }
}

void CustomAssetCache::ProcessLoadedAssets()
{
  ApplyLoadResults(m_asset_loader.TakeLoadResults());
}

void CustomAssetCache::ApplyLoadResults(const CustomAssetLoader::LoadResults& load_results)
{
  // Update the ram with the change in memory from the loader
  //
  // Note: Assets with outstanding reload requests will have
  // two copies in memory temporarily (the old data stored in
  // the asset shared_ptr that the resource manager owns, and
  // the new data loaded from the loader in the asset's shared_ptr)
  // This temporary duplication will not be reflected in the
  // resource manager's ram used
  m_ram_used =
      static_cast<u64>(std::max<s64>(0, static_cast<s64>(m_ram_used) + load_results.change_in_memory));

  for (const auto& [handle, load_successful] : load_results.asset_handles)
  {
    AssetData& asset_data = m_asset_handle_to_data[handle];

    // If we have a reload request that is newer than our loaded time
    // we need to wait for another reload.
    if (asset_data.load_request_time > asset_data.asset->GetLastLoadedTime())
      continue;

    m_pending_assets.RemoveAsset(handle);

    asset_data.load_request_time = {};
    if (!load_successful)
    {
      asset_data.has_load_error = true;
    }
    else
    {
      m_active_assets.InsertAsset(handle, asset_data.asset.get());
      asset_data.load_status = AssetData::LoadStatus::LoadFinished;
    }

    for (const auto& listener : asset_data.listeners)
    {
      if (load_successful)
        listener->NotifyAssetLoadSuccess();
      else
        listener->NotifyAssetLoadFailed();
    }
  }
}

void CustomAssetCache::RemoveAssetsUntilBelowMemoryLimit()
{
  const u64 threshold_ram = m_max_ram_available * 8 / 10;

  if (m_ram_used > threshold_ram)
  {
    INFO_LOG_FMT(VIDEO, "Memory usage over threshold: {}", UICommon::FormatSize(m_ram_used));
  }

  // Clear out least recently used resources until
  // we get safely in our threshold
  while (m_ram_used > threshold_ram && m_active_assets.Size() > 0)
  {
    auto* const asset = m_active_assets.RemoveLowestPriorityAsset();

    AssetData& asset_data = m_asset_handle_to_data[asset->GetHandle()];

    for (const auto& listener : asset_data.listeners)
    {
      listener->AssetUnloaded();
    }

    // Remove the asset's copy
    const std::size_t bytes_unloaded = asset_data.asset->Unload();
    m_ram_used = (bytes_unloaded <= m_ram_used) ? (m_ram_used - bytes_unloaded) : 0;
    ++m_eviction_count;

    asset_data.load_status = AssetData::LoadStatus::Unloaded;
    asset_data.load_request_time = {};

    INFO_LOG_FMT(VIDEO, "Unloading asset: {} ({})", asset_data.asset->GetAssetId(),
                 UICommon::FormatSize(bytes_unloaded));
  }
}

}  // namespace VideoCommon
