//go:build ios

package db

import _ "github.com/mattn/go-sqlite3"

// Matches OpenList-Mobile iOS/LiveContainer Apple SQLite CGO driver (`sqlite_cgo_compat,libsqlite3`).
const sqliteDriverName = "sqlite3"
