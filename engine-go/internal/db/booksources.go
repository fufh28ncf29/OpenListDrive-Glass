package db

import "context"

// Keep a single local library per app installation. Do not sync source URLs.
func (s *Store) BookLibrary(ctx context.Context, update []byte) ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, err := s.db.ExecContext(ctx, "CREATE TABLE IF NOT EXISTS book_source_library(id INTEGER PRIMARY KEY, data TEXT NOT NULL)"); err != nil {
		return nil, err
	}
	if update != nil {
		_, err := s.db.ExecContext(ctx, "INSERT OR REPLACE INTO book_source_library(id,data) VALUES (1,?)", string(update))
		return update, err
	}
	var data string
	err := s.db.QueryRowContext(ctx, "SELECT COALESCE((SELECT data FROM book_source_library WHERE id=1),'{}')").Scan(&data)
	return []byte(data), err
}
