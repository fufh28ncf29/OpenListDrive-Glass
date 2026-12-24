//go:build openlist_embedded

package db

import "database/sql"

// Embedded inside OpenList-Mobile (`openlistlib`): reuse whichever SQLite driver
// OpenList already registered ("sqlite" on Android/glebarez, "sqlite3" on iOS/Apple CGO)
// so `database/sql.Register` is NEVER called twice!
func resolveSQLiteDriver() string {
	for _, d := range sql.Drivers() {
		if d == "sqlite3" {
			return "sqlite3"
		}
	}
	for _, d := range sql.Drivers() {
		if d == "sqlite" {
			return "sqlite"
		}
	}
	return "sqlite3"
}
