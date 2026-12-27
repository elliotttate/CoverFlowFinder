# Metadata columns ("More…" in the column menu)

**Why:** sort media by where, when and with what it was shot. The list view only offered seven columns.

**Behaviour**
- Header menu gets `More…` with one submenu per group: General, Camera, Photo, Video, Audio, Location,
  Document. Each field toggles a column that resizes, reorders, sorts and is remembered like the others.
- Files without a value show `--` and sort last in both directions. With "folders first" on, folders
  still come before all files.
- Values load in the background for rows on screen. Sorting by a metadata column reads all listed files
  (those a search or tag filter leaves), then re-sorts once.
- Only files on local or mounted disks have values. Photos library items, archive entries and the servers under
  Network show `--`. A Photos library listing that isn't searched or filtered keeps the library's order when a
  metadata column is the sort column.
- Files that aren't downloaded (iCloud and other providers) are never fetched: they show what Spotlight knows.
- Location is shown as coordinates. Nothing is sent to a geocoder.

**Non-goals:** filtering by value, looking up place names from coordinates, macOS-internal attributes (scene analysis, embeddings).

**Approaches**
1. Spotlight only: least code, but it has no make, model or software for movies (0 of 14 files tested).
2. Read files only: misses Finder comments, download source, Office documents and undownloaded files.
3. **Chosen:** read the file (ImageIO, AVFoundation, CGPDF), and let Spotlight fill the gaps.

**Parts**
- `FileMetadataField`: the fields, their titles, groups and widths.
- `FileMetadataReader`: one file in, `[FileMetadataField: FileMetadataValue]` out.
- `FileMetadataStore`: thread-safe cache and bounded parallel loading.
- `ListColumn.metadata(field)`: metadata as a column. `ListColumn.allCases` stays the built-in seven, so saved
  layouts only contain metadata columns that were used.
- `FileBrowserViewModel.fileMetadataRevision`: part of the sort cache keys; changes when values arrive.

**Compatibility:** FlowFinder versions before this one can't decode a saved layout that has a metadata column
and fall back to default columns.
