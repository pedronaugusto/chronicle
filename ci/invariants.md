# Journal invariants

- The public journal, batches, replay walks, followers, tailers and reader lists are opaque
  owners at stable allocated addresses. Each is released once, after its users
  stop. The implementation's lock, an aegis `BlockingGuarded` over one `State`,
  protects the journal sequence, tail, sinks and their positions, persistence
  failure flag, nudge count, count of rearrangements, log and the buffers records
  are written through, and is reachable only through a guard. `waitPast` waits on
  one aegis `Condition` associated with it, with one deadline taken before it
  first waits; `recover` and `unsubscribe` wait on another, `recovered`, for a sink
  another task is bringing on.
- A sink is handed a record only when it is the next after its own position, which
  moves only when the call succeeded. No sink's failure is an append's, and an
  append reads no file for a sink. A sink is called by one task at a time: by
  whoever holds the lock, or by the `subscribe` or `recover` that has it, and by
  nobody once `unsubscribe` has returned.
- A sink whose next record was removed is `HistoryDropped`. One that had a record
  a truncation cut is stale until `recover` starts it again, or says
  `HistoryRewritten` where it has no `resetFn`.
- A walk made without the lock for a sink or a follower ends at the newest record
  published when it was chosen. Its failure is reported only if `State.moves` has
  not changed since; the count is bumped, under the lock, before the records in
  the files are cut, rewritten, removed or read again.
- A follower returns each record after its cursor in order, or names the first one
  missing. The record after the last returned links back to it.
- A writer's open checks the snapshot before it cuts, trims or removes anything; one
  that is refused leaves every record, snapshot and cursor file as it was.
- Records are newline-delimited JSON. Sequence numbers are positive signed-64
  integers, advance without gaps, and link each CRC32C checksum to the preceding
  record or segment root. Atomic batch bounds contain the record's sequence and
  remain within one segment. Envelope spans stay within the covered bytes.
- A record without `"u":1` says that every record before its commit, and the name of its
  segment, was durable as it was written. An open cuts the newest segment at most once, never before a place such
  a record proves, and never removes a segment because a root does not link.
- An append returns only once its own records are as durable as it asked, whichever
  task wrote them. Appends that share a write and a sync are each judged against the
  records staged before them; one refused leaves the others, and a write or a sync that
  fails is the error of every one it covered and publishes none of them.
- Under `Sync.every`, neither `Appended.durable` nor `Status.durable` says of a record
  that it is durable before a sync has covered it and the name of its segment.
- A log that begins after record 1 because records were dropped or compacted away says
  so in a segment's header, durably before the first of them is removed. A segment
  written by a rotation names the oldest record there was then (`oldest`). A log whose
  headers name a record before its first segment, with none saying it was let go, is
  `HistoryMissing` unless the caller accepts it; one that says neither is opened, and
  `Status.history` is `unknown`.
- A list of the streams is of one moment: read without the lock, it is begun again if
  `State.moves` has changed since.
- Sequence numbers (`Seq`), byte counts (`Bytes`) and record counts (`Records`) are
  distinct aegis types; arithmetic on them is checked in every build, and a number
  from outside the process is range-checked where it enters (a segment name from 1
  to `maxInt(i64)`, an index header's record count that must end at or below it).
- A segment has a positive base and `last_seq >= base_seq - 1`. Its header lies
  before its records. Known timestamp ranges contain the last timestamp; an
  unknown range is explicitly empty. Segments are ordered by increasing base.
- A writable log has an active segment and at least one segment, and its inventory
  names the segments the directory holds, except while the files are being
  rearranged. A rearrangement that stops part-way leaves the journal latched, and
  nothing is appended, dropped, snapshotted or copied until it has read the
  directory again. Read-only logs have no active writer. Appending one complete record advances the active
  segment's sequence, byte count and chain tip together. Index errors cannot
  change the record durability promise: indexes are rebuildable caches.
- Index headers contain 96 bytes and entries contain 24 bytes, with fixed
  little-endian integer fields and CRC32C checks of both; spare header bytes are zero. An index whose header does not
  describe its segment, including a record count no record number can end, is stale
  and rebuilt. Entry offsets refer to complete
  record starts; index length is header length plus whole entries. Writers and
  readers agree on field offsets and widths.
- Scan base and limit slices have equal length and fit their retained storage;
  the current segment index never exceeds their length. Readers hand out one
  bounded line at a time, as bytes nothing has parsed, and validate continuity
  before handing on a record.
- A retained tail is ordered by sequence; its live window fits its allocation.
  A record and the arena owning its bytes enter and leave it together. Replay
  positions carry a positive sequence and an increasing byte range, checked
  against the source record before reuse.
- Snapshot and cursor documents carry `document_format`. Cursor names exclude
  path separators and reserved journal filenames. Snapshots cannot get ahead of
  the journal sequence. Tailer cursor updates are explicit and may move backwards.
- A writer publishes a snapshot or a cursor only once the records it covers are
  durable (`Log.syncThrough`), under every sync policy; `Log.durable` is the newest
  record known to be. Only an open sets it, from an index that says its segment was synced or
  from the newest commit without `"u":1`, and
  only `Log.syncRecords` moves it, once everything before is durable, names included.
- The allocating encoding writer installs only its own vtable, and records
  allocation failures without confusing them with a stringify hook's refusal.
- Best-effort destruction and failed-operation rollback release resources even
  when flushing or removing files fails. Durable operations report record-file
  failures; optional cache and copy-optimization failures are logged explicitly.
