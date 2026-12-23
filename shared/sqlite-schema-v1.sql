-- Canonical OpenList Drive SQLite WAL Schema (shared contract between macOS & Windows)
-- Both platforms store site-isolated metadata, local directory index, transfer queue,
-- folder sync tasks, conflicts, favorites, recents, shares, virtual mounts, and audit logs.

PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;

CREATE TABLE IF NOT EXISTS schema_migrations (
    version INTEGER PRIMARY KEY,
    applied_at REAL NOT NULL
);

CREATE TABLE IF NOT EXISTS indexed_items (
    id TEXT PRIMARY KEY,
    site_id TEXT NOT NULL,
    remote_path TEXT NOT NULL,
    parent_id TEXT NOT NULL,
    name TEXT NOT NULL,
    is_dir INTEGER NOT NULL,
    size INTEGER NOT NULL,
    remote_modified REAL,
    local_modified REAL,
    content_version TEXT NOT NULL,
    metadata_version TEXT NOT NULL,
    hash_algorithm TEXT,
    hash_value TEXT,
    provider TEXT,
    can_write INTEGER NOT NULL DEFAULT 1,
    sync_state TEXT NOT NULL,
    is_pinned_offline INTEGER NOT NULL DEFAULT 0,
    local_cache_path TEXT,
    last_synced_at REAL,
    last_error TEXT,
    generation INTEGER NOT NULL DEFAULT 1,
    UNIQUE(site_id, remote_path)
);
CREATE INDEX IF NOT EXISTS idx_items_site_parent ON indexed_items(site_id, parent_id);
CREATE INDEX IF NOT EXISTS idx_items_site_gen ON indexed_items(site_id, generation);
CREATE INDEX IF NOT EXISTS idx_items_site_state ON indexed_items(site_id, sync_state);

CREATE TABLE IF NOT EXISTS sync_anchors (
    site_id TEXT NOT NULL,
    scope TEXT NOT NULL,
    generation INTEGER NOT NULL DEFAULT 0,
    updated_at REAL NOT NULL,
    PRIMARY KEY(site_id, scope)
);

CREATE TABLE IF NOT EXISTS transfer_tasks (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    file_name TEXT NOT NULL,
    source_site_id TEXT,
    source_path TEXT NOT NULL,
    destination_site_id TEXT,
    destination_path TEXT NOT NULL,
    total_bytes INTEGER NOT NULL,
    completed_bytes INTEGER NOT NULL,
    bytes_per_second REAL NOT NULL,
    state TEXT NOT NULL,
    priority INTEGER NOT NULL DEFAULT 0,
    retry_count INTEGER NOT NULL,
    max_retries INTEGER NOT NULL,
    expected_hash_algorithm TEXT,
    expected_hash_value TEXT,
    error_message TEXT,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_transfers_state ON transfer_tasks(state, priority DESC, updated_at DESC);

CREATE TABLE IF NOT EXISTS folder_sync_tasks (
    id TEXT PRIMARY KEY,
    payload TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sync_conflicts (
    id TEXT PRIMARY KEY,
    site_id TEXT NOT NULL,
    original_path TEXT NOT NULL,
    conflict_copy_path TEXT NOT NULL,
    reason TEXT NOT NULL,
    detected_at REAL NOT NULL,
    resolved INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS favorites (
    site_id TEXT NOT NULL,
    remote_path TEXT NOT NULL,
    added_at REAL NOT NULL,
    PRIMARY KEY(site_id, remote_path)
);

CREATE TABLE IF NOT EXISTS recent_items (
    site_id TEXT NOT NULL,
    remote_path TEXT NOT NULL,
    name TEXT NOT NULL,
    is_dir INTEGER NOT NULL,
    accessed_at REAL NOT NULL,
    PRIMARY KEY(site_id, remote_path)
);

CREATE TABLE IF NOT EXISTS audit_logs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    timestamp REAL NOT NULL,
    site_id TEXT,
    category TEXT NOT NULL,
    action TEXT NOT NULL,
    target_path TEXT NOT NULL,
    outcome TEXT NOT NULL,
    detail TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_audit_ts ON audit_logs(timestamp DESC);

CREATE TABLE IF NOT EXISTS dir_index_meta (
    site_id TEXT NOT NULL,
    dir_path TEXT NOT NULL,
    provider TEXT NOT NULL,
    can_write INTEGER NOT NULL DEFAULT 1,
    indexed_at REAL NOT NULL,
    item_count INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(site_id, dir_path)
);

CREATE TABLE IF NOT EXISTS dir_index_entries (
    site_id TEXT NOT NULL,
    dir_path TEXT NOT NULL,
    remote_path TEXT NOT NULL,
    name TEXT NOT NULL,
    is_dir INTEGER NOT NULL,
    size INTEGER NOT NULL,
    modified REAL,
    created REAL,
    sign TEXT NOT NULL DEFAULT '',
    thumb TEXT NOT NULL DEFAULT '',
    file_type INTEGER NOT NULL DEFAULT 0,
    provider TEXT,
    can_write INTEGER NOT NULL DEFAULT 1,
    PRIMARY KEY(site_id, remote_path)
);
CREATE INDEX IF NOT EXISTS idx_dir_entries_parent
    ON dir_index_entries(site_id, dir_path, is_dir DESC, name COLLATE NOCASE ASC);
CREATE INDEX IF NOT EXISTS idx_dir_entries_name
    ON dir_index_entries(site_id, name COLLATE NOCASE);

-- Windows-extended tables (fully backward-compatible with macOS SQLite schema)
CREATE TABLE IF NOT EXISTS share_records (
    id TEXT PRIMARY KEY,
    site_id TEXT NOT NULL,
    remote_path TEXT NOT NULL,
    item_name TEXT NOT NULL,
    is_dir INTEGER NOT NULL,
    scope TEXT NOT NULL,
    share_url TEXT NOT NULL,
    password_hash TEXT,
    has_password INTEGER NOT NULL DEFAULT 0,
    expires_at REAL,
    max_downloads INTEGER NOT NULL DEFAULT 0,
    download_count INTEGER NOT NULL DEFAULT 0,
    allow_download INTEGER NOT NULL DEFAULT 1,
    revoked INTEGER NOT NULL DEFAULT 0,
    backend_ref TEXT,
    created_at REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_shares_site ON share_records(site_id, created_at DESC);

CREATE TABLE IF NOT EXISTS cloud_sync_roots (
    id TEXT PRIMARY KEY,
    payload TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS virtual_drive_mounts (
    id TEXT PRIMARY KEY,
    payload TEXT NOT NULL
);
