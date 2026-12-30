//! The private state and operations behind the managed owners.
//! chronicle.zig is the package API, and documents every declaration it
//! hands out; this file documents only what it keeps to itself.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const continuity = @import("journal/continuity.zig");
const Log = @import("journal/Log.zig");
const Crc32c = @import("warp").Crc32c;
const aegis = @import("aegis");
const jsonl = @import("journal/jsonl.zig");
const strand = jsonl.strand;
const json = strand.json;
const envelope = @import("journal/envelope.zig");
const Encoding = @import("journal/Encoding.zig");
const Turns = @import("journal/Turns.zig");
const values = @import("journal/values.zig");
const owned_copy = @import("journal/copy.zig");
const streams = @import("journal/streams.zig");
const subscriptions = @import("journal/subscriptions.zig");
const follower = @import("journal/follower.zig");
const field_index = @import("journal/index.zig");

/// A field index an event declares: `pub const chronicle = .{ .indexes = &.{
/// index("account", 1, .exact, accountOf) } }`.
pub const declareIndex = field_index.declare.index;
/// How a field index compares its keys: `exact` for equality, `ordered` for ranges.
pub const IndexKind = field_index.declare.Kind;

pub const Seq = values.Seq;
pub const Bytes = values.Bytes;
pub const Records = values.Records;
pub const Time = values.Time;
pub const Stream = streams.Stream;
pub const StreamVersion = streams.StreamVersion;
pub const no_version = streams.no_version;

/// A record's place in its stream.
pub const StreamAt = struct {
    id: []const u8,
    version: StreamVersion,
};
pub const beginning = values.beginning;

pub const Raw = json.Raw;

pub const OnTruncated = Log.OnTruncated;
pub const OnMissing = Log.OnMissing;
pub const History = Log.History;
pub const Retention = Log.Retention;

pub const Access = Log.Access;

pub const Sync = Log.Sync;

pub const Every = Log.Every;

pub const Duration = values.Duration;

pub const Flush = Log.Flush;

pub const flush: Flush = Log.flush;

pub const lock_name = Log.lock_name;
pub const snapshot_name = Log.snapshot_name;
pub const segment_extension = Log.segment_extension;
pub const index_extension = Log.index_extension;
pub const cursor_extension = Log.cursor_extension;

pub const Verify = enum {
    /// One line of each segment, which is enough to know the sequence runs
    /// from the first record to the last without a gap, and the newest
    /// records, as many as the tail keeps. The newest segment is read once
    /// besides, unless its index says that it was synced and closed. A
    /// damaged record further back, in the newest segment as in an older one,
    /// is refused by the read that meets it. The cost is one segment at most.
    quick,
    /// Every record of every segment, through the checks a replay makes: the
    /// checksum, the envelope, the schema version and the sequence. The cost
    /// is the log, which is why it is not the default.
    full,
};

pub fn segmentName(base_seq: Seq) [Log.name_digits + segment_extension.len:0]u8 {
    return Log.segmentName(segment_extension, base_seq);
}

pub fn indexName(base_seq: Seq) [Log.name_digits + index_extension.len:0]u8 {
    return Log.segmentName(index_extension, base_seq);
}

pub const document_format: u32 = 1;

/// How many passes over the files a `subscribe`, a `recover` or a listing of
/// the streams makes without the lock before it reads what is left under it: a
/// writer that appends, or moves its records, as fast as it reads would keep it
/// behind for ever.
const unlocked_passes = 4;
/// How many records are few enough to be handed on under the lock.
const locked_records: Records = .fromRaw(1024);
/// The most records whose place in `State.staged` is kept from one group of
/// appends to the next.
const kept_staged = 1024;

/// The documents beside the log, as they are written: the format first, so a
/// reader knows which shape the rest is before it reads it.
const CursorDocument = struct { fmt: u32, seq: u64 };
const SnapshotDocument = struct { fmt: u32, seq: u64, state: []const u8 };

pub fn checksum(covered: []const u8) u32 {
    return Crc32c.hash(covered);
}

pub const Position = struct {
    /// The reader has every record up to and including this sequence
    /// number: what it would pass to `replay`.
    cursor: Seq,
    /// The last record the walk read, handed on or stepped over; null when
    /// it read none, in which case `replayAt` is `replay` from `cursor`.
    last: ?Last = null,

    pub const Last = struct {
        seq: Seq,
        /// The segment holding it, by the sequence number it is named after.
        segment: Seq,
        /// Where its line starts in the segment's file, and where the next
        /// one starts.
        start: Bytes,
        end: Bytes,
        /// Its checksum, which the record after it carries as its back-link.
        checksum: u32,
    };

    /// A position that is only a cursor: `replayAt` from it is `replay`.
    pub fn after(cursor: Seq) Position {
        return .{ .cursor = cursor };
    }
};

pub fn Journal(comptime Event: type) type {
    return struct {
        const Self = @This();

        /// The field indexes `Event` declares (`pub const chronicle = .{ .indexes = ... }`).
        const declared = field_index.declare.Declared(Event);

        // Only the journal facade hands out access to this state.

        /// The configuration supplied at open, which a caller sees through
        /// `openedWith`. Fixed for the journal's life, so the journal itself
        /// reads it without the lock.
        config: Options,

        //-------------------------------------------------------------- internals

        /// The allocator every allocation comes from. Owned by the caller; the
        /// journal never outlives it.
        gpa: Allocator,
        /// Everything that changes once the journal is open, behind the one
        /// lock. Reached only through a guard, which is what a helper that
        /// needs the lock asks for in its signature.
        state: aegis.BlockingGuarded(State),
        /// The appends that wait for one another, and which of them writes for
        /// all. Apart from `state`, which the one that writes holds.
        turns: Turns = .{},
        /// Signaled under the lock by every append and every nudge, and
        /// waited on by `waitPast`. aegis's condition rather than a futex word
        /// of this package's: it takes a cancel that lands in the same
        /// instant as a signal for the cancel, so a reader stopped as a
        /// record arrives is stopped.
        changed: aegis.Condition,
        /// Signaled under the lock when a `subscribe` or a `recover` gives
        /// back the sinks it had, and waited on by whoever has to call one of
        /// them next, or never again.
        recovered: aegis.Condition,
        /// The most records a `subscribe` or a `recover` leaves to be handed on
        /// under the lock while it has passes left without it, so how much
        /// reading an append waits for. Always `locked_records`, but in this
        /// package's test of every order: a lower number has a short history
        /// walked without the lock first, as only a long one is otherwise, and
        /// that test writes and reads its history once for each order. Set
        /// before another task has the journal, and read without the lock.
        few_enough: Records = locked_records,

        /// The active segment's field indexes, built as records are appended
        /// and written beside it when it seals. Stale when they may not hold
        /// every record of the active segment (it was open before, or a batch
        /// was taken back, or the log was read again): then the segment seals
        /// with no field index files, and the next starts clean.
        const Indexes = struct {
            pendings: [declared.count]field_index.build.Pending,
            budget: field_index.build.Budget,
            /// The active segment the pendings describe.
            base: Seq = values.beginning,
            stale: bool = true,
            /// Where an index file is built before it is written.
            buf: std.ArrayList(u8) = .empty,
            /// The sealed segments' indexes' summaries, read for reads by key.
            summaries: field_index.read.Summaries,
            /// The sealed segments' indexes that no file can hold, as
            /// `buildIndexes` found: not built again.
            unindexable: std.ArrayList(field_index.read.Summaries.Of) = .empty,
            /// Per index, how many segments reads by key have read whole for
            /// want of a current index file.
            scanned: [declared.count]u64 = @splat(0),
            /// Per index, how many segments' files `buildIndexes` has written.
            rebuilt: [declared.count]u64 = @splat(0),
            /// How many times the active segment was sealed early for its
            /// indexes' memory.
            sealed_early: u64 = 0,

            fn init(gpa: Allocator, options: Options) Indexes {
                return .{ .pendings = @splat(.{}), .budget = .init(gpa, indexMemory(options)), .summaries = .init(options.summary_memory) };
            }

            fn deinit(ix: *Indexes, gpa: Allocator) void {
                for (&ix.pendings) |*p| p.deinit(&ix.budget);
                ix.buf.deinit(gpa);
                ix.summaries.deinit(gpa);
                ix.unindexable.deinit(gpa);
            }

            /// Whether no file can hold the index `of`.
            fn isUnindexable(ix: *const Indexes, of: field_index.read.Summaries.Of) bool {
                for (ix.unindexable.items) |each| if (std.meta.eql(each, of)) return true;
                return false;
            }

            /// The segments were read again or rewritten: the active
            /// segment's indexes may not hold its records, and a summary may
            /// describe a segment that is not there.
            fn reread(ix: *Indexes, gpa: Allocator) void {
                ix.stale = true;
                ix.summaries.clear(gpa);
                ix.unindexable.clearRetainingCapacity();
            }
        };

        /// `Options.index_memory`, or the size its comment gives.
        fn indexMemory(options: Options) Bytes {
            if (options.index_memory) |given| return given;
            // Each index's need for a full segment; a sum past 64 bits is no limit.
            var total = values.no_bytes;
            inline for (0..declared.count) |i| {
                total = total.add(field_index.build.fullSegment(options.max_segment_bytes, declared.kind(i), declared.longestKey(i))) catch values.furthest;
            }
            return total;
        }

        /// What the lock guards.
        const State = struct {
            /// The segments, the indexes, the lock and the directory.
            log: Log,
            /// The newest records, oldest first. A record and the arena owning
            /// every slice in it enter and leave the tail together.
            tail: Tail,
            /// The length of the last record encoded, which sizes the next one's
            /// buffer.
            record_hint: usize,
            /// The line of a record nothing keeps — no tail, no sink, no
            /// round-trip check — written here and handed to the log, which
            /// copies it. Reused, so once it has held a record that long such an
            /// append allocates nothing.
            line: std.ArrayList(u8),
            /// The records of the group being written that the tail takes once
            /// it is. Empty whenever the lock is free.
            staged: std.ArrayList(Built) = .empty,
            /// The sinks, and how far each of them has got.
            subscriptions: Subscriptions,
            /// Bumped by `nudge`: a wake with no record behind it.
            nudges: u64,
            /// Bumped before the records in the files are cut, rewritten,
            /// removed or read again: a walk chosen before it may read what
            /// is not there.
            moves: u64,
            /// The sequence number of the newest record, or zero. Read it with
            /// `lastSeq`, which takes the lock.
            seq: Seq,
            /// The streams: the active segment's, the heads looked up, and
            /// where each truncated stream now starts.
            streams: streams.Book,
            /// The active segment's field indexes.
            indexes: Indexes,

            /// Take back the lines staged since `from`, when the newest record
            /// was `newest`, so that a batch which could not be formed leaves the
            /// log exactly as it was, with what was staged before it. Nothing
            /// staged was published, so the tail and the sinks never saw it.
            ///
            /// What is on the disk has to end at a record boundary whatever
            /// happened. Nothing here was ever acknowledged, so nothing is lost
            /// by it.
            fn unstage(s: *State, io: Io, from: Log.Mark, newest: Seq) void {
                s.forgetStaged(newest, from.segments);
                s.log.discardStaged(io, from) catch {
                    // The log could not be put back. What this process staged
                    // may reach the disk as records it never acknowledged, so it
                    // must not append after them until `reconcile` has read
                    // what is there.
                    s.log.write_failed = true;
                };
            }

            /// The records after `newest` were staged and are not published: the
            /// book and the field indexes forget them. There were `segments`
            /// segments before the first of them.
            fn forgetStaged(s: *State, newest: Seq, segments: usize) void {
                s.indexes.stale = true;
                // The segment they began in was sealed with some of them.
                if (s.log.segments.items.len != segments) {
                    s.streams.stale = true;
                } else s.streams.forgetAfter(newest);
            }

            /// Let go of the staged records after the first `kept`.
            fn releaseStaged(s: *State, kept: usize) void {
                for (s.staged.items[kept..]) |*item| item.release();
                s.staged.shrinkRetainingCapacity(kept);
            }

            /// The records in the files are about to be cut, rewritten or read
            /// again. Called before the log does any of it, so that whatever
            /// fails after, a walk chosen before knows, and what the book and
            /// the indexes say of the segments is asked of the files again.
            fn filesMove(s: *State, gpa: Allocator) void {
                s.moves +%= 1;
                s.streams.stale = true;
                s.indexes.reread(gpa);
            }

            /// The tail after a cursor. The window borrows the state: it is good
            /// until the guard it came from is released.
            fn tailSince(s: *const State, cursor: Seq) TailWindow {
                const items = s.tail.entries.items;
                // A cursor behind that has fallen off the front of the tail.
                if (values.below(cursor, s.tailReach())) return .{ .records = items, .complete = false };
                // The records the cursor has already passed: found by number,
                // since a removed record's stub leaves a gap in the tail.
                const skip = std.sort.partitionPoint(OwnedRecord, items, cursor, struct {
                    fn atOrBefore(c: Seq, item: OwnedRecord) bool {
                        return values.atMost(item.record.seq, c);
                    }
                }.atOrBefore);
                return .{ .records = items[skip..], .complete = true };
            }

            /// The lowest cursor the tail holds every record after.
            fn tailReach(s: *const State) Seq {
                const items = s.tail.entries.items;
                if (items.len == 0) return s.seq;
                return values.predecessor(items[0].record.seq) orelse values.beginning;
            }

            /// Hand each registered sink the records it has not had, from the
            /// tail: the ones just appended, and behind them those it failed
            /// at before. A sink the tail does not reach back to is left for
            /// `recover`. No sink's failure is an append's.
            fn feed(s: *State, io: Io) void {
                const places = s.subscriptions.places.items;
                s.subscriptions.offerAgain();
                const from = Subscriptions.begin(places, s.tailReach(), s.seq) orelse return;
                for (s.tailSince(from).records) |owned| {
                    if (Subscriptions.hand(places, io, owned.record) == .by_none) return;
                }
                Subscriptions.passed(places, s.seq);
            }

            fn clearTail(s: *State) void {
                s.tail.removePrefix(s.tail.entries.items.len);
            }

            /// Evict records whose segment retention just removed from the log.
            fn dropTailBefore(s: *State, first_seq: Seq) void {
                var drop: usize = 0;
                while (drop < s.tail.entries.items.len and values.below(s.tail.entries.items[drop].record.seq, first_seq)) : (drop += 1) {}
                s.tail.removePrefix(drop);
            }
        };

        pub const Record = struct {
            /// Position in the log. The first record of a journal that has
            /// never been compacted is 1, and it rises by one per record. It is
            /// written as a JSON integer, so `maxInt(i64)` is the last one a
            /// journal can hold; see `AppendError.SequenceExhausted`.
            seq: Seq,
            /// Whatever the appender passed as `at`: milliseconds since the
            /// Unix epoch. chronicle never reads a clock.
            at: Time,
            /// The schema version this record was written at. Equal to the
            /// journal's `Options.schema_version` unless it was written by an
            /// older writer and read back through `Options.migrate` or the
            /// `unknown` arm.
            version: u32,
            /// Its stream and its version in it, or null for a record in no
            /// stream. The id is a slice of `bytes`.
            stream: ?StreamAt = null,
            /// The parsed event.
            event: Event,
            /// This record's exact line on disk, without the trailing newline.
            /// Appending it to a stream reproduces the durable form with no
            /// re-encoding.
            bytes: []const u8,
        };

        /// Only the batch facade hands out access to this state.
        pub const Batch = struct {
            /// The records, oldest first. Empty when the cursor is caught up.
            records: []const Record,
            /// Whether no records between the cursor and the newest sequence
            /// known at the time of the copy are missing. False means the
            /// tail no longer reaches back that far: use `replay` or
            /// `follow` to read the disk.
            complete: bool,
            // Managed JSON containers retain this allocator's context. The
            // batch is allocated before its arena hands out any storage.
            arena: std.heap.ArenaAllocator,

            /// Release every record and all its referenced data together.
            pub fn deinit(batch: *Batch) void {
                batch.arena.deinit();
                batch.* = undefined;
            }
        };

        /// One tail entry owns its record and all the memory it references.
        const OwnedRecord = struct {
            record: Record,
            arena: *std.heap.ArenaAllocator,
        };

        /// Allocator contexts retained by events must survive moving owners.
        fn createArena(gpa: Allocator) Allocator.Error!*std.heap.ArenaAllocator {
            const arena = try gpa.create(std.heap.ArenaAllocator);
            arena.* = .init(gpa);
            return arena;
        }

        fn destroyArena(arena: *std.heap.ArenaAllocator) void {
            const gpa = arena.child_allocator;
            arena.deinit();
            gpa.destroy(arena);
        }

        /// The bounded cache owns its entries and their byte count together.
        /// A rebuild is a separate cache until it has read the log whole.
        const Tail = struct {
            entries: std.ArrayList(OwnedRecord) = .empty,
            bytes: usize = 0,

            fn deinit(tail: *Tail, gpa: Allocator) void {
                tail.removePrefix(tail.entries.items.len);
                tail.entries.deinit(gpa);
                tail.* = .{};
            }

            fn appendAssumeCapacity(tail: *Tail, owned: OwnedRecord) void {
                aegis.assert.invariant(tail.entries.items.len < tail.entries.capacity, "the tail has room for the record");
                if (tail.entries.items.len != 0) {
                    aegis.assert.invariant(values.below(tail.entries.items[tail.entries.items.len - 1].record.seq, owned.record.seq), "the tail's records rise by seq");
                }
                tail.entries.appendAssumeCapacity(owned);
                tail.bytes += owned.record.bytes.len;
            }

            fn trim(tail: *Tail, options: Options) void {
                var drop: usize = 0;
                var held = tail.bytes;
                while (tail.entries.items.len - drop > values.limit(options.tail_records) or
                    (held > values.limit(options.tail_bytes) and drop < tail.entries.items.len))
                {
                    held -= tail.entries.items[drop].record.bytes.len;
                    drop += 1;
                }
                if (drop == 0) return;
                drop = @min(@max(drop, tail.entries.items.len / 2), tail.entries.items.len);
                tail.removePrefix(drop);
            }

            /// Release the prefix and move the surviving owners together.
            fn removePrefix(tail: *Tail, drop: usize) void {
                aegis.assert.invariant(drop <= tail.entries.items.len, "the prefix dropped is in the tail");
                if (drop == 0) return;
                for (tail.entries.items[0..drop]) |*owned| {
                    tail.bytes -= owned.record.bytes.len;
                    destroyArena(owned.arena);
                }
                const kept = tail.entries.items.len - drop;
                @memmove(tail.entries.items[0..kept], tail.entries.items[drop..]);
                tail.entries.shrinkRetainingCapacity(kept);
            }
        };

        /// A borrow used only while holding the journal's lock.
        const TailWindow = struct {
            records: []const OwnedRecord,
            complete: bool,
        };

        pub const Entry = struct {
            /// Stored as given; chronicle never reads a clock.
            at: Time,
            event: Event,
        };

        const Subscriptions = subscriptions.Subscriptions(Record);
        pub const Sink = Subscriptions.Sink;

        pub const SinkError = subscriptions.SinkError;

        pub const MigrateError = error{ OutOfMemory, Unmigratable };

        pub const Migrate = *const fn (arena: Allocator, from_version: u32, event: Raw) MigrateError!Event;

        pub const Options = struct {
            /// The version stamped into every record `append` writes, and the
            /// version records are expected to be at when read back.
            schema_version: u32 = 1,
            /// Whether this process writes to the journal at all. `.write`
            /// takes the exclusive advisory lock, and a second writer gets
            /// `error.Locked`; `.read` takes no lock, writes nothing, and is
            /// safe to run beside the writer.
            access: Access = .write,
            /// What to do with a final record the previous writer did not
            /// finish (see `OnTruncated`). Ignored under
            /// `.read`, which repairs nothing.
            on_truncated: OnTruncated = .drop,
            /// What to do with a log that has lost the files it began with
            /// (see `OnMissing`).
            on_missing: OnMissing = .fail,
            /// How much of the log `open` reads back before it returns.
            verify: Verify = .quick,
            /// Called for a record written at a version below
            /// `schema_version`. Without it, such a record becomes the `Event`
            /// arm named `unknown` if there is one — typed `void`, `Raw` or
            /// `strand.json.Value` — and `error.OlderSchema` if there is not.
            migrate: ?Migrate = null,
            /// How often `append` makes the bytes it wrote durable. The
            /// default is the durable one; README.md states what each level
            /// promises and what it gives up.
            sync: Sync = .always,
            /// How many of the newest records to keep in memory for
            /// `copySince` and subscriptions. Older ones come from the disk.
            /// Zero is allowed: then `replay` and `subscribe` are the ways to read.
            tail_records: Records = .fromRaw(1024),
            /// A second ceiling on the tail, over the records' bytes, for a
            /// journal whose records are large. Whichever bites first wins.
            tail_bytes: Bytes = .fromRaw(1024 * 1024),
            /// How large a segment may grow before the next `append` starts a
            /// new one. It is also how much of the log `open` reads.
            max_segment_bytes: Bytes = .fromRaw(8 * 1024 * 1024),
            /// A second ceiling on a segment, over records. Null is none.
            max_segment_records: ?Records = null,
            /// How far ahead of the records the active segment is kept
            /// zero-filled, so that an append writes into space the file
            /// already has instead of extending it. Zero, the default,
            /// reserves nothing.
            ///
            /// What it buys is a cheaper durable write: a file whose length
            /// is not changing needs no size written out beside the bytes,
            /// and on the platforms that have the cheaper call this is what
            /// makes it sufficient. What it costs is the zeros — a segment is
            /// written once as zeros and once as records — so it is worth
            /// setting on a journal whose `sync` is `.always` and whose
            /// records are small, and worth leaving alone otherwise.
            preallocate_bytes: Bytes = .fromRaw(0),
            /// How many bytes of segment one index entry covers.
            ///
            /// The index is a cache that turns a cursor into a seek. One
            /// entry per record makes the seek exact and costs a sixth of
            /// the log's size in sidecars; one entry per 4096 bytes, the
            /// default, costs a fortieth of that and puts a walk of at most
            /// that many bytes after the seek. Zero is an entry per record.
            ///
            /// It is also what a lookup by time reads, so a larger interval
            /// makes `seqAtOrAfter` read the segment where a smaller one
            /// would have answered from the index alone. Values above
            /// `maxInt(u32)` are refused with `error.IndexIntervalTooLarge`.
            index_interval_bytes: Bytes = .fromRaw(4096),
            /// How long a record's line may be.
            ///
            /// `append` refuses a longer one, and a read refuses a segment
            /// with no newline within that many bytes — which is what stops
            /// a damaged segment being taken into memory whole to find out
            /// that it holds no record.
            max_record_bytes: Bytes = .fromRaw(1024 * 1024),
            /// How many streams' newest versions to keep in memory, past those
            /// of the active segment: the ones touched most recently. A
            /// stream not among them is looked up in the sealed segments,
            /// newest first: a probe of each one's stream filter, kept in
            /// memory under `summary_memory` once read, and a read of the
            /// stream index of each that may hold it, until one does. Memory
            /// is a few hundred bytes a stream, whatever number of streams the
            /// journal holds.
            stream_heads: u32 = 4096,
            /// What the active segment's field indexes may hold in memory:
            /// each record's entry (20 bytes in an exact index, 24 in an
            /// ordered one) and each distinct key's bytes. Null sizes it so a
            /// full segment's fit: as many records as `max_segment_bytes`
            /// holds at the shortest a record can be, each with an entry in
            /// every declared index, and in each exact index a key of its
            /// longest for every record. Past it the active segment is sealed
            /// early.
            index_memory: ?Bytes = null,
            /// What the summaries of sealed segments' stream indexes and field
            /// indexes, read for lookups by stream and by key, may hold in
            /// memory.
            summary_memory: Bytes = .fromRaw(16 * 1024 * 1024),
            /// How large a snapshot file may be to be written or read back. It holds
            /// whatever a fold serialises to, so this is the caller's number
            /// and not the package's; a larger one is
            /// `error.SnapshotTooLarge`.
            max_snapshot_bytes: Bytes = .fromRaw(64 * 1024 * 1024),
            /// Read and check the snapshot before the open repairs anything.
            /// One that cannot be read refuses the open, and every segment
            /// and document stays as it was: after a compaction the snapshot
            /// is the only copy of the start. False opens the journal for its
            /// records whatever the snapshot holds: `loadSnapshot` reports
            /// the error, and `snapshot` replaces the file.
            check_snapshot: bool = true,
            /// Size of the journal's write buffer. One `append` of a record
            /// larger than this costs an extra write syscall, nothing more.
            write_buffer_size: Bytes = .fromRaw(64 * 1024),
            /// Size of the buffer a read from the disk streams through.
            /// Zero uses one byte, the lookahead needed to recognize a line.
            read_buffer_size: Bytes = .fromRaw(64 * 1024),
            /// Whether `append` parses every record back out of the bytes it
            /// is about to write, to prove the `Event` survives the round
            /// trip, and answers `error.NotRoundTrippable` when it does not.
            ///
            /// A journal that keeps a tail or has a sink registered parses
            /// the record back whatever this says, because it needs the
            /// record; this is about the journal that keeps neither, where
            /// the parsed record would be built and dropped unread. That
            /// parse is a third of what an `append` costs.
            verify_round_trip: bool = false,
            /// The executor airlock runs the journal's syncs on, every one of
            /// them (`airlock.Blocking`). A sync holds the thread that makes
            /// it until the drive answers: on an evented `Io` that thread is
            /// a worker other tasks are waiting for, so a program on a
            /// reactor runtime gives its sync lane: a `Blocking` it keeps,
            /// `reactor.syncLaneFor(airlock.Blocking)`, by its address. Null
            /// makes them on the calling thread.
            blocking: ?*Log.Blocking = null,
        };

        pub const Snapshot = struct {
            seq: Seq,
            state: []const u8,
            /// Private: the allocator `loadSnapshot` was given, which owns
            /// `state`.
            gpa: Allocator,

            /// Free `state`.
            pub fn deinit(found: Snapshot) void {
                found.gpa.free(found.state);
            }
        };

        pub const ReadError = Allocator.Error || MigrateError || Log.ScanError ||
            error{ ChecksumMismatch, CorruptRecord, TruncatedRecord, DiscontinuousSeq, BrokenChain, BrokenBatch, NewerSchema, OlderSchema };

        pub const RefreshError = ReadError || Log.OpenError;

        pub const OpenError = RefreshError || error{ CorruptSnapshot, SnapshotTooLarge };

        pub const LoadSnapshotError = RefreshError || error{ CorruptSnapshot, SnapshotTooLarge };

        pub const AppendError = Allocator.Error || Log.StageError || ReadError || error{
            PersistenceFailed,
            NotRoundTrippable,
            RecordTooLarge,
            KeyTooLong,
            WrongExpectedSeq,
            WrongExpectedVersion,
            StreamVersionExhausted,
        };

        pub const AppendOptions = struct {
            /// Append only while this is the newest record. `beginning` asks
            /// for an empty journal.
            expect: ?Seq = null,
            /// The stream the record joins.
            stream: ?InStream = null,
            durability: Durability = .now,
            /// Filled when the append is refused by `expect` or by the
            /// stream's.
            diagnostics: ?*AppendDiagnostics = null,
        };

        pub const AppendAllOptions = struct {
            /// Append only while this is the newest record. `beginning` asks
            /// for an empty journal.
            expect: ?Seq = null,
            /// The stream every record of the batch joins.
            stream: ?InStream = null,
            durability: Durability = .now,
            /// Filled when the batch is refused by `expect` or by the
            /// stream's.
            diagnostics: ?*AppendDiagnostics = null,
            /// What a crash inside the batch may leave of it.
            commit: Commit = .group,
        };

        pub const InStream = struct {
            id: Stream,
            /// What the stream must hold for the append to go ahead.
            expect: StreamExpected = .any,
        };

        pub const StreamExpected = union(enum) {
            /// Whatever it holds.
            any,
            /// No record: the stream is new.
            no_stream,
            /// At least one record.
            exists,
            /// Exactly this many: its newest record is this version.
            exact: StreamVersion,
        };

        pub const Durability = enum {
            /// What `Options.sync` promises holds when the append returns.
            now,
            /// Published at once; durable with the next append `.now`,
            /// rotation, snapshot, `sync` or `finish`. Under `.every`,
            /// `.on_segment` and `.never` it is `now`.
            deferred,
        };

        pub const AppendDiagnostics = struct {
            /// The journal's newest record.
            newest: Seq = values.beginning,
            /// The stream's newest version; 0 when no stream was named.
            version: StreamVersion = no_version,
        };

        pub const Appended = struct {
            /// The last record written.
            seq: Seq,
            /// Its version in its stream; null when no stream was named.
            version: ?StreamVersion = null,
            /// Whether it was durable, and every record before it, as the
            /// append returned. Always under `Sync.always`, but for a
            /// `.deferred` one; now and then under `Sync.every`, whose append
            /// that reaches a limit makes what waited durable.
            durable: bool = false,
        };

        pub const Commit = enum {
            /// One sync for the batch, and no more: a crash inside it leaves
            /// a prefix of it on the disk.
            group,
            /// One sync for the batch, and all of it or none of it: every
            /// record names the batch, and an open that finds the log ending
            /// inside one drops it whole. The batch stays in one segment.
            atomic,
        };

        pub const ReconcileError = RefreshError;

        pub const ReplayError = ReadError;

        pub const CopyError = Allocator.Error || Io.Cancelable;

        pub const ReplayAtError = ReplayError || error{StalePosition};

        pub const FollowError = ReplayError || Io.Cancelable || error{HistoryRewritten};

        pub const WaitError = Io.Cancelable || Io.Timeout.Error;

        pub const SeekError = RefreshError;

        pub const SubscribeError = ReplayError || Io.Cancelable || SinkError || error{HistoryDropped};

        pub const RecoverError = SubscribeError || error{HistoryRewritten};

        pub const SnapshotError = Allocator.Error || Log.SnapshotError || error{SnapshotTooLarge};

        pub const FinishError = Log.FinishError;

        pub const TailerError = Allocator.Error || Io.Cancelable ||
            Log.WriteFileError || error{ InvalidName, CorruptCursor, UnsupportedFormat };

        pub const CompactError = RefreshError || Log.CompactError || Log.WriteFileError || error{PersistenceFailed};

        pub const DropError = Log.CompactError || ReadError || Log.WriteFileError;

        pub const BackupError = RefreshError || Log.BackupError;

        pub const TruncateError = CompactError || Log.TruncateError || error{ CorruptSnapshot, SnapshotTooLarge };

        /// The line, as written, except for the checksum `append` appends to
        /// it. Field order here is the field order on disk.
        const Line = struct {
            seq: u64,
            at: i64,
            v: u32,
            /// The checksum of the record before this one, or the segment
            /// header's `root` for the first record in a file.
            p: u32,
            ev: Event,
        };

        /// `Line` for a record of an atomic batch: the first and the last
        /// sequence numbers of the batch, between the back-link and the event.
        const LineInBatch = struct {
            seq: u64,
            at: i64,
            v: u32,
            p: u32,
            bf: u64,
            bl: u64,
            ev: Event,
        };

        /// `Line` for a record in a stream: its id and its version in it,
        /// between the back-link and the event.
        const LineInStream = struct {
            seq: u64,
            at: i64,
            v: u32,
            p: u32,
            s: []const u8,
            sv: u64,
            ev: Event,
        };

        /// `LineInBatch` for a record in a stream.
        const LineInStreamBatch = struct {
            seq: u64,
            at: i64,
            v: u32,
            p: u32,
            bf: u64,
            bl: u64,
            s: []const u8,
            sv: u64,
            ev: Event,
        };

        /// The stream id inside a line written for it: `"s":"<id>"` is
        /// written once, before the event, so its first occurrence is it.
        fn idIn(line: []const u8, id: []const u8) []const u8 {
            const marker = "\"s\":\"";
            const at = std.mem.find(u8, line, marker).? + marker.len;
            return line[at..][0..id.len];
        }

        const UnknownArm = enum { empty, raw, json_value };

        /// Whether `Event` has an arm this package can put an unrecognised
        /// older record into, and what shape it is.
        /// How an event is parsed out of its record: by every read, and by
        /// the append that proves the event reads back. One value, so an
        /// append never writes what a read refuses. Strict, because an event
        /// that writes a member it does not read back would not come back
        /// as the event that was appended.
        ///
        /// A `Raw` in it is any JSON: what it repeats, how deep it goes and how
        /// long its numbers are is for whoever parses its bytes to judge. What is
        /// read into a type is held to strand's limits, in the same record too.
        fn eventParse(line_bytes: usize) json.ParseOptions {
            return .{ .limits = .sized(line_bytes), .raw = .syntax };
        }

        const unknown_arm: ?UnknownArm = blk: {
            if (@typeInfo(Event) != .@"union" or !@hasField(Event, "unknown")) break :blk null;
            const Arm = @FieldType(Event, "unknown");
            if (Arm == void) break :blk .empty;
            if (Arm == Raw) break :blk .raw;
            if (Arm == json.Value) break :blk .json_value;
            break :blk null;
        };

        //====================================================================
        // Opening.
        //====================================================================

        /// Opens the journal in `self`, where it stays until its `deinit`:
        /// its log's handles are bound to where it is.
        pub fn open(self: *Self, gpa: Allocator, io: Io, path: []const u8, options: Options) OpenError!void {
            try self.openUnsettled(gpa, io, path, options);
            errdefer self.abandon(io);
            // Before the repairs, so that a snapshot that cannot be read
            // refuses the journal with its files as they were found.
            if (options.check_snapshot) {
                if (try self.loadSnapshot(gpa, io)) |found| found.deinit();
            }
            try self.settle(io);
        }

        /// `open` up to the repairs the log found (`Log.settle`): a caller
        /// that may still refuse the journal settles once it has accepted it,
        /// and `abandon` leaves the files as they were found.
        fn openUnsettled(self: *Self, gpa: Allocator, io: Io, path: []const u8, options: Options) RefreshError!void {
            self.* = .{
                .gpa = gpa,
                .config = options,
                .state = .init(.{
                    // Opened below, where it stays: its handles' owners
                    // are bound to where the log is.
                    .log = undefined,
                    .tail = .{},
                    .record_hint = 256,
                    .line = .empty,
                    .subscriptions = .empty,
                    .nudges = 0,
                    .moves = 0,
                    .seq = values.beginning,
                    .streams = .init(gpa, options.stream_heads),
                    .indexes = .init(gpa, options),
                }),
                .changed = .initLimit(std.math.maxInt(usize)),
                .recovered = .initLimit(std.math.maxInt(usize)),
            };
            {
                // No other task has the journal yet.
                var guard = self.state.acquireUncancelable(io);
                defer guard.deinit(io);
                try guard.value().log.open(gpa, io, path, .{
                    .access = options.access,
                    .on_truncated = options.on_truncated,
                    .on_missing = options.on_missing,
                    .sync = options.sync,
                    .write_buffer_size = options.write_buffer_size,
                    .read_buffer_size = options.read_buffer_size,
                    .max_segment_bytes = options.max_segment_bytes,
                    .max_segment_records = options.max_segment_records,
                    .preallocate_bytes = options.preallocate_bytes,
                    .index_interval_bytes = options.index_interval_bytes,
                    .max_record_bytes = options.max_record_bytes,
                    .blocking = options.blocking,
                    .field_indexes = &declared.names,
                });
            }
            errdefer {
                // No other task has the journal yet, and a refused open leaves
                // the log as it found it.
                const s = self.state.teardown();
                s.log.deinit(io);
                self.release(s);
            }
            {
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                const s = guard.value();
                try self.fillTail(s, io);
                try self.loadTruncations(s, io);
                startIndexes(s);
            }
            if (options.verify == .full) _ = try self.verify(io);
        }

        pub fn loadSnapshot(self: *Self, gpa: Allocator, io: Io) LoadSnapshotError!?Snapshot {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            return self.readSnapshot(guard.value(), gpa, io);
        }

        fn settle(self: *Self, io: Io) RefreshError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            try guard.value().log.settle(io);
        }

        pub fn finish(self: *Self, io: Io) FinishError!void {
            // A finish that has begun flushes and seals to its end, whatever
            // a cancel asks of the task meanwhile.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            var guard = self.state.acquireUncancelable(io);
            defer guard.deinit(io);
            const s = guard.value();
            if (self.config.access == .read) return;
            // A sync made again could come back clean over records that one
            // before it lost: `reconcile` first.
            if (s.log.write_failed) return error.WriteFailed;
            errdefer s.log.write_failed = true;
            try s.log.finish(io);
            self.fileStreams(s, io);
        }

        pub fn deinit(self: *Self, io: Io) void {
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            var guard = self.state.acquireUncancelable(io);
            defer guard.deinit(io);
            const s = guard.value();
            s.log.close(io);
            self.fileStreams(s, io);
            s.log.deinit(io);
            self.release(s);
        }

        /// `deinit` for a journal whose open its caller refused: the log let
        /// go as it was found, not closed (`Log.close`).
        fn abandon(self: *Self, io: Io) void {
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            var guard = self.state.acquireUncancelable(io);
            defer guard.deinit(io);
            const s = guard.value();
            s.log.deinit(io);
            self.release(s);
        }

        fn release(self: *Self, s: *State) void {
            s.streams.deinit();
            s.indexes.deinit(self.gpa);
            s.clearTail();
            s.tail.deinit(self.gpa);
            s.line.deinit(self.gpa);
            s.staged.deinit(self.gpa);
            s.subscriptions.deinit(self.gpa);
        }

        //====================================================================
        // Writing.
        //====================================================================

        pub fn append(self: *Self, io: Io, at: Time, event: Event, options: AppendOptions) AppendError!Appended {
            const entries = [1]Entry{.{ .at = at, .event = event }};
            return self.appendAll(io, &entries, .{
                .expect = options.expect,
                .stream = options.stream,
                .durability = options.durability,
                .diagnostics = options.diagnostics,
            });
        }

        pub fn appendAll(self: *Self, io: Io, entries: []const Entry, options: AppendAllOptions) AppendError!Appended {
            var request: Request = .{ .entries = entries, .options = options };
            switch (try self.turns.wait(io, &request.place)) {
                .answered => return request.answer(),
                .leads => {},
            }
            const taken = taken: {
                var guard = self.state.acquire(io) catch |err| switch (err) {
                    error.Canceled => {
                        self.turns.leave(io, &request.place);
                        return error.Canceled;
                    },
                };
                defer guard.deinit(io);
                // A change to the files, once begun, runs to its end: a cancel
                // is taken at the lock, before anything is written, and after it
                // at the caller's next cancelation point, never between the
                // bytes of a record and its flush.
                const protection = io.swapCancelProtection(.blocked);
                defer _ = io.swapCancelProtection(protection);
                const taken = self.turns.take(io);
                self.writeGroup(guard.value(), io, taken);
                break :taken taken;
            };
            self.turns.answer(io, taken, &request.place);
            return request.answer();
        }

        /// What one append asks, on its caller's stack until it is answered.
        const Request = struct {
            place: Turns.Place = .{},
            entries: []const Entry,
            options: AppendAllOptions,
            /// The answer, once the request has been taken. `answer` says the
            /// rest of it.
            outcome: AppendError!Appended = undefined,
            /// The newest record known to be durable as the request was
            /// answered.
            durable: Seq = values.beginning,
            /// Whether the answer holds only if what was staged by then is
            /// written.
            provisional: bool = false,

            fn of(node: *std.DoublyLinkedList.Node) *Request {
                return @fieldParentPtr("place", Turns.Place.of(node));
            }

            /// What the append returns: a refusal as it is, and of what was
            /// written whether it is durable.
            fn answer(request: *const Request) AppendError!Appended {
                var appended = try request.outcome;
                appended.durable = !values.below(request.durable, appended.seq);
                return appended;
            }
        };

        /// What the requests written together have in common.
        const Group = struct {
            /// The newest record staged, which the next request is judged
            /// against and numbered after.
            newest: Seq,
            /// `.now` when any of them asks for it: one sync is of them all.
            durability: Durability,
            /// Set when records of a refused request could not be taken back,
            /// and with them what was staged before.
            lost: bool = false,
        };

        /// Write what every request of `taken` asks, make it durable once, and
        /// publish it. Each is judged and staged in turn, as if those before
        /// it had been written; one that is refused is taken back alone. When
        /// the write or the sync fails, it has failed for every one with a
        /// record in it, and none of them is published.
        fn writeGroup(self: *Self, s: *State, io: Io, taken: std.DoublyLinkedList) void {
            // A journal opened for reading is refused before anything else: it
            // is not a journal that has failed, and it must not be latched as
            // one.
            if (self.config.access == .read) return refuseFrom(taken.first, error.ReadOnly);
            if (s.log.write_failed) return refuseFrom(taken.first, error.PersistenceFailed);
            const before = s.seq;
            const segments_before = s.log.segments.items.len;
            // What waits under `Sync.every` is bounded, whoever wrote it.
            var group: Group = .{ .newest = before, .durability = if (self.config.sync == .every) .now else .deferred };
            var each = taken.first;
            while (each) |node| : (each = node.next) {
                if (Request.of(node).options.durability == .now) group.durability = .now;
            }
            const failed: ?AppendError = self.stageGroup(s, io, taken, &group) orelse failed: {
                if (group.newest == before) return sayDurable(s, taken);
                break :failed self.commitGroup(s, io, group.durability);
            };
            if (failed) |err| {
                each = taken.first;
                while (each) |node| : (each = node.next) {
                    const request: *Request = .of(node);
                    if (request.provisional) request.outcome = err;
                }
                s.releaseStaged(0);
                s.forgetStaged(before, segments_before);
                return;
            }
            // Nothing from here on fails: what the disk holds, memory does.
            for (s.staged.items) |item| s.tail.appendAssumeCapacity(.{ .record = item.record.?, .arena = item.arena.? });
            s.staged.clearRetainingCapacity();
            // Not kept past the largest group there is every day.
            if (s.staged.capacity > kept_staged) s.staged.clearAndFree(self.gpa);
            s.seq = group.newest;
            sayDurable(s, taken);
            s.feed(io);
            self.wake(io);
            // Last, so that a sink reading these records was reading memory
            // that still existed.
            self.trimTail(s);
        }

        /// Tell each request of `taken` how far the log is durable.
        fn sayDurable(s: *const State, taken: std.DoublyLinkedList) void {
            var each = taken.first;
            while (each) |node| : (each = node.next) Request.of(node).durable = s.log.durable;
        }

        /// Answer the request at `from` and every one after it with `err`.
        fn refuseFrom(from: ?*std.DoublyLinkedList.Node, err: AppendError) void {
            var each = from;
            while (each) |node| : (each = node.next) Request.of(node).outcome = err;
        }

        /// Stage each request of `taken` in turn and answer it, as things
        /// stand if all that is staged gets written. What stopped the journal
        /// when a write failed meanwhile, null when none did.
        fn stageGroup(self: *Self, s: *State, io: Io, taken: std.DoublyLinkedList, group: *Group) ?AppendError {
            const before = s.seq;
            var each = taken.first;
            while (each) |node| : (each = node.next) {
                const request: *Request = .of(node);
                request.outcome = self.stageRequest(s, io, request, group);
                if (request.outcome) |_| {
                    request.provisional = group.newest != before;
                } else |err| {
                    if (s.log.write_failed) {
                        refuseFrom(node.next, error.PersistenceFailed);
                        return if (group.lost) error.PersistenceFailed else err;
                    }
                    // Refused for what the records before it say, and those
                    // are not written yet.
                    request.provisional = group.newest != before and switch (err) {
                        error.WrongExpectedSeq, error.WrongExpectedVersion, error.StreamVersionExhausted, error.SequenceExhausted => true,
                        else => false,
                    };
                }
            }
            return null;
        }

        /// Write what is staged, and make it durable where the group asks for
        /// it. The error the journal is latched for, null when there is none.
        fn commitGroup(_: *const Self, s: *State, io: Io, durability: Durability) ?AppendError {
            const done = switch (durability) {
                .now => s.log.commit(io),
                .deferred => s.log.commitDeferred(),
            };
            done catch |err| {
                s.log.write_failed = true;
                return err;
            };
            return null;
        }

        /// Judge one request against the records written and staged, and stage
        /// its own. After an error nothing of it is staged, or the journal is
        /// latched.
        fn stageRequest(self: *Self, s: *State, io: Io, request: *const Request, group: *Group) AppendError!Appended {
            const entries = request.entries;
            const options = request.options;
            const before = group.newest;
            if (options.stream != null and s.streams.stale and before != s.seq) {
                // The streams are about to be read from the files again: what
                // is staged has to be in them.
                errdefer s.log.write_failed = true;
                try s.log.commitDeferred();
            }
            const run = try self.placeAppend(s, io, before, options, entries.len);
            const version: ?StreamVersion = if (run) |r| r.last else null;
            if (entries.len == 0) return .{ .seq = before, .version = version };
            const last = try values.advance(before, .fromRaw(entries.len));

            // Reserved before anything is written: after the bytes are
            // durable nothing may fail, or the disk would hold records
            // memory does not. Only the records something will read are kept:
            // a journal with no tail and no sink holds one line at a time,
            // however long the batch is.
            const kept_before = s.staged.items.len;
            if (self.keepsRecords(s)) {
                try s.staged.ensureUnusedCapacity(self.gpa, entries.len);
                const kept = std.math.add(usize, kept_before, entries.len) catch return error.OutOfMemory;
                try s.tail.entries.ensureUnusedCapacity(self.gpa, kept);
            }
            errdefer s.releaseStaged(kept_before);

            // Keyed before anything is staged: a key no index can hold refuses the batch.
            var keys: declared.Keys = .{};
            var room: Room = .{};
            for (entries) |*entry| {
                keys = .{};
                try declared.keysOf(&entry.event, &keys);
                room.add(s, &keys);
            }
            roomForKeys(s, &room);

            var staging: Staging = .{
                .run = run,
                .before = before,
                // An atomic batch names itself in every record it writes, so an
                // open that finds the log ending inside one drops it whole; a
                // batch of one record is whole or absent anyway, and says nothing.
                .batch = if (options.commit == .atomic and entries.len > 1)
                    .{ .first = try values.successor(before), .last = last }
                else
                    null,
                .unsynced = s.log.unsyncedBefore(),
                .link = s.log.chainTip(),
                .sync_first = before == s.seq and group.durability == .now,
            };
            const staged_from = s.log.mark();
            for (entries, 0..) |*entry, i| {
                // The keys of a record alone are the ones just made.
                if (entries.len > 1) {
                    keys = .{};
                    declared.keysOf(&entry.event, &keys) catch aegis.assert.never("each entry was keyed before the batch was staged");
                }
                self.stageEntry(s, io, &staging, i, entry, &keys) catch |err| {
                    // Nothing of a request refused at its first record is staged.
                    if (i != 0 and !s.log.write_failed) {
                        s.unstage(io, staged_from, before);
                        group.lost = s.log.write_failed;
                    }
                    return err;
                };
            }
            group.newest = last;
            return .{ .seq = last, .version = version };
        }

        /// What the records of one request have in common while they are staged.
        const Staging = struct {
            run: ?Run,
            /// The record before the first of them.
            before: Seq,
            batch: ?envelope.Batch,
            /// Whether a record before the first of them, or the name of the
            /// segment it goes into, is not known to be durable. One of a
            /// `.group` has the ones before it in the batch too, which its own
            /// sync has yet to cover.
            unsynced: bool,
            /// The checksum of the record staged last.
            link: u32,
            /// Whether the first may have what is before it synced: nothing
            /// else is staged, and the group is to be durable.
            sync_first: bool,
        };

        /// Stage record `i` of a request. A write that fails latches the
        /// journal; a record that is refused was not staged.
        fn stageEntry(self: *Self, s: *State, io: Io, staging: *Staging, i: usize, entry: *const Entry, keys: *const declared.Keys) AppendError!void {
            const batch = staging.batch;
            const numbered = values.advance(staging.before, .fromRaw(i + 1)) catch aegis.assert.never("the last of them was numbered before the first was staged");
            const place: ?StreamAt = if (staging.run) |r| .{ .id = r.id, .version = r.head.advance(.fromRaw(i + 1)) catch aegis.assert.never("the last of them, `r.last`, was placed before the first was staged") } else null;
            const unsynced = staging.unsynced or (batch == null and i != 0);
            // Built before the write: a record the journal could not hold is a
            // record that must not reach the disk either.
            var item = try self.encode(s, numbered, entry.at, staging.link, entry.event, batch, place, unsynced);
            var kept = false;
            defer if (!kept) item.release();
            // A batch is never split across segments: only its first
            // record may start a new one, and all of them say what it does.
            const admitted: Log.Admitted = if (batch != null and i != 0) .{ .rotation = .stay, .unsynced = unsynced } else admitted: {
                errdefer s.log.write_failed = true;
                break :admitted try s.log.admit(io, item.bytes.len, unsynced, i == 0 and staging.sync_first);
            };
            if (admitted.unsynced != unsynced) {
                const again = try self.encode(s, numbered, entry.at, staging.link, entry.event, batch, place, admitted.unsynced);
                item.release();
                item = again;
            }
            if (i == 0) staging.unsynced = admitted.unsynced;
            {
                errdefer s.log.write_failed = true;
                const proof: ?Seq = if (admitted.unsynced) null else if (batch) |b| b.first else numbered;
                try s.log.stageLine(io, item.bytes, item.at, item.checksum, proof, admitted.rotation);
            }
            staging.link = item.checksum;
            self.noteStaged(s, io, place, numbered, item.bytes.len);
            self.noteKeys(s, io, keys, numbered, item.bytes.len);
            if (self.keepsRecords(s)) {
                s.staged.appendAssumeCapacity(item);
                kept = true;
            }
        }

        pub fn reconcile(self: *Self, io: Io) ReconcileError!Seq {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            // A change to the files, once begun, runs to its end: a cancel
            // is taken at the lock, before anything is written, and after it
            // at the caller's next cancelation point, never between the
            // bytes of a record and its flush.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            if (self.config.access == .read) return error.ReadOnly;
            if (!s.log.write_failed) return s.seq;

            try self.readAgain(s, io);
            // Last: appends go on only once the records before them have been
            // read and handed on.
            s.log.write_failed = false;
            return s.seq;
        }

        pub fn nudge(self: *Self, io: Io) void {
            var guard = self.state.acquireUncancelable(io);
            defer guard.deinit(io);
            const s = guard.value();
            s.nudges +%= 1;
            self.wake(io);
        }

        //====================================================================
        // Reading.
        //====================================================================

        /// Copies into `batch`, which stays where it is until its `deinit`:
        /// the records' allocator is its arena.
        pub fn copySince(self: *Self, gpa: Allocator, io: Io, cursor: Seq, batch: *Batch) CopyError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            const window = s.tailSince(cursor);
            batch.* = .{ .records = &.{}, .complete = window.complete, .arena = .init(gpa) };
            errdefer batch.deinit();
            const a = batch.arena.allocator();
            const copied = try a.alloc(Record, window.records.len);
            for (window.records, copied) |owned, *copy| {
                const record = owned.record;
                copy.* = record;
                copy.bytes = try a.dupe(u8, record.bytes);
                // The id is a slice of the record's bytes, and the copy's of
                // the copy's, where it sits at the same place.
                if (record.stream) |in| {
                    const from = @intFromPtr(in.id.ptr) - @intFromPtr(record.bytes.ptr); // safe: the id is a slice of these bytes
                    copy.stream = .{ .id = copy.bytes[from..][0..in.id.len], .version = in.version };
                }
                // What a codec or a `migrate` hook made of the bytes is the
                // event's own, and need not be text: copied as it is.
                copy.event = try owned_copy.deep(a, record.event);
            }
            batch.records = copied;
        }

        pub fn waitPast(self: *Self, io: Io, cursor: Seq, timeout: Io.Timeout) WaitError!Seq {
            // One deadline, taken before the loop: a wake that was for
            // nothing does not start it again.
            const deadline = timeout.toDeadline(io);
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const nudged = guard.value().nudges;
            while (values.atMost(guard.value().seq, cursor) and guard.value().nudges == nudged) {
                // The lock is let go inside this wait and is held again when
                // it returns, on every return, a cancellation included, so
                // the state is read afresh after it and not across it. A
                // `wake` takes the lock first, so it cannot slip in between
                // the check above and the park.
                guard.wait(&self.changed, io, deadline) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.Timeout => return error.Timeout,
                    error.WaiterLimit => aegis.assert.never("`changed` has no limit"),
                };
            }
            return guard.value().seq;
        }

        /// Every `waitPast` woken to look again. Called with the lock held, so
        /// that a reader which has checked and not yet parked is not missed:
        /// it parks only by letting the lock go, after registering.
        fn wake(self: *Self, io: Io) void {
            self.changed.broadcast(io);
        }

        /// What a walk keeps between records so that the records it hands on
        /// are a run: where the reader had got to, what the next sequence
        /// number must be, and what the next record must link back to.
        ///
        /// A seek lands at a record at or before the cursor, because a
        /// segment — and, with one index entry per interval, a run of records
        /// — is the unit it lands in. So the first records a walk reads may
        /// be ones the reader already has: those are stepped over, and their
        /// checksums are still taken into the chain, so the first record
        /// handed on is checked against the one in front of it.
        const Continuity = continuity.State(Header, ReadError, Log.Scan.Boundary);

        /// What a walk back keeps between records, for the same.
        const ContinuityBack = continuity.Back(Header, ReadError, Log.Scan.Boundary);

        /// A walk from a record back to the oldest.
        pub const ReplayBack = struct {
            journal: *Self,
            /// As `Replay.decoder`.
            decoder: Decoder,
            /// The segment being read, chosen under the lock when the one
            /// after it is done.
            scan: Log.BackScan,
            /// Holds the record `next` last returned, and nothing else.
            arena: std.heap.ArenaAllocator,
            run: ContinuityBack,
            /// Whether the log began with the segment being read when it was
            /// chosen.
            oldest: bool = false,

            pub fn deinit(walk: *ReplayBack, io: Io) void {
                walk.scan.deinit(io);
                walk.arena.deinit();
                walk.* = undefined;
            }

            pub fn next(walk: *ReplayBack, io: Io) ReplayError!?Record {
                while (true) {
                    if (walk.scan.base == null and !try walk.chooseSegment(io)) return null;
                    const line = switch (try walk.scan.prev()) {
                        .record => |line| line,
                        .front => |boundary| {
                            try walk.run.endSegment(boundary, walk.oldest);
                            walk.scan.close(io);
                            continue;
                        },
                    };
                    const header = try line.parse(walk.journal.gpa, parseHeader);
                    try walk.run.accept(header);
                    // A stub keeps its place in the sequence, and is no event.
                    if (header.removed) continue;
                    _ = walk.arena.reset(.retain_capacity);
                    return try recordFrom(walk.decoder, walk.arena.allocator(), header, line.readForParse());
                }
            }

            /// The segment that holds the next record back, opened at its
            /// end. False when there is none: the log's first record has been
            /// read, or what is before the last one read has been dropped.
            fn chooseSegment(walk: *ReplayBack, io: Io) ReplayError!bool {
                const wanted = walk.run.expected;
                if (wanted == values.beginning) return false;
                var guard = try walk.journal.state.acquire(io);
                defer guard.deinit(io);
                const s = guard.value();
                // Cut since the walk began.
                if (values.below(s.seq, wanted)) return error.DiscontinuousSeq;
                const linked = !walk.run.walked and values.below(wanted, s.seq);
                const start = try s.log.scanBackInto(io, &walk.scan, wanted, linked) orelse return false;
                walk.oldest = start.oldest;
                if (walk.run.link == null) walk.run.link = start.link;
                return true;
            }
        };

        pub const Replay = struct {
            journal: *Self,
            /// Copied under the journal lock; reading records observes no
            /// journal state and invokes migration without holding its lock.
            decoder: Decoder,
            scan: Log.Scan,
            /// Holds the record `next` last returned, and nothing else.
            arena: std.heap.ArenaAllocator,
            run: Continuity,
            /// The last record read whole: handed on, or stepped over.
            last: ?Position.Last = null,
            /// Every atomic batch up to here is whole: what the journal held
            /// when the walk was chosen, and the last record of every batch
            /// found whole since. A record of a batch past it is handed on
            /// only once the batch's last record is in the file.
            whole_through: Seq,
            /// The moments a walk of `replayBetween` hands on, both ends in:
            /// a record whose `at` is outside is stepped over before its
            /// event is read, its place in the sequence and the chain kept.
            window: ?Log.Window = null,
            /// What a walk of `readIndexed` or `readRange` reads: the records
            /// one index finds, segment by segment.
            by: ?Indexed = null,
            /// What one pass of a follower is held to.
            bound: ?Bound = null,

            /// Where a follower's pass ends, and what it goes on from.
            pub const Bound = struct {
                /// The last record it reads: the newest the journal had
                /// published. What the files hold past it may be what a write
                /// that failed left.
                through: Seq,
                /// The record the follower stands at.
                at: Seq,
                /// That record's checksum; null where the pass need not look
                /// for it.
                link: ?u32,
                /// Another record is where that one was, and the pass has
                /// ended at it.
                parted: bool = false,

                /// Whether the record of `header` is, or comes after, the one
                /// the follower stands at.
                fn continues(bound: *const Bound, header: Header) bool {
                    const link = bound.link orelse return true;
                    if (header.seq == bound.at) return header.c == link;
                    if (header.seq == values.following(bound.at)) return header.p == link;
                    return true;
                }
            };

            pub fn deinit(walk: *Replay, io: Io) void {
                if (walk.by) |*by| by.places.deinit(walk.journal.gpa);
                walk.scan.deinit(io);
                walk.arena.deinit();
                walk.* = undefined;
            }

            pub fn rearmAt(walk: *Replay, io: Io, at: Position) ReplayAtError!void {
                const self = walk.journal;
                if (walk.by) |*by| if (at.last == null) {
                    // Nothing to read back: the read goes on from the cursor.
                    by.restart(at.cursor);
                    walk.run = .{ .cursor = at.cursor };
                    walk.last = null;
                    _ = walk.arena.reset(.retain_capacity);
                    return;
                };
                defer if (walk.by) |*by| by.restart(at.cursor);
                {
                    var guard = try self.state.acquire(io);
                    defer guard.deinit(io);
                    try walk.choose(guard.value(), io, at);
                }
                if (at.last) |last| try walk.readBack(io, last);
            }

            /// The segments a pass after `at` crosses, chosen under the lock
            /// `s` is held through. Where `at` names a record, `readBack` is
            /// called before the first `next`.
            pub fn choose(walk: *Replay, s: *State, io: Io, at: Position) ReplayAtError!void {
                if (at.last) |last| {
                    if (!try s.log.scanAtInto(io, &walk.scan, last.segment, last.start)) return error.StalePosition;
                } else {
                    try s.log.scanFromInto(io, &walk.scan, at.cursor, .{});
                }
                walk.whole_through = s.seq;
                walk.run = .{ .cursor = at.cursor };
                walk.last = null;
                _ = walk.arena.reset(.retain_capacity);
            }

            /// Reads the record a pass was chosen after, before its
            /// successor, and checks that it is the one `last` names.
            pub fn readBack(walk: *Replay, io: Io, last: Position.Last) ReplayAtError!void {
                const line = (walk.scan.next(io) catch |err| switch (err) {
                    error.FileNotFound,
                    error.TruncatedRecord,
                    error.RecordTooLarge,
                    error.UnsupportedFormat,
                    => return error.StalePosition,
                    else => |e| return e,
                }) orelse return error.StalePosition;
                if (walk.scan.at != 0 or walk.scan.position != last.end) return error.StalePosition;
                const header = line.parse(walk.journal.gpa, parseHeader) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.StalePosition;
                if (header.seq != last.seq or header.c != last.checksum) return error.StalePosition;
                walk.run.expected = values.following(last.seq);
                walk.run.link = last.checksum;
                walk.last = last;
            }

            /// Whether a follower's pass has read what it may.
            fn done(walk: *const Replay) bool {
                const bound = walk.bound orelse return false;
                return bound.parted or !values.below(walk.position().cursor, bound.through);
            }

            pub fn next(walk: *Replay, io: Io) ReplayError!?Record {
                if (walk.by != null) return walk.nextIndexed(io);
                while (!walk.done()) {
                    const line = (try walk.scan.next(io)) orelse break;
                    if (walk.scan.takeBoundary()) |boundary| {
                        if (boundary.after_gap) walk.run.restart();
                        try walk.run.beginSegment(boundary);
                    }
                    const header = try line.parse(walk.journal.gpa, parseHeader);
                    if (walk.bound) |*bound| if (!bound.continues(header)) {
                        bound.parted = true;
                        break;
                    };
                    if (header.batch) |batch| if (values.below(walk.whole_through, batch.last)) {
                        // A batch being written beside this walk, or one a
                        // crash cut: none of it until all of it is there.
                        if (!try walk.scan.holds(io, batch.last)) {
                            try walk.scan.rewind();
                            return null;
                        }
                        walk.whole_through = batch.last;
                    };
                    // Stepping over a record before its event is parsed is
                    // what lets a reader hold a cursor into a log whose
                    // events it does not know.
                    // A stub keeps its place in the sequence, and is no event.
                    if (!try walk.run.accept(header) or header.removed) {
                        walk.last = walk.lastRead(header);
                        continue;
                    }
                    if (walk.window) |window| if (!window.holds(header.at)) {
                        walk.last = walk.lastRead(header);
                        // Past the window in a segment whose times rose:
                        // nothing after it in the segment is in the window.
                        if (values.below(window.hi, header.at) and walk.scan.rising()) walk.scan.skipRest(io);
                        continue;
                    };
                    _ = walk.arena.reset(.retain_capacity);
                    // The envelope has read and checked this line; what is left
                    // is its event, which is the header's span of the same bytes.
                    const record = try recordFrom(walk.decoder, walk.arena.allocator(), header, line.readForParse());
                    walk.last = walk.lastRead(header);
                    return record;
                }
                return null;
            }

            pub fn position(walk: *const Replay) Position {
                // A read by key has every record it asks for up to where it has read.
                if (walk.by) |by| return .{ .cursor = by.after, .last = walk.last };
                const last = walk.last orelse return .{ .cursor = walk.run.cursor };
                return .{ .cursor = values.greater(walk.run.cursor, last.seq), .last = last };
            }

            /// The record just read, where it lies in its file.
            fn lastRead(walk: *const Replay, header: Header) Position.Last {
                return .{
                    .seq = header.seq,
                    .segment = walk.scan.bases[walk.scan.at],
                    .start = walk.scan.line_start,
                    .end = walk.scan.position,
                    .checksum = header.c,
                };
            }

            /// The next record a read by key asks for: from the postings of
            /// the segment being read, or from reading it whole, else from
            /// the next segment that may hold one.
            fn nextIndexed(walk: *Replay, io: Io) ReplayError!?Record {
                const by = &walk.by.?;
                while (true) {
                    if (by.next_place < by.places.items.len) {
                        const place = by.places.items[by.next_place];
                        by.next_place += 1;
                        if (try walk.readPlace(io, place)) |record| return record;
                        continue;
                    }
                    if (by.scanning) {
                        if (try walk.readWhole(io)) |record| return record;
                        continue;
                    }
                    if (by.chosen) by.passed();
                    if (!try walk.chooseSegment(io)) return null;
                }
            }

            /// The next segment with a record past where the read stands
            /// that may hold one it asks for, chosen under the lock: its
            /// postings taken from the active segment's indexes or from the
            /// segment's index file (read without the lock), or the walk set
            /// to read it whole. False at the end of the log.
            fn chooseSegment(walk: *Replay, io: Io) ReplayError!bool {
                const self = walk.journal;
                const by = &walk.by.?;
                while (true) {
                    const picked: Log.Segment = chosen: {
                        var guard = try self.state.acquire(io);
                        defer guard.deinit(io);
                        const s = guard.value();
                        const segments = s.log.segments.items;
                        for (segments, 0..) |segment, i| {
                            const through = if (values.below(s.seq, segment.last_seq)) s.seq else segment.last_seq;
                            if (!values.below(by.after, through)) continue;
                            const active = i + 1 == segments.len;
                            by.choose(segment, through, !active);
                            if (active) {
                                const ix = &s.indexes;
                                if (ix.stale or ix.base != segment.base_seq) {
                                    if (try walk.readingWhole(s, io)) return true;
                                    continue;
                                }
                                inline for (&ix.pendings, 0..) |*p, k| if (k == by.index) try p.postings(self.gpa, &by.asked, by.after, by.through, &by.places);
                                if (by.places.items.len == 0) {
                                    by.passed();
                                    continue;
                                }
                                if (try walk.armPlaces(s, io)) return true;
                                continue;
                            }
                            if (s.indexes.summaries.get(by.summaryOf())) |found| switch (found) {
                                .stale => {
                                    if (try walk.readingWhole(s, io)) return true;
                                    continue;
                                },
                                .summary => |summary| if (!by.asked.admits(summary)) {
                                    by.passed();
                                    continue;
                                },
                            };
                            break :chosen segment;
                        }
                        return false;
                    };
                    const file = try walk.indexFile(io, picked);
                    defer if (file) |bytes| self.gpa.free(bytes);
                    const parsed: ?field_index.format.Index = if (file) |bytes| field_index.format.Index.parse(.init(bytes), fileOf(picked, by.index)) catch null else null;
                    var guard = try self.state.acquire(io);
                    defer guard.deinit(io);
                    const s = guard.value();
                    const index = parsed orelse {
                        if (try walk.readingWhole(s, io)) return true;
                        continue;
                    };
                    try s.indexes.summaries.put(self.gpa, by.summaryOf(), index);
                    try by.asked.postingsIn(self.gpa, index, by.after, &by.places);
                    if (by.places.items.len == 0) {
                        by.passed();
                        continue;
                    }
                    if (try walk.armPlaces(s, io)) return true;
                }
            }

            /// The chosen segment's index file, or null when it has none
            /// that can be read.
            fn indexFile(walk: *Replay, io: Io, segment: Log.Segment) ReplayError!?[]u8 {
                const name: field_index.build.FileName = .of(segment.base_seq, nameOf(walk.by.?.index));
                // An index is never more than ten times its segment: each
                // record, at least 32 bytes, takes at most 24 for its posting
                // and 268 for a key of its own.
                const limit = (segment.bytes.mul(10) catch values.furthest).add(.fromRaw(4096)) catch values.furthest;
                return aegis.own.readFile(io, walk.scan.dir.get(), name.slice(), walk.journal.gpa, limit) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Canceled => return error.Canceled,
                    else => return null,
                };
            }

            /// The scan armed on the chosen segment to read its postings.
            /// False when the segment has gone since it was chosen.
            fn armPlaces(walk: *Replay, s: *State, io: Io) ReplayError!bool {
                const by = &walk.by.?;
                if (!try s.log.scanAtInto(io, &walk.scan, by.segment, values.no_bytes)) return false;
                by.chosen = true;
                return true;
            }

            /// The scan armed to read the chosen segment whole, which a read
            /// by key does when the segment has no index that describes it.
            /// False when the segment has gone since it was chosen.
            fn readingWhole(walk: *Replay, s: *State, io: Io) ReplayError!bool {
                const by = &walk.by.?;
                by.places.clearRetainingCapacity();
                by.next_place = 0;
                if (!try s.log.scanAtInto(io, &walk.scan, by.segment, values.no_bytes)) return false;
                inline for (&s.indexes.scanned, 0..) |*scanned, k| if (k == by.index) {
                    scanned.* +|= 1;
                };
                by.scanning = true;
                by.chosen = true;
                return true;
            }

            /// The record a posting names, checked: null when it is not a
            /// record the index asks for, which sets the walk to read the rest
            /// of the segment whole.
            fn readPlace(walk: *Replay, io: Io, place: field_index.format.Posting) ReplayError!?Record {
                const by = &walk.by.?;
                if (place.offset == values.no_bytes) return walk.distrust(io);
                try walk.scan.seekLine(place.offset);
                const line = (walk.scan.next(io) catch |err| switch (err) {
                    error.TruncatedRecord, error.RecordTooLarge => null,
                    error.FileNotFound => return walk.gone(),
                    else => |e| return e,
                }) orelse return walk.distrust(io);
                if (!walk.inSegment() or walk.scan.line_start != place.offset) return walk.distrust(io);
                const header = line.parse(walk.journal.gpa, parseHeader) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else walk.distrust(io);
                // A stub carries no key in a field index.
                if (header.seq != place.seq or header.removed) return walk.distrust(io);
                _ = walk.arena.reset(.retain_capacity);
                const record = try recordFrom(walk.decoder, walk.arena.allocator(), header, line.readForParse());
                // Where the read stands moves only past a record handed on: a
                // segment read whole after a posting that lied reads every
                // record past the last one.
                if (!declared.holds(&record.event, by.index, &by.asked)) return walk.distrust(io);
                walk.last = walk.lastRead(header);
                by.after = header.seq;
                return record;
            }

            /// A posting did not name what its index says: the segment's
            /// summary is marked stale, so reads pass it to a read of the
            /// segment whole until its index is built again, and the rest of
            /// this one is read whole, or, where it has gone since it was
            /// chosen, what is kept of it.
            fn distrust(walk: *Replay, io: Io) ReplayError!?Record {
                const self = walk.journal;
                const by = &walk.by.?;
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                const s = guard.value();
                if (by.sealed) try s.indexes.summaries.markStale(self.gpa, by.summaryOf());
                if (!try walk.readingWhole(s, io)) return walk.gone();
                return null;
            }

            /// The next record asked for in the segment read whole, its key
            /// computed from its event; null at the segment's end.
            fn readWhole(walk: *Replay, io: Io) ReplayError!?Record {
                const by = &walk.by.?;
                while (walk.scan.next(io) catch |err| switch (err) {
                    error.FileNotFound => return walk.gone(),
                    else => |e| return e,
                }) |line| {
                    _ = walk.scan.takeBoundary();
                    if (!walk.inSegment()) break;
                    const header = try line.parse(walk.journal.gpa, parseHeader);
                    if (values.below(by.through, header.seq)) break;
                    if (!values.below(by.after, header.seq)) continue;
                    // Where the read stands moves past a stub, which holds
                    // no event, and past a record once its event is read: one
                    // that could not be is the next asked for.
                    if (header.removed) {
                        walk.last = walk.lastRead(header);
                        by.after = header.seq;
                        continue;
                    }
                    _ = walk.arena.reset(.retain_capacity);
                    const record = try recordFrom(walk.decoder, walk.arena.allocator(), header, line.readForParse());
                    walk.last = walk.lastRead(header);
                    by.after = header.seq;
                    if (declared.holds(&record.event, by.index, &by.asked)) return record;
                }
                by.scanning = false;
                return null;
            }

            /// The file of the segment being read has gone since the segment
            /// was chosen: a compaction put its kept records in another, or
            /// the segment was dropped. Nothing is passed over: the next
            /// segment is chosen again, under the lock, from where the read
            /// stands, so what compaction kept is read and what it removed
            /// is not.
            fn gone(walk: *Replay) ?Record {
                const by = &walk.by.?;
                by.places.clearRetainingCapacity();
                by.next_place = 0;
                by.scanning = false;
                by.chosen = false;
                return null;
            }

            /// Whether the scan is still in the segment a read by key chose.
            fn inSegment(walk: *const Replay) bool {
                const at = walk.scan.walking() orelse return false;
                return at == walk.by.?.segment;
            }
        };

        /// The key of the index `Event` declares as `name`: what its key
        /// function gives, without the null.
        pub fn KeyOf(comptime name: []const u8) type {
            return declared.KeyOf(name);
        }

        /// A read by key: which index, what it asks, and where it stands.
        const Indexed = struct {
            index: usize,
            asked: field_index.read.Asked,
            /// Every record at or before it has been handed on or passed over.
            after: Seq,
            /// The segment being read: its first record, its length, whether
            /// it is sealed, and the last of its records the read goes to.
            segment: Seq = values.beginning,
            segment_bytes: Bytes = values.no_bytes,
            sealed: bool = false,
            through: Seq = values.beginning,
            /// A segment is being read: once its postings, or its reading
            /// whole, are done, the read stands at `through`.
            chosen: bool = false,
            /// The segment's postings still to read, oldest first.
            places: std.ArrayList(field_index.format.Posting) = .empty,
            next_place: usize = 0,
            /// The segment is read whole.
            scanning: bool = false,

            fn restart(by: *Indexed, cursor: Seq) void {
                by.after = cursor;
                by.chosen = false;
                by.scanning = false;
                by.places.clearRetainingCapacity();
                by.next_place = 0;
            }

            fn choose(by: *Indexed, segment: Log.Segment, through: Seq, sealed: bool) void {
                by.segment = segment.base_seq;
                by.segment_bytes = segment.bytes;
                by.through = through;
                by.sealed = sealed;
                by.chosen = false;
                by.scanning = false;
                by.places.clearRetainingCapacity();
                by.next_place = 0;
            }

            /// The chosen segment holds nothing more asked for.
            fn passed(by: *Indexed) void {
                by.after = values.greater(by.after, by.through);
                by.chosen = false;
            }

            fn summaryOf(by: *const Indexed) field_index.read.Summaries.Of {
                return .{ .base_seq = by.segment.raw(), .segment_bytes = by.segment_bytes.raw(), .index = @intCast(by.index) };
            }
        };

        /// The name of declared index `i`.
        fn nameOf(i: usize) []const u8 {
            inline for (0..declared.count) |k| if (k == i) return declared.names[k];
            aegis.assert.never("a read names a declared index");
        }

        /// What index `i`'s file for `segment` must describe.
        fn fileOf(segment: Log.Segment, i: usize) field_index.format.Of {
            inline for (0..declared.count) |k| if (k == i) return .{
                .base_seq = segment.base_seq,
                .segment_bytes = segment.bytes,
                .name = declared.names[k],
                .version = declared.version(k),
                .kind = declared.kind(k),
            };
            aegis.assert.never("a read names a declared index");
        }

        /// A walk over the records whose key in index `name` is `key`, after
        /// `from`, oldest first: `replayAt`'s records, those without the key
        /// passed over.
        pub fn readIndexed(self: *Self, io: Io, comptime name: []const u8, key: declared.KeyOf(name), from: Position, walk: *Replay) ReplayAtError!void {
            return self.readBy(io, comptime declared.indexOf(name), declared.askedFor(name, key), from, walk);
        }

        /// A walk over the records whose key in ordered index `name` is in
        /// `[lo, hi]`, after `from`, oldest first.
        pub fn readRange(self: *Self, io: Io, comptime name: []const u8, lo: declared.KeyOf(name), hi: declared.KeyOf(name), from: Position, walk: *Replay) ReplayAtError!void {
            return self.readBy(io, comptime declared.indexOf(name), declared.askedBetween(name, lo, hi), from, walk);
        }

        fn readBy(self: *Self, io: Io, index: usize, asked: field_index.read.Asked, from: Position, walk: *Replay) ReplayAtError!void {
            {
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                const s = guard.value();
                var scan = try s.log.scanIdle();
                errdefer scan.deinit(io);
                walk.* = .{
                    .journal = self,
                    .decoder = self.captureDecoder(),
                    .scan = scan,
                    .arena = .init(self.gpa),
                    .run = .{ .cursor = from.cursor },
                    .whole_through = s.seq,
                    .by = .{ .index = index, .asked = asked, .after = from.cursor },
                };
            }
            errdefer walk.deinit(io);
            try walk.rearmAt(io, from);
        }

        /// What one call of `buildIndexes` did: the segment whose index files
        /// it wrote, and how many sealed segments still lack a current file
        /// of some declared index.
        pub const BuildProgress = struct { segment: Seq, left: usize };

        /// What building a segment's indexes can meet: reading and decoding
        /// it, writing the files, and a journal opened to read.
        pub const BuildError = ReadError || Log.WriteFileError || error{ReadOnly};

        /// Per declared index, what its files and reads have come to.
        pub const IndexStatus = struct {
            pub const Index = struct {
                name: []const u8,
                /// Sealed segments with a file that describes them.
                indexed: usize = 0,
                /// Sealed segments without one: read whole by reads by key
                /// until `buildIndexes` writes it, or for good where a segment
                /// has more than a file's 32-bit counts can say.
                missing: usize = 0,
                /// Segments reads by key have read whole for want of one.
                scanned: u64 = 0,
                /// Files `buildIndexes` has written.
                rebuilt: u64 = 0,
            };
            indexes: [declared.count]Index,
            /// How many times the active segment was sealed early because its
            /// indexes passed `Options.index_memory`.
            sealed_early: u64,
        };

        /// Whether segment `segment`'s file of index `i` describes it: what
        /// the summaries hold, else the file read and checked, its summary
        /// kept. Under the lock.
        fn indexCurrent(self: *Self, s: *State, io: Io, segment: Log.Segment, i: usize) (Allocator.Error || Io.Cancelable)!bool {
            const of = indexSummary(segment, i);
            if (s.indexes.summaries.get(of)) |found| return found == .summary;
            const name: field_index.build.FileName = .of(segment.base_seq, nameOf(i));
            const limit = (segment.bytes.mul(10) catch values.furthest).add(.fromRaw(4096)) catch values.furthest;
            const bytes = aegis.own.readFile(io, s.log.dir.borrow().*, name.slice(), self.gpa, limit) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => return false,
            };
            defer self.gpa.free(bytes);
            const index = field_index.format.Index.parse(.init(bytes), fileOf(segment, i)) catch return false;
            try s.indexes.summaries.put(self.gpa, of, index);
            return true;
        }

        /// Which declared indexes of sealed segment `segment` lack a current
        /// file. A segment with no records needs none, and an index no file
        /// can hold is not one to build.
        fn indexesNeeded(self: *Self, s: *State, io: Io, segment: Log.Segment) (Allocator.Error || Io.Cancelable)![declared.count]bool {
            var needed: [declared.count]bool = @splat(false);
            if (segment.count().eql(values.no_records)) return needed;
            for (&needed, 0..) |*need, i| need.* = !s.indexes.isUnindexable(indexSummary(segment, i)) and !try self.indexCurrent(s, io, segment, i);
            return needed;
        }

        /// What the summaries know index `i` of `segment` by.
        fn indexSummary(segment: Log.Segment, i: usize) field_index.read.Summaries.Of {
            return .{ .base_seq = segment.base_seq.raw(), .segment_bytes = segment.bytes.raw(), .index = @intCast(i) };
        }

        /// The sealed segments: all but the newest, which is being appended to.
        fn sealedSegments(s: *const State) []const Log.Segment {
            const segments = s.log.segments.items;
            return if (segments.len == 0) segments else segments[0 .. segments.len - 1];
        }

        /// Writes the declared indexes' files of the oldest sealed segment
        /// that lacks a current one, read from the segment; null when every
        /// sealed segment has them.
        pub fn buildIndexes(self: *Self, io: Io) BuildError!?BuildProgress {
            if (declared.count == 0) return null;
            if (self.config.access == .read) return error.ReadOnly;
            var scan: Log.Scan = undefined;
            var segment: Log.Segment = undefined;
            var needed: [declared.count]bool = undefined;
            var decoder: Decoder = undefined;
            {
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                const s = guard.value();
                const found = for (sealedSegments(s)) |candidate| {
                    needed = try self.indexesNeeded(s, io, candidate);
                    if (std.mem.findScalar(bool, &needed, true) != null) break candidate;
                } else return null;
                segment = found;
                decoder = self.captureDecoder();
                scan = try s.log.scanIdle();
                errdefer scan.deinit(io);
                if (!try s.log.scanAtInto(io, &scan, segment.base_seq, values.no_bytes)) aegis.assert.never("a segment found under the lock is there under it");
            }
            defer scan.deinit(io);

            // The segment read without the lock, each record's keys computed.
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            var record_arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer record_arena.deinit();
            var entries: [declared.count]std.ArrayList(field_index.format.Entry) = @splat(.empty);
            defer for (&entries) |*list| list.deinit(self.gpa);
            // The scan opens the segment's file when it first reads, without
            // the lock: compaction may have renamed a rewrite in and taken the
            // file away since, as a read by key meets it (`Replay.gone`). The
            // check under the lock below finds the segment changed, and
            // nothing is written; one unchanged without its file is damage.
            var gone = false;
            while (scan.next(io) catch |err| switch (err) {
                error.FileNotFound => taken: {
                    gone = true;
                    break :taken null;
                },
                else => |e| return e,
            }) |line| {
                _ = scan.takeBoundary();
                if ((scan.walking() orelse break) != segment.base_seq) break;
                const header = try line.parse(self.gpa, parseHeader);
                if (values.below(segment.last_seq, header.seq)) break;
                // A stub carries no key in a field index.
                if (header.removed) continue;
                _ = record_arena.reset(.retain_capacity);
                const record = try recordFrom(decoder, record_arena.allocator(), header, line.readForParse());
                var keys: declared.Keys = .{};
                declared.keysKept(&record.event, &keys);
                inline for (0..declared.count) |i| if (needed[i] and keys.has[i]) {
                    const entry: field_index.format.Entry = switch (declared.kind(i)) {
                        .exact => .exact(try arena.allocator().dupe(u8, keys.bytes[i]), header.seq, scan.line_start, 0),
                        .ordered => .ordered(keys.words[i], header.seq, scan.line_start),
                    };
                    try entries[i].append(self.gpa, entry);
                };
            }

            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            // Written only for the segment as it was read: one compacted,
            // cut or dropped since is found again by the next call.
            const still = for (sealedSegments(s)) |now| {
                if (now.base_seq == segment.base_seq) break now.bytes.eql(segment.bytes);
            } else false;
            if (gone and still) return error.FileNotFound;
            if (still) for (&entries, 0..) |*list, i| if (needed[i]) try self.fileIndex(s, io, segment, i, list.items);
            var left: usize = 0;
            for (sealedSegments(s)) |each| {
                const lacking = try self.indexesNeeded(s, io, each);
                if (std.mem.findScalar(bool, &lacking, true) != null) left += 1;
            }
            return .{ .segment = segment.base_seq, .left = left };
        }

        /// Write index `i`'s file of sealed segment `segment`, whose records
        /// are `entries`, and keep its summary; or, where no file can hold
        /// them, note that, and the segment goes on being read whole.
        fn fileIndex(self: *Self, s: *State, io: Io, segment: Log.Segment, i: usize, entries: []const field_index.format.Entry) BuildError!void {
            const of = fileOf(segment, i);
            field_index.format.encode(self.gpa, of, entries, &s.indexes.buf) catch |err| switch (err) {
                error.IndexTooLarge => return s.indexes.unindexable.append(self.gpa, indexSummary(segment, i)),
                error.OutOfMemory => |e| return e,
            };
            const name: field_index.build.FileName = .of(segment.base_seq, nameOf(i));
            try s.log.writeCache(io, name.slice(), s.indexes.buf.items);
            const written = field_index.format.Index.parse(.init(s.indexes.buf.items), of) catch aegis.assert.never("an index file encode wrote is one parse reads");
            try s.indexes.summaries.put(self.gpa, indexSummary(segment, i), written);
            s.indexes.rebuilt[i] +|= 1;
        }

        /// Whether segment `segment`'s file of index `i` says it describes
        /// it: the summaries' word, else the file's header and name read into
        /// the stack, the rest unread. One that cannot be read or does not say
        /// so is missing. Under the lock; it allocates nothing.
        fn headerCurrent(s: *State, io: Io, segment: Log.Segment, i: usize) Io.Cancelable!bool {
            const of = indexSummary(segment, i);
            if (s.indexes.summaries.get(of)) |found| return found == .summary;
            const name: field_index.build.FileName = .of(segment.base_seq, nameOf(i));
            const file = s.log.dir.borrow().openFile(io, name.slice(), .{}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return false,
            };
            defer file.close(io);
            var head: [field_index.format.max_head_bytes]u8 = undefined;
            const read = file.readPositionalAll(io, &head, 0) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return false,
            };
            return field_index.format.describes(head[0..read], fileOf(segment, i));
        }

        /// Per declared index, how many sealed segments have a current file
        /// and how many lack one, and what reads and builds have counted. It
        /// reads only the headers of the files the summaries do not hold.
        pub fn indexStatus(self: *Self, io: Io) Io.Cancelable!IndexStatus {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            var report: IndexStatus = .{ .indexes = undefined, .sealed_early = s.indexes.sealed_early };
            inline for (&report.indexes, 0..) |*each, i| each.* = .{
                .name = declared.names[i],
                .scanned = s.indexes.scanned[i],
                .rebuilt = s.indexes.rebuilt[i],
            };
            for (sealedSegments(s)) |segment| {
                if (segment.count().eql(values.no_records)) continue;
                for (&report.indexes, 0..) |*each, i| {
                    if (try headerCurrent(s, io, segment, i)) each.indexed += 1 else each.missing += 1;
                }
            }
            return report;
        }

        pub fn replay(self: *Self, io: Io, cursor: Seq, walk: *Replay) ReplayError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            return self.replayFrom(s, io, cursor, .{}, walk);
        }

        /// A walk from the record before `before` back, or from the newest
        /// one, made in `walk`, which stays where it is until its `deinit`.
        pub fn replayBack(self: *Self, io: Io, before: ?Seq, walk: *ReplayBack) ReplayError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            const from = if (before) |seq| values.predecessor(seq) orelse values.beginning else s.seq;
            walk.* = .{
                .journal = self,
                .decoder = self.captureDecoder(),
                .scan = try s.log.scanBack(),
                .arena = .init(self.gpa),
                .run = .{ .expected = if (values.below(s.seq, from)) s.seq else from },
            };
        }

        /// `replay`, saying whether the walk may build an index it finds
        /// missing. The scan is chosen under the lock `s` is held through,
        /// whether or not it may build an index. The walk is made in `walk`,
        /// which stays where it is until its `deinit`.
        fn replayFrom(self: *Self, s: *State, io: Io, cursor: Seq, options: Log.ScanOptions, walk: *Replay) ReplayError!void {
            var scan = try s.log.scanFrom(io, cursor, options);
            errdefer scan.deinit(io);
            walk.* = .{
                .journal = self,
                .decoder = self.captureDecoder(),
                .scan = scan,
                .arena = .init(self.gpa),
                .run = .{ .cursor = cursor },
                .whole_through = s.seq,
            };
        }

        /// `replay` of the records whose `at` is in `[lo, hi]`, in sequence
        /// order. It starts at the lowest sequence number whose `at` reaches
        /// `lo` (`seqAtOrAfter`), since no record below it can be in the
        /// window; past it, a segment whose times miss the window is left out
        /// unopened, one whose times rose is left at its first record past
        /// `hi`, and in the rest the records outside are stepped over.
        pub fn replayBetween(self: *Self, io: Io, lo: Time, hi: Time, walk: *Replay) SeekError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            const window: Log.Window = .{ .lo = lo, .hi = hi };
            const first = if (values.atMost(lo, hi)) try s.log.seqAtOrAfter(io, lo) else null;
            // With nothing in the window, the walk starts at the end.
            const cursor = if (first) |seq| values.predecessor(seq) orelse values.beginning else s.seq;
            try self.replayFrom(s, io, cursor, .{ .window = window }, walk);
            walk.window = window;
        }

        pub fn replayAt(self: *Self, io: Io, position: Position, walk: *Replay) ReplayAtError!void {
            {
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                const s = guard.value();
                var scan = try s.log.scanIdle();
                errdefer scan.deinit(io);
                walk.* = .{
                    .journal = self,
                    .decoder = self.captureDecoder(),
                    .scan = scan,
                    .arena = .init(self.gpa),
                    .run = .{ .cursor = position.cursor },
                    .whole_through = s.seq,
                };
            }
            errdefer walk.deinit(io);
            try walk.rearmAt(io, position);
        }

        pub const Follower = follower.Follower(Self);

        /// Starts a follower in `made`, which stays where it is until its
        /// `deinit`.
        pub fn follow(self: *Self, io: Io, from: Seq, made: *Follower) FollowError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            made.* = .{
                .journal = self,
                .walk = .{
                    .journal = self,
                    .decoder = self.captureDecoder(),
                    .scan = try s.log.scanIdle(),
                    .arena = .init(self.gpa),
                    .run = .{ .cursor = from },
                    .whole_through = s.seq,
                },
                .at = from,
                // Started at the newest record, it is held to that one. An
                // empty log has none, and may be started over.
                .link = if (from == s.seq and values.below(s.log.baseSeq(), s.seq)) tip(s) else null,
            };
            made.passGone(s.log.baseSeq());
        }

        /// The checksum of the newest record, which the next one links back
        /// to. Null where the log does not say: a write that failed left it
        /// past what was published, or a reader found a segment whose first
        /// line was not there yet.
        pub fn tip(s: *const State) ?u32 {
            const segments = s.log.segments.items;
            if (segments.len == 0 or segments[segments.len - 1].header_bytes == values.no_bytes) return null;
            if (s.log.lastSeq() != s.seq) return null;
            return s.log.chainTip();
        }

        pub fn verify(self: *Self, io: Io) ReplayError!Records {
            var walk: Replay = undefined;
            {
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                const s = guard.value();
                try self.replayFrom(s, io, s.log.baseSeq(), .{}, &walk);
            }
            defer walk.deinit(io);
            var seen = values.no_records;
            while (try walk.next(io)) |_| seen = values.plus(seen, .fromRaw(1));
            return seen;
        }

        pub fn lastSeq(self: *Self, io: Io) Io.Cancelable!Seq {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            return s.seq;
        }

        pub fn seqAtOrAfter(self: *Self, io: Io, at: Time) SeekError!?Seq {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            return s.log.seqAtOrAfter(io, at);
        }

        pub fn seqAtOrBefore(self: *Self, io: Io, at: Time) SeekError!?Seq {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            return s.log.seqAtOrBefore(io, at);
        }

        pub fn refresh(self: *Self, io: Io) RefreshError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            // A change to the files, once begun, runs to its end: a cancel
            // is taken at the lock, before anything is written, and after it
            // at the caller's next cancelation point, never between the
            // bytes of a record and its flush.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            // A reader has nothing to append by a view that did not get read.
            errdefer s.log.write_failed = s.log.write_failed or (self.config.access == .write and s.log.rearranging);
            try self.readAgain(s, io);
        }

        /// The journal's view of its files taken again from the disk:
        /// `refresh`, `reconcile` and a reader's `backup`. Whatever part of
        /// it fails, one made again does the rest: a sink takes each record
        /// once, and a waiter is woken as soon as the newest record moves.
        /// Where a write has failed, the records a sync may have lost are
        /// made durable before anybody is told of them.
        fn readAgain(self: *Self, s: *State, io: Io) RefreshError!void {
            s.filesMove(self.gpa);
            try s.log.reload(io);
            if (s.log.write_failed) try s.log.writeAgain(io);
            s.clearTail();
            // A writer's points are the file's already. A reader's are read
            // after the segments: a writer moves a point before it cuts what
            // is below it, so a cut the segments show has its point here.
            if (self.config.access == .read) {
                s.streams.points_unread = true;
                try self.loadTruncations(s, io);
            }
            try self.fillTail(s, io);
            // The records found, and what a sink missed before them.
            s.subscriptions.offerAgain();
            try self.deliver(s, io, s.subscriptions.places.items, .all_fail);
        }

        pub fn segmentCount(self: *Self, io: Io) Io.Cancelable!usize {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            return s.log.segments.items.len;
        }

        pub fn oldestSeq(self: *Self, io: Io) Io.Cancelable!Seq {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            return values.following(s.log.baseSeq());
        }

        pub fn openedWith(self: *Self, io: Io) Io.Cancelable!Options {
            // The options are fixed at open, but a call that observes the
            // journal waits its turn at the lock like the others, and is
            // canceled there.
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            return self.config;
        }

        pub const Status = struct {
            /// Whether a persistence operation failed. Writes stay refused
            /// until `reconcile` succeeds; see `AppendError.PersistenceFailed`.
            persistence_failed: bool,
            /// How many unterminated bytes were dropped from the newest
            /// segment during opening or recovery. Zero when none were dropped.
            dropped_bytes: Bytes,
            /// What the records' last sync reached: `flush`, or `.data` on
            /// Linux and Windows for a write into reserved space, and less
            /// where the filesystem declined the call — `.written` from a
            /// network mount on macOS, which declines `F_FULLFSYNC`. Null
            /// before a sync.
            flushed: ?Flush,
            /// The newest record known to be durable, every one before it with
            /// it. What is after it a power cut may take. Null for a `.read`
            /// journal, which cannot know.
            durable: ?Seq,
            /// What the log says of the records before its oldest: that there
            /// were none, that they were dropped on purpose, or nothing.
            history: History,
            /// Sinks that are behind the newest record or void because a call
            /// failed or a record they had was cut.
            stale_sinks: usize,
        };

        pub fn status(self: *Self, io: Io) Io.Cancelable!Status {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            return .{
                .persistence_failed = s.log.write_failed,
                .dropped_bytes = s.log.dropped_bytes,
                .flushed = s.log.flushed,
                .durable = if (self.config.access == .read) null else values.lesser(s.log.durable, s.seq),
                .history = s.log.history(),
                .stale_sinks = s.subscriptions.staleCount(s.seq),
            };
        }

        pub const Stats = struct {
            /// How many segment files it is spread over.
            segments: usize,
            /// How many records they hold.
            records: Records,
            /// The bytes of those records, over every segment. The line at
            /// the head of each segment file is not counted, and neither are
            /// the index sidecars, the lock and the snapshot: those are the
            /// framing, a cache and a copy of a fold, not the log.
            bytes: Bytes,
            /// The oldest sequence number still held and the newest. Both are
            /// zero on a log with no records in it.
            oldest_seq: Seq,
            newest_seq: Seq,
        };

        pub fn stats(self: *Self, io: Io) Io.Cancelable!Stats {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            var bytes = values.no_bytes;
            for (s.log.segments.items) |segment| {
                bytes = values.plus(bytes, values.minus(segment.bytes, segment.header_bytes));
            }
            const oldest = values.following(s.log.baseSeq());
            const empty = s.seq == values.beginning or values.below(s.seq, oldest);
            return .{
                .segments = s.log.segments.items.len,
                .records = if (empty) values.no_records else values.span(oldest, s.seq) orelse values.no_records,
                .bytes = bytes,
                .oldest_seq = if (empty) values.beginning else oldest,
                .newest_seq = if (empty) values.beginning else s.seq,
            };
        }

        pub fn subscribe(self: *Self, io: Io, sinks: []const *Sink, from: Seq) SubscribeError!void {
            const places = try self.gpa.alloc(Subscriptions.Place, sinks.len);
            defer self.gpa.free(places);
            {
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                const s = guard.value();
                // A fold that holds the records up to `from` needs the one after
                // it, and one that holds none needs the first there ever was.
                if (values.below(from, s.log.baseSeq())) return error.HistoryDropped;
                s.subscriptions.fresh(sinks, from, places);
                try s.subscriptions.reserve(self.gpa, places.len);
                // Here from the start, so that a cut made during the walk
                // reaches them.
                s.subscriptions.join(places);
            }
            errdefer {
                var guard = self.state.acquireUncancelable(io);
                defer guard.deinit(io);
                guard.value().subscriptions.leave(places);
                self.recovered.broadcast(io);
            }
            self.bringOn(io, places, .one_fails) catch |err| switch (err) {
                error.HistoryRewritten => aegis.assert.never("a sink cut below as it joins is registered, for `recover` to answer"),
                else => |e| return e,
            };
        }

        pub fn recover(self: *Self, io: Io, sinks: []const *Sink) RecoverError!void {
            const places = taken: {
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                // Two calls of one sink never overlap.
                while (guard.value().subscriptions.anyHeld(sinks)) {
                    guard.wait(&self.recovered, io, .none) catch |err| switch (err) {
                        error.Canceled => return error.Canceled,
                        error.Timeout, error.WaiterLimit => aegis.assert.never("`.none` has no deadline, and `recovered` has no limit"),
                    };
                }
                const s = guard.value();
                const stale = s.subscriptions.staleAmong(sinks, s.seq);
                if (stale == 0) return;
                const places = try self.gpa.alloc(Subscriptions.Place, stale);
                s.subscriptions.take(sinks, s.log.baseSeq(), s.seq, places);
                break :taken places;
            };
            defer self.gpa.free(places);
            {
                errdefer {
                    var guard = self.state.acquireUncancelable(io);
                    defer guard.deinit(io);
                    self.giveBack(guard.value(), io, places);
                }
                try self.bringOn(io, places, .all_fail);
            }
            if (Subscriptions.firstFailure(places)) |err| return err;
        }

        /// The sinks a `subscribe` or a `recover` had are called by whoever
        /// has the lock again.
        fn giveBack(self: *Self, s: *State, io: Io, places: []const Subscriptions.Place) void {
            s.subscriptions.giveBack(places);
            self.recovered.broadcast(io);
        }

        /// Bring `places`, whose sinks the caller joined or took, to the
        /// newest record, and give them back. The files are read without the
        /// lock, pass after pass from where the sinks have got to, while
        /// appends go on beside it; the last records are handed on under it,
        /// in the hold that gives the sinks back, so that the next append
        /// hands each the record after them. On an error nothing was given
        /// back, and `places` say where each has got to.
        ///
        /// With `.one_fails`, the first sink that cannot go on is the error,
        /// and one that had a record which was cut meanwhile is given back
        /// as it is. With `.all_fail` that one starts again if it can, and
        /// why a sink was left behind is in its place.
        fn bringOn(self: *Self, io: Io, places: []Subscriptions.Place, until: Until) RecoverError!void {
            var passes: usize = 0;
            // What ended the last pass short of its end, and how often the
            // journal had moved its records when that pass was chosen.
            var ended: ?ReplayError = null;
            var moves: u64 = 0;
            while (true) {
                // Without the lock: a fold may load the snapshot to start from.
                if (until == .all_fail) Subscriptions.reset(places, io);
                var walk: Replay = undefined;
                {
                    var guard = try self.state.acquire(io);
                    defer guard.deinit(io);
                    const s = guard.value();
                    // A pass the records were moved from under says nothing
                    // of the files: the next one begins where it got to.
                    if (ended) |err| if (s.moves == moves) return err;
                    ended = null;
                    const cut = s.subscriptions.overtaken(places);
                    switch (until) {
                        .one_fails => if (Subscriptions.anyDropped(places, s.log.baseSeq())) return error.HistoryDropped,
                        .all_fail => {
                            // What one started from was cut meanwhile. Each
                            // such turn is a truncation.
                            if (cut) continue;
                            Subscriptions.judge(places, s.log.baseSeq());
                        },
                    }
                    const from = Subscriptions.begin(places, s.log.baseSeq(), s.seq) orelse s.seq;
                    const left = values.span(values.following(from), s.seq) orelse values.no_records;
                    if (passes == unlocked_passes or values.atMost(left, self.few_enough)) {
                        try self.deliver(s, io, places, until);
                        if (until == .one_fails) if (Subscriptions.firstFailure(places)) |err| return err;
                        self.giveBack(s, io, places);
                        return;
                    }
                    try self.replayFrom(s, io, from, .{}, &walk);
                    // No further than what was published: past it may be what
                    // a write that fails leaves.
                    walk.bound = .{ .through = s.seq, .at = from, .link = null };
                    moves = s.moves;
                }
                defer walk.deinit(io);
                passes += 1;
                handOver(&walk, io, places, until) catch |err| switch (err) {
                    error.Canceled, error.OutOfMemory => |e| return e,
                    else => |e| ended = e,
                };
                if (until == .one_fails) if (Subscriptions.firstFailure(places)) |err| return err;
            }
        }

        /// Hand `places` the records of `walk`, which is bounded, without the
        /// lock. A place moves with each record its sink took, so after a
        /// failure to read it says where to go on from. A walk that ends
        /// before its bound is `error.DiscontinuousSeq`.
        fn handOver(walk: *Replay, io: Io, places: []Subscriptions.Place, until: Until) ReplayError!void {
            while (try walk.next(io)) |record| {
                if (until.isOver(Subscriptions.hand(places, io, record))) return;
            }
            const through = walk.bound.?.through;
            if (values.below(walk.position().cursor, through)) return error.DiscontinuousSeq;
            // Past the removed records the walk stepped over, too.
            Subscriptions.passed(places, through);
        }

        /// How long a delivery goes on once a sink has failed.
        const Until = enum {
            /// No longer: the sinks are registered together or not at all.
            one_fails,
            /// As long as another takes the records.
            all_fail,

            fn isOver(until: Until, taken: Subscriptions.Taken) bool {
                return switch (taken) {
                    .by_all => false,
                    .by_some => until == .one_fails,
                    .by_none => true,
                };
            }
        };

        /// Hand each of `places` every record after its own position up to
        /// the newest, in one pass under the lock: from the tail where that
        /// reaches back far enough for all of them, from the disk where it
        /// does not. One whose next record is gone, or that holds nothing to
        /// go on from, takes none. A place moves with each record its sink
        /// took, so after a failure to read it says where to go on from; a
        /// sink's own failure is left in its place. A log that does not hold
        /// every record up to the newest is `error.DiscontinuousSeq`.
        fn deliver(self: *Self, s: *State, io: Io, places: []Subscriptions.Place, until: Until) ReplayError!void {
            var from = Subscriptions.begin(places, s.log.baseSeq(), s.seq) orelse return;
            if (!s.tailSince(from).complete) {
                var walk: Replay = undefined;
                try self.replayFrom(s, io, from, .{ .may_write = true }, &walk);
                defer walk.deinit(io);
                while (try walk.next(io)) |record| {
                    // A reader's files may already hold records past the
                    // newest it knows; they arrive with its next refresh.
                    if (values.below(s.seq, record.seq)) break;
                    if (until.isOver(Subscriptions.hand(places, io, record))) return;
                }
                // Past the removed records the walk stepped over, too.
                from = values.lesser(walk.position().cursor, s.seq);
                Subscriptions.passed(places, from);
            }
            const window = s.tailSince(from);
            if (!window.complete) return error.DiscontinuousSeq;
            for (window.records) |owned| {
                if (until.isOver(Subscriptions.hand(places, io, owned.record))) return;
            }
            Subscriptions.passed(places, s.seq);
        }

        pub fn unsubscribe(self: *Self, io: Io, sink: *Sink) void {
            var guard = self.state.acquireUncancelable(io);
            defer guard.deinit(io);
            while (guard.value().subscriptions.isHeld(sink)) {
                guard.waitUncancelable(&self.recovered, io, .none) catch |err| switch (err) {
                    error.Timeout, error.WaiterLimit => aegis.assert.never("`.none` has no deadline, and `recovered` has no limit"),
                };
            }
            guard.value().subscriptions.remove(sink);
        }

        pub const Tailer = struct {
            journal: *Self,
            gpa: Allocator,
            /// This reader's name, owned by the tailer.
            name: []const u8,
            /// Where it has got to. Zero for a name that has never committed
            /// one, and left where it was by a `compact` that dropped past
            /// it — compare it against `oldestSeq` to see what has gone.
            committed: Seq,

            pub fn cursor(tail: *Tailer, io: Io) Io.Cancelable!Seq {
                const self = tail.journal;
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                return tail.committed;
            }

            pub fn deinit(tail: *Tailer) void {
                tail.gpa.free(tail.name);
                tail.* = undefined;
            }

            pub fn replay(tail: *Tailer, io: Io, walk: *Replay) ReplayError!void {
                const self = tail.journal;
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                const s = guard.value();
                return self.replayFrom(s, io, tail.committed, .{}, walk);
            }

            pub fn commit(tail: *Tailer, io: Io, seq: Seq) TailerError!void {
                const self = tail.journal;
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                const s = guard.value();

                var document: std.Io.Writer.Allocating = .init(self.gpa);
                defer document.deinit();
                json.write(&document.writer, CursorDocument{ .fmt = document_format, .seq = seq.raw() }, .{}) catch
                    return error.OutOfMemory;

                const file = try cursorName(self.gpa, tail.name);
                defer self.gpa.free(file);
                // A cursor past the newest record speaks for those there are.
                try self.makeDurable(s, io, values.lesser(seq, s.seq));
                try s.log.writeAtomic(io, file, document.written());
                tail.committed = seq;
            }

            pub fn forget(tail: *Tailer, io: Io) TailerError!void {
                const self = tail.journal;
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                const s = guard.value();
                const file = try cursorName(self.gpa, tail.name);
                defer self.gpa.free(file);
                s.log.dir.borrow().deleteFile(io, file) catch |err| switch (err) {
                    error.FileNotFound => return,
                    error.Canceled => return error.Canceled,
                    else => |e| return e,
                };
                try s.log.syncDir(io);
            }
        };

        pub const Reader = struct {
            /// Owned by the `Readers` it came in.
            name: []const u8,
            cursor: Seq,
        };

        /// Only the readers facade hands out access to this state.
        pub const Readers = struct {
            items: []const Reader,
            arena: std.heap.ArenaAllocator,

            pub fn deinit(list: *Readers) void {
                list.arena.deinit();
                list.* = undefined;
            }
        };

        /// Lists into `list`, which stays where it is until its `deinit`:
        /// the names are its arena's.
        pub fn readers(self: *Self, gpa: Allocator, io: Io, list: *Readers) TailerError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();

            list.* = .{ .items = &.{}, .arena = .init(gpa) };
            errdefer list.deinit();
            const a = list.arena.allocator();
            var found: std.ArrayList(Reader) = .empty;

            var iterator = s.log.dir.borrow().iterate();
            while (try iterator.next(io)) |entry| {
                if (entry.kind == .directory) continue;
                if (!std.mem.endsWith(u8, entry.name, cursor_extension)) continue;
                const name = entry.name[0 .. entry.name.len - cursor_extension.len];
                if (!validTailerName(name)) continue;
                // Forgotten since the listing — by another process, since
                // this one holds the lock: a reader that is gone has nothing
                // left for retention to keep, so it is not listed at zero.
                const cursor = try self.committedCursor(s, io, name) orelse continue;
                try found.append(a, .{ .name = try a.dupe(u8, name), .cursor = cursor });
            }
            list.items = try found.toOwnedSlice(a);
        }

        pub fn minCursor(self: *Self, io: Io) TailerError!?Seq {
            var list: Readers = undefined;
            try self.readers(self.gpa, io, &list);
            defer list.deinit();
            var lowest: ?Seq = null;
            for (list.items) |reader| {
                lowest = if (lowest) |value| values.lesser(value, reader.cursor) else reader.cursor;
            }
            return lowest;
        }

        pub fn tailer(self: *Self, io: Io, name: []const u8, tail: *Tailer) TailerError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            if (!validTailerName(name)) return error.InvalidName;
            const owned = try self.gpa.dupe(u8, name);
            errdefer self.gpa.free(owned);
            tail.* = .{ .journal = self, .gpa = self.gpa, .name = owned, .committed = try self.readCursor(s, io, owned) };
        }

        /// One path component of lowercase letters, digits, `-` and `_`: the
        /// characters every filesystem this package runs on agrees about, and
        /// none of the ones — a separator, a dot, a colon — that would let a
        /// name reach out of the journal's directory or name a file already
        /// in it. Lowercase only, because the default filesystems of macOS
        /// and Windows fold case: two names that differ only in it would
        /// share one cursor file there.
        fn validTailerName(name: []const u8) bool {
            if (name.len == 0 or name.len > 64) return false;
            for (name) |byte| switch (byte) {
                'a'...'z', '0'...'9', '-', '_' => {},
                else => return false,
            };
            return true;
        }

        fn cursorName(gpa: Allocator, name: []const u8) Allocator.Error![]u8 {
            return std.mem.concat(gpa, u8, &.{ name, cursor_extension });
        }

        /// Read one of the two documents beside the log — the snapshot or a
        /// cursor — into `arena`, bounded, and check the version it says it
        /// is in. Null when there is no such file, which is not an error for
        /// either of them.
        ///
        /// Framing and read bounds have their own errors here; each caller
        /// translates them into its snapshot or cursor contract.
        const DocumentError = Allocator.Error || Io.Cancelable ||
            error{ MalformedDocument, UnsupportedFormat, StreamTooLong };

        fn readDocument(
            s: *State,
            io: Io,
            arena: Allocator,
            Document: type,
            name: []const u8,
            limit: Bytes,
        ) DocumentError!?Document {
            const bytes = aegis.own.readFile(io, s.log.dir.borrow().*, name, arena, limit) catch |err| switch (err) {
                error.FileNotFound => return null,
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                error.StreamTooLong => return error.StreamTooLong,
                else => return error.MalformedDocument,
            };
            const how: json.ParseOptions = .{ .ignore_unknown_fields = true, .limits = .sized(values.limit(limit)) };
            const Versioned = struct { fmt: u32 };
            const version = json.parseLeaky(Versioned, arena, bytes, how) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.MalformedDocument,
            };
            if (version.fmt != document_format) return error.UnsupportedFormat;
            return json.parseLeaky(Document, arena, bytes, how) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.MalformedDocument,
            };
        }

        /// Where the named reader has got to: zero for a name with no
        /// cursor file, which is a reader that has never committed.
        fn readCursor(self: *Self, s: *State, io: Io, name: []const u8) TailerError!Seq {
            return try self.committedCursor(s, io, name) orelse values.beginning;
        }

        /// The named reader's committed cursor, or null when there is no
        /// cursor file for it.
        fn committedCursor(self: *Self, s: *State, io: Io, name: []const u8) TailerError!?Seq {
            const file = try cursorName(self.gpa, name);
            defer self.gpa.free(file);

            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const Document = struct { seq: u64 };
            // A cursor is a number with a name on it. Nothing this package
            // writes there is longer than this, so nothing longer is read.
            const document = (readDocument(
                s,
                io,
                arena.allocator(),
                Document,
                file,
                .fromRaw(4096),
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                error.UnsupportedFormat => return error.UnsupportedFormat,
                else => return error.CorruptCursor,
            }) orelse return null;
            // Any number is a place to have got to, so this is a position
            // read off a disk and not a record to look up.
            return .fromRaw(document.seq);
        }

        //====================================================================
        // Snapshots and retention.
        //====================================================================

        pub fn snapshot(self: *Self, io: Io, state_bytes: []const u8) SnapshotError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            // A change to the files, once begun, runs to its end: a cancel
            // is taken at the lock, before anything is written, and after it
            // at the caller's next cancelation point, never between the
            // bytes of a record and its flush.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            if (self.config.access == .write and s.log.rearranging) return error.WriteFailed;

            const encoder = std.base64.standard.Encoder;
            const encoded_size = encoder.calcSize(state_bytes.len);
            const framing_size = std.fmt.count(
                "{{\"fmt\":{d},\"seq\":{d},\"state\":\"\"}}",
                .{ document_format, s.seq.raw() },
            );
            const largest = values.limit(self.config.max_snapshot_bytes);
            if (encoded_size > largest or framing_size > largest - encoded_size) {
                return error.SnapshotTooLarge;
            }
            const b64 = try self.gpa.alloc(u8, encoded_size);
            defer self.gpa.free(b64);
            _ = encoder.encode(b64, state_bytes);

            var document: std.Io.Writer.Allocating = .init(self.gpa);
            defer document.deinit();
            json.write(&document.writer, SnapshotDocument{ .fmt = document_format, .seq = s.seq.raw(), .state = b64 }, .{ .limits = .sized(largest) }) catch |err| switch (err) {
                error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                else => aegis.assert.never("base64 is text, and the document was measured against `largest`"),
            };

            try self.makeDurable(s, io, s.seq);
            try s.log.writeSnapshot(io, document.written());
        }

        /// Make the records through `seq` durable, before a document that
        /// says they have been read: a snapshot or a cursor that outlived
        /// them would step over the records that take their numbers next. A
        /// reader has no records of its own to sync, and does nothing.
        ///
        /// A sync that fails latches the journal, as an append's does, and
        /// after a failure what is not known to be durable is
        /// `error.Poisoned` until `reconcile`: another sync could come back
        /// clean over a record that was lost.
        fn makeDurable(self: *Self, s: *State, io: Io, seq: Seq) Log.SyncRecordsError!void {
            if (self.config.access == .read) return;
            // The newest record may be one a stopped change has already removed.
            if (s.log.rearranging) return error.Poisoned;
            if (s.log.isDurable(seq)) return;
            if (s.log.write_failed) return error.Poisoned;
            // A sync, once begun, runs to its end: a cancel is no failure of
            // the disk's.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            errdefer s.log.write_failed = true;
            try s.log.syncThrough(io, seq);
        }

        pub const SyncError = Io.Cancelable || Log.SyncRecordsError || error{ReadOnly};

        pub fn sync(self: *Self, io: Io) SyncError!Seq {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            if (self.config.access == .read) return error.ReadOnly;
            const newest = s.seq;
            try self.makeDurable(s, io, newest);
            return newest;
        }

        pub fn keepSynced(self: *Self, io: Io) SyncError!void {
            if (self.config.access == .read) return error.ReadOnly;
            const after = switch (self.config.sync) {
                .every => |every| every.after orelse return,
                .always, .on_segment, .never => return,
            };
            while (true) {
                const due: Io.Timeout = due: {
                    var guard = try self.state.acquire(io);
                    defer guard.deinit(io);
                    while (true) {
                        const s = guard.value();
                        if (s.log.syncDue(after)) |due| {
                            const now: values.Moment = .fromTimestamp(Io.Clock.awake.now(io), .exact);
                            if (values.below(now, due)) break :due .{ .deadline = due.toIoTimestamp() };
                            try self.makeDurable(s, io, s.seq);
                        }
                        // Nothing waits: until something is appended.
                        guard.wait(&self.changed, io, .none) catch |err| switch (err) {
                            error.Canceled => return error.Canceled,
                            error.Timeout => aegis.assert.never("a wait with no timeout does not time out"),
                            error.WaiterLimit => aegis.assert.never("`changed` has no limit"),
                        };
                    }
                };
                // Without the lock: appends go on, and may sync meanwhile.
                try due.sleep(io);
            }
        }

        pub fn dropSegmentsBefore(self: *Self, io: Io, seq: Seq) DropError!u64 {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            // A change to the files, once begun, runs to its end: a cancel
            // is taken at the lock, before anything is written, and after it
            // at the caller's next cancelation point, never between the
            // bytes of a record and its flush.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            return self.dropThrough(s, io, seq);
        }

        pub fn retain(self: *Self, io: Io, retention: Retention) DropError!u64 {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            // As for `dropSegmentsBefore`: a cancel is taken at the lock.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            if (self.config.access == .read) return error.ReadOnly;
            if (s.log.rearranging) return error.WriteFailed;
            return self.dropThrough(s, io, try s.log.pastLimits(io, retention) orelse return 0);
        }

        /// Drop the oldest segments whose records are all at or before `seq`,
        /// under the lock its caller holds with the cancel held back.
        fn dropThrough(self: *Self, s: *State, io: Io, seq: Seq) DropError!u64 {
            if (self.config.access == .read) return error.ReadOnly;
            // By an inventory the files have left behind, every segment that
            // does hold records could go.
            if (s.log.rearranging) return error.WriteFailed;
            // The streams whose records go stand past them first, durably, so
            // that none starts again at a version it had.
            try self.raiseFloors(s, io, seq, .whole_segments);
            // However many go before one cannot, their records leave the tail.
            defer s.dropTailBefore(values.following(s.log.baseSeq()));
            s.moves +%= 1;
            return s.log.dropSegmentsBefore(io, seq);
        }

        pub fn truncateAfter(self: *Self, io: Io, seq: Seq) TruncateError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            // A change to the files, once begun, runs to its end: a cancel
            // is taken at the lock, before anything is written, and after it
            // at the caller's next cancelation point, never between the
            // bytes of a record and its flush.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            if (self.config.access == .read) return error.ReadOnly;
            if (s.log.write_failed) return error.PersistenceFailed;
            // A cut that cannot be made is refused here, with the snapshot
            // and every record where it was.
            const cut = try s.log.cutAfter(io, seq) orelse return;
            try self.retireSnapshotAfter(s, io, seq);
            errdefer s.log.write_failed = s.log.rearranging;
            s.filesMove(self.gpa);
            try s.log.truncateTo(io, cut);
            s.clearTail();
            try self.fillTail(s, io);
        }

        /// Remove a snapshot folded from records after `seq`, before they
        /// are cut. The numbers a truncation frees are handed out again, so
        /// such a snapshot would later look current over a history it never
        /// saw. Gone first: a crash before the cut leaves a log with no
        /// snapshot, which replays from the start, never a stale one. One
        /// that cannot be read does not say which records it was folded
        /// from, so it is the error, with nothing cut.
        fn retireSnapshotAfter(self: *Self, s: *State, io: Io, seq: Seq) TruncateError!void {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const document = try self.snapshotDocument(s, io, arena.allocator(), struct { seq: u64 }) orelse return;
            if (values.below(seq, .fromRaw(document.seq))) try s.log.removeSnapshot(io);
        }

        /// The snapshot's file as `Document`, or null when there is none.
        fn snapshotDocument(self: *const Self, s: *State, io: Io, arena: Allocator, Document: type) (Allocator.Error || Io.Cancelable || error{ UnsupportedFormat, SnapshotTooLarge, CorruptSnapshot })!?Document {
            return readDocument(s, io, arena, Document, Log.snapshot_name, self.config.max_snapshot_bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                error.UnsupportedFormat => return error.UnsupportedFormat,
                error.StreamTooLong => return error.SnapshotTooLarge,
                error.MalformedDocument => return error.CorruptSnapshot,
            };
        }

        pub fn compact(self: *Self, io: Io, keep_after_seq: Seq) CompactError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            // A change to the files, once begun, runs to its end: a cancel
            // is taken at the lock, before anything is written, and after it
            // at the caller's next cancelation point, never between the
            // bytes of a record and its flush.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            if (self.config.access == .read) return error.ReadOnly;
            if (s.log.write_failed) return error.PersistenceFailed;
            try self.raiseFloors(s, io, keep_after_seq, .every_record);
            errdefer {
                s.log.write_failed = s.log.rearranging;
                s.dropTailBefore(values.following(s.log.baseSeq()));
            }
            s.filesMove(self.gpa);
            try s.log.compact(io, keep_after_seq);
            // The streams' records below their truncation points become
            // stubs: their events leave the files.
            try self.redactTruncated(s, io);
            s.clearTail();
            try self.fillTail(s, io);
        }

        pub fn backup(self: *Self, io: Io, dest: []const u8) BackupError!Seq {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            if (self.config.access == .read) {
                // A reader's segment inventory is a snapshot from its last
                // open or refresh. Backup begins with a current directory
                // view so rotations completed before this call are included.
                try self.readAgain(s, io);
            }
            return s.log.backup(io, dest);
        }

        //====================================================================
        // Internals.
        //====================================================================

        /// A record serialised and waiting to be written.
        ///
        /// `record` is there when something will read it: an arena owns every
        /// slice of it. A tail or sink takes ownership after the write; a
        /// round-trip check alone releases it as soon as it has been staged.
        /// When nothing will — no tail, no sink, no round-trip check —
        /// the line is the only thing built, and it is the journal's `line`:
        /// valid until the next record is encoded, which is after this one
        /// has been handed to the log.
        const Built = struct {
            arena: ?*std.heap.ArenaAllocator,
            bytes: []const u8,
            seq: Seq,
            at: Time,
            /// This record's checksum, which the next one links back to.
            checksum: u32,
            record: ?Record,

            fn release(built: *Built) void {
                if (built.arena) |arena| destroyArena(arena);
            }
        };

        /// Whether a record needs an owner after the write, for the cache or
        /// for callbacks. Verification alone reads it before the write.
        fn keepsRecords(self: *const Self, s: *State) bool {
            return self.config.tail_records != values.no_records or s.subscriptions.count() != 0;
        }

        /// Whether encoding must parse its result, for a reader or a check.
        fn needsRecord(self: *const Self, s: *State) bool {
            return self.keepsRecords(s) or self.config.verify_round_trip;
        }

        /// What writing a record's value refused, as an append says it: the
        /// buffer's own failure, a value past the record bound, or a value
        /// the format cannot write.
        fn refused(encoding: *const Encoding, err: anyerror) AppendError {
            return switch (err) {
                error.WriteFailed => switch (encoding.diagnose(error.WriteFailed)) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.WriteFailed => error.NotRoundTrippable,
                },
                error.OutOfMemory => error.OutOfMemory,
                error.InputLimit, error.OutputLimit, error.LengthLimit, error.ItemLimit, error.WorkLimit, error.AllocationLimit => error.RecordTooLarge,
                else => error.NotRoundTrippable,
            };
        }

        /// The record's line written into `encoding` as strand writes a
        /// `Line`, null optionals included, and left open: the checksum is
        /// its last member. Its shape is the one for what the record is in:
        /// a batch, a stream, both or neither. What strand holds of a wide
        /// event while it writes it is on the journal's allocator, and given
        /// back before this returns.
        fn openLine(self: *const Self, encoding: *Encoding, seq: Seq, at: Time, back_link: u32, event: Event, batch: ?envelope.Batch, place: ?StreamAt) AppendError!json.OpenObject {
            const out = &encoding.output;
            // A `Raw` is checked as `eventParse` has it read.
            const value_options: json.WriteOptions = .{ .gpa = self.gpa, .limits = .sized(values.limit(self.config.max_record_bytes)), .raw = .syntax };
            const v = self.config.schema_version;
            return (if (batch) |b| (if (place) |in| json.writeObjectOpen(&out.writer, LineInStreamBatch{
                .seq = seq.raw(),
                .at = at.raw(),
                .v = v,
                .p = back_link,
                .bf = b.first.raw(),
                .bl = b.last.raw(),
                .s = in.id,
                .sv = in.version.raw(),
                .ev = event,
            }, value_options) else json.writeObjectOpen(&out.writer, LineInBatch{
                .seq = seq.raw(),
                .at = at.raw(),
                .v = v,
                .p = back_link,
                .bf = b.first.raw(),
                .bl = b.last.raw(),
                .ev = event,
            }, value_options)) else if (place) |in| json.writeObjectOpen(&out.writer, LineInStream{
                .seq = seq.raw(),
                .at = at.raw(),
                .v = v,
                .p = back_link,
                .s = in.id,
                .sv = in.version.raw(),
                .ev = event,
            }, value_options) else json.writeObjectOpen(&out.writer, Line{
                .seq = seq.raw(),
                .at = at.raw(),
                .v = v,
                .p = back_link,
                .ev = event,
            }, value_options)) catch |err| return refused(encoding, err);
        }

        /// Serialise one record.
        ///
        /// Where something will read the record back — a tail, a sink, or the
        /// round-trip check asked for — it is parsed back out of the bytes
        /// that will be written, so what memory holds is exactly what a reopen
        /// would produce: an `Event` whose slices point at a stack buffer is
        /// safe to append. Where nothing will, that parse would build a record
        /// and drop it unread, so it is not done.
        fn encode(self: *Self, s: *State, seq: Seq, at: Time, back_link: u32, event: Event, batch: ?envelope.Batch, place: ?StreamAt, unsynced_before: bool) AppendError!Built {
            // A record numbered outside what a reader accepts would be durable
            // before anything noticed, so these hold in every build.
            aegis.assert.invariant(seq != values.beginning, "a record is numbered from one");
            aegis.assert.invariant(values.atMost(seq, values.newest_possible), "a record is numbered no higher than an i64");
            if (batch) |bounds| {
                aegis.assert.invariant(values.atMost(bounds.first, seq), "a batch starts at or before its record");
                aegis.assert.invariant(values.atMost(seq, bounds.last), "a batch ends at or after its record");
            }
            const needs_record = self.needsRecord(s);
            const arena: ?*std.heap.ArenaAllocator = if (needs_record) try createArena(self.gpa) else null;
            errdefer if (arena) |a| destroyArena(a);

            // The bytes are the ones strand writes for a `Line`, written into
            // the one buffer that becomes the stored bytes; the suite's golden
            // lines and its property over every shape hold it to that.
            //
            // A record something keeps is written into its own arena, sized
            // from the last record so a run of records alike is written
            // without growing the buffer. One nothing keeps is written into
            // the journal's `line`, which it hands back grown or not.
            var encoding: Encoding = .init(if (arena) |a| .init(a.allocator()) else .fromArrayList(self.gpa, &s.line));
            const out = &encoding.output;
            defer if (!needs_record) {
                s.line = out.toArrayList();
            };
            if (needs_record) {
                out.ensureTotalCapacityPrecise(s.record_hint + 32) catch return error.OutOfMemory;
            } else {
                out.clearRetainingCapacity();
            }
            var record = try self.openLine(&encoding, seq, at, back_link, event, batch, place);
            // Whether what is before this record's commit was durable, which
            // tells an open a commit a power cut took from damage to one that
            // was synced (docs/design.md).
            if (unsynced_before) record.member("u", @as(u8, 1)) catch return error.OutOfMemory;
            // The checksum covers everything the record says except the
            // checksum itself: the object so far, before `,"c":<crc>}` closes
            // it.
            const sum = checksum(out.written());
            record.member("c", sum) catch return error.OutOfMemory;
            record.close() catch return error.OutOfMemory;
            // The bound counts the exact stored line, the checksum's digits
            // included, before any file write.
            if (out.written().len > values.limit(self.config.max_record_bytes)) return error.RecordTooLarge;

            if (!needs_record) {
                const stored = out.written();
                return .{
                    .arena = null,
                    .bytes = stored,
                    .seq = seq,
                    .at = at,
                    .checksum = sum,
                    .record = null,
                };
            }

            const stored = out.toOwnedSlice() catch return error.OutOfMemory;
            s.record_hint = stored.len;
            // The event is read back out of the bytes that will be written,
            // found by the envelope reader every replay uses, and parsed
            // exactly as every read parses it, so an event a read would
            // refuse is refused here, before it reaches the disk.
            const fields = envelope.read(self.gpa, stored) catch |err| switch (err) {
                error.NotRecord => return error.NotRoundTrippable,
                error.OutOfMemory => |e| return e,
            };
            const span = (fields.head() catch return error.NotRoundTrippable).ev;
            const parsed = json.parseLeaky(
                Event,
                arena.?.allocator(),
                stored[span.from..span.to],
                eventParse(stored.len),
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.NotRoundTrippable,
            };
            return .{
                .arena = arena,
                .bytes = stored,
                .seq = seq,
                .at = at,
                .checksum = sum,
                .record = .{
                    .seq = seq,
                    .at = at,
                    .version = self.config.schema_version,
                    // The id the record carries is the one in its own bytes.
                    .stream = if (place) |in| .{ .id = idIn(stored, in.id), .version = in.version } else null,
                    .event = parsed,
                    .bytes = stored,
                },
            };
        }

        /// Read the newest records back into the tail, and check that they say
        /// what the segment names say.
        fn fillTail(self: *Self, s: *State, io: Io) RefreshError!void {
            const newest = s.log.lastSeq();
            if (newest != s.seq) {
                // A sink that had one of the records cut is stale from here
                // on: the number it stands at will be another record's.
                if (values.below(newest, s.seq)) s.subscriptions.cutTo(newest);
                s.seq = newest;
                // Here, where the number moves: a waiter is owed the wake
                // whatever becomes of the tail.
                self.wake(io);
            }
            var rebuilt: Tail = .{};
            errdefer rebuilt.deinit(self.gpa);
            // The walk begins after this record: none of the tail's is before
            // it, nor is it before the log.
            const base = s.log.baseSeq();
            const from = values.greater(values.back(s.seq, self.config.tail_records) orelse base, base);

            var scan = try s.log.scanFrom(io, from, .{ .may_write = true, .extent = .known });
            defer scan.deinit(io);

            var run: Continuity = .{ .cursor = from };
            while (try scan.next(io)) |line| {
                if (scan.takeBoundary()) |boundary| try run.beginSegment(boundary);
                const header = try line.parse(self.gpa, parseHeader);
                if (!try run.accept(header) or header.removed) continue;

                const arena = try createArena(self.gpa);
                errdefer destroyArena(arena);
                const stored = try arena.allocator().dupe(u8, line.readForParse());
                const record = try recordFrom(self.captureDecoder(), arena.allocator(), header, stored);
                try rebuilt.entries.ensureUnusedCapacity(self.gpa, 1);
                rebuilt.appendAssumeCapacity(.{ .record = record, .arena = arena });
                rebuilt.trim(self.config);
            }

            // Continuity belongs to the walk, not the cache: either tail
            // ceiling may evict even the newest record while it is read.
            if (run.expected) |next| {
                if (next != values.following(s.seq)) return error.DiscontinuousSeq;
            } else if (from != s.seq or !s.log.newestIsEmpty()) {
                // A walk from the newest record reads that one, or nothing
                // where the segment after it has no record yet. Any other
                // that reads nothing missed what the names say is there.
                return error.DiscontinuousSeq;
            }
            forgetStreams(s);
            s.tail.deinit(self.gpa);
            s.tail = rebuilt;
        }

        //====================================================================
        // Streams.
        //====================================================================

        pub const StreamReadError = RefreshError || error{StreamCompacted};

        pub const TruncateStreamError = RefreshError || Log.WriteFileError || error{ ReadOnly, PersistenceFailed, StreamCompacted };

        /// The name of the file that keeps each truncated stream's point, in
        /// the journal's directory.
        pub const truncations_name = Log.truncations_name;

        /// The version of `stream`'s newest record, or `no_version` for a
        /// stream with none. A stream truncated past all its records stands
        /// at the version before its truncation point.
        pub fn streamVersion(self: *Self, io: Io, stream: Stream) RefreshError!StreamVersion {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            return self.streamHead(guard.value(), io, stream.bytes);
        }

        pub const HeldStream = struct {
            /// Its id is owned by the `StreamList` it came in.
            stream: Stream,
            first: StreamVersion,
            newest: StreamVersion,
        };

        /// Only the streams facade hands out access to this state.
        pub const StreamList = struct {
            items: []const HeldStream,
            arena: std.heap.ArenaAllocator,

            pub fn deinit(list: *StreamList) void {
                list.arena.deinit();
                list.* = undefined;
            }
        };

        /// What `listStreams` has found of each stream so far, by id. The ids
        /// are the list's.
        const Spans = struct {
            gpa: Allocator,
            ids: Allocator,
            map: std.array_hash_map.String(Kept) = .empty,

            const Kept = struct { first: StreamVersion, newest: StreamVersion };

            /// Stream `id` holds records from version `first` to `newest`.
            fn add(spans: *Spans, id: []const u8, first: StreamVersion, newest: StreamVersion) Allocator.Error!void {
                if (spans.map.getPtr(id)) |span| {
                    span.* = .{ .first = values.lesser(span.first, first), .newest = values.greater(span.newest, newest) };
                    return;
                }
                try spans.map.put(spans.gpa, try spans.ids.dupe(u8, id), .{ .first = first, .newest = newest });
            }

            /// What a sealed segment holds, by its index.
            fn addIndex(spans: *Spans, index: streams.Index) Allocator.Error!void {
                var it = index.iterator();
                while (it.next()) |section| try spans.add(section.id, section.at(0).version, section.last().version);
            }

            /// Stream `id` is read from version `point` on, whatever it holds,
            /// and stands no lower than just before it.
            fn raise(spans: *Spans, id: []const u8, point: StreamVersion) Allocator.Error!void {
                if (point == no_version) return; // from the very first on: nothing is left out
                const below_point = point.predecessor() catch aegis.assert.never("only the place before the first has none before it");
                if (spans.map.getPtr(id)) |span| {
                    span.* = .{ .first = values.greater(span.first, point), .newest = values.greater(span.newest, below_point) };
                    return;
                }
                if (below_point == no_version) return;
                try spans.map.put(spans.gpa, try spans.ids.dupe(u8, id), .{ .first = point, .newest = below_point });
            }
        };

        /// Lists into `list`, which stays where it is until its `deinit`: the
        /// ids are its arena's.
        pub fn listStreams(self: *Self, gpa: Allocator, io: Io, list: *StreamList) RefreshError!void {
            list.* = .{ .items = &.{}, .arena = .init(gpa) };
            errdefer list.deinit();
            const a = list.arena.allocator();
            var spans: Spans = .{ .gpa = gpa, .ids = a };
            defer spans.map.deinit(gpa);
            var passes: usize = 0;
            while (!try self.spansOf(io, &spans, passes == unlocked_passes)) : (passes += 1) {
                spans.map.clearRetainingCapacity();
                _ = list.arena.reset(.retain_capacity);
            }
            const items = try a.alloc(HeldStream, spans.map.count());
            for (items, spans.map.keys(), spans.map.values()) |*item, id, span| {
                item.* = .{ .stream = Stream.of(id) catch return error.CorruptRecord, .first = span.first, .newest = span.newest };
            }
            std.sort.pdq(HeldStream, items, {}, struct {
                fn before(_: void, x: HeldStream, y: HeldStream) bool {
                    return std.mem.order(u8, x.stream.bytes, y.stream.bytes) == .lt;
                }
            }.before);
            list.items = items;
        }

        /// Find in `spans`, which is empty, the streams the journal holds now:
        /// from the book and the points under the lock, and from the sealed
        /// segments' indexes without it, so that appends go on, or under it
        /// too where `locked`. The lock is taken again only for an index that
        /// has to be built. False when the records were moved meanwhile: what
        /// was read may be of other ones.
        fn spansOf(self: *Self, io: Io, spans: *Spans, locked: bool) RefreshError!bool {
            var scratch: std.heap.ArenaAllocator = .init(self.gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            const Point = struct { id: []const u8, before: StreamVersion };
            var points: std.ArrayList(Point) = .empty;
            var sealed: []const Log.Segment = &.{};
            var dir: Io.Dir = undefined;
            var moves: u64 = 0;
            {
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                const s = guard.value();
                try self.freshStreams(s, io);
                // The newest segment's are in the book.
                for (s.streams.placed.items) |p| try spans.add(p.id, p.entry.version, p.entry.version);
                var each = s.streams.truncations.iterator();
                while (each.next()) |point| try points.append(a, .{ .id = try a.dupe(u8, point.key_ptr.*), .before = point.value_ptr.* });
                const segments = s.log.segments.items;
                sealed = try a.dupe(Log.Segment, segments[0..segments.len -| 1]);
                dir = s.log.dir.borrow().*;
                moves = s.moves;
                if (locked) for (sealed) |segment| {
                    const index = try self.streamIndex(s, io, segment) orelse continue;
                    defer index.deinit(self.gpa);
                    try spans.addIndex(index);
                };
            }
            if (!locked) {
                for (sealed) |segment| {
                    const index = try self.streamIndexBeside(dir, io, segment) orelse built: {
                        var guard = try self.state.acquire(io);
                        defer guard.deinit(io);
                        if (guard.value().moves != moves) return false;
                        break :built try self.streamIndex(guard.value(), io, segment) orelse continue;
                    };
                    defer index.deinit(self.gpa);
                    try spans.addIndex(index);
                }
                var guard = try self.state.acquire(io);
                defer guard.deinit(io);
                if (guard.value().moves != moves) return false;
            }
            // Last: a point is over whatever records are left below it.
            for (points.items) |point| try spans.raise(point.id, point.before);
            return true;
        }

        /// Make `stream`'s records below version `before` unreadable now:
        /// `readStream` starts at `before`, and one asked to start below it
        /// is `error.StreamCompacted`. The next `compact` removes their
        /// events from the files. A point past the stream's newest record is
        /// the one just past it, and one at or below the stream's current one
        /// changes nothing. Durable when it returns.
        pub fn truncateStreamBefore(self: *Self, io: Io, stream: Stream, before: StreamVersion) TruncateStreamError!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            if (self.config.access == .read) return error.ReadOnly;
            if (s.log.write_failed) return error.PersistenceFailed;
            const now = s.streams.truncation(stream.bytes);
            if (!(now.compare(before) == .lt)) return;
            // The head stays where it is: truncating removes records, not the
            // stream's place. A point further on would move it, since a stream
            // stands no lower than just before its point.
            const head = try self.streamHead(s, io, stream.bytes);
            if (head == no_version) return;
            const past = head.successor() catch before;
            const point = if (past.compare(before) == .lt) past else before;
            if (now.compare(point) != .lt) return;
            try s.streams.setTruncation(stream.bytes, point);
            self.writeTruncation(s, io, stream.bytes, point) catch |err| {
                s.streams.restoreTruncation(stream.bytes, now);
                return err;
            };
            s.streams.heads.put(stream.bytes, .{ .version = head });
        }

        /// A record of a stream, `seq` and `version` naming it, and the
        /// segment and offset it was found at.
        const StreamPlace = struct { segment: Seq, offset: Bytes, seq: Seq, version: StreamVersion };

        /// A record's line, the journal's allocator's, and its envelope.
        const HeldLine = struct { bytes: []u8, header: Header };

        /// The line at `place`, or null when it is not that of the record of
        /// stream `id` the place names.
        fn lineAt(self: *Self, s: *State, io: Io, id: []const u8, place: StreamPlace) RefreshError!?HeldLine {
            const bytes = try s.log.lineOf(io, place.segment, place.offset) orelse return null;
            errdefer self.gpa.free(bytes);
            // Part of a line, or a damaged one, has no header: which of
            // the two is told by looking the record up again.
            const parsed: ?Header = parseHeader(self.gpa, bytes) catch |err| switch (err) {
                error.CorruptRecord, error.ChecksumMismatch => null,
                error.OutOfMemory => |e| return e,
            };
            if (parsed) |header| if (header.in_stream) |in| {
                if (header.seq == place.seq and in.version == place.version and
                    std.mem.eql(u8, bytes[in.id.from..in.id.to], id)) return .{ .bytes = bytes, .header = header };
            };
            self.gpa.free(bytes);
            return null;
        }

        /// The records of one stream, oldest first, from a version on.
        pub const StreamRead = struct {
            journal: *Self,
            decoder: Decoder,
            /// Where each record to read is, chosen when the read began, and
            /// looked up again when the journal has moved them.
            places: std.ArrayList(StreamPlace),
            next_place: usize,
            /// Holds the record `next` last returned, and nothing else.
            arena: std.heap.ArenaAllocator,
            /// The stream, copied.
            id: [streams.max_id_bytes]u8 = undefined,
            id_len: u8 = 0,

            pub fn deinit(walk: *StreamRead) void {
                walk.places.deinit(walk.journal.gpa);
                walk.arena.deinit();
                walk.* = undefined;
            }

            /// The next record, or null when the records the stream held
            /// when the read began are done. A record the journal no longer
            /// holds (dropped, compacted, truncated since) is stepped over;
            /// one it holds elsewhere now is found there. The read moves past
            /// a record once it is handed on, so a call after one that failed
            /// reads the same record.
            pub fn next(walk: *StreamRead, io: Io) StreamReadError!?Record {
                const self = walk.journal;
                while (walk.next_place < walk.places.items.len) {
                    const line: HeldLine = line: {
                        var guard = try self.state.acquire(io);
                        defer guard.deinit(io);
                        const s = guard.value();
                        const place = walk.places.items[walk.next_place];
                        if (place.version.compare(s.streams.truncation(walk.streamId())) == .lt) {
                            walk.next_place += 1;
                            continue;
                        }
                        if (try self.lineAt(s, io, walk.streamId(), place)) |found| break :line found;
                        // The files have changed since the place was found.
                        try walk.findAgain(s, io);
                        if (walk.places.items.len == 0) return null;
                        // Found just now, under the same lock: a place whose
                        // line is not the record's is damage.
                        break :line try self.lineAt(s, io, walk.streamId(), walk.places.items[0]) orelse return error.CorruptRecord;
                    };
                    defer self.gpa.free(line.bytes);
                    if (line.header.removed) {
                        walk.next_place += 1;
                        continue;
                    }
                    _ = walk.arena.reset(.retain_capacity);
                    const stored = try walk.arena.allocator().dupe(u8, line.bytes);
                    const record = try recordFrom(walk.decoder, walk.arena.allocator(), line.header, stored);
                    walk.next_place += 1;
                    return record;
                }
                return null;
            }

            /// The places left to read, looked up again in the segments as
            /// they are: a record that is gone leaves the read, and one
            /// appended since it began does not join it.
            fn findAgain(walk: *StreamRead, s: *State, io: Io) RefreshError!void {
                const self = walk.journal;
                const left = walk.places.items[walk.next_place..];
                var found: std.ArrayList(StreamPlace) = .empty;
                errdefer found.deinit(self.gpa);
                try self.placesOf(s, io, walk.streamId(), left[0].version, left[0].seq, &found);
                var kept: usize = 0;
                var i: usize = 0;
                for (found.items) |place| {
                    while (i < left.len and values.below(left[i].seq, place.seq)) i += 1;
                    if (i == left.len) break;
                    if (left[i].seq != place.seq or left[i].version != place.version) continue;
                    found.items[kept] = place;
                    kept += 1;
                }
                found.shrinkRetainingCapacity(kept);
                walk.places.deinit(self.gpa);
                walk.places = found;
                walk.next_place = 0;
            }

            fn streamId(walk: *const StreamRead) []const u8 {
                return walk.id[0..walk.id_len];
            }
        };

        /// Read `stream` from version `from` on, into `walk`, which is the
        /// caller's to `deinit`. `no_version` reads from its oldest readable
        /// record. A `from` below the stream's truncation point, or below
        /// the records compaction and dropped segments have left, is
        /// `error.StreamCompacted`. The read takes the records the stream
        /// holds now; one appended after it is not among them.
        pub fn readStream(self: *Self, io: Io, stream: Stream, from: StreamVersion, walk: *StreamRead) StreamReadError!void {
            walk.* = .{
                .journal = self,
                .decoder = self.captureDecoder(),
                .places = .empty,
                .next_place = 0,
                .arena = .init(self.gpa),
            };
            errdefer walk.deinit();
            @memcpy(walk.id[0..stream.bytes.len], stream.bytes);
            walk.id_len = @intCast(stream.bytes.len);

            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            const s = guard.value();
            try self.freshPoints(s, io);
            const floor = s.streams.truncation(stream.bytes);
            if (from != no_version and (from.compare(floor) == .lt)) return error.StreamCompacted;
            const start = if ((from.compare(floor) == .lt)) floor else from;

            try self.placesOf(s, io, stream.bytes, start, values.beginning, &walk.places);
            // What compaction or a dropped segment took is below the first
            // record found; a `from` there is not readable.
            if (from != no_version and walk.places.items.len > 0 and (from.compare(walk.places.items[0].version) == .lt))
                return error.StreamCompacted;
        }

        /// Where the records of stream `id` from version `start` on are,
        /// oldest first, added to `places`. A segment whose records are all
        /// before `from` is not looked in.
        fn placesOf(self: *Self, s: *State, io: Io, id: []const u8, start: StreamVersion, from: Seq, places: *std.ArrayList(StreamPlace)) RefreshError!void {
            try self.freshStreams(s, io);
            const segments = s.log.segments.items;
            for (0..segments.len) |at| {
                if (values.below(segments[at].last_seq, from)) continue;
                try self.placesIn(s, io, at, id, start, places);
            }
        }

        /// `placesOf` for the segment at `at` alone, once the book is fresh.
        fn placesIn(self: *Self, s: *State, io: Io, at: usize, id: []const u8, start: StreamVersion, places: *std.ArrayList(StreamPlace)) RefreshError!void {
            const segments = s.log.segments.items;
            if (at + 1 == segments.len) {
                for (s.streams.placed.items) |p| {
                    if (!std.mem.eql(u8, p.id, id) or p.entry.version.compare(start) == .lt) continue;
                    try places.append(self.gpa, .{ .segment = s.streams.active_base, .offset = p.entry.offset, .seq = p.entry.seq, .version = p.entry.version });
                }
                return;
            }
            const segment = segments[at];
            const asked: field_index.read.Asked = .exactKey(id);
            if (!mayHoldStream(s, segment, &asked)) return;
            const index = try self.streamIndex(s, io, segment) orelse return;
            defer index.deinit(self.gpa);
            const section = index.find(id) orelse return;
            for (0..section.len()) |i| {
                const entry = section.at(i);
                if (entry.version.compare(start) == .lt) continue;
                try places.append(self.gpa, .{ .segment = segment.base_seq, .offset = entry.offset, .seq = entry.seq, .version = entry.version });
            }
        }

        /// The records of one stream, newest first, from a version back.
        pub const StreamReadBack = struct {
            journal: *Self,
            decoder: Decoder,
            /// Where the stream's records of one segment left to read are,
            /// oldest first. Empty between two segments, and when the journal
            /// has moved them.
            places: std.ArrayList(StreamPlace) = .empty,
            /// Only a record before both is left to read: the last one read,
            /// or where the read began.
            version: ?StreamVersion,
            seq: Seq,
            /// Holds the record `next` last returned, and nothing else.
            arena: std.heap.ArenaAllocator,
            /// The stream, copied.
            id: [streams.max_id_bytes]u8 = undefined,
            id_len: u8,

            pub fn deinit(walk: *StreamReadBack) void {
                walk.places.deinit(walk.journal.gpa);
                walk.arena.deinit();
                walk.* = undefined;
            }

            /// The record before the last one returned, or null at the
            /// stream's truncation point, or where what is before has been
            /// dropped. As in a read forwards, one the journal has moved is
            /// found where it is now, and a call after one that failed reads
            /// the same record.
            pub fn next(walk: *StreamReadBack, io: Io) RefreshError!?Record {
                const self = walk.journal;
                while (true) {
                    const line: HeldLine = line: {
                        var guard = try self.state.acquire(io);
                        defer guard.deinit(io);
                        const s = guard.value();
                        var looked = false;
                        while (true) {
                            if (walk.places.items.len == 0) {
                                if (!try walk.lookBack(s, io)) return null;
                                looked = true;
                            }
                            const place = walk.places.items[walk.places.items.len - 1];
                            // Truncated since: so is every one before it.
                            if (place.version.compare(s.streams.truncation(walk.streamId())) == .lt) return null;
                            if (try self.lineAt(s, io, walk.streamId(), place)) |found| break :line found;
                            // Found just now, under the same lock: a place
                            // whose line is not the record's is damage.
                            if (looked) return error.CorruptRecord;
                            walk.places.clearRetainingCapacity();
                        }
                    };
                    defer self.gpa.free(line.bytes);
                    if (!line.header.removed) {
                        _ = walk.arena.reset(.retain_capacity);
                        const stored = try walk.arena.allocator().dupe(u8, line.bytes);
                        const record = try recordFrom(walk.decoder, walk.arena.allocator(), line.header, stored);
                        walk.passed();
                        return record;
                    }
                    walk.passed();
                }
            }

            fn passed(walk: *StreamReadBack) void {
                const place = walk.places.pop() orelse aegis.assert.never("the record read is the last of the places left");
                walk.version = place.version;
                walk.seq = place.seq;
            }

            /// The places of the newest segment with a record of the stream
            /// left to read. False when there is none.
            fn lookBack(walk: *StreamReadBack, s: *State, io: Io) RefreshError!bool {
                const self = walk.journal;
                try self.freshStreams(s, io);
                const floor = s.streams.truncation(walk.streamId());
                if (walk.version) |version| if (version.compare(floor) != .gt) return false;
                var at = s.log.segments.items.len;
                while (at > 0) {
                    at -= 1;
                    if (!values.below(s.log.segments.items[at].base_seq, walk.seq)) continue;
                    errdefer walk.places.clearRetainingCapacity();
                    try self.placesIn(s, io, at, walk.streamId(), floor, &walk.places);
                    var left = walk.places.items.len;
                    while (left > 0 and !walk.isLeft(walk.places.items[left - 1])) left -= 1;
                    walk.places.shrinkRetainingCapacity(left);
                    if (left != 0) return true;
                }
                return false;
            }

            fn isLeft(walk: *const StreamReadBack, place: StreamPlace) bool {
                if (!values.below(place.seq, walk.seq)) return false;
                const version = walk.version orelse return true;
                return place.version.compare(version) == .lt;
            }

            fn streamId(walk: *const StreamReadBack) []const u8 {
                return walk.id[0..walk.id_len];
            }
        };

        /// Read `stream` from the version before `before` back, or from its
        /// newest now, into `walk`, which is the caller's to `deinit`.
        pub fn readStreamBack(self: *Self, io: Io, stream: Stream, before: ?StreamVersion, walk: *StreamReadBack) Io.Cancelable!void {
            var guard = try self.state.acquire(io);
            defer guard.deinit(io);
            walk.* = .{
                .journal = self,
                .decoder = self.captureDecoder(),
                .version = before,
                // One appended from here on is not among them.
                .seq = values.following(guard.value().seq),
                .arena = .init(self.gpa),
                .id_len = @intCast(stream.bytes.len),
            };
            @memcpy(walk.id[0..stream.bytes.len], stream.bytes);
        }

        /// The newest version of stream `id`: the active segment's, else the
        /// heads', else the newest sealed segment's whose index holds it,
        /// and never below its truncation point's predecessor.
        fn streamHead(self: *Self, s: *State, io: Io, id: []const u8) ReadError!StreamVersion {
            try self.freshStreams(s, io);
            const book = &s.streams;
            const found = found: {
                if (book.activeVersion(id)) |v| break :found v;
                if (book.heads.get(id)) |head| break :found head.version;
                const segments = s.log.segments.items;
                const asked: field_index.read.Asked = .exactKey(id);
                var v = no_version;
                if (segments.len > 1) {
                    var i = segments.len - 1;
                    while (i > 0) {
                        i -= 1;
                        const segment = segments[i];
                        if (!mayHoldStream(s, segment, &asked)) continue;
                        const index = try self.streamIndex(s, io, segment) orelse continue;
                        defer index.deinit(self.gpa);
                        if (index.find(id)) |section| {
                            v = section.last().version;
                            break;
                        }
                    }
                }
                book.heads.put(id, .{ .version = v });
                break :found v;
            };
            // A stream truncated before `floor` stands at least just below
            // it; one never truncated has no floor, and no version before it.
            const below_floor = book.truncation(id).predecessor() catch return found;
            return if (found.compare(below_floor) == .lt) below_floor else found;
        }

        /// The stream an append of `count` records goes into and the versions
        /// they take there: those after `head`, up to `last`.
        const Run = struct { id: []const u8, head: StreamVersion, last: StreamVersion };

        /// Where in its stream an append of `count` records goes, null for one
        /// into none, once `newest`, the newest record staged or written, is
        /// what `options.expect` says and then the stream is what its own says.
        /// Called after everything that says the journal cannot be appended to
        /// at all, and before anything of the append is written.
        fn placeAppend(self: *Self, s: *State, io: Io, newest: Seq, options: AppendAllOptions, count: usize) AppendError!?Run {
            if (options.expect) |expected| if (newest != expected) {
                if (options.diagnostics) |met| {
                    const version = if (options.stream) |in| try self.streamHead(s, io, in.id.bytes) else no_version;
                    met.* = .{ .newest = newest, .version = version };
                }
                return error.WrongExpectedSeq;
            };
            const in = options.stream orelse return null;
            const head = try self.streamHead(s, io, in.id.bytes);
            const holds = switch (in.expect) {
                .any => true,
                .no_stream => head == no_version,
                .exists => head != no_version,
                .exact => |version| head == version,
            };
            if (!holds) {
                if (options.diagnostics) |met| met.* = .{ .newest = newest, .version = head };
                return error.WrongExpectedVersion;
            }
            const last = head.advance(.fromRaw(count)) catch return error.StreamVersionExhausted;
            if (last.compare(streams.last_version) == .gt) return error.StreamVersionExhausted;
            return .{ .id = in.id.bytes, .head = head, .last = last };
        }

        /// The field indexes from the log: the active segment's, which hold
        /// its records only if it holds none yet.
        fn startIndexes(s: *State) void {
            const ix = &s.indexes;
            const segments = s.log.segments.items;
            const base = if (segments.len == 0) values.beginning else segments[segments.len - 1].base_seq;
            for (&ix.pendings) |*p| p.clear(base);
            ix.base = base;
            ix.stale = segments.len != 0 and !segments[segments.len - 1].count().eql(values.no_records);
        }

        /// What records about to be staged need of the field indexes: per
        /// index, how many have a key, and their keys not yet interned (a key
        /// twice in a batch counted twice).
        const Room = struct {
            records: [declared.count]usize = @splat(0),
            new_keys: [declared.count]field_index.build.NewKeys = @splat(.{}),

            fn add(room: *Room, s: *const State, keys: *const declared.Keys) void {
                inline for (0..declared.count) |i| if (keys.has[i]) {
                    room.records[i] += 1;
                    if (declared.kind(i) == .exact and s.indexes.pendings[i].isNew(keys.bytes[i])) {
                        room.new_keys[i].count += 1;
                        room.new_keys[i].bytes += keys.bytes[i].len;
                    }
                };
            }
        };

        /// The field indexes grown, through their budget, to hold the records
        /// `room` describes before they are staged, so that noting them
        /// allocates nothing: past the indexes' memory the next record starts
        /// a segment, sealing this one early. What memory refuses is left to
        /// the noting, which leaves the indexes stale.
        fn roomForKeys(s: *State, room: *const Room) void {
            const ix = &s.indexes;
            if (declared.count == 0 or ix.stale) return;
            const fits = fits: inline for (&ix.pendings, 0..) |*p, i| {
                const grown = switch (declared.kind(i)) {
                    .exact => p.reserveExact(&ix.budget, room.records[i], room.new_keys[i]),
                    .ordered => p.reserveOrdered(&ix.budget, room.records[i]),
                };
                grown catch |err| switch (err) {
                    error.IndexMemory => break :fits false,
                    // The noting meets it again, and leaves the indexes stale.
                    error.OutOfMemory => break :fits true,
                };
            } else true;
            if (fits) return;
            if (!s.log.rotate_requested) ix.sealed_early +|= 1;
            s.log.requestRotation();
        }

        /// Note a record just staged in the field indexes: a segment the log
        /// has just sealed gets its index files first. Never fails: what
        /// cannot be noted leaves the active segment's indexes stale.
        fn noteKeys(self: *Self, s: *State, io: Io, keys: *const declared.Keys, seq: Seq, line_len: usize) void {
            if (declared.count == 0) return;
            const ix = &s.indexes;
            const segments = s.log.segments.items;
            if (segments.len == 0) {
                ix.stale = true;
                return;
            }
            const active = segments[segments.len - 1];
            if (active.base_seq != ix.base) {
                self.sealIndexes(s, io, active.base_seq);
                // A segment this record did not start (one a cut left active)
                // holds records the indexes never noted.
                if (active.base_seq != seq) ix.stale = true;
            }
            if (ix.stale) return;
            const offset = active.bytes.sub(.fromRaw(line_len + 1)) catch {
                ix.stale = true;
                return;
            };
            inline for (0..declared.count) |i| if (keys.has[i]) {
                const p = &ix.pendings[i];
                switch (declared.kind(i)) {
                    .exact => p.addExact(&ix.budget, keys.bytes[i], seq, offset) catch {
                        ix.stale = true;
                        return;
                    },
                    .ordered => p.addOrdered(&ix.budget, keys.words[i], seq, offset) catch {
                        ix.stale = true;
                        return;
                    },
                }
            };
        }

        /// The segment the field indexes describe has been sealed: write its
        /// index files, when they hold all its records, and start on the
        /// segment `base`.
        fn sealIndexes(self: *Self, s: *State, io: Io, base: Seq) void {
            const ix = &s.indexes;
            if (!ix.stale and self.config.access == .write) for (s.log.segments.items) |segment| {
                if (segment.base_seq != ix.base) continue;
                inline for (0..declared.count) |i| self.writeFieldIndex(s, io, segment, i) catch |err| {
                    // A cache: a read finds none, and reads the segment.
                    std.log.debug("optional field index maintenance: {t}", .{err});
                };
            };
            for (&ix.pendings) |*p| p.clear(base);
            ix.base = base;
            ix.stale = false;
        }

        fn writeFieldIndex(self: *Self, s: *State, io: Io, segment: Log.Segment, comptime i: usize) (Allocator.Error || field_index.format.TooLarge || Log.WriteFileError)!void {
            const of: field_index.format.Of = .{
                .base_seq = segment.base_seq,
                .segment_bytes = segment.bytes,
                .name = declared.names[i],
                .version = declared.version(i),
                .kind = declared.kind(i),
            };
            try s.indexes.pendings[i].encode(self.gpa, of, &s.indexes.buf);
            const name: field_index.build.FileName = .of(segment.base_seq, declared.names[i]);
            try s.log.writeCache(io, name.slice(), s.indexes.buf.items);
        }

        /// Note a record just staged: a stream's record joins the active
        /// segment's, and a segment the log has just sealed gets its stream
        /// index. Never fails: what cannot be noted leaves the book stale,
        /// and the next lookup reads the active segment again. A segment
        /// sealed while the book is stale gets none, and the first lookup
        /// that needs it builds it: a journal nobody asks for a stream
        /// spends nothing on them.
        fn noteStaged(self: *Self, s: *State, io: Io, place: ?StreamAt, seq: Seq, line_len: usize) void {
            const book = &s.streams;
            const segments = s.log.segments.items;
            if (segments.len == 0) {
                book.stale = true;
                return;
            }
            const active = segments[segments.len - 1];
            if (active.base_seq != book.active_base) {
                if (!book.stale) self.sealStreams(s, io) else if (active.base_seq == seq) {
                    // The first record of a segment: the book is of this one
                    // whole from here on. The one before it was not listed,
                    // so a head from an older one may not be the newest.
                    book.heads.clear();
                    book.resetActive(active.base_seq);
                }
            }
            if (book.stale) return;
            const in = place orelse return;
            const offset = active.bytes.sub(.fromRaw(line_len + 1)) catch {
                book.stale = true;
                return;
            };
            book.place(in.id, .{ .version = in.version, .seq = seq, .offset = offset }) catch {
                book.stale = true;
            };
        }

        /// The active segment the book describes has been sealed: write its
        /// stream index, keep its heads, and start on the new one.
        fn sealStreams(self: *Self, s: *State, io: Io) void {
            const book = &s.streams;
            for (book.placed.items) |p| book.heads.put(p.id, .{ .version = p.entry.version });
            if (self.config.access == .write) for (s.log.segments.items) |segment| {
                if (segment.base_seq != book.active_base) continue;
                self.writeStreamIndex(s, io, segment, book.placed.items) catch |err| {
                    // A cache: a lookup that finds none builds it.
                    std.log.debug("optional stream index maintenance: {t}", .{err});
                };
            };
            const segments = s.log.segments.items;
            book.resetActive(segments[segments.len - 1].base_seq);
        }

        /// Leave the newest segment's stream index beside it, for the next
        /// open to take (`takeStreams`): once the segment is closed, and only
        /// when every byte of it is durable, or what a power cut leaves of it
        /// could grow to the same length with other records. Nothing is
        /// written where the book does not describe the segment, as of one
        /// found with records in it that no lookup has asked about, nor over
        /// one that says the same.
        fn fileStreams(self: *Self, s: *State, io: Io) void {
            const book = &s.streams;
            if (self.config.access == .read or book.stale or s.log.write_failed or s.log.active == null) return;
            const segments = s.log.segments.items;
            const active = segments[segments.len - 1];
            if (active.base_seq != book.active_base or active.count().eql(values.no_records) or !s.log.isWholeDurable()) return;
            if (book.filed) |bytes| if (bytes == active.bytes) return;
            self.writeStreamIndex(s, io, active, book.placed.items) catch |err| {
                // A cache: the next open that needs it reads the segment.
                std.log.debug("optional stream index maintenance: {t}", .{err});
                return;
            };
            book.filed = active.bytes;
        }

        fn writeStreamIndex(self: *Self, s: *State, io: Io, segment: Log.Segment, placed: []const streams.Placed) (Allocator.Error || field_index.format.TooLarge || Log.WriteFileError)!void {
            const buf = &s.streams.buf;
            try streams.encode(self.gpa, segment.base_seq, segment.bytes, placed, buf);
            const name = Log.segmentName(Log.stream_index_extension, segment.base_seq);
            try s.log.writeCache(io, &name, buf.items);
        }

        /// Segment `segment`'s stream index, read whole and owned by the
        /// caller (`deinit`): the one beside it when it describes the
        /// segment's bytes, else one built from the segment (and written
        /// beside it, when the journal writes). Null for a segment holding
        /// no stream's record.
        fn streamIndex(self: *Self, s: *State, io: Io, segment: Log.Segment) ReadError!?streams.Index {
            if (try self.streamIndexBeside(s.log.dir.borrow().*, io, segment)) |index| return self.keepStreamFilter(s, segment, index);
            const of: streams.Index.Of = .{ .base_seq = segment.base_seq, .bytes = segment.bytes };
            const name = Log.segmentName(Log.stream_index_extension, segment.base_seq);

            // Built from the segment: each line's place in its stream.
            var ids: std.heap.ArenaAllocator = .init(self.gpa);
            defer ids.deinit();
            var placed: std.ArrayList(streams.Placed) = .empty;
            defer placed.deinit(self.gpa);
            var scan = try s.log.scanIdle();
            defer scan.deinit(io);
            if (try s.log.scanAtInto(io, &scan, segment.base_seq, values.no_bytes)) {
                while (try scan.next(io)) |line| {
                    if (scan.bases[scan.at] != segment.base_seq) break;
                    const header = try line.parse(self.gpa, parseHeader);
                    const in = header.in_stream orelse continue;
                    const bytes = line.readForParse();
                    try placed.append(self.gpa, .{
                        .id = try ids.allocator().dupe(u8, bytes[in.id.from..in.id.to]),
                        .entry = .{ .version = in.version, .seq = header.seq, .offset = scan.line_start },
                    });
                }
            }
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.gpa);
            streams.encode(self.gpa, segment.base_seq, segment.bytes, placed.items, &out) catch |err| switch (err) {
                // The lookup needs the index whole in memory, and there is
                // none that large.
                error.IndexTooLarge, error.OutOfMemory => return error.OutOfMemory,
            };
            const bytes = try out.toOwnedSlice(self.gpa);
            // A segment that gives a stream's versions out of order is not
            // one this journal wrote: no index of it would be read.
            const index = streams.Index.parse(.init(bytes), of) catch {
                self.gpa.free(bytes);
                return error.CorruptRecord;
            };
            if (self.config.access == .write) s.log.writeCache(io, &name, bytes) catch |err| {
                std.log.debug("optional stream index maintenance: {t}", .{err});
            };
            return self.keepStreamFilter(s, segment, index);
        }

        /// The stream index beside `segment` in `dir`, the journal's, owned by
        /// the caller, when there is one that describes its bytes. Without the
        /// lock too, by a caller that asks after whether the records moved.
        fn streamIndexBeside(self: *Self, dir: Io.Dir, io: Io, segment: Log.Segment) (Allocator.Error || Io.Cancelable)!?streams.Index {
            const name = Log.segmentName(Log.stream_index_extension, segment.base_seq);
            // An index is never longer than its segment and a header: each
            // record it places took more bytes in the segment than its
            // entry does. A longer file is not its index.
            const limit = segment.bytes.add(.fromRaw(4096)) catch values.furthest;
            const bytes = aegis.own.readFile(io, dir, &name, self.gpa, limit) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => return null,
            };
            return streams.Index.parse(.init(bytes), .{ .base_seq = segment.base_seq, .bytes = segment.bytes }) catch {
                self.gpa.free(bytes);
                return null;
            };
        }

        /// `index`, just read or built, handed on once its filter is kept for
        /// the lookups after this one. Null, and the index given back, when
        /// the segment holds no stream's record: its filter admits none.
        fn keepStreamFilter(self: *Self, s: *State, segment: Log.Segment, index: streams.Index) Allocator.Error!?streams.Index {
            errdefer index.deinit(self.gpa);
            try s.indexes.summaries.put(self.gpa, streamSummary(segment), index.index);
            if (index.streams != 0) return index;
            index.deinit(self.gpa);
            return null;
        }

        /// Whether sealed segment `segment` may hold a record of the stream
        /// `asked` for, by its stream index's filter in memory: false is
        /// certain. One whose filter is not held may, and is read.
        fn mayHoldStream(s: *State, segment: Log.Segment, asked: *const field_index.read.Asked) bool {
            const found = s.indexes.summaries.get(streamSummary(segment)) orelse return true;
            return switch (found) {
                .summary => |summary| asked.admits(summary),
                .stale => true,
            };
        }

        /// What the summaries know `segment`'s stream index by: a number no
        /// declared index has, since those count from zero.
        fn streamSummary(segment: Log.Segment) field_index.read.Summaries.Of {
            return .{ .base_seq = segment.base_seq.raw(), .segment_bytes = segment.bytes.raw(), .index = std.math.maxInt(u32) };
        }

        /// The book of a log just read: no head kept, since what the segments
        /// hold may have changed, and the active segment's streams read when
        /// something first asks for one (`freshStreams`).
        fn forgetStreams(s: *State) void {
            const book = &s.streams;
            book.heads.clear();
            book.stale = true;
            const segments = s.log.segments.items;
            if (segments.len == 0) return book.resetActive(values.beginning);
            const active = segments[segments.len - 1];
            // One with no records has none to read.
            if (active.count().eql(values.no_records)) book.resetActive(active.base_seq);
        }

        /// Read the active segment's records in streams again, if the book
        /// may not describe them, and the truncation points. Damage in that
        /// segment is met here.
        fn freshStreams(self: *Self, s: *State, io: Io) ReadError!void {
            try self.freshPoints(s, io);
            if (!s.streams.stale) return;
            try self.rescanStreams(s, io);
        }

        /// Read the truncation points where a refresh that read the segments
        /// did not get to them.
        fn freshPoints(self: *Self, s: *State, io: Io) ReadError!void {
            if (s.streams.points_unread) try self.loadTruncations(s, io);
        }

        /// The book from the files: the active segment's streams, from the
        /// stream index a close left where it is as it was closed, and else
        /// from its records. No head is kept, since what the segments hold
        /// may have changed.
        fn rescanStreams(self: *Self, s: *State, io: Io) ReadError!void {
            const book = &s.streams;
            forgetStreams(s);
            if (!book.stale) return;
            const segments = s.log.segments.items;
            const active = segments[segments.len - 1];
            if (s.log.isAsClosed()) if (try self.streamIndexBeside(s.log.dir.borrow().*, io, active)) |index| {
                defer index.deinit(self.gpa);
                return book.take(active.base_seq, active.bytes, index);
            };
            book.resetActive(active.base_seq);
            errdefer book.stale = true;
            var scan = try s.log.scanIdle();
            defer scan.deinit(io);
            if (!try s.log.scanAtInto(io, &scan, active.base_seq, values.no_bytes)) return;
            while (try scan.next(io)) |line| {
                const header = try line.parse(self.gpa, parseHeader);
                // A reader's file may have grown past what it has taken in.
                if (header.seq.compare(active.last_seq) == .gt) break;
                const in = header.in_stream orelse continue;
                const bytes = line.readForParse();
                try book.place(bytes[in.id.from..in.id.to], .{ .version = in.version, .seq = header.seq, .offset = scan.line_start });
            }
        }

        /// Which records a cut at a sequence number removes: every one at or
        /// before it (`compact`), or those of the segments wholly at or
        /// before it (`dropSegmentsBefore`).
        const Cut = enum { every_record, whole_segments };

        /// Raise the truncation point of each stream with records a cut at
        /// `cut` removes past the newest of them, and write the points
        /// before the cut is made: a stream whose records are all gone keeps
        /// its version, and a read below what is left is
        /// `error.StreamCompacted` rather than a gap.
        fn raiseFloors(self: *Self, s: *State, io: Io, cut: Seq, which: Cut) (RefreshError || Log.WriteFileError)!void {
            if (self.config.access == .read) return;
            try self.freshStreams(s, io);
            var ids: std.heap.ArenaAllocator = .init(self.gpa);
            defer ids.deinit();
            var newest: std.StringHashMapUnmanaged(StreamVersion) = .empty;
            defer newest.deinit(self.gpa);
            const segments = s.log.segments.items;
            if (segments.len == 0) return;
            for (segments[0 .. segments.len - 1]) |segment| {
                if (segment.base_seq.compare(cut) == .gt) break;
                if (which == .whole_segments and segment.last_seq.compare(cut) == .gt) break;
                const index = try self.streamIndex(s, io, segment) orelse continue;
                defer index.deinit(self.gpa);
                var it = index.iterator();
                while (it.next()) |section| {
                    var top = no_version;
                    for (0..section.len()) |i| {
                        const entry = section.at(i);
                        if (entry.seq.compare(cut) != .gt) top = entry.version;
                    }
                    if (top != no_version) try keepNewest(self.gpa, &ids, &newest, section.id, top);
                }
            }
            if (which == .every_record) for (s.streams.placed.items) |p| {
                if (p.entry.seq.compare(cut) != .gt) try keepNewest(self.gpa, &ids, &newest, p.id, p.entry.version);
            };
            // Each point moved, and what it was: the points in memory are the
            // file's, so all of them go back when the file cannot be written.
            const Moved = struct { id: []const u8, was: StreamVersion };
            var moved: std.ArrayList(Moved) = try .initCapacity(self.gpa, newest.count());
            defer moved.deinit(self.gpa);
            errdefer for (moved.items) |point| s.streams.restoreTruncation(point.id, point.was);
            var it = newest.iterator();
            while (it.next()) |found| {
                const id = found.key_ptr.*;
                const past = found.value_ptr.successor() catch aegis.assert.never("a version read is at most `last_version`");
                const was = s.streams.truncation(id);
                if (was.compare(past) != .lt) continue;
                try s.streams.setTruncation(id, past);
                moved.appendAssumeCapacity(.{ .id = id, .was = was });
            }
            if (moved.items.len != 0) try self.writeTruncations(s, io);
        }

        fn keepNewest(gpa: Allocator, ids: *std.heap.ArenaAllocator, newest: *std.StringHashMapUnmanaged(StreamVersion), id: []const u8, version: StreamVersion) Allocator.Error!void {
            const slot = try newest.getOrPut(gpa, id);
            if (!slot.found_existing) {
                slot.key_ptr.* = try ids.allocator().dupe(u8, id);
                slot.value_ptr.* = version;
            } else if (slot.value_ptr.compare(version) == .lt) slot.value_ptr.* = version;
        }

        /// Rewrite every segment holding a record below its stream's
        /// truncation point, with that record's stub in its place: the
        /// event leaves the files, the record's place in the sequence and
        /// in its stream stays, and so does every checksum after it. The
        /// active segment is sealed first when it holds one. A stream whose
        /// point has not moved since this was last done has only stubs below
        /// it, and no segment is looked at for it.
        fn redactTruncated(self: *Self, s: *State, io: Io) (RefreshError || Log.CompactError)!void {
            if (!s.streams.anyDue()) return;
            try self.freshStreams(s, io);
            var active_holds = false;
            for (s.streams.placed.items) |p| {
                if (s.streams.isDue(p.id, p.entry.version)) active_holds = true;
            }
            if (active_holds) {
                try s.log.sealActive(io);
                // A record now names the new active segment: the book is
                // read again when it is next asked.
                s.streams.stale = true;
                s.indexes.stale = true;
            }
            var rewrote = false;
            var i: usize = 0;
            while (i + 1 < s.log.segments.items.len) : (i += 1) {
                const segment = s.log.segments.items[i];
                if (!try self.holdsTruncated(s, io, segment)) continue;
                // A point an open found may be one no sync covered: it is
                // durable before what is below it goes.
                if (s.streams.points == null) try self.writeTruncations(s, io);
                if (try s.log.redactSegment(io, segment.base_seq, s, stubOf)) rewrote = true;
            }
            s.streams.noteRedacted();
            if (rewrote) {
                try s.log.reload(io);
                s.indexes.reread(self.gpa);
            }
        }

        /// Whether `segment`'s stream index has a record below its stream's
        /// truncation point that may not be a stub yet. The index does not
        /// say which are: a stub keeps its stream and its version.
        fn holdsTruncated(self: *Self, s: *State, io: Io, segment: Log.Segment) RefreshError!bool {
            const index = try self.streamIndex(s, io, segment) orelse return false;
            defer index.deinit(self.gpa);
            var points = s.streams.truncations.iterator();
            while (points.next()) |point| {
                const id = point.key_ptr.*;
                if (s.streams.redactedBelow(id).compare(point.value_ptr.*) != .lt) continue;
                const section = index.find(id) orelse continue;
                for (0..section.len()) |i| if (s.streams.isDue(id, section.at(i).version)) return true;
            }
            return false;
        }

        /// The stub of a record below its stream's truncation point, into
        /// `out`: `seq`, `at`, `v`, `p`, the batch it was in, `s`, `sv`,
        /// then `"x":1`, `sc` (the checksum of all before it) and the
        /// record's own `c`, which the record after it links back to.
        fn stubOf(s: *State, line: []const u8, out: *std.ArrayList(u8)) error{ OutOfMemory, CorruptRecord }!bool {
            const gpa = s.streams.gpa;
            const header = parseHeader(gpa, line) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.CorruptRecord;
            if (header.removed) return false;
            const in = header.in_stream orelse return false;
            const id = line[in.id.from..in.id.to];
            if (in.version.compare(s.streams.truncation(id)) != .lt) return false;
            var w: std.Io.Writer.Allocating = .fromArrayList(gpa, out);
            defer out.* = w.toArrayList();
            w.writer.print("{{\"seq\":{d},\"at\":{d},\"v\":{d},\"p\":{d}", .{ header.seq.raw(), header.at.raw(), header.version, header.p }) catch return error.OutOfMemory;
            if (header.batch) |b| w.writer.print(",\"bf\":{d},\"bl\":{d}", .{ b.first.raw(), b.last.raw() }) catch return error.OutOfMemory;
            w.writer.print(",\"s\":\"{s}\",\"sv\":{d},\"x\":1", .{ id, in.version.raw() }) catch return error.OutOfMemory;
            const sc = checksum(w.written());
            w.writer.print(",\"sc\":{d},\"c\":{d}}}", .{ sc, header.c }) catch return error.OutOfMemory;
            return true;
        }

        /// Each truncated stream's point, from the file that keeps them: a
        /// line each, the last of a stream's lines being its point. The
        /// book's are replaced once the file has been read whole.
        ///
        /// A line is added by itself, where a power cut leaves all of it or
        /// none (`writeTruncation`), so an end with no newline is of a call
        /// that never returned, and is passed over. A line that has its
        /// newline and does not read is damage, the last one too.
        fn loadTruncations(self: *Self, s: *State, io: Io) (Allocator.Error || Io.Cancelable || error{CorruptRecord})!void {
            var points: streams.Truncations = .empty;
            defer streams.freeTruncations(self.gpa, &points);
            // As long as the streams truncated are many: the journal's own
            // file, held whole in memory once read, as the book holds it.
            const bytes = aegis.own.readFile(io, s.log.dir.borrow().*, truncations_name, self.gpa, values.furthest) catch |err| switch (err) {
                // No stream has been truncated.
                error.FileNotFound => {
                    std.mem.swap(streams.Truncations, &s.streams.truncations, &points);
                    s.streams.points_unread = false;
                    return;
                },
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => return error.CorruptRecord,
            };
            defer self.gpa.free(bytes);
            var rest = bytes;
            while (std.mem.findScalar(u8, rest, '\n')) |end| {
                const line = rest[0..end];
                rest = rest[end + 1 ..];
                if (line.len == 0) continue;
                const point = parseTruncation(line) orelse return error.CorruptRecord;
                try streams.putTruncation(self.gpa, &points, point.id, point.before);
            }
            std.mem.swap(streams.Truncations, &s.streams.truncations, &points);
            s.streams.points_unread = false;
        }

        const Truncation = struct { id: []const u8, before: StreamVersion };

        /// One line of the truncations file: `{"s":"<id>","tb":<version>}`.
        fn parseTruncation(line: []const u8) ?Truncation {
            var members: json.Members = undefined;
            members.init(line, .{ .limits = .sized(line.len) });
            var id: ?streams.Stream = null;
            var before: ?u64 = null;
            while (members.next() catch return null) |member| {
                if (member.is("s")) {
                    if (id != null) return null;
                    id = streams.idOf(member.value) orelse return null;
                } else if (member.is("tb")) {
                    if (before != null) return null;
                    before = envelope.integerOf(u64, member.value) orelse return null;
                }
            }
            _ = members.finish() catch return null;
            return .{ .id = (id orelse return null).bytes, .before = .fromRaw(before orelse return null) };
        }

        const truncation_line = "{{\"s\":\"{s}\",\"tb\":{d}}}\n";

        /// Stream `id`'s point, moved to `before` in the book, made durable:
        /// a line at the end of the file, or the whole of it written again
        /// where the file is not known to be as this journal left it, or is
        /// mostly of points that have moved since.
        ///
        /// A line lies within one of the parts a disk writes at once. One that
        /// would not starts at the next, the room before it filled with empty
        /// lines that are durable first: a power cut could otherwise leave its
        /// newline without its beginning, which reads as damage.
        fn writeTruncation(self: *Self, s: *State, io: Io, id: []const u8, before: StreamVersion) (Allocator.Error || Log.OpenError || Log.WriteFileError)!void {
            const book = &s.streams;
            const file = book.points orelse return self.writeTruncations(s, io);
            if (file.isMostlyOld(book.truncations.count())) return self.writeTruncations(s, io);
            var buffer: [streams.max_id_bytes + 64]u8 = undefined;
            const line = std.mem.print(&buffer, truncation_line, .{ id, before.raw() }) catch aegis.assert.never("an id is at most `max_id_bytes`, and a version at most 20 digits");
            // One that fails may have left some of the line.
            book.points = null;
            var end = file.bytes;
            const room = values.untilMultiple(end, Log.written_at_once);
            if (values.below(room, .fromRaw(line.len))) {
                const empty: [Log.written_at_once.raw()]u8 = @splat('\n');
                try s.log.extendFile(io, truncations_name, end, empty[0..@intCast(room.raw())]);
                end = values.plus(end, room);
            }
            try s.log.extendFile(io, truncations_name, end, line);
            book.points = .{ .bytes = values.plus(end, .fromRaw(line.len)), .lines = file.lines + 1 };
        }

        comptime {
            // The braces, names and quotes of a line, its newline, and a version's 20 digits.
            if (values.below(Log.written_at_once, .fromRaw(streams.max_id_bytes + "{\"s\":\"\",\"tb\":}\n".len + 20))) @compileError("chronicle: a truncation's line does not fit in what a disk writes at once");
        }

        /// Every truncation point, written whole and atomically.
        fn writeTruncations(self: *Self, s: *State, io: Io) (Allocator.Error || Log.WriteFileError)!void {
            var out: std.Io.Writer.Allocating = .init(self.gpa);
            defer out.deinit();
            var it = s.streams.truncations.iterator();
            while (it.next()) |point| {
                out.writer.print(truncation_line, .{ point.key_ptr.*, point.value_ptr.raw() }) catch return error.OutOfMemory;
            }
            s.streams.points = null;
            try s.log.writeAtomic(io, truncations_name, out.written());
            s.streams.points = .{ .bytes = .fromRaw(out.written().len), .lines = s.streams.truncations.count() };
        }

        /// Drop the oldest records until the tail is inside both of its
        /// ceilings — at least half of it at a time, so that keeping a tail
        /// costs a constant amount per append rather than a growing one.
        fn trimTail(self: *Self, s: *State) void {
            s.tail.trim(self.config);
        }

        /// Everything in a line except the event: what a reader needs to decide
        /// whether the event is worth parsing at all.
        const Header = struct {
            seq: Seq,
            at: Time,
            version: u32,
            /// The checksum of the record before this one.
            p: u32,
            /// This record's own checksum, which the next one carries as its
            /// `p`.
            c: u32,
            /// The atomic batch the record was written in, if it was.
            batch: ?envelope.Batch,
            /// Its stream: where the id sits in the line, and its version.
            in_stream: ?StreamSpan,
            /// A stub: a stream's record removed past its truncation, which
            /// keeps its place and has no event.
            removed: bool,
            /// Where the event sits in the line, still unparsed.
            ev: Span,
        };

        const StreamSpan = struct { id: Span, version: StreamVersion };

        const Span = envelope.Span;

        /// A line's envelope, read through its members (`envelope.read`),
        /// and its checksum checked.
        fn parseHeader(gpa: Allocator, line: []const u8) HeaderError!Header {
            const fields = envelope.read(gpa, line) catch |err| switch (err) {
                error.NotRecord => return error.CorruptRecord,
                error.OutOfMemory => |e| return e,
            };
            // A line that does not end in a checksum is not a record and
            // there is nothing to check it against.
            const t = fields.trailer orelse return error.CorruptRecord;
            if (checksum(t.covered) != t.sum) return error.ChecksumMismatch;
            const head = fields.head() catch return error.CorruptRecord;
            // The id kept as where it sits, so a record built from a copy of
            // the line takes it from the copy.
            const in_stream: ?StreamSpan = if (head.in_stream) |place| .{ .id = place.id, .version = place.version } else null;
            return .{ .seq = head.seq, .at = head.at, .version = head.v, .p = head.p, .c = t.c, .batch = head.batch, .in_stream = in_stream, .removed = head.removed, .ev = head.ev };
        }

        /// What reading a line's envelope can find wrong with it.
        const HeaderError = Allocator.Error || error{ CorruptRecord, ChecksumMismatch };

        /// Only the schema and migration hook determine how an event is read.
        /// A walk owns this value rather than observing the journal as it goes.
        const Decoder = struct {
            schema_version: u32,
            migrate: ?Migrate,
        };

        /// What a walk needs to read an event, copied so that the walk reads
        /// records without observing the journal.
        fn captureDecoder(self: *const Self) Decoder {
            return .{ .schema_version = self.config.schema_version, .migrate = self.config.migrate };
        }

        /// Finish a header into a record whose every slice comes from `arena`.
        fn recordFrom(decoding: Decoder, arena: Allocator, header: Header, line: []const u8) ReadError!Record {
            return .{
                .seq = header.seq,
                .at = header.at,
                .version = header.version,
                .stream = if (header.in_stream) |place| .{ .id = line[place.id.from..place.id.to], .version = place.version } else null,
                .event = try eventFrom(decoding, arena, header.version, header.ev, line),
                .bytes = line,
            };
        }

        fn eventFrom(
            decoding: Decoder,
            arena: Allocator,
            version: u32,
            ev: Span,
            line: []const u8,
        ) ReadError!Event {
            // The span came out of reading a line, and is cut from the bytes
            // it is handed here; a pair that do not belong together would slice
            // past the line in a build that does not check.
            aegis.assert.invariant(ev.from <= ev.to and ev.to <= line.len, "an event's span lies inside the line it was read from");
            if (version == decoding.schema_version) {
                return json.parseLeaky(Event, arena, line[ev.from..ev.to], eventParse(line.len)) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.CorruptRecord,
                };
            }
            if (version > decoding.schema_version) return error.NewerSchema;
            if (decoding.migrate) |migrate| return migrate(arena, version, try retainedEv(arena, ev, line));
            if (comptime unknown_arm != null) return unknownEvent(arena, ev, line);
            return error.OlderSchema;
        }

        /// The record's `ev` member as its bytes, checked as JSON: a slice of
        /// the record's line, which lasts as long as the record does.
        fn retainedEv(arena: Allocator, ev: Span, line: []const u8) ReadError!Raw {
            return json.parseLeaky(Raw, arena, line[ev.from..ev.to], eventParse(line.len)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.CorruptRecord,
            };
        }

        fn unknownEvent(arena: Allocator, ev: Span, line: []const u8) ReadError!Event {
            switch (comptime unknown_arm.?) {
                .empty => return @unionInit(Event, "unknown", {}),
                .raw => return @unionInit(Event, "unknown", try retainedEv(arena, ev, line)),
                .json_value => return @unionInit(
                    Event,
                    "unknown",
                    json.parseLeaky(json.Value, arena, line[ev.from..ev.to], eventParse(line.len)) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.CorruptRecord,
                    },
                ),
            }
        }

        /// The snapshot beside the log, checked whole, its state owned
        /// through `gpa`; null when there is none for the records held.
        fn readSnapshot(self: *const Self, s: *State, gpa: Allocator, io: Io) LoadSnapshotError!?Snapshot {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();

            const Document = struct { seq: u64, state: []const u8 };
            const document = try self.snapshotDocument(s, io, arena.allocator(), Document) orelse return null;
            // A truncation can move the log behind a snapshot that was
            // already published. The log is authoritative; restoring state
            // from beyond its newest record would resurrect the cut history.
            const through: Seq = .fromRaw(document.seq);
            if (values.below(s.seq, through)) return null;
            const decoder = std.base64.standard.Decoder;
            const size = decoder.calcSizeForSlice(document.state) catch return error.CorruptSnapshot;
            const state = try gpa.alloc(u8, size);
            errdefer gpa.free(state);
            decoder.decode(state, document.state) catch return error.CorruptSnapshot;
            return .{ .seq = through, .state = state, .gpa = gpa };
        }
    };
}
