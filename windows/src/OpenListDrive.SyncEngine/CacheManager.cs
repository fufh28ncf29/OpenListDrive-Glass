using OpenListDrive.Core.Models;
using OpenListDrive.Core.Storage;

namespace OpenListDrive.SyncEngine;

public sealed record CacheEvictionResult(int EvictedCount, int ProtectedCount, long FreedBytes);

/// <summary>
/// Safe LRU cache manager that NEVER deletes unuploaded local edits or offline-pinned files.
/// </summary>
public sealed class CacheManager
{
    private readonly AppDataContainer _container;
    private readonly MetadataDatabase _db;

    public CacheManager(AppDataContainer container, MetadataDatabase db)
    {
        _container = container;
        _db = db;
    }

    public long CalculateTotalCacheBytes()
    {
        if (!Directory.Exists(_container.SitesDirectory)) return 0;
        long total = 0;
        try
        {
            foreach (var file in Directory.EnumerateFiles(_container.SitesDirectory, "*", SearchOption.AllDirectories))
            {
                try { total += new FileInfo(file).Length; } catch { }
            }
        }
        catch { }
        return total;
    }

    public async Task<CacheEvictionResult> ClearSafeCacheAsync(Guid siteId, CancellationToken ct = default)
    {
        var items = await _db.FetchAllItemsAsync(siteId, ct);
        var evicted = 0;
        var protectedCount = 0;
        long freed = 0;

        foreach (var item in items)
        {
            if (string.IsNullOrEmpty(item.LocalCachePath) || !File.Exists(item.LocalCachePath))
                continue;

            // Strict safety invariant: NEVER evict pinned offline files or unuploaded local changes!
            if (item.IsPinnedOffline || item.HasUnuploadedLocalData || item.SyncState != SyncItemState.Synced)
            {
                protectedCount++;
                continue;
            }

            try
            {
                var len = new FileInfo(item.LocalCachePath).Length;
                File.Delete(item.LocalCachePath);
                item.LocalCachePath = null;
                item.SyncState = SyncItemState.CloudOnly;
                await _db.UpsertItemAsync(item, ct);
                evicted++;
                freed += len;
            }
            catch
            {
                protectedCount++;
            }
        }

        return new CacheEvictionResult(evicted, protectedCount, freed);
    }
}
