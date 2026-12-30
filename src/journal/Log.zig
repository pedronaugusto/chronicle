//! The segmented line store a journal is built on: a directory of files, each
//! holding newline-terminated records, named by the sequence number of the
//! first record in it.
//!
//! ```
//! mylog/
//!   lock                          the writer's advisory lock
//!   00000000000000000001.log      records 1..800
//!   00000000000000000001.idx      where some of those records start, and when
//!   00000000000000000801.log      records 801..  -- the active segment
//!   00000000000000000801.idx
//!   snapshot                      whatever the caller last wrote
//!   reports.cursor                where the named reader `reports` got to
//! ```
//!
//! Nothing here knows what a record means. It knows that a record is one line,
//! that a line carries a `seq` member, and that a segment's name is the `seq`
//! of its first record — which is what makes a cursor a seek instead of a
//! scan, and what lets the sequence survive a log `compact` empties.
//!
//! This file is internal. `chronicle.zig` is the package.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Crc32c = @import("warp").Crc32c;
const envelopes = @import("envelope.zig");
const jsonl = @import("jsonl.zig");
const strand = jsonl.strand;
const airlock = @import("airlock");
const aegis = @import("aegis");
const values = @import("values.zig");
const field_index = @import("index.zig");

const Seq = values.Seq;
const Bytes = values.Bytes;
const Records = values.Records;
const Time = values.Time;
const Unparsed = envelopes.Unparsed;

const Self = @This();

/// A directory or file the log opened, with its one owner: aegis's `own.Dir` and `own.File`,
/// which check that it is closed once, and from where it was first used.
const OwnedDir = aegis.own.Dir;
const OwnedFile = aegis.own.File;

/// The file a writer holds its advisory lock on. It is never read or written:
/// locking a data file instead would mean the lock changed identity every time
/// a segment rotated.
pub const lock_name = "lock";
/// The snapshot `Journal.snapshot` writes.
pub const snapshot_name = "snapshot";

/// A named reader's cursor: `<name>` plus this. It is written beside the log
/// and is not part of it — nothing here reads one.
pub const cursor_extension = ".cursor";

/// A segment's name is the sequence number of its first record, zero-padded so
/// that the directory sorts in sequence order, plus one of these.
pub const segment_extension = ".log";
pub const index_extension = ".idx";
pub const stream_index_extension = @import("streams.zig").extension;
/// The start of every temporary name: a segment `compact` is building, a
/// snapshot or a cursor on its way in. Each is renamed into place once it is
/// whole; one a crash left behind is never read, and a writer's `open`
/// removes it once it is old enough that nobody can still be writing it.
pub const temp_prefix = ".chronicle-tmp-";

/// Digits in a segment's name. The largest sequence number a record can carry
/// is `maxInt(i64)`, nineteen digits, and twenty leaves the padding visibly
/// wider than anything that can appear in it.
pub const name_digits = 20;

/// The version of the record framing, written as the first line of every
/// segment file. A file whose first line is not one of these is refused by
/// name rather than read as if it were records.
const log_format: u32 = 1;

/// The format of a segment rewritten with removed records' stubs in it: the
/// records of format 1, and stubs, which a reader of format 1 alone cannot
/// read. It refuses the segment by its header instead of misreading a stub.
const stub_format: u32 = 2;

/// The format of a segment the log may begin at: what format 2 holds, and the
/// statement that the records before its first were dropped on purpose. A
/// reader that does not know the statement refuses the segment by its header.
const start_format: u32 = 3;

/// Whether this package reads segments of format `version`.
fn readable(version: u32) bool {
    return version >= log_format and version <= start_format;
}

/// The file in the log's directory that keeps each truncated stream's
/// point: state, not a cache, so a backup takes it.
pub const truncations_name = "truncations";

/// The first line of a segment: which format the records after it are in,
/// which sequence number the segment starts at, and what the first record's
/// back-link has to be.
pub const SegmentHeader = struct {
    version: u32,
    base_seq: Seq,
    /// The checksum the first record in this file carries as its `p`. A fresh
    /// segment takes a random one, so a record from another file -- or from
    /// an earlier life of this one -- does not chain onto it; a rotation and
    /// a compaction carry the chain across, so the link is unbroken where the
    /// records are.
    root: u32,
    /// The first record the log held when a rotation began this segment: what
    /// was lost shows by it once the log starts later and no segment says that
    /// it may (`checkStart`). Null in the first segment of all, in one that
    /// says the log may begin at it, and in what chronicle 0.13 and before
    /// wrote, which read past it.
    oldest: ?Seq = null,

    /// The line, without its newline. A version of one digit, twenty for each
    /// of `base` and `oldest`, ten for `root` and the members' punctuation are
    /// 91 bytes.
    pub fn line(header: SegmentHeader, buffer: *[longest_header.raw()]u8) []const u8 {
        aegis.assert.invariant(readable(header.version), "a segment is written in a format this version reads");
        var end: usize = 0;
        for ([_]struct { []const u8, ?u64 }{
            .{ "{\"chronicle\":", header.version },
            .{ ",\"base\":", header.base_seq.raw() },
            .{ ",\"oldest\":", if (header.oldest) |oldest| oldest.raw() else null },
            .{ ",\"root\":", header.root },
        }) |member| {
            const number = member[1] orelse continue;
            @memcpy(buffer[end..][0..member[0].len], member[0]);
            end += member[0].len;
            end += std.fmt.printInt(buffer[end..], number, 10, .lower, .{});
        }
        buffer[end] = '}';
        return buffer[0 .. end + 1];
    }
};

const SegmentHead = struct {
    version: u32,
    root: u32,
    oldest: ?Seq,
    header_bytes: Bytes,
    /// Where the version is in the file: one digit, for every version read.
    version_at: Bytes,
};

/// A header line as it was read.
const ReadHeader = struct { header: SegmentHeader, version_at: usize };

/// The header a segment's first line carries, read through its members as a
/// record is. Nothing here guesses: a line that does not read as this object
/// is not a segment header, and a segment whose first line is not one is not
/// a segment this package wrote.
fn parseSegmentHeader(_: void, line: []const u8) error{UnsupportedFormat}!SegmentHeader {
    return (try readHeaderLine({}, line)).header;
}

/// `parseSegmentHeader`, and where in the line the version is.
fn readHeaderLine(_: void, line: []const u8) error{UnsupportedFormat}!ReadHeader {
    var members: strand.json.Members = undefined;
    members.init(line, .{ .limits = .sized(line.len) });
    var found: struct { chronicle: ?[]const u8 = null, base: ?[]const u8 = null, root: ?[]const u8 = null, oldest: ?[]const u8 = null } = .{};
    var version_at: usize = 0;
    while (members.next() catch return error.UnsupportedFormat) |member| {
        if (member.is("chronicle")) version_at = member.value_start;
        inline for (.{ "chronicle", "base", "root", "oldest" }) |name| {
            if (member.is(name)) {
                if (@field(found, name) != null) return error.UnsupportedFormat;
                @field(found, name) = member.value;
            }
        }
    }
    _ = members.finish() catch return error.UnsupportedFormat;
    const base_seq = try seqOf(found.base orelse return error.UnsupportedFormat);
    const oldest = if (found.oldest) |text| try seqOf(text) else null;
    // A rotation begins a segment after a record of one before it.
    if (oldest) |first| if (first == values.beginning or !values.below(first, base_seq)) return error.UnsupportedFormat;
    return .{ .version_at = version_at, .header = .{
        .version = envelopes.integerOf(u32, found.chronicle orelse return error.UnsupportedFormat) orelse return error.UnsupportedFormat,
        .base_seq = base_seq,
        .root = envelopes.integerOf(u32, found.root orelse return error.UnsupportedFormat) orelse return error.UnsupportedFormat,
        .oldest = oldest,
    } };
}

/// The record number a header's member is.
fn seqOf(text: []const u8) error{UnsupportedFormat}!Seq {
    const number = envelopes.integerOf(i64, text) orelse return error.UnsupportedFormat;
    return .fromRaw(aegis.int.cast(u64, number) catch return error.UnsupportedFormat);
}

/// What to do with a commit the previous writer did not finish, at the end of
/// the newest segment: a line with no newline, a line with a hole in it (zeros
/// where a page never reached the disk) and everything after it, or a last line
/// that does not match its checksum. An atomic batch the cut falls inside goes
/// whole.
///
/// A hole that a later record says was synced is damage, and so is any other
/// change before the last line: both are refused under either option.
pub const OnTruncated = enum {
    /// Leave the file exactly as found and refuse it: `error.TruncatedRecord`
    /// for a line with no newline or an atomic batch without its end,
    /// `error.CorruptRecord` for a hole and `error.ChecksumMismatch` for a last
    /// line that is not the one written.
    fail,
    /// Drop what was not finished and shorten the segment to the last whole
    /// commit before it, or the last whole record of a group, so the next
    /// append is well formed. `status().dropped_bytes` counts it.
    /// A newest segment whose own first line was not finished holds no
    /// record, and goes whole.
    drop,
};

/// What to do with a log that has lost the files it began with: its segments
/// say that it once began before the oldest of them, and none says that what is
/// gone was dropped on purpose, as a `compact`, a `retain` or a
/// `dropSegmentsBefore` has it say.
pub const OnMissing = enum {
    /// Refuse it: `error.HistoryMissing`.
    fail,
    /// Take the log from where it does begin. A writer has the oldest segment
    /// say that it begins there, so the next open need not be told. It has a
    /// log whose history is `.unknown` say so too.
    accept,
};

/// What a log says of the records before the oldest it holds.
pub const History = enum {
    /// It begins at record 1: there were none.
    whole,
    /// They were dropped on purpose, by a `compact`, a `retain` or a
    /// `dropSegmentsBefore`, or an open with `OnMissing.accept` took the log
    /// without them.
    dropped,
    /// It begins after record 1 and does not say why. Chronicle 0.13 and
    /// before left no word of what they dropped, so one of theirs is this
    /// until something more is dropped from it, or a writer opens it once with
    /// `OnMissing.accept`; so is a log a reader opened with that.
    unknown,
};

/// How often the bytes an append wrote are made durable.
///
/// It governs the records, and with them a new segment's first line and name,
/// which `.never` leaves to the operating system too. The flushes that make a
/// rename atomic -- a snapshot, a cursor, a compaction -- are not optional
/// under any of these, because they are what the replacement promise is.
///
/// What "durable" costs is a platform's answer and not this package's:
/// `flush` names the call, and README.md gives the rules per platform.
pub const Sync = union(enum) {
    /// Flush once per `commit`.
    always,
    /// Flush when a segment is sealed, when the log is closed, and in between
    /// as soon as what is not durable has reached a limit: `.on_segment` with
    /// a bound on what a power cut takes.
    every: Every,
    /// Flush when a segment is sealed and when the log is closed. Between
    /// those, an appended record has reached the operating system only.
    on_segment,
    /// Never from an append, a seal or a close. The bytes reach the operating
    /// system and it writes them back when it chooses. A process that dies
    /// loses nothing by it; after a power cut the journal may not open, since
    /// a sealed segment, or the first line of the newest, may not have reached
    /// the disk. `.on_segment` is the cheap policy whose journal always opens.
    /// When the journal is created its directory's name is synced all the
    /// same, and so is the first segment's.
    ///
    /// A writer's open reads the whole of the newest segment after a close
    /// under this policy, where one after a synced close takes the segment's
    /// index: nothing says that a power cut since has not taken a part of it.
    ///
    /// Opened later under another policy, the journal finds what was never
    /// synced from what its records say, and the first commit syncs it. Records
    /// written by 0.11 say nothing, and are taken for durable, the name of a
    /// segment they begin with them.
    never,
};

/// How much may wait for a sync under `Sync.every`: the append that brings it
/// to any of the limits given makes all of it durable, its own records too.
/// With none given it is `Sync.on_segment`.
pub const Every = struct {
    /// How many records. `100` lets a power cut take at most the last 99 whose
    /// appends have returned; `1` and `0` are `Sync.always`.
    records: ?Records = null,
    /// How many bytes of the log.
    bytes: ?Bytes = null,
    /// How long the oldest of them may wait, by the monotonic clock. An append
    /// looks at it, and between appends `Journal.keepSynced`; without that a
    /// journal nothing is appended to leaves its last records waiting.
    after: ?values.Duration = null,
};

/// What a durable write reached: airlock's `Reached`, weakest first. `.full`
/// is the contents and every piece of metadata on the drive's media and not
/// only in its write cache; `.data` is the contents and the length that finds
/// them; `.written` is handed to a drive that may still hold it in its cache,
/// which is what a filesystem that declines the full flush leaves.
pub const Flush = airlock.Reached;

/// What `Sync.always` reaches here when the filesystem takes the call:
/// airlock's full sync, `F_FULLFSYNC` on Darwin, where `fsync` promises the
/// weaker thing, `fsync` on Linux and the full flush on Windows. A filesystem
/// that declines it gets the strongest call it takes, and `Status.flushed`
/// says what a journal's records actually reached. `chronicle.flush`
/// re-exports it, and README.md's durability rules are written from it.
pub const flush: Flush = airlock.Reached.expected(.full);

/// Make `file`'s bytes durable at `level` (airlock's `syncFile`): `.full`
/// for a write that extended the file, `.data` for one into space the file
/// already had, which is what preallocation arranges. It blocks the calling
/// thread, as `Io.File.sync` does. An interrupted call is made again; a
/// failure is reported, never answered with a weaker call. A filesystem that
/// declines the call gets the strongest one it takes, and the answer says so.
fn syncFile(io: Io, blocking: ?*airlock.Blocking, file: Io.File, level: airlock.Level) Io.File.SyncError!Flush {
    return airlock.syncFile(io, file, .{ .level = level, .blocking = blocking });
}

/// Make the records in the files durable, oldest first: the sealed segments
/// not known to be, the newest segment's name, and, for `.all`, the newest
/// segment at `level`. Its records are in the file: whoever calls this has
/// flushed the writer.
///
/// `durable` moves forward here and nowhere else, so it never passes a record
/// with one before it that no sync has covered. `load` alone sets it.
///
/// After a sync that failed it is `error.WriteFailed` until `writeAgain`: one
/// made again could come back clean over records the disk never had.
fn syncRecords(log: *Self, io: Io, which: Which, level: airlock.Level) (error{WriteFailed} || airlock.SyncPathError || SyncDirError)!void {
    if (log.sync_failed) return error.WriteFailed;
    return log.syncWritten(io, which, level);
}

/// The segments a sync of the records covers.
const Which = enum { sealed, all };

/// `syncRecords`, whatever came of the sync before it: for records written
/// since that one failed.
fn syncWritten(log: *Self, io: Io, which: Which, level: airlock.Level) (airlock.SyncPathError || SyncDirError)!void {
    errdefer log.sync_failed = true;
    const segments = log.segments.items;
    const newest = segments[segments.len - 1];
    // Sealed segments' handles are closed, so each is opened again.
    for (segments[0 .. segments.len - 1]) |segment| {
        if (log.isDurable(segment.last_seq)) continue;
        _ = try airlock.syncPath(io, log.dir.borrow().*, &segmentName(segment_extension, segment.base_seq), .{ .level = .full, .blocking = log.options.blocking });
    }
    if (log.name_unsynced) try log.syncDir(io);
    if (!log.isDurable(behind(newest.base_seq))) log.durable = behind(newest.base_seq);
    if (which == .sealed) return;
    log.flushed = try syncFile(io, log.options.blocking, log.active.?.file.borrow().*, level);
    log.head_unsynced = false;
    log.durable = newest.last_seq;
    log.synced_bytes = newest.bytes;
    log.waiting_since = null;
    log.vouched = true;
}

/// Whether this process may write to the log.
pub const Access = enum {
    /// Take the exclusive advisory lock, repair a torn tail, maintain the
    /// indexes, append. A second `write` opener gets `error.Locked`.
    write,
    /// Take no lock and write nothing at all — not the log, not an index, not
    /// a repair — so it is safe beside the writer of the same log.
    read,
};

/// The lowest and highest `at` of the records in one segment.
///
/// Nothing here assumes the timestamps rise with the sequence numbers: a log
/// stores the `at` it was handed, and a caller may hand it anything. So it is
/// the pair, not the ends, and a segment is skipped only when its *highest* is
/// below what is being looked for.
pub const Times = struct {
    lowest: Time,
    highest: Time,
    /// Whether no record's `at` was below the one before it. A segment where
    /// that holds can be searched by bisection; one where it does not has to
    /// be looked through.
    rising: bool,
    /// The last `at` seen, for `rising`.
    last: Time,

    /// What a segment with no records carries, and what one whose timestamps
    /// have not been read back carries: an empty range, which `known` reports
    /// as nothing to go on.
    pub const unknown: Times = .{
        .lowest = .fromRaw(std.math.maxInt(i64)),
        .highest = .fromRaw(std.math.minInt(i64)),
        .rising = true,
        .last = .fromRaw(std.math.minInt(i64)),
    };

    pub fn known(times: Times) bool {
        return values.atMost(times.lowest, times.highest);
    }

    pub fn widen(times: *Times, at: Time) void {
        if (values.below(at, times.last)) times.rising = false;
        times.last = at;
        times.lowest = values.lesser(times.lowest, at);
        times.highest = values.greater(times.highest, at);
        aegis.assert.invariant(values.atMost(times.lowest, times.last), "the lowest time is at most the last");
        aegis.assert.invariant(values.atMost(times.last, times.highest), "the last time is at most the highest");
    }
};

/// The moments a walk by time hands on, both ends in.
pub const Window = struct {
    lo: Time,
    hi: Time,

    pub fn holds(window: Window, at: Time) bool {
        return values.atMost(window.lo, at) and values.atMost(at, window.hi);
    }

    /// Whether no record of a segment stamped `times` can be in the window.
    /// A segment whose times are not known may hold one.
    pub fn misses(window: Window, times: Times) bool {
        return times.known() and (values.below(times.highest, window.lo) or values.below(window.hi, times.lowest));
    }
};

/// One segment, as the log knows it.
pub const Segment = struct {
    /// The sequence number of this segment's first record, and its name.
    base_seq: Seq,
    /// The sequence number of its last record, or the one before `base_seq`
    /// when it holds none.
    last_seq: Seq,
    /// Its length in bytes, records staged but not yet committed included.
    /// For the active segment it is what has reached the file after any
    /// `commit`.
    bytes: Bytes,
    /// What its records are stamped with, when that is known. It comes from
    /// the index header for a sealed segment and from the appends themselves
    /// for the active one; a sealed segment whose index has to be rebuilt
    /// carries `Times.unknown` until something asks.
    times: Times,
    /// What this segment's index has been proved to be. A sealed segment's
    /// bytes do not change, and nothing but this process writes its index, so
    /// the proof is taken once and held for as long as the log knows this
    /// segment -- which is until `load` reads the directory again.
    index: IndexState,
    /// How many bytes the file's first line takes, newline included: where
    /// the records start.
    header_bytes: Bytes,
    /// Whether its header says that the log may begin here (`start_format`).
    begins: bool = false,
    /// `SegmentHeader.oldest`.
    oldest: ?Seq = null,
    /// Its file as a reader's last `load` found it, before it read what the
    /// file holds (`keepProven`). Null where that does not tell the file from
    /// one put in its place since.
    seen: ?Seen = null,

    /// What tells a file from another under its name, and from itself after a
    /// write. A file that is gone may leave its inode to the next one, and a
    /// stub may be as long as its record: the times tell those apart.
    const Seen = struct {
        inode: Io.File.INode,
        size: u64,
        mtime: Stamp,
        ctime: Stamp,

        /// A file's time, as the filesystem gives it.
        const Stamp = aegis.units.Instant(.real, .nanosecond, i96);

        fn of(stat: Io.File.Stat) Seen {
            return .{ .inode = stat.inode, .size = stat.size, .mtime = .fromTimestamp(stat.mtime, .exact), .ctime = .fromTimestamp(stat.ctime, .exact) };
        }

        fn latest(seen: Seen) Stamp {
            return values.greater(seen.mtime, seen.ctime);
        }

        fn eql(a: Seen, b: Seen) bool {
            return a.inode == b.inode and a.size == b.size and
                a.mtime.eql(b.mtime) and a.ctime.eql(b.ctime);
        }
    };

    /// Whether what it holds is known (`describeSealed`): its first line has
    /// been read, and is no line of no bytes.
    fn isDescribed(segment: Segment) bool {
        return segment.header_bytes != values.no_bytes;
    }

    /// A segment as the directory first names it: a file whose length and
    /// contents nothing has read yet.
    pub fn named(base_seq: Seq) Segment {
        return .{
            .base_seq = base_seq,
            .last_seq = behind(base_seq),
            .bytes = .fromRaw(0),
            .times = .unknown,
            .index = .unchecked,
            .header_bytes = .fromRaw(0),
        };
    }

    /// How many records it holds.
    pub fn count(segment: Segment) Records {
        const records = values.span(segment.base_seq, segment.last_seq);
        aegis.assert.invariant(records != null, "a segment's last record is at most one before its first");
        return records.?;
    }
};

/// The sequence number one below a segment's first, which is where a segment
/// holding nothing ends. A segment is named for a record, never for zero.
fn behind(base_seq: Seq) Seq {
    const previous = values.predecessor(base_seq);
    aegis.assert.invariant(previous != null, "a segment is named for a record, and a record is never zero");
    return previous.?;
}

/// Whether a segment's index has been checked against it, and what it said.
const IndexState = union(enum) {
    /// Nothing has asked yet.
    unchecked,
    /// There is no index describing these bytes, and this log has not been
    /// able to build one.
    none,
    /// It describes exactly these bytes.
    good: Indexed,
};

/// airlock's executor for raw syncs, which `Options.blocking` names.
pub const Blocking = airlock.Blocking;

/// How a log is opened. `Journal.Options` forwards these.
pub const Options = struct {
    access: Access = .write,
    on_truncated: OnTruncated = .drop,
    on_missing: OnMissing = .fail,
    sync: Sync = .always,
    write_buffer_size: Bytes = .fromRaw(64 * 1024),
    read_buffer_size: Bytes = .fromRaw(64 * 1024),
    max_segment_bytes: Bytes = .fromRaw(8 * 1024 * 1024),
    max_segment_records: ?Records = null,
    preallocate_bytes: Bytes = .fromRaw(0),
    index_interval_bytes: Bytes = .fromRaw(4096),
    max_record_bytes: Bytes = .fromRaw(1024 * 1024),
    blocking: ?*airlock.Blocking = null,
    /// The field indexes declared on the journal's event, by name: each
    /// sealed segment may have a file of each beside it, which goes with it.
    field_indexes: []const []const u8 = &.{},
};

pub const ReadError = Allocator.Error || Io.Cancelable || Io.File.OpenError ||
    Io.File.StatError || Io.File.ReadPositionalError || Io.File.Reader.Error ||
    Io.File.Reader.SeekError || Io.Writer.Error ||
    error{ TruncatedRecord, CorruptRecord, UnsupportedFormat, RecordTooLarge };

pub const OpenError = ReadError || Io.File.SetLengthError || Io.File.SyncError ||
    Io.File.WritePositionalError || Io.Dir.OpenError || Io.Dir.CreateDirPathError ||
    Io.Dir.DeleteFileError || airlock.PruneError || airlock.MakePathError ||
    error{ Locked, HistoryMissing, DiscontinuousSeq, BrokenChain, ChecksumMismatch, IndexIntervalTooLarge, ReadOnly };

pub const AppendError = Io.Cancelable || Io.Writer.Error || Io.File.OpenError ||
    airlock.SyncPathError || SyncDirError || Io.File.WritePositionalError || Io.File.SetLengthError ||
    Allocator.Error || error{ReadOnly};

/// What numbering and staging a record can fail with: `AppendError`, and the
/// sequence number running out.
pub const StageError = AppendError || error{SequenceExhausted};

pub const ScanError = ReadError;

pub const CompactError = OpenError || StageError || airlock.CreateError || airlock.Pending.CommitError;

pub const TruncateError = CompactError || error{ SeqTooOld, SeqInsideBatch };

/// A directory sync's failures: a sync's, and reopening the directory for it
/// where its handle cannot be synced as it is.
pub const SyncDirError = Io.File.SyncError || Io.Dir.OpenError;

pub const WriteFileError = airlock.WriteFileError;

pub const SnapshotError = WriteFileError || Io.Writer.Error || Io.File.SyncError || error{ReadOnly};

/// What making records durable outside an append can fail with. `Poisoned` is
/// a log that could not be read back after a change to its files: which
/// records it holds is not known until it is read again.
pub const SyncRecordsError = airlock.SyncPathError || SyncDirError || error{Poisoned};

pub const SealError = Io.File.WritePositionalError || Io.File.SyncError;

pub const FinishError = Io.Writer.Error || Io.File.SetLengthError || airlock.SyncPathError || SyncDirError;

gpa: Allocator,
/// The log's directory, as given to `open`. Owned.
path: []const u8,
/// An open handle on that directory, used for every file operation and for the
/// `fsync` that makes a rename durable.
dir: OwnedDir,
/// Held for the life of the log when `Options.access` is `.write`.
lock_file: ?OwnedFile,
options: Options,
/// Every segment, oldest first. The last one is the active segment: the only
/// one `stageLine` writes to. Empty only for a `.read` open of a directory
/// that has none yet.
segments: std.ArrayList(Segment),
/// The active segment, open for appending, and its index sidecar. Null under
/// `.read`, and while the files are being rearranged (`rearranging`).
active: ?Active,
write_buf: []u8,
index_buf: []u8,
/// How many bytes `open` dropped from the end of the active segment: a line
/// with no newline, or a final record that is not whole.
dropped_bytes: Bytes,
/// The checksum of the newest record, which the next one carries as its `p`.
/// For an empty segment it is the segment header's `root`.
chain: u32,
/// How many files have been opened to consult a sealed segment's index, and
/// how many entries have been read out of one. Neither is part of any
/// promise: they are what the suite counts to prove that a seek costs the
/// index once per segment rather than once per seek, and that a lookup by
/// time halves the entries rather than reading them.
index_opens: u64,
index_reads: u64,
/// How many times a segment's records have been read end to end to learn
/// what it holds (`scanSegment`). Not part of any promise either: what the
/// suite counts to prove that a log closed cleanly opens with no scan.
segment_scans: u64,
/// How many times the records of the active segment have been made durable
/// by a commit. Not part of any promise either: what the suite counts to
/// prove that a deferred record is left to the next one.
record_syncs: u64,
/// How many files a backup has had the filesystem clone. Not part of any
/// promise either: what the suite counts to prove that sealed segments take
/// the clone where the platform has one.
clones: u64,
/// The call the active segment's records last got from a sync, or null
/// before one. See `Journal.Status.flushed`.
flushed: ?Flush,
/// The newest record known to be durable, every one before it with it:
/// records past it are in the files and may be only there (`syncThrough`).
durable: Seq,
/// How long the newest segment was when a sync last covered it. What it has
/// grown by since is what waits for one, under `Every.bytes`.
synced_bytes: Bytes,
/// When the oldest record that waits for a sync was written, under
/// `Every.after`; null when none waits, and for one an open found.
waiting_since: ?values.Moment,
/// Whether the newest segment's name may be only in memory: made under
/// `Options.sync = .never`, or found by an open, which cannot tell.
name_unsynced: bool,
/// Whether the newest segment's first line may be only in memory, in the same
/// way. It says something of a segment with no records alone: a sync of a
/// record is one of the line before it.
head_unsynced: bool,
/// Whether everything the last open found is known to have been synced: the
/// index said so, or a sync of it has returned since. Until then the first
/// record that is to be durable waits for one (`admit`).
vouched: bool,
/// Whether a sync of the records has failed and they have not been written
/// again since (`writeAgain`).
sync_failed: bool,
/// Whether a change to the log stopped part-way, whatever stopped it: a failed
/// persistence operation. The journal latches it and refuses writes until its
/// `reconcile`; here it keeps a close from sealing an index over what it left.
write_failed: bool,
/// One open handle on a sealed segment's index, kept between seeks. A fold
/// that seeks repeatedly stays in one segment for as long as it is reading
/// it, so one handle is the whole of the win and a cache is not needed.
held_index: ?HeldFile,
/// One open handle on a segment, kept between the lines read from it by their
/// places (`lineOf`): a read of a stream asks for one line after another of
/// the same segment. Let go before a segment's file is removed or replaced,
/// and whenever the directory is read again.
held_segment: ?HeldFile = null,
/// What `load` found to repair and has not written yet: the zeros a crash
/// left in a sealed segment, the commit it left unfinished in the newest, the
/// segments an interrupted rotation or
/// compaction left behind. A refused open must leave the files as it found
/// them, and what refuses it may come after `load` (a later segment, the
/// journal's own reading), so the repairs wait for `settle`.
pending: std.ArrayList(Repair),
/// The next record staged that may start a segment starts one: the active
/// segment's field indexes would pass their memory with it.
rotate_requested: bool = false,
/// The files are being rearranged, or a change to them stopped part-way:
/// `segments` and `active` may not be what the directory holds. Set before
/// the first change that `segments` does not follow at once, cleared when the
/// two agree again, and left standing by a failure in between. Until a
/// `reload` gets to its end nothing may be appended, dropped or copied by it.
rearranging: bool = false,
/// Whether a segment says that what was before the log was dropped on purpose
/// (`checkStart`, `markStart`).
start_said: bool = false,
/// The length the newest segment was found with, where its index says that a
/// sync of those bytes returned and is of those records; null where it does
/// not (`isAsClosed`).
closed: ?Bytes = null,
/// A segment has been unlinked and the directory not synced since. The sync
/// goes before the next unlink; see `dropSegment`.
unlink_unsynced: bool = false,

/// A change to the files that `load` decided on, written by `settle`.
const Repair = union(enum) {
    /// Have the oldest segment say that the log begins at it (`markStart`),
    /// before anything a later one says so for goes.
    start,
    /// Cut a sealed segment back to its last record, and drop its index.
    trim: struct { base_seq: Seq, bytes: Bytes },
    /// Unlink a segment's files, durably, before the next is removed.
    drop: Seq,
    /// Cut the newest segment back to its last whole commit.
    cut: Bytes,
};

/// The two open files that make up the newest segment.
const Active = struct {
    file: OwnedFile,
    writer: Io.File.Writer,
    index_file: OwnedFile,
    index_writer: Io.File.Writer,
    /// How far the segment file has been zero-filled ahead of the records in
    /// it. Equal to the committed length when `Options.preallocate_bytes` is
    /// zero, which is to say when nothing is reserved.
    preallocated: Bytes,
    /// The index being filled beside the records.
    builder: Builder,
    /// Whether the log found it as a sync left it: its index said so.
    found_synced: bool = false,
};

//========================================================================
// Names.
//========================================================================

/// The name of the file holding segment `base_seq`, with `extension`.
pub fn segmentName(
    comptime extension: []const u8,
    base_seq: Seq,
) [name_digits + extension.len:0]u8 {
    // Zero-terminated: some of the calls a copy makes go to the operating
    // system by name rather than through an open file.
    var out: [name_digits + extension.len:0]u8 = undefined;
    _ = std.mem.print(&out, "{d:0>20}" ++ extension, .{base_seq.raw()}) catch aegis.assert.never("every u64 fits in 20 decimal digits and the buffer includes extension.len");
    out[out.len] = 0;
    return out;
}

/// The sequence number a segment file's name encodes, or null when the name is
/// not one this package writes. Everything else in the directory is ignored.
fn parseSegmentName(name: []const u8) ?Seq {
    return parseNumberedName(name, segment_extension);
}

/// The sequence number a name encodes: digits alone, from 1 to the last a
/// record can carry. A name that is another number is not this package's.
fn parseNumberedName(name: []const u8, extension: []const u8) ?Seq {
    if (name.len != name_digits + extension.len) return null;
    if (!std.mem.eql(u8, name[name_digits..], extension)) return null;
    // Digits and nothing else: `parseInt` also takes a sign and `_` between
    // digits, and a name spelled that way is another file reading as the
    // same number, not this package's name for it.
    for (name[0..name_digits]) |byte| if (!std.ascii.isDigit(byte)) return null;
    const number = std.fmt.parseInt(u64, name[0..name_digits], 10) catch return null;
    const seq: Seq = .fromRaw(number);
    if (seq == values.beginning or seq.compare(values.newest_possible) == .gt) return null;
    return seq;
}

/// Whether `name` is a field index file's (`field_index.build.FileName`),
/// whichever index it is of: a journal need not declare the ones it finds.
fn isFieldIndexName(name: []const u8) bool {
    const extension = field_index.format.extension;
    if (name.len < name_digits + 1 + extension.len or name[name_digits] != '.') return false;
    if (!std.mem.endsWith(u8, name, extension)) return false;
    return parseNumberedName(name[0..name_digits], "") != null and
        field_index.format.validName(name[name_digits + 1 .. name.len - extension.len]);
}

//========================================================================
// Opening.
//========================================================================

/// Open the log directory at `path`, creating it when `Options.access` is
/// `.write`, take the lock, and work out what each segment covers.
///
/// This reads the whole of the active segment — to rebuild its index, to find
/// the last sequence number and to repair a torn tail — and one line of each
/// sealed segment. The cost is one segment plus one read per segment, never
/// the size of the log. The other repairs it finds are left for `settle`,
/// which the caller runs once it has accepted the log, and `abandon` drops.
/// The log is made where it is to stay: its handles' owners are bound to it.
pub fn open(log: *Self, gpa: Allocator, io: Io, path: []const u8, options: Options) Self.OpenError!void {
    _ = aegis.int.cast(u32, options.index_interval_bytes.raw()) catch return error.IndexIntervalTooLarge;
    const owned_path = try gpa.dupe(u8, path);
    errdefer gpa.free(owned_path);
    const write_buf = try gpa.alloc(u8, try values.memory(options.write_buffer_size));
    errdefer gpa.free(write_buf);
    const index_buf = try gpa.alloc(u8, 4096);
    errdefer gpa.free(index_buf);

    log.* = .{
        .gpa = gpa,
        .path = owned_path,
        .dir = try openDir(io, path, options),
        .lock_file = null,
        .options = options,
        .segments = .empty,
        .active = null,
        .write_buf = write_buf,
        .index_buf = index_buf,
        .dropped_bytes = values.no_bytes,
        .chain = 0,
        .index_opens = 0,
        .index_reads = 0,
        .segment_scans = 0,
        .record_syncs = 0,
        .clones = 0,
        .flushed = null,
        .durable = values.beginning,
        .synced_bytes = values.no_bytes,
        .waiting_since = null,
        .name_unsynced = true,
        .head_unsynced = true,
        .vouched = false,
        .sync_failed = false,
        .write_failed = false,
        .held_index = null,
        .pending = .empty,
    };
    errdefer log.dir.deinit(io);
    const dir = log.dir.borrow().*;

    if (options.access == .write) {
        log.lock_file = .init(dir.createFile(io, lock_name, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.WouldBlock => return error.Locked,
            else => |e| return e,
        });
    }
    errdefer if (log.lock_file) |*file| file.deinit(io);
    if (options.access == .write) {
        // The temporaries a crash left behind, old enough that nobody can
        // still be writing one: a reader beside this writer may be part-way
        // through its cursor.
        _ = try airlock.pruneTemps(io, dir, temp_prefix, .{});
    }

    errdefer {
        log.closeActive(io);
        log.releaseHeld(io);
        log.segments.deinit(gpa);
        log.pending.deinit(gpa);
    }
    try log.load(io);
    log.assertValid();
}

/// The journal's directory, created with every missing parent when a writer
/// opens a journal that is not there. Each new directory's name is made as
/// durable as the records will be (airlock's `makePath`): a segment synced
/// into a directory whose own creation a power cut forgets is lost with it.
///
/// A directory that is there and has no lock file in it is made durable the
/// same way: a writer that died as it created the journal may have made it and
/// not synced its name. Every writer makes the lock file after this, so where
/// there is one, a writer got past it. Two writers that both find none both
/// sync, and one of them then gets the lock.
fn openDir(io: Io, path: []const u8, options: Options) OpenError!OwnedDir {
    const cwd: Io.Dir = .cwd();
    if (options.access == .read) return .init(try cwd.openDir(io, path, .{ .iterate = true }));
    if (cwd.openDir(io, path, .{ .iterate = true })) |found| {
        var dir: OwnedDir = .init(found);
        errdefer dir.deinit(io);
        if (try hasLockFile(io, dir.borrow().*)) return dir.move();
        dir.deinit(io);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    }
    // Under every policy: a record made durable in a directory that is not is
    // lost with it, and this is once in a journal's life.
    _ = try airlock.makePath(io, cwd, path, .{ .sync = .{ .level = .full, .blocking = options.blocking }, .sync_existing = true });
    return .init(try cwd.openDir(io, path, .{ .iterate = true }));
}

fn hasLockFile(io: Io, dir: Io.Dir) OpenError!bool {
    dir.access(io, lock_name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

/// `load`, as a caller may ask for it: read the directory again, keeping the
/// directory handle and the lock. A `.read` log picks up what the writer has
/// added since; a `.write` one picks up what its own `compact` rearranged.
pub fn reload(log: *Self, io: Io) Self.OpenError!void {
    try log.load(io);
    try log.settle(io);
}

/// Write the repairs `load` found (`pending`), in the order it found them.
/// A trim is for a sealed segment the log still holds: one an interrupted
/// rotation's removal left newest is the active segment now, and its zeros
/// are its writer's reservation.
pub fn settle(log: *Self, io: Io) Self.OpenError!void {
    defer log.pending.clearRetainingCapacity();
    var named = false;
    for (log.pending.items) |repair| switch (repair) {
        .start => try log.markStart(io, 0),
        .trim => |trim| {
            const at = log.segmentIndex(trim.base_seq) orelse continue;
            if (at + 1 == log.segments.items.len) continue;
            const file = try log.dir.borrow().createFile(io, &segmentName(segment_extension, trim.base_seq), .{ .truncate = false });
            defer file.close(io);
            try file.setLength(io, trim.bytes.raw());
            if (log.options.sync != .never) _ = try syncFile(io, log.options.blocking, file, .full);
            log.dir.borrow().deleteFile(io, &segmentName(index_extension, trim.base_seq)) catch |err| {
                // The index is a rebuildable cache; record durability is handled separately.
                std.log.debug("optional index maintenance: {t}", .{err});
            };
            try log.syncDir(io);
            // Its index is gone with the zeros: the next lookup builds one.
            log.segments.items[at].index = .unchecked;
        },
        .drop => |base_seq| {
            // The segment that replaces this one may have its name only in
            // memory, whoever renamed it having stopped before the sync: it
            // is durable before the records it was copied from go.
            if (!named) try log.syncDir(io);
            named = true;
            try log.dropSegment(io, base_seq);
        },
        .cut => |bytes| {
            const file = log.active.?.file.borrow();
            try file.setLength(io, bytes.raw());
            // Or a power cut could bring what was cut back under what is
            // appended in its place.
            if (log.options.sync != .never) _ = try syncFile(io, log.options.blocking, file.*, .full);
        },
    };
    // What goes on from here goes on without a segment an earlier change
    // unlinked: a power cut must not bring it back beside what is appended.
    if (log.unlink_unsynced) try log.syncDir(io);
    log.rearranging = false;
}

/// Where the segment named for `base_seq` is in `segments`, if the log holds it.
fn segmentIndex(log: *const Self, base_seq: Seq) ?usize {
    for (log.segments.items, 0..) |segment, i| if (segment.base_seq == base_seq) return i;
    return null;
}

/// Close the active segment, forget every segment, and read the directory
/// again. The directory handle and the lock are kept, so this is also how
/// `compact` picks up the files it has just rearranged.
///
/// A reader keeps what it proved of each sealed segment whose file is the one
/// it read: it does this at every `refresh`. A writer proves them all again,
/// since it does so at its open and after a change or a failure.
///
/// Until the directory has been read whole the segments known are the ones
/// from before, and an error leaves those: each was described, so a read finds
/// its records, or finds its file gone and says so. A segment listed and not
/// described yet says it holds nothing, and a read would pass over it.
fn load(log: *Self, io: Io) OpenError!void {
    log.closeActive(io);
    log.releaseHeld(io);
    var known: std.ArrayList(Segment) = .empty;
    std.mem.swap(std.ArrayList(Segment), &known, &log.segments);
    defer known.deinit(log.gpa);
    const chain = log.chain;
    const start_said = log.start_said;
    errdefer {
        log.closeActive(io);
        std.mem.swap(std.ArrayList(Segment), &known, &log.segments);
        log.chain = chain;
        log.start_said = start_said;
    }
    // What an earlier load found and nobody settled is found again.
    log.pending.clearRetainingCapacity();
    log.durable = values.beginning;
    log.synced_bytes = values.no_bytes;
    log.waiting_since = null;
    log.name_unsynced = true;
    log.head_unsynced = true;
    log.vouched = false;
    log.closed = null;
    try log.listSegments(io);

    if (log.segments.items.len == 0) {
        if (log.options.access == .read) return;
        try log.createSegment(io, values.first_record);
    }

    // Every segment but the last was sealed by a rotation, which makes it
    // durable before it writes anything else: its length and its last record
    // are whatever they were then, and one read each says what it covers.
    if (log.options.access == .read) try log.keepProven(io, known.items);
    try log.describeSealedSegments(io, log.segments.items[0 .. log.segments.items.len - 1]);
    try log.resolveOverlaps(io);
    try log.checkStart(io);
    try log.openActive(io);
    if (log.active) |active| if (active.found_synced) {
        log.durable = log.lastSeq();
        log.name_unsynced = false;
        log.head_unsynced = false;
        log.vouched = true;
        log.closed = log.segments.items[log.segments.items.len - 1].bytes;
        log.synced_bytes = log.closed.?;
        return;
    };
    // Under `Options.sync = .never` nothing asks, until a cursor or a snapshot
    // does and all of it is synced.
    log.durable = if (log.options.sync == .never or log.active == null) log.baseSeq() else try log.provenDurable(io);
    // A commit without `u` in the newest segment says its name is durable too.
    if (log.active) |active| if (active.builder.proof != null) {
        log.name_unsynced = false;
    };
    log.vouched = !log.unsyncedBefore();
    if (log.isDurable(log.lastSeq())) log.synced_bytes = log.segments.items[log.segments.items.len - 1].bytes;
}

/// The newest record the files say was durable: the one before the newest
/// commit without `u`, wherever that is. What is after it may be what a
/// process that ended without a sync left, under whatever policy.
///
/// The newest segment nearly always holds one. One that does not, with only
/// its header or every commit written over records not yet durable, sends the
/// question to the segment before it, and its index answers.
fn provenDurable(log: *Self, io: Io) OpenError!Seq {
    if (log.active.?.builder.proof) |first| return behind(first);
    var at = log.segments.items.len - 1;
    while (at > 0) {
        at -= 1;
        if (try log.sealedProof(io, at)) |first| return behind(first);
    }
    return log.baseSeq();
}

/// `IndexHeader.proof` of a sealed segment. An index of other records, which
/// the root of the segment after it tells, is built again, as a missing one
/// is; without one, the segment proves nothing, which costs a sync of it.
fn sealedProof(log: *Self, io: Io, at: usize) OpenError!?Seq {
    const indexed = (try log.provenIndex(io, at, true)) orelse return null;
    const next = try log.readSegmentHeader(io, log.segments.items[at + 1]);
    if (indexed.last_checksum == next.root) return indexed.proof;
    log.segments.items[at].index = .unchecked;
    log.rebuildIndex(io, log.segments.items[at]) catch |err| {
        try cancelOf(err);
        log.segments.items[at].index = .none;
        return null;
    };
    return ((try log.provenIndex(io, at, true)) orelse return null).proof;
}

/// Describe each sealed segment whose file is the one that `known`, the
/// segments before this load, says was read: by what was read then. Its index
/// is not taken so: another process may have built it again since, and the
/// next lookup proves it.
///
/// The file's identity is asked for before the file is read, so a change
/// between the two shows at the next load. One made in the same tick of the
/// filesystem's clock as the last would not show, so a file is remembered only
/// when the newest segment's, asked first, is from a later tick: whatever is
/// changed after that carries that tick or a later one.
fn keepProven(log: *Self, io: Io, known: []const Segment) OpenError!void {
    const segments = log.segments.items;
    if (segments.len < 2) return;
    const newest = (try log.seenOf(io, segments[segments.len - 1].base_seq)) orelse return;
    // Both are in order of their first records.
    var at: usize = 0;
    for (segments[0 .. segments.len - 1]) |*segment| {
        const seen = (try log.seenOf(io, segment.base_seq)) orelse continue;
        if (!values.below(seen.latest(), newest.latest())) continue;
        segment.seen = seen;
        while (at < known.len and known[at].base_seq.compare(segment.base_seq) == .lt) at += 1;
        if (at == known.len) continue;
        const before = known[at];
        if (before.base_seq != segment.base_seq or !before.isDescribed()) continue;
        // A length taken as shorter than the file's left out its end.
        if (!before.bytes.eql(.fromRaw(seen.size))) continue;
        if (before.seen == null or !before.seen.?.eql(seen)) continue;
        segment.* = before;
        segment.index = .unchecked;
    }
}

/// The file of segment `base_seq` as it is now, or null when it cannot be
/// asked: what reads the segment then says why.
fn seenOf(log: *Self, io: Io, base_seq: Seq) Io.Cancelable!?Segment.Seen {
    const stat = log.dir.borrow().statFile(io, &segmentName(segment_extension, base_seq), .{}) catch |err| {
        try cancelOf(err);
        return null;
    };
    return .of(stat);
}

/// Prove clean sealed segments in parallel, those not described yet
/// (`keepProven`). Each proof touches only its own segment and opens its own
/// files; an unusual shape, stale index, or I/O failure is retried through the
/// full sequential path so its exact error and repair behavior stay unchanged.
fn describeSealedSegments(log: *Self, io: Io, segments: []Segment) OpenError!void {
    if (segments.len < 4) {
        for (segments) |*segment| if (!segment.isDescribed()) try log.describeSealed(io, segment);
        return;
    }

    const files = try log.gpa.alloc(?CleanSegmentFile, segments.len);
    defer log.gpa.free(files);
    @memset(files, null);
    const indexes = try log.gpa.alloc(?IndexProof, segments.len);
    defer log.gpa.free(indexes);
    @memset(indexes, null);

    // The tasks read the directory through a copy borrowed here, on the
    // task that owns the log: none of them touches the owner.
    const dir = log.dir.borrow().*;
    const batch_size = 64;
    var from: usize = 0;
    while (from < segments.len) {
        const to = @min(from + batch_size, segments.len);
        var group: Io.Group = .init;
        for (segments[from..to], files[from..to], indexes[from..to]) |segment, *file_proof, *index_proof| {
            if (segment.isDescribed()) continue;
            group.async(io, inspectCleanSegmentFile, .{ dir, io, segment.base_seq, file_proof });
            group.async(io, inspectCleanIndex, .{ dir, io, segment.base_seq, index_proof });
        }
        try group.await(io);
        from = to;
    }

    for (segments, files, indexes) |*segment, file_proof, index_proof| {
        if (segment.isDescribed()) continue;
        if (file_proof) |file| if (index_proof) |index| {
            if (file.bytes == index.segment_bytes) {
                segment.bytes = file.bytes;
                segment.header_bytes = file.header_bytes;
                segment.begins = file.begins;
                segment.oldest = file.oldest;
                segment.last_seq = index.indexed.last_seq;
                segment.times = index.indexed.times;
                segment.index = .{ .good = index.indexed };
                continue;
            }
        };
        try log.describeSealed(io, segment);
    }
}

const CleanSegmentFile = struct {
    bytes: Bytes,
    header_bytes: Bytes,
    begins: bool,
    oldest: ?Seq,
};

fn inspectCleanSegmentFile(dir: Io.Dir, io: Io, base_seq: Seq, proof: *?CleanSegmentFile) Io.Cancelable!void {
    // a group drops what its task returns, and a task it ran on the
    // caller's own thread would take the caller's cancel with it: put back
    proof.* = tryInspectCleanSegmentFile(dir, io, base_seq) catch return io.recancel();
}

fn tryInspectCleanSegmentFile(dir: Io.Dir, io: Io, base_seq: Seq) Io.Cancelable!?CleanSegmentFile {
    const file = dir.openFile(io, &segmentName(segment_extension, base_seq), .{}) catch |e| {
        try cancelOf(e);
        return null;
    };
    defer file.close(io);
    const length: Bytes = .fromRaw(file.length(io) catch |e| {
        try cancelOf(e);
        return null;
    });
    if (length == values.no_bytes) return null;

    var raw: [longest_header.raw()]u8 = undefined;
    const want = @min(raw.len, values.limit(length));
    const read = file.readPositionalAll(io, raw[0..want], 0) catch |e| {
        try cancelOf(e);
        return null;
    };
    if (read != want) return null;
    const newline = std.mem.findScalar(u8, raw[0..want], '\n') orelse return null;
    const head = parseSegmentHeader({}, raw[0..newline]) catch return null;
    if (!readable(head.version) or head.base_seq != base_seq) return null;
    return .{ .bytes = length, .header_bytes = .fromRaw(newline + 1), .begins = head.version == start_format, .oldest = head.oldest };
}

fn inspectCleanIndex(dir: Io.Dir, io: Io, base_seq: Seq, proof: *?IndexProof) Io.Cancelable!void {
    // as for the segment file: the cancel is put back, never dropped
    proof.* = tryInspectCleanIndex(dir, io, base_seq) catch return io.recancel();
}

fn tryInspectCleanIndex(dir: Io.Dir, io: Io, base_seq: Seq) Io.Cancelable!?IndexProof {
    const file = dir.openFile(io, &segmentName(index_extension, base_seq), .{}) catch |e| {
        try cancelOf(e);
        return null;
    };
    defer file.close(io);
    const proof = (try proveIndexFrom(io, file)) orelse return null;
    if (proof.base_seq != base_seq) return null;
    return proof;
}

/// Collect the segment files in the directory, in sequence order.
fn listSegments(log: *Self, io: Io) OpenError!void {
    var iterator = log.dir.borrow().iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const base_seq = parseSegmentName(entry.name) orelse continue;
        try log.segments.append(log.gpa, .named(base_seq));
    }
    std.mem.sort(Segment, log.segments.items, {}, struct {
        fn lessThan(_: void, a: Segment, b: Segment) bool {
            return a.base_seq.compare(b.base_seq) == .lt;
        }
    }.lessThan);
}

/// The sequence numbers must run without a gap or a repeat from the first
/// segment to the last, because a cursor that lands in a hole would be
/// ambiguous.
///
/// One overlap is legitimate. `compact` renames a rewritten segment into place
/// before it removes the one it replaced, so a crash between the two leaves
/// both: the replacement starts later and ends at the same record. That shape
/// is recognised and the replaced segment removed -- with every segment before
/// it, because the rename was the compaction's commit and those were next to
/// go; left standing they would be a hole in front of the rewrite. A rewrite
/// copies its records, so the two end in the same record, checksum and all;
/// nothing is removed on their numbers alone. Every other disagreement is
/// `error.DiscontinuousSeq`.
fn resolveOverlaps(log: *Self, io: Io) OpenError!void {
    var i: usize = 0;
    while (i + 1 < log.segments.items.len) {
        const earlier = log.segments.items[i];
        const later = log.segments.items[i + 1];
        const next_base = values.successor(earlier.last_seq) catch null;
        if (next_base != null and next_base.? == later.base_seq) {
            // A segment's root is the checksum of the last record before it,
            // across a rotation and across a compaction that keeps nothing
            // alike. One that is not is damage, and nothing goes because of it.
            if (later.count() == values.no_records) {
                var measured_later = later;
                measured_later.bytes = try log.fileLength(io, &segmentName(segment_extension, later.base_seq));
                // Only ever the newest: a segment with others after it was
                // published, and an empty one there has lost its records.
                if (i + 2 == log.segments.items.len) if (try log.unstarted(io, measured_later)) |written| {
                    // The name was created but its header was not published.
                    // The rotation or the compaction did not happen.
                    if (log.options.access == .write) {
                        // Bytes of a line nobody finished, as `resumeActive`
                        // finds them in a journal's only segment.
                        if (measured_later.bytes != values.no_bytes and log.options.on_truncated == .fail) return error.TruncatedRecord;
                        if (written != values.no_bytes) log.dropped_bytes = written;
                        try log.pending.append(log.gpa, .{ .drop = later.base_seq });
                    }
                    _ = log.segments.orderedRemove(i + 1);
                    continue;
                };
                const later_head = try log.readSegmentHeader(io, measured_later);
                const earlier_head = try log.readSegmentHeader(io, earlier);
                const previous = try log.lastChecksum(io, earlier, earlier_head.root);
                if (later_head.root != previous) {
                    std.log.warn("segment {s} does not link to the one before it", .{&segmentName(segment_extension, later.base_seq)});
                    return error.BrokenChain;
                }
            }
            i += 1;
            continue;
        }
        if (earlier.last_seq.compare(later.base_seq) == .lt) return error.DiscontinuousSeq;
        var rewrite = later;
        try log.describeSealed(io, &rewrite);
        if (rewrite.last_seq != earlier.last_seq) return error.DiscontinuousSeq;
        // Neither is empty: they overlap.
        const replaced_end = try log.lastChecksum(io, earlier, 0);
        if (try log.lastChecksum(io, rewrite, 0) != replaced_end) return error.DiscontinuousSeq;
        if (log.options.access == .write) {
            for (log.segments.items[0 .. i + 1]) |segment| try log.pending.append(log.gpa, .{ .drop = segment.base_seq });
        }
        var remove = i + 1;
        while (remove != 0) : (remove -= 1) _ = log.segments.orderedRemove(0);
        i = 0;
    }
}

/// Whether the log may begin where it does, and what it says of what was
/// before (`history`).
///
/// A drop has the oldest segment it keeps say that the log may begin at it
/// before the first unlink, and unlinks oldest first, so one cut short leaves
/// segments that do not say so with the one that does after them. What is left
/// of them is on its way out, and the log is whole from there; a writer has its
/// oldest segment say so.
///
/// Where no segment says it, and one says that the log once began before the
/// oldest there is, the segments in between were lost. Where none says that
/// either, the log is one chronicle 0.13 or before left so, on purpose for all
/// it can say: it is taken, and its history is unknown. The one exception is a
/// lone segment without its first line, which says nothing and holds nothing.
fn checkStart(log: *Self, io: Io) OpenError!void {
    const segments = log.segments.items;
    log.start_said = false;
    const first = segments[0].base_seq;
    if (first == values.first_record) return;
    const read = try log.readStart(io, &segments[segments.len - 1]);
    for (segments, 0..) |segment, i| {
        if (!segment.begins) continue;
        if (i != 0 and log.options.access == .write) try log.pending.insert(log.gpa, 0, .start);
        log.start_said = true;
        return;
    }
    const lost = !read or for (segments) |segment| {
        if (segment.oldest) |oldest| if (values.below(oldest, first)) break true;
    } else false;
    if (log.options.on_missing == .accept) {
        if (log.options.access == .write) try log.pending.insert(log.gpa, 0, .start);
        return;
    }
    if (!lost) return;
    std.log.warn("the log starts at {s}, and the segments before it are gone without a word", .{&segmentName(segment_extension, first)});
    return error.HistoryMissing;
}

/// Read what the newest segment, which `load` has not described yet when this
/// asks, says of where the log begins. False when its first line is not there.
fn readStart(log: *Self, io: Io, newest: *Segment) OpenError!bool {
    const file = try log.dir.borrow().openFile(io, &segmentName(segment_extension, newest.base_seq), .{});
    defer file.close(io);
    var segment = newest.*;
    segment.bytes = .fromRaw(try file.length(io));
    if (try unstartedFrom(io, file, segment.bytes) != null) return false;
    const head = try log.readSegmentHeaderFrom(io, file, segment);
    newest.begins = head.version == start_format;
    newest.oldest = head.oldest;
    return true;
}

/// What the log says of the records before its oldest. A reader of a journal
/// nobody has written yet has none to ask of.
pub fn history(log: *const Self) History {
    if (log.segments.items.len == 0 or log.segments.items[0].base_seq == values.first_record) return .whole;
    return if (log.start_said) .dropped else .unknown;
}

/// Have segment `at` say that the log may begin at it, durably, under every
/// policy: what is unlinked before it is gone on purpose only if this is on
/// the disk first.
///
/// It is one digit written over another in a line that stays as long, so a
/// power cut leaves the old one or the new and no index changes. Where the
/// segment says it already it is written and synced again: the process that
/// wrote it may have ended before its sync.
fn markStart(log: *Self, io: Io, at: usize) OpenError!void {
    const segments = log.segments.items;
    const segment = segments[at];
    if (segment.base_seq == values.first_record) return;
    const head = try log.readSegmentHeader(io, segment);
    const digit = comptime std.fmt.comptimePrint("{d}", .{start_format});
    comptime aegis.assert.invariant(digit.len == 1, "a segment's version is one digit");
    // A sync that fails here may have lost records of the segment no sync has
    // covered, as one of the records would.
    if (at + 1 == segments.len) if (log.active) |*active| {
        try active.file.borrow().writePositionalAll(io, digit, head.version_at.raw());
        errdefer log.sync_failed = true;
        _ = try syncFile(io, log.options.blocking, active.file.borrow().*, .full);
        segments[at].begins = true;
        log.start_said = true;
        return;
    };
    const file = try log.dir.borrow().openFile(io, &segmentName(segment_extension, segment.base_seq), .{ .mode = .write_only });
    defer file.close(io);
    try file.writePositionalAll(io, digit, head.version_at.raw());
    errdefer if (!log.isDurable(segment.last_seq)) {
        log.sync_failed = true;
    };
    _ = try syncFile(io, log.options.blocking, file, .full);
    segments[at].begins = true;
    log.start_said = true;
}

/// The bytes a header line is written into, more than one can take
/// (`SegmentHeader.line`). The line is
/// synced before a record or reserved space follows it, so a file at least this
/// long with no line in it did not come from a creation cut short.
const longest_header: Bytes = .fromRaw(96);

/// How many bytes somebody wrote of a segment whose creation did not finish,
/// or null for one that was started: it holds no whole line, and is shorter
/// than the line that says what it is can be. A longer one, all zeros or not,
/// is something else, and not this question's to judge.
fn unstarted(log: *Self, io: Io, segment: Segment) OpenError!?Bytes {
    const file = try log.dir.borrow().openFile(io, &segmentName(segment_extension, segment.base_seq), .{});
    defer file.close(io);
    return unstartedFrom(io, file, segment.bytes);
}

fn unstartedFrom(io: Io, file: Io.File, length: Bytes) OpenError!?Bytes {
    if (!values.below(length, longest_header)) return null;
    var head: [longest_header.raw()]u8 = undefined;
    const read = try file.readPositionalAll(io, head[0..values.limit(length)], 0);
    if (std.mem.findScalar(u8, head[0..read], '\n') != null) return null;
    return try writtenBetween(io, file, values.no_bytes, length);
}

/// Fill in what a sealed segment holds: its last sequence number, from its
/// index when the index is good for it and from its last line when it is not,
/// and the timestamps its index header carries.
fn describeSealed(log: *Self, io: Io, segment: *Segment) OpenError!void {
    segment.times = .unknown;
    const file = try log.dir.borrow().openFile(io, &segmentName(segment_extension, segment.base_seq), .{});
    defer file.close(io);
    segment.bytes = .fromRaw(try file.length(io));
    if (segment.bytes == values.no_bytes) {
        segment.last_seq = behind(segment.base_seq);
        return;
    }
    const head = try log.readSegmentHeaderFrom(io, file, segment.*);
    segment.header_bytes = head.header_bytes;
    segment.begins = head.version == start_format;
    segment.oldest = head.oldest;
    if (try log.readIndex(io, segment.*)) |indexed| {
        segment.last_seq = indexed.last_seq;
        segment.times = indexed.times;
        segment.index = .{ .good = indexed };
        return;
    }
    if (segment.bytes == head.header_bytes) {
        // The line that says what the file is, and no records after it: a
        // segment a compaction emptied, carrying the sequence number.
        segment.last_seq = behind(segment.base_seq);
        return;
    }
    const line = try log.lastLine(io, segment.*);
    defer log.gpa.free(line.bytes);
    if (!line.terminated) {
        // A crash can make the formerly active segment older by publishing a
        // compaction replacement before its zero reservation is trimmed. The
        // zeros are not a record and are safe to discard; nonzero partial
        // bytes in a sealed segment remain corruption.
        const scanned = try log.scanSegment(io, segment.*, .sealed, null);
        if (scanned.partial_bytes != values.no_bytes) return error.TruncatedRecord;
        if (log.options.access == .write) {
            try log.pending.append(log.gpa, .{ .trim = .{ .base_seq = segment.base_seq, .bytes = scanned.complete_bytes } });
        }
        // The index on disk is the one the segment had while active, and
        // goes with the zeros.
        segment.index = .none;
        segment.bytes = scanned.complete_bytes;
        segment.header_bytes = scanned.header_bytes;
        segment.last_seq = values.lastOf(segment.base_seq, scanned.lines) orelse return error.CorruptRecord;
        segment.times = scanned.times;
        return;
    }
    segment.last_seq = (try provenRecord(log.gpa, line.unparsed())).seq;
}

//========================================================================
// The index sidecar.
//
// A header and then entries, each naming a record: its sequence number, its
// byte offset in the segment, and the `at` it was written with. Finding the
// record after a cursor is a bisection of the entries and then a walk of at
// most `Options.index_interval_bytes` of the segment; finding the first
// record at or after a moment is a bisection of the timestamps beside them,
// with no segment file opened at all when they do not fall.
//
// An entry per record is not the default, because a segment of 95-byte
// records would spend a sixth of its size on one. One entry per 4096 bytes
// of segment costs a fortieth of that and bounds the walk after the
// bisection at one entry's worth of records.
//
// The header names the segment length the offsets were built from -- zero
// while the segment is still being appended to, which is what makes a
// crashed writer's index read as stale rather than as wrong -- the segment
// it belongs to, how many records that is, the lowest and highest `at` in
// it, whether those `at`s rise, and a checksum of the entries. An index that
// agrees with all of that was built from exactly these bytes.
//
// The magic carries the format version. An index written by an older version
// reads as stale, so an old journal opens unchanged and its indexes are built
// again the first time something asks for one.
//========================================================================

const index_magic = "chridx\x04\n";
const index_header_len = 96;
const index_entry_len = 24;

/// Bit 0 of the header's flags: no record's `at` is below the one before it,
/// so the timestamps can be bisected.
const index_rising: u32 = 1;

/// Bit 1: `IndexHeader.synced`.
const index_synced: u32 = 2;

/// What a header says, and what `sealIndex` writes.
const IndexHeader = struct {
    /// The segment length these offsets were built from, zero while it is
    /// still being appended to.
    segment_bytes: Bytes,
    base_seq: Seq,
    /// Records in the segment, not entries in the index.
    records: Records,
    times: Times,
    /// Bytes of segment between entries. A `u32` on the disk.
    interval: Bytes,
    /// The first record of the newest commit in the segment without `u`:
    /// everything before it, and the segment's name, was durable as it was
    /// written. Null when every
    /// commit has one, or the segment holds none but stubs.
    proof: ?Seq,
    /// Every record of the segment, and its name, was durable before this was
    /// written, by a sync that came back clean. False when nobody can say: an
    /// index built again from the records, or sealed under `.never`.
    synced: bool,
    /// The checksum of the segment's last record, its root when it has none:
    /// two segments as long as each other, with as many records, differ in it.
    last_checksum: u32,
    /// CRC32C of every entry byte, which is what proves the entries are the
    /// ones that were written.
    entries_checksum: u32,

    fn bytes(header: IndexHeader) [index_header_len]u8 {
        aegis.assert.invariant(header.base_seq != values.beginning, "an index belongs to a segment, and a segment is named for a record");
        var out: [index_header_len]u8 = @splat(0);
        @memcpy(out[0..index_magic.len], index_magic);
        std.mem.writeInt(u64, out[8..16], header.segment_bytes.raw(), .little);
        std.mem.writeInt(i64, out[16..24], header.times.lowest.raw(), .little);
        std.mem.writeInt(i64, out[24..32], header.times.highest.raw(), .little);
        std.mem.writeInt(u64, out[32..40], header.base_seq.raw(), .little);
        std.mem.writeInt(u64, out[40..48], header.records.raw(), .little);
        std.mem.writeInt(u32, out[48..52], wireInterval(header.interval), .little);
        std.mem.writeInt(u32, out[52..56], (if (header.times.rising) index_rising else 0) | (if (header.synced) index_synced else 0), .little);
        std.mem.writeInt(u64, out[56..64], (header.proof orelse values.beginning).raw(), .little);
        std.mem.writeInt(u32, out[64..68], header.last_checksum, .little);
        // 68..88 is spare, and is zero: a header with anything there is from
        // a version that says more than this one can read.
        std.mem.writeInt(u32, out[92..96], header.entries_checksum, .little);
        std.mem.writeInt(u32, out[88..92], checksumOf(&out), .little);
        return out;
    }

    /// CRC32C of the header, its own four bytes left out.
    fn checksumOf(raw: *const [index_header_len]u8) u32 {
        var checksum: Crc32c = .init;
        checksum.update(raw[0..88]);
        checksum.update(raw[92..96]);
        return checksum.final();
    }

    fn parse(raw: *const [index_header_len]u8) ?IndexHeader {
        if (!std.mem.eql(u8, raw[0..index_magic.len], index_magic)) return null;
        if (std.mem.readInt(u32, raw[88..92], .little) != checksumOf(raw)) return null;
        if (!std.mem.allEqual(u8, raw[68..88], 0)) return null;
        const flags = std.mem.readInt(u32, raw[52..56], .little);
        if (flags & ~(index_rising | index_synced) != 0) return null;
        const proof: Seq = .fromRaw(std.mem.readInt(u64, raw[56..64], .little));
        const highest: Time = .fromRaw(std.mem.readInt(i64, raw[24..32], .little));
        return .{
            .segment_bytes = .fromRaw(std.mem.readInt(u64, raw[8..16], .little)),
            .base_seq = .fromRaw(std.mem.readInt(u64, raw[32..40], .little)),
            .records = .fromRaw(std.mem.readInt(u64, raw[40..48], .little)),
            .times = .{
                .lowest = .fromRaw(std.mem.readInt(i64, raw[16..24], .little)),
                .highest = highest,
                .rising = flags & index_rising != 0,
                .last = highest,
            },
            .interval = .fromRaw(std.mem.readInt(u32, raw[48..52], .little)),
            .proof = if (proof == values.beginning) null else proof,
            .synced = flags & index_synced != 0,
            .last_checksum = std.mem.readInt(u32, raw[64..68], .little),
            .entries_checksum = std.mem.readInt(u32, raw[92..96], .little),
        };
    }
};

/// An index interval as the `u32` its header stores. `open` refuses an option
/// that does not fit, and a header read back is a `u32` already.
fn wireInterval(interval: Bytes) u32 {
    return aegis.int.cast(u32, interval.raw()) catch aegis.assert.never("open refuses an interval past u32 and a header holds one");
}

/// One entry: which record, where it is, and when it was.
const IndexEntry = struct {
    seq: Seq,
    offset: Bytes,
    at: Time,

    fn bytes(entry: IndexEntry) [index_entry_len]u8 {
        aegis.assert.invariant(entry.seq != values.beginning, "an index entry names a record");
        var out: [index_entry_len]u8 = undefined;
        std.mem.writeInt(u64, out[0..8], entry.seq.raw(), .little);
        std.mem.writeInt(u64, out[8..16], entry.offset.raw(), .little);
        std.mem.writeInt(i64, out[16..24], entry.at.raw(), .little);
        return out;
    }

    fn parse(raw: *const [index_entry_len]u8) IndexEntry {
        return .{
            .seq = .fromRaw(std.mem.readInt(u64, raw[0..8], .little)),
            .offset = .fromRaw(std.mem.readInt(u64, raw[8..16], .little)),
            .at = .fromRaw(std.mem.readInt(i64, raw[16..24], .little)),
        };
    }
};

/// An index being written: the active segment's, or one being rebuilt.
///
/// It decides which records get an entry, keeps the running checksum of the
/// ones it has written, and carries everything `sealIndex` needs at the end.
const Builder = struct {
    base_seq: Seq,
    interval: Bytes,
    entries: Records,
    checksum: Crc32c,
    last_offset: Bytes,
    /// `IndexHeader.proof`, of the records so far.
    proof: ?Seq,

    fn init(base_seq: Seq, interval: Bytes) Builder {
        aegis.assert.invariant(base_seq != values.beginning, "an index belongs to a segment, and a segment is named for a record");
        return .{
            .base_seq = base_seq,
            .interval = interval,
            .entries = .fromRaw(0),
            .checksum = .init,
            .last_offset = .fromRaw(0),
            .proof = null,
        };
    }

    /// Whether this record earns an entry. The first one in a segment always
    /// does, so a bisection always has somewhere to start.
    fn wants(builder: Builder, offset: Bytes) bool {
        if (builder.entries == values.no_records) return true;
        if (builder.interval == values.no_bytes) return true;
        const since = offset.sub(builder.last_offset) catch @panic("records are offered in the order they lie in the segment");
        return values.order(since, builder.interval) != .lt;
    }

    /// Offer the record `seq`, which starts at `offset`.
    fn record(
        builder: *Builder,
        writer: *Io.File.Writer,
        seq: Seq,
        offset: Bytes,
        at: Time,
    ) Io.Writer.Error!void {
        if (!builder.wants(offset)) return;
        const entry: IndexEntry = .{ .seq = seq, .offset = offset, .at = at };
        const raw = entry.bytes();
        try writer.interface.writeAll(&raw);
        builder.checksum.update(&raw);
        builder.entries = builder.entries.add(.fromRaw(1)) catch @panic("an index holds no more entries than its segment holds records");
        builder.last_offset = offset;
    }
};

/// A `Builder` and the writer it writes through, which is what a scan of a
/// segment is handed when it is building an index on the way.
const IndexSink = struct {
    builder: *Builder,
    writer: *Io.File.Writer,

    fn record(sink: *IndexSink, seq: Seq, offset: Bytes, at: Time) Io.Writer.Error!void {
        return sink.builder.record(sink.writer, seq, offset, at);
    }
};

/// What a usable index says about its segment.
const Indexed = struct {
    /// How many records the segment holds.
    count: Records,
    /// The sequence number of the last of them: the segment's first and
    /// `count` below, which the proof has checked is a number a record can
    /// carry. The one below the first when there are none.
    last_seq: Seq,
    /// How many records the index has an entry for, which is fewer unless
    /// there is one per record.
    entries: Records,
    /// Bytes of segment between entries, zero for one per record.
    interval: Bytes,
    /// The timestamps in it, or `Times.unknown` when the segment held a record
    /// whose `at` could not be read and there is therefore nothing to skip by.
    times: Times,
    /// `IndexHeader.proof`, `IndexHeader.synced` and
    /// `IndexHeader.last_checksum`.
    proof: ?Seq,
    synced: bool,
    last_checksum: u32,
};

const IndexProof = struct {
    segment_bytes: Bytes,
    base_seq: Seq,
    indexed: Indexed,
};

/// What a usable index says a segment holds, or null when the index is
/// missing, stale, written by an older version, or does not describe this
/// segment.
///
/// "Usable" is three facts agreeing: the header names this segment and the
/// length it currently has, and the checksum in the header is the checksum of
/// the entries that follow it. An index that agrees with all three was built
/// from exactly these bytes and nothing has changed since.
fn readIndex(log: *Self, io: Io, segment: Segment) Io.Cancelable!?Indexed {
    const file = (try log.holdIndex(io, segment.base_seq)) orelse return null;
    return readIndexFrom(io, file, segment);
}

fn readIndexFrom(io: Io, file: Io.File, segment: Segment) Io.Cancelable!?Indexed {
    const proof = (try proveIndexFrom(io, file)) orelse return null;
    if (proof.segment_bytes != segment.bytes) return null;
    if (proof.base_seq != segment.base_seq) return null;
    return proof.indexed;
}

pub fn proveIndexFrom(io: Io, file: Io.File) Io.Cancelable!?IndexProof {
    var raw: [index_header_len]u8 = undefined;
    const read_header = file.readPositionalAll(io, &raw, 0) catch |e| {
        try cancelOf(e);
        return null;
    };
    if (read_header != raw.len) return null;
    const header = IndexHeader.parse(&raw) orelse return null;

    const length = file.length(io) catch |e| {
        try cancelOf(e);
        return null;
    };
    if (length < index_header_len) return null;
    const body = length - index_header_len;
    if (body % index_entry_len != 0) return null;
    const entries: Records = .fromRaw(body / index_entry_len);
    if (entries == values.no_records and header.records != values.no_records) return null;
    if (values.order(entries, header.records) == .gt) return null;
    // The header is a cache's word: a record count that cannot start at this
    // segment's name is not one, nor is a proof outside the segment.
    const last_seq = values.lastOf(header.base_seq, header.records) orelse return null;
    if (header.proof) |first| if (first.compare(header.base_seq) == .lt or first.compare(last_seq) == .gt) return null;

    var checksum: Crc32c = .init;
    // A default 8 MiB segment has about 48 KiB of sparse entries. Read that
    // in one operation rather than in thirty-two 1.5 KiB pieces: proving an
    // index is CPU work once the file is warm, not a succession of syscalls.
    var buffer: [64 * 1024]u8 = undefined;
    var at: u64 = index_header_len;
    while (at < length) {
        const want: usize = @intCast(@min(buffer.len, length - at));
        const read = file.readPositionalAll(io, buffer[0..want], at) catch |e| {
            try cancelOf(e);
            return null;
        };
        if (read != want) return null;
        checksum.update(buffer[0..want]);
        at += want;
    }
    if (checksum.final() != header.entries_checksum) return null;
    return .{
        .segment_bytes = header.segment_bytes,
        .base_seq = header.base_seq,
        .indexed = .{
            .count = header.records,
            .last_seq = last_seq,
            .entries = entries,
            .interval = header.interval,
            .times = header.times,
            .proof = header.proof,
            .synced = header.synced,
            .last_checksum = header.last_checksum,
        },
    };
}

/// What a failed read comes to where the answer can do without it — an
/// index, which only saves a walk, or a file a clean open only inspects:
/// nothing, unless it was a cancel. A cancel is no failure of the read, and
/// taken as "no index" it was gone: the task went on, and waited on where it
/// meant to stop.
fn cancelOf(err: anyerror) Io.Cancelable!void {
    if (err == error.Canceled) return error.Canceled;
}

/// The entry at `slot` of a segment's index, read through an open handle.
/// A slot is a position among the entries, below the count the proof gave, so
/// the offset it names lies inside the file that count was measured from.
fn indexEntryAt(log: *Self, io: Io, file: Io.File, slot: u64) Io.Cancelable!?IndexEntry {
    log.index_reads += 1;
    var raw: [index_entry_len]u8 = undefined;
    const offset = index_header_len + slot * index_entry_len;
    const read = file.readPositionalAll(io, &raw, offset) catch |e| {
        try cancelOf(e);
        return null;
    };
    if (read != raw.len) return null;
    return IndexEntry.parse(&raw);
}

/// The slot of the last entry whose sequence number is at or below `seq`, or
/// null when the first entry is already past it.
fn bisectSeq(log: *Self, io: Io, file: Io.File, entries: Records, seq: Seq) Io.Cancelable!?u64 {
    var low: u64 = 0;
    var high: u64 = entries.raw();
    var found: ?u64 = null;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const entry = (try log.indexEntryAt(io, file, middle)) orelse return null;
        if (entry.seq.compare(seq) != .gt) {
            found = middle;
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    return found;
}

/// One segment's file, or its index, open.
const HeldFile = struct {
    base_seq: Seq,
    file: OwnedFile,
};

/// Let go of both handles being held: the files they are on may change.
fn releaseHeld(log: *Self, io: Io) void {
    log.releaseIndex(io);
    log.releaseSegment(io);
}

/// Let go of the segment's handle being held, if there is one.
fn releaseSegment(log: *Self, io: Io) void {
    if (log.held_segment) |*held| held.file.deinit(io);
    log.held_segment = null;
}

/// The open file of segment `base_seq`, opening it if the one being held is
/// another's.
fn holdSegment(log: *Self, io: Io, base_seq: Seq) Io.File.OpenError!Io.File {
    if (log.held_segment) |*held| {
        if (held.base_seq == base_seq) return held.file.borrow().*;
        log.releaseSegment(io);
    }
    const file = try log.dir.borrow().openFile(io, &segmentName(segment_extension, base_seq), .{});
    log.held_segment = .{ .base_seq = base_seq, .file = .init(file) };
    return log.held_segment.?.file.borrow().*;
}

/// Let go of the index handle being held, if there is one.
fn releaseIndex(log: *Self, io: Io) void {
    if (log.held_index) |*held| held.file.deinit(io);
    log.held_index = null;
}

/// The open index of a sealed segment, opening it if the one being held is
/// another segment's.
fn holdIndex(log: *Self, io: Io, base_seq: Seq) Io.Cancelable!?Io.File {
    if (log.held_index) |*held| {
        if (held.base_seq == base_seq) return held.file.borrow().*;
        log.releaseIndex(io);
    }
    log.index_opens += 1;
    const file = log.dir.borrow().openFile(io, &segmentName(index_extension, base_seq), .{}) catch |e| {
        try cancelOf(e);
        return null;
    };
    log.held_index = .{ .base_seq = base_seq, .file = .init(file) };
    return log.held_index.?.file.borrow().*;
}

/// What a sealed segment's index says, proved against the segment once.
///
/// The proof is what used to happen on every lookup. None of it can change
/// while this log holds the write lock and the segment is sealed, so it is
/// taken once and the answer kept on the segment.
///
/// Every scan is chosen under the journal's lock. `may_write` is false for
/// an independent walk: it uses an index already there and never builds one.
fn provenIndex(log: *Self, io: Io, at: usize, may_write: bool) Io.Cancelable!?Indexed {
    const segment = &log.segments.items[at];
    switch (segment.index) {
        .good => |indexed| return indexed,
        .none => return null,
        .unchecked => {},
    }
    if (try log.readIndex(io, segment.*)) |indexed| {
        segment.index = .{ .good = indexed };
        return indexed;
    }
    if (!may_write or log.options.access == .read) {
        // Left unchecked rather than refused: a walk that may not write has
        // not proved there is no index, only that it will not make one.
        if (!may_write) return null;
        segment.index = .none;
        return null;
    }
    log.rebuildIndex(io, segment.*) catch |e| {
        // a cancel is no proof there can be no index: the next walk tries
        try cancelOf(e);
        segment.index = .none;
        return null;
    };
    if (try log.readIndex(io, segment.*)) |indexed| {
        segment.index = .{ .good = indexed };
        return indexed;
    }
    segment.index = .none;
    return null;
}

/// The byte offset to start reading `seq` from, inside the segment at `at`,
/// or null when no usable index says.
///
/// It may be the offset of an earlier record: with one entry per
/// `index_interval_bytes` the answer is the entry before the record, and the
/// walk steps over what is between them. A null answer is never wrong — it
/// costs a walk from the segment's first record.
fn indexedOffset(log: *Self, io: Io, at: usize, seq: Seq, may_write: bool) Io.Cancelable!?Bytes {
    const segment = log.segments.items[at];
    if (seq.compare(segment.base_seq) != .gt or seq.compare(segment.last_seq) == .gt) return null;

    if (log.active) |*active| {
        if (at + 1 == log.segments.items.len) {
            // The live index: what has been appended is in the buffer or in
            // the file, so a flush is all it takes to read it back.
            active.index_writer.interface.flush() catch {
                if (active.index_writer.err) |e| try cancelOf(e);
                return null;
            };
            const slot = (try log.bisectSeq(io, active.index_file.borrow().*, active.builder.entries, seq)) orelse return null;
            const entry = (try log.indexEntryAt(io, active.index_file.borrow().*, slot)) orelse return null;
            return entry.offset;
        }
    }

    const indexed = (try log.provenIndex(io, at, may_write)) orelse return null;
    if (indexed.last_seq != segment.last_seq) return null;

    const file = (try log.holdIndex(io, segment.base_seq)) orelse return null;
    const slot = (try log.bisectSeq(io, file, indexed.entries, seq)) orelse return null;
    const entry = (try log.indexEntryAt(io, file, slot)) orelse return null;
    return entry.offset;
}

/// Build `<base>.idx` for a sealed segment by scanning it once, which is what
/// a missing or stale index costs and what it costs only once. The header is
/// written last, so an interrupted rebuild leaves an index that reads as stale
/// and is simply rebuilt again. A power cut may keep what is written here and
/// lose the cut to nothing before it, the end of the old file still behind the
/// new: the checksum over the entries runs to the end of the file, and refuses
/// that too.
fn rebuildIndex(log: *Self, io: Io, segment: Segment) OpenError!void {
    if (log.options.access == .read) return error.ReadOnly;
    log.releaseIndex(io);
    const file = try log.dir.borrow().createFile(io, &segmentName(index_extension, segment.base_seq), .{ .truncate = true });
    defer file.close(io);
    // A buffer of its own: `index_buf` is the active segment's, and holds the
    // entries of records committed since it was last flushed.
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    var builder: Builder = .init(segment.base_seq, log.options.index_interval_bytes);
    try writer.interface.writeAll(&placeholderHeader(segment.base_seq, log.options.index_interval_bytes));
    var sink: IndexSink = .{ .builder = &builder, .writer = &writer };
    const scanned = try log.scanSegment(io, segment, .sealed, &sink);
    try writer.interface.flush();
    try sealIndex(io, file, .{
        .segment_bytes = segment.bytes,
        .base_seq = segment.base_seq,
        .records = scanned.lines,
        .times = scanned.times,
        .interval = builder.interval,
        .proof = scanned.proof,
        .synced = false,
        .last_checksum = scanned.chain,
        .entries_checksum = builder.checksum.final(),
    }, log.options.sync, log.options.blocking);
    log.releaseIndex(io);
}

/// The header an index carries while it is being filled: no segment length,
/// so it reads as stale until it is sealed.
fn placeholderHeader(base_seq: Seq, interval: Bytes) [index_header_len]u8 {
    const header: IndexHeader = .{
        .segment_bytes = .fromRaw(0),
        .base_seq = base_seq,
        .records = .fromRaw(0),
        .times = .unknown,
        .interval = interval,
        .proof = null,
        .synced = false,
        .last_checksum = 0,
        .entries_checksum = 0,
    };
    return header.bytes();
}

/// Stamp a finished index with everything that proves it and make it durable,
/// which is what turns it from a cache being filled into one a later process
/// may take.
fn sealIndex(io: Io, file: Io.File, header: IndexHeader, sync: Sync, blocking: ?*airlock.Blocking) SealError!void {
    try file.writePositionalAll(io, &header.bytes(), 0);
    // Under `.never` the log itself is not asked to reach the drive, and a
    // seal that outlives its segment is one the next open checks against the
    // segment and rebuilds; so the index is held to the log's own level.
    if (sync != .never) _ = try syncFile(io, blocking, file, .full);
}

/// The active segment's index, reopened for appending, when the one on the
/// disk was sealed against exactly the bytes the segment now holds.
const Resumed = struct {
    file: OwnedFile,
    writer: Io.File.Writer,
    indexed: Indexed,
    builder: Builder,
};

/// How long an index file with `entries` entries is.
fn indexFileLength(entries: Records) ?Bytes {
    const filled = Bytes.fromRaw(index_entry_len).mul(entries.raw()) catch return null;
    return Bytes.fromRaw(index_header_len).add(filled) catch null;
}

/// Carry on the index a clean close left, `indexed`, which describes this
/// segment at this length, so that opening a log costs no scan at all. Null
/// for one that cannot be carried on, as one with another interval cannot.
///
/// Its header is left as it is. It outdates itself: the first record appended
/// makes the segment longer than the header says, and a crash from there on
/// leaves an index that reads as stale and is rebuilt.
fn resumeIndex(log: *Self, io: Io, segment: Segment, indexed: Indexed) OpenError!?Resumed {
    if (indexed.interval != log.options.index_interval_bytes) return null;

    // The running checksum has to carry on from the entries already there,
    // and the bisection has to know where the last one sits.
    const held = (try log.holdIndex(io, segment.base_seq)) orelse return null;
    var builder: Builder = .init(segment.base_seq, indexed.interval);
    builder.entries = indexed.entries;
    builder.proof = indexed.proof;
    // The entries are as many as the proof counted from this file's length,
    // so the last slot and the length they fill are inside it.
    if (indexed.entries != values.no_records) {
        const last_slot = indexed.entries.sub(.fromRaw(1)) catch return null;
        const last = (try log.indexEntryAt(io, held, last_slot.raw())) orelse return null;
        // An entry names where a record starts, which is inside the segment;
        // the checksum over the entries says they are the ones written, not that
        // they are true of these bytes.
        if (!values.below(last.offset, segment.bytes)) return null;
        builder.last_offset = last.offset;
    }
    const length = indexFileLength(indexed.entries) orelse return null;
    {
        var buffer: [64 * index_entry_len]u8 = undefined;
        var at: Bytes = .fromRaw(index_header_len);
        while (at.compare(length) == .lt) {
            const left = length.sub(at) catch aegis.assert.never("the reads end at the index's length");
            const want: usize = @intCast(@min(buffer.len, left.raw())); // safe: at most the buffer's length.
            const read = held.readPositionalAll(io, buffer[0..want], at.raw()) catch |e| {
                try cancelOf(e);
                return null;
            };
            if (read != want) return null;
            builder.checksum.update(buffer[0..want]);
            at = at.add(.fromRaw(want)) catch aegis.assert.never("the reads end at the index's length");
        }
    }
    log.releaseIndex(io);

    const file = log.dir.borrow().createFile(io, &segmentName(index_extension, segment.base_seq), .{
        .read = true,
        .truncate = false,
    }) catch |e| {
        try cancelOf(e);
        return null;
    };
    var returned = false;
    defer if (!returned) file.close(io);
    // The header stays: it says that the segment was synced at this length,
    // which an open that is refused, or a process killed before it appends,
    // must not lose. The first record appended makes it stale.
    var writer = file.writer(io, log.index_buf);
    writer.pos = length.raw();
    returned = true;
    return .{ .file = .init(file), .writer = writer, .indexed = indexed, .builder = builder };
}

//========================================================================
// Reading.
//========================================================================

/// One line read back, and whether the newline that should end it was there.
const Line = struct {
    /// Owned by the caller.
    bytes: []u8,
    terminated: bool,

    /// The bytes as read, for a reader to answer for.
    fn unparsed(line: Line) Unparsed {
        return .init(line.bytes);
    }
};

fn fileLength(log: *Self, io: Io, name: []const u8) OpenError!Bytes {
    const file = try log.dir.borrow().openFile(io, name, .{});
    defer file.close(io);
    return .fromRaw(try file.length(io));
}

/// The line of segment `base_seq` that begins at `offset`, owned by the
/// caller and freed with the log's allocator; null when no segment has that
/// name, or the segment ends before a whole line does. The segment's file is
/// kept open for the next one.
pub fn lineOf(log: *Self, io: Io, base_seq: Seq, offset: Bytes) OpenError!?[]u8 {
    const at = log.segmentIndex(base_seq) orelse return null;
    const line = try log.lineAtFrom(io, try log.holdSegment(io, base_seq), log.segments.items[at], offset);
    if (!line.terminated) {
        log.gpa.free(line.bytes);
        return null;
    }
    return line.bytes;
}

/// The line beginning at `offset`, read through strand's line layer in
/// bounded steps rather than by taking the segment into memory.
fn lineAt(log: *Self, io: Io, segment: Segment, offset: Bytes) OpenError!Line {
    const file = try log.dir.borrow().openFile(io, &segmentName(segment_extension, segment.base_seq), .{});
    defer file.close(io);

    return log.lineAtFrom(io, file, segment, offset);
}

fn lineAtFrom(log: *Self, io: Io, file: Io.File, segment: Segment, offset: Bytes) OpenError!Line {
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &.{});
    try reader.seekTo(offset.raw());
    const remaining = segment.bytes.sub(offset) catch values.no_bytes;
    var bounded = reader.interface.limited(.limited64(remaining.raw()), &buffer);
    // Unbounded, as a line read here always was: what it is for is decided
    // by whoever asked for it.
    var lines: strand.jsonl.LineReader = .resumeAt(log.gpa, &bounded.interface, .{ .offset = offset.raw() }, framing(std.math.maxInt(usize)));
    defer lines.deinit();
    const line = (lines.next() catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.OutOfMemory => return error.OutOfMemory,
        error.LineTooLong, error.ControlByte, error.MissingSeparator => aegis.assert.never("the framing rejects no control byte, has no separator and bounds no line"),
    }) orelse return .{ .bytes = try log.gpa.alloc(u8, 0), .terminated = false };
    return .{ .bytes = try log.gpa.dupe(u8, line.line), .terminated = true };
}

/// The last line of a segment, read backwards by strand's `Tail` a block at
/// a time from where the segment's records end, so that the cost is the
/// size of one record rather than of the segment. `terminated` says whether
/// the segment ends with the newline that ends a record.
fn lastLine(log: *Self, io: Io, segment: Segment) OpenError!Line {
    const file = try log.dir.borrow().openFile(io, &segmentName(segment_extension, segment.base_seq), .{});
    defer file.close(io);

    return log.lastLineFrom(io, file, segment);
}

fn lastLineFrom(log: *Self, io: Io, file: Io.File, segment: Segment) OpenError!Line {
    const final = segment.bytes.sub(.fromRaw(1)) catch return .{ .bytes = try log.gpa.alloc(u8, 0), .terminated = false };
    var last: [1]u8 = undefined;
    const terminated = try file.readPositionalAll(io, &last, final.raw()) == 1 and last[0] == '\n';
    var reader = file.reader(io, &.{});
    var tail: strand.jsonl.Tail(strand.json.Raw) = try .init(log.gpa, &reader, .{
        .end = segment.bytes.raw(),
        .max_line_bytes = .fromRaw(std.math.maxInt(usize)),
        .skip_blank = false,
        .reject_control_bytes = false,
        .skip_bom = false,
        .crlf = false,
        .block_bytes = .literal("4KiB"),
    });
    defer tail.deinit();
    const line = (tail.prevRaw() catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.SeekFailed => return reader.seek_err.?,
        error.Truncated => return error.TruncatedRecord,
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        error.MalformedLine, error.ControlByte, error.MissingSeparator, error.LineTooLong => aegis.assert.never("a raw tail parses nothing, rejects no control byte, has no separator and bounds no line"),
    }) orelse return .{ .bytes = try log.gpa.alloc(u8, 0), .terminated = terminated };
    return .{ .bytes = try log.gpa.dupe(u8, line.line), .terminated = terminated };
}

/// The two members of a line the segment layer reads — where the record sits
/// in the sequence, and when the caller said it happened — and the checksum
/// the line ends with, which the next record carries as its back-link.
const Envelope = struct {
    seq: Seq,
    /// Null when the line carries no `at`, or one that is not an integer. Such
    /// a record is one the journal above will refuse; here it only means there
    /// is no timestamp to index it by.
    at: ?Time,
    /// Null when the line carries none.
    c: ?u32,
};

/// The members of a line the envelope reads, or null when the line is no
/// record (`envelope.read`).
fn fieldsOf(gpa: Allocator, text: Unparsed) Allocator.Error!?envelopes.Fields {
    return text.parse(gpa, envelopes.read) catch |err| switch (err) {
        error.NotRecord => null,
        error.OutOfMemory => |e| return e,
    };
}

/// A line's `seq`, `at` and `c`, or null when the line is not an object
/// carrying a sequence number at all.
fn envelopeOf(gpa: Allocator, text: Unparsed) Allocator.Error!?Envelope {
    return envelopeFrom(try fieldsOf(gpa, text) orelse return null);
}

fn envelopeFrom(fields: envelopes.Fields) ?Envelope {
    const found = fields.stamp() orelse return null;
    return .{ .seq = found.seq, .at = found.at, .c = if (fields.trailer) |t| t.c else null };
}

/// A record's place and checksum, its line proved to be what was written.
const Proven = struct { seq: Seq, c: u32 };

/// Read a line whose numbers decide which segments stand: its checksum is
/// checked before either is taken from it.
fn provenRecord(gpa: Allocator, text: Unparsed) (Allocator.Error || error{ CorruptRecord, ChecksumMismatch })!Proven {
    const fields = try fieldsOf(gpa, text) orelse return error.CorruptRecord;
    const found = fields.stamp() orelse return error.CorruptRecord;
    const trailer = fields.trailer orelse return error.CorruptRecord;
    if (Crc32c.hash(trailer.covered) != trailer.sum) return error.ChecksumMismatch;
    return .{ .seq = found.seq, .c = trailer.c };
}

const Scanned = struct {
    /// Complete, newline-terminated lines seen.
    lines: Records,
    /// Bytes up to and including the last newline.
    complete_bytes: Bytes,
    /// How much of what follows the last newline was written by somebody:
    /// the bytes up to the last one that is not zero. Zero when the tail is
    /// all zeros, which is space a writer reserved and never filled, not a
    /// record it did not finish.
    partial_bytes: Bytes,
    /// The lowest and highest `at` over those lines, and `Times.unknown` when
    /// one of them did not carry a readable one.
    times: Times,
    /// The checksum of the last complete record, which the next one carries
    /// as its back-link. The segment header's `root` when there are none.
    chain: u32,
    /// `IndexHeader.proof`, of the whole records.
    proof: ?Seq = null,
    /// What is wrong with the first line that is no hole, is not whole, and
    /// has a whole record after it.
    damage: ?error{ CorruptRecord, ChecksumMismatch } = null,
    /// Where the records start: the length of the header line.
    header_bytes: Bytes,
    /// How the segment ends, which is asked of the newest one: every other
    /// was synced whole before the one after it was named.
    end: End = .whole,

    /// The segment as it was at a line of it: what is left when it is cut
    /// there.
    const At = struct { lines: Records, complete_bytes: Bytes, chain: u32 };

    /// What a commit that did not finish leaves (docs/design.md, "What an
    /// unfinished commit leaves, and what an open drops").
    const End = union(enum) {
        /// At a line that is whole, or at damage that no cut would mend and
        /// a read refuses. `partial_bytes` may follow it.
        whole,
        /// Inside an atomic batch whose last record is not there: where the
        /// batch began. A writer may be part-way through it.
        unfinished: At,
        /// With a hole, a line with a zero byte in it, that nothing after it
        /// proves was ever synced: where the commit it is in began.
        holed: At,
        /// With one line that reads as a record and is not the one its
        /// checksum was taken of, the last in the file: as for a hole.
        torn: At,
        /// With something to cut, and damage a power cut does not leave
        /// before the cut or proof after it that the place was synced.
        damaged: error{ CorruptRecord, ChecksumMismatch },
    };

    /// Refuse a segment with anything at its end that an open would cut.
    fn uncut(scanned: Scanned) error{ TruncatedRecord, CorruptRecord, ChecksumMismatch }!void {
        switch (scanned.end) {
            .whole => if (scanned.partial_bytes != values.no_bytes) return error.TruncatedRecord,
            .unfinished => return error.TruncatedRecord,
            .holed => return error.CorruptRecord,
            .torn => return error.ChecksumMismatch,
            .damaged => |err| return err,
        }
    }

    /// The segment as everybody but a writer that may drop the end of it
    /// reads it: without an atomic batch still being written, and refused
    /// where a commit was cut short.
    fn settled(scanned: Scanned) error{ CorruptRecord, ChecksumMismatch }!Scanned {
        switch (scanned.end) {
            .whole => return scanned,
            .unfinished => |at| {
                // `times` still spans the batch; a wider range skips nothing
                // it should not.
                var before = scanned;
                before.lines = at.lines;
                before.complete_bytes = at.complete_bytes;
                before.chain = at.chain;
                before.end = .whole;
                return before;
            },
            .holed => return error.CorruptRecord,
            .torn => return error.ChecksumMismatch,
            .damaged => |err| return err,
        }
    }
};

/// The end of a segment as its lines are read in order: which one a cut
/// would be at, and whether anything forbids it.
const Ending = struct {
    /// The segment's first record.
    base: Seq,
    /// The atomic batch the whole records seen last are in, and the segment
    /// as it was before it.
    batch: ?struct { last: Seq, before: Scanned.At } = null,
    /// The first hole, and what was wrong with the line before it.
    hole: ?struct { seq: Seq, at: Scanned.At, behind: ?Damage } = null,
    /// Whether a whole record after the hole says its place was synced.
    proved: bool = false,
    /// The lines no whole record has followed yet that are not whole and
    /// hold no zero byte, which no power cut leaves.
    unwhole: ?struct { at: Scanned.At, damage: Damage, alone: bool } = null,
    /// `Scanned.damage`: the first of those lines, once a whole one followed.
    damage: ?Damage = null,
    /// `Scanned.proof`. A stub has lost what its record said, and says nothing.
    proof: ?Seq = null,

    const Damage = error{ CorruptRecord, ChecksumMismatch };

    /// One more line, null for one too long to be a record: `seq` is the
    /// record that belongs there and `at` the segment before it.
    fn line(ending: *Ending, text: ?Unparsed, fields: ?envelopes.Fields, seq: Seq, at: Scanned.At) void {
        // A cut inside an atomic batch goes back to the batch's first record.
        const from = if (ending.batch) |b| b.before else at;
        const judged = judge(text, fields);
        if (judged == .whole and !judged.whole.unsynced_before and !judged.whole.removed) {
            // A compaction can have kept only the end of an atomic batch, and
            // a proof is a record of the segment.
            const first = commitOf(judged.whole);
            ending.proof = if (first.compare(ending.base) == .lt) ending.base else first;
        }
        if (ending.hole) |hole| {
            // What is between the hole and here was written after it, so
            // only what a record says of the hole itself counts.
            if (judged == .whole and !judged.whole.unsynced_before and hole.seq.compare(commitOf(judged.whole)) == .lt) ending.proved = true;
            return;
        }
        switch (judged) {
            .holed => ending.hole = .{ .seq = seq, .at = from, .behind = if (ending.unwhole) |u| u.damage else null },
            .damaged => |damage| ending.unwhole = if (ending.unwhole) |u|
                .{ .at = u.at, .damage = u.damage, .alone = false }
            else
                .{ .at = from, .damage = damage, .alone = true },
            .whole => |head| {
                if (ending.unwhole) |u| if (ending.damage == null) {
                    ending.damage = u.damage;
                };
                ending.unwhole = null;
                const in = head.batch orelse {
                    ending.batch = null;
                    return;
                };
                if (head.seq == in.last) {
                    ending.batch = null;
                } else if (ending.batch == null or ending.batch.?.last != in.last) {
                    ending.batch = .{ .last = in.last, .before = at };
                }
            },
        }
    }

    /// The first record of the commit `head` was written in.
    fn commitOf(head: envelopes.Head) Seq {
        return if (head.batch) |b| b.first else head.seq;
    }

    const Judged = union(enum) { whole: envelopes.Head, holed, damaged: Damage };

    fn judge(text: ?Unparsed, fields: ?envelopes.Fields) Judged {
        // A record this package writes holds no zero byte: JSON escapes
        // every control character. A page that was never written is zeros.
        const bytes = (text orelse return .holed).readForParse();
        if (std.mem.findScalar(u8, bytes, 0) != null) return .holed;
        const members = fields orelse return .{ .damaged = error.CorruptRecord };
        const trailer = members.trailer orelse return .{ .damaged = error.CorruptRecord };
        if (Crc32c.hash(trailer.covered) != trailer.sum) return .{ .damaged = error.ChecksumMismatch };
        return .{ .whole = members.head() catch return .{ .damaged = error.CorruptRecord } };
    }

    /// How the segment ends, `partial` bytes after its last newline.
    fn end(ending: Ending, partial: Bytes) Scanned.End {
        if (ending.hole) |hole| {
            if (ending.proved) return .{ .damaged = error.CorruptRecord };
            if (hole.behind) |damage| return .{ .damaged = damage };
            return .{ .holed = hole.at };
        }
        if (ending.unwhole) |u| {
            const last = u.alone and partial == values.no_bytes;
            if (last and u.damage == error.ChecksumMismatch) return .{ .torn = u.at };
            // Damage and nothing to cut is a read's to refuse.
            if (last and ending.batch == null) return .whole;
            return .{ .damaged = u.damage };
        }
        if (ending.batch) |b| return .{ .unfinished = b.before };
        return .whole;
    }
};

/// How a segment's lines are framed by strand's `LineReader`: at a `\n`
/// alone, every byte before it kept — a `\r`, a control byte, a mark at the
/// start are bytes of the record the checksum covers, not the line layer's
/// to judge — nothing skipped, and a final line with no `\n` after it not a
/// line (`LineReader.unfinished` says there was one).
fn framing(max_line_bytes: usize) strand.jsonl.LineReader.Options {
    return .{
        .max_line_bytes = .fromRaw(max_line_bytes),
        .skip_blank = false,
        .reject_control_bytes = false,
        .require_terminator = true,
        .skip_bom = false,
        .crlf = false,
    };
}

/// Every streamed read needs storage for at least one byte of lookahead.
/// Copies need a nonempty block to make progress too. Keep that requirement
/// here, wherever the configured buffer is allocated.
fn allocateReadBuffer(log: *const Self) Allocator.Error![]u8 {
    return log.gpa.alloc(u8, @max(try values.memory(log.options.read_buffer_size), 1));
}

/// Walk a segment's lines, optionally writing each line's offset and
/// timestamp to an index being built. Memory is one read buffer and one line:
/// nothing grows with the segment.
///
/// `.newest` may hold a commit that did not finish, and a hole in one can take
/// newlines with it: a line there too long to be a record is a hole when it
/// has a zero byte in it. In a `.sealed` one it is refused.
fn scanSegment(log: *Self, io: Io, segment: Segment, place: enum { sealed, newest }, index: ?*IndexSink) OpenError!Scanned {
    log.segment_scans += 1;
    var scanned: Scanned = .{
        .lines = values.no_records,
        .complete_bytes = values.no_bytes,
        .partial_bytes = values.no_bytes,
        .times = .unknown,
        .chain = 0,
        .header_bytes = values.no_bytes,
    };
    if (segment.bytes == values.no_bytes) return scanned;

    const file = try log.dir.borrow().openFile(io, &segmentName(segment_extension, segment.base_seq), .{});
    defer file.close(io);
    const buffer = try log.allocateReadBuffer();
    defer log.gpa.free(buffer);

    // The segment is what `segment.bytes` says it is, whatever the file
    // runs on into after it.
    var reader = file.reader(io, &.{});
    var bounded = reader.interface.limited(.limited64(segment.bytes.raw()), buffer);
    var lines: strand.jsonl.LineReader = .init(log.gpa, &bounded.interface, framing(values.limit(log.options.max_record_bytes)));
    defer lines.deinit();

    var at_header = true;
    var timed = true;
    var ending: Ending = .{ .base = segment.base_seq };
    while (true) {
        // A segment read through a buffer reads the file once a buffer:
        // a cancel is taken at each line, not only at those reads.
        try io.checkCancel();
        var start: Bytes = undefined;
        var end: Bytes = undefined;
        // Null for a line too long to be a record, with a hole in it.
        var text: ?Unparsed = null;
        if (lines.next()) |next| {
            const line = next orelse break;
            start = .fromRaw(line.offset);
            end = values.plus(start, .fromRaw(line.line.len + 1));
            text = .init(line.line);
        } else |err| switch (err) {
            // Past what a record may be, and the segment ends inside it: the
            // tail after the last newline, measured below.
            error.LineTooLong => {
                if (lines.unfinished) break;
                if (place == .sealed) return error.RecordTooLarge;
                if (at_header) return error.UnsupportedFormat;
                start = .fromRaw(lines.offset);
                end = try holeEnd(io, file, start, segment.bytes) orelse return error.RecordTooLarge;
            },
            error.ReadFailed => return reader.err.?,
            error.OutOfMemory => return error.OutOfMemory,
            error.ControlByte, error.MissingSeparator => aegis.assert.never("the framing rejects no control byte and has no separator"),
        }
        if (at_header) {
            // The first line says what format the rest of the file is in
            // and what the first record's back-link has to be. A file
            // whose first line is not one is refused rather than read.
            const header = try text.?.parse({}, parseSegmentHeader);
            if (!readable(header.version) or header.base_seq != segment.base_seq) {
                return error.UnsupportedFormat;
            }
            scanned.chain = header.root;
            scanned.header_bytes = end;
            at_header = false;
        } else {
            // Each line is read once, for everything the scan asks of it.
            const fields = if (text) |bytes| try fieldsOf(log.gpa, bytes) else null;
            const found = if (fields) |members| envelopeFrom(members) else null;
            const seq = values.advance(segment.base_seq, scanned.lines) catch return error.CorruptRecord;
            ending.line(text, fields, seq, .{ .lines = scanned.lines, .complete_bytes = scanned.complete_bytes, .chain = scanned.chain });
            const at: ?Time = if (found) |envelope| envelope.at else null;
            if (at) |stamp| scanned.times.widen(stamp) else {
                timed = false;
            }
            if (found) |envelope| {
                if (envelope.c) |value| scanned.chain = value;
            }
            if (index) |sink| try sink.record(seq, start, at orelse .fromRaw(0));
            scanned.lines = values.plus(scanned.lines, .fromRaw(1));
        }
        scanned.complete_bytes = end;
    }
    // What is left after the last newline: how much of it somebody wrote,
    // up to the last byte that is not zero. A record this package writes
    // can hold no zero byte -- JSON escapes every control character --
    // so a run of zeros at the end of a segment is space that was reserved
    // and never written into, and the writer simply carries on there.
    scanned.partial_bytes = try writtenBetween(io, file, scanned.complete_bytes, segment.bytes);
    scanned.end = ending.end(scanned.partial_bytes);
    scanned.proof = ending.proof;
    scanned.damage = ending.damage;
    // One record with no readable timestamp and the pair says nothing, because
    // a range that does not cover every record cannot be used to skip one.
    if (!timed) scanned.times = .unknown;
    return scanned;
}

/// Where the line of `file` that begins at `from` ends, its newline included,
/// when it has a zero byte in it, and null when it has none: a block at a time,
/// since the line is longer than a record may be.
fn holeEnd(io: Io, file: Io.File, from: Bytes, to: Bytes) OpenError!?Bytes {
    var block: [16 * 1024]u8 = undefined;
    var holed = false;
    var at = from;
    while (values.below(at, to)) {
        const want = @min(block.len, values.limit(values.minus(to, at)));
        const read = try file.readPositionalAll(io, block[0..want], at.raw());
        if (read == 0) break;
        const newline = std.mem.findScalar(u8, block[0..read], '\n');
        const line = block[0 .. newline orelse read];
        if (std.mem.findScalar(u8, line, 0) != null) holed = true;
        if (newline) |n| return if (holed) values.plus(at, .fromRaw(n + 1)) else null;
        at = values.plus(at, .fromRaw(read));
    }
    return null;
}

/// How many of the bytes of `file` from `from` to `to` somebody wrote: up to
/// and including the last one that is not zero. Read a block at a time,
/// since what is there may be a reservation of any size.
fn writtenBetween(io: Io, file: Io.File, from: Bytes, to: Bytes) OpenError!Bytes {
    var block: [16 * 1024]u8 = undefined;
    var written = values.no_bytes;
    var at = from;
    while (values.below(at, to)) {
        const want = @min(block.len, values.limit(values.minus(to, at)));
        const read = try file.readPositionalAll(io, block[0..want], at.raw());
        if (read == 0) break;
        var last = read;
        while (last > 0 and block[last - 1] == 0) last -= 1;
        if (last != 0) written = values.plus(values.minus(at, from), .fromRaw(last));
        at = values.plus(at, .fromRaw(read));
    }
    return written;
}

/// A walk over the log's lines from some sequence number onward, holding one
/// read buffer and one line at a time plus two integers per segment it visits.
///
/// The segments it will visit are decided when it is made, so a `compact` or a
/// `dropSegmentsBefore` running beside it may leave it reading a file that has
/// been replaced; it answers with an error rather than with wrong records.
pub const Scan = struct {
    /// A segment's header, crossed. `after_gap`: segments before it were left
    /// out (`Window`), or the rest of the one before it was, so its first
    /// record has nothing before it to be checked against.
    pub const Boundary = struct { base_seq: Seq, root: u32, after_gap: bool = false };

    /// What the scan knows of a segment still to walk.
    pub const Kept = struct {
        /// Its records' times rose when the scan was chosen, and no record
        /// can be added to it while the scan reads it.
        rising: bool = false,
        /// What `Boundary.after_gap` says at its header.
        after_gap: bool = false,
    };

    /// The limit of a segment a reader beside a writer walks to the end of.
    const no_limit: Bytes = .fromRaw(std.math.maxInt(u64));

    gpa: Allocator,
    /// The log's directory, which the log closes.
    dir: aegis.own.Unowned(Io.Dir),
    /// The base sequence numbers of the segments still to walk, oldest first.
    bases: []Seq,
    /// Allocated storage retained when a scan is armed again.
    bases_storage: []Seq,
    /// How far into each of them the records go. A writer knows that exactly;
    /// a reader beside one does not, and walks to the end of the file and
    /// stops at the first line the writer has not finished.
    limits: []Bytes,
    limits_storage: []Bytes,
    marks: []Kept,
    marks_storage: []Kept,
    at: usize,
    file: ?OwnedFile,
    reader: Io.File.Reader,
    buffer: []u8,
    /// strand's line layer over `reader`, framing the lines of whichever
    /// segment is open (`framing`). A line whole in `buffer` is handed back
    /// where it lies; one that straddles a refill is copied into its line
    /// buffer.
    lines: strand.jsonl.LineReader,
    /// Where in the current segment the next line starts.
    position: Bytes,
    /// Where the line `next` last returned started.
    line_start: Bytes,
    /// Whether the next line is the one that says what the file is.
    at_header: bool,
    /// The header crossed immediately before the next returned record.
    boundary: ?Boundary,
    /// How long a line may be before it is not a record. A segment with no
    /// newline left in it would otherwise be read into memory whole.
    max_record_bytes: usize,
    /// Whether an unterminated final line in the newest segment is the end of
    /// the walk rather than damage — true for a reader beside a live writer.
    tolerate_partial_tail: bool,

    fn assertValid(scan: *const Scan) void {
        aegis.assert.invariant(scan.bases.len == scan.limits.len, "scan.bases.len == scan.limits.len");
        aegis.assert.invariant(scan.bases.len <= scan.bases_storage.len, "scan.bases.len <= scan.bases_storage.len");
        aegis.assert.invariant(scan.limits.len <= scan.limits_storage.len, "scan.limits.len <= scan.limits_storage.len");
        aegis.assert.invariant(scan.marks.len == scan.bases.len, "scan.marks.len == scan.bases.len");
        aegis.assert.invariant(scan.marks.len <= scan.marks_storage.len, "scan.marks.len <= scan.marks_storage.len");
        aegis.assert.invariant(scan.at <= scan.bases.len, "scan.at <= scan.bases.len");
    }

    pub fn deinit(scan: *Scan, io: Io) void {
        scan.assertValid();
        if (scan.file) |*file| file.deinit(io);
        scan.lines.deinit();
        scan.gpa.free(scan.buffer);
        scan.gpa.free(scan.bases_storage);
        scan.gpa.free(scan.limits_storage);
        scan.gpa.free(scan.marks_storage);
        scan.* = undefined;
    }

    pub fn takeBoundary(scan: *Scan) ?Boundary {
        const boundary = scan.boundary;
        scan.boundary = null;
        return boundary;
    }

    /// Point this scan at a new set of segments, retaining its read buffer,
    /// line buffer and segment storage for the next pass.
    fn rearmOver(scan: *Scan, io: Io, segments: []const Segment, position: Bytes, unbounded: bool, window: ?Window) ScanError!void {
        if (segments.len > scan.bases_storage.len) {
            scan.bases_storage = try scan.gpa.realloc(scan.bases_storage, segments.len);
        }
        if (segments.len > scan.limits_storage.len) {
            scan.limits_storage = try scan.gpa.realloc(scan.limits_storage, segments.len);
        }
        if (segments.len > scan.marks_storage.len) {
            scan.marks_storage = try scan.gpa.realloc(scan.marks_storage, segments.len);
        }
        if (scan.file) |*file| file.deinit(io);
        scan.file = null;
        const start = scan.fill(segments, position, unbounded, window);
        scan.at = 0;
        scan.position = start;
        scan.at_header = false;
        scan.boundary = null;
        scan.lines.reset(.{ .offset = start.raw() });
        scan.assertValid();
    }

    /// Points the scan's storage, which holds `segments.len`, at `segments`:
    /// those `window` misses left out, the next one kept marked as after a
    /// gap. Returns where the walk starts in the first one kept: `position`
    /// when that is the first of `segments`, else its beginning. The newest
    /// segment of a scan that reads past the inventory is kept and never
    /// marked rising: a writer may add to it while the scan reads.
    fn fill(scan: *Scan, segments: []const Segment, position: Bytes, unbounded: bool, window: ?Window) Bytes {
        var kept: usize = 0;
        var gap = false;
        var start = position;
        for (segments, 0..) |segment, i| {
            const growing = unbounded and i + 1 == segments.len;
            if (window) |chosen| if (!growing and chosen.misses(segment.times)) {
                gap = true;
                if (i == 0) start = values.no_bytes;
                continue;
            };
            scan.bases_storage[kept] = segment.base_seq;
            scan.limits_storage[kept] = if (unbounded) no_limit else segment.bytes;
            scan.marks_storage[kept] = .{ .rising = !growing and segment.times.known() and segment.times.rising, .after_gap = gap };
            gap = false;
            kept += 1;
        }
        scan.bases = scan.bases_storage[0..kept];
        scan.limits = scan.limits_storage[0..kept];
        scan.marks = scan.marks_storage[0..kept];
        return start;
    }

    /// Leaves the rest of the segment being walked. The next line is the next
    /// segment's header, which says the walk takes the chain up there.
    pub fn skipRest(scan: *Scan, io: Io) void {
        scan.nextSegment(io);
        if (scan.at < scan.marks.len) scan.marks[scan.at].after_gap = true;
    }

    /// Whether the segment being walked had rising times when the scan was
    /// chosen, so nothing after a record past a moment is at or before it.
    pub fn rising(scan: *const Scan) bool {
        return scan.at < scan.marks.len and scan.marks[scan.at].rising;
    }

    fn nextSegment(scan: *Scan, io: Io) void {
        if (scan.file) |*file| file.deinit(io);
        scan.file = null;
        scan.at += 1;
        scan.position = values.no_bytes;
    }

    /// The next line, or null at the end of the log. The bytes are valid until
    /// the next call to `next` or to `deinit`.
    pub fn next(scan: *Scan, io: Io) ScanError!?Unparsed {
        scan.assertValid();
        defer scan.assertValid();
        while (true) {
            if (scan.at >= scan.bases.len) return null;
            // Past the records of this segment: what follows them is space a
            // writer reserved and has not filled, not a record.
            if (!values.below(scan.position, scan.limits[scan.at])) {
                scan.nextSegment(io);
                continue;
            }
            if (scan.file == null) {
                const file = try scan.dir.get().openFile(io, &segmentName(segment_extension, scan.bases[scan.at]), .{});
                scan.file = .init(file);
                scan.reader = file.reader(io, scan.buffer);
                if (scan.position != values.no_bytes) try scan.reader.seekTo(scan.position.raw());
                scan.at_header = scan.position == values.no_bytes;
                scan.lines.reset(.{ .offset = scan.position.raw() });
            }
            // The walk may have been moved since the last line; the reader
            // it reads through is the one in it now.
            scan.lines.input = &scan.reader.interface;
            const newest = scan.at + 1 == scan.bases.len;
            const line = (scan.lines.next() catch |err| switch (err) {
                error.ReadFailed => return scan.reader.err.?,
                error.OutOfMemory => return error.OutOfMemory,
                error.LineTooLong => {
                    // A live writer may have reserved far more than one
                    // record of zero-filled space. JSON emitted here contains
                    // no zero byte, so a zero in what a record may be of the
                    // line marks unwritten tail, not an oversized record.
                    if (newest and scan.tolerate_partial_tail and
                        try scan.zeroIn(io, .fromRaw(scan.lines.recordStart().offset)))
                    {
                        return null;
                    }
                    return error.RecordTooLarge;
                },
                error.ControlByte, error.MissingSeparator => aegis.assert.never("the framing rejects no control byte and has no separator"),
            }) orelse {
                // No newline, and bytes before the end of the file: a record
                // the writer has not finished, which for a reader beside it
                // is the end of the log, and anywhere else is damage. A
                // writer in another process may have appended since, which
                // the line layer tells from a newline by the byte itself.
                if (scan.lines.unfinished) {
                    if (newest and scan.tolerate_partial_tail) return null;
                    return error.TruncatedRecord;
                }
                scan.nextSegment(io);
                continue;
            };
            scan.line_start = .fromRaw(line.offset);
            scan.position = values.plus(scan.line_start, .fromRaw(line.line.len + 1));
            const text: Unparsed = .init(line.line);
            if (scan.at_header) {
                // The first line of a file says what the rest of it is.
                // A walk that starts there reads it and checks it; one
                // that starts at an offset the index gave is already past
                // it, and the open that gave it the offset checked it.
                scan.at_header = false;
                const header = try text.parse({}, parseSegmentHeader);
                if (!readable(header.version) or header.base_seq != scan.bases[scan.at]) {
                    return error.UnsupportedFormat;
                }
                scan.boundary = .{ .base_seq = header.base_seq, .root = header.root, .after_gap = scan.marks[scan.at].after_gap };
                continue;
            }
            return text;
        }
    }

    /// Whether the segment being walked holds the record `seq`, from where
    /// the walk stands to as far as it may read: a look ahead for the last
    /// record of an atomic batch, which is in the same segment as its first
    /// or nowhere. The walk itself does not move.
    pub fn holds(scan: *Scan, io: Io, seq: Seq) ScanError!bool {
        const file = if (scan.file) |*owned| owned.borrow().* else return false;
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(io, &.{});
        try reader.seekTo(scan.position.raw());
        const limit = scan.limits[scan.at].sub(scan.position) catch values.no_bytes;
        var bounded = reader.interface.limited(.limited64(limit.raw()), &buffer);
        var lines: strand.jsonl.LineReader = .resumeAt(scan.gpa, &bounded.interface, .{ .offset = scan.position.raw() }, framing(scan.max_record_bytes));
        defer lines.deinit();
        while (true) {
            try io.checkCancel();
            const line = (lines.next() catch |err| switch (err) {
                error.ReadFailed => return reader.err orelse error.ReadFailed,
                error.OutOfMemory => return error.OutOfMemory,
                error.LineTooLong => return false,
                error.ControlByte, error.MissingSeparator => aegis.assert.never("the framing rejects no control byte and has no separator"),
            }) orelse return false;
            const found = try envelopeOf(scan.gpa, .init(line.line)) orelse continue;
            if (found.seq.compare(seq) != .lt) return true;
        }
    }

    /// Steps the walk back to the start of the line it just returned, so that
    /// the next `next` returns it again.
    pub fn rewind(scan: *Scan) ScanError!void {
        scan.position = scan.line_start;
        try scan.reader.seekTo(scan.position.raw());
        scan.lines.reset(.{ .offset = scan.position.raw() });
    }

    /// Moves the walk to `offset` in the segment it is walking, past the
    /// segment's header, so that the next `next` returns the line starting
    /// there: a read by key, which an index sends from record to record. An
    /// offset that is not a line's start reads as whatever is there, which
    /// the reader checks against what it expected.
    pub fn seekLine(scan: *Scan, offset: Bytes) ScanError!void {
        aegis.assert.invariant(offset != values.no_bytes, "a record's line is never the segment's first");
        scan.position = offset;
        scan.at_header = false;
        scan.boundary = null;
        if (scan.file != null) try scan.reader.seekTo(offset.raw());
        scan.lines.reset(.{ .offset = offset.raw() });
    }

    /// The segment the walk is in, or null past its last.
    pub fn walking(scan: *const Scan) ?Seq {
        return if (scan.at < scan.bases.len) scan.bases[scan.at] else null;
    }

    /// Whether the bytes of the open segment from `from`, as far as a record
    /// may run, hold a zero.
    fn zeroIn(scan: *Scan, io: Io, from: Bytes) ScanError!bool {
        var block: [4096]u8 = undefined;
        var at = from;
        // One past the longest a record may run, or the end of the addressable
        // file when a limit is that large.
        const reach = from.add(.fromRaw(scan.max_record_bytes)) catch no_limit;
        const to = reach.add(.fromRaw(1)) catch no_limit;
        while (values.below(at, to)) {
            const want = @min(block.len, values.limit(values.minus(to, at)));
            const read = try scan.file.?.borrow().readPositionalAll(io, block[0..want], at.raw());
            if (std.mem.findScalar(u8, block[0..read], 0) != null) return true;
            if (read < want) return false;
            at = values.plus(at, .fromRaw(read));
        }
        return false;
    }
};

/// One segment at a time, read from a record's end to the segment's first
/// line: what `Scan` reads, the other way. A block of the file and the line
/// being put together are held at a time. What reads the file holds the
/// address of what is here, so it stays where it is from `scanBackInto` on.
pub const BackScan = struct {
    gpa: Allocator,
    /// The log's directory, which the log closes.
    dir: aegis.own.Unowned(Io.Dir),
    block_bytes: usize,
    max_record_bytes: usize,
    /// The segment being read. Null between two, when there is no file.
    base: ?Seq = null,
    file: OwnedFile = undefined,
    reader: Io.File.Reader = undefined,
    lines: Lines = undefined,

    const Lines = strand.jsonl.Tail(strand.json.Raw);

    /// A line: a record's, valid until the next call, or the segment's first,
    /// which is the last there is.
    pub const Read = union(enum) { record: Unparsed, front: Scan.Boundary };

    pub fn deinit(scan: *BackScan, io: Io) void {
        scan.close(io);
        scan.* = undefined;
    }

    /// Let go of the segment.
    pub fn close(scan: *BackScan, io: Io) void {
        if (scan.base == null) return;
        scan.lines.deinit();
        scan.file.deinit(io);
        scan.base = null;
    }

    /// Read segment `base` back from `end`, or from the end of its file.
    fn open(scan: *BackScan, io: Io, base: Seq, end: ?Bytes) ScanError!void {
        aegis.assert.invariant(scan.base == null, "the segment before is closed");
        const file = try scan.dir.get().openFile(io, &segmentName(segment_extension, base), .{});
        scan.file = .init(file);
        errdefer scan.file.deinit(io);
        const limit: Bytes = end orelse .fromRaw(try file.length(io));
        // Read backwards, a last line with no newline is a line like another;
        // here it is one that was not finished.
        const final = limit.sub(.fromRaw(1)) catch return error.TruncatedRecord;
        var last: [1]u8 = undefined;
        if (try file.readPositionalAll(io, &last, final.raw()) != 1 or last[0] != '\n') return error.TruncatedRecord;
        scan.reader = file.reader(io, &.{});
        scan.lines = try .init(scan.gpa, &scan.reader, .{
            .end = limit.raw(),
            .max_line_bytes = .fromRaw(scan.max_record_bytes),
            .skip_blank = false,
            .reject_control_bytes = false,
            .skip_bom = false,
            .crlf = false,
            .block_bytes = .fromRaw(scan.block_bytes),
        });
        scan.base = base;
    }

    /// The line before the last one returned.
    pub fn prev(scan: *BackScan) ScanError!Read {
        const base = scan.base orelse aegis.assert.never("a segment is open while lines are asked for");
        const line = (scan.lines.prevRaw() catch |err| switch (err) {
            error.ReadFailed => return scan.reader.err.?,
            error.SeekFailed => return scan.reader.seek_err.?,
            error.Truncated => return error.TruncatedRecord,
            error.LineTooLong => return error.RecordTooLarge,
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            error.MalformedLine, error.ControlByte, error.MissingSeparator => aegis.assert.never("a raw tail parses nothing, rejects no control byte and has no separator"),
        }) orelse return error.UnsupportedFormat; // Its first line was refused already.
        const text: Unparsed = .init(line.line);
        if (line.offset != 0) return .{ .record = text };
        const header = try text.parse({}, parseSegmentHeader);
        if (!readable(header.version) or header.base_seq != base) return error.UnsupportedFormat;
        return .{ .front = .{ .base_seq = header.base_seq, .root = header.root } };
    }
};

/// A walk back with no segment chosen yet.
pub fn scanBack(log: *Self) ScanError!BackScan {
    return .{
        .gpa = log.gpa,
        .dir = .of(log.dir.borrow().*),
        .block_bytes = @max(try values.memory(log.options.read_buffer_size), 1),
        .max_record_bytes = values.limit(log.options.max_record_bytes),
    };
}

/// What is known where a walk back enters a segment.
pub const BackStart = struct {
    /// What the record after the one it starts at says is before it.
    link: ?u32,
    /// Whether the log begins with this segment.
    oldest: bool,
};

/// Arm `scan` at the end of record `seq`, in whichever segment holds it now;
/// null when none does any more. `linked` asks for the link of the record
/// after it, one that is there. The index finds the place inside a segment,
/// with at most an interval of records read past; a segment with no index that
/// can be read is read from its start. It writes nothing.
///
/// Called with the journal's lock held: a segment is found and opened with
/// nothing moved in between, and an open file stays what it was.
pub fn scanBackInto(log: *Self, io: Io, scan: *BackScan, seq: Seq, linked: bool) ScanError!?BackStart {
    const segments = log.segments.items;
    var at = segments.len;
    while (at > 0) {
        at -= 1;
        if (!values.below(seq, segments[at].base_seq)) break;
    } else return null;
    const segment = segments[at];
    const newest = at + 1 == segments.len;
    var start: BackStart = .{ .link = null, .oldest = at == 0 };
    // The writer beside a reader may have written a sealed segment again,
    // with less in it: it ends where its file does.
    var end: ?Bytes = if (newest or log.options.access == .write) segment.bytes else null;
    if (seq != segment.last_seq) {
        const found = try log.endOf(io, segment, at, seq, linked);
        end = found.end;
        start.link = found.link;
    } else if (linked and !newest) start.link = try log.rootOf(io, segments[at + 1]);
    scan.close(io);
    try scan.open(io, segment.base_seq, end);
    return start;
}

/// Where record `seq` ends in `segment`, which holds a record after it, and
/// with `linked` what that one says is before it. A line that is damaged is
/// passed over: the walk back reads it, and says so.
fn endOf(log: *Self, io: Io, segment: Segment, at: usize, seq: Seq, linked: bool) ScanError!struct { end: Bytes, link: ?u32 } {
    const from = try log.indexedOffset(io, at, seq, false) orelse values.no_bytes;
    var scan = try log.scanOver(&.{segment}, from, .known, null);
    defer scan.deinit(io);
    var end: ?Bytes = null;
    while (try scan.next(io)) |line| {
        const record = (provenRecord(log.gpa, line) catch |err| switch (err) {
            // No number to go by. The walk back reads the line and reports it,
            // or it is after `seq` and not asked for.
            error.CorruptRecord, error.ChecksumMismatch => null,
            error.OutOfMemory => |e| return e,
        }) orelse continue;
        if (values.below(record.seq, seq)) continue;
        if (record.seq == seq) {
            if (!linked) return .{ .end = scan.position, .link = null };
            end = scan.position;
            continue;
        }
        // Of the record right after it alone: where that one is damaged, what
        // a later one links to is no word on this.
        const follows = record.seq == values.following(seq);
        return .{ .end = end orelse scan.line_start, .link = if (follows) (try fieldsOf(log.gpa, line) orelse return error.CorruptRecord).backLink() else null };
    }
    return .{ .end = end orelse segment.bytes, .link = null };
}

/// The checksum `segment` says is before its first record.
fn rootOf(log: *Self, io: Io, segment: Segment) ScanError!?u32 {
    var scan = try log.scanOver(&.{segment}, values.no_bytes, .known, null);
    defer scan.deinit(io);
    // The header is read on the way to the first record, which is not asked for.
    const first = scan.next(io);
    if (scan.takeBoundary()) |boundary| return boundary.root;
    _ = try first;
    return null;
}

/// A `Scan` over `segments`, starting `position` bytes into the first of them.
fn scanOver(log: *Self, segments: []const Segment, position: Bytes, extent: ScanOptions.Extent, window: ?Window) ScanError!Scan {
    // A follower may have stopped in the old active segment just as the
    // writer rotates. Its next pass then spans that segment and the new one.
    const capacity = @max(segments.len, 2);
    const bases_storage = try log.gpa.alloc(Seq, capacity);
    errdefer log.gpa.free(bases_storage);
    const limits_storage = try log.gpa.alloc(Bytes, capacity);
    errdefer log.gpa.free(limits_storage);
    const marks_storage = try log.gpa.alloc(Scan.Kept, capacity);
    errdefer log.gpa.free(marks_storage);
    // A live reader walks beyond the inventory and lets a missing newline
    // end it. A rebuild stays inside the complete boundaries already known.
    const unbounded = log.options.access == .read and extent == .live;

    const buffer = try log.allocateReadBuffer();
    errdefer log.gpa.free(buffer);

    var scan: Scan = .{
        .gpa = log.gpa,
        .dir = .of(log.dir.borrow().*),
        .bases = bases_storage[0..0],
        .bases_storage = bases_storage,
        .limits = limits_storage[0..0],
        .limits_storage = limits_storage,
        .marks = marks_storage[0..0],
        .marks_storage = marks_storage,
        .at = 0,
        .file = null,
        .reader = undefined,
        .buffer = buffer,
        // Its input is set to the walk's reader when a segment is opened.
        .lines = .init(log.gpa, undefined, framing(values.limit(log.options.max_record_bytes))),
        .position = position,
        .line_start = position,
        .at_header = false,
        .boundary = null,
        .max_record_bytes = values.limit(log.options.max_record_bytes),
        .tolerate_partial_tail = unbounded,
    };
    scan.position = scan.fill(segments, position, unbounded, window);
    scan.line_start = scan.position;
    return scan;
}

/// An idle scan whose buffers can be armed for a replay without replacing it.
pub fn scanIdle(log: *Self) ScanError!Scan {
    return log.scanOver(&.{}, values.no_bytes, .live, null);
}

/// Re-arm an existing scan at an offset, or report that the segment is gone
/// or shorter than the offset. It walks this segment and every one after it.
pub fn scanAtInto(log: *Self, io: Io, scan: *Scan, base_seq: Seq, offset: Bytes) ScanError!bool {
    for (log.segments.items, 0..) |segment, i| {
        if (segment.base_seq != base_seq) continue;
        if (log.options.access != .read and values.below(segment.bytes, offset)) return false;
        try scan.rearmOver(io, log.segments.items[i..], offset, log.options.access == .read, null);
        return true;
    }
    return false;
}

/// What a scan may do while it is chosen, and how far it reads afterwards.
/// A tail rebuild reads the inventory's known record boundaries; a follower
/// on a read-only journal reads a live file beyond that inventory.
pub const ScanOptions = struct {
    pub const Extent = enum { known, live };
    extent: Extent = .live,
    /// Only a caller holding the journal's lock may build an index.
    may_write: bool = false,
    /// Leave out the segments whose times miss it (`Scan.fill`).
    window: ?Window = null,
};

/// A `Scan` positioned at the first record after `cursor`, as close to it as
/// the indexes allow.
///
/// The walk may begin a little before it — a caller with a cursor drops what it
/// has already seen — but never after it.
pub fn scanFrom(log: *Self, io: Io, cursor: Seq, options: ScanOptions) ScanError!Scan {
    const start = try log.scanStart(io, cursor, options.may_write);
    return log.scanOver(start.segments, start.position, options.extent, options.window);
}

/// Re-arm an existing scan from a cursor, retaining its buffers.
pub fn scanFromInto(log: *Self, io: Io, scan: *Scan, cursor: Seq, options: ScanOptions) ScanError!void {
    const start = try log.scanStart(io, cursor, options.may_write);
    try scan.rearmOver(io, start.segments, start.position, log.options.access == .read and options.extent == .live, options.window);
}

const ScanStart = struct { segments: []const Segment, position: Bytes };

fn scanStart(log: *Self, io: Io, cursor: Seq, may_write: bool) ScanError!ScanStart {
    if (log.segments.items.len == 0) return .{ .segments = &.{}, .position = values.no_bytes };

    // A segment is the first to read when the record before its own first is
    // at or behind the cursor. Said so, a cursor of every one is a reader past
    // the end of any log this package can write, and it walks nothing, with
    // no sequence number above it to wrap into.
    var first: usize = 0;
    for (log.segments.items, 0..) |segment, i| {
        if (behind(segment.base_seq).compare(cursor) != .gt) first = i;
    }
    if (log.segments.items[first].last_seq.compare(cursor) != .gt and first + 1 < log.segments.items.len) {
        first += 1;
    }
    // Land on the cursor (or an earlier sparse entry), not directly on the
    // first record to return. Stepping over the cursor seeds that record's
    // predecessor checksum before its successor is accepted.
    const position = (try log.indexedOffset(io, first, cursor, may_write)) orelse values.no_bytes;
    return .{ .segments = log.segments.items[first..], .position = position };
}

//========================================================================
// Lookup by time.
//========================================================================

/// The lowest sequence number whose record carries an `at` at or after `want`,
/// or null when no record in the log does.
///
/// The timestamps are not assumed to rise with the sequence numbers, so this
/// is a search and not a bisection: every segment whose highest `at` reaches
/// `want` is looked inside, oldest first, and the first record found wins. A
/// segment whose highest is below `want` holds nothing that can qualify and is
/// skipped whole — without its file being opened.
///
/// What it costs: for a sealed segment, the index, which is rebuilt first if
/// it is missing or stale. For the active segment, whose index is not sealed
/// yet, a walk of the segment — bounded by `Options.max_segment_bytes`, and
/// only when its own timestamps say a record could be in there.
pub fn seqAtOrAfter(log: *Self, io: Io, want: Time) Self.OpenError!?Seq {
    for (log.segments.items, 0..) |*segment, i| {
        if (segment.count() == values.no_records) continue;
        const active = i + 1 == log.segments.items.len;
        if (!segment.times.known() and !active) {
            // A sealed segment whose index did not describe it at open. Build
            // one now and keep what it says, so a second lookup is free.
            if (try log.provenIndex(io, i, true)) |indexed| segment.times = indexed.times;
        }
        if (segment.times.known()) {
            if (values.below(segment.times.highest, want)) continue;
            if (!values.below(segment.times.lowest, want)) return segment.base_seq;
            if (!active) {
                if (try log.indexedSeqAtOrAfter(io, i, want)) |seq| return seq;
            }
        }
        if (try log.scannedSeqAtOrAfter(io, segment.*, want, segment.header_bytes, segment.base_seq)) |seq| return seq;
    }
    return null;
}

/// The first sequence number at or after `want` inside one segment, read from
/// the timestamps in its index rather than from the segment itself.
fn indexedSeqAtOrAfter(log: *Self, io: Io, at: usize, want: Time) OpenError!?Seq {
    const segment = log.segments.items[at];
    const indexed = (try log.provenIndex(io, at, true)) orelse return null;
    if (indexed.entries == values.no_records) return null;
    const file = (try log.holdIndex(io, segment.base_seq)) orelse return null;

    if (indexed.times.rising) {
        // The timestamps do not fall, so the entry to start from is found by
        // halving rather than by reading them all.
        var low: u64 = 0;
        var high: u64 = indexed.entries.raw();
        var from: ?IndexEntry = null;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const entry = (try log.indexEntryAt(io, file, middle)) orelse return null;
            if (values.below(entry.at, want)) {
                from = entry;
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        if (from) |entry| {
            if (indexed.interval == values.no_bytes) return values.successor(entry.seq) catch null;
            // One entry covers a run of records, so the answer is inside the
            // run that starts here: at most `interval` bytes of segment.
            return log.scannedSeqAtOrAfter(io, segment, want, entry.offset, entry.seq);
        }
        const first = (try log.indexEntryAt(io, file, 0)) orelse return null;
        if (indexed.interval == values.no_bytes) return first.seq;
        return log.scannedSeqAtOrAfter(io, segment, want, first.offset, first.seq);
    }

    if (indexed.interval != values.no_bytes) {
        // Nothing to halve and nothing complete to read: the entries name
        // some of the records, and any of the others could be the answer.
        return null;
    }
    var slot = values.no_records;
    while (values.below(slot, indexed.entries)) : (slot = values.plus(slot, .fromRaw(1))) {
        const entry = (try log.indexEntryAt(io, file, slot.raw())) orelse return null;
        if (!values.below(entry.at, want)) return entry.seq;
    }
    return null;
}

/// The same answer read out of the segment itself, for the active segment and
/// for one no index describes: of the records the log knows, and none a writer
/// has added since. A record with no readable `at` is `error.CorruptRecord`: a
/// lookup by time cannot step over a record that has none.
fn scannedSeqAtOrAfter(
    log: *Self,
    io: Io,
    segment: Segment,
    want: Time,
    from_offset: Bytes,
    from_seq: Seq,
) OpenError!?Seq {
    var scan = try log.scanOver(&.{segment}, from_offset, .known, null);
    defer scan.deinit(io);
    var index = values.no_records;
    while (try scan.next(io)) |line| : (index = values.plus(index, .fromRaw(1))) {
        const envelope = try envelopeOf(log.gpa, line) orelse return error.CorruptRecord;
        const at = envelope.at orelse return error.CorruptRecord;
        if (!values.below(at, want)) return values.advance(from_seq, index) catch error.CorruptRecord;
    }
    return null;
}

/// The highest sequence number whose record carries an `at` at or before
/// `want`, or null when no record in the log does: the mirror of
/// `seqAtOrAfter`.
///
/// The timestamps are not assumed to rise with the sequence numbers, so a
/// record with a later `at` may sit below the answer. The answer is in the
/// newest segment holding any record at or before `want`, so the segments are
/// looked at newest first, and one whose lowest `at` is past `want` holds
/// nothing that can qualify and is skipped whole, without its file being
/// opened. Inside the segment that holds the answer: its last record when its
/// highest `at` is at or before `want`; the index halved when its timestamps
/// rise; the segment read otherwise.
pub fn seqAtOrBefore(log: *Self, io: Io, want: Time) Self.OpenError!?Seq {
    var i = log.segments.items.len;
    while (i > 0) {
        i -= 1;
        const segment = &log.segments.items[i];
        if (segment.count() == values.no_records) continue;
        const active = i + 1 == log.segments.items.len;
        if (!segment.times.known() and !active) {
            // A sealed segment whose index did not describe it at open. Build
            // one now and keep what it says, so a second lookup is free.
            if (try log.provenIndex(io, i, true)) |indexed| segment.times = indexed.times;
        }
        if (segment.times.known()) {
            if (values.below(want, segment.times.lowest)) continue;
            if (!values.below(want, segment.times.highest)) return segment.last_seq;
            if (!active) {
                if (try log.indexedSeqAtOrBefore(io, i, want)) |seq| return seq;
            }
        }
        if (try log.scannedSeqAtOrBefore(io, segment.*, want, segment.header_bytes, segment.base_seq, false)) |seq| return seq;
    }
    return null;
}

/// The last sequence number at or before `want` inside one segment, read from
/// the timestamps in its index; null when the index cannot say, and the
/// segment is read instead.
fn indexedSeqAtOrBefore(log: *Self, io: Io, at: usize, want: Time) OpenError!?Seq {
    const segment = log.segments.items[at];
    const indexed = (try log.provenIndex(io, at, true)) orelse return null;
    if (indexed.entries == values.no_records) return null;
    const file = (try log.holdIndex(io, segment.base_seq)) orelse return null;

    if (indexed.times.rising) {
        // The timestamps do not fall: the first entry past `want` is found by
        // halving, and the answer is in the run of records before it.
        var low: u64 = 0;
        var high: u64 = indexed.entries.raw();
        while (low < high) {
            const middle = low + (high - low) / 2;
            const entry = (try log.indexEntryAt(io, file, middle)) orelse return null;
            if (values.below(want, entry.at)) {
                high = middle;
            } else {
                low = middle + 1;
            }
        }
        if (low == 0) return null;
        const entry = (try log.indexEntryAt(io, file, low - 1)) orelse return null;
        if (indexed.interval == values.no_bytes) return entry.seq;
        // One entry covers a run of records: the answer is the last of the
        // run at or before `want`, at most `interval` bytes on.
        return log.scannedSeqAtOrBefore(io, segment, want, entry.offset, entry.seq, true);
    }

    if (indexed.interval != values.no_bytes) {
        // The entries name some of the records, and any of the others could
        // be the answer.
        return null;
    }
    var slot = indexed.entries.raw();
    while (slot > 0) {
        slot -= 1;
        const entry = (try log.indexEntryAt(io, file, slot)) orelse return null;
        if (!values.below(want, entry.at)) return entry.seq;
    }
    return null;
}

/// The same answer read out of the segment itself, from `from_offset`: the
/// last record at or before `want`. With `rising`, the first record past
/// `want` ends the walk. What is read, and a record with no readable `at`, are
/// as in `scannedSeqAtOrAfter`.
fn scannedSeqAtOrBefore(
    log: *Self,
    io: Io,
    segment: Segment,
    want: Time,
    from_offset: Bytes,
    from_seq: Seq,
    rising: bool,
) OpenError!?Seq {
    var scan = try log.scanOver(&.{segment}, from_offset, .known, null);
    defer scan.deinit(io);
    var index = values.no_records;
    var found: ?Seq = null;
    while (try scan.next(io)) |line| : (index = values.plus(index, .fromRaw(1))) {
        const envelope = try envelopeOf(log.gpa, line) orelse return error.CorruptRecord;
        const at = envelope.at orelse return error.CorruptRecord;
        if (values.below(want, at)) {
            if (rising) break;
            continue;
        }
        found = values.advance(from_seq, index) catch return error.CorruptRecord;
    }
    return found;
}

//========================================================================
// Writing.
//========================================================================

/// The newest sequence number the log holds, or zero when it holds none.
pub fn lastSeq(log: *const Self) Seq {
    if (log.segments.items.len == 0) return values.beginning;
    return log.segments.items[log.segments.items.len - 1].last_seq;
}

/// Whether the newest segment holds no record: a rotation began it and none
/// has followed, or the log holds none at all.
pub fn newestIsEmpty(log: *const Self) bool {
    if (log.segments.items.len == 0) return true;
    return log.segments.items[log.segments.items.len - 1].count() == values.no_records;
}

/// One below the oldest sequence number the log still holds.
pub fn baseSeq(log: *const Self) Seq {
    if (log.segments.items.len == 0) return values.beginning;
    return behind(log.segments.items[0].base_seq);
}

fn assertValid(log: *const Self) void {
    aegis.assert.invariant(log.segments.items.len <= log.segments.capacity, "log.segments.items.len <= log.segments.capacity");
    if (log.active) |*active| {
        aegis.assert.invariant(log.options.access == .write, "log.options.access == .write");
        aegis.assert.invariant(log.segments.items.len != 0, "log.segments.items.len != 0");
        const segment = log.segments.items[log.segments.items.len - 1];
        aegis.assert.invariant(active.builder.base_seq == segment.base_seq, "active.builder.base_seq == segment.base_seq");
        aegis.assert.invariant(values.atMost(segment.header_bytes, segment.bytes), "values.atMost(segment.header_bytes, segment.bytes)");
    }
}

/// The checksum the next record has to carry as its back-link: the newest
/// record's, or the active segment's chain root when it holds none.
pub fn chainTip(log: *const Self) u32 {
    log.assertValid();
    return log.chain;
}

/// Write one record's bytes and the newline that ends it into the active
/// segment's buffer, rotating first if this record would take the segment past
/// its limits.
///
/// Nothing written this way has reached the disk, or even the operating
/// system, until `commit` returns: a caller that stages must commit. The index
/// entry goes out unflushed and unsynced whichever way the record was written:
/// it is a cache, and a crash that loses it costs the next open a scan of one
/// segment.
///
/// `.stay` keeps the record in the active segment however far past its
/// limits that takes it: a record of an atomic batch after the first, since
/// a batch is never split across segments, which is what lets an open find a
/// torn one in the active segment alone.
///
/// `proof` is the first record of its commit when it has no `u`, null when it
/// has one.
///
/// `bytes` holds no newline, which would make two broken lines of a record that
/// was acknowledged. strand writes a record on one line whatever is in it, and
/// this holds it to that, in every build, before the line is in the file.
pub fn stageLine(log: *Self, io: Io, bytes: []const u8, at: Time, checksum: u32, proof: ?Seq, rotation: Rotation) Self.StageError!void {
    log.assertValid();
    if (log.active == null) return error.ReadOnly;
    aegis.assert.invariant(std.mem.findScalar(u8, bytes, '\n') == null, "a record's line has a newline in it, which would split the record on the disk");
    var segment = &log.segments.items[log.segments.items.len - 1];

    const needed: Bytes = .fromRaw(bytes.len + 1);
    if (segment.count() == values.no_records) log.rotate_requested = false;
    if (rotation == .rotate or (rotation == .may_rotate and log.startsSegment(bytes.len))) {
        // The rotation seals the segment being left, so the records staged
        // into it are durable before the new one is named. The chain carries
        // across it: a rotation is not a break in the records.
        try log.rotate(io);
        log.rotate_requested = false;
        segment = &log.segments.items[log.segments.items.len - 1];
    }

    // Numbered before anything is written: a record past the last sequence
    // number a record can carry is refused here, whatever called.
    const seq = try values.successor(segment.last_seq);
    try log.reserveAhead(io, needed);

    const offset = segment.bytes;
    const active = &log.active.?;
    try active.writer.interface.writeAll(bytes);
    try active.writer.interface.writeByte('\n');

    try active.builder.record(
        &active.index_writer,
        seq,
        offset,
        at,
    );
    segment.bytes = values.plus(offset, needed);
    segment.last_seq = seq;
    segment.times.widen(at);
    log.chain = checksum;
    if (proof) |first| active.builder.proof = first;
    log.assertValid();
}

/// Whether `stageLine` seals the active segment and starts another first:
/// where the record would not fit, always, or never.
pub const Rotation = enum { may_rotate, rotate, stay };

/// Start a segment at the next record staged that may start one, however
/// little the active segment holds: its field indexes' memory is full.
pub fn requestRotation(log: *Self) void {
    log.rotate_requested = true;
}

/// Whether a record of `line_bytes`, its newline not counted, is one the
/// active segment has no room for. An empty segment cannot be sealed: a
/// request to start another waits for its first record.
fn startsSegment(log: *const Self, line_bytes: usize) bool {
    const segment = log.segments.items[log.segments.items.len - 1];
    if (segment.count() == values.no_records) return false;
    if (log.rotate_requested) return true;
    if (log.options.max_segment_records) |limit| if (!values.below(segment.count(), limit)) return true;
    return values.below(log.options.max_segment_bytes, values.plus(segment.bytes, .fromRaw(line_bytes + 1)));
}

/// Whether the next commit has to say `u`: a record before it, or the name of
/// the segment it goes into, is not known to be durable.
pub fn unsyncedBefore(log: *const Self) bool {
    return log.name_unsynced or !log.isDurable(log.lastSeq());
}

/// Where the next record goes, and whether it says `u` there.
pub const Admitted = struct { rotation: Rotation, unsynced: bool };

/// Decide both for a record of `line_bytes` that would say `u` if `unsynced`,
/// before it is staged: one that starts a segment comes after the rotation's
/// syncs, or under `Options.sync = .never` after none, its own segment's name
/// included. The caller builds the record again where the answer differs, and
/// stages it as told: a line's length changes with what it says.
///
/// `sync_first` is for a record on its own or the first of its batch, one that
/// is to be durable. The first after an open that could not tell whether what it
/// found was ever synced goes after a sync of that, and so does the first into
/// a segment where every commit says `u`, or that has none: it says no `u`
/// then, and so proves what is before it. Were it to say `u`, a journal opened
/// for one record at a time would never prove any, and damage to them would
/// pass for a power cut. A segment with no records whose first line no sync is
/// known to have covered is synced before any record at all, deferred or not.
/// Nothing may be staged and not written when `sync_first` is set.
pub fn admit(log: *Self, io: Io, line_bytes: usize, unsynced: bool, sync_first: bool) Self.AppendError!Admitted {
    if (log.active == null) return error.ReadOnly;
    if (log.startsSegment(line_bytes)) return .{ .rotation = .rotate, .unsynced = log.options.sync == .never };
    // No record follows a first line that may be only in memory: a power cut
    // could keep the record and not the line that says what the file is.
    if (log.head_unsynced and log.options.sync != .never and log.segments.items[log.segments.items.len - 1].count() == values.no_records) {
        try log.syncRecords(io, .all, .full);
        return .{ .rotation = .may_rotate, .unsynced = false };
    }
    if (!unsynced or !sync_first or log.options.sync == .never or (log.vouched and log.active.?.builder.proof != null)) {
        return .{ .rotation = .stay, .unsynced = unsynced };
    }
    try log.syncRecords(io, .all, .full);
    return .{ .rotation = .may_rotate, .unsynced = false };
}

/// Put everything `stageLine` has written into the file, and on the disk where
/// `Options.sync` is `.always`, or `.every` and what waits has reached a limit.
///
/// One `fsync` however many records were staged, which is what makes a batch
/// cost one where a record at a time costs one each.
pub fn commit(log: *Self, io: Io) Self.AppendError!void {
    try log.commitDeferred();
    if (log.syncsNow(io)) {
        try log.syncActive(io);
        log.record_syncs += 1;
    }
}

/// Whether the commit being made is one that syncs. Its records are in the
/// file.
fn syncsNow(log: *Self, io: Io) bool {
    const every = switch (log.options.sync) {
        .always => return true,
        .on_segment, .never => return false,
        .every => |every| every,
    };
    const newest = log.lastSeq();
    if (log.isDurable(newest)) return false;
    if (every.records) |most| {
        const waiting = values.span(values.following(log.durable), newest) orelse return true;
        if (!values.below(waiting, most)) return true;
    }
    if (every.bytes) |most| {
        const bytes = log.segments.items[log.segments.items.len - 1].bytes;
        const waiting = bytes.sub(log.synced_bytes) catch bytes;
        if (!values.below(waiting, most)) return true;
    }
    if (every.after) |most| {
        const now: values.Moment = .fromTimestamp(Io.Clock.awake.now(io), .exact);
        const since = log.waiting_since orelse now;
        log.waiting_since = since;
        if (!values.below(now, since.saturatingAdd(most.convert(.nanosecond, i96, .exact)))) return true;
    }
    return false;
}

/// When what waits for a sync has waited `after`; null when nothing does. What
/// an open found, of which nothing says since when, is due already.
pub fn syncDue(log: *const Self, after: values.Duration) ?values.Moment {
    if (log.isDurable(log.lastSeq())) return null;
    const since = log.waiting_since orelse return .epoch;
    return since.saturatingAdd(after.convert(.nanosecond, i96, .exact));
}

/// Put everything `stageLine` has written into the file and no further: the
/// bytes reach the operating system, and whatever makes the file durable
/// next — a `commit` that syncs, a rotation, a close —
/// makes them durable with it, the file being written in order.
pub fn commitDeferred(log: *Self) Self.AppendError!void {
    if (log.active == null) return error.ReadOnly;
    try log.active.?.writer.interface.flush();
}

/// Where the log stood before records were staged, with whatever had been
/// staged by then: what `discardStaged` puts it back to.
pub const Mark = struct {
    segments: usize,
    segment: Segment,
    chain: u32,
    builder: Builder,
    index_length: Bytes,
};

/// Where the log stands now, taken before a batch stages its first record.
pub fn mark(log: *const Self) Mark {
    log.assertValid();
    const active = &log.active.?;
    return .{
        .segments = log.segments.items.len,
        .segment = log.segments.items[log.segments.items.len - 1],
        .chain = log.chain,
        .builder = active.builder,
        .index_length = values.plus(Bytes.fromRaw(active.index_writer.pos), Bytes.fromRaw(active.index_writer.interface.end)),
    };
}

/// Take back every record staged since `at` was marked, none of them
/// committed, so the log is exactly as it was: what had been staged by then
/// still is.
///
/// What the batch left in a buffer is dropped unwritten; the records and the
/// index entries before it there stay. A record longer than the
/// free buffer has already gone to the file, without the newline that ends it,
/// so the file is cut back to the mark, or zeroed back to it where the space
/// was reserved ahead. Nothing is scanned: the mark says where the records ended.
/// A batch that crossed a rotation has sealed whole records into the segment
/// it left, and those go the way `truncateAfter` takes records back.
pub fn discardStaged(log: *Self, io: Io, at: Mark) Self.TruncateError!void {
    log.assertValid();
    const active = &log.active.?;
    if (log.segments.items.len != at.segments) {
        // The rotation wrote what was staged before the mark.
        active.writer.interface.end = 0;
        const cut = try log.cutAfter(io, at.segment.last_seq) orelse return;
        return log.truncateTo(io, cut);
    }
    const written: Bytes = .fromRaw(active.writer.pos);
    if (!values.below(at.segment.bytes, written)) {
        active.writer.interface.end = values.limit(values.minus(at.segment.bytes, written));
    } else {
        active.writer.interface.end = 0;
        if (values.below(at.segment.bytes, active.preallocated)) {
            var zeros: [8192]u8 = @splat(0);
            var offset = at.segment.bytes;
            while (values.below(offset, written)) {
                const want = @min(zeros.len, values.limit(values.minus(written, offset)));
                try active.file.borrow().writePositionalAll(io, zeros[0..want], offset.raw());
                offset = values.plus(offset, .fromRaw(want));
            }
        } else {
            try active.file.borrow().setLength(io, at.segment.bytes.raw());
        }
        // Or a power cut could bring back a line of the batch refused in the
        // place of one of the records written next.
        if (log.options.sync != .never) _ = syncFile(io, log.options.blocking, active.file.borrow().*, .full) catch |err| {
            // It is of the records before the batch too.
            log.sync_failed = true;
            return err;
        };
        active.writer.pos = at.segment.bytes.raw();
    }
    if (values.below(at.index_length, .fromRaw(active.index_writer.pos))) {
        active.index_writer.interface.end = 0;
        try active.index_file.borrow().setLength(io, at.index_length.raw());
        active.index_writer.pos = at.index_length.raw();
    } else {
        active.index_writer.interface.end = @intCast(values.minus(at.index_length, .fromRaw(active.index_writer.pos)).raw());
    }
    active.builder = at.builder;
    log.segments.items[log.segments.items.len - 1] = at.segment;
    log.chain = at.chain;
    log.assertValid();
}

/// Make the active segment's bytes durable at the level the file's own shape
/// allows:the contents alone when the write went into space the file already
/// had, and the whole file when it grew.
fn syncActive(log: *Self, io: Io) (error{WriteFailed} || airlock.SyncPathError || SyncDirError)!void {
    const active = &log.active.?;
    const segment = log.segments.items[log.segments.items.len - 1];
    const level: airlock.Level = if (values.atMost(segment.bytes, active.preallocated)) .data else .full;
    return log.syncRecords(io, .all, level);
}

/// Write the segments not known to be durable again as they were just read
/// back, and sync them: what makes their records durable once a sync has
/// failed. An operating system may take the pages a failed sync could not
/// write for written, so that the next sync answers for them and the disk
/// never had them; written again, they are its to write once more.
///
/// The bytes come back through that same cache, so each record is checked
/// before it is written: its number, its checksum and its link to the one
/// before. A segment with one that does not hold is refused and named in a
/// warning. The bytes written are the ones there, so a crash part-way leaves
/// each segment as it was.
///
/// Under `Options.sync = .never` only a sync a cursor or a snapshot asked for
/// can have failed; with none, there is nothing to do.
pub fn writeAgain(log: *Self, io: Io) Self.OpenError!void {
    if (log.active == null) return;
    if (log.options.sync == .never and !log.sync_failed) return;
    const segments = log.segments.items;
    for (segments, 0..) |segment, i| {
        const newest = i + 1 == segments.len;
        if (!newest and log.isDurable(segment.last_seq)) continue;
        log.writeSegmentAgain(io, segment, if (i == 0) null else segments[i - 1]) catch |err| {
            std.log.warn("segment {s} is not written again after a sync that failed: {t}", .{ &segmentName(segment_extension, segment.base_seq), err });
            return err;
        };
    }
    try log.syncWritten(io, .all, .full);
    log.sync_failed = false;
}

fn writeSegmentAgain(log: *Self, io: Io, segment: Segment, before: ?Segment) OpenError!void {
    const file = try log.dir.borrow().openFile(io, &segmentName(segment_extension, segment.base_seq), .{ .mode = .read_write });
    defer file.close(io);
    const first = try log.lineAtFrom(io, file, segment, values.no_bytes);
    defer log.gpa.free(first.bytes);
    const head = try segmentHeaderFromLine(segment, first);
    if (before) |earlier| if (try log.lastChecksum(io, earlier, head.root) != head.root) return error.BrokenChain;

    var writer = file.writer(io, log.write_buf);
    try writer.interface.writeAll(first.bytes);
    try writer.interface.writeByte('\n');
    var chain = head.root;
    var count = values.no_records;
    var scan = try log.scanOver(&.{segment}, values.no_bytes, .live, null);
    defer scan.deinit(io);
    while (try scan.next(io)) |line| : (count = values.plus(count, .fromRaw(1))) {
        const record = try provenRecord(log.gpa, line);
        if (record.seq != (values.advance(segment.base_seq, count) catch return error.CorruptRecord)) return error.DiscontinuousSeq;
        const link = (try fieldsOf(log.gpa, line) orelse return error.CorruptRecord).backLink() orelse return error.CorruptRecord;
        if (link != chain) return error.BrokenChain;
        chain = record.c;
        try writer.interface.writeAll(line.readForParse());
        try writer.interface.writeByte('\n');
    }
    if (count != segment.count()) return error.TruncatedRecord;
    try writer.interface.flush();
}

/// Seal the active segment and start a new one named after the record that
/// will go into it.
fn rotate(log: *Self, io: Io) StageError!void {
    // Reserve the owner before sealing or naming files. Once a new active
    // file exists, publishing its inventory must have no failure left.
    try log.segments.ensureUnusedCapacity(log.gpa, 1);
    const segment = log.segments.items[log.segments.items.len - 1];
    log.rearranging = true;
    {
        const active = &log.active.?;
        try active.writer.interface.flush();
        try log.trimPreallocation(io);
        if (log.options.sync != .never) try log.syncRecords(io, .all, .full);
        try active.index_writer.interface.flush();
        // A seal that cannot be written leaves an index the next open reads
        // as stale and rebuilds, which is a cost and not a wrong answer -- but
        // a disk that has just refused a write is not something to pass over
        // in silence on the way to writing more.
        try sealIndex(io, active.index_file.borrow().*, .{
            .segment_bytes = segment.bytes,
            .base_seq = segment.base_seq,
            .records = segment.count(),
            .times = segment.times,
            .interval = active.builder.interval,
            .proof = active.builder.proof,
            .synced = log.isWholeDurable(),
            .last_checksum = log.chain,
            .entries_checksum = active.builder.checksum.final(),
        }, log.options.sync, log.options.blocking);
    }
    log.closeActive(io);

    const base_seq = try values.successor(segment.last_seq);
    // The chain carries on across the rotation, so the new file's first
    // record links to the last record of the old one.
    const header: SegmentHeader = .{ .version = log_format, .base_seq = base_seq, .root = log.chain, .oldest = log.segments.items[0].base_seq };
    const started = try log.startSegment(io, header);
    log.active = started.active;
    var fresh: Segment = .named(base_seq);
    fresh.oldest = header.oldest;
    fresh.header_bytes = started.header_bytes;
    fresh.bytes = started.header_bytes;
    log.segments.appendAssumeCapacity(fresh);
    log.synced_bytes = fresh.bytes;
    log.closed = null;
    log.rearranging = false;
}

/// A segment file just created, and where its records begin.
const Started = struct {
    active: Active,
    header_bytes: Bytes,
};

/// Create a segment file, write the line that says what it is, and open the
/// index beside it. The returned `Active` is positioned after the header.
///
/// One of `start_format` is synced under every policy: whoever makes one is
/// about to remove what was before it.
fn startSegment(log: *Self, io: Io, header: SegmentHeader) AppendError!Started {
    const base_seq = header.base_seq;
    // What a segment of this name that is gone left behind would describe
    // this one too, once it is as long.
    const removed = log.removeIndexes(io, base_seq) catch |err| {
        try cancelOf(err);
        std.log.debug("the indexes of an earlier segment {d} stay: {t}", .{ base_seq.raw(), err });
        return error.WriteFailed;
    };
    if (removed) try log.syncDir(io);
    const file = try log.dir.borrow().createFile(io, &segmentName(segment_extension, base_seq), .{
        .read = true,
        .truncate = true,
    });
    errdefer file.close(io);

    var writer = file.writer(io, log.write_buf);
    var buffer: [longest_header.raw()]u8 = undefined;
    try writer.interface.writeAll(header.line(&buffer));
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    log.name_unsynced = true;
    log.head_unsynced = true;
    if (log.options.sync != .never or header.version == start_format) {
        _ = try syncFile(io, log.options.blocking, file, .full);
        log.head_unsynced = false;
        try log.syncDir(io);
    }
    const header_bytes: Bytes = .fromRaw(writer.pos);

    // Readable as well as writable: `indexedOffset` reads the live index back
    // through this handle, which is what turns a seek into the segment being
    // written to into a read rather than a scan of it.
    const index_file = try log.dir.borrow().createFile(io, &segmentName(index_extension, base_seq), .{
        .read = true,
        .truncate = true,
    });
    errdefer index_file.close(io);
    var index_writer = index_file.writer(io, log.index_buf);
    try index_writer.interface.writeAll(&placeholderHeader(base_seq, log.options.index_interval_bytes));

    log.chain = header.root;
    return .{
        .header_bytes = header_bytes,
        .active = .{
            .file = .init(file),
            .writer = writer,
            .index_file = .init(index_file),
            .index_writer = index_writer,
            .preallocated = header_bytes,
            .builder = .init(base_seq, log.options.index_interval_bytes),
        },
    };
}

/// Open the newest segment for appending, rebuild its index, and repair a final
/// line the previous writer did not finish.
fn openActive(log: *Self, io: Io) OpenError!void {
    const segment = &log.segments.items[log.segments.items.len - 1];
    const name = segmentName(segment_extension, segment.base_seq);

    if (log.options.access == .read) {
        const file = try log.dir.borrow().openFile(io, &name, .{});
        defer file.close(io);
        segment.bytes = .fromRaw(try file.length(io));
        // A clean close seals the active index against the exact segment
        // length. It proves the record boundary and count just as it does for
        // a writer reopening the file, so a reader need only recover the
        // framing root and chain tip. A missing or stale index still takes the
        // repair scan below (without changing either file).
        if (try unstartedFrom(io, file, segment.bytes) != null) {
            // No whole header line yet: a writer is creating this segment,
            // and the line that says what it is has not reached the file.
            // Until it has, the segment holds nothing.
            segment.bytes = values.no_bytes;
            segment.header_bytes = values.no_bytes;
            segment.last_seq = behind(segment.base_seq);
            segment.times = .unknown;
            log.chain = 0;
            return;
        }
        const head = try log.readSegmentHeaderFrom(io, file, segment.*);
        segment.header_bytes = head.header_bytes;
        if (try log.readIndex(io, segment.*)) |indexed| {
            segment.last_seq = indexed.last_seq;
            segment.times = indexed.times;
            segment.index = .{ .good = indexed };
            log.chain = if (segment.count() == values.no_records) head.root else chain: {
                const line = try log.lastLineFrom(io, file, segment.*);
                defer log.gpa.free(line.bytes);
                if (!line.terminated) return error.TruncatedRecord;
                break :chain (try provenRecord(log.gpa, line.unparsed())).c;
            };
            if (indexed.synced and indexed.last_checksum == log.chain) log.closed = segment.bytes;
            return;
        }
        const scanned = try (try log.scanSegment(io, segment.*, .newest, null)).settled();
        // A reader never shortens a file: bytes after the last newline are a
        // writer mid-append, not damage, and so is a batch it has not
        // finished.
        segment.bytes = scanned.complete_bytes;
        segment.last_seq = values.lastOf(segment.base_seq, scanned.lines) orelse return error.CorruptRecord;
        segment.times = scanned.times;
        segment.header_bytes = scanned.header_bytes;
        log.chain = scanned.chain;
        return;
    }

    // A file with no complete header is a creation that did not finish.
    // The attempt owns and closes its files before a fresh creation begins.
    if (try log.fileLength(io, &name) != values.no_bytes) {
        if (try log.resumeActive(io, segment, null)) |active| {
            log.active = active;
            return;
        }
    }
    // It is the only segment: `resolveOverlaps` takes a newest one with no
    // first line out from behind others. Past record 1 `checkStart` was told
    // to accept a log that begins here.
    const started = try log.startSegment(io, .{
        .version = if (segment.base_seq == values.first_record) log_format else start_format,
        .base_seq = segment.base_seq,
        .root = freshRoot(io),
    });
    segment.bytes = started.header_bytes;
    segment.header_bytes = started.header_bytes;
    segment.last_seq = behind(segment.base_seq);
    segment.times = .unknown;
    log.active = started.active;
}

/// Return a fully opened active segment, or null when its torn header needs
/// replacing. Until success this scope alone owns both files, so a failed
/// replacement can never release the files of the previous attempt again.
///
/// What a power cut left is cut by `settle`: here the segment is taken as it
/// will be then, `kept` bytes of it once a scan has found where it ends.
fn resumeActive(log: *Self, io: Io, segment: *Segment, kept: ?Bytes) OpenError!?Active {
    const name = segmentName(segment_extension, segment.base_seq);
    var transferred = false;
    const file = try log.dir.borrow().createFile(io, &name, .{ .read = true, .truncate = false });
    defer if (!transferred) file.close(io);
    segment.bytes = kept orelse .fromRaw(try file.length(io));

    var synced = false;
    if (kept == null and segment.bytes != values.no_bytes) if (try log.readIndex(io, segment.*)) |indexed| if (indexed.synced) {
        if (try log.resumeSealed(io, segment, indexed, file, &synced)) |active| {
            transferred = true;
            return active;
        }
    };

    // Written over, an index of other records would be out of sight and still
    // on the disk, for a power cut to bring back once the segment is as long
    // as it says. So it goes, durably, and only then is there a new one: an
    // open that is stopped in between leaves none, and the next does the same.
    if (kept == null and try log.mayHaveOldIndex(io, segment.*)) {
        log.releaseIndex(io);
        _ = try log.removeIndexes(io, segment.base_seq);
        try syncDirHandle(io, log.options.blocking, log.dir.borrow().*);
    } else if (kept == null and !synced and try log.removeFile(io, &segmentName(stream_index_extension, segment.base_seq))) {
        // So does a stream index a close or a rotation left beside a segment
        // no index says was synced: what is cut from it, and appended in its
        // place, may be as long as what the stream index was made from.
        try syncDirHandle(io, log.options.blocking, log.dir.borrow().*);
    }

    // The index has no durability of its own, so the active segment's is
    // rebuilt here, from the bytes that are actually in the file. It is opened
    // readable too: `indexedOffset` reads the live index back through this
    // handle rather than scanning the segment. Should a power cut keep what is
    // written and lose the truncation, the end of the old file behind it fails
    // the checksum over the entries, which runs to the end of the file.
    const index_file = try log.dir.borrow().createFile(io, &segmentName(index_extension, segment.base_seq), .{ .read = true, .truncate = true });
    defer if (!transferred) index_file.close(io);
    var index_writer = index_file.writer(io, log.index_buf);
    try index_writer.interface.writeAll(&placeholderHeader(segment.base_seq, log.options.index_interval_bytes));
    var builder: Builder = .init(segment.base_seq, log.options.index_interval_bytes);
    var sink: IndexSink = .{ .builder = &builder, .writer = &index_writer };

    const scanned = try log.scanSegment(io, segment.*, .newest, &sink);
    if (scanned.complete_bytes == values.no_bytes) {
        // Not one whole line: the file was created and the line that says
        // what it is never reached the disk. It is written again, and
        // whatever fragment was there is what was dropped. A file longer
        // than that line was synced with it, and has lost more.
        if (!values.below(segment.bytes, longest_header)) return error.UnsupportedFormat;
        if (log.options.on_truncated == .fail) return error.TruncatedRecord;
        log.dropped_bytes = scanned.partial_bytes;
        return null;
    }

    const cut_at: ?Scanned.At = switch (scanned.end) {
        .whole => null,
        .unfinished, .holed, .torn => |at| at,
        .damaged => |err| return err,
    };
    // Damage further back is a read's to refuse, but nothing is cut from a
    // segment that has it: no power cut left it as it is.
    if (cut_at != null or scanned.partial_bytes != values.no_bytes) if (scanned.damage) |err| return err;
    if (log.options.on_truncated == .fail) try scanned.uncut();
    if (cut_at) |at| {
        // The commit that did not finish goes, whole for an atomic batch and
        // from its first hole for any other. The index just built names what
        // is dropped, so the segment, as it will be, is read again: it ends in
        // a whole record, and there is nothing more to cut.
        try log.pending.append(log.gpa, .{ .cut = at.complete_bytes });
        file.close(io);
        index_file.close(io);
        transferred = true;
        const again = try log.resumeActive(io, segment, at.complete_bytes);
        log.dropped_bytes = values.plus(values.minus(scanned.complete_bytes, at.complete_bytes), scanned.partial_bytes);
        return again;
    }

    // Space reserved and never written into is not a record the writer did
    // not finish: the writer carries on into it, and nothing was dropped.
    var preallocated = segment.bytes;
    if (scanned.partial_bytes != values.no_bytes) {
        log.dropped_bytes = scanned.partial_bytes;
        try log.pending.append(log.gpa, .{ .cut = scanned.complete_bytes });
        preallocated = scanned.complete_bytes;
    }
    segment.bytes = scanned.complete_bytes;
    try index_writer.interface.flush();
    segment.last_seq = values.lastOf(segment.base_seq, scanned.lines) orelse return error.CorruptRecord;
    segment.times = scanned.times;
    segment.header_bytes = scanned.header_bytes;
    log.chain = scanned.chain;
    builder.proof = scanned.proof;

    var writer = file.writer(io, log.write_buf);
    writer.pos = segment.bytes.raw();
    transferred = true;
    return .{
        .file = .init(file),
        .writer = writer,
        .index_file = .init(index_file),
        .index_writer = index_writer,
        .preallocated = preallocated,
        .builder = builder,
        .found_synced = synced,
    };
}

/// `resumeActive` by the index a clean close left, or null when the segment is
/// to be read; the file is the active segment's once it has returned one.
///
/// A close seals the active segment's index with the exact length it
/// describes, and an index that describes this file at this length was
/// built from these bytes: the offsets are right, and the last record it
/// names ends the file. One that says those bytes were synced says too that
/// no power cut has taken any, which is what a scan would go and find out.
/// So a clean restart takes it and the scan is skipped altogether, and one
/// that does not say it, as `.never` leaves it, is not looked at. `synced` is
/// whether the index is of these records.
fn resumeSealed(log: *Self, io: Io, segment: *Segment, indexed: Indexed, file: Io.File, synced: *bool) OpenError!?Active {
    // The header line and the chain still have to be read, but that is
    // one line and not the segment.
    const head = try log.readSegmentHeader(io, segment.*);
    segment.header_bytes = head.header_bytes;
    segment.last_seq = indexed.last_seq;
    segment.times = indexed.times;
    // What was synced and does not read back is damage, not a record cut
    // short: the open is refused, and no scan gets to drop it.
    log.chain = try log.lastChecksum(io, segment.*, head.root);
    // One of other records as many and as long is a cache a power cut
    // brought back, and the segment is read as if there were none.
    synced.* = log.chain == indexed.last_checksum;
    if (!synced.*) return null;
    if (try log.resumeIndex(io, segment.*, indexed)) |taken| {
        var resumed = taken;
        var writer = file.writer(io, log.write_buf);
        writer.pos = segment.bytes.raw();
        return .{
            .file = .init(file),
            .writer = writer,
            .index_file = resumed.file.move(),
            .index_writer = resumed.writer,
            .preallocated = segment.bytes,
            .builder = resumed.builder,
            .found_synced = true,
        };
    }
    // It cannot be carried on, as one with another interval cannot, and
    // still nothing may be cut. Looked at before the index that says so is
    // written over, for an open that is refused to be refused again.
    try (try log.scanSegment(io, segment.*, .newest, null)).uncut();
    return null;
}

/// The first line of a segment, which says what format its records are in and
/// what the first of them links back to.
fn readSegmentHeader(log: *Self, io: Io, segment: Segment) OpenError!SegmentHead {
    const line = try log.lineAt(io, segment, values.no_bytes);
    defer log.gpa.free(line.bytes);
    return segmentHeaderFromLine(segment, line);
}

fn readSegmentHeaderFrom(log: *Self, io: Io, file: Io.File, segment: Segment) OpenError!SegmentHead {
    const line = try log.lineAtFrom(io, file, segment, values.no_bytes);
    defer log.gpa.free(line.bytes);
    return segmentHeaderFromLine(segment, line);
}

fn segmentHeaderFromLine(segment: Segment, line: Line) OpenError!SegmentHead {
    if (!line.terminated) return error.UnsupportedFormat;
    const read = try line.unparsed().parse({}, readHeaderLine);
    const header = read.header;
    if (!readable(header.version) or header.base_seq != segment.base_seq) return error.UnsupportedFormat;
    return .{ .version = header.version, .root = header.root, .oldest = header.oldest, .header_bytes = .fromRaw(line.bytes.len + 1), .version_at = .fromRaw(read.version_at) };
}

/// The checksum of a segment's last record, which the next one links back to,
/// from a line that matches it. `root` is the answer for a segment holding no records.
fn lastChecksum(log: *Self, io: Io, segment: Segment, root: u32) OpenError!u32 {
    if (segment.count() == values.no_records) return root;
    const line = try log.lastLine(io, segment);
    defer log.gpa.free(line.bytes);
    if (!line.terminated) return error.TruncatedRecord;
    return (try provenRecord(log.gpa, line.unparsed())).c;
}

/// Keep the active segment zero-filled `Options.preallocate_bytes` ahead of
/// the record about to go into it.
///
/// A file that is not growing costs less to make durable -- the size in its
/// inode does not have to go down with the bytes -- which is the whole of the
/// reason to do this, and is why `syncActive` asks for the cheaper flush
/// exactly while the writes land inside what was reserved. The cost is the
/// zeros: a segment is written twice, once as zeros and once as records.
///
/// The reserved space is never past `Options.max_segment_bytes`, so a segment
/// is no larger on the disk than it was without this, and a rotation or a
/// close cuts back whatever is left of it.
fn reserveAhead(log: *Self, io: Io, needed: Bytes) AppendError!void {
    const ahead = log.options.preallocate_bytes;
    if (ahead == values.no_bytes) return;
    const active = &log.active.?;
    const segment = log.segments.items[log.segments.items.len - 1];
    const end = values.plus(segment.bytes, needed);
    if (values.atMost(end, active.preallocated)) return;

    // `ahead` is the caller's, and may be as large as a number is: a sum that
    // passes what a segment can hold is cut to the limit below anyway.
    const target = values.lesser(
        values.greater(log.options.max_segment_bytes, end),
        end.add(ahead) catch values.furthest,
    );
    if (values.atMost(target, active.preallocated)) return;

    var zeros: [8192]u8 = @splat(0);
    var at = values.greater(active.preallocated, segment.bytes);
    while (values.below(at, target)) {
        const want = @min(zeros.len, values.limit(values.minus(target, at)));
        try active.file.borrow().writePositionalAll(io, zeros[0..want], at.raw());
        at = values.plus(at, .fromRaw(want));
    }
    active.preallocated = target;
}

/// Cut the reserved space back to the records, so that a sealed segment is
/// exactly its records and a closed log leaves no zeros behind.
fn trimPreallocation(log: *Self, io: Io) Io.File.SetLengthError!void {
    const active = &log.active.?;
    const segment = log.segments.items[log.segments.items.len - 1];
    if (values.atMost(active.preallocated, segment.bytes)) return;
    try active.file.borrow().setLength(io, segment.bytes.raw());
    active.preallocated = segment.bytes;
}

/// Create an empty segment file and make its name durable.
fn createSegment(log: *Self, io: Io, base_seq: Seq) OpenError!void {
    if (log.options.access == .read) return error.ReadOnly;
    const file = try log.dir.borrow().createFile(io, &segmentName(segment_extension, base_seq), .{ .truncate = false });
    file.close(io);
    try log.syncDir(io);
    try log.segments.append(log.gpa, .named(base_seq));
}

/// A fresh chain root: the number a record from another file, or from an
/// earlier life of this one, will not be carrying.
fn freshRoot(io: Io) u32 {
    var bytes: [4]u8 = undefined;
    io.random(&bytes);
    return std.mem.readInt(u32, &bytes, .little);
}

/// Let go of the active segment, for the files to be rearranged. What is
/// left has nowhere to append until `rotate` or `load` gives it one.
fn closeActive(log: *Self, io: Io) void {
    log.rearranging = true;
    if (log.active) |*active| {
        active.writer.interface.flush() catch |err| {
            // Best-effort resource release cannot return errors; finish reports durability failures.
            std.log.debug("best-effort log release: {t}", .{err});
        };
        active.index_writer.interface.flush() catch |err| {
            // The index is a rebuildable cache; record durability is handled separately.
            std.log.debug("optional index maintenance: {t}", .{err});
        };
        active.file.deinit(io);
        active.index_file.deinit(io);
        log.active = null;
    }
}

/// Sync the log's directory, so that a file this process created, renamed
/// or removed is still named that way after a power cut: airlock's `syncDir`,
/// on Windows as everywhere else.
pub fn syncDir(log: *Self, io: Io) Self.SyncDirError!void {
    try syncDirHandle(io, log.options.blocking, log.dir.borrow().*);
    log.unlink_unsynced = false;
    log.name_unsynced = false;
}

fn syncDirHandle(io: Io, blocking: ?*airlock.Blocking, dir: Io.Dir) SyncDirError!void {
    _ = try airlock.syncDir(io, dir, .{ .level = .full, .blocking = blocking });
}

/// Unlink a segment's files and make the unlink durable before anything
/// else is removed. Removals the directory has not been synced after may
/// reach the disk in any order, or not at all; one at a time, synced, a
/// crash never keeps a later segment's removal without an earlier one's,
/// so what the disk holds is always a whole log with no hole in it.
fn dropSegment(log: *Self, io: Io, base_seq: Seq) (Io.Dir.DeleteFileError || SyncDirError)!void {
    try log.syncUnlinks(io);
    try log.deleteSegmentFiles(io, base_seq);
    try log.syncUnlinks(io);
}

/// `dropSegment` for the oldest segment, which leaves the inventory with its
/// file: whatever fails after the unlink, the segments still held are the
/// ones the directory has. Its callers have made what an earlier call left
/// unsynced durable (`syncUnlinks`) before the first, and each ends with that.
fn dropOldest(log: *Self, io: Io) (Io.Dir.DeleteFileError || SyncDirError)!void {
    try log.deleteSegmentFiles(io, log.segments.items[0].base_seq);
    _ = log.segments.orderedRemove(0);
    try log.syncUnlinks(io);
}

/// `dropSegment` for the newest segment, which leaves the inventory with its
/// file as the oldest does.
fn dropNewest(log: *Self, io: Io) (Io.Dir.DeleteFileError || SyncDirError)!void {
    try log.syncUnlinks(io);
    try log.deleteSegmentFiles(io, log.segments.items[log.segments.items.len - 1].base_seq);
    _ = log.segments.pop();
    try log.syncUnlinks(io);
}

/// Before a segment goes: make the unlinks no directory sync has followed
/// durable, one an earlier call was refused included, and the newest segment's
/// name. A power cut could otherwise keep the unlink and not the name, and
/// leave a directory with no segment and a journal that starts again at one.
fn syncUnlinks(log: *Self, io: Io) SyncDirError!void {
    if (log.unlink_unsynced or log.name_unsynced) try log.syncDir(io);
}

fn deleteSegmentFiles(log: *Self, io: Io, base_seq: Seq) Io.Dir.DeleteFileError!void {
    log.releaseSegment(io);
    try log.dir.borrow().deleteFile(io, &segmentName(segment_extension, base_seq));
    log.unlink_unsynced = true;
    log.dir.borrow().deleteFile(io, &segmentName(index_extension, base_seq)) catch |err| {
        // The index is a rebuildable cache; record durability is handled separately.
        std.log.debug("optional index maintenance: {t}", .{err});
    };
    log.deleteStreamIndex(io, base_seq);
    log.deleteFieldIndexes(io, base_seq);
}

/// Remove everything beside the segment `base_seq` that was derived from it,
/// for one that is about to hold other records. One that is not there is
/// removed; one that cannot be is an error, since it could come to describe
/// records it was not made from. Whether any was there: the caller syncs the
/// directory.
fn removeIndexes(log: *Self, io: Io, base_seq: Seq) Io.Dir.DeleteFileError!bool {
    var removed = try log.removeFile(io, &segmentName(index_extension, base_seq));
    if (try log.removeFile(io, &segmentName(stream_index_extension, base_seq))) removed = true;
    for (log.options.field_indexes) |name| {
        const file: field_index.build.FileName = .of(base_seq, name);
        if (try log.removeFile(io, file.slice())) removed = true;
    }
    return removed;
}

/// Whether the file was there.
fn removeFile(log: *Self, io: Io, name: []const u8) Io.Dir.DeleteFileError!bool {
    log.dir.borrow().deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

/// Whether the disk may hold an index of `segment` made from other records:
/// the one there describes more bytes than the segment has, or there is none,
/// and what was removed may be back after a power cut. One that a process
/// killed as it appended left is neither.
fn mayHaveOldIndex(log: *Self, io: Io, segment: Segment) Io.Cancelable!bool {
    const file = (try log.holdIndex(io, segment.base_seq)) orelse return true;
    const proof = (try proveIndexFrom(io, file)) orelse return false;
    return values.below(segment.bytes, proof.segment_bytes);
}

/// The stream index of segment `base_seq`, a cache: one the segment never
/// had, or that cannot be removed, is no error.
fn deleteStreamIndex(log: *Self, io: Io, base_seq: Seq) void {
    log.dir.borrow().deleteFile(io, &segmentName(stream_index_extension, base_seq)) catch |err| switch (err) {
        // A segment no lookup has needed one for has none.
        error.FileNotFound => {},
        // So is the stream index a cache.
        else => std.log.debug("optional stream index maintenance: {t}", .{err}),
    };
}

/// The field index files of segment `base_seq`, each a cache: one the segment
/// never had, or that cannot be removed, is no error.
fn deleteFieldIndexes(log: *Self, io: Io, base_seq: Seq) void {
    for (log.options.field_indexes) |name| {
        const file: field_index.build.FileName = .of(base_seq, name);
        log.dir.borrow().deleteFile(io, file.slice()) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.debug("optional field index maintenance: {t}", .{err}),
        };
    }
}

//========================================================================
// Retention.
//========================================================================

/// Delete every sealed segment whose records are all at or before `seq`, and
/// report how many went.
///
/// This rewrites no record and never removes the active segment, so it costs
/// one `unlink` per segment whatever the log holds, and before the first a
/// digit in the header of the oldest segment kept (`markStart`). Nothing calls
/// it for you: dropping history is a decision, usually taken just after a
/// `snapshot` that covers it.
pub fn dropSegmentsBefore(log: *Self, io: Io, seq: Seq) Self.CompactError!u64 {
    if (log.options.access == .read) return error.ReadOnly;
    try log.syncUnlinks(io);
    const segments = log.segments.items;
    var going: usize = 0;
    while (going + 1 < segments.len and segments[going].last_seq.compare(seq) != .gt) going += 1;
    if (going == 0) return 0;
    try log.markStart(io, going);
    for (0..going) |_| try log.dropOldest(io);
    return going;
}

/// What `Journal.retain` keeps: each limit that is set is held, and one that
/// is null is no limit.
pub const Retention = struct {
    /// Records stamped at or after this moment. A segment goes for its age
    /// once every record in it is stamped before.
    before: ?Time = null,
    /// So many bytes of records, as `Stats.bytes` counts them. The segments
    /// go one by one until what is left is no more, or is the newest alone.
    max_bytes: ?Bytes = null,
    /// So many records, held in the same way.
    max_records: ?Records = null,
    /// Every record after this one, whatever the limits say: the cursor of the
    /// reader furthest behind (`minCursor`), or a snapshot's `seq`.
    keep_after: ?Seq = null,
};

/// The newest record that `limits` lets go, for `dropSegmentsBefore`, or null
/// for none: the end of the last of the oldest segments that go. One goes
/// while the log, it included, is past a limit, and while every record in it
/// is at or before `keep_after`; the newest never does.
///
/// It reads the index of a segment only when its times are asked for and not
/// known, and the segment itself only where it has none.
pub fn pastLimits(log: *Self, io: Io, limits: Retention) Self.CompactError!?Seq {
    const segments = log.segments.items;
    if (segments.len == 0) return null;
    var bytes = values.no_bytes;
    var records = values.no_records;
    for (segments) |segment| {
        bytes = values.plus(bytes, values.minus(segment.bytes, segment.header_bytes));
        records = values.plus(records, segment.count());
    }
    var last: ?Seq = null;
    for (0..segments.len - 1) |at| {
        const segment = segments[at];
        if (limits.keep_after) |keep| if (values.below(keep, segment.last_seq)) break;
        const over = (if (limits.max_bytes) |most| values.below(most, bytes) else false) or
            (if (limits.max_records) |most| values.below(most, records) else false) or
            (if (limits.before) |moment| try log.isAllBefore(io, at, moment) else false);
        if (!over) break;
        last = segment.last_seq;
        bytes = values.minus(bytes, values.minus(segment.bytes, segment.header_bytes));
        records = values.minus(records, segment.count());
    }
    return last;
}

/// Whether every record of sealed segment `at` is stamped before `moment`. One
/// with no record holds none that is not.
fn isAllBefore(log: *Self, io: Io, at: usize, moment: Time) CompactError!bool {
    const segment = &log.segments.items[at];
    if (segment.count() == values.no_records) return true;
    if (!segment.times.known()) {
        if (try log.provenIndex(io, at, true)) |indexed| segment.times = indexed.times;
    }
    if (segment.times.known()) return values.below(segment.times.highest, moment);
    var scan = try log.scanOver(&.{segment.*}, values.no_bytes, .live, null);
    defer scan.deinit(io);
    while (try scan.next(io)) |line| {
        const stamp = (try envelopeOf(log.gpa, line) orelse return error.CorruptRecord).at orelse return error.CorruptRecord;
        if (!values.below(stamp, moment)) return false;
    }
    return true;
}

/// Drop every record past `cut`, which `cutAfter` found.
///
/// Segments entirely past the cut are unlinked newest first, each made
/// durable before the next, so what is left on the disk is always a
/// continuous prefix; the segment the cut falls inside is
/// then shortened to the byte at which the next record began, which is the
/// same in-place shortening `open` uses to repair a torn tail. A crash between
/// the two leaves a log that opens and still holds records this was asked to
/// drop, which is why calling it again is the answer.
///
/// A cut before the oldest record empties the log and leaves the segment named
/// for the record that comes next -- the shape a `compact` that keeps nothing
/// leaves.
pub fn truncateTo(log: *Self, io: Io, cut: Cut) Self.TruncateError!void {
    const holder = &log.segments.items[log.segmentIndex(cut.base_seq) orelse aegis.assert.never("a cut names a segment the log holds")];
    // A drop that stopped may have left the oldest segment silent, with the one
    // that says where the log begins among those about to go. A log none says
    // it of is left as silent as it was.
    if (log.start_said and cut.base_seq != log.segments.items[log.segments.items.len - 1].base_seq) try log.markStart(io, 0);
    log.closeActive(io);
    while (log.segments.items[log.segments.items.len - 1].base_seq.compare(holder.base_seq) == .gt) try log.dropNewest(io);

    const cuts = cut.offset != holder.bytes;
    if (cuts) {
        // The indexes describe the segment by its first record and its length,
        // and appends after the cut can bring it back to that length with
        // other records: they go first, so that no crash leaves one beside the
        // segment cut. With one that cannot be removed nothing is cut.
        log.releaseHeld(io);
        _ = try log.removeIndexes(io, holder.base_seq);
        try log.syncDir(io);
        const file = try log.dir.borrow().createFile(io, &segmentName(segment_extension, holder.base_seq), .{ .truncate = false });
        defer file.close(io);
        try file.setLength(io, cut.offset.raw());
        // What the log knows of it, should it not be read back.
        holder.bytes = cut.offset;
        holder.last_seq = cut.after;
        holder.index = .unchecked;
    }
    try log.load(io);
    // What is left is durable before the cut returns. The sync is one of the
    // segment cut and of any before it no sync has covered.
    if (cuts and log.options.sync != .never) try log.syncRecords(io, .all, .full);
    try log.settle(io);
}

/// Where the log is cut to end in the record `after`: the segment the cut
/// falls inside, by its first record, and the bytes of it that stay.
pub const Cut = struct { after: Seq, base_seq: Seq, offset: Bytes };

/// The cut that leaves `seq` the newest record, for `truncateTo`, or null when
/// nothing is after it. It reads and changes nothing, so a cut that cannot be
/// made is refused with every file as it was: `error.SeqTooOld` where `seq` is
/// further below the oldest record than the one before it, since there is no
/// record to truncate to, and `error.SeqInsideBatch` where an atomic batch has
/// records on both sides, since a batch is there whole or not at all. `seq` may
/// be one below the oldest record.
pub fn cutAfter(log: *Self, io: Io, seq: Seq) Self.TruncateError!?Cut {
    if (log.options.access == .read) return error.ReadOnly;
    if (log.segments.items.len == 0) return null;
    if (seq.compare(log.lastSeq()) != .lt) return null;
    if (seq.compare(log.baseSeq()) == .lt) return error.SeqTooOld;

    // The segment the cut falls inside: the one holding `seq`, or the oldest
    // one when the cut is before every record it holds.
    var holder = log.segments.items[0];
    for (log.segments.items) |segment| {
        if (segment.base_seq.compare(seq) != .gt and seq.compare(segment.last_seq) != .gt) holder = segment;
    }
    return .{ .after = seq, .base_seq = holder.base_seq, .offset = try log.offsetAfter(io, holder, seq) };
}

/// The byte offset inside `segment` at which the record after `seq` begins,
/// and `segment.bytes` when `seq` is the last record it holds. The records on
/// both sides of it are asked for the batch they were written in.
fn offsetAfter(log: *Self, io: Io, segment: Segment, seq: Seq) (OpenError || error{SeqInsideBatch})!Bytes {
    var scan = try log.scanOver(&.{segment}, values.no_bytes, .live, null);
    defer scan.deinit(io);
    var offset = segment.header_bytes;
    var index = values.no_records;
    while (try scan.next(io)) |line| : (index = values.plus(index, .fromRaw(1))) {
        const at = values.advance(segment.base_seq, index) catch return error.CorruptRecord;
        const past = at.compare(seq) == .gt;
        // A segment cut before its first record keeps no part of a batch.
        if (at.eql(seq) or (past and offset != segment.header_bytes)) {
            if (try batchIn(log.gpa, line)) |batch| {
                if (batch.first.compare(seq) != .gt and seq.compare(batch.last) == .lt) return error.SeqInsideBatch;
            }
        }
        if (past) break;
        offset = scan.position;
    }
    return offset;
}

/// The atomic batch the record of `text` was written in, or null for one in
/// none and for a line that is no record.
fn batchIn(gpa: Allocator, text: Unparsed) Allocator.Error!?envelopes.Batch {
    return (try fieldsOf(gpa, text) orelse return null).batchOf();
}

/// Rewrite the log keeping only the records after `keep_after_seq`.
///
/// Whole segments are unlinked. The one segment the cut falls inside is
/// rewritten to a neighbouring file, which is `fsync`ed and renamed into place
/// under the name of its new first record, so what is on the disk is always a
/// whole log. A crash between that rename and the unlinks leaves the replaced
/// segment behind, and whatever stood before it; the next `open` recognises
/// the shape and removes them.
///
/// The sequence number survives a log emptied this way, because a segment's
/// name is the record that will go into it.
pub fn compact(log: *Self, io: Io, keep_after_seq: Seq) Self.CompactError!void {
    if (log.options.access == .read) return error.ReadOnly;
    if (log.segments.items.len == 0) return;
    try log.syncUnlinks(io);
    // A log whose sequence is used up has no name left for the record that
    // would come next, which is what an empty one carries.
    const keep_from = try values.successor(values.lesser(keep_after_seq, log.lastSeq()));
    if (keep_from.compare(log.segments.items[0].base_seq) != .gt) return;

    var straddling: ?Segment = null;
    var aligned = false;
    for (log.segments.items) |segment| {
        if (segment.base_seq == keep_from) aligned = true;
        if (keep_from.compare(segment.base_seq) == .gt and keep_from.compare(segment.last_seq) != .gt) straddling = segment;
    }

    if (straddling) |segment| {
        try log.rewriteSegment(io, segment, keep_from);
    } else if (!aligned) {
        // The cut is past the newest record: every segment goes, and an empty
        // one named for the record that comes next carries the sequence and
        // the chain, as a rotation's does. So the segment being left is made
        // durable first, as a rotation makes it: a crash before the last
        // unlink leaves a log with old segments still in it, each whole.
        const chain = log.chain;
        log.rearranging = true;
        try log.trimPreallocation(io);
        if (log.options.sync != .never) try log.syncRecords(io, .all, .full);
        log.closeActive(io);
        const started = try log.startSegment(io, .{ .version = start_format, .base_seq = keep_from, .root = chain });
        var active = started.active;
        defer active.file.deinit(io);
        defer active.index_file.deinit(io);
        try active.writer.interface.flush();
    }

    if (aligned) {
        // Nothing was written: the segments left are the log, however many
        // of the older ones have gone. The first of them says so before.
        try log.markStart(io, log.segmentIndex(keep_from) orelse aegis.assert.never("a segment was found to start there"));
        while (log.segments.items[0].base_seq.compare(keep_from) == .lt) try log.dropOldest(io);
    } else for (log.segments.items) |segment| {
        if (segment.base_seq.compare(keep_from) != .lt) continue;
        try log.dropSegment(io, segment.base_seq);
    }
    try log.load(io);
    try log.settle(io);
}

/// Seal the active segment, if it holds a record, so that a rewrite can
/// reach every record: the next append starts a new one.
pub fn sealActive(log: *Self, io: Io) CompactError!void {
    if (log.options.access == .read) return error.ReadOnly;
    const segments = log.segments.items;
    if (segments.len == 0 or log.active == null) return;
    if (segments[segments.len - 1].count() == values.no_records) return;
    try log.rotate(io);
}

/// Rewrite sealed segment `base_seq` with each of its records that
/// `stubOf(context, line, out)` writes a stub for (into `out`; false keeps
/// the record) replaced by that stub, through a temporary renamed over it,
/// so that a crash leaves the old segment or the new one. A segment with a
/// stub in it says so in its header (`stub_format`, or `start_format` where
/// the log may begin at it). Its index and stream
/// index describe the old bytes, and go. False when no record changed: the
/// file is left alone. Call `reload` once the rewrites are done.
pub fn redactSegment(
    log: *Self,
    io: Io,
    base_seq: Seq,
    context: anytype,
    comptime stubOf: fn (@TypeOf(context), []const u8, *std.ArrayList(u8)) error{ OutOfMemory, CorruptRecord }!bool,
) CompactError!bool {
    if (log.options.access == .read) return error.ReadOnly;
    const at = log.segmentIndex(base_seq) orelse return false;
    // The active segment is written to; `sealActive` first.
    if (at == log.segments.items.len - 1 and log.active != null) return false;
    const segment = log.segments.items[at];
    const head = try log.readSegmentHeader(io, segment);
    var stub: std.ArrayList(u8) = .empty;
    defer stub.deinit(log.gpa);
    // Nothing is written until a record is found that is to be another.
    {
        var scan = try log.scanOver(&.{segment}, values.no_bytes, .live, null);
        defer scan.deinit(io);
        while (try scan.next(io)) |line| {
            stub.clearRetainingCapacity();
            if (try stubOf(context, line.readForParse(), &stub)) break;
        } else return false;
    }

    const name = segmentName(segment_extension, base_seq);
    var pending = try airlock.create(io, log.dir.borrow().*, &name, .{ .temp = .{ .random = temp_prefix } });
    // Before the publish this removes the temporary; after it, nothing.
    defer pending.discard(io);
    const writer = pending.writer(io, log.write_buf);
    var buffer: [longest_header.raw()]u8 = undefined;
    const header: SegmentHeader = .{ .version = @max(head.version, stub_format), .base_seq = base_seq, .root = head.root, .oldest = head.oldest };
    try writer.writeAll(header.line(&buffer));
    try writer.writeByte('\n');

    var scan = try log.scanOver(&.{segment}, values.no_bytes, .live, null);
    defer scan.deinit(io);
    while (try scan.next(io)) |line| {
        stub.clearRetainingCapacity();
        const bytes = line.readForParse();
        try writer.writeAll(if (try stubOf(context, bytes, &stub)) stub.items else bytes);
        try writer.writeByte('\n');
    }
    // The caches go before the segment is replaced: a stub can leave the
    // segment as long as it was, and a cache of the old records must not
    // outlive them, by a crash or by a removal that failed.
    log.releaseHeld(io);
    _ = try log.removeIndexes(io, base_seq);
    try log.syncDir(io);
    // The segment's length changes with its records.
    log.rearranging = true;
    _ = try pending.commit(io, .{ .level = .full, .blocking = log.options.blocking });
    return true;
}

/// Copy the records of `segment` from `keep_from` onward into a new segment
/// named for `keep_from`, durably, without holding the whole segment. The new
/// one says that the log may begin at it, which the segments before it go by.
fn rewriteSegment(log: *Self, io: Io, segment: Segment, keep_from: Seq) CompactError!void {
    const name = segmentName(segment_extension, keep_from);
    var pending = try airlock.create(io, log.dir.borrow().*, &name, .{ .temp = .{ .random = temp_prefix } });
    // Before the publish this removes the temporary; after it, nothing.
    defer pending.discard(io);
    const writer = pending.writer(io, log.write_buf);

    // From the start of the segment, so that the copy never depends on an
    // index: compaction is rare and one segment is bounded.
    var scan = try log.scanOver(&.{segment}, values.no_bytes, .live, null);
    defer scan.deinit(io);
    var index = values.no_records;
    var wrote_header = false;
    while (try scan.next(io)) |line| : (index = values.plus(index, .fromRaw(1))) {
        const seq = values.advance(segment.base_seq, index) catch return error.CorruptRecord;
        if (seq.compare(keep_from) == .lt) continue;
        if (!wrote_header) {
            // Records are copied byte for byte, so the new file's chain has
            // to root where the first of them links back to. That number is
            // in the record itself.
            const root = (try fieldsOf(log.gpa, line) orelse return error.CorruptRecord).backLink() orelse return error.CorruptRecord;
            var buffer: [longest_header.raw()]u8 = undefined;
            const header: SegmentHeader = .{
                .version = start_format,
                .base_seq = keep_from,
                .root = root,
            };
            try writer.writeAll(header.line(&buffer));
            try writer.writeByte('\n');
            wrote_header = true;
        }
        // As the file holds them: a record that is damage stays damage for
        // the next replay to name, not for a compaction to judge.
        try writer.writeAll(line.readForParse());
        try writer.writeByte('\n');
    }

    // What a segment of this name that is gone left behind would describe this
    // one too, were it as long. With one that cannot be removed nothing is
    // changed.
    if (try log.removeIndexes(io, keep_from)) try log.syncDir(io);

    // Let go of the active segment before anything is renamed: Windows refuses
    // to replace a file this process still has open. Its reservation must be
    // trimmed first, because after the rename this formerly active segment is
    // no longer newest and a crash must leave it looking sealed. The commit
    // flushes the writer, makes the copy durable, renames it over the segment
    // (retrying on Windows while a scanner holds the name) and makes the
    // rename durable.
    try log.trimPreallocation(io);
    log.closeActive(io);
    _ = try pending.commit(io, .{ .level = .full, .blocking = log.options.blocking });
}

//========================================================================
// Whole files beside the log.
//========================================================================

/// Write `bytes` under a temporary name beside `name`, make them durable,
/// rename them over `name` and make the rename durable (airlock's
/// `writeFile`), so a reader sees either the whole old file or the whole new
/// one. The temporary name is drawn at random, so two processes writing the
/// same file never write into one temporary; `open` removes the ones a crash
/// left behind.
///
/// This checks nothing about `Options.access`: whether a file is part of the
/// log is the caller's to know. A snapshot is; a named reader's cursor is not,
/// which is what lets a `.read` log keep one.
pub fn writeAtomic(log: *Self, io: Io, name: []const u8, bytes: []const u8) Self.WriteFileError!void {
    _ = try airlock.writeFile(io, log.dir.borrow().*, name, bytes, .{
        .create = .{ .temp = .{ .random = temp_prefix } },
        .commit = .{ .level = .data, .blocking = log.options.blocking },
    });
}

/// Write `bytes` under a temporary name beside `name` and rename them over
/// it, with no sync: a cache's file (an index), which a crash may leave old,
/// empty or torn, and which is rebuilt whenever it does not describe its
/// segment, so a sync would cost the append path for nothing. A reader still
/// sees the whole old file or the whole new one under the name.
pub fn writeCache(log: *Self, io: Io, name: []const u8, bytes: []const u8) Self.WriteFileError!void {
    _ = try airlock.writeFile(io, log.dir.borrow().*, name, bytes, .{
        .create = .{ .temp = .{ .random = temp_prefix } },
        .commit = .{ .level = .none, .blocking = log.options.blocking },
    });
}

/// Write `bytes` at `end`, the length of the file `name` beside the log, and
/// make them durable before it returns. A crash leaves what was before them,
/// and of them each part a disk writes at once (`written_at_once`) whole, or
/// zeros, or nothing.
pub fn extendFile(log: *Self, io: Io, name: []const u8, end: Bytes, bytes: []const u8) Self.OpenError!void {
    const file = try log.dir.borrow().openFile(io, name, .{ .mode = .write_only });
    defer file.close(io);
    try file.writePositionalAll(io, bytes, end.raw());
    _ = try syncFile(io, log.options.blocking, file, .full);
}

/// The bytes, at a multiple of as many, that a disk writes all of or none of:
/// the smallest sector there is. Larger ones hold a whole number of them.
pub const written_at_once: Bytes = .fromRaw(512);

/// `writeAtomic` over `<path>/snapshot`, which only a writer may replace.
pub fn writeSnapshot(log: *Self, io: Io, bytes: []const u8) Self.SnapshotError!void {
    if (log.options.access == .read) return error.ReadOnly;
    return log.writeAtomic(io, snapshot_name, bytes);
}

/// Remove `<path>/snapshot` and make its going durable: a snapshot that
/// describes records about to be cut must be gone before they are.
pub fn removeSnapshot(log: *Self, io: Io) (Io.Dir.DeleteFileError || SyncDirError || error{ReadOnly})!void {
    if (log.options.access == .read) return error.ReadOnly;
    log.dir.borrow().deleteFile(io, snapshot_name) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    try log.syncDir(io);
}

/// Whether the newest segment is known to be durable as it stands: its records,
/// its name and its first line. What its index says of it when it is sealed.
pub fn isWholeDurable(log: *const Self) bool {
    return log.isDurable(log.lastSeq()) and !log.name_unsynced and !log.head_unsynced;
}

/// Whether the newest segment is as it was closed: its index said that these
/// bytes were synced, and none was appended since. What a close wrote beside
/// it is of these records then.
pub fn isAsClosed(log: *const Self) bool {
    const closed = log.closed orelse return false;
    return log.segments.items[log.segments.items.len - 1].bytes == closed;
}

/// Whether every record through `seq` is known to be durable.
pub fn isDurable(log: *const Self, seq: Seq) bool {
    return !values.below(log.durable, seq);
}

/// Make every record through `seq`, each one published, durable whatever the
/// append sync policy: what a document that speaks for those records waits
/// for. A published record is in its file already, so nothing is flushed, and
/// nothing is synced for records known to be durable.
pub fn syncThrough(log: *Self, io: Io, seq: Seq) Self.SyncRecordsError!void {
    if (log.isDurable(seq)) return;
    if (log.active == null) return error.Poisoned;
    for ([_]Which{ .sealed, .all }) |which| {
        if (log.isDurable(seq)) return;
        log.syncRecords(io, which, .full) catch |err| switch (err) {
            error.WriteFailed => return error.Poisoned,
            else => |e| return e,
        };
    }
}

//========================================================================
// Copying a running log.
//========================================================================

pub const BackupError = OpenError || airlock.FileId.Error || airlock.Batch.Error || airlock.CreateError || airlock.CopyFromError || airlock.PruneError || error{BackupInPlace};

/// Copy a consistent view of the log into the directory `dest_path`, creating
/// it if it is not there, and report the newest sequence number the copy
/// holds.
///
/// What "consistent" means here, exactly:
///
/// * Segment and snapshot files from an earlier backup in `dest_path`, and
///   every index beside its segments, are removed first. Locks and reader
///   cursors there are left alone.
/// * Every sealed segment goes whole. A sealed segment was made durable by the
///   rotation that left it and cannot change again.
/// * The newest segment goes up to its last complete record *at the moment of
///   the call* — its length is measured and its newlines walked here, not
///   taken from what this process last read — so the copy ends at a record
///   boundary whoever is appending and however far they have got.
/// * The snapshot is copied first, so it can never name a record the copy does
///   not hold.
/// * The sealed indexes go with their segments, because they describe exactly
///   the bytes that were copied. The newest segment's does not: it describes
///   bytes that are still arriving, so the copy is opened without it and
///   builds its own, which is one scan of one segment.
/// * The lock is not copied. It is this directory's, and the copy makes its
///   own the first time it is opened for writing.
///
/// So the copy is a *prefix* of the log: every record in it is a record that
/// was in the log, in order, with no gap, and it opens as a journal. Records
/// appended after the call started may or may not be in it.
///
/// Taken by the writer, under the journal's lock, nothing can move underneath
/// it. Taken by a reader beside a live writer, the only thing that can is a
/// `compact` or a `dropSegmentsBefore` unlinking or replacing a segment while
/// it is being read, which comes back as an error rather than as a copy with a
/// hole in it, or with a record cut short: take it again.
pub fn backup(log: *Self, io: Io, dest_path: []const u8) Self.BackupError!Seq {
    if (log.rearranging) return error.WriteFailed;
    const cwd: Io.Dir = .cwd();
    // Made durable as the copy in it will be, a destination that is there too:
    // a copy that died may have made it and not synced its name. One that is a
    // symbolic link to a directory is that directory.
    _ = try airlock.makePath(io, cwd, dest_path, .{ .sync = .{ .level = .full, .blocking = log.options.blocking }, .sync_existing = true });
    var dest: OwnedDir = .init(try cwd.openDir(io, dest_path, .{ .iterate = true }));
    defer dest.deinit(io);
    // Copying a directory over itself would truncate the segments it was
    // reading. Nothing else here can tell the two apart.
    if (try sameDirectory(io, log.dir.borrow().*, dest.borrow().*)) return error.BackupInPlace;
    try log.clearBackup(io, dest.borrow().*);

    var copies: Copies = undefined;
    copies.init(dest.borrow().*, log.options.blocking);
    defer copies.release(io);
    if (log.segments.items.len == 0) {
        try copies.finish(io);
        return values.beginning;
    }

    // Everything this process has written goes into the files before anything
    // is read back out of them.
    if (log.active) |*active| {
        try active.writer.interface.flush();
        try active.index_writer.interface.flush();
    }

    // State: a truncated stream stays truncated in its copy. A reader may
    // take one newer than the segments it copies, which hides no more than
    // the journal already does.
    if (!try log.copyFile(io, &copies, truncations_name, null)) dest.borrow().deleteFile(io, truncations_name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    if (log.options.access == .write) {
        _ = try log.copyFile(io, &copies, snapshot_name, null);
    } else {
        // A reader cannot hold a concurrent writer still between observing a
        // snapshot and measuring the copied log. Leaving this optional cache
        // out is the only way to ensure it is never ahead of the backup.
        dest.borrow().deleteFile(io, snapshot_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
    }

    const newest = log.segments.items.len - 1;
    for (log.segments.items[0..newest]) |segment| {
        try log.copySealed(io, &copies, segment);
        _ = try log.copyFile(io, &copies, &segmentName(index_extension, segment.base_seq), null);
    }

    // The newest segment, measured now: a writer in another process may be
    // part-way through a record, and the bytes after its last newline are not
    // one yet.
    var last = log.segments.items[newest];
    const name = segmentName(segment_extension, last.base_seq);
    last.bytes = try log.fileLength(io, &name);
    // A batch the writer has not finished is not copied: the backup ends
    // where its last whole batch does.
    const scanned = try (try log.scanSegment(io, last, .newest, null)).settled();
    if (!try log.copyFile(io, &copies, &name, scanned.complete_bytes)) return error.FileNotFound;

    try copies.finish(io);
    return values.lastOf(last.base_seq, scanned.lines) orelse error.CorruptRecord;
}

/// How many copies a backup makes durable together, and so how many files it
/// holds open at once: well inside the 256 descriptors macOS gives a process
/// by default.
const backup_batch = 64;

/// The longest name a backup copies: a segment or an index.
const backup_name_bytes = name_digits + index_extension.len;

/// The prefix of a backup's temps: a copy is written under one beside its
/// name and renamed over it once whole, and a backup that crashed leaves
/// them for the next one to remove.
const backup_temp_prefix = ".backup-";

/// A backup's copies, made durable together through one airlock `Batch`,
/// where a commit per copy would flush the device once per copy. Each is a
/// pending: a temp beside its name, cloned where the filesystem shares
/// extents and copied otherwise (airlock's `Pending.copyFrom`), synced
/// through its own handle, which sees its writeback errors, and renamed
/// over the name, so nothing is ever under a backup's name torn. The batch
/// is committed a chunk at a time, so the temps held open never pass
/// `backup_batch`, and the last commit also syncs the destination
/// directory, which makes every name created or removed there durable.
const Copies = struct {
    /// `backup`'s, which closes it once the batch is done with it.
    dest: aegis.own.Unowned(Io.Dir),
    /// Where the batch runs its syncs: the log's `Options.blocking`.
    blocking: ?*airlock.Blocking,
    batch: airlock.Batch,
    slots: [backup_batch + 1]airlock.Batch.Slot,
    /// The copies of this chunk, each until the batch publishes it.
    pendings: [backup_batch]airlock.Pending,
    /// Their names, which a pending borrows until it ends.
    names: [backup_batch][backup_name_bytes]u8,
    len: usize,

    /// In place: the batch keeps a pointer to `slots`, and to each pending.
    fn init(c: *Copies, dest: Io.Dir, blocking: ?*airlock.Blocking) void {
        c.dest = .of(dest);
        c.blocking = blocking;
        c.batch = .init(&c.slots);
        c.len = 0;
    }

    /// `from` copied under `name`: its first `limit` bytes, or the whole of
    /// it, which may be a clone.
    fn add(c: *Copies, io: Io, from: Io.File, name: []const u8, limit: ?Bytes) BackupError!airlock.By {
        if (c.len == backup_batch) try c.flush(io, .files);
        const stored = c.names[c.len][0..name.len];
        @memcpy(stored, name);
        const p = &c.pendings[c.len];
        p.* = try airlock.create(io, c.dest.get(), stored, .{ .temp = .{ .random = backup_temp_prefix } });
        c.len += 1;
        const by = p.copyFrom(io, from, .{ .limit = if (limit) |l| l.raw() else null }) catch |err| switch (err) {
            // The file was longer a moment ago. Something is rewriting the
            // directory underneath this copy.
            error.EndOfStream => return error.TruncatedRecord,
            else => |e| return e,
        };
        c.batch.addPending(io, p, .replace);
        return by;
    }

    /// The copies added so far made durable and published, and with
    /// `.directory` the destination's names too.
    fn flush(c: *Copies, io: Io, what: enum { files, directory }) BackupError!void {
        if (what == .directory) c.batch.addDir(c.dest.get());
        _ = try c.batch.commit(io, .{ .level = .data, .blocking = c.blocking });
        c.endAll(io);
    }

    /// Every copy and the destination directory made durable.
    fn finish(c: *Copies, io: Io) BackupError!void {
        return c.flush(io, .directory);
    }

    /// After a failure: whatever the batch still holds, let go, and the
    /// temps not published removed.
    fn release(c: *Copies, io: Io) void {
        c.batch.reset(io);
        c.endAll(io);
    }

    fn endAll(c: *Copies, io: Io) void {
        for (c.pendings[0..c.len]) |*p| p.discard(io);
        c.len = 0;
    }
};

/// Copy a sealed segment into the backup, measured through the handle it is
/// copied from: a writer beside a reader's backup may put another file under
/// its name at any time.
///
/// A rotation trims a segment to its records before sealing it, so the file is
/// exactly them and goes whole, which is what lets the filesystem clone it.
/// One with zeros after them is copied as far as they go. One with anything
/// else there is not the segment this log read, but one a compaction wrote in
/// its place, and where that one's records end is not known here.
fn copySealed(log: *Self, io: Io, copies: *Copies, segment: Segment) BackupError!void {
    const name = segmentName(segment_extension, segment.base_seq);
    const from = try log.dir.borrow().openFile(io, &name, .{});
    defer from.close(io);
    const length: Bytes = .fromRaw(try from.length(io));
    const longer = values.below(segment.bytes, length);
    if (longer and try writtenBetween(io, from, segment.bytes, length) != values.no_bytes) return error.TruncatedRecord;
    const by = try copies.add(io, from, &name, if (length == segment.bytes) null else segment.bytes);
    if (by == .clone) log.clones += 1;
}

/// Copy `name` into the backup, either the first `bytes` of it or all of it.
/// False when there is no such file, which is not an error for a snapshot or
/// an index — neither is part of the log.
fn copyFile(log: *Self, io: Io, copies: *Copies, name: [:0]const u8, bytes: ?Bytes) BackupError!bool {
    const from = log.dir.borrow().openFile(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    defer from.close(io);
    // A whole file goes as a clone where the filesystem makes one: a sealed
    // segment is bytes that will never change again, and sharing their
    // extents makes a backup of a year of them the size of a directory
    // entry. A prefix -- the newest segment, up to its last whole record,
    // while a writer may still be appending -- is copied.
    if (try copies.add(io, from, name, bytes) == .clone) log.clones += 1;
    return true;
}

/// Remove the previous backup's log-owned files before writing a new view.
/// Locks and reader cursors belong to users of the destination and remain.
fn clearBackup(log: *Self, io: Io, dest: Io.Dir) OpenError!void {
    // The inventory is one temporary value: its list and every copied name
    // are released together, including a name whose insertion fails.
    var arena: std.heap.ArenaAllocator = .init(log.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;

    var iterator = dest.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const managed = std.mem.eql(u8, entry.name, snapshot_name) or
            parseNumberedName(entry.name, segment_extension) != null or
            parseNumberedName(entry.name, index_extension) != null or
            parseNumberedName(entry.name, stream_index_extension) != null or
            isFieldIndexName(entry.name);
        if (managed) try names.append(a, try a.dupe(u8, entry.name));
    }
    for (names.items) |name| try dest.deleteFile(io, name);
    // The temps of a backup that crashed. One running now into the same
    // destination would be removing these files too.
    _ = try airlock.pruneTemps(io, dest, backup_temp_prefix, .{ .older_than = .zero });
}

/// Whether `dest` is the directory this log lives in, by the filesystem's
/// identity of the two handles (device and inode, or volume and file id), so
/// a second path to the same directory — a symbolic link, a bind mount — is
/// caught where a comparison of paths would miss it. Failure to establish
/// identity stops the copy: treating an unknown destination as different can
/// open a source segment through the destination handle with truncation.
fn sameDirectory(io: Io, here: Io.Dir, there: Io.Dir) airlock.FileId.Error!bool {
    const a = try airlock.FileId.of(io, .{ .handle = here.handle, .flags = .{ .nonblocking = false } });
    const b = try airlock.FileId.of(io, .{ .handle = there.handle, .flags = .{ .nonblocking = false } });
    return a.eql(b);
}

//========================================================================
// Teardown.
//========================================================================

/// Flush the active segment, trim what was reserved past its records, make
/// it durable at the log's level and seal its index. The log stays open
/// whether or not this succeeds: `deinit` is still owed, and an append after
/// it carries on, reserving again.
pub fn finish(log: *Self, io: Io) Self.FinishError!void {
    // A change to the files stopped with no segment to write to.
    if (log.options.access == .write and log.active == null) return error.WriteFailed;
    if (log.active) |*active| {
        try active.writer.interface.flush();
        try log.trimPreallocation(io);
        if (log.options.sync != .never) try log.syncRecords(io, .all, .full);

        // The index is only a cache. Failure to finish it costs the next open
        // a scan and does not change whether the log itself was closed durably.
        active.index_writer.interface.flush() catch |err| {
            // The index is a rebuildable cache; record durability is handled separately.
            std.log.debug("optional index maintenance: {t}", .{err});
        };
        const segment = log.segments.items[log.segments.items.len - 1];
        if (segment.bytes != values.no_bytes) sealIndex(io, active.index_file.borrow().*, .{
            .segment_bytes = segment.bytes,
            .base_seq = segment.base_seq,
            .records = segment.count(),
            .times = segment.times,
            .interval = active.builder.interval,
            .proof = active.builder.proof,
            .synced = log.isWholeDurable(),
            .last_checksum = log.chain,
            .entries_checksum = active.builder.checksum.final(),
        }, log.options.sync, log.options.blocking) catch |err| {
            // The index is a rebuildable cache; record durability is handled separately.
            std.log.debug("optional index maintenance: {t}", .{err});
        };
    }
}

/// `finish` for a log about to be let go (`deinit`), which can fail at nothing:
/// what does not work is left for the next open to find.
pub fn close(log: *Self, io: Io) void {
    if (log.active) |*active| {
        // A record that is not in the file is none a sync can answer for.
        var written = true;
        active.writer.interface.flush() catch |err| {
            // Best-effort resource release cannot return errors; finish reports durability failures.
            std.log.debug("best-effort log release: {t}", .{err});
            written = false;
        };
        log.trimPreallocation(io) catch |err| {
            // Best-effort resource release cannot return errors; finish reports durability failures.
            std.log.debug("best-effort log release: {t}", .{err});
        };
        if (written and log.options.sync != .never) log.syncRecords(io, .all, .full) catch |err| {
            // Best-effort resource release cannot return errors; finish reports durability failures.
            std.log.debug("best-effort log release: {t}", .{err});
        };
        active.index_writer.interface.flush() catch |err| {
            // The index is a rebuildable cache; record durability is handled separately.
            std.log.debug("optional index maintenance: {t}", .{err});
        };
        // Leave the active index stamped with the length it describes, so that
        // the next open can take it rather than rebuild it. After a change that
        // stopped part-way there is none to leave: the file may hold part of a
        // batch, or zeros where the records counted were, and the next open has
        // to read it to know.
        const segment = log.segments.items[log.segments.items.len - 1];
        if (!log.write_failed and segment.bytes != values.no_bytes) sealIndex(io, active.index_file.borrow().*, .{
            .segment_bytes = segment.bytes,
            .base_seq = segment.base_seq,
            .records = segment.count(),
            .times = segment.times,
            .interval = active.builder.interval,
            .proof = active.builder.proof,
            .synced = log.isWholeDurable(),
            .last_checksum = log.chain,
            .entries_checksum = active.builder.checksum.final(),
        }, log.options.sync, log.options.blocking) catch |err| {
            // The index is a rebuildable cache; record durability is handled separately.
            std.log.debug("optional index maintenance: {t}", .{err});
        };
    }
}

/// Lets go of the log as it is: nothing written, the space a writer reserved
/// kept, the index not sealed, the repairs `load` found (`pending`) not made.
/// A writer's `close` goes before it. A log whose open its caller refused has
/// none: a refused open must leave the files as it found them, and a close
/// trims the reservation.
pub fn deinit(log: *Self, io: Io) void {
    if (log.active) |*active| {
        active.file.deinit(io);
        active.index_file.deinit(io);
        log.active = null;
    }
    log.releaseHeld(io);
    if (log.lock_file) |*file| file.deinit(io);
    log.segments.deinit(log.gpa);
    log.pending.deinit(log.gpa);
    log.dir.deinit(io);
    log.gpa.free(log.write_buf);
    log.gpa.free(log.index_buf);
    log.gpa.free(log.path);
    log.* = undefined;
}

comptime {
    aegis.assert.invariant(index_magic.len == @sizeOf(u64), "the index magic is one word");
    aegis.assert.invariant(index_entry_len == 2 * @sizeOf(u64) + @sizeOf(i64), "an index entry is a seq, an offset and a time");
    aegis.assert.invariant(index_header_len == 12 * @sizeOf(u64), "the index header is twelve words");
    aegis.assert.invariant(name_digits >= 20, "a segment name holds any record's seq");
}
