# Fuzzy fallback for local library search

Exact substring search and SQLite FTS5 are unchanged. With the default sort,
if there are no literal matches Kiyora uses nucleo-matcher to rank abbreviations
such as `wknd` and `strby` against the title, artist and album. The same
ordered IDs feed visible pages and playback queues. A later empty exact page
does not switch an existing result list to fuzzy matches.

The fallback uses only normalized letters and numbers, from 4 to 64 searchable
characters, and is limited to Vaults of at most 5,000 tracks. Queries with
punctuation, larger libraries, and explicit alphabetical sorts retain their
existing results. Download-only filtering still checks actual registered cache
sources. No database schema, remote traffic or Flutter/Rust API has changed.
