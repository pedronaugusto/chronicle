# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.16.0] - 2027-01-01

### Breaking

- chronicle is on strand 0.21: a program that uses strand beside it, as one whose events hold a `strand.json.Raw` or a `strand.json.Value` does, moves to it.

### Changed

- Pins strand 0.21.0 and reactor 0.14.0; developed on preflight 0.28.1.

## [0.15.0] - 2026-12-31

### Breaking

- chronicle is on strand 0.20: a program that uses strand beside it, as one whose events hold a `strand.json.Raw` or a `strand.json.Value` does, moves to it.

### Changed

- A record with a value nested past 1024 levels takes a bit a level on the journal's allocator while its envelope is read, an open's first look at the log included. Running out of it is `OutOfMemory`.
- Pins strand 0.20.0 and reactor 0.13.1; development on preflight 0.27.3.

### Fixed

- A `Raw`, as the event or in a field of one, is appended and read back whenever it is JSON: with a member given twice, nested past 128 levels, or holding a number longer than 1 KiB. An append refused such an event with `NotRoundTrippable` or `RecordTooLarge`, and a journal that held one did not open, or stopped a replay at it with `CorruptRecord`. `Options.max_record_bytes` bounds it as it bounds every record. A field given twice, a `strand.json.Value` and everything else read into a type are refused as before, in the same record too.
- A `Raw` longer than 16 MiB, in a journal whose records may not be so long, is refused with `RecordTooLarge`, where it was `NotRoundTrippable`.
- A `compact` that takes a truncated stream's events out of the files returns once they are out, and the journal opens and refreshes after it, whatever `Options.tail_records` is, 0 included. So does a journal whose newest segment holds no record yet, as a rotation that was stopped before its record leaves it.

## [0.14.0] - 2026-12-29

### Breaking

- A segment the log may begin at is format 3: the oldest one a `compact`, a `retain` or a `dropSegmentsBefore` keeps says in its header that what was before it was dropped on purpose. chronicle 0.13 and older refuse such a journal with `UnsupportedFormat`. They read a journal nothing was dropped from.
- A journal that lost the files it began with is refused with `HistoryMissing`: each segment a rotation begins says in its header where the log began then (`oldest`, which older versions read past), so a log that starts later, with no segment saying that it may, has lost what is in between. `.on_missing = .accept` opens what is left. An existing journal opens as it did, one whose start chronicle 0.13 or older dropped too: it cannot say why it starts where it does, and its `Status.history` is `.unknown` until something more is dropped from it or a writer opens it once with `.accept`. One that this version has written to, and 0.13 or older then dropped from, is refused until it is opened so.
- `Sync` is a tagged union, for the limits of its new member `every`: `Sync.always`, `Sync.on_segment` and `Sync.never` are its members, written `.always`, `.on_segment` and `.never` as before, and an exhaustive `switch` needs the member. (`Options.sync`, `Journal(Event).Options`.)
- `Journal(Event).Status` has the fields `durable` and `history`.
- `HistoryMissing` joins the errors of an open, and so every set that holds them: `Journal(Event).RefreshError`, `Journal(Event).OpenError`, `Journal(Event).LoadSnapshotError`, `Journal(Event).ReconcileError`, `Journal(Event).StreamReadError`, `Journal(Event).TruncateStreamError`, `Journal(Event).SeekError`, `Journal(Event).CompactError`, `Journal(Event).DropError`, `Journal(Event).TruncateError` and `Journal(Event).BackupError`.

### Added

- `Journal(Event).retain(io, retention)` drops the oldest whole segments while the log is past a limit of `Retention`: `before` a moment, `max_bytes`, `max_records`. `keep_after` holds what a reader or a snapshot still needs. It returns how many went.
- Appends that wait for one another share one sync: those that come while a sync is made are written together after it and made durable by the next, whichever tasks they are of. Each `append` and `appendAll` still returns only once its own records are durable, is judged as if those before it were written, and is refused alone. On disk they read as the records of a `.group` do, and every version that reads those reads them.
- `Options.sync = .{ .every = .{ .records, .bytes, .after } }` (`Every`, `Duration`): a sync as soon as so many records or bytes wait for one, or the oldest has waited so long. `Appended.durable` says whether a record was durable as its append returned, `Status.durable` which is the newest that is, `Journal(Event).sync(io)` makes all of them, and `Journal(Event).keepSynced(io)` holds the journal to `after` between appends in a task of the caller's (`Journal(Event).SyncError`).
- `Journal(Event).replayBack(io, before)` walks the log from a record, or from the newest, back to the oldest, and `Journal(Event).readStreamBack(io, stream, before)` one stream. They prove what `replay` and `readStream` prove and report damage as they do, and read only as far back as they are asked for.
- `Journal(Event).streams(gpa, io)` lists the streams a journal holds (`Journal(Event).Streams`), each with its newest version and the first one a read may start at (`Journal(Event).HeldStream`), from the stream indexes and without reading a record. Appends go on while it reads them.
- `Options.on_missing` (`OnMissing`): whether a log that lost the files it began with is refused, the default, or taken as it is. `Status.history` (`History`) says of the records before the oldest that there were none, that they were dropped on purpose, or that the log does not know.

### Changed

- A sink may be called in the task of another append than the one whose record it is handed: the task that writes for those that wait feeds the sinks for them all.
- Pins aegis 0.7.0, airlock 0.11.0, warp 0.8.0, strand 0.19.0 and reactor 0.13.0.

### Fixed

- An index built again by `Journal(Event).buildIndexes` in place of one whose postings did not name their records is current, for the next call, for `Journal(Event).indexStatus` and for reads by key, whether or not `Options.summary_memory` has room for its filter.
- A `compact` whose cut falls inside a segment removes the index files under the name of the segment it writes before the segment has that name: what a read by key, a stream read or a seek takes for that segment's index was made from its records. With one that cannot be removed it fails and changes nothing.

## [0.13.1] - 2026-12-27

### Changed

- The README opens its usage with a short whole program, `examples/quickstart.zig`, which the tests run.
- Pins warp 0.7.0.

## [0.13.0] - 2026-12-25

### Breaking

- `Journal(Event).append` takes `AppendOptions` last, and `Journal(Event).appendAll` takes `AppendAllOptions` where it took a `Commit`: `append(io, at, event, .{})`, `appendAll(io, entries, .{ .commit = .atomic })`. Both return `Appended`, whose number is `.seq`.
- `Journal(Event).appendDeferred` is gone: `append(io, at, event, .{ .durability = .deferred })`.
- `Journal(Event).appendIf` is gone: `append(io, at, event, .{ .expect = seq })`.
- `Journal(Event).appendAllIf` is gone: `appendAll(io, entries, .{ .expect = seq })`.
- `Journal(Event).appendTo` is gone: `append(io, at, event, .{ .stream = .{ .id = stream, .expect = expected } })`.
- `Journal(Event).appendAllTo` is gone: `appendAll(io, entries, .{ .stream = .{ .id = stream, .expect = expected } })`.
- `Journal(Event).Expected` is gone: the `expect` option says what the newest record must be, and what was found is in `AppendDiagnostics.newest`, which the `diagnostics` option points at.
- `Journal(Event).AppendIfError` and `Journal(Event).StreamAppendError` are gone: `AppendError`, which holds the expectation errors and those of reading the stream indexes.
- `Appended.version` is optional: null when no stream was named.
- `Journal(Event).openWithSnapshot` is gone: `open`, then `loadSnapshot(gpa, io)`.
- `Journal(Event).Opened` and `Journal(Event).OpenWithSnapshotError` are gone: `open` returns the journal and `loadSnapshot` the snapshot, each with an error set of its own, `OpenError` and `LoadSnapshotError`. (`Journal(Event).Opened.journal`, `Journal(Event).Opened.snapshot`.)
- `OpenError` holds `CorruptSnapshot` and `SnapshotTooLarge`. `Journal(Event).refresh`, `Journal(Event).streamVersion`, `reconcile` and the seeks return `RefreshError`, which does not.
- `open` refuses a journal whose snapshot cannot be read, before it repairs anything; `.check_snapshot = false` opens it.
- `Sink.ctx` and `Sink.f` are gone: embed the `Sink` in the fold, set `applyFn`, and find the fold with `@fieldParentPtr`. `applyFn` takes the `Io` too, and may fail. A fold whose bytes are its snapshot keeps them in a struct apart from the sink, which holds addresses.
- `Journal(Event).subscribe` takes a slice of sink pointers and a cursor: `subscribe(io, &.{&fold.sink}, chronicle.beginning)`.
- `Journal(Event).subscribeFrom` is gone: `subscribe(io, &.{&fold.sink}, from)`.
- `Journal(Event).subscribeAll` and `Journal(Event).subscribeAllFrom` are gone: `subscribe(io, &sinks, from)`.
- `subscribe` from `beginning` on a log whose start is gone is `error.HistoryDropped`, as from any other cursor. A fold that wants what is left passes `try (try journal.oldestSeq(io)).predecessor()`.
- `Journal(Event).unsubscribe` takes the sink's pointer, returns nothing and cannot be canceled.
- After `truncateAfter`, a sink that had a cut record is stale until `recover`.
- `Journal(Event).waitPast` takes an `Io.Timeout` and may return `error.Timeout`; `.none` is what it did.
- The `truncations` file may hold more than one line for a stream, the last being its point. 0.12 reads such a file, but refuses the journal where a crash left the file a torn end: a journal that was once truncated by this version is not promised to open with 0.12.
- `TruncateError` holds `SeqInsideBatch`: a `truncateAfter` whose `seq` has records of one atomic batch on both sides is refused with it, where 0.12.1 refuses it with `BrokenBatch`.
- `TruncateError` holds `CorruptSnapshot` and `SnapshotTooLarge`: a `truncateAfter` that cannot read the snapshot changes nothing. It made the cut and left the snapshot, which could be handed out later over other records.

### Added

- Options for an append: `expect`, `stream`, `durability` and `diagnostics`, any of them together, for one record and for a batch. A refused append fills `AppendDiagnostics` with the newest sequence number and the stream's version, read under the lock that refused it. A batch may be `.deferred` as a record may.
- A sink may fail (`SinkError`), and the append that called it stands. The sink is then stale: `Status.stale_sinks` counts it, the others are handed the record all the same, and the next append offers it that record again from memory. `Sink.resetFn` is for a fold that may be left half changed: it is called no more until `recover` has it start again, from the snapshot or from nothing.
- `recover(io, sinks)` brings stale sinks to the newest record, from the disk where memory no longer reaches, and returns `RecoverError`: a sink's own error, `HistoryDropped` where a `compact` or `dropSegmentsBefore` removed records it needs, or `HistoryRewritten` where a `truncateAfter` cut one it had and it has no `resetFn`.
- `follow(io, from)` returns a `Follower`: `next` gives the next published record or null, across compactions, `wait` waits for one with a timeout, `lost` names the first record missing before the last one returned, and `cursor` is where it stands. A `truncateAfter` that cut a record it had returned is `error.HistoryRewritten`.
- `loadSnapshot(gpa, io)` hands out the snapshot at any time, while the journal is written too.
- `Options.check_snapshot`: whether `open` reads and checks the snapshot before it repairs anything. On by default.

### Changed

- Pins strand 0.18.0, airlock 0.9.0, warp 0.6.0 and aegis 0.6.0.
- A `subscribe` over a long history does not hold the journal's lock while it reads: appends go on beside it. The last 1024 records or fewer are handed over under the lock, and so is what is left after four passes over the files.
- The first append to a new stream, and any lookup of a stream not in memory, no longer reads the stream index of every sealed segment: the filters are kept in memory, under `Options.summary_memory`, and a segment that cannot hold the stream is not opened.
- With more sealed segments than `Options.summary_memory` has room for, reads by key go on finding most of the summaries that fit: the one dropped is drawn at random. Before, the least recently used was dropped, which was the next one asked for, so every read opened every index file.
- An open no longer meets a damaged record in the middle of the newest segment, past the records it keeps in memory: it is refused by the read that meets it, as one in an older segment is. `Options.verify = .full` or `verify` reads all of them.
- Opening a journal that was closed reads its newest records and not its newest segment, whose streams are read by the first call that names one: from the stream index a close now leaves beside it, or from the segment. `refresh`, `reconcile`, `truncateAfter` and `compact` no longer read that segment for its streams either, unless they need them.
- A reader's `refresh` reads a sealed segment again only when its file has changed. It read the first line and the index of every one.
- `compact` no longer copies every segment that holds the stubs of a truncated stream only to find nothing to change in it. One where no truncation point has moved since the last looks at no segment for them.
- `readStream` opens a segment once for all the stream's records in it, and not once for each.
- `truncateStreamBefore` adds one line to the `truncations` file, where it wrote the points of every stream truncated before. A line a crash cut short is passed over; one that is damaged is refused, as before.
- A read by an exact key looks at that key's records alone in the segment being written, where it looked at every record's. An exact index in memory takes 8 bytes a record more: the default `Options.index_memory` grows to match, one given by hand seals early at fewer records.

### Fixed

- A `truncateAfter` no longer leaves a sink holding a record that was cut and then handed the one that took its number.
- A `subscribe` no longer fails for a record another sink had not been handed: each has its own position.
- A sink is never moved past records a compaction removed before it was handed them: it is stale, and `recover` says `HistoryDropped`.
- An event whose maps hold more than 128 keys and a `Raw` whose objects hold more than 128 names are appended, where each was `OutOfMemory`.
- A segment whose distinct keys come to 4 GiB in an exact index is sealed early, as one past `Options.index_memory` is. An index no file can hold is passed over by `buildIndexes`, and its segment read whole.
- A lookup of a stream not in memory costs the same however many streams have come and gone from the `Options.stream_heads` kept.
- After a `refresh` that failed, a stream is answered for by the truncation points that go with the segments read.
- A read by key that meets a damaged record in a segment a compaction has replaced goes on with the records the compaction kept.
- `truncateStreamBefore` with a version past the stream's newest record takes the records the stream holds and leaves its version. It moved the version up to the one given, and could leave none for the next append.
- A `refresh` on a writer after a failed sync makes the records it finds durable before a sink or a waiter is told of them, as `reconcile` does.
- A refused `appendAll` keeps the index entries of the records before it, so after a close the next open takes the newest segment's index and does not read the segment.
- `seqAtOrBefore` and `seqAtOrAfter` on a reader answer with a record the reader knows, and not with one the writer has added since its last `refresh`.
- A `compact` that cuts inside a segment with stubs in it writes the new one with the same format in its header, so a version that does not know stubs refuses it.
- A `backup` into the directory of an earlier one removes the stream and field indexes built there, as it does the segments they describe.
- A reader's `backup` whose segment a `compact` replaces while it is copied is an error, where the new segment is longer than the one it replaces too. It could return a copy with a record cut short.

## [0.12.1] - 2026-12-25

### Changed

- Pins warp 0.5.4.

### Fixed

- The empty string is a key of an exact index like any other: room is made for it before its record is written, where a segment's first record has it too.
- A replay from a cursor in the newest segment reads every record after it once a lookup by time or a `subscribe` has built an older segment's missing index: the two indexes no longer share a buffer.
- After a `refresh` that failed, a replay hands on every record after its cursor that the journal knew, or says that a segment is gone. It could pass over a whole segment and give no error.
- A `truncateAfter` whose `seq` has records of one atomic batch on both sides is refused with `error.BrokenBatch`, and changes nothing. It took the batch's records before the cut too, and under `.on_truncated = .fail` left a journal that did not open.
- A `truncateAfter` that is refused keeps the snapshot.
- After a `truncateAfter` or a `compact` whose records could not be read back, a stream stands at the version of its newest record left, and an append into it takes the next.

## [0.12.0] - 2026-12-22

### Breaking

- A journal whose last `compact` kept nothing and was cut short under 0.11 or earlier, and which no version has opened since, is refused with `BrokenChain`: the empty segment it left has a root that links to nothing, as damage does. Open the journal once with 0.11 before upgrading, which finishes that compaction and loses nothing.
- A `compact` that keeps nothing and is cut short, by a crash or an error, is no longer finished by the next writer's open, as it was in 0.11, nor by `reconcile`: the older segments not yet removed stay, their records with them, as one unbroken run up to the newest. A journal that is to be empty is compacted again after such an open. A `compact` whose cut falls inside a segment is still finished by the next writer's open.
- A newest segment of 96 bytes or more with no header line in it is `UnsupportedFormat`, all zeros or not, a journal's only segment too: its header was synced before anything followed it. After a power cut a `.never` journal can meet this.

### Added

- A record carries `"u":1`, before `"c"` and inside its checksum, when a record before its commit, or the name of its segment, was not known to be durable as it was written: the records of a `.group` batch after its first, those after an `appendDeferred`, most of those of `.on_segment` and `.never`. 0.11 reads a journal that has them. The first record made durable after an open has none: where nothing says that what the open found was synced, as after a kill or `.never`, it is synced first, once.

### Changed

- Pins strand 0.16.2 and airlock 0.8.3.
- Development on shakedown 0.8.3.
- The index beside a segment (`.idx`) is format 4: its header has a checksum of its own, the checksum of the segment's last record, the newest commit that says what was durable before it, and whether the segment was synced before it was written. One in an older format is built again the first time it is needed, as before; 0.11 does the same with one of these.
- A writer's open reads the whole of the newest segment after a close under `.never`: a power cut may have left a hole that neither the segment's length nor its last record shows. After a close under another policy it takes the index.

### Fixed

- An open drops an unfinished commit by one rule, whatever made it: the newest segment is cut at its first hole, a line with a zero byte in it however long, and an `.atomic` batch the cut falls inside goes whole. So a `.group` batch, deferred records and those of `.on_segment` open as the prefix that reached the disk. A hole that a later record says was synced is damage and is refused, as is a changed record anywhere but at the very end, with the files left as they were.
- A writer's open that is refused leaves every segment as it was, whatever refuses it: a record of a newer schema, a snapshot that does not read, or damage found by `verify = .full`. Those are looked at before what a power cut left is cut.
- Nothing is removed because two segments do not link: a root that is not the checksum of the last record before it is `BrokenChain`, and the segment is named in a logged warning. An older segment is replaced only by a rewrite that ends in the same record, checksum and all.
- A `compact` that keeps nothing goes on from the checksum of the last record, and syncs the segment it leaves before it names the new one.
- A new segment whose first line did not reach the disk, a file shorter than that line can be, is a rotation that did not happen: a writer's open drops it and goes on after the last record of the segment before it, a reader's open reads up to there, and `.on_truncated = .fail` answers `TruncatedRecord`.
- A journal written under `.never` and opened under another policy has every segment no sync covered made durable by the first commit, before that commit returns: an open finds them from what the records say. Records written by 0.11 do not say it, and are taken for durable. `truncateAfter` and `finish` sync them too.
- A new journal's directory is made durable in the one it is in under every policy, `.never` included.
- A journal's directory made by a process that died before syncing its name is made durable by the next writer, before it makes anything in it: a writer that finds no lock file syncs every name of the journal's path. `backup` does the same for its destination each time.
- A segment begun under `Options.sync = .never` and carried on under another policy has its name made durable with the first record synced in it, before the `append` returns. The same holds for a segment whose creation a process that died left unsynced.
- A writer's open that finishes a compaction another process was stopped in syncs the new segment's name before it removes the old segments, so no power cut keeps the removal and not the name.
- A `finish` whose sync fails latches the journal as a failed append does, and one on a latched journal is `WriteFailed`, until `reconcile`.
- `reconcile` after a sync that failed writes the segments not known to be durable again before it syncs them, under every policy, and hands on what it found only then: an operating system may take the pages a failed sync could not write for written. Each record is checked before it is written; a segment with one that does not hold is left as it is and named in a logged warning, and the journal stays latched.
- A refused batch whose bytes had reached the file is taken back durably, and so is an unfinished line an open drops, so that a power cut cannot bring either back in place of the records written next. Under `.never` neither is synced, as nothing else is.
- A `compact`, `truncateAfter` or writer's `refresh` that stops part-way latches the journal as a failed append does: `status` says `persistence_failed`, appends answer `PersistenceFailed`, `dropSegmentsBefore`, `snapshot` and `backup` answer `WriteFailed`, and `reconcile` reads the files again and goes on. `finish` answers `WriteFailed` when there is no segment open to finish.
- A `dropSegmentsBefore` that fails after removing a segment leaves the journal without that segment rather than looking for its file, and the removal is synced before another segment goes. One a failed `truncateAfter` or `compact` left unsynced is synced before `reconcile` lets the journal go on.
- `compact` and `dropSegmentsBefore` that cannot write the `truncations` file leave the streams' truncation points as they were, in memory as in the file: the records are still read, and the next cut writes the points before it removes anything, so a stream's version never goes back.
- A stream read (`readStream`) gives every record the stream held when it began and still holds, wherever a compaction since has put it: a record is taken for the read's own by its sequence number, its stream and its version, and one that has moved is looked up again. `next` after an error reads the same record again, and a record that is damaged is `error.CorruptRecord`.
- `copySince` copies any event the journal holds, as it is in memory: one whose codec or `migrate` hook made bytes that are not UTF-8, or a value larger than its line, is copied like any other, and only memory can run out.
- The stream id of a record `copySince` returns is a slice of the batch's own copy of the record, released with the batch and not before.
- The position of a read by key (`readIndexed`, `readRange`) that failed on a record stays before it, in a segment read whole for want of an index as in one read through it: a read begun again from there gives that record.
- A `refresh` or `reconcile` that fails part way loses nothing: the journal keeps how far its sinks have been handed records, so the next one hands each sink every record found since, once and in order, and a `waitPast` returns as soon as the newest record moves. A `reconcile` that fails leaves appends refused until one succeeds.
- A reader's `backup` hands its sinks the records it finds and wakes its waiters, as `refresh` does.
- `refresh`, and a reader's `backup`, read the streams' truncation points again, so a reader sees what the writer has truncated and a stream cut whole keeps its version there too.
- A sink subscribed to a reader is handed the records the reader knows; one the writer has appended since arrives with the next `refresh`, once. A subscription the files cannot carry to the newest record is `error.DiscontinuousSeq`, and the sink is not registered.
- A named reader's `commit` on a writer makes the records it covers durable before the cursor, under every `Options.sync` and after `appendDeferred`, so a cursor never outlives them; it costs one sync of the journal, and none when they are durable already. A `snapshot` does the same, the segments sealed under `.never` with it. A sync that fails there latches the journal until `reconcile`, as an append's does, and until then a commit or a snapshot over records not known to be durable is `error.Poisoned`.
- A journal closed while it is latched seals no index, so the next open reads its newest segment and cuts what a refused batch left in it.
- `truncateAfter` removes the indexes beside the segment it cuts, durably, before it cuts it, and fails, nothing cut, when one cannot be removed. A new segment removes what an earlier one of its name left behind, a writer's open an index that says more than its segment holds, and a segment rewritten with stubs has its indexes removed in the same way.
- `dropSegmentsBefore`, and a `compact` that ends where a segment does, sync the newest segment's name before they remove one, where the journal was opened after a process that died creating it, so no power cut keeps the removal and not the name.

## [0.11.1] - 2026-12-20

### Changed

- Pins strand 0.16.1 and airlock 0.8.2 and warp 0.5.2 and aegis 0.5.1.
- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on preflight 0.21.1, the workflow generated for it. ci/workflow.json gives the Linux release legs' measured seconds (`legs_seconds`, from the latest nightly) in place of `release_legs`, which preflight 0.21 refuses; each tier folds the legs into the fewest jobs they fit.

## [0.11.0] - 2026-12-19

### Breaking

- A journal holds many streams, and a segment `compact` rewrote to take a truncated stream's events out says so in its header as format 2: chronicle 0.10 and older refuse such a segment by its header (`UnsupportedFormat`) rather than misread a stub. A journal no stream was truncated in keeps format 1 throughout.
- `DropError` and `CompactError` also carry what reading the stream indexes and writing the `truncations` file can meet: a cut that drops a stream's records first raises the stream's truncation point, so its version never goes back.

- On the aegis 0.2 line: aegis 0.2.3, strand 0.15.0, airlock 0.6.0, warp 0.5.0. `Options.blocking` is a `?*airlock.Blocking`, the executor's embedded `Blocking` by address, as airlock 0.6.0 takes it: a runtime's sync lane is a `Blocking` the program keeps, `reactor.syncLaneFor(airlock.Blocking)`, where it was `.{ .run = reactor.syncLane }` by value.
- On strand 0.16.0, whose JSON parse takes what it accepts (`json.Accept`, a comptime value) before its options: an event kept as its bytes (`Raw`, strand's `json.Raw`) is read as a type with both, as `event.parse(Old, arena, .{}, .{})` in a `migrate` hook and `strand.json.parseLeaky(T, arena, raw.bytes, .{}, .{})`. chronicle reads its events and its documents accepting what it did.

### Added

- Field indexes declared on a journal's event: `pub const chronicle = .{ .indexes = &.{ chronicle.index("account", 1, .exact, accountOf), ... } }`, each a name, a version, an `IndexKind` (`exact` or `ordered`) and a key function of the event giving `?Key` (an exact key `[]const u8` of at most 255 bytes, an integer of at most 64 bits or an enum; an ordered key an integer of at most 64 bits or an aegis instant or id); a declaration that cannot work does not compile. As records are appended, the active segment's keys are kept in memory, each distinct key once, and when it seals each index is written beside it, `<base>.<name>.cdx`. `Options.index_memory` bounds that memory, every byte the indexes' lists and tables allocate counted as it is allocated (by default what a full segment's indexes really allocate: about 76 bytes a record for a `u64` key, 60 for an ordered index), past which the active segment is sealed early; `Options.summary_memory` bounds the summaries reads by key keep. A key past 255 bytes refuses its record, or its batch, with `error.KeyTooLong`, before anything is written. A segment the journal found holding records when it opened, or whose records it could not all note, seals without index files. Dropping a segment removes its index files, and rewriting or cutting into one (`truncateAfter`) removes its stream and field index files before the segment changes, since appends after a cut can bring it back to the length they describe.
- `readIndexed(io, name, key, from)` and `readRange(io, name, lo, hi, from)`: a `Replay` over the records whose key in a declared index is `key`, or in an ordered index lies in `[lo, hi]`, after a `Position`, oldest first; `KeyOf(name)` is the key type, and a name not declared, or a range of an exact index, does not compile. A sealed segment its index's summary rules out (an exact index's filter, an ordered index's lowest and highest key, kept in memory under `Options.summary_memory`) is passed over with no file opened; in one it admits, the index file names the records read, and the active segment's are found in memory. Each record found is checked at its offset, by its seq and by its key computed again from its event, and one that fails makes the rest of its segment read whole. A segment without an index file that describes it is read whole, each record's key computed. Its position, `rearmAt` and `StalePosition` are a `Replay`'s. A `compact` or `dropSegmentsBefore` beside it does not end it with `FileNotFound` as it may a `replay`: a segment whose file has gone since the read chose it is chosen again from where the read stands, so the records compaction keeps are read.
- `buildIndexes(io)` writes the declared indexes' files of the oldest sealed segment that lacks a current one (sealed before the index was declared or its version raised, its file damaged or removed or found not to describe it, or sealed while its indexes in memory could not hold all its records), read from the segment, and returns `BuildProgress` (that segment, and how many still lack one), or null when none does; one segment a call, the segment read without the journal's lock, the files those a seal writes, byte for byte. `BuildError` is reading and decoding, writing, and `ReadOnly`. `indexStatus(io)` gives `IndexStatus`, allocating nothing (a file is current when its header names its segment and index): per declared index the sealed segments with a current file and without one, the segments reads by key have read whole, and the files `buildIndexes` has written, and how many times the active segment sealed early for `Options.index_memory`.
- A property for appends into streams: over three streams, appends and batches with any expectation (`.any`, `.no_stream`, `.exists`, `.exact`), and reopens, held to a model of each stream's version and records: an append writes only while its stream holds what it expected, all of a batch or none, otherwise `error.WrongExpectedVersion` with nothing written, and each stream reads back its own records in order. It fails on each of three planted faults (`.exists` unchecked, `.exact` taking a later head, a batch taking one version).
- `Journal.replayBetween(io, lo, hi)`: a walk over the records whose `at` is in `[lo, hi]`, both ends in, in sequence order, not time order. `at` need not rise, so it starts at `seqAtOrAfter(lo)`, below which no record can be in the window; past it a segment whose lowest and highest `at` miss the window is left out unopened, a segment whose `at` rose is left at its first record past `hi`, and in any other the records outside the window are stepped over before their events are read. Where the times rise, the walk ends at the first record past `hi`. Its errors are `SeekError`, as the seek's.
- `Journal.seqAtOrBefore(io, at)`, the mirror of `seqAtOrAfter`: the highest sequence number whose record carries an `at` at or before the moment, or null. `at` need not rise, so a record with a later `at` may sit below the answer. Segments are looked at newest first, one whose lowest `at` is past the moment is skipped without being opened, and the segment holding the answer is read from its index (halved when its timestamps rise) or walked.
- Streams in one journal, as an event store has them. `appendTo(io, stream, expected, at, event)` and `appendAllTo(io, stream, expected, entries, commit)` append a record or a batch at a stream's next versions when the stream holds what `expected` (`StreamExpected`: `.any`, `.no_stream`, `.exists` or `.exact`) says, else `WrongExpectedVersion` and nothing written; they return `Appended`, the seq and version of the last record. A record in a stream carries its id and version (`s`, `sv`) inside its checksum, and `Record.stream` gives them back (`StreamAt`). `Stream` is a checked id (`Stream.of`: 1 to 255 bytes of printable ASCII, neither `"` nor `\`, so that it has one spelling in JSON; `Stream.Invalid`, `Stream.eql`), `StreamVersion` an aegis id apart from `Seq`, `no_version` the place before a stream's first record. Errors: `StreamAppendError`, `StreamReadError`, `TruncateStreamError`.
- `readStream(io, stream, from)` reads one stream oldest first (`StreamRead`), and `streamVersion(io, stream)` gives its newest version. Each sealed segment has a stream index beside it (`.sdx`): a bloom filter over its streams, about ten bits each, then each stream's records by version with where they are. A read opens a segment only when the filter says the stream may be in it. An index missing, damaged or of other bytes is built again from its segment. The heads of the streams last asked about are kept, as many as `Options.stream_heads` (4096).
- `truncateStreamBefore(io, stream, before)`: the stream's records below `before` are unreadable at once and durably (the `truncations` file, which a backup copies), and the stream keeps its version. The next `compact` rewrites each segment that holds one, through a temporary renamed over it, with each such record replaced by a stub: its `seq`, `at`, `v`, `p`, batch, `s` and `sv`, `"x":1`, a checksum of the stub (`sc`) and the record's own `c`, so the chain through it and every record after it is unchanged and `verify` passes. A global `replay` shows a truncated record until the compaction, and steps over its stub after.
- Development: `chronicle-bench` workloads over field indexes, each record with an account, an amount and a region: `append_indexes_0`, `_1` and `_3` (appends with none, one and three indexes declared), `read_indexed` and `read_range` each beside a `_baseline` that replays the whole journal and keeps the same records, and `build_indexes` over a journal written with none declared. The README's design section describes field indexes, and its scope no longer says chronicle has none.

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.
- chronicle's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, beside the hardened profile ci/workflow.json declares; the hardened and hardened-tsan legs pass.
- The crash sweeps' contexts allocate from what shakedown hands them, the simulation's allocator in `setUp` and the recovery's in `recover` and `check`, where they used the testing allocator, whose stack trace per allocation made the index crash sweeps take 33 s each in Debug, close enough to the test runner's 120 s bound that a loaded machine ran them out; they take about 2 s, and a leak in a recovery fails the sweep at its crash point.
- A sealed segment's stream index (`<base>.sdx`) is a field index file: the exact index named `stream`, each stream's id kept whole and each record's version beside its seq and offset, after a split-block Bloom filter, with a CRC-32C, every byte of its header written in its place, little endian, so a segment's index file is the same bytes on every host and whoever writes it; it is written under a temporary name and renamed into place, with no sync. A stream index in the format before reads as none and is rebuilt from its segment when first read.
- Pins aegis 0.5.0, airlock 0.8.1, warp 0.5.1 and strand 0.16.0, so a build has one aegis, one airlock and one warp; development on shakedown 0.8.0, preflight 0.20.1 and reactor 0.10.0, and the workflow generated for that preflight's ci, release and nightly tiers (its Linux release legs in pairs, its Windows links in one job and its riscv64 suite in three shards). The directory and files the log opens are owned by aegis's `own.Dir` and `own.File`, where the log declared owners of its own over them.
- The sync tests name the call the BSDs make, a plain fsync, for an append's sync and each file a backup copies.
- When there is no memory to keep a stream's head, chronicle logs that at debug level (scope `chronicle`) and goes on without it, where it went on silently.
- The backup test asserts the device calls airlock plans for a batch, where it expected one flush on Windows too (Windows has no barrier, so a batch flushes before its renames and after); the backup's documentation says the same.
- The README states chronicle's stability policy (0.x, tracking Zig 0.17.x; a breaking change only in a minor release, with its CHANGELOG entry; a patch release never breaks).
- The journal's contracts left on `std.debug.assert` (the tail's room and order, the header line, the time bounds, the index layout; a staged line's newline check, a scan of the line, stays a debug assertion until it is measured) are `aegis.assert.invariant`: they hold in every build, where they were undefined behaviour in ReleaseFast.
- Development: the tests' and benches' flags, counters and stamps are `aegis.Atomic` cells of a two-state enum, a `units.Count` or a `units.Instant`, where they were raw `std.atomic.Value`s.
- Development: the compaction test looks for each amount as the event writes it, where a bare number could match a time's or a checksum's digits and fail by chance.
- Development: a compaction's every-crash sweep runs as sixteen tests, each one range of its crash points (shakedown's `EveryCrashOptions.shard`); whole, and in eight ranges, it ran past the test runner's 120 s watchdog on a loaded machine. Pins shakedown's main (d2d81a8), which has the shards.
- aegis 0.3, which has one way to lend (`borrow`): the log's directory and a held index file are lent by value (`std.Io.Dir`, `std.Io.File`) where they were an `Owned.Lending`; contracts are `assert.invariant` where `assert.pre` and `assert.post` were, and a journal's wait for change is its guard's (`guard.wait(&condition, io, .none)`). Pins aegis breaking-0.3 (a34e694), and on it strand (cc6918d), airlock (f0b59c4), warp (569a2f8), reactor (c6921bd) and shakedown (4979fa9), the commits relic main pins. A backup's batch takes its adds as airlock's reflink-lock line has them, with no error (its slots hold the batch and the directory), and a cancel that lands while the last line of a segment is read is `Canceled`, as strand's tail now says.

### Fixed

- Pins warp 79a4611, whose zstd decoder no longer reads past the end of its output buffer when a short literal section sits at the end of a roomy output (GHSA-9r52-p7vw-225m). chronicle takes only warp's CRC32C, so no chronicle path reached the read, but a program that builds chronicle gets the fixed warp. warp 79a4611 asks ladar for the CPU's features, so ladar joins the graph through warp.
- Claims that held only in a safe build are checked in every build with aegis's contracts, where they were `std.debug.assert` or `unreachable` and undefined behaviour in ReleaseFast: a scan's and a log's state checks (`assertValid`), each error a caller's options rule out (an append that expects no sequence number, a line framing that rejects no control byte and has no separator), and each `catch unreachable` an earlier check or a measured length rules out. A broken claim stops the program with its message.
- A backup never leaves a copy under its name torn: each copy is written under a temp beside it (`.backup-` and a random name), cloned where the filesystem shares extents and copied otherwise through airlock's `Pending.copyFrom`, and the backup's one airlock batch syncs each through its own handle, renames it over the name and flushes the device once. A crash mid-backup could leave a segment there short, under the name a restore reads. A later backup into the same directory removes the temps a crashed one left. `journal/clone.zig` (chronicle's own `clonefileat` and `copy_file_range`) is gone: one copy path, airlock's.
- A cancel reaches an open, a replay's look-ahead and a backup's clone while they run: a segment's scan takes it at each line (a buffered read reached the file once a buffer, so a long segment ran to its end), and a clone interrupted by a signal on macOS takes it before trying again.

## [0.10.0] - 2026-10-27

### Breaking

- `Journal`, `Journal.Batch`, `Journal.Readers`, `Journal.Replay` and `Journal.Tailer` are structs, each holding its state in one private field, where they were opaque types the journal converted its state's pointer to. They are handed out by pointer as before, and every method is the same; what changes is a consumer that names them as opaque (`@typeInfo`) or holds one by value, which compiles now and must not be done: the state is bound to where it was made. The walks and listings the journal makes for itself (`verify`, the replay a subscriber's catch-up reads, `minCursor`'s listing) live on the stack and allocate no handle.

## [0.9.6] - 2026-10-25

### Changed

- On preflight 0.18.1, under the aegis pack: every directory and file the log opens has one owner, aegis's `own.OwnedIo`, which checks in Debug that it is closed once and never moved once in use, so the journal opens its log where it stays. The journal's opaque owners convert to their state in one place, and the `clonefileat` declaration carries its reason.

### Fixed

- A cancel that lands on the length of a cursor or snapshot file is the call's `Canceled`. std's whole-file read took a length it could not learn for none and read on, so a tailer opened over the cancel; the documents are read through aegis's `own.readFile`, with the limit they had.

## [0.9.5] - 2026-10-25

### Changed

- The limits a record and a document are read and written under are strand's `core.Limits.sized` (strand 0.14.0), of which the journal had a copy. On strand 0.14.0, airlock 0.5.5 and aegis 0.1.18; the suite on reactor 0.8.5, its syncs through `reactor.syncLane`.

## [0.9.4] - 2026-10-25

### Added

- `Options.blocking`: the executor airlock makes every one of the journal's syncs on (`airlock.Blocking`), for a program whose `Io` must not hold a worker on a drive: on a reactor runtime, `.{ .run = reactor.syncLane }`. Null makes them on the calling thread, as before. The journal's life on a `reactor.Runtime` is in the suite (reactor a development dependency): appends, a reader woken and one canceled, replay, a backup, compaction and a reopen, every sync counted through the executor.

### Fixed

- A backup returns what stops the filesystem's copy of a file instead of copying the bytes around it: the copy falls back to bytes only where the platform cannot share extents (`EXDEV`, `EOPNOTSUPP`, `ENOSYS`, `EINVAL`), and a full disk, an I/O error, a refused permission or a cancel is the backup's error, where before any of them was a byte copy, or a success over a destination file it could not remove (whose removal error went to a debug log).

## [0.9.3] - 2026-10-24

### Fixed

- A refused open writes none of the repairs it found. A writer's open cut the zeros a crash left after a sealed segment's records, and removed the segments an interrupted rotation or compaction left behind, as it came to them, before the rest of the log was read: an open that then refused the log (a gap in the sequence, damage further on, a record the journal could not read) had already changed it, though `.on_truncated = .fail` promises the files as found. The log now notes those repairs and makes them once the journal has accepted it (`Log.settle`); a refused open drops them. Found by the damage property in the 2026-10-23 nightly (a sealed segment's zeros, then a segment that does not follow it).

## [0.9.2] - 2026-10-21

### Fixed

- An open that is refused leaves the journal's files as it found them, as `.on_truncated = .fail` promises. A segment the log opened but the journal then refused (a record that does not parse, a snapshot that cannot be read) was closed as a writer closes it, which cut the space a writer had reserved: its zeros were gone from a file the open said it had not touched. A refused open now lets go of the log without writing (`Log.abandon`). Found by the open property in the 2026-10-21 nightly (a header, an empty line and one zero).

## [0.9.1] - 2026-10-20

### Changed

- Development: the suite runs under the release tier's hardened profile (`bay hardened`, `bay hardened-fuzz`, `bay hardened-tsan`), which takes the place of the `thread-sanitizer` build option and its declared ThreadSanitizer job.
- Pins aegis 0.1.12, the version shakedown 0.4.13 takes.
- Development: the journal properties take their `Io` from the case (shakedown 0.4.13's `Case.io`, an `Io` of each fuzzing input's own), in place of one each property made for itself.

### Fixed

- Development: the properties that open journals give each fuzzing input an `Io` of its own, joined at the input's end. Zig 0.17's fuzzing runner keeps one `std.testing.io` across all of a target's inputs while each input has a new `std.testing.allocator`, and a group's task is freed by the thread that ran it after the group's await returned, so a task of one input could free into the next input's allocator ("corrupted footer metadata"). The properties had replaced the runner's `std.testing.io` in place instead, which left it undefined for the runner to tear down at the end of a campaign.

## [0.9.0] - 2026-10-17

### Breaking

- A record's time is `chronicle.Time`, an aegis instant on the wall clock in milliseconds since the Unix epoch, where it was a plain `i64`: `append`, `appendDeferred`, `appendIf`, `Entry.at`, `Record.at` and `seqAtOrAfter` take or give one. `Time.fromRaw(ms)` wraps a number already in that unit; `Time.fromTimestamp(std.Io.Clock.real.now(io), .down)` reads the clock. The format on disk is unchanged.

## [0.8.0] - 2026-10-14

### Breaking

- A line whose damage breaks its JSON (zeros a crash left, a flipped quote) is refused as `CorruptRecord` where it was refused as `ChecksumMismatch`: every line is now read as a JSON object before its checksum is found, so `ChecksumMismatch` is the damage only the checksum finds. A torn final record is still recognised by its zeros and dropped under `OnTruncated.truncate`; under `.fail` it is refused as `CorruptRecord`.

### Changed

- A record's envelope, the checksum it closes with and a segment's header are read through strand's member iterator (`json.Members`), once per line, in any spelling: the byte-matched fast paths for the spelling chronicle writes and the parser fallback behind them are gone, and so is the scratch arena the fallback took. The on-disk format does not change. A segment header may be spelled with whitespace or its members in another order. The open scan reads each line once for its stamp, batch, checksum and tear, where it read the end of the line three times.
- Every byte of a line is now read where only its first integers and its last member were: on an M1, the scan of an active segment without its index (26,987 records of 270 bytes) takes 13.1 ms where it took 8.4, a replay reads 3.47 M records/s where it read 5.37 M, and an open with good indexes is unchanged (0.80 ms). The cost is checking each record's event, which the byte match never looked at and a replay then parses again.
- Pins strand 0.11.0.

## [0.7.6] - 2026-10-14

### Added

- A proof, in the tests, that a reader waiting past what it has seen meets the writer in every order: shakedown's `explore` runs the journal inside a `Sim`, airlock's calls on its disk, once for every schedule within two preemptions and a spurious wake (107 runs), and the reader sees every record, in order and whole, never waiting on one that arrived.

### Changed

- The fuzz properties draw any bytes with shakedown's `gen.bytesInto`, where the package kept its own copy.

## [0.7.5] - 2026-10-14

### Changed

- A record's envelope and a segment's header are read off their bytes by strand's readers alone: the batch's `bf` and `bl` by `json.intMembersAt`, the checksum by `json.trailingIntMember`, a member kept as bytes by `json.intOf`. chronicle no longer scans JSON integers itself or reads them through `std.json`. A JSON integer written `-0` is now read as 0 where it was refused.
- Pins strand 0.10.4.

## [0.7.4] - 2026-10-14

### Changed

- Pins aegis 0.1.6, airlock 0.3.3, strand 0.10.0, warp 0.3.1.

## [0.7.3] - 2026-10-13

### Fixed

- A journal's directory created by a writer's open was not made durable: an append
  that returned under `Sync.always` could be lost with the directory a power cut
  forgot. The directory and every parent the open creates are made durable through
  airlock's `makePath`, as a backup's destination is; `open` can fail with airlock's
  `MakePathError`.
- A compaction, a truncation, a retention drop or an open finishing an interrupted
  compaction removed several segments and synced the directory once: removals the
  disk may keep in any order could leave a hole, and the next open failed with
  `DiscontinuousSeq`. Each removal is made durable before the next.

## [0.7.2] - 2026-10-13

### Changed

- The tests take shakedown as bay gives it, with no `.aegis = .consumer` or `useAegis` binding: bay gives a graph one aegis, so shakedown's is this package's.

## [0.7.1] - 2026-10-12

### Changed

- Pins strand 0.8.1, airlock 0.2.1, aegis 0.1.1, preflight 0.3.4 and shakedown 0.2.6.

## [0.7.0] - 2026-10-12

### Breaking

- The tests build airlock's seam on chronicle's own shakedown (airlock 0.2.0's `testing`).
- chronicle is developed with [bay](https://github.com/pedronaugusto/bay): preflight and shakedown are dev dependencies, and the tests, examples, checks and benchmarks are the development build's (`bay test`, `bay check`, `bay bench`). chronicle ships with aegis, warp, strand and airlock; what a project that depends on it builds is unchanged. strand and airlock are pinned to the revisions developed with bay.
- Events are strand's JSON types. strand has one API now, and chronicle writes and
  reads each record with `strand.json`: an event's own meaning is a
  `strandSerialize` and `strandDeserialize` pair where it was `jsonStringify` and
  `jsonParse`, which strand no longer reads; an event of any shape, and an
  `unknown` arm, is a `strand.json.Value` where it was a `std.json.Value`; a
  `migrate` hook reads the old shape with `strand.json.parseLeaky(Old, arena,
  event.bytes, .{})` where it called `event.parse`; and `copySince` copies events
  with strand's checked `core.cloneLeaky`. Text in an event must be UTF-8: an event
  holding bytes that are not is refused with `error.NotRoundTrippable`, where they
  were written as an array of numbers. A codec that refuses to write an event is
  `error.NotRoundTrippable` too. The lines are the bytes they were: a journal
  written before reads back and is written again byte for byte.
- chronicle requires Zig 0.17.0, and builds against strand c37ca7a, strand's Zig 0.17 line, and [airlock](https://github.com/pedronaugusto/airlock) 652b0e4, which makes every sync, atomic replace and backup batch.
- `close` is `finish`, and `CloseError` is `FinishError`. `finish` flushes the active segment, trims what was reserved past its records, syncs it and seals its index as `close` did, and leaves the journal open whether it succeeds or not: `deinit` is still owed, so `finish` sits beside `defer journal.deinit(io)`, and an append after it carries on. `close` released the journal even when it failed.
- `subscribeFrom` and `subscribeAllFrom` refuse a cursor below `oldestSeq() - 1` with `error.HistoryDropped` and register nothing, so a fold restored from a snapshot older than a `compact` or `dropSegmentsBefore` is told it would skip records. A cursor of zero still means everything the log holds.
- tailer names are lowercase letters, digits, `-` and `_`. On a filesystem that folds case, as macOS and Windows do by default, two names differing only in case shared one cursor file.
- `readers` takes the allocator its list is owned through, as `copySince` does. `Snapshot.deinit()` frees a snapshot's state, through the allocator `openWithSnapshot` was given, which the snapshot keeps.
- `appendAll` takes a `Commit`. `.group` is what it did: one sync, and a crash may leave a prefix. `.atomic` writes the batch's first and last sequence numbers (`"bf"`, `"bl"`) into each of its records and keeps it in one segment; an open drops a batch the log ends inside whole, as it drops a torn line, a reader beside the writer reads a batch once it is whole, and a walk refuses a batch that does not run from its first record to its last with `error.BrokenBatch`.
- `Flush` is airlock's `Reached`, what a sync reached, and `flush` is `.full` on every platform (`Reached.expected(.full)`), replacing `.full_fsync`, `.fsync` and `.flush_buffers`. `Status.flushed` is what the records' last sync reached: `.data` for a write into reserved space on Linux and Windows, and `.written` on a macOS filesystem that declines `F_FULLFSYNC`.
- Errors carry airlock's names: `BackupError` gains airlock's batch errors, `PublishedNotDurable` among them; `SnapshotError` and a tailer's `commit` take airlock's `WriteFileError` (`PublishedNotDurable`, `Busy`) in place of the rename and delete errors; `CompactError` gains airlock's create and commit errors; `OpenError` gains `airlock.PruneError`.
- `copySince` and `readers` return opaque `*Batch` and `*Readers` owners; replace direct fields with `records()`, `complete()` and `items()`, keep their pointers instead of values, and release each owner exactly once before its allocator.
- Journal, Replay and Tailer are opaque managed owners returned by pointer, including `Opened.journal`; keep their pointers, use methods to observe state (`Tailer.name()` borrows its name), and release each owner exactly once before its allocator, with replays and tailers released before their journal.
- `copySince` copies events without calling their codecs again, preserving Raw bytes and dynamic values; events must be finite trees of plain data and `CopyError` no longer includes `NotRoundTrippable`.
- pin strand at `3e5c57e40aedfc9b84171a4e9d2f4ee0e04feeb0`; `Raw.encode` adds `WriteFailed`, byte vectors accept strings and arrays, and framing bounds count payload bytes.
- `Tailer.cursor(io)` observes the committed cursor under the journal lock, replacing the mutable `Tailer.cursor` field.
- `openedWith(io)` returns the `Options` the journal was opened with, under the journal lock, replacing the public `options` field.
- `status(io)` returns a locked `Status` observation in place of the mutable `persistence_failed` and `dropped_bytes` fields.
- `oldestSeq(io)` and `segmentCount(io)` take the journal lock and return a cancelable observation of its inventory.
- `waitPast` returns the newest sequence number; `copySince(gpa, io, cursor)` replaces `records`, `since` and `Window` with an owned `Batch`, including every event reference, released with `deinit`.
- the `migrate` hook takes an allocator and the record's
  event as its bytes:
  `fn (arena: Allocator, from_version: u32, event: chronicle.Raw)`. `event`
  is checked as JSON and is a slice of the record's line, and
  `strand.json.parseLeaky(Old, arena, event.bytes, .{})` reads the old shape as a type, its strings
  borrowed from the line where they need no unescaping; the hook used to be
  handed a `std.json.Value` tree built for it. `arena` is the arena that owns
  the record being built, so what the hook parses and allocates lives as
  long as the record. `examples/migrate.zig` reads version 1 records at
  version 2. An `Event` arm named `unknown` may be a `chronicle.Raw` as well
  as `void` or a `strand.json.Value`, and then holds the older record's event
  as its bytes.
- Sequence numbers, byte counts and record counts are [aegis](https://github.com/pedronaugusto/aegis) types, kept apart so one cannot stand where another is wanted. `chronicle.Seq` is a position in the sequence (equality and an order, no arithmetic; `Seq.fromRaw(n)` and `raw()` cross to a plain integer, and `chronicle.beginning` is the place before the first record), `chronicle.Bytes` a length or offset, `chronicle.Records` a count. Every `u64` sequence number in the API is a `Seq`: the returns of `append`, `appendDeferred`, `appendAll`, `appendIf`, `appendAllIf`, `reconcile`, `lastSeq`, `oldestSeq`, `waitPast`, `backup` and `seqAtOrAfter`; the arguments `cursor`, `seq`, `keep_after_seq` and `Tailer.commit`; `Record.seq`, `Snapshot.seq`, `Expected.last` and `.found`, `Position.cursor` and its `Last`, `Reader.cursor`, `minCursor`, `Stats.oldest_seq` and `newest_seq`, and `segmentName` and `indexName`. `Options.max_segment_bytes`, `max_record_bytes`, `max_snapshot_bytes`, `preallocate_bytes`, `index_interval_bytes`, `tail_bytes`, `write_buffer_size` and `read_buffer_size` are `Bytes`; `max_segment_records` and `tail_records` are `Records`; `Status.dropped_bytes`, `Stats.bytes` and `Position.Last.start` and `.end` are `Bytes`; `Stats.records` and `verify`'s result are `Records`. chronicle adds aegis as a dependency.
- `SequenceExhausted` can also come from `compact` and the log's own numbering, not only from `append`: a record is never numbered past `maxInt(i64)` by any caller.

### Added

- `appendIf` and `appendAllIf` append only while the newest record is still the one the caller expected, as an event store's expected revision; otherwise they return `error.WrongExpectedSeq` with the newest sequence number in `Expected.found`, and write nothing.
- `indexName`, the name of the index file beside a segment, next to `segmentName`, for a caller that removes or inspects it.
- `Replay.rearmAt(io, position)` starts another pass on the same walk. A
  follower keeps one scan buffer, segment storage, line buffer and two record
  arenas across wakes; after the first pass, following one new record in the
  same segment allocates nothing. The position is checked again on every pass,
  with the same `error.StalePosition` contract as `Journal.replayAt`.
- `Journal.replayAt(io, position)` and `Replay.position()`: a walk that
  starts where an earlier one stopped. A reader that follows a log keeps the
  `chronicle.Position` its last pass ended at — the last record it read,
  its segment, its offsets and its checksum — and the next pass opens that
  file at that offset instead of seeking by its cursor and reading forward
  to it. The record the position names is read back first; a position into
  bytes a `compact`, `truncateAfter` or `dropSegmentsBefore` has changed is
  `error.StalePosition`, never records from the wrong place, and
  `replay(position.cursor)` is the way on. A walk that stops in front of a
  record the writer has not finished hands back a position in front of it.
  A follower waking for one new record in a million-record log: 17.7 µs a
  wake with `replay(cursor)`, 13.2 µs with `replayAt` (best of seven,
  interleaved).
- `appendDeferred(io, at, event)`: a record written, handed to the operating
  system and published at once, and made durable with the next flush of the
  file — an `append` or `appendAll` under `Sync.always`, a rotation, a
  snapshot, a close. Group commit asked for record by record: a process
  crash loses none of them, and a power cut at most the deferred records
  since the last flush, a suffix and never a gap.
- Name the existing replay position and reader replay types as `Journal.Replay.Position` and `Journal.Tailer.Replay` when separating their facades.
- `zig build bench` builds chronicle's own benchmarks in `bench/` (`chronicle-bench`, `work-bench` and `cover-bench`) into `zig-out/bench`, in chronicle's own tree only; CI compiles them.

### Changed

- The Smith fuzz tests are shakedown `check` properties.
- The journal's lock, and the state it guards, are aegis's `BlockingGuarded` over one struct, and `waitPast` waits on aegis's `Condition`; the package's own futex word, waiter count and wake count are gone. Nothing in the API changes. A helper that needs the lock now takes the guarded state, so it cannot be called without it. `waitPast`, `append` and `nudge` measure level with what they were (macOS and Linux, paired runs of the package's own benchmarks), and a reader canceled in the instant an append signals is still canceled.
- A segment file's name is a sequence number from 1 to `maxInt(i64)`; a file named for a larger number, which no record can carry, is no longer read as a segment.
- CRC32C is supplied by [warp](https://github.com/pedronaugusto/warp), pinned at `e607c19`, with runtime CPU dispatch and hardware kernels in baseline builds. Record and index checksum values are unchanged.
- Test lost write answers and cancel-protected writes with shakedown 1bb13e7 faults, replacing the local Io layers; pin preflight 87ff327 for the package contracts.
- A snapshot, a cursor and a compacted segment are written under a temporary name drawn at random (`.chronicle-tmp-` and 26 characters) and renamed into place, so two readers committing the same cursor never write into one temporary. A writer's `open` removes those temporaries once they are an hour old; a `<name>.tmp` left by an earlier version is not touched.
- Windows flushes the directory after a name changes, so a new segment, a compaction, a snapshot and a cursor survive a power cut under their names there too.
- A backup makes its copies durable together: on macOS and Windows a writeout of each file and one flush of the device, where it flushed the device once per file.
- A compaction's rename is retried on Windows while a scanner or indexer holds the segment.
- The fetched package holds the build files, `src` and the three documents; the examples, benchmarks, `ci/` and `.github/` stay in the repository.
- Builds against strand a8c5e83, whose reads reach chronicle's events. An event type that reaches itself is held to 512 levels of arrays and objects, and a record nested deeper reads as `error.CorruptRecord`, where it overflowed the stack. A `Raw` in an event where no value starts is `error.CorruptRecord`, where it panicked. A union event that declares `jsonl_tag` is written and read tagged inside its object (`{"type":"...",...}`).
- `backup` has the filesystem clone a sealed segment where it can (APFS); only indexes and the snapshot were cloned.
- `checksum` runs three CRC32C instruction chains side by side over a buffer of 768 bytes or more and joins them with a shift table; the value is unchanged.
- Sync the journal's directory with `strand.syncDir` rather than a file handle borrowed from it: the same calls as before — `F_FULLFSYNC` on macOS, `fsync` on Linux, nothing on Windows.
- Write a record open and its checksum as a member through strand, and read the envelope's and the segment header's leading integers with strand, rather than trimming a brace and scanning digits here. The bytes on disk are unchanged; a journal written before is read and its records written again byte for byte. A leading integer with a zero in front of its digits, which is not JSON, is no longer read off the bytes and is refused as the parser refuses it.
- A batch with no tail or sink reserves no record storage and holds only one parsed record at a time when round-trip checks are enabled.
- Measured on a million 200-byte events, best of seven runs interleaved
  with the previous release's code: an append without `fsync` from 603,000
  to 745,000 records a second, a replay of all of them from 2.60 to 7.32
  million a second, a replay of the last hundred thousand from 38.4 to
  13.8 ms.
- A record's line is written and read by strand, which is now this
  package's one dependency, pinned by commit. strand writes the bytes
  `std.json` writes and reads what `std.json` reads, and the lines are the
  ones this package wrote before: a journal written by the previous code
  (in `src/testdata`) reads back as the events appended to it, takes new
  records on its chain, and the same events appended today are the same
  lines. Null optionals are still written, as `std.json`'s default has
  it. What that changes:
  - An event kept as a `strand.Raw` — a journal of events carried as their
    bytes — is read back as a slice of its line by strand's own decoder,
    where it went through `std.json`'s scanner a byte at a time.
  - A record holding a whole number written with a fraction or an exponent,
    which `std.json` (Zig 0.16.0) panics on casting, is read as the number
    it is when it fits the event's type and is `error.CorruptRecord` when it
    does not, on every path. `1.8e38` into a `u128` is the number.
  - A line not in the shape this package writes, a record written by hand,
    has its envelope read as its members' bytes rather than as a
    `std.json.Value`, and its event parsed from where it lies in the line
    like any other.
  - Written and read faster than the codec this package carried until now
    (`stringify.zig`, `parse.zig`, gone), whose fast paths and guard went
    to strand.
- An `append` or `appendAll` on a journal that keeps no record — no tail,
  no sink, no round-trip check — allocates nothing once the journal's line
  buffer has grown to the record's size. The line was a fresh allocation
  per record, freed as soon as the log had copied it.
- An append nobody is waiting on no longer makes a system call to wake
  one. `waitPast` counts itself in under the journal's lock before it
  sleeps, and a record or a nudge asks the operating system to wake
  readers only when one has; every `append` used to pay for a futex wake
  whether anyone waited or not.
- A sync is strand's (`strand.syncFile`): the same calls — `F_FULLFSYNC` on
  Darwin, `fsync` or `fdatasync` on Linux as the write needs, the system's
  flush on Windows — with two differences where the copy here had drifted.
  An interrupted `F_FULLFSYNC` or `fdatasync` is made again; it used to be
  answered with a plain `fsync`, a weaker call, and so was any failure the
  code did not name. Now a failure is reported, and only a filesystem that
  declines the stronger call gets `fsync`. Which directory a backup is
  going to is asked of strand's `FileId`, which is this package's directory
  identity moved there.
- A segment's lines are framed by strand's `LineReader` and `Tail`, where
  the segment store had readers of its own: a replay's walk, the scan an
  open makes of the newest segment, the read of a segment's first line and
  the search for its last. The store keeps only what is a segment's own —
  its first line, the space reserved after its records, the bound on a
  record — and every line keeps every byte before its newline, a `\r`
  included, since the checksum covers them all. A line whole in the read
  buffer is handed to the replay where it lies instead of being copied out
  of it, and the last line of a segment is found reading back a block at a
  time instead of reading a window twice as large again at each step.
- `backup` knows its own directory by what the filesystem calls it — device
  and inode on POSIX, volume serial and file id on Windows — and no longer by
  its resolved path. A destination that reaches the journal's directory
  through a symbolic link or a bind mount is refused with `BackupInPlace`;
  the check allocates nothing, and `BackupError` carries `Io.File.StatError`
  where it carried the errors of resolving a path. A destination that is
  itself a symbolic link to a directory is now that directory, where it was
  refused with `NotDir`.
- Pins aegis 0.1.0, airlock 0.2.0, warp 0.2.0 and strand 0.8.0.

### Fixed

- An index whose header counts more records than the sequence can number (a flipped bit in a word the entries' checksum does not cover) overflowed `base + count - 1` while the journal opened, trapping in Debug and ReleaseSafe and wrapping in ReleaseFast to a segment that ended before it began. It is a stale cache now and is rebuilt.
- `zig build bench` stopped at the raw-event workloads of the default run with `StreamTooLong`: the input they read, 200 MB at a million records, was limited to 64 MiB. The benchmark reads the whole file it is given.
- An index whose last entry names an offset past the end of its segment, with the checksum over the entries made to agree, resumed the active segment's index and stopped a later append on an assertion in Debug and ReleaseSafe. It is a stale cache now and is rebuilt.
- `preallocate_bytes` as large as a number can be (`maxInt(u64)`, meaning "reserve to the limit") overflowed the sum of the segment, the record and the reservation on the first append. The reservation is cut to `max_segment_bytes`, as it always was for any other size.
- A file in the journal's directory named like a segment for a number past `maxInt(i64)` (`18446744073709551615.log`) failed the open with `error.DiscontinuousSeq`; it is ignored, as every other name that is not a segment's is.
- A backup on a filesystem that clones (APFS) synced none of the segments it cloned; they are now made durable with the copies.
- A project that depends on chronicle builds: `build.zig` reaches the lazy `preflight` dependency through `b.lazyImport`, and only in chronicle's own tree.
- A batch refused part-way (`RecordTooLarge`, `NotRoundTrippable`) is taken back to where it started, without a rescan. Records longer than the write buffer had already reached the file; the journal latched as failed, and a reopen or `reconcile` returned them as committed.
- `append` parses its round trip with the options every read uses. An event that writes a member it does not read back is refused with `NotRoundTrippable`; it was written, and verify, replay and every open then refused the journal.
- `reconcile` and `refresh` hand the records they find after the newest one the journal knew to every subscribed sink, and wake every `waitPast`. A fold missed the record that survived a failed write, and a `.read` journal's waiters slept through a `refresh` until a `nudge`.
- `truncateAfter` removes a snapshot taken after the cut before cutting. Appends that passed the snapshot's number again made `openWithSnapshot` restore state folded from history that no longer exists.
- Under `on_truncated = .drop`, `open` drops a final record that kept its newline but not all of its bytes (a zero byte, or a checksum that does not match), as a power cut can leave it, and counts it in `dropped_bytes`. It refused the journal with `ChecksumMismatch`. Damage before the final record is still refused.
- A `.read` open of a journal whose writer has created the first segment and not yet written its header finds it empty; it was `UnsupportedFormat`.
- Handle cleanup failures explicitly and propagate record-header flush failures.
- `readers` and `minCursor` leave out a reader whose cursor file is deleted between the directory listing and its read, as a `forget` from another process can do; it was listed at cursor 0, which held every record back from retention.
- An open that refuses the log closes the index file it was reading; each such refusal used to keep one descriptor open.
- An empty segment with segments after it is refused as `UnsupportedFormat` and left in place. Only the newest can be a rotation that crashed before its header; open removed one in the middle as if it were, and then refused the log anyway.
- A record's checksum is read only as a JSON integer: one written with a `0` in front of its digits made a line that is not JSON, and it was accepted as a record and handed out as its bytes.
- A file in the journal's directory is a segment or an index only under the twenty digits its name is written with. A name with a sign or a `_` among them, which `parseInt` reads as the same number, was taken for a second copy of that segment, and an open deleted the real one.
- A zero read-buffer size uses the one byte needed for lookahead, so opening, replaying and backing up a journal make progress instead of aborting.
- The record byte limit counts the exact encoded line and checksum, so a record at the ceiling is accepted and one above it is refused before any file write.
- Encoding keeps its allocation-failure cause with its writer, so a custom stringify refusal returns `WriteFailed` rather than `OutOfMemory` without latching persistence failure.
- A rotation reserves segment inventory before changing files, so allocation failure cannot publish an active file with no matching segment owner.
- Segment-header, timestamp and back-link probes propagate allocation failure instead of treating valid bytes as missing or corrupt metadata.
- A torn-header recovery closes the files of its first attempt before restarting, so a failed replacement releases each file only once.
- The shared document reader preserves read-bound failures, so an oversized stored snapshot returns `SnapshotTooLarge` while an oversized cursor remains `CorruptCursor`.
- A replay keeps its record arena at a stable address, so a returned or moved walk preserves allocator contexts retained by its last event.
- Opening, snapshot restoration and final release observe and change journal state under its lock, including cleanup after an error.
- A positioned replay initializes under the journal lock, and independent readers own the decoding configuration and allocator they need without observing journal fields between calls.
- Tail records and staged writes keep their arenas at stable addresses, so allocator contexts retained by events survive publication, growth and eviction.
- An owned batch keeps its arena at a stable address, so allocator contexts retained by managed JSON containers survive returning and moving the batch.
- A read-only tail rebuild reads only the complete boundaries its inventory measured, so an external append cannot make a healthy journal look discontinuous.
- Replacing a backup owns its old-file inventory in one temporary arena, so a failed insertion cannot leak a copied filename.
- `replay`, `verify` and `Tailer.replay` choose their scans under the journal lock, so writers and other readers cannot race the segment inventory or shared index state.
- Opening or refreshing a journal works when the tail byte limit keeps no record; sequence continuity is checked by the walk, independent of cache eviction.
- A rebuilt tail is published only after the whole pass succeeds; a failed refresh leaves no partial batch claiming to be complete.
- A tail entry owns its record and arena together, so a refresh that runs out of memory cannot leave an unowned record behind.
- One reader for a record's envelope and a segment's first line, where the
  journal and the segment store each had their own: the shape this package
  writes read off the bytes, any other shape read by strand as its members'
  bytes, an integer only where it is written as one. The segment store's
  reader of a record's back-link found the first `,"p":` anywhere in the
  line; a record written by hand with its event before its envelope, and a
  member named `p` in its event, read the event's. It reads the envelope's.
- A cancel that lands on a write is no longer a failed write. `append`,
  `appendAll`, `snapshot`, `compact`, `truncateAfter`, `dropSegmentsBefore`,
  `reconcile`, `refresh`, `close` and `deinit` block the task's cancelation
  once they hold the lock, so a record a cancel reached mid-write is written
  and published whole, and the journal is not latched as though the disk had
  refused it; the cancel is reported by the task's next cancelation point. A
  cancel while one of them waits for the lock still returns `error.Canceled`
  with nothing written.
- A reader canceled as a record or a nudge arrives is canceled. `waitPast`
  waited on an `Io.Condition`, and Zig 0.16.0's condition lets a broadcast
  swallow a cancel that lands in the same instant: the wait takes the
  broadcast, returns without `error.Canceled`, and the cancel is gone, so
  the reader's next wait never returned and whatever canceled it waited on
  it. `waitPast` now waits on a futex word the appends and nudges bump, and
  returns `error.Canceled` whichever wins.
- A cancel that lands on an index read is a cancel. The lookups an index
  only speeds up — where a walk starts, `seqAtOrAfter`, a clean open's
  inspection, resuming an index — took any failed read as "no index" and
  went on without it, a cancel included: the cancel was spent, the walk
  carried on, and the task's next wait could not be canceled. They return
  `error.Canceled` now (a clean open's inspection tasks put it back for
  their caller), and a canceled rebuild no longer marks a segment as
  having no index.

## [0.6.0] - 2026-09-20

A clean reopen proved rather than scanned, an append that costs one
allocation, and the crash and backup cases a second reading found.

### Changed

- Under `sync = .never`, sealing a segment's index and starting a new segment no longer flush to the drive: the index is held to the log's own level, and an index a power cut left ahead of its segment is checked against the segment and rebuilt on the next open, as before.
- `append` writes a record's envelope by hand into the one buffer that becomes the stored bytes, sized from the record before it, so a record costs one allocation instead of three and no copy; the bytes are unchanged.
- Clean reopening a million-record journal is 5.6 times faster, measured from 5.768 ms to 1.035 ms, by proving clean indexes without scanning the newest segment.
- The memory contract now names the fixed metadata held per segment.

### Fixed

- Backup stops when it cannot prove the destination differs from the source.
- Dropping segments evicts the same records from the in-memory tail.
- A snapshot newer than a truncated log is ignored instead of restoring rolled-back state.
- Replay anchors each segment to the base sequence and chain root in its header.
- Indexed replay checks the cursor record before accepting its successor.
- Directory writeback failures are returned instead of treated as success.
- `close` reports final flush and sync failures; `deinit` remains a best-effort fallback.
- A read-only backup refreshes rotations and omits a snapshot it cannot freeze with the log.
- Snapshot publication durably follows every record it describes under every sync policy.
- Reusing a backup destination removes segment, index and snapshot files absent from the source.
- Read-only replay stops at a live writer's zero-filled reservation even when it exceeds the record limit.
- Segment headers are recognized when they span multiple read-buffer chunks.
- An index interval wider than its on-disk field returns `error.IndexIntervalTooLarge`.
- Writing a snapshot enforces the same size limit used to read it.
- `reconcile` reports what survived an indeterminate append failure and clears the write latch.
- Falling back from a sealed index closes the abandoned file handle.
- Empty compacted logs report both sequence bounds as zero in `stats`.
- Interrupted compaction and segment creation recover after a writer is killed at an operation boundary.
- A compaction killed after its rename no longer leaves the segments before the cut standing as a hole in front of the rewrite; the next open removes them with the segment it replaced.

## [0.5.0] - 2026-09-19

A log whose records say what they are and what came before them, a durable
write that is durable on the platform it runs on, and an index that proves
itself. **A 0.4.0 journal does not open**: the framing carries its version
now, and a file without one is refused by name rather than read as though it
were this one. Replay an old journal into a new directory.

### Breaking

- **A segment file starts with a line saying what it is.**
  `{"chronicle":1,"base":<u64>,"root":<u32>}` — the framing version, the
  sequence number the file starts at, and the number its first record links
  back to. A `.log` whose first line is not one is `error.UnsupportedFormat`.
  A zero-byte one is a segment whose creation did not finish, and the next
  open writes the line again.
- **Every record carries the checksum of the record before it.** A line is
  `{"seq","at","v","p","ev","c"}` where `p` is the previous record's `c`, and
  the first record in a file carries the file's root. A record spliced in from
  somewhere else, or left over from an earlier life of a file, is
  `error.BrokenChain` rather than a fold that is quietly wrong. The chain runs
  across a rotation and across a compaction, because the records do; a file
  whose predecessors have been dropped gets a random root, so nothing links
  onto it by accident. `chronicle.checksum` is unchanged and still covers one
  line on its own, because the link is inside the line.
- **The index is version 3.** A ninety-six byte header with thirty-six spare
  bytes in it, naming the segment and its record count as well as its length,
  saying whether the timestamps rise, and carrying a checksum of the entries —
  so an index proves itself against the header rather than by reading the
  segment's last record back. Entries are twenty-four bytes and name their
  record, which is what lets there be fewer of them than there are records.
  An index in an older format reads as stale and is rebuilt, as it always has.
- **`Options.index_interval_bytes`, 4096 by default.** One entry per 4096
  bytes of segment instead of one per record: a fortieth of the size, with a
  walk of at most one interval after the seek. Zero is one entry per record,
  which is what 0.4.0 wrote.
- **The snapshot and a reader's cursor carry `fmt`.** `{"fmt":1,"seq":…}`. A
  version this package does not know is `error.UnsupportedFormat` rather than
  a starting point that is quietly wrong.
- **`Options.max_record_bytes`, one mebibyte by default.** `append` refuses a
  longer line and a read refuses a segment with no newline within that many
  bytes, so a damaged segment is not taken into memory whole to find out it
  holds no record. `AppendError` gains `RecordTooLarge`.
- **`Options.verify_round_trip`, false by default.** `append` used to parse
  every record back out of the bytes it had just written, a third of what an
  append costs, even where nothing would read the record. It still does so
  wherever something will — a tail, a sink — because that is what makes an
  `Event` whose slices point at a stack buffer safe to append; where nothing
  will, this is how to ask for the check and the `NotRoundTrippable` answer
  anyway.
- **`chronicle.segmentName` returns a zero-terminated array**, because a copy
  now goes to the operating system by name.
- **`Stats.bytes` counts records**, not the line at the head of each segment.

### Added

- **`subscribeAll(io, sinks)` and `subscribeAllFrom(io, sinks, cursor)`.**
  Five folds subscribed one at a time read the log five times. One pass fed to
  all of them costs what one fold costs — the extra callbacks per record are
  free beside the decode — and it is one call under one lock, so a record
  appended beside it lands in all of them or in none. Measured 1238 ms against
  248 ms for five folds over a million records, where one fold is 246 ms.
- **`unsubscribe(io, sink)`.** A fold could only ever be added. A reconnecting
  client's fold is dropped when the client goes.
- **`readers(io)` and `minCursor(io)`.** Every named reader that has committed
  a cursor beside the log, and the lowest number any of them is past — which
  is what retention needs and had no way to find out.
- **The checksum goes through the instruction for it.** aarch64 and x86-64
  have both had one for this polynomial since 2011, behind the target's
  features, with the table where the machine has none. The same number:
  127 ns per record before, 3.0 ns after, and 0.43 GB/s against 9.6 GB/s over
  a large buffer. A replay of a million records measured 0.888 s before and
  0.248 s after, which is this and the parse together.
- **`Options.preallocate_bytes`, zero by default.** The active segment is kept
  zero-filled that far ahead of its records, so an append writes into space the
  file already has rather than extending it — which is what makes the cheaper
  flush sufficient on the platforms that have one. A rotation and a close cut
  the reservation back. A run of zeros at the end of a segment is therefore
  space a writer reserved and never filled, not a record it did not finish: a
  record can hold no zero byte, so the repair pass counts the bytes up to the
  last one that is not zero and leaves the rest to the next append.
- **`Options.max_snapshot_bytes`, sixty-four mebibytes by default.** What is
  in a snapshot is the caller's fold, so how large one may be is the caller's
  number. A larger one is `error.SnapshotTooLarge` instead of an unbounded
  read.
- **A backup asks the filesystem to copy the bytes.** A sealed segment is
  bytes that will never change again: Darwin shares their extents, Linux hands
  the copy to the filesystem. Every call may say no — a filesystem that will
  not share, a kernel without it, two directories on different mounts — and
  the answer is then the byte copy, so the copy that lands is the same either
  way.
- **A batch does not have to fit in memory first.** `appendAll` serialises each
  record as it stages it and keeps only the ones something will read, so a
  journal with no tail and no sink holds one line at a time however long the
  batch. A record the journal cannot form takes back the lines already staged,
  so a refused batch leaves the log exactly as it was.
- **A lookup by time bisects where it can.** The index says whether the
  timestamps in a segment rise; where they do, `seqAtOrAfter` halves the
  entries instead of reading them. Measured 444 µs before and 34 µs after.
  Where they do not, it is the search it always was.
- **Two more fuzz targets, and one that fuzzes the calls.** One over an
  arbitrary `.cursor` file, the one file whose contents come from outside the
  log; one over an arbitrary first line of a segment; and one that drives a
  random run of `append`, `appendAll`, `compact`, `truncateAfter`,
  `dropSegmentsBefore`, `backup` and `snapshot`, cuts the newest segment at a
  random byte, and asserts the invariant every promise rests on — a continuous
  prefix, every checksum good, every record linked to the one before it, no
  record that was never acknowledged, and a next append that takes the next
  number.
- **The numbers are tests.** A seek into the newest segment against one into a
  sealed segment, an open against the same open with the index deleted, five
  folds against one, and the rates an append and a replayed record run at.
  Nothing in the suite would have caught the seek regression above; these
  would.

### Fixed

- **A seek into the segment being written to scanned it.** The active
  segment's index file was created write-only, so the live-index fast path
  could never read a byte back and every seek into the newest segment fell
  through to a scan. Measured 27 070 µs before and 34 µs after, over a
  million records.
- **`.always` did not survive a power cut on macOS.** `fsync` there returns
  once the bytes are in the drive's write cache. A durable write now goes
  through `fcntl(F_FULLFSYNC)` on Darwin, which asks the drive to flush its
  media, and through `fdatasync` on Linux when the write went into space the
  file already had. The cost is real and was being hidden: an `append` at
  `.always` measured 28 µs before and four to six milliseconds after on this
  machine, which is what a media flush costs on a consumer drive. `appendAll`
  is how to pay it once for many records, and `chronicle.flush` names the call
  this platform makes.
- **A clean close left an index nothing took.** `deinit` sealed the active
  segment's index with the exact length it described and `open` then truncated
  it and scanned the segment again. Opening a million-record log measured
  69 ms before and under ten after.
- **`replay()` could write.** It is public and takes no lock, and it could
  reach the index rebuild — creating and filling a file, and flushing the
  active segment's index writer, while another task was inside `append`. A
  walk now reads an index that is there and otherwise starts at the segment's
  first record; `open`, `refresh`, `subscribe` and `seqAtOrAfter` hold the
  lock and are what build one.
- **A cursor of every one overflowed.** `replay(maxInt(u64))`, which a
  `.cursor` file can ask for, added one to it. Found by the new
  crash-consistency fuzz target on its first run.

## [0.4.0] - 2026-09-14

### Breaking

Only the index sidecar: no journal needs converting and no record changes.

- **The index format is version 2.** An index now carries a timestamp beside
  every byte offset, and its header carries the lowest and highest timestamp in
  the segment, which is what `seqAtOrAfter` needs to skip a whole segment
  exactly rather than by assuming the timestamps rise with the sequence
  numbers. The header grows from sixteen bytes to thirty-two and each entry
  from eight to sixteen. **Old journals open unchanged**: an index in the older
  format reads as stale, exactly as a missing or mismatched one does, and is
  rebuilt from its segment the first time something asks for it. An index has
  never been anything but a cache, and this is what that has always meant.
  Anything reading a `.idx` file with something other than this package has to
  be taught the new shape; README.md states it byte for byte.

### Added

- **`appendAll(io, entries)`.** Write a batch of records under one `fsync`
  instead of one each, and get back the sequence number of the last. It is
  group commit and not a transaction, and says so: a crash inside the batch
  leaves a prefix of it on the disk, with a torn final line at worst, which is
  the same shape a crash inside a single `append` leaves and is repaired the
  same way. Nothing is published until the bytes are durable, so a sink still
  never sees a record the disk does not have. `Entry` is the pair `append`
  takes as two arguments.

- **`Tailer`.** A named reader whose cursor lives in `<path>/<name>.cursor`,
  beside the log: `tailer(io, name)` reads back the number that name last
  committed, `Tailer.replay` walks from it, `Tailer.commit` moves it, and
  `Tailer.forget` removes the file. The cursor is written to a neighbouring
  file and renamed into place, so a crash leaves either the whole old number
  or the whole new one. It is the one file a journal opened with
  `Options.access = .read` writes: still nothing to the log, so a named reader
  is safe beside the writer and beside every other named reader.

- **`seqAtOrAfter(io, at)`.** The lowest sequence number whose record is
  stamped at or after a given moment, or null when none is. It is a search and
  not a bisection, because nothing makes a caller pass its timestamps in
  order: every segment whose highest timestamp reaches the moment is looked
  inside, oldest first, and one whose highest is below it is skipped without
  its file being opened. A sealed segment is answered from its index; the
  active one, whose index is not sealed yet, is walked, and only when its own
  timestamps say a record could be in there.

- **`backup(io, dest)`.** Copy the journal into another directory while it is
  running, and get back the newest sequence number the copy holds. Every
  sealed segment goes whole, the newest one goes up to its last complete
  record *at the moment of the call* — its length measured and its newlines
  walked there and then, not taken from what this process last read — the
  sealed indexes go with their segments, and the snapshot goes first so that
  it can never name a record the copy does not hold. So the copy is a prefix
  of the log and opens as a journal of its own. The lock is not copied, nor
  are the cursor files of named readers: those belong to the readers of the
  directory being copied. A destination that is the journal's own directory
  is `error.BackupInPlace` rather than a log copied over itself.

### Changed

- **`snapshot_temporary_name` is gone** from `src/journal/log.zig`, where it named the
  file a snapshot is written to before it is renamed into place. It was never
  re-exported from the package root.

### Fixed

- **A walk over a log another process is appending to could hand back half a
  record.** A scan that ran out of file part-way through a record asked the
  reader for the byte after what it had streamed, and took *a* byte for the
  newline that ends a record. A writer that appended in between made that byte
  the rest of the record, so the walk returned a truncated line as if it were
  whole and was one byte out for every record after it — `error.CorruptRecord`
  or `error.ChecksumMismatch` from a log that was never damaged. The byte is
  now compared against the newline rather than counted, so a record that was
  not finished when the walk reached it is the end of the walk, which is what
  `Options.access = .read` has always promised. Nothing on the disk was ever
  wrong, so nothing needs repairing.

## [0.3.0] - 2026-09-14

A record that can say whether it is still the record that was written, and a
durability setting that says what it is buying. 0.2.0 detected a torn tail and
nothing else: a byte that changed after the fact produced a line that parsed,
an event that type-checked and a fold that was quietly wrong.

### Breaking

- **`Options.fsync: bool` is now `Options.sync: Sync`**, one of `.always`,
  `.on_segment` or `.never`. `fsync = true` is `.always`, which is the default,
  and `fsync = false` is `.never`. The level in between is new: `fsync` when a
  segment is sealed and when the journal is closed, which survives a kill but
  not a power cut. README.md states the promise and the cost of each in a
  table, because a durability knob without one is a knob.
- **Records carry a checksum.** A line written by 0.3.0 ends `,"c":<u32>}`
  where `c` is the CRC32C of everything before it. The format is still one
  JSON object per line, still readable with whatever reads lines. **Old journals open
  unchanged**: a record with no `c` has nothing to check and is read exactly as
  it was, so a 0.2.0 directory needs no conversion and gains checksums as it is
  appended to. A 0.3.0 journal read by 0.2.0 is also fine, since the extra
  member is ignored on the way in.
- **`ReadError` has a new arm, `ChecksumMismatch`**, separate from
  `CorruptRecord` because the two say different things: one line is not a
  record, the other is a record that is not the one that was written.

### Added

- **A verified read path.** Every path that turns a line into a record checks
  the checksum before parsing the event — `open`, `replay`, `subscribe`.
  `chronicle.checksum` is the same function, public, so a segment can be
  checked by something that is not this package.
- **`Options.verify`.** `.quick`, the default, reads the newest segment and one
  line of each older one, as `open` always has. `.full` reads every record of
  every segment through every check, which costs the log instead of one
  segment. `verify(io)` runs the same pass on demand and reports how many
  records it read.
- **`truncateAfter(io, seq)`.** Drop every record after `seq`, so `lastSeq`
  becomes `seq` and the next `append` is `seq + 1`. Whole segments past the cut
  are unlinked newest first and the segment holding the cut is shortened to the
  record boundary, so every state the directory passes through is a log that
  opens — one that may still hold records the call was asked to drop, which is
  why calling it again is the answer to a crash inside it. It is the one call
  that moves the sequence backwards, and it says so.
- **`stats(io)`.** Segments, records, bytes, and the oldest and newest sequence
  numbers, read off what the journal already knows: no file is opened and
  nothing is scanned.

## [0.2.0] - 2026-09-13

The log a daemon runs on for a year, rather than one that must fit in memory.
0.1.0 read the whole file at `open` and kept every record there, took no lock,
and had one file with no way to shed the front of it; every limit below was a
reason not to use it in the place it was written for.

### Breaking

All of it in the same direction: what used to be a file is now a directory of
segments.

- **The package is called `chronicle`.** `@import("zjournal")` becomes
  `@import("chronicle")`, `src/zjournal.zig` becomes `src/chronicle.zig`, and
  the dependency name in `build.zig.zon` changes with them. Nothing else about
  the name means anything: the type is still `Journal(Event)`.
- **`path` names a directory.** `open(gpa, io, "ledger")` creates and owns
  `ledger/`, holding `lock`, the segments, their indexes and `snapshot`. A
  0.1.0 journal is a file where 0.2.0 expects a directory, so it is not read;
  replay it into a new one, or point the new path somewhere else.
- **`records()` and `since(cursor)` return a `Window`, not a slice.** A journal
  longer than memory cannot hand out its history, so what it hands out says so:
  `Window.records` is the tail, and `Window.complete` is false when the cursor
  reaches back further than the tail does. `waitPast` returns one too.
- **A record from the tail lasts until the tail releases it**, which the next
  `append` may do, rather than until the next `compact`. A record from a
  `Replay` lasts until the next `next`, and one handed to a `Sink` lasts for
  the call. The arena that used to make every slice live until `compact` is
  gone, because it was the thing that made memory grow with the log.
- **`Snapshot.state` belongs to the caller** and is freed with the allocator
  `openWithSnapshot` was given, for the same reason.
- **`compact` no longer keeps the newest record.** It does not have to: a
  segment is named for the record that will go into it, so a log compacted to
  nothing still knows where the sequence got to. `compact(io, lastSeq)` now
  leaves an empty log whose next `append` continues.
- **`snapshot_suffix` and `compact_suffix` are gone**, replaced by
  `lock_name`, `snapshot_name`, `segment_extension`, `index_extension` and
  `segmentName`.
- **`fail_compact_before_rename` is gone.** The crash it simulated is made on
  the disk now — the suite writes the two segments a compaction leaves when it
  dies between its rename and its unlink, and opens that — so the seam does not
  have to exist in the package to be tested.

### Added

- **Streaming reads.** `open` reads the newest segment and one line of each
  older one. `replay(io, cursor)` walks the log from the disk holding one
  record and one read buffer, and `subscribe` is built on it, so a fold over a
  history longer than memory costs the largest record and not the history.
- **Segments.** The log rotates at `Options.max_segment_bytes` or
  `Options.max_segment_records` into files named after the record they start
  with, zero-padded to twenty digits so the directory sorts in sequence order.
  The reader walks them in order; `segmentCount` says how many there are.
- **An index.** A sidecar of one byte offset per record, so `since` and
  `replay` on an old cursor are a seek rather than a scan. It is a cache and is
  checked as one, against the segment length it names and against the sequence
  number of the record at its last offset; anything that disagrees is rebuilt.
- **An advisory lock.** A writer holds one on `<path>/lock` for as long as it
  is open, so a second writer gets `error.Locked` instead of interleaving
  half-records. `Options.access = .read` takes no lock and writes nothing at
  all, which is what makes a reader safe beside a live writer; `refresh` is how
  it picks up segments the writer has added since.
- **Retention you ask for.** `dropSegmentsBefore(io, seq)` unlinks the whole
  segments a snapshot covers, one `unlink` each, without rewriting anything and
  without ever touching the segment being written to. Nothing drops history on
  your behalf.
- **A fourth durability promise.** The journal's directory is `fsync`ed after a
  file in it is created, renamed or removed, so a power cut cannot leave a file
  whose contents reached the disk but whose name did not. Windows has no
  equivalent and README.md says so.
- **Bounded memory, stated.** `Options.tail_records` and `Options.tail_bytes`
  size what is kept parsed; `Options.read_buffer_size` sizes what a read
  streams through. Nothing else grows with the log.
- **`ci/linux.sh` and `ci/linux.Dockerfile`.** The suite in Debug and
  ReleaseSafe on Linux, in a container, from a machine that is not one —
  because a lock, a rename and a directory `fsync` are exactly the things that
  differ between kernels.

## [0.1.0] - 2026-09-13

First release. `Journal(Event)` over any type `std.json` can write and read
back.

### Added

- One JSON object per line — `seq`, `at`, `v`, `ev` — read back into records
  that keep both the parsed event and the exact bytes it was stored as, so a
  consumer can forward the durable form without re-encoding and `compact` can
  copy a record it could not have re-serialised.
- The crash cases as named outcomes rather than as behaviour: a sequence that
  continues across restarts, an unterminated final line detected and repaired
  with the dropped byte count reported, `error.NewerSchema` and
  `error.OlderSchema` for drift in either direction, a `migrate` hook and an
  `unknown` arm for the older side, and a persistence failure latched for the
  life of the journal so no reader can see a record the disk does not have.
- Sinks that receive the records already on disk and then every record
  appended, so one fold is built the same way from either.
- Snapshots and compaction, both written to a neighbouring file and renamed
  into place; compaction always keeps the newest record, because a journal
  compacted to empty would start counting from one again.
- Every file operation and the wait primitive through `std.Io`, so the suite
  runs on `std.testing.io` and the package runs on a threaded one.
- Fuzz tests over arbitrary journal and snapshot file contents, because the
  file shapes this package exists to survive are the ones nobody chose.

[Unreleased]: https://github.com/pedronaugusto/chronicle/compare/v0.16.0...HEAD
[0.16.0]: https://github.com/pedronaugusto/chronicle/compare/v0.15.0...v0.16.0
[0.15.0]: https://github.com/pedronaugusto/chronicle/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/pedronaugusto/chronicle/compare/v0.13.1...v0.14.0
[0.11.0]: https://github.com/pedronaugusto/chronicle/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/pedronaugusto/chronicle/compare/v0.9.6...v0.10.0
[0.9.6]: https://github.com/pedronaugusto/chronicle/compare/v0.9.5...v0.9.6
[0.9.5]: https://github.com/pedronaugusto/chronicle/compare/v0.9.4...v0.9.5
[0.9.4]: https://github.com/pedronaugusto/chronicle/compare/v0.9.3...v0.9.4
[0.9.3]: https://github.com/pedronaugusto/chronicle/compare/v0.7.6...v0.9.3
[0.7.6]: https://github.com/pedronaugusto/chronicle/compare/v0.7.3...v0.7.6
[0.7.3]: https://github.com/pedronaugusto/chronicle/compare/v0.7.2...v0.7.3
[0.7.2]: https://github.com/pedronaugusto/chronicle/compare/v0.7.1...v0.7.2
[0.7.1]: https://github.com/pedronaugusto/chronicle/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/pedronaugusto/chronicle/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/pedronaugusto/chronicle/releases/tag/v0.6.0
[0.5.0]: https://github.com/pedronaugusto/chronicle/releases/tag/v0.5.0
[0.4.0]: https://github.com/pedronaugusto/chronicle/releases/tag/v0.4.0
[0.3.0]: https://github.com/pedronaugusto/chronicle/releases/tag/v0.3.0
[0.2.0]: https://github.com/pedronaugusto/chronicle/releases/tag/v0.2.0
[0.1.0]: https://github.com/pedronaugusto/chronicle/releases/tag/v0.1.0
