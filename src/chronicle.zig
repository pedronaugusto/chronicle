//! chronicle — an append-only, replayable event log.
//!
//! One JSON object per line, each carrying a sequence number, a timestamp, a
//! schema version, the checksum of the record before it and its own, under a
//! line that says what the file is:
//!
//! ```
//! {"chronicle":1,"base":1,"root":3116291790}
//! {"seq":1,"at":1700000000000,"v":1,"p":3116291790,"ev":{"created":{"id":7}},"c":2544158864}
//! {"seq":2,"at":1700000000100,"v":1,"p":2544158864,"ev":{"renamed":{"id":7,"to":"b"}},"c":3032764768}
//! ```
//!
//! The lines live in a directory of segment files, each named after the first
//! record in it, beside an index that turns a cursor into a seek and a lock
//! that keeps a second writer out. Opening a journal that was closed reads its
//! newest records and one line of each segment; one that was not has its
//! newest segment read once besides, never the log. Folding one streams from
//! the disk a record at a time.
//!
//! The log is the state. Any number of readers fold the same records into
//! whatever shape they need, from disk at startup and live afterwards, and a
//! snapshot bounds how far back a fold has to start.
//!
//! Everything here is generic over one `Event` type, which may be any type
//! strand's JSON can both write and read back: a tagged union is the expected
//! shape, because it gives each record a name on disk and an exhaustive
//! `switch` in the fold. A record's line is written and read by strand; this
//! package keeps the lines.
//!
//! See `Journal` for the API, and README.md for the durability promises.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Log = @import("journal/Log.zig");
const strand = @import("journal/jsonl.zig").strand;
const facade = @import("journal/facade.zig");
const implementation = @import("journal.zig");

/// An event kept as its bytes: what a `migrate` hook is handed, what an
/// `unknown` arm of this type holds, and an `Event` of its own for a journal
/// that carries events it does not read. It is strand's `json.Raw`, read back
/// as a slice of the record's line; `strand.json.parseLeaky(T, arena,
/// raw.bytes, .{})` reads it as a type.
///
/// An event of this type, and a field of one, holds any JSON that fits in
/// `Options.max_record_bytes`: a member given twice, a value nested however
/// deep, a number however long. It is read back byte for byte, but for a line
/// break between two tokens, which is written as a space since a record is one
/// line, and white space around the value, which is not part of it. What is not
/// JSON is refused, on writing and on reading.
///
/// What a `Raw` holds is not known to be fit for a type: the parse that reads
/// it as one refuses a member given twice, 128 levels passed and a number past
/// 1 KiB unless its options say otherwise. A type that has a `Raw` in it is read
/// with `.raw = .syntax` in them, as a record is, to take any JSON there.
pub const Raw = strand.json.Raw;

/// Where a record sits in the sequence, and so where a reader has got to.
/// The first record of a journal that has never been compacted is 1, and each
/// one after it is the next. Zero is the place before the first record, which
/// is what a reader that has handled nothing stands at, and `beginning` names
/// it.
///
/// It is an aegis id: it has equality and an order and cannot be added to or
/// mixed with a count of records or of bytes. A number read from elsewhere
/// comes in with `Seq.fromRaw`, and `raw` hands it back out.
pub const Seq = implementation.Seq;

/// The place before the first record: what `replay`, `subscribe` and a new
/// `tailer` start from to read everything the log holds.
pub const beginning: Seq = implementation.beginning;

/// A length or an offset in bytes: how large a segment may grow, how large a
/// record may be, how many bytes a journal dropped or holds. An aegis count,
/// kept apart from every other kind of number; `Bytes.fromRaw(n)` makes one.
pub const Bytes = implementation.Bytes;

/// A number of records: how many a segment may hold, how many a journal's
/// tail keeps, how many a `verify` walked. An aegis count, kept apart from
/// bytes and from sequence numbers; `Records.fromRaw(n)` makes one.
pub const Records = implementation.Records;

/// When the caller said a record happened: milliseconds since the Unix epoch,
/// on the wall clock (`std.Io.Clock.real`). chronicle never reads that clock;
/// it stores the time it is handed and searches by it (`seqAtOrAfter`). An aegis
/// instant, so a count of seconds or a reading of another clock cannot be
/// passed for one; `Time.fromRaw(ms)` makes one, and
/// `Time.fromTimestamp(std.Io.Clock.real.now(io), .down)` reads one off `std.Io`.
pub const Time = implementation.Time;

/// A stream's id: 1 to 255 bytes of printable ASCII, neither `"` nor `\`,
/// so it has one spelling in JSON. `Stream.of(bytes)` checks one, and
/// borrows the bytes.
pub const Stream = implementation.Stream;

/// Where a record sits in its stream: its first record is 1, each one
/// after it the next. An aegis id, apart from the journal's `Seq`.
pub const StreamVersion = implementation.StreamVersion;

/// The place before a stream's first record: what a stream with no record
/// stands at, and what `readStream` takes to read from its oldest.
pub const no_version: StreamVersion = implementation.no_version;

/// A record's stream and its version there (`Record.stream`).
pub const StreamAt = implementation.StreamAt;

/// What `Journal.open` does with a final line the previous writer did not
/// finish — the normal shape of a crash during `append`.
pub const OnTruncated = Log.OnTruncated;

/// What `Journal.open` does with a log that has lost the files it began with.
pub const OnMissing = Log.OnMissing;

/// What a log says of the records before the oldest it holds
/// (`Journal(Event).Status.history`).
pub const History = Log.History;

/// What `Journal.retain` keeps of a log.
pub const Retention = Log.Retention;

/// Whether a journal may be written to, and so whether it takes the lock.
pub const Access = Log.Access;

/// How often `append` makes the bytes it wrote durable. README.md states the
/// promise each level carries, per platform.
pub const Sync = Log.Sync;

/// The limits of `Sync.every`: how many records, how many bytes and how long
/// may wait for a sync.
pub const Every = Log.Every;

/// How long a record may wait for its sync: milliseconds, `Duration.fromRaw(ms)`.
pub const Duration = implementation.Duration;

/// What a durable write reached: airlock's `Reached`, weakest first.
pub const Flush = Log.Flush;

/// What `Options.sync = .always` reaches here when the filesystem takes the
/// call, which is what a returned sequence number survives: `.full`, the
/// contents and the metadata on the drive's media. README.md's durability
/// rules say the same in words.
pub const flush: Flush = Log.flush;

/// The file inside a journal directory that a writer holds its advisory lock
/// on. It is never read or written.
pub const lock_name = Log.lock_name;
/// The file inside a journal directory that `Journal.snapshot` writes.
pub const snapshot_name = Log.snapshot_name;
/// The extension of a segment's file of records.
pub const segment_extension = Log.segment_extension;
/// The extension of the index beside a segment.
pub const index_extension = Log.index_extension;
/// A named reader's cursor file is its name plus this. See `Journal.Tailer`.
pub const cursor_extension = Log.cursor_extension;

/// How much of a journal `open` reads back before it returns.
pub const Verify = implementation.Verify;

/// A field index a journal's event declares, beside its records:
///
///     pub const chronicle = .{ .indexes = &.{
///         index("account", 1, .exact, accountOf), // fn (Event) ?u64
///         index("amount", 1, .ordered, amountOf), // fn (Event) ?i64
///     } };
///
/// A name of 1 to 32 lower-case letters, digits and `_`; a version, raised
/// when the key function changes; a kind; and a key function of the event,
/// null for a record the index does not hold. An exact key is `[]const u8`
/// (at most 255 bytes), an integer of at most 64 bits or an enum; an ordered
/// key an integer of at most 64 bits or an aegis instant or id. A declaration
/// that cannot work does not compile.
pub const index = implementation.declareIndex;

/// How a field index compares its keys: `exact` for equality, `ordered` for
/// ranges.
pub const IndexKind = implementation.IndexKind;

/// The name of the segment file whose first record is `base_seq`, relative to
/// the journal's directory. Exposed because a journal's directory is meant to
/// be read with `tail -f` and with your eyes.
pub fn segmentName(base_seq: Seq) [Log.name_digits + segment_extension.len:0]u8 {
    return implementation.segmentName(base_seq);
}

/// The name of the index beside the segment `segmentName(base_seq)` names:
/// a cache of where its records are, which `open` rebuilds when it is gone
/// or does not describe the segment.
pub fn indexName(base_seq: Seq) [Log.name_digits + index_extension.len:0]u8 {
    return implementation.indexName(base_seq);
}

/// The version stamped into the two documents that live beside the log: the
/// snapshot and a named reader's cursor. Neither is part of the log — one is
/// a copy of a fold and the other is a number a reader keeps — but both are
/// read back by this package, so both say which shape they are in and an
/// unknown one is `error.UnsupportedFormat` rather than a guess.
pub const document_format: u32 = implementation.document_format;

/// The CRC32C of the bytes a record's checksum covers: its line up to, but not
/// including, the `,"c":` that carries the checksum.
///
/// `append` writes it and every read verifies it. It is public so that a tool
/// reading a segment with something other than this package can check one.
pub fn checksum(covered: []const u8) u32 {
    return implementation.checksum(covered);
}

/// Where a `Replay` got to, for the next one to start from: what
/// `Replay.position` hands back and `Journal.replayAt` takes.
///
/// A reader that follows a log -- one that wakes at every append and hands
/// on what is new -- would otherwise start each pass with `replay(cursor)`,
/// which lands on the index entry at or before the cursor and reads its way
/// forward to it. A position goes straight to the byte after the last
/// record read, in the file it was read from.
///
/// It is plain data: kept between passes, handed to another task, or used
/// with another `Journal` on the same directory. It names a record as well as
/// a place, and `replayAt` reads that record back before it goes on, so a
/// position into bytes that are not the ones it was taken from -- a
/// `compact`, a `truncateAfter`, a `dropSegmentsBefore` since -- is
/// `error.StalePosition`, never records from the wrong place.
pub const Position = implementation.Position;

/// An append-only log of `Event` values.
///
/// The returned type owns a directory, the newest segment's files, an advisory
/// lock, a bounded tail of records in memory and one mutex. Create it with
/// `open` and release it with `deinit`, after `finish` where the shutdown
/// write must be known to have happened.
///
/// Construction returns a pointer to the owner, which holds its state at one
/// address; keep and pass that pointer, never a copy of what it points at,
/// and release the owner exactly once. Its fields are private.
/// The allocator must outlive it. Finish every replay, follower and tailer
/// operation before closing the journal; release those first.
///
/// `Event` must round-trip through strand's JSON: `strand.json.write` must
/// accept it and `strand.json.parseLeaky` must read back what was written,
/// strictly, with no member it does not read. A tagged union of structs is the
/// expected shape; a `Raw` is an event kept as its bytes, read back as a slice
/// of the line, and a `strand.json.Value` an event of any shape, held to the
/// limits a parse has: no member twice, 128 levels, numbers of 1 KiB. A type with a
/// meaning of its own declares strand's `strandSerialize` and
/// `strandDeserialize`.
pub fn Journal(comptime Event: type) type {
    return struct {
        /// Private: the journal, where `open` made it. It stays here: its
        /// log's handles are bound to where it is.
        state: State,

        const Self = @This();
        const State = implementation.Journal(Event);

        fn inner(self: *Self) *State {
            return &self.state;
        }
        /// One entry of the log, as held in memory.
        ///
        /// Every slice in a record — `bytes`, and anything `event` points at —
        /// belongs to the `Batch` or `Replay` that produced it, or lasts for
        /// the call to a `Sink`. See `Batch.deinit` and `Replay.next`.
        pub const Record = State.Record;

        /// An owned copy of the records after a cursor that memory still holds.
        /// Every record, its bytes and everything its event points at belongs
        /// to this batch, independent of the journal and its lifetime.
        /// Keep its pointer and release the owner exactly once with `deinit`,
        /// before the allocator passed to `copySince`. Every pointer alias and
        /// record borrow becomes invalid on release.
        pub const Batch = struct {
            /// Private: the copy, where `copySince` made it. It stays here:
            /// its records' allocator is its own arena.
            state: State.Batch,

            fn inner(batch: *const Batch) *const State.Batch {
                return &batch.state;
            }

            /// The records, oldest first. Empty when the cursor is caught up.
            /// The slice and every record's referenced data last until `deinit`.
            pub fn records(batch: *const Batch) []const Record {
                return batch.inner().records;
            }

            /// Whether no records between the cursor and the newest sequence
            /// known at the time of the copy are missing. False means the tail
            /// no longer reaches back that far: use `replay` or `follow`.
            pub fn complete(batch: *const Batch) bool {
                return batch.inner().complete;
            }

            /// Release the owner, every record and all its referenced data.
            /// Call only after every user of this batch has finished.
            pub fn deinit(batch: *Batch) void {
                const gpa = batch.state.arena.child_allocator;
                batch.state.deinit();
                gpa.destroy(batch);
            }
        };

        /// One record for `appendAll`: what `append` takes as two arguments.
        pub const Entry = State.Entry;

        /// A fold's place in the journal, embedded in the fold and found again
        /// with `@fieldParentPtr`. It does not move and is not freed from
        /// `subscribe` until `unsubscribe` returns, or until the journal's
        /// `deinit`.
        ///
        ///     const Count = struct {
        ///         records: u64 = 0,
        ///         sink: Ledger.Sink = .{ .applyFn = apply },
        ///
        ///         fn apply(sink: *Ledger.Sink, _: std.Io, _: Ledger.Record) Ledger.SinkError!void {
        ///             const self: *Count = @fieldParentPtr("sink", sink);
        ///             self.records += 1;
        ///         }
        ///     };
        ///
        /// `applyFn` is called once per record, in sequence order: for the
        /// records the journal holds when the sink is subscribed, and then for
        /// each one appended. The journal's lock is held, but for the older
        /// records of a `subscribe` or a `recover`, so it must never call the
        /// journal, and it must not retain the `Record` or anything inside it
        /// past the call. It runs in the task of whichever append writes, which
        /// may be another than the one the record is of.
        ///
        /// It may fail, and the record stands: the sink is then stale, which
        /// `status` counts and `recover` puts right. A fold with no `resetFn`
        /// is handed the same record again with the next append; one with a
        /// `resetFn` is not called until `recover` has it start again.
        ///
        /// `resetFn` is called without the lock, and may call `loadSnapshot`,
        /// restore the fold from it and return its `seq`. It must not
        /// subscribe, unsubscribe or recover a sink.
        ///
        /// Calls for one sink never overlap, and a cancel waits until one has
        /// returned.
        ///
        /// The `Sink` holds the addresses of functions, so a fold it is
        /// embedded in is not to be written to a snapshot as its bytes: keep
        /// what the fold adds up to in a struct of its own, and write that.
        pub const Sink = State.Sink;

        /// What a sink may fail with. `Failed` is any reason but memory; what
        /// it was is the fold's to keep.
        pub const SinkError = State.SinkError;

        /// What a `migrate` hook may fail with. `Unmigratable` means the hook
        /// knows the version and refuses it; it reaches the caller unchanged.
        pub const MigrateError = State.MigrateError;

        /// Translates a record written at an older schema version into the
        /// current `Event`.
        ///
        /// `arena` is the arena that owns the record being built, and `event`
        /// is the record's `ev` member as its bytes, checked as JSON: a slice
        /// of the record's line, which lasts as long as the record does.
        /// `event.parse(Old, arena, .{})` reads the old shape as a type,
        /// with its strings borrowed from the line where they need no
        /// unescaping; where `Old` has a `Raw` in it, `.{ .raw = .syntax }`
        /// takes all that `Raw` may hold. What the hook allocates from `arena` — that parse, a
        /// string put together, a slice of the new form — lasts exactly as
        /// long as the record does, and so does anything in `event` the
        /// returned `Event` borrows. Nothing needs freeing: the arena goes
        /// with the record.
        pub const Migrate = State.Migrate;

        /// How a journal is opened. Every field has a default; the defaults are
        /// the durable, forgiving ones.
        pub const Options = State.Options;

        /// A snapshot read back from disk.
        ///
        /// `state` is the byte string that was passed to `snapshot`, and `seq`
        /// is the journal's newest sequence number at that moment: fold `state`
        /// into your state and then replay only the records after `seq`, which
        /// is what `subscribe` and `copySince` take.
        ///
        /// `state` is the caller's, from the allocator `loadSnapshot` was
        /// given; release it with `Snapshot.deinit` when the fold has been
        /// restored from it. It holds nothing of the journal, and may outlive
        /// it.
        pub const Snapshot = State.Snapshot;

        /// What reading a record back can go wrong with.
        ///
        /// * `ChecksumMismatch` — a line reads as a record and its checksum
        ///   does not match: the bytes on the disk are not the bytes that
        ///   were written. This is the one corruption a parse cannot find.
        /// * `CorruptRecord` — a line is not a JSON object with the members
        ///   this format requires, or its `ev` does not parse as `Event`, one
        ///   that gives a field twice included: damage that breaks the JSON is found here, before the checksum
        ///   is read.
        /// * `TruncatedRecord` — a line is unterminated where a complete one
        ///   was required: the final line with `Options.on_truncated` set to
        ///   `.fail`, or any line of a segment that is not the newest.
        /// * `DiscontinuousSeq` — sequence numbers skip or repeat, or the
        ///   records of a segment disagree with the name it is under.
        /// * `BrokenChain` — a record does not link to the one before it.
        ///   Every record carries the checksum of its predecessor, so a
        ///   record spliced in from somewhere else, or a run of them left
        ///   over from an earlier life of the file, is named here rather
        ///   than folded.
        /// * `BrokenBatch` — the records of an atomic batch do not run from
        ///   its first to its last, one after another, inside one segment:
        ///   a batch that was cut or interleaved anywhere but at the end of
        ///   the newest segment, which `open` drops whole.
        /// * `RecordTooLarge` — a line runs past `Options.max_record_bytes`
        ///   without a newline, so it is not read into memory to find out.
        /// * `UnsupportedFormat` — a segment file's first line is not one
        ///   this version writes. The framing carries its version there, so
        ///   a file from another one is refused by name and never read as if
        ///   it were records. A segment that says the log begins at it, which
        ///   a `compact`, a `retain` or a `dropSegmentsBefore` leaves, is this
        ///   to chronicle 0.13 and before.
        /// * `NewerSchema` — a record was written at a version above
        ///   `Options.schema_version`. This process is the old one.
        /// * `OlderSchema` — a record was written at a version below
        ///   `Options.schema_version` and there is neither a `migrate` hook nor
        ///   an `unknown` arm to receive it.
        /// * `Unmigratable` — the `migrate` hook refused a record.
        ///
        /// And what reading a file can fail with: `OutOfMemory`, `Canceled`,
        /// and the errors of opening, reading and seeking a file.
        pub const ReadError = State.ReadError;

        /// Errors from `refresh`: `ReadError`, plus what opening a directory
        /// and taking its lock can go wrong with.
        ///
        /// * `Locked` — another process holds this journal's write lock. It is
        ///   the answer a second writer gets, instead of two writers
        ///   interleaving half-records.
        /// * `HistoryMissing` — the log once began before its oldest segment,
        ///   and nothing in it says that what was in between was dropped on
        ///   purpose: files at its start are gone. A backup has them.
        ///   `Options.on_missing = .accept` opens what is left. A log
        ///   that chronicle 0.13 or before dropped the start of cannot say
        ///   either, and opens: its `Status.history` is `.unknown`.
        /// * `ReadOnly` — `Options.access` is `.read` and something would have
        ///   had to be written.
        /// * `IndexIntervalTooLarge` — `Options.index_interval_bytes` cannot
        ///   be represented by the index format's 32-bit interval field.
        pub const RefreshError = State.RefreshError;

        /// Errors from `open`: `RefreshError`, and those of a snapshot that
        /// cannot be read, which `Options.check_snapshot = false` leaves for
        /// `loadSnapshot` to report.
        ///
        /// * `CorruptSnapshot`: the snapshot file is not the object
        ///   `snapshot` writes.
        /// * `SnapshotTooLarge`: it is longer than
        ///   `Options.max_snapshot_bytes`.
        /// * `UnsupportedFormat`: it was written in a document format this
        ///   version does not read, or a segment was in a framing it does not.
        pub const OpenError = State.OpenError;

        /// Errors from `loadSnapshot`: those of a snapshot that cannot be
        /// read, as `OpenError` names them. A missing snapshot file is not an
        /// error; it yields null.
        pub const LoadSnapshotError = State.LoadSnapshotError;

        /// Errors from `append` and `appendAll`. Except where a write or a sync
        /// failed, nothing was written.
        ///
        /// * `WrongExpectedSeq`: the newest record is not the one `expect`
        ///   names. `AppendDiagnostics` says which it is.
        /// * `WrongExpectedVersion`: the stream does not hold what its
        ///   `expect` says. `AppendDiagnostics` says what it holds.
        /// * `StreamVersionExhausted`: the stream has no version left for
        ///   the records.
        /// * `PersistenceFailed`: an earlier `append` could not reach the
        ///   disk, or a `compact`, `truncateAfter` or `refresh` stopped with
        ///   the files part-way through it. Later appends are latched until
        ///   `reconcile` establishes what the files hold and restores the
        ///   sequence.
        /// * `NotRoundTrippable`: the event was written to JSON but did not
        ///   parse back as `Event` the way every read parses it, one that
        ///   writes a member it does not read back included, or a `Raw` in it
        ///   is not JSON. Nothing was written to the file.
        /// * `SequenceExhausted`: the newest sequence number is
        ///   `maxInt(i64)`, and one more could not be read back, because a
        ///   sequence number is a JSON integer.
        /// * `WriteFailed`: a custom stringify hook refused the event, or
        ///   writing or flushing the file failed. A hook refusal changes no
        ///   file and does not latch persistence failure.
        /// * `RecordTooLarge`: the line the record would be written as is
        ///   longer than `Options.max_record_bytes`. Nothing was written.
        /// * `KeyTooLong`: the event's key in an index it declares is longer
        ///   than an index holds.
        /// * `ReadOnly`: the journal was opened with `Access.read`.
        ///
        /// And, where a stream is named, what finding its newest version in
        /// the stream indexes can meet: `ReadError`.
        pub const AppendError = State.AppendError;

        /// What `append` is asked for beside the record. Every field has a
        /// default; `.{}` appends in no stream, whatever is there, as durably
        /// as the journal was opened to.
        pub const AppendOptions = State.AppendOptions;

        /// What `appendAll` is asked for: `AppendOptions`, for the whole
        /// batch, and how it commits.
        pub const AppendAllOptions = State.AppendAllOptions;

        /// A stream to append into, and what it must hold for the append to
        /// go ahead.
        pub const InStream = State.InStream;

        /// What an append expects of its stream: anything, no record, at
        /// least one, or this version as its newest.
        pub const StreamExpected = State.StreamExpected;

        /// Whether an append waits until its records are durable (`.now`) or
        /// leaves that to whatever makes the file durable next (`.deferred`).
        pub const Durability = State.Durability;

        /// What the journal held when an append was refused by what it
        /// expected, read under the same lock as the comparison. Written only
        /// with `WrongExpectedSeq` and `WrongExpectedVersion`.
        pub const AppendDiagnostics = State.AppendDiagnostics;

        /// Where an append put its record, or its batch's last.
        pub const Appended = State.Appended;

        /// Errors from `readStream` and from the read it returns, and
        /// `StreamCompacted`: the version asked for is below the stream's
        /// truncation point, or was in a segment compaction removed.
        pub const StreamReadError = State.StreamReadError;

        pub const TruncateStreamError = State.TruncateStreamError;

        /// The records of one stream, from `readStream`.
        pub const StreamRead = facade.StreamReadOwner(State);

        /// The records of one stream, newest first, from `readStreamBack`.
        pub const StreamReadBack = facade.StreamReadBackOwner(State);

        /// The key of the index `Event` declares as `name` (`chronicle.index`):
        /// what its key function gives, without the null. A name not declared
        /// does not compile.
        pub const KeyOf = State.KeyOf;

        /// How `appendAll` commits a batch: `.group`, one sync and a crash may
        /// leave a prefix, or `.atomic`, one sync and all or nothing.
        pub const Commit = State.Commit;

        /// Errors from reconciling the journal after a persistence failure.
        pub const ReconcileError = State.ReconcileError;

        /// Errors from `replay`, and from the `Replay` it returns.
        pub const ReplayError = State.ReplayError;

        /// Copying the tail may be canceled at the lock or run out of memory.
        pub const CopyError = State.CopyError;

        /// `replayAt`'s errors: `replay`'s, and a position that no longer
        /// names the record it was taken after.
        pub const ReplayAtError = State.ReplayAtError;

        /// Errors from `follow` and from a `Follower`'s `next`: `replay`'s,
        /// and `HistoryRewritten`, a record the follower had returned was cut
        /// by a `truncateAfter`.
        pub const FollowError = State.FollowError;

        /// Errors from `waitPast` and from a `Follower`'s `wait`: canceled, or
        /// run into the timeout.
        pub const WaitError = State.WaitError;

        /// Errors from `sync` and `keepSynced`. `Poisoned`: a write or a sync
        /// failed before, and what the disk has is not known until
        /// `reconcile`.
        pub const SyncError = State.SyncError;

        /// Errors from `seqAtOrAfter`, which may have to rebuild an index
        /// before it can answer and so can fail at everything `refresh` can.
        pub const SeekError = State.SeekError;

        /// What `buildIndexes` did: the segment whose index files it wrote, and
        /// how many sealed segments still lack a current file of some index.
        pub const BuildProgress = State.BuildProgress;

        /// `buildIndexes`'s errors: reading and decoding a segment, writing
        /// its files, and `ReadOnly` on a journal opened to read.
        pub const BuildError = State.BuildError;

        /// Per declared index (`IndexStatus.Index`): sealed segments with a
        /// current file and without one, segments reads by key have read
        /// whole, and files `buildIndexes` has written; and how many times the
        /// active segment sealed early for its indexes' memory.
        pub const IndexStatus = State.IndexStatus;

        /// Errors from `subscribe`, which replays the records after `from`
        /// before it registers the sinks: `ReplayError`, `Canceled`, a sink's
        /// own, and `HistoryDropped`, where a `compact` or a
        /// `dropSegmentsBefore` removed records after `from`. Nothing was
        /// registered.
        pub const SubscribeError = State.SubscribeError;

        /// Errors from `recover`: `subscribe`'s, and `HistoryRewritten`, a
        /// `truncateAfter` cut a record that a sink with no `resetFn` had.
        /// `HistoryDropped` says that records after a stale sink's position,
        /// or after the one its `resetFn` returned, were removed.
        pub const RecoverError = State.RecoverError;

        /// Errors from `snapshot`. `WriteFailed` also when a change to the
        /// files stopped part-way: `reconcile` first.
        pub const SnapshotError = State.SnapshotError;

        /// Errors from `finish`: flushing, trimming and syncing the active
        /// segment. `WriteFailed` also when a `compact`, `truncateAfter` or
        /// `refresh` that failed, or an append that failed starting a segment,
        /// left no segment open to finish, and after any other failure that
        /// latched the journal: `reconcile` first.
        pub const FinishError = State.FinishError;

        /// Errors from `tailer` and from a `Tailer`'s own calls.
        ///
        /// * `InvalidName` — a tailer's name becomes a filename beside the
        ///   log, so it has to be one path component of lowercase letters,
        ///   digits, `-` and `_`, and no more than 64 of them. Lowercase,
        ///   because macOS and Windows fold case by default and two names
        ///   differing only in it would share one cursor there.
        /// * `CorruptCursor` — the cursor file is not the object `commit`
        ///   writes. A missing one is not an error; it is a cursor of zero.
        /// * `UnsupportedFormat` — the cursor file was written in a document
        ///   format this version does not read.
        ///
        /// And what writing the cursor file can fail with.
        pub const TailerError = State.TailerError;

        /// Errors from `compact`. It re-reads the journal it has just written,
        /// so every `RefreshError` is possible.
        pub const CompactError = State.CompactError;

        /// Errors from `dropSegmentsBefore` and `retain`. `WriteFailed` when the files were
        /// left part-way through another change: `reconcile` first.
        pub const DropError = State.DropError;

        /// Errors from `backup`.
        ///
        /// * `BackupInPlace` — the destination is the journal's own directory,
        ///   by whatever path it was named (a symbolic link to it included),
        ///   which would have meant copying its segments over themselves.
        /// * `WriteFailed` — a write failed, or an earlier change to the files
        ///   stopped part-way and the journal's view of them is not theirs:
        ///   `reconcile` first.
        pub const BackupError = State.BackupError;

        /// Errors from `truncateAfter`.
        ///
        /// * `SeqTooOld` — the log no longer holds a record at or before the
        ///   cut, so truncating to it would claim a history that has already
        ///   been dropped.
        /// * `SeqInsideBatch` — the cut falls inside an atomic batch, which is
        ///   in the log whole or not at all. Cut before its first record or
        ///   after its last.
        /// * `CorruptSnapshot`, `SnapshotTooLarge`, `UnsupportedFormat` — the
        ///   snapshot could not be read, so whether it describes a record the
        ///   cut removes is not known. Take a `snapshot` first, or remove the
        ///   file.
        ///
        /// None of them changes anything.
        pub const TruncateError = State.TruncateError;

        /// The journal's recovery and persistence state at one instant.
        pub const Status = State.Status;

        /// What the log is made of, in numbers.
        pub const Stats = State.Stats;

        /// A named reader and where it has got to, as the directory holds
        /// it: the pair `readers` lists, without opening a `Tailer`.
        pub const Reader = State.Reader;

        /// An owned list of named readers and their committed cursors.
        /// Independent of the journal and its lifetime. Keep its pointer and
        /// release the owner exactly once with `deinit`, before the allocator
        /// passed to `open`. Every pointer alias and item borrow becomes
        /// invalid on release.
        pub const Readers = struct {
            /// Private: the listing, where `readers` made it. It stays here:
            /// its names are its own arena's.
            state: State.Readers,

            fn inner(list: *const Readers) *const State.Readers {
                return &list.state;
            }

            /// The readers at the time of the listing, in directory order.
            /// The slice and names last until `deinit`.
            pub fn items(list: *const Readers) []const Reader {
                return list.inner().items;
            }

            /// Release the owner, the list and every reader name together.
            /// Call only after every user of this list has finished.
            pub fn deinit(list: *Readers) void {
                const gpa = list.state.arena.child_allocator;
                list.state.deinit();
                gpa.destroy(list);
            }
        };

        /// A stream the journal holds and the versions of it: what `streams`
        /// lists.
        pub const HeldStream = State.HeldStream;

        /// An owned list of the streams a journal holds. Independent of the
        /// journal and its lifetime. Keep its pointer and release the owner
        /// exactly once with `deinit`, before the allocator passed to
        /// `streams`. Every pointer alias and item borrow becomes invalid on
        /// release.
        pub const Streams = struct {
            /// Private: the listing, where `streams` made it. It stays here:
            /// its ids are its own arena's.
            state: State.StreamList,

            fn inner(list: *const Streams) *const State.StreamList {
                return &list.state;
            }

            /// The streams at the time of the listing, in the order of their
            /// ids' bytes. The slice and ids last until `deinit`.
            pub fn items(list: *const Streams) []const HeldStream {
                return list.inner().items;
            }

            /// Release the owner, the list and every id together. Call only
            /// after every user of this list has finished.
            pub fn deinit(list: *Streams) void {
                const gpa = list.state.arena.child_allocator;
                list.state.deinit();
                gpa.destroy(list);
            }
        };

        /// Open the journal directory at `path`, creating it if it is not
        /// there, and read back the newest records.
        ///
        /// The sequence number continues from the last record, so a restart
        /// never reuses a number. A commit the previous writer did not finish
        /// -- cut short, or with a hole in it where a page never reached the
        /// disk -- is handled per `Options.on_truncated`; with the default it
        /// is dropped from there, an atomic batch whole, and
        /// the byte count is reported by `status(io).dropped_bytes`, so the next `append` writes
        /// a well-formed line.
        ///
        /// Damage to a record that was synced is refused, the files left as
        /// they were, and refused again by the next open. When it is the last
        /// record, deleting the newest segment's index (`indexName`) lets the
        /// open drop it: that record is the price.
        ///
        /// What this reads is one line of each segment and the records that
        /// fit in the tail, and the newest segment once besides — bounded by
        /// `Options.max_segment_bytes` — unless its index says that it was
        /// synced and closed. A record older than the tail is checked when
        /// something reads it: a damaged one in the middle of the newest
        /// segment is refused by the read that meets it, as one in an older
        /// segment is, and `Options.verify = .full` asks for all of them here.
        /// The first call that names a stream reads the newest segment's
        /// streams, from the index a close left or from the segment. Memory is
        /// the tail plus the largest record, not the log.
        ///
        /// The snapshot beside the log is read and checked before anything is
        /// repaired. One that cannot be read refuses the open, no segment and
        /// no document changed: after a `compact` it is the only copy of the
        /// start of the history. `Options.check_snapshot = false` opens the
        /// journal for its records all the same. `loadSnapshot` hands the
        /// snapshot out.
        ///
        /// `path` may be relative to the current directory or absolute. Release
        /// with `deinit`.
        pub fn open(gpa: Allocator, io: Io, path: []const u8, options: Options) OpenError!*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            try self.state.open(gpa, io, path, options);
            return self;
        }

        /// The snapshot written beside the journal by the last `snapshot`
        /// call, or null when there is none, or when it is of a record past
        /// the newest the journal holds.
        ///
        /// A caller that restores its `state` into a fold then needs only the
        /// records after its `seq`. The snapshot is the caller's, from `gpa`;
        /// release it with `Snapshot.deinit`.
        ///
        /// The file is read at each call, under the journal's lock.
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn loadSnapshot(self: *Self, gpa: Allocator, io: Io) LoadSnapshotError!?Snapshot {
            return State.loadSnapshot(self.inner(), gpa, io);
        }

        /// Make everything appended so far durable, and report it: flush the
        /// active segment, trim the space reserved past its records, sync it
        /// at the journal's `Options.sync` level and seal its index, so the
        /// next open takes the index rather than rebuild it. This is the
        /// shutdown write `.on_segment` relies on.
        ///
        /// The journal stays open whether or not it succeeds: `deinit` is
        /// still owed, which makes `finish` safe beside `defer
        /// journal.deinit(io)`. An append after one that succeeded carries on
        /// as before. One that fails latches the journal as a failed append
        /// does: appends are `error.PersistenceFailed`, and another `finish`
        /// `error.WriteFailed`, until `reconcile`, since a sync made again can
        /// come back clean over records the first one lost.
        /// A `.read` journal has nothing to finish.
        ///
        /// Safe to call from any task or thread.
        pub fn finish(self: *Self, io: Io) FinishError!void {
            return State.finish(self.inner(), io);
        }

        /// Make every record appended so far durable, whatever `Options.sync`
        /// asks of appends, and return the newest: from then on no power cut
        /// takes it or one before it. Nothing is synced when they all are.
        ///
        /// A sync that fails latches the journal as an append's does, and
        /// until `reconcile` this is `error.Poisoned` where a record is not
        /// known to be durable. `error.ReadOnly` for a `.read` journal.
        ///
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn sync(self: *Self, io: Io) SyncError!Seq {
            return State.sync(self.inner(), io);
        }

        /// Hold the journal to `Every.after` between appends: wait until a
        /// record has waited that long, sync, and again, until canceled. For a
        /// task of the caller's own, since chronicle starts none:
        ///
        ///     var syncing = try io.concurrent(Ledger.keepSynced, .{ ledger, io });
        ///
        /// Appends go on while it waits, and those that come while it syncs
        /// are written together after it. It returns at once where
        /// `Options.sync` gives no `after`. A sync that fails ends it with the
        /// error and latches the journal as an append's does; where an append
        /// has latched it, this ends with `error.Poisoned` once a record is
        /// due. After `reconcile`, call it again. Cancel it before `deinit`.
        pub fn keepSynced(self: *Self, io: Io) SyncError!void {
            return State.keepSynced(self.inner(), io);
        }

        /// Release the lock and every allocation. It writes what `finish`
        /// would, as best it can, and reports nothing; call `finish` first
        /// where the shutdown write must be known to have happened. Call
        /// only after every caller and replay has stopped; owned batches,
        /// reader lists and snapshot state remain valid.
        pub fn deinit(self: *Self, io: Io) void {
            const gpa = self.state.gpa;
            self.state.deinit(io);
            gpa.destroy(self);
        }

        /// Serialise `event`, write it, make it durable, publish it, and
        /// return where it went: `(try journal.append(io, at, event, .{})).seq`
        /// is its sequence number. `at` is stored as given; chronicle never
        /// reads a clock. `event` is borrowed for the call.
        ///
        /// A record the journal keeps, for the tail or for a sink, is
        /// parsed back out of the bytes that were written, so it owns its own
        /// memory and is exactly what a reopen would produce: an `Event` whose
        /// slices point at a stack buffer is safe to append. A journal that
        /// keeps neither does not build that record at all; see
        /// `Options.verify_round_trip`.
        ///
        /// A sink's failure is not the append's: the record is committed, and
        /// `status` counts the sink as stale until it has the record.
        ///
        /// Nothing is published to memory unless the durability operation
        /// succeeds. If a write, flush or `fsync` fails, no sink is called and
        /// later appends return `error.PersistenceFailed`. A complete record
        /// may nevertheless have reached the file before the failure was
        /// reported; `reconcile` reads the authoritative result back.
        ///
        /// **`expect`** is optimistic concurrency, as an event store's
        /// expected revision. A writer that folds the journal, decides, and
        /// appends what it decided passes the sequence number it folded to. A
        /// writer that lost the race to another gets `error.WrongExpectedSeq`,
        /// with the newest sequence number in `diagnostics` and nothing
        /// written: fold the records it missed and decide again. The
        /// comparison and the append are one step under the journal's lock, so
        /// of several writers expecting the same record exactly one appends.
        ///
        /// **`stream`** makes the record the stream's next version, if the
        /// stream holds what its own `expect` says, with thousands of streams
        /// in one journal. The record carries the stream's id and its version
        /// in it (`Record.stream`), inside its checksum. Both expectations may
        /// be given; the journal's is checked first, under the same lock.
        ///
        /// A refused append writes nothing and leaves the journal as it was. A
        /// journal that refuses every append, one opened for reading or latched
        /// by a failed write, says that first.
        ///
        /// **`durability = .deferred`** leaves the record's durability to the
        /// next flush: the record is written, handed to the operating system
        /// and published, the sinks called and the waiters woken, at once, and
        /// made durable with whatever makes the file durable next: an append
        /// `.now` under `Options.sync = .always`, a rotation, a snapshot,
        /// `finish`. This is group commit asked for record by record, where
        /// the caller knows which of its records must be on the disk before it
        /// acts and which may ride with the next one that must.
        ///
        /// What it promises is what `.on_segment` promises for every record: a
        /// process crash, a kill included, loses nothing, since the operating
        /// system has the bytes; a power cut may lose the deferred records
        /// written since the last flush. Only those, and from the first it did
        /// not leave whole on: each says that it was written over records not
        /// yet durable (`"u"`, before `"c"`), so an open tells them from
        /// damage, and what a power cut takes is a suffix, never a gap. Under
        /// `.every`, `.on_segment` and `.never` it is `.now`.
        ///
        /// **`Appended.durable`** says whether the record was durable as the
        /// append returned, which under `Sync.every` one append in so many
        /// finds. `Status.durable` is the newest record that is, and `sync`
        /// makes all of them.
        ///
        /// **Appends that wait for one another share a sync.** Those that come
        /// while one is being made are written together after it, by the task
        /// of the first of them, and made durable by one sync; each returns
        /// once that has covered its own record. There is nothing to set. Each
        /// is judged as if those before it were written: `expect` and the
        /// stream's are held against them, and one that is refused is refused
        /// alone. A write or a sync that fails has failed for all of them, and
        /// latches the journal. A sink may so be called in the task of another
        /// append than the one whose record it is handed.
        ///
        /// A cancel is not a failure to reach the disk. One that arrives before
        /// the record is taken to be written returns `error.Canceled` with
        /// nothing written; after that the call runs to its end, and the cancel
        /// is the caller's next cancelation point's to report.
        ///
        /// Safe to call from any task or thread.
        pub fn append(self: *Self, io: Io, at: Time, event: Event, options: AppendOptions) AppendError!Appended {
            return State.append(self.inner(), io, at, event, options);
        }

        /// Write every entry, in order, under one `fsync`, and return where
        /// the last one went. `entries` is borrowed for the call.
        ///
        /// It shares its sync with other appends as `append` does.
        ///
        /// The records go into the log one line each, and the whole batch is
        /// made durable once at the end instead of once per record, so a
        /// batch of a thousand costs one `fsync` under `Options.sync = .always`
        /// rather than a thousand. What a crash inside the batch leaves is
        /// what `commit` says:
        ///
        /// * `.group`: a **prefix** of the batch: an open drops it from the
        ///   first record that did not reach the disk whole, whichever ones
        ///   after it did.
        /// * `.atomic`: the whole batch or none of it. Every record of a
        ///   batch of more than one names the batch's first and last sequence
        ///   numbers (`"bf"` and `"bl"`, before `"ev"`), the batch is kept in
        ///   one segment, past `Options.max_segment_bytes` if it has to be,
        ///   and an open that finds the log ending inside a batch, or with one
        ///   that has a hole in it, drops the batch whole:
        ///   `Options.on_truncated` says whether it
        ///   may. A reader beside the writer reads a batch
        ///   only once its last record is there, and a replay checks that
        ///   every batch it walks is whole. Old journals, and records written
        ///   by `.group`, have no batch members and read as they always did.
        ///
        /// `expect`, `stream` and `durability` are `append`'s, for the batch
        /// as one: it goes ahead or is refused whole, and every record of it
        /// is in the stream, at its next versions. A batch `.deferred` costs
        /// no `fsync` of its own, and a power cut before the next one leaves
        /// of it what `commit` says a crash inside it does.
        ///
        /// Nothing is published unless the bytes reached the disk, or for a
        /// batch `.deferred` the operating system: no record is added to the
        /// tail and no sink is called until then. A failure part-way through
        /// latches the journal exactly as `append`'s does, and the disk may
        /// then hold some of the batch;
        /// `reconcile` or reopening reads back what survived, which for an
        /// `.atomic` batch is all of it or none.
        ///
        /// Each record is serialised as it is written rather than the batch
        /// being formed first, so memory holds the batch only as far as the
        /// tail and the sinks need it: a journal with neither holds one line
        /// at a time however long the batch is. A record the journal cannot
        /// form, one longer than `Options.max_record_bytes` or an `Event`
        /// that does not survive the round trip when that is checked, takes
        /// back the lines of the batch already staged, so a refused batch
        /// leaves the log exactly as it was.
        ///
        /// An empty slice checks both expectations, writes nothing, and
        /// returns the newest sequence number, with the stream's newest
        /// version where one is named.
        ///
        /// Safe to call from any task or thread.
        pub fn appendAll(self: *Self, io: Io, entries: []const Entry, options: AppendAllOptions) AppendError!Appended {
            return State.appendAll(self.inner(), io, entries, options);
        }

        /// The version of `stream`'s newest record, `no_version` for a
        /// stream with none. A stream truncated past every record it had
        /// keeps its version.
        ///
        /// Safe to call from any task or thread.
        pub fn streamVersion(self: *Self, io: Io, stream: Stream) RefreshError!StreamVersion {
            return State.streamVersion(self.inner(), io, stream);
        }

        /// Every stream the journal holds, with `first`, the oldest version
        /// `readStream` may start at, and `newest`, the version of its newest
        /// record.
        ///
        /// A stream whose records have all been truncated, compacted or
        /// dropped is in the list, its `first` one past its `newest`: it keeps
        /// its version, and the next append into it takes `first`. A
        /// `.first` of 1 is a stream that has lost nothing.
        ///
        /// It reads each sealed segment's stream index once, one missing or
        /// damaged being rebuilt from its segment, and no record. The memory
        /// is an entry and an id a stream, through `gpa`; release the list
        /// with `Streams.deinit`. It remains valid after the journal closes.
        ///
        /// It is of the moment it begins. The indexes are read without the
        /// journal's lock, so appends go on beside it, and wait only while one
        /// is built. Records that a `compact`, a drop, a truncation or a
        /// `refresh` moves meanwhile have it begin again, the fifth time under
        /// the lock.
        ///
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn streams(self: *Self, gpa: Allocator, io: Io) RefreshError!*Streams {
            const list = try gpa.create(Streams);
            errdefer gpa.destroy(list);
            try State.listStreams(self.inner(), gpa, io, &list.state);
            return list;
        }

        /// The records of `stream` from version `from` on, oldest first:
        /// `no_version` reads from its oldest readable one. The read takes
        /// the records the stream holds now. It reads a sealed segment only
        /// when its stream index's filter says the stream may be there.
        ///
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn readStream(self: *Self, io: Io, stream: Stream, from: StreamVersion) StreamReadError!*StreamRead {
            const walk = try self.state.gpa.create(StreamRead);
            errdefer self.state.gpa.destroy(walk);
            try State.readStream(self.inner(), io, stream, from, &walk.state);
            return walk;
        }

        /// The records of `stream` before version `before`, newest first;
        /// null reads from its newest. The read takes the records the stream
        /// holds now, and ends where `readStream` would begin: at the stream's
        /// truncation point, or at the oldest record compaction and dropped
        /// segments have left.
        ///
        /// It looks up one segment's records of the stream at a time, from the
        /// newest back, so a read that stops after a few has looked in the
        /// segments those were in. Each record is found and checked as
        /// `readStream` does it.
        ///
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn readStreamBack(self: *Self, io: Io, stream: Stream, before: ?StreamVersion) (Allocator.Error || Io.Cancelable)!*StreamReadBack {
            const walk = try self.state.gpa.create(StreamReadBack);
            errdefer self.state.gpa.destroy(walk);
            try State.readStreamBack(self.inner(), io, stream, before, &walk.state);
            return walk;
        }

        /// Make `stream`'s records below version `before` unreadable, now
        /// and durably: what a request to delete a person's data needs, but
        /// for each record's checksum, which stays in the files.
        /// `readStream` starts at `before`; the stream keeps its version. A
        /// `before` past the stream's newest record takes the records it holds
        /// now, and no later one.
        /// The next `compact` takes their events out of the files, leaving
        /// each one's place: a global `replay` steps over them from then,
        /// and shows them until then.
        ///
        /// Safe to call from any task or thread.
        pub fn truncateStreamBefore(self: *Self, io: Io, stream: Stream, before: StreamVersion) TruncateStreamError!void {
            return State.truncateStreamBefore(self.inner(), io, stream, before);
        }

        /// Re-read the journal after a persistence failure and report the
        /// newest sequence number that actually survived.
        ///
        /// A failed flush or `fsync` cannot say whether the operating system
        /// accepted the complete line before reporting the error. Until this
        /// call succeeds, appends stay latched with `error.PersistenceFailed`.
        /// On success the tail is rebuilt, the latch is cleared, and the
        /// caller can compare the returned sequence with the attempted one
        /// before deciding whether to retry it. A `compact` that stopped once
        /// its new segment was in place is finished by this; a `truncateAfter`
        /// that stopped is asked for again after it. A record that survived is
        /// handed to every subscribed sink and wakes every `waitPast`, as
        /// an append would have; a sink's failure does not fail the call. A
        /// call that fails leaves the latch, and the next goes on from where
        /// it stopped.
        ///
        /// After a sync that failed, the operating system may hold records the
        /// disk never got and call the next sync clean. This writes the records
        /// not known to be durable again, each one checked, before it syncs
        /// them; one that does not read back as written is an error, its
        /// segment named in a logged warning. A program told that a sync failed
        /// reconciles or stops using the journal: one that ends first leaves
        /// nothing for the next open to know it by.
        pub fn reconcile(self: *Self, io: Io) ReconcileError!Seq {
            return State.reconcile(self.inner(), io);
        }

        /// Wake every `waitPast` with no new record — a shutdown, or something
        /// that moved beside the log.
        ///
        /// A nudge reaches the readers that are waiting when it happens and is
        /// not remembered for one that arrives afterwards, so a shutdown that
        /// must reach every reader sets its own flag first and nudges until the
        /// readers are gone.
        ///
        /// Safe to call from any task or thread.
        pub fn nudge(self: *Self, io: Io) void {
            return State.nudge(self.inner(), io);
        }

        /// Copy the records after `cursor` that are in the tail, under the
        /// journal's lock. Pass `beginning` to copy the whole tail.
        ///
        /// A cursor at or beyond the newest sequence yields an empty, complete
        /// batch. A cursor older than the tail yields the whole tail with
        /// `Batch.complete()` false: use `replay` or `follow` for the gap.
        /// Waiting and reading are separate: `waitPast` returns a sequence,
        /// then this call copies what is still held when it takes the lock.
        ///
        /// The batch owns everything it returns through `gpa`; release it
        /// with `Batch.deinit`. Events and all their storage are copied as they
        /// are in memory, without calling parse, write or migration hooks and
        /// whatever a hook made of them: bytes need not be text. Events must be
        /// finite trees of plain data. The exact
        /// stored bytes and original schema versions are preserved separately.
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn copySince(self: *Self, gpa: Allocator, io: Io, cursor: Seq) CopyError!*Batch {
            const batch = try gpa.create(Batch);
            errdefer gpa.destroy(batch);
            try State.copySince(self.inner(), gpa, io, cursor, &batch.state);
            return batch;
        }

        /// Block until there is a record after `cursor`, or until `nudge`, then
        /// return the newest sequence number known to the journal.
        /// `error.Timeout` when neither comes before `timeout`, which `.none`
        /// never does.
        ///
        /// The timeout is one deadline, taken when the call is made: records
        /// that arrive at or below the cursor do not start it again. A record
        /// that is there already is returned whatever the timeout.
        ///
        /// A nudge may return a number at or below the cursor. No records are
        /// returned: use `copySince`, `replay` or a subscription to read them.
        /// The tail may move between waiting and reading; `Batch.complete()`
        /// tells a reader whether it needs the disk to cover the gap.
        /// Safe to call from any task or thread, including several at once,
        /// except from inside a sink.
        pub fn waitPast(self: *Self, io: Io, cursor: Seq, timeout: Io.Timeout) WaitError!Seq {
            return State.waitPast(self.inner(), io, cursor, timeout);
        }

        /// A walk over every record after `cursor`, read from the disk.
        ///
        /// This is how a fold covers a history longer than memory: record data
        /// is one record and one read buffer at a time. It also snapshots two
        /// integers per segment it will cross. Release it with `deinit`.
        ///
        /// It reads the segments as they were when it was made. A `compact` or
        /// a `dropSegmentsBefore` beside it may leave it reading a file that
        /// has gone, which it reports as an error rather than as wrong records.
        ///
        /// Records appended while it runs may or may not appear: a `Replay`
        /// does not hold the journal's lock. `subscribe` and `follow` are the
        /// versions that miss nothing.
        ///
        /// A cursor below `oldestSeq() - 1` starts at the oldest record the
        /// log holds: what a `compact` or `dropSegmentsBefore` removed is
        /// not there to read. Compare the first record's `seq` with
        /// `cursor + 1` where a gap matters; `subscribe` refuses one.
        ///
        /// It writes nothing. A segment whose index is missing or stale is
        /// walked from its start rather than indexed on the way, because
        /// building an index is left to `open`, `refresh` and `seqAtOrAfter`.
        /// Choosing the scan holds the lock: the segment inventory, cached
        /// index handle and live index buffer belong to the journal. The
        /// returned walk owns its scan metadata and reads without that lock.
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn replay(self: *Self, io: Io, cursor: Seq) ReplayError!*Replay {
            const walk = try self.state.gpa.create(Replay);
            errdefer self.state.gpa.destroy(walk);
            try State.replay(self.inner(), io, cursor, &walk.state);
            return walk;
        }

        /// A walk over every record before `before`, newest first, read from
        /// the disk; null starts at the newest there is now. Release it with
        /// `deinit`.
        ///
        /// It proves what `replay` proves: each record's checksum, its number,
        /// its link to the one before it, across segments too, and that an
        /// atomic batch is whole. The first is checked against the record after
        /// it where there is one. What `replay` reports of a damaged record, it
        /// reports of the same one. A `before` past the newest record is null,
        /// and one at or below the oldest is a walk with nothing in it.
        ///
        /// A segment is read from its end, one read buffer at a time, so a walk
        /// that stops after ten records has read about ten, and one to the
        /// beginning reads what `replay` does. A `before` inside a segment
        /// costs up to `Options.index_interval_bytes` more, read to find it, or
        /// the segment up to there where its index is missing. That is done by
        /// the first `next`, under the journal's lock, as each segment is
        /// opened when the walk comes to it.
        ///
        /// A `compact`, a `retain` or a `dropSegmentsBefore` beside it does not disturb it:
        /// it goes on where the records are now, and ends at the oldest the log
        /// still holds. A `truncateAfter` that cuts the records it was to read
        /// next ends it with `DiscontinuousSeq`. On a `.read` journal, a
        /// writer that compacts in another process leaves it files that have
        /// gone or changed, until `refresh`.
        ///
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn replayBack(self: *Self, io: Io, before: ?Seq) ReplayError!*ReplayBack {
            const walk = try self.state.gpa.create(ReplayBack);
            errdefer self.state.gpa.destroy(walk);
            try State.replayBack(self.inner(), io, before, &walk.state);
            return walk;
        }

        /// A walk over every record after `position`, starting at the byte
        /// after the last record the walk that handed it back had read.
        ///
        /// This is `replay` for a reader that comes back: a follower that
        /// wakes at every append keeps the position its last pass ended at
        /// and starts the next pass there, in the file and at the offset it
        /// stopped, instead of seeking by its cursor and reading its way
        /// forward to it. The records are the ones `replay(position.cursor)`
        /// gives, checked the same way, the chain included: the first one is
        /// checked against the last one the position names.
        ///
        /// That record is read back before anything else, and must be where
        /// the position says, with the sequence number and checksum it says.
        /// When it is not -- its segment was rewritten by a `compact` or
        /// dropped, the log was cut by `truncateAfter` and written again --
        /// the answer is `error.StalePosition`, and a `replay` from
        /// `position.cursor` is the way on (compare `oldestSeq` with the cursor
        /// to learn whether records were dropped before the reader had them).
        /// A position that names no record is `replay(position.cursor)`.
        ///
        /// A record the writer has not finished is not read, and a walk that
        /// stops in front of one hands back a position in front of it: a
        /// walk from there reads it once it is whole. Records appended in one
        /// `appendAll` are read as the walk finds them, all of them once the
        /// batch is committed.
        ///
        /// The segments it will cross are decided under the journal's lock,
        /// from what is committed then; the walk itself reads without it.
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn replayAt(self: *Self, io: Io, position: Position) ReplayAtError!*Replay {
            const walk = try self.state.gpa.create(Replay);
            errdefer self.state.gpa.destroy(walk);
            try State.replayAt(self.inner(), io, position, &walk.state);
            return walk;
        }

        /// A reader of every record after `from` that goes on as records are
        /// appended: `next` until it is null, `wait`, and again.
        ///
        ///     while (true) {
        ///         while (try follower.next(io)) |record| try take(record);
        ///         try follower.wait(io, .none);
        ///     }
        ///
        /// It finds its place again by itself after an append, a rotation or
        /// a compaction, and says what it missed: `lost` is the first record
        /// that was removed before it was read. Where the log no longer holds
        /// the record after `from`, `lost` says so from the start.
        ///
        /// The caller owns the follower and releases it before the journal,
        /// and one task uses it at a time. It costs one read buffer and one
        /// record. The segments of each pass are chosen under the journal's
        /// lock and read without it. A reader that is to go on after a restart
        /// keeps its place in a `Tailer`, and follows from its cursor.
        ///
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn follow(self: *Self, io: Io, from: Seq) FollowError!*Follower {
            const follower = try self.state.gpa.create(Follower);
            errdefer self.state.gpa.destroy(follower);
            try State.follow(self.inner(), io, from, &follower.state);
            return follower;
        }

        /// A walk over the records whose `at` is in `[lo, hi]`, both ends in:
        /// the records `replay` gives, checked the same way, in sequence order,
        /// not time order, those outside the window stepped over before their
        /// events are read.
        ///
        /// `at` need not rise with the sequence numbers, so the window is not a
        /// run of the log: the walk starts at the lowest sequence number whose
        /// `at` reaches `lo` (`seqAtOrAfter`, with what it costs), below which
        /// no record can be in the window. Past it, a segment whose lowest and
        /// highest `at` miss the window is left out without being opened, a
        /// segment whose `at` rose is left at its first record past `hi`, and
        /// any other segment is read whole, its records outside the window
        /// stepped over. Where the times rise, the walk so ends at the first
        /// record past `hi`. Across a segment it left out, the walk takes the
        /// checksum chain up again at the next segment's header, since there is
        /// nothing before it to check its first record against. The newest
        /// segment of a journal opened with `Options.access = .read` is read
        /// past what was known when the walk was made, so it is never left out
        /// or left early. `lo` above `hi` is an empty window. The segments it will cross are decided under the
        /// journal's lock, as `replay`'s are, and `rearmAt` keeps the window.
        ///
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn replayBetween(self: *Self, io: Io, lo: Time, hi: Time) SeekError!*Replay {
            const walk = try self.state.gpa.create(Replay);
            errdefer self.state.gpa.destroy(walk);
            try State.replayBetween(self.inner(), io, lo, hi, &walk.state);
            return walk;
        }

        /// A walk over the records whose key in the index `Event` declares as
        /// `name` is `key`, after `from`, oldest first: the records `replayAt`
        /// gives from `from` that have the key, and no others. An ordered
        /// index read by one key gives the records with that key.
        ///
        /// It opens only the segments that may hold the key: a sealed
        /// segment's index summary (an exact index's filter, an ordered
        /// index's lowest and highest key) is read once and kept in memory
        /// under `Options.summary_memory`, so a segment that cannot hold the
        /// key is passed over without a file being opened, and in one that
        /// may, its index file names the records to read, which are read and
        /// no others. The active segment's records are found through its
        /// indexes in memory. A segment with no index file that describes it
        /// (one sealed before the index was declared, one whose file was
        /// damaged or removed) is read whole, each record's key computed from
        /// its event; `indexStatus` counts these.
        ///
        /// No record is handed on by an index's say-so: each one read through
        /// a posting must be where the posting says, carry its sequence
        /// number, and give the key asked for when its event is decoded. One
        /// that does not marks the segment's index stale, and the rest of the
        /// segment is read whole.
        ///
        /// Unlike `replay`, it is not ended by a `compact` or a
        /// `dropSegmentsBefore` beside it: a segment whose file has gone
        /// since the read chose it is chosen again from where the read
        /// stands, so the records compaction keeps are read and those it
        /// removed are not.
        ///
        /// It is a `Replay`: `next`, `position`, `deinit`, and `rearmAt`, which
        /// keeps the key. Its position says it has every record with the key
        /// up to its cursor, and names the last record it read, which a
        /// `rearmAt` or a `readIndexed` from it reads back first, as
        /// `replayAt` does: one changed or removed is `error.StalePosition`.
        /// A record is read only once the whole of its batch is committed.
        /// The segments it will cross are chosen one at a time under the
        /// journal's lock; the records are read without it. Safe to call from
        /// any task or thread, except from inside a sink.
        pub fn readIndexed(self: *Self, io: Io, comptime name: []const u8, key: KeyOf(name), from: Position) ReplayAtError!*Replay {
            const walk = try self.state.gpa.create(Replay);
            errdefer self.state.gpa.destroy(walk);
            try State.readIndexed(self.inner(), io, name, key, from, &walk.state);
            return walk;
        }

        /// A walk over the records whose key in the ordered index `Event`
        /// declares as `name` is in `[lo, hi]`, both ends in, after `from`,
        /// in sequence order, not key order: `readIndexed` for a range of
        /// keys. A segment whose lowest and highest key miss the range is
        /// passed over unopened. `lo` above `hi` is an empty range. An exact
        /// index has no order, and a range of one does not compile.
        pub fn readRange(self: *Self, io: Io, comptime name: []const u8, lo: KeyOf(name), hi: KeyOf(name), from: Position) ReplayAtError!*Replay {
            const walk = try self.state.gpa.create(Replay);
            errdefer self.state.gpa.destroy(walk);
            try State.readRange(self.inner(), io, name, lo, hi, from, &walk.state);
            return walk;
        }

        /// Writes the index files of the oldest sealed segment that lacks a
        /// current file of some declared index: one sealed before the index
        /// was declared or its version raised, one whose file was damaged,
        /// removed or found not to describe it, one that sealed while its
        /// indexes in memory could not hold all its records. Null when every
        /// sealed segment has them, but one whose index no file can hold,
        /// having more records or bytes of keys than its 32-bit counts can
        /// say: that one is read whole. A program runs it on its own `Io`, a
        /// segment a call, as long as it likes: reads by key are right
        /// throughout, reading whole a segment that has no file yet.
        ///
        /// The segment is chosen and the files written under the journal's
        /// lock; the segment is read without it, each record's event decoded
        /// and its keys computed, so a build costs a replay of the segment.
        /// A segment compacted, cut or dropped while it was read is left for
        /// the next call. A cancel is taken at the reads and the writes. The
        /// files are written as a seal writes them, renamed into place with
        /// no sync. Checking which segments lack a file reads the files whose
        /// summaries the journal does not hold.
        pub fn buildIndexes(self: *Self, io: Io) BuildError!?BuildProgress {
            return State.buildIndexes(self.inner(), io);
        }

        /// Per declared index, how many sealed segments have a current file
        /// and how many lack one, how many segments reads by key have read
        /// whole for want of one, and how many files `buildIndexes` has
        /// written; and how many times the active segment sealed early
        /// because its indexes passed `Options.index_memory`. A file the
        /// journal holds no summary of is current when its header names the
        /// segment and the index: its header is read, into the stack, and the
        /// rest is left to the reads, which check it whole. One that cannot be
        /// read counts as missing. It allocates nothing.
        pub fn indexStatus(self: *Self, io: Io) Io.Cancelable!IndexStatus {
            return State.indexStatus(self.inner(), io);
        }

        /// Read every record of every segment back, through the checks a
        /// replay makes — the checksum, the envelope, the schema version and
        /// the sequence — and report how many there were.
        ///
        /// This is what `Options.verify = .full` runs at `open`, and it is
        /// what a caller runs on a journal it has reason to doubt. It costs
        /// the log rather than one segment. The scan is chosen under the
        /// lock and read without it; retention beside it may remove a file
        /// it needs, which is reported as an error.
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn verify(self: *Self, io: Io) ReplayError!Records {
            return State.verify(self.inner(), io);
        }

        /// The newest sequence number, or zero on an empty journal.
        ///
        /// Safe to call from any task or thread.
        pub fn lastSeq(self: *Self, io: Io) Io.Cancelable!Seq {
            return State.lastSeq(self.inner(), io);
        }

        /// The lowest sequence number whose record's timestamp is at or after
        /// `at`, or null when no record in the log has one.
        ///
        /// `at` is compared against the `at` each record was appended with —
        /// chronicle never reads a clock, so this is a search over the numbers
        /// you stored, in whatever unit you stored them in.
        ///
        /// The timestamps are not assumed to rise with the sequence numbers,
        /// because nothing makes a caller pass them in order. So the index
        /// carries each record's `at` beside its offset and its header carries
        /// the lowest and the highest in the segment: a segment whose highest
        /// is below `at` cannot hold a record that qualifies and is skipped
        /// without its file being opened, and one that is not skipped is
        /// answered from its index. The active segment's index is not sealed
        /// yet, so that one is walked — bounded by
        /// `Options.max_segment_bytes`, and only when its own timestamps say a
        /// record could be in there.
        ///
        /// An index that is missing, stale or from an older format is rebuilt
        /// on the way, as every other read does; a journal opened with
        /// `Options.access = .read` cannot write one and walks the segment
        /// instead. A record carrying no readable `at` is
        /// `error.CorruptRecord`, because a lookup by time cannot step over a
        /// record that has no time.
        ///
        /// Safe to call from any task or thread.
        pub fn seqAtOrAfter(self: *Self, io: Io, at: Time) SeekError!?Seq {
            return State.seqAtOrAfter(self.inner(), io, at);
        }

        /// The highest sequence number whose record carries an `at` at or
        /// before `at`, or null when none does: the mirror of `seqAtOrAfter`.
        ///
        /// `at` need not rise with the sequence numbers, so a record with a
        /// later `at` may sit below the answer: this is the newest record at
        /// or before the moment, not the end of a prefix of the log that is.
        /// A segment whose lowest `at` is past the moment is skipped without
        /// opening it; the segment that holds the answer is read from its
        /// index, halved when its timestamps rise, or walked otherwise, and
        /// the active segment is walked when its timestamps say it could hold
        /// one. Indexes are rebuilt on the way as `seqAtOrAfter` rebuilds
        /// them, and a record carrying no readable `at` is
        /// `error.CorruptRecord`.
        ///
        /// Safe to call from any task or thread.
        pub fn seqAtOrBefore(self: *Self, io: Io, at: Time) SeekError!?Seq {
            return State.seqAtOrBefore(self.inner(), io, at);
        }

        /// Read the directory again: pick up segments another process has
        /// added and the streams it has truncated, and rebuild the tail from
        /// what is there now.
        ///
        /// This is how a `.read` journal tails a writer in another process. A
        /// `Replay` already reads to the end of every segment it knows about,
        /// so this is what a reader needs when the writer has *rotated*. It
        /// costs a walk of the newest segment, while a writer has it open. An
        /// older segment is read again only when its file is not the one read
        /// before: one question of the filesystem each.
        ///
        /// On a writer whose last write failed, the records found are made
        /// durable before anyone is told of them, as `reconcile` does; it is
        /// `reconcile` that lets appends go on.
        ///
        /// Records it finds after the newest one this journal knew are
        /// handed to every subscribed sink, and a `waitPast` they move past
        /// returns: a `.read` journal's folds and waiters follow the writer
        /// through `refresh` the way a writer's follow its appends. After one
        /// that failed, the next hands on whatever the sinks have not had, and
        /// until then a read goes by the segments the journal knew before. A
        /// sink's own failure does not fail the call. A sink that is behind is
        /// brought on from the disk too; one whose next record is no longer in
        /// the log stays stale, for `recover` to answer.
        ///
        /// A log the writer has cut to below the newest record this journal
        /// knew leaves the sinks that had more stale. One cut and grown past
        /// that again since the last look cannot be told from one that only
        /// grew.
        ///
        /// Safe to call from any task or thread.
        pub fn refresh(self: *Self, io: Io) RefreshError!void {
            return State.refresh(self.inner(), io);
        }

        /// How many segments the log is spread over. One for a young journal;
        /// it grows by one every `Options.max_segment_bytes`.
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn segmentCount(self: *Self, io: Io) Io.Cancelable!usize {
            return State.segmentCount(self.inner(), io);
        }

        /// The oldest sequence number the log still holds — 1 until a `compact`
        /// or a `dropSegmentsBefore` drops a prefix, and one past `lastSeq` on
        /// a log with no records in it. Compare it against a cursor to see what
        /// a reader has missed for good. Past 1, `Status.history` tells whether the
        /// log says that what was before was dropped on purpose.
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn oldestSeq(self: *Self, io: Io) Io.Cancelable!Seq {
            return State.oldestSeq(self.inner(), io);
        }

        /// The `Options` the journal was opened with, copied under its lock.
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn openedWith(self: *Self, io: Io) Io.Cancelable!Options {
            return State.openedWith(self.inner(), io);
        }

        /// Copy the recovery and persistence state under the journal's lock.
        /// A later write or reconciliation may change it.
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn status(self: *Self, io: Io) Io.Cancelable!Status {
            return State.status(self.inner(), io);
        }

        /// `Stats`, read off the segments the journal already knows about: no
        /// file is opened and nothing is scanned.
        ///
        /// Safe to call from any task or thread.
        pub fn stats(self: *Self, io: Io) Io.Cancelable!Stats {
            return State.stats(self.inner(), io);
        }

        /// Register every fold in `sinks` and hand each of them every record
        /// after `from`, then every record appended afterwards.
        ///
        /// A fold built this way is built the same way whether the records came
        /// off the disk or arrived live, which is the point.
        ///
        /// `from` is the last record the folds hold already: `beginning` for
        /// empty ones, a snapshot's `seq` for folds restored from it. If it is
        /// past the newest record, the records up to it are not handed over
        /// when they come.
        ///
        /// Where records after `from` are gone from the log it is
        /// `error.HistoryDropped`, `beginning` included: a fold that starts
        /// after a `compact` starts from the snapshot. A caller who wants what
        /// is left passes `try (try journal.oldestSeq(io)).predecessor()`.
        ///
        /// The disk is read once for all of `sinks`, each record checked and
        /// parsed once, and one at a time, so folds over a year of records cost
        /// the largest record and not the year.
        ///
        /// A long history is read without the journal's lock: appends from
        /// other tasks go on beside it, and what they added is read next. The
        /// last 1024 records or fewer are handed over under the lock, and so
        /// is what is left after four such passes, however much a fast writer
        /// has added.
        ///
        /// It is all or none. On any error, a sink's own included, none of
        /// them is registered, and the folds may hold a prefix of the records.
        /// A record appended beside the call lands in all of them. A `compact`
        /// or a `dropSegmentsBefore` beside it that removes a record not
        /// handed over yet makes it `error.HistoryDropped`. A `truncateAfter`
        /// beside it that cuts back to before where a sink has got to leaves
        /// that sink registered and stale, as if it had come right after the
        /// call: `status` counts it, and `recover` answers for it.
        ///
        /// The sinks are called in the order given for every record, after
        /// those registered before them. `sinks` is borrowed for the call; the
        /// sinks it points at are the caller's, and stay where they are until
        /// `unsubscribe`. Registering one that is registered already is a
        /// mistake that stops the program.
        ///
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn subscribe(self: *Self, io: Io, sinks: []const *Sink, from: Seq) SubscribeError!void {
            return State.subscribe(self.inner(), io, sinks, from);
        }

        /// Bring those of `sinks` that are stale to the newest record, and say
        /// what keeps one from it. It does nothing for a current one.
        ///
        /// A sink goes stale when its `applyFn` fails, when a `truncateAfter`
        /// cuts a record it had, or when a `refresh` or `reconcile` could not
        /// read what it was to be handed. Until it is current again:
        ///
        /// * One with no `resetFn` is as it was before the record it failed
        ///   at. Each append offers it that record and those after it, while
        ///   they are in memory; this call reads them from the disk.
        /// * One with a `resetFn` that failed at a record, or had one that was
        ///   cut, holds nothing to rely on, and no append calls it. This call
        ///   has it start again, and then hands it every record after the one
        ///   its `resetFn` returned.
        ///
        /// `error.HistoryDropped`: records after a sink's position are gone. A
        /// fold with a `resetFn` that starts from the snapshot is spared it,
        /// and where a `compact` beside the call removed what it was still to
        /// be handed, the next call starts it from the newer snapshot. One
        /// without is unsubscribed, restored and subscribed again.
        /// `error.HistoryRewritten`: a sink with no `resetFn` had a record that
        /// was cut, and is left the same way.
        ///
        /// Every sink is brought as far as it goes, whatever becomes of the
        /// others, and the first one's error is returned. After a failure to
        /// read, or a cancel, each stays where it has got to, and the call is
        /// made again.
        ///
        /// The sinks are registered, each named once. A sink another task is
        /// recovering is waited for. A long history is read without the
        /// journal's lock, as `subscribe` reads it, and a `resetFn` runs
        /// without it.
        ///
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn recover(self: *Self, io: Io, sinks: []const *Sink) RecoverError!void {
            return State.recover(self.inner(), io, sinks);
        }

        /// Drop a fold registered by `subscribe`. It is not called again once
        /// this has returned, and may be moved or freed. The remaining folds
        /// keep the order they were registered in.
        ///
        /// This is what a reconnecting client's fold needs: it is added when
        /// the client arrives and dropped when it goes, rather than living
        /// until the journal closes.
        ///
        /// It cannot fail and takes no cancel, so it belongs in a `defer`. A
        /// sink that is not registered is no mistake: nothing is done. Where
        /// another task is subscribing or recovering the sink, it waits for
        /// that to end.
        ///
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn unsubscribe(self: *Self, io: Io, sink: *Sink) void {
            return State.unsubscribe(self.inner(), io, sink);
        }

        /// Every named reader that has committed a cursor beside this log,
        /// and the number each of them last committed.
        ///
        /// A cursor file is written by whoever holds the name, in whatever
        /// process; this reads the directory rather than any register this
        /// journal keeps, so a reader in another process is in the list.
        ///
        /// The list owns its items and names through `gpa`, as a batch from
        /// `copySince` does; release it with `Readers.deinit`. It remains
        /// valid after the journal closes.
        ///
        /// Safe to call from any task or thread.
        pub fn readers(self: *Self, gpa: Allocator, io: Io) TailerError!*Readers {
            const list = try gpa.create(Readers);
            errdefer gpa.destroy(list);
            try State.readers(self.inner(), gpa, io, &list.state);
            return list;
        }

        /// The lowest cursor any named reader has committed, or null when no
        /// reader has committed one.
        ///
        /// This is what retention is for: every record at or below it has
        /// been handled by every reader that keeps a cursor, so
        /// `dropSegmentsBefore(minCursor)` drops only what they are all past, and
        /// so does a `retain` whose `keep_after` it is.
        /// A reader that keeps no cursor is not in the answer, because
        /// nothing beside the log says it exists.
        ///
        /// Safe to call from any task or thread.
        pub fn minCursor(self: *Self, io: Io) TailerError!?Seq {
            return State.minCursor(self.inner(), io);
        }

        /// Open the named reader `name`, reading back the cursor it last
        /// committed — zero if it has never committed one.
        ///
        /// The name becomes a filename beside the log, so it is one path
        /// component of lowercase letters, digits, `-` and `_`; anything else is
        /// `error.InvalidName`. Release the handle with `Tailer.deinit`, which
        /// leaves the cursor file where it is.
        ///
        /// Safe to call from any task or thread.
        pub fn tailer(self: *Self, io: Io, name: []const u8) TailerError!*Tailer {
            const tail = try self.state.gpa.create(Tailer);
            errdefer self.state.gpa.destroy(tail);
            try State.tailer(self.inner(), io, name, &tail.state);
            return tail;
        }

        /// Write `state_bytes` and the current sequence number to
        /// `<path>/snapshot`, replacing any snapshot there.
        ///
        /// `state_bytes` is opaque to chronicle: whatever your fold serialises
        /// to. It is stored base64-encoded in a JSON object, so the snapshot
        /// file is text however binary the state is.
        /// A document larger than `Options.max_snapshot_bytes` is refused
        /// with `error.SnapshotTooLarge` before it replaces the old snapshot.
        ///
        /// The replacement is written to a neighbouring temporary file under a
        /// name drawn at random, made durable, and then renamed over the
        /// destination, so a reader never sees a half-written snapshot. The
        /// records it covers are made durable first, whatever `Options.sync`
        /// asks of appends. Once a `compact` or a `dropSegmentsBefore` has
        /// removed those records, the snapshot is the only copy of what they
        /// added up to.
        ///
        /// Safe to call from any task or thread.
        pub fn snapshot(self: *Self, io: Io, state_bytes: []const u8) SnapshotError!void {
            return State.snapshot(self.inner(), io, state_bytes);
        }

        /// Delete every whole segment whose records are all at or before `seq`,
        /// and report how many went.
        ///
        /// This is the cheap half of retention: one `unlink` per segment, no
        /// record rewritten, the newest segment never removed. Call it after a
        /// `snapshot` that covers `seq`. Nothing calls it for you — history
        /// goes when you say so and not before.
        ///
        /// Before the first segment goes, the oldest one kept is made to say
        /// that the log begins at it, durably and under every `Options.sync`:
        /// what tells a log that was cut on purpose from one that lost files,
        /// which an open refuses (`HistoryMissing`). chronicle 0.13 and before
        /// refuse such a log, by name. `Status.history` is `.dropped` from
        /// then on.
        ///
        /// The records that survive keep their sequence numbers. A cursor from
        /// before the cut yields what is left, and `Batch.complete()` is how a
        /// reader notices.
        ///
        /// Safe to call from any task or thread.
        pub fn dropSegmentsBefore(self: *Self, io: Io, seq: Seq) DropError!u64 {
            return State.dropSegmentsBefore(self.inner(), io, seq);
        }

        /// Drop the oldest whole segments while the log is past any limit
        /// `retention` sets, and report how many went. `.{}` drops none.
        ///
        ///     // Thirty days, or a gigabyte, but nothing a reader has yet to read.
        ///     _ = try journal.retain(io, .{
        ///         .before = thirty_days_ago,
        ///         .max_bytes = .fromRaw(1 << 30),
        ///         .keep_after = try journal.minCursor(io),
        ///     });
        ///
        /// It is `dropSegmentsBefore` with the number worked out under the
        /// same lock, and leaves what that leaves. A segment goes whole or
        /// stays, so what is kept may pass a limit by a segment less a record:
        /// `Options.max_segment_bytes` and `max_segment_records` say how finely
        /// it cuts. The newest segment always stays.
        ///
        /// chronicle does not ask what the time is and runs nothing by itself: `before` is a
        /// moment on the clock the records were stamped by, and the program
        /// calls this when it likes. A segment's newest time comes from its
        /// index, and one whose index is gone has it built again.
        ///
        /// Safe to call from any task or thread.
        pub fn retain(self: *Self, io: Io, retention: Retention) DropError!u64 {
            return State.retain(self.inner(), io, retention);
        }

        /// Drop every record after `seq`, so that `lastSeq` becomes `seq` and
        /// the next `append` writes `seq + 1`.
        ///
        /// This is the one call that moves the sequence backwards, and the
        /// numbers it frees are handed out again — so a reader holding a
        /// cursor past `seq` is holding a cursor into a history that no longer
        /// exists, and has to be told. It is for rolling back records a crash
        /// left half-meant, not for retention: `compact` and
        /// `dropSegmentsBefore` are that, and they never reuse a number.
        ///
        /// Whole segments past the cut are unlinked newest first, so what is
        /// left is always a continuous prefix; the segment the cut falls
        /// inside is then shortened to the record boundary, which is what
        /// `open` already does to repair a torn tail. A crash at any point
        /// leaves a log that opens — possibly one still holding records this
        /// call was asked to drop, so call it again.
        ///
        /// `seq` may be one below the oldest record, which empties the log and
        /// leaves the sequence at `seq`. Below that it is `error.SeqTooOld`.
        /// A `seq` inside an atomic batch, with records of it on both sides, is
        /// `error.SeqInsideBatch`: a batch is there whole or not at all. Both
        /// are refused before anything is changed.
        ///
        /// A snapshot taken after `seq` describes records this cuts, so it is
        /// removed first; `loadSnapshot` then finds none, and the fold
        /// replays from the start of the log. A snapshot that cannot be read
        /// does not say what it describes, so nothing is cut and the error is
        /// `loadSnapshot`'s: `error.CorruptSnapshot`, `error.SnapshotTooLarge`
        /// or `error.UnsupportedFormat`. A `snapshot` taken first replaces it.
        ///
        /// Owned batches remain valid. A sink that had one of the records cut is
        /// stale until `recover`; the others go on with the next `append`.
        ///
        /// Safe to call from any task or thread.
        pub fn truncateAfter(self: *Self, io: Io, seq: Seq) TruncateError!void {
            return State.truncateAfter(self.inner(), io, seq);
        }

        /// Rewrite the log keeping only the records after `keep_after_seq`, and
        /// read it back.
        ///
        /// Whole segments are unlinked; the one segment the cut falls inside is
        /// rewritten to a neighbouring file and renamed into place, so the
        /// directory always holds a whole log. Kept records are copied byte for
        /// byte — no re-encoding, so a record read back through `migrate` or
        /// the `unknown` arm keeps the version and the payload it was written
        /// with.
        ///
        /// The sequence number continues even when nothing is kept, because a
        /// segment's name is the record that will go into it: `compact` on a
        /// journal of five records asked to keep nothing leaves an empty log
        /// whose next `append` is six.
        ///
        /// Once it has returned, the records up to `keep_after_seq` are gone for
        /// good, a power cut included. After an error or a crash some or all of
        /// them may still be there, always as one unbroken run up to the newest
        /// record, and calling `compact` again finishes. Where the cut falls
        /// inside a segment, the next writer's open or `reconcile` may finish it
        /// first. One that keeps nothing is finished by no open: a journal that
        /// is to be empty is compacted again.
        ///
        /// The oldest segment kept says from then on that the log begins at it,
        /// as `dropSegmentsBefore` has it say.
        ///
        /// Owned batches remain valid; subscribed sinks are not called again. A
        /// sink that is stale does not hold a record back from this: where its
        /// next one goes, `recover` says so.
        ///
        /// Safe to call from any task or thread.
        pub fn compact(self: *Self, io: Io, keep_after_seq: Seq) CompactError!void {
            return State.compact(self.inner(), io, keep_after_seq);
        }

        /// Copy the journal into the directory `dest`, creating it if it is
        /// not there, and return the newest sequence number the copy holds.
        ///
        /// The copy is a prefix of this log and opens as a journal of its own:
        /// every sealed segment whole, the newest one up to its last complete
        /// record at the moment of the call, the sealed indexes beside their
        /// segments and the snapshot beside the log. The copy is opened by
        /// pointing `open` at `dest`, and it takes its own lock when something
        /// does.
        ///
        /// Taken by the writer this holds the journal's lock, so nothing can
        /// move underneath it. Taken by a reader beside a live writer — which
        /// is the point of calling it *hot* — the newest segment's length is
        /// measured and its newlines walked here, so the copy still ends at a
        /// record boundary however far the writer had got; records appended
        /// while it runs may or may not be in it. What a reader cannot survive
        /// is the writer unlinking or replacing a segment mid-copy, which comes
        /// back as an error rather than as a copy with a hole in it: take it
        /// again. A
        /// reader's backup reads the directory again first, as `refresh`
        /// does, sinks and waiters with it.
        ///
        /// The lock is not copied, and neither are the cursor files of named
        /// readers: those belong to the readers of *this* directory.
        ///
        /// Each copy is written under a temporary beside its name, a shared
        /// clone where the filesystem makes one, and the copies are made
        /// durable together with the destination directory: one airlock
        /// batch, a writeout of each file and the device calls airlock plans
        /// for a batch (`airlock.Batch.device_calls`: a barrier and one flush
        /// on macOS, a flush before the renames and one after on Windows),
        /// where a sync of each would flush the device once per file.
        /// Nothing is under a copy's name until the whole copy is.
        ///
        /// Safe to call from any task or thread.
        pub fn backup(self: *Self, io: Io, dest: []const u8) BackupError!Seq {
            return State.backup(self.inner(), io, dest);
        }

        /// What `replay` returns: an allocated walk over the log, its fields private.
        /// Keep its pointer and release it exactly once, before the journal.
        pub const Replay = facade.ReplayOwner(State, Position);
        /// What `replayBack` returns: an allocated walk from the newest record
        /// to the oldest, its fields private. Keep its pointer and release it
        /// exactly once, before the journal.
        pub const ReplayBack = facade.ReplayBackOwner(State);
        /// What `follow` returns: an allocated reader that goes on as the log
        /// grows, its fields private. Keep its pointer and release it exactly
        /// once, before the journal.
        pub const Follower = facade.FollowerOwner(State);
        /// An allocated named reader and the cursor it has committed, its fields private.
        /// Keep its pointer and release it exactly once, before the journal.
        ///
        /// A cursor is a `Seq` — the sequence number a reader has finished
        /// with — and this is that number with a name and somewhere to live:
        /// `<path>/<name>.cursor`, replaced whole the way a snapshot is, so a
        /// reader that restarts picks up where it left off without the program
        /// around it having to keep the number anywhere.
        ///
        /// **A tailer writes nothing to the log.** Its cursor file is the one
        /// file a journal opened with `Options.access = .read` creates, and it
        /// creates no other: no repair, no index, no compaction, no record. So
        /// any number of readers, under any number of names, in any number of
        /// processes, beside a live writer.
        ///
        /// Nothing advances the cursor for you. `replay` reads from where it
        /// is, and `commit` is what moves it — after the records have been
        /// handled, so that a crash in between replays them again rather than
        /// losing them. On a writer it makes them durable first, where an
        /// append has not. It may move backwards, which is how a reader is asked
        /// to do a stretch of history over.
        pub const Tailer = facade.TailerOwner(State, Replay);
    };
}
