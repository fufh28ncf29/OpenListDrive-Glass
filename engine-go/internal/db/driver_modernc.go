//go:build !openlist_embedded

package db

import _ "modernc.org/sqlite"

func resolveSQLiteDriver() string {
	return "sqlite"
}
