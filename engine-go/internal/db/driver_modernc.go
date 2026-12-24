//go:build !ios

package db

import _ "modernc.org/sqlite"

const sqliteDriverName = "sqlite"
