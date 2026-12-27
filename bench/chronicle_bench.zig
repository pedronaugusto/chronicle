//! The journal's throughput jobs. With no arguments it runs every workload
//! in turn in the working directory, a million records each (ten thousand
//! for the per-record fsync); `--smoke` runs them all at their smallest. One
//! workload alone:
//!
//!   chronicle-bench WORKLOAD INPUT PATH COUNT [MORE]
//!
//! INPUT is COUNT records of 200 bytes, `{"value":1,"padding":"xxx…"}` and a
//! newline each; `chronicle-bench input INPUT - COUNT` writes it. PATH is the
//! journal directory a workload writes, or reads after `prepare` (or
//! `raw_prepare`, whose INPUT is any JSON Lines file) wrote it there. Every
//! workload prints tab-separated rows: `chronicle`, the workload, the metric,
//! its value and its unit.
//!
//! Workloads: `input`, `prepare`, `append_no_fsync`, `append_fsync`,
//! `group_commit`, `atomic_commit` and `atomic_commit_baseline` (the same
//! batches as a group), `append_if` and `append_if_baseline`, `replay_all`,
//! `replay_from_n FROM [REPETITIONS]`, `follow_replay`, `follow_resume` and
//! `follow_rearm` `[WAKES]`, `clean_reopen [REPETITIONS]`, `raw_prepare`,
//! `raw_append` and `raw_replay_all`; and over streams, the records spread
//! round robin over a thousand of them (fewer when COUNT is less):
//! `append_to` (each append expecting the stream's exact version),
//! `stream_prepare`, then `read_stream [REPETITIONS]` (one whole stream) and
//! `stream_version [REPETITIONS]` (every stream's) over what it wrote; and
//! over field indexes, each record with an account (a thousand, round
//! robin), an amount (rising) and a region: `append_indexes_0`,
//! `append_indexes_1` and `append_indexes_3` (appends with none, one and
//! three indexes declared), `indexed_prepare`, then `read_indexed` (one
//! account's records) and `read_range` (a thousand amounts in a row)
//! `[REPETITIONS]`, each with a `_baseline` that replays the whole journal and
//! keeps the same records; and `unindexed_prepare` (no index declared), then
//! `build_indexes` over it with three.
/// Set once by `main` from `--smoke`: every workload once, at its smallest,
/// reading no clock, as `zig build test` runs it to keep it working.
var smoke = false;
const std = @import("std");
const aegis = @import("aegis");
const chronicle = @import("chronicle");
const strand = @import("strand");
const index = chronicle.index;

const record_bytes: usize = 200;
const prefix = "{\"value\":1,\"padding\":\"";

const Event = struct {
    value: u64,
    padding: []const u8,
};

const Journal = chronicle.Journal(Event);

/// One input record: the bytes every workload appends, 200 of them.
const input_line = prefix ++ @as([record_bytes - prefix.len - 3]u8, @splat('x')) ++ "\"}\n";

/// Write `count` records to `path`.
/// Removes a scratch directory, whether or not it is there.
fn scrub(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io, path) catch |err| std.log.warn("{s}: not removed ({t}); the next run clears it", .{ path, err });
}

fn writeInput(io: std.Io, path: []const u8, count: usize) !void {
    if (count == 0) return error.InvalidCount;
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    var offset: u64 = 0;
    for (0..count) |_| {
        try file.writePositionalAll(io, input_line, offset);
        offset += input_line.len;
    }
}

const Input = struct {
    bytes: []u8,
    event: Event,
    count: usize,

    fn load(io: std.Io, gpa: std.mem.Allocator, path: []const u8, count: usize) !Input {
        const needed = try std.math.mul(usize, count, record_bytes);
        const all = try gpa.alloc(u8, needed);
        errdefer gpa.free(all);
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        if (try file.readPositionalAll(io, all, 0) != needed or count == 0) return error.InvalidInput;
        const first = all[0..record_bytes];
        if (!std.mem.startsWith(u8, first, prefix) or !std.mem.endsWith(u8, first, "\"}\n")) return error.InvalidInput;
        return .{
            .bytes = all,
            .event = .{ .value = 1, .padding = first[prefix.len .. record_bytes - 3] },
            .count = count,
        };
    }

    fn deinit(input: *Input, gpa: std.mem.Allocator) void {
        gpa.free(input.bytes);
        input.* = undefined;
    }
};

fn options(sync: chronicle.Sync, access: chronicle.Access) Journal.Options {
    return .{
        .access = access,
        .sync = sync,
        .tail_records = .fromRaw(0),
        .tail_bytes = .fromRaw(0),
        .max_segment_bytes = .fromRaw(8 * 1024 * 1024),
        .verify_round_trip = false,
    };
}

fn seconds(started: std.Io.Timestamp, io: std.Io) f64 {
    const ns = started.durationTo(benchmarkNow(io)).toNanoseconds();
    return @as(f64, @floatFromInt(ns)) / 1_000_000_000.0;
}

fn printMetric(io: std.Io, workload: []const u8, metric: []const u8, value: f64, unit: []const u8) !void {
    var buffer: [512]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buffer);
    try out.interface.print("chronicle\t{s}\t{s}\t{d:.6}\t{s}\n", .{ workload, metric, value, unit });
    try out.interface.flush();
}

/// `writeBatches`, each batch all or nothing.
fn writeAtomicBatches(journal: *Journal, io: std.Io, input: Input, batch_len: usize) !void {
    var entries: [1000]Journal.Entry = undefined;
    var offset: usize = 0;
    while (offset < input.count) {
        const take = @min(batch_len, input.count - offset);
        for (entries[0..take], 0..) |*entry, i| {
            entry.* = .{ .at = .fromRaw(@intCast(offset + i + 1)), .event = input.event };
        }
        _ = try journal.appendAll(io, entries[0..take], .{ .commit = .atomic });
        offset += take;
    }
}

fn writeBatches(journal: *Journal, io: std.Io, input: Input, batch_len: usize) !void {
    var entries: [1000]Journal.Entry = undefined;
    if (batch_len > entries.len) return error.InvalidBatch;
    var offset: usize = 0;
    while (offset < input.count) {
        const take = @min(batch_len, input.count - offset);
        for (entries[0..take], 0..) |*entry, i| {
            entry.* = .{ .at = .fromRaw(@intCast(offset + i + 1)), .event = input.event };
        }
        _ = try journal.appendAll(io, entries[0..take], .{});
        offset += take;
    }
}

fn prepare(io: std.Io, gpa: std.mem.Allocator, input_path: []const u8, path: []const u8, count: usize) !void {
    var input = try Input.load(io, gpa, input_path, count);
    defer input.deinit(gpa);
    scrub(io, path);
    const journal = try Journal.open(gpa, io, path, options(.never, .write));
    defer journal.deinit(io);
    try writeBatches(journal, io, input, 1000);
}

fn appendWorkload(
    io: std.Io,
    gpa: std.mem.Allocator,
    input_path: []const u8,
    path: []const u8,
    count: usize,
    workload: []const u8,
) !void {
    var input = try Input.load(io, gpa, input_path, count);
    defer input.deinit(gpa);
    scrub(io, path);
    // A baseline does the plain operation and is reported under the name of
    // the one it is the baseline of, so the two are compared row for row.
    const baseline = std.mem.endsWith(u8, workload, "_baseline");
    const name = if (baseline) workload[0 .. workload.len - "_baseline".len] else workload;
    const policy: chronicle.Sync = if (std.mem.eql(u8, workload, "append_no_fsync") or std.mem.startsWith(u8, workload, "append_if")) .never else .always;
    const journal = try Journal.open(gpa, io, path, options(policy, .write));
    defer journal.deinit(io);

    const started = benchmarkNow(io);
    if (std.mem.eql(u8, workload, "group_commit") or std.mem.eql(u8, workload, "atomic_commit_baseline")) {
        try writeBatches(journal, io, input, 100);
    } else if (std.mem.eql(u8, workload, "atomic_commit")) {
        try writeAtomicBatches(journal, io, input, 100);
    } else if (std.mem.eql(u8, workload, "append_if")) {
        // One writer, its expectation always met: what the comparison under
        // the lock costs beside `append_no_fsync`.
        for (0..count) |i| _ = try journal.append(io, .fromRaw(@intCast(i + 1)), input.event, .{ .expect = .fromRaw(i) });
    } else {
        for (0..count) |i| _ = try journal.append(io, .fromRaw(@intCast(i + 1)), input.event, .{});
    }
    const elapsed = seconds(started, io);
    try printMetric(io, name, "records_per_second", @as(f64, @floatFromInt(count)) / elapsed, "records/s");
    if (std.mem.startsWith(u8, workload, "atomic_commit") or std.mem.eql(u8, workload, "group_commit")) {
        // What the batch members cost on the disk: bytes per record.
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var bytes: u64 = 0;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, chronicle.segment_extension)) continue;
            const file = try dir.openFile(io, entry.name, .{});
            defer file.close(io);
            bytes += try file.length(io);
        }
        try printMetric(io, name, "bytes_per_record", @as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(count)), "B");
    }
    if (std.mem.eql(u8, workload, "append_no_fsync")) {
        const mb = @as(f64, @floatFromInt(input.bytes.len)) / 1_000_000.0;
        try printMetric(io, workload, "megabytes_per_second", mb / elapsed, "MB/s");
    }
}

fn replay(io: std.Io, gpa: std.mem.Allocator, path: []const u8, count: usize, from: usize, workload: []const u8, repetitions: usize) !void {
    const journal = try Journal.open(gpa, io, path, options(.never, .read));
    defer journal.deinit(io);
    var elapsed: f64 = 0;
    for (0..repetitions) |_| {
        const started = benchmarkNow(io);
        const walk = try journal.replay(io, .fromRaw(from - 1));
        var seen: usize = 0;
        var sum: u64 = 0;
        while (try walk.next(io)) |record| {
            sum += record.event.value;
            seen += 1;
        }
        walk.deinit(io);
        elapsed += seconds(started, io);
        const expected = count - from + 1;
        if (seen != expected or sum != expected) return error.FoldMismatch;
    }
    if (std.mem.eql(u8, workload, "replay_all")) {
        try printMetric(io, workload, "records_per_second", @as(f64, @floatFromInt(count * repetitions)) / elapsed, "records/s");
    } else {
        try printMetric(io, workload, "elapsed", elapsed * 1000.0 / @as(f64, @floatFromInt(repetitions)), "ms");
    }
}

/// A reader following a live log: `wakes` times, one record is appended
/// (untimed) and the reader reads what is new (timed). `follow_replay`
/// starts each pass with `replay(cursor)`; `follow_resume` with
/// `replayAt(position)`, where the last pass ended; `follow_rearm` keeps one
/// replay and re-arms it from that position. The log starts `count` records long.
fn follow(io: std.Io, gpa: std.mem.Allocator, input_path: []const u8, path: []const u8, count: usize, wakes: usize, workload: []const u8) !void {
    var input = try Input.load(io, gpa, input_path, count);
    defer input.deinit(gpa);
    scrub(io, path);
    const journal = try Journal.open(gpa, io, path, options(.never, .write));
    defer journal.deinit(io);
    try writeBatches(journal, io, input, 1000);
    const rearm_at = std.mem.eql(u8, workload, "follow_rearm");
    const resume_at = std.mem.eql(u8, workload, "follow_resume");
    const reusable: ?*Journal.Replay = if (rearm_at) try journal.replayAt(io, .after(.fromRaw(count))) else null;
    defer if (reusable) |walk| walk.deinit(io);

    var cursor: chronicle.Seq = .fromRaw(count);
    var position: chronicle.Position = .after(cursor);
    var elapsed: f64 = 0;
    var seen: usize = 0;
    for (0..wakes) |i| {
        _ = try journal.append(io, .fromRaw(@intCast(count + i + 1)), input.event, .{});
        const started = benchmarkNow(io);
        if (reusable) |walk| {
            try walk.rearmAt(io, position);
            while (try walk.next(io)) |record| {
                seen += 1;
                cursor = record.seq;
            }
            position = walk.position();
        } else {
            const walk = if (resume_at) try journal.replayAt(io, position) else try journal.replay(io, cursor);
            while (try walk.next(io)) |record| {
                seen += 1;
                cursor = record.seq;
            }
            position = walk.position();
            walk.deinit(io);
        }
        elapsed += seconds(started, io);
    }
    if (seen != wakes or cursor != chronicle.Seq.fromRaw(count + wakes)) return error.FoldMismatch;
    try printMetric(io, workload, "per_wake", elapsed * 1_000_000.0 / @as(f64, @floatFromInt(wakes)), "us");
}

/// The streams a streams workload spreads its records over, round robin.
const max_streams: usize = 1000;

/// The ids of `count` records' streams, `s-0` to `s-999`, owned by `names`.
const Streams = struct {
    names: [][16]u8,
    ids: []chronicle.Stream,

    fn init(gpa: std.mem.Allocator, count: usize) !Streams {
        const n = @min(max_streams, count);
        const names = try gpa.alloc([16]u8, n);
        errdefer gpa.free(names);
        const ids = try gpa.alloc(chronicle.Stream, n);
        errdefer gpa.free(ids);
        for (names, ids, 0..) |*name, *id, i| id.* = try .of(try std.mem.print(name, "s-{d}", .{i}));
        return .{ .names = names, .ids = ids };
    }

    fn deinit(streams: *Streams, gpa: std.mem.Allocator) void {
        gpa.free(streams.ids);
        gpa.free(streams.names);
    }

    /// The records stream `j` holds after `count` were spread.
    fn held(streams: Streams, count: usize, j: usize) usize {
        const n = streams.ids.len;
        return count / n + @intFromBool(j < count % n);
    }
};

/// Record `i` appended to its stream, expecting the version the records
/// before it there left: none, then its count of them.
fn appendToStream(journal: *Journal, io: std.Io, streams: Streams, input: Input, i: usize) !void {
    const n = streams.ids.len;
    const expected: Journal.StreamExpected = if (i < n) .no_stream else .{ .exact = .fromRaw(i / n) };
    _ = try journal.append(io, .fromRaw(@intCast(i + 1)), input.event, .{ .stream = .{ .id = streams.ids[i % n], .expect = expected } });
}

/// `append_to` (timed, into a fresh journal) or `stream_prepare` (untimed,
/// for the reads).
fn streamAppend(io: std.Io, gpa: std.mem.Allocator, input_path: []const u8, path: []const u8, count: usize, workload: []const u8) !void {
    var input = try Input.load(io, gpa, input_path, count);
    defer input.deinit(gpa);
    var streams = try Streams.init(gpa, count);
    defer streams.deinit(gpa);
    scrub(io, path);
    const journal = try Journal.open(gpa, io, path, options(.never, .write));
    defer journal.deinit(io);
    const started = benchmarkNow(io);
    for (0..count) |i| try appendToStream(journal, io, streams, input, i);
    const elapsed = seconds(started, io);
    if (std.mem.eql(u8, workload, "append_to")) {
        try printMetric(io, workload, "records_per_second", @as(f64, @floatFromInt(count)) / elapsed, "records/s");
    }
}

/// One whole stream read `repetitions` times, a different stream each,
/// from a journal `stream_prepare` wrote with `count` records.
fn readStream(io: std.Io, gpa: std.mem.Allocator, path: []const u8, count: usize, repetitions: usize) !void {
    var streams = try Streams.init(gpa, count);
    defer streams.deinit(gpa);
    const journal = try Journal.open(gpa, io, path, options(.never, .read));
    defer journal.deinit(io);
    var elapsed: f64 = 0;
    var records: usize = 0;
    for (0..repetitions) |r| {
        const j = (r * 7) % streams.ids.len;
        const started = benchmarkNow(io);
        const walk = try journal.readStream(io, streams.ids[j], chronicle.no_version);
        var seen: usize = 0;
        while (try walk.next(io)) |_| seen += 1;
        walk.deinit();
        elapsed += seconds(started, io);
        if (seen != streams.held(count, j)) return error.FoldMismatch;
        records += seen;
    }
    try printMetric(io, "read_stream", "per_stream", elapsed * 1000.0 / @as(f64, @floatFromInt(repetitions)), "ms");
    try printMetric(io, "read_stream", "records_per_second", @as(f64, @floatFromInt(records)) / elapsed, "records/s");
}

/// Every stream's version, `repetitions` times over, from a journal
/// `stream_prepare` wrote with `count` records.
fn streamVersion(io: std.Io, gpa: std.mem.Allocator, path: []const u8, count: usize, repetitions: usize) !void {
    var streams = try Streams.init(gpa, count);
    defer streams.deinit(gpa);
    const journal = try Journal.open(gpa, io, path, options(.never, .read));
    defer journal.deinit(io);
    const started = benchmarkNow(io);
    for (0..repetitions) |_| for (streams.ids, 0..) |id, j| {
        const version = try journal.streamVersion(io, id);
        if (version != chronicle.StreamVersion.fromRaw(streams.held(count, j))) return error.FoldMismatch;
    };
    const calls = repetitions * streams.ids.len;
    try printMetric(io, "stream_version", "per_call", seconds(started, io) * 1_000_000_000.0 / @as(f64, @floatFromInt(calls)), "ns");
}

fn reopen(io: std.Io, gpa: std.mem.Allocator, path: []const u8, repetitions: usize) !void {
    var elapsed: f64 = 0;
    for (0..repetitions) |_| {
        const started = benchmarkNow(io);
        const journal = try Journal.open(gpa, io, path, options(.never, .read));
        elapsed += seconds(started, io);
        if (try journal.lastSeq(io) == chronicle.beginning) return error.EmptyJournal;
        journal.deinit(io);
    }
    try printMetric(io, "clean_reopen", "elapsed", elapsed * 1000.0 / @as(f64, @floatFromInt(repetitions)), "ms");
}

/// The accounts an indexed workload spreads its records over, round robin,
/// and the regions, so a read by account or region finds one record in so
/// many.
const accounts: usize = 1000;
const regions = [_][]const u8{ "north", "south", "east", "west", "centre", "coast", "hills", "plain" };

/// The indexed workloads' event: an account, an amount that rises with the
/// record and a region beside the input's padding, with the first `count` of
/// three indexes declared on them (account exact, amount ordered, region
/// exact over bytes).
fn IndexedEvent(comptime count: usize) type {
    return struct {
        value: u64,
        account: u64,
        amount: i64,
        region: []const u8,
        padding: []const u8,

        const Self = @This();
        pub const chronicle = .{ .indexes = switch (count) {
            0 => &.{},
            1 => &.{index("account", 1, .exact, accountOf)},
            3 => &.{
                index("account", 1, .exact, accountOf),
                index("amount", 1, .ordered, amountOf),
                index("region", 1, .exact, regionOf),
            },
            else => @compileError("zero, one or three indexes"),
        } };

        fn accountOf(e: Self) ?u64 {
            return e.account;
        }
        fn amountOf(e: Self) ?i64 {
            return e.amount;
        }
        fn regionOf(e: Self) ?[]const u8 {
            return e.region;
        }

        /// Record `i`'s event (from 0).
        fn of(i: usize, padding: []const u8) Self {
            return .{ .value = 1, .account = i % accounts, .amount = @intCast(i), .region = regions[i % regions.len], .padding = padding };
        }
    };
}

const Indexed3 = chronicle.Journal(IndexedEvent(3));

/// `append_indexes_N` (timed, N of 0, 1 and 3 indexes declared, into a fresh
/// journal) or `indexed_prepare` (untimed, three indexes, for the reads), or
/// `unindexed_prepare` (untimed, none, for `build_indexes`).
fn indexedAppend(comptime n: usize, io: std.Io, gpa: std.mem.Allocator, input_path: []const u8, path: []const u8, count: usize, workload: []const u8) !void {
    var input = try Input.load(io, gpa, input_path, count);
    defer input.deinit(gpa);
    scrub(io, path);
    const J = chronicle.Journal(IndexedEvent(n));
    var opened: J.Options = .{
        .sync = .never,
        .tail_records = .fromRaw(0),
        .tail_bytes = .fromRaw(0),
        .max_segment_bytes = .fromRaw(8 * 1024 * 1024),
        .verify_round_trip = false,
    };
    // A smoke run's few records seal segments too, so its reads and its build
    // cross sealed ones.
    if (smoke) opened.max_segment_records = .fromRaw(4);
    const journal = try J.open(gpa, io, path, opened);
    defer journal.deinit(io);
    const started = benchmarkNow(io);
    for (0..count) |i| _ = try journal.append(io, .fromRaw(@intCast(i + 1)), IndexedEvent(n).of(i, input.event.padding), .{});
    const elapsed = seconds(started, io);
    if (std.mem.startsWith(u8, workload, "append_indexes")) {
        try printMetric(io, workload, "records_per_second", @as(f64, @floatFromInt(count)) / elapsed, "records/s");
    }
}

fn indexedOptions() Indexed3.Options {
    return .{
        .access = .read,
        .sync = .never,
        .tail_records = .fromRaw(0),
        .tail_bytes = .fromRaw(0),
        .max_segment_bytes = .fromRaw(8 * 1024 * 1024),
        .verify_round_trip = false,
    };
}

/// One account's records (`read_indexed`) or a run of a thousand amounts
/// (`read_range`), `repetitions` times, a different one each, from a journal
/// `indexed_prepare` wrote with `count` records. A `_baseline` reads the
/// same records by a replay of the whole journal that keeps those with the
/// key, reported under the same name.
fn indexedRead(io: std.Io, gpa: std.mem.Allocator, path: []const u8, count: usize, repetitions: usize, workload: []const u8) !void {
    const baseline = std.mem.endsWith(u8, workload, "_baseline");
    const name = if (baseline) workload[0 .. workload.len - "_baseline".len] else workload;
    const by_range = std.mem.eql(u8, name, "read_range");
    const journal = try Indexed3.open(gpa, io, path, indexedOptions());
    defer journal.deinit(io);
    const span: usize = @min(accounts, count);
    var elapsed: f64 = 0;
    for (0..repetitions) |r| {
        const account: u64 = (r * 7) % @min(accounts, count);
        const lo: i64 = @intCast(((r * 7919) % (count / span)) * span);
        const hi: i64 = lo + @as(i64, @intCast(span)) - 1;
        const started = benchmarkNow(io);
        const walk = if (baseline)
            try journal.replay(io, chronicle.beginning)
        else if (by_range)
            try journal.readRange(io, "amount", lo, hi, .after(chronicle.beginning))
        else
            try journal.readIndexed(io, "account", account, .after(chronicle.beginning));
        var seen: usize = 0;
        while (try walk.next(io)) |record| {
            const held = if (by_range) record.event.amount >= lo and record.event.amount <= hi else record.event.account == account;
            if (held) seen += 1 else if (!baseline) return error.FoldMismatch;
        }
        walk.deinit(io);
        elapsed += seconds(started, io);
        const want = if (by_range) span else count / accounts + @intFromBool(account < count % accounts);
        if (seen != want) return error.FoldMismatch;
    }
    try printMetric(io, name, "per_read", elapsed * 1000.0 / @as(f64, @floatFromInt(repetitions)), "ms");
}

/// `buildIndexes` over a journal `unindexed_prepare` wrote with no index
/// declared, opened with three: every sealed segment's files written, one
/// call a segment.
fn buildIndexes(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !void {
    var opened = indexedOptions();
    opened.access = .write;
    const journal = try Indexed3.open(gpa, io, path, opened);
    defer journal.deinit(io);
    var segments: usize = 0;
    const started = benchmarkNow(io);
    while (try journal.buildIndexes(io)) |_| segments += 1;
    const elapsed = seconds(started, io);
    const status = try journal.indexStatus(io);
    if (segments == 0 or status.indexes[0].missing != 0) return error.FoldMismatch;
    try printMetric(io, "build_indexes", "per_segment", elapsed * 1000.0 / @as(f64, @floatFromInt(segments)), "ms");
}

// Raw-event case: each record carries generated JSON, cycled to `count`.
const RawJournal = chronicle.Journal(strand.json.Raw);

fn rawOptions(sync: chronicle.Sync, access: chronicle.Access) RawJournal.Options {
    return .{
        .access = access,
        .sync = sync,
        .tail_records = .fromRaw(0),
        .tail_bytes = .fromRaw(0),
        .max_segment_bytes = .fromRaw(8 * 1024 * 1024),
        .verify_round_trip = false,
    };
}

/// The whole input file as raw events. The file is the caller's own and the
/// default run's is 200 MB (a million records), so it has no limit: a
/// 64 MiB one stopped the default run at `raw_append` with `StreamTooLong`.
fn loadCorpus(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !struct { bytes: []u8, events: []strand.json.Raw } {
    const bytes = try aegis.own.readFile(io, .cwd(), path, gpa, .fromRaw(std.math.maxInt(u64)));
    var events: std.ArrayList(strand.json.Raw) = .empty;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| if (line.len != 0) try events.append(gpa, .{ .bytes = line });
    if (events.items.len == 0) return error.InvalidInput;
    return .{ .bytes = bytes, .events = try events.toOwnedSlice(gpa) };
}

fn rawWorkload(io: std.Io, gpa: std.mem.Allocator, corpus_path: []const u8, path: []const u8, count: usize, workload: []const u8) !void {
    const corpus = try loadCorpus(io, gpa, corpus_path);
    defer gpa.free(corpus.bytes);
    defer gpa.free(corpus.events);
    if (std.mem.eql(u8, workload, "raw_replay_all")) {
        const journal = try RawJournal.open(gpa, io, path, rawOptions(.never, .read));
        defer journal.deinit(io);
        const started = benchmarkNow(io);
        const walk = try journal.replay(io, chronicle.beginning);
        var seen: usize = 0;
        var bytes: usize = 0;
        while (try walk.next(io)) |record| {
            bytes += record.event.bytes.len;
            seen += 1;
        }
        walk.deinit(io);
        const elapsed = seconds(started, io);
        var want: usize = 0;
        for (0..count) |i| want += corpus.events[i % corpus.events.len].bytes.len;
        if (seen != count or bytes != want) return error.FoldMismatch;
        return printMetric(io, workload, "records_per_second", @as(f64, @floatFromInt(count)) / elapsed, "records/s");
    }
    scrub(io, path);
    const journal = try RawJournal.open(gpa, io, path, rawOptions(.never, .write));
    defer journal.deinit(io);
    const measuring = std.mem.eql(u8, workload, "raw_append");
    const started = if (measuring) benchmarkNow(io) else std.Io.Timestamp{ .nanoseconds = 0 };
    for (0..count) |i| _ = try journal.append(io, .fromRaw(@intCast(i + 1)), corpus.events[i % corpus.events.len], .{});
    const elapsed = if (measuring) seconds(started, io) else 1;
    if (measuring) {
        try printMetric(io, workload, "records_per_second", @as(f64, @floatFromInt(count)) / elapsed, "records/s");
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const all = try init.minimal.args.toSlice(init.arena.allocator());
    if (all.len == 1 or (all.len == 2 and std.mem.eql(u8, all[1], "--smoke"))) {
        smoke = all.len == 2;
        return everyWorkload(io, gpa);
    }
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = args.next();
    const workload = args.next() orelse return error.MissingWorkload;
    const input_path = args.next() orelse return error.MissingInput;
    const path = args.next() orelse return error.MissingPath;
    const count_text = args.next() orelse return error.MissingCount;
    const count = try std.fmt.parseInt(usize, count_text, 10);

    if (std.mem.eql(u8, workload, "input")) return writeInput(io, input_path, count);
    if (std.mem.eql(u8, workload, "prepare")) return prepare(io, gpa, input_path, path, count);
    if (std.mem.eql(u8, workload, "raw_prepare") or std.mem.eql(u8, workload, "raw_append") or
        std.mem.eql(u8, workload, "raw_replay_all"))
    {
        return rawWorkload(io, gpa, input_path, path, count, workload);
    }
    if (std.mem.eql(u8, workload, "append_no_fsync") or
        std.mem.eql(u8, workload, "append_fsync") or
        std.mem.eql(u8, workload, "group_commit") or std.mem.startsWith(u8, workload, "atomic_commit") or
        std.mem.startsWith(u8, workload, "append_if"))
    {
        return appendWorkload(io, gpa, input_path, path, count, workload);
    }
    if (std.mem.eql(u8, workload, "replay_all")) return replay(io, gpa, path, count, 1, workload, 1);
    if (std.mem.eql(u8, workload, "replay_from_n")) {
        const from_text = args.next() orelse return error.MissingFrom;
        const from = try std.fmt.parseInt(usize, from_text, 10);
        const repetitions = if (args.next()) |text| try std.fmt.parseInt(usize, text, 10) else 1;
        return replay(io, gpa, path, count, from, workload, repetitions);
    }
    if (std.mem.eql(u8, workload, "follow_replay") or std.mem.eql(u8, workload, "follow_resume") or
        std.mem.eql(u8, workload, "follow_rearm"))
    {
        const wakes = if (args.next()) |text| try std.fmt.parseInt(usize, text, 10) else 10_000;
        return follow(io, gpa, input_path, path, count, wakes, workload);
    }
    if (std.mem.eql(u8, workload, "append_to") or std.mem.eql(u8, workload, "stream_prepare")) {
        return streamAppend(io, gpa, input_path, path, count, workload);
    }
    if (std.mem.eql(u8, workload, "read_stream") or std.mem.eql(u8, workload, "stream_version")) {
        const repetitions = if (args.next()) |text| try std.fmt.parseInt(usize, text, 10) else 1;
        if (std.mem.eql(u8, workload, "read_stream")) return readStream(io, gpa, path, count, repetitions);
        return streamVersion(io, gpa, path, count, repetitions);
    }
    if (std.mem.eql(u8, workload, "clean_reopen")) {
        const repetitions = if (args.next()) |text| try std.fmt.parseInt(usize, text, 10) else 1;
        return reopen(io, gpa, path, repetitions);
    }
    if (std.mem.eql(u8, workload, "append_indexes_0") or std.mem.eql(u8, workload, "unindexed_prepare")) {
        return indexedAppend(0, io, gpa, input_path, path, count, workload);
    }
    if (std.mem.eql(u8, workload, "append_indexes_1")) return indexedAppend(1, io, gpa, input_path, path, count, workload);
    if (std.mem.eql(u8, workload, "append_indexes_3") or std.mem.eql(u8, workload, "indexed_prepare")) {
        return indexedAppend(3, io, gpa, input_path, path, count, workload);
    }
    if (std.mem.startsWith(u8, workload, "read_indexed") or std.mem.startsWith(u8, workload, "read_range")) {
        const repetitions = if (args.next()) |text| try std.fmt.parseInt(usize, text, 10) else 1;
        return indexedRead(io, gpa, path, count, repetitions, workload);
    }
    if (std.mem.eql(u8, workload, "build_indexes")) return buildIndexes(io, gpa, path);
    return error.UnknownWorkload;
}

/// Every workload in turn, in the working directory: the input, each append
/// into a fresh journal, then the reads over one prepared journal, the
/// raw-event case over the same input, and the streams.
fn everyWorkload(io: std.Io, gpa: std.mem.Allocator) !void {
    const count: usize = if (smoke) 10 else 1_000_000;
    const synced: usize = if (smoke) 2 else 10_000;
    const input = "input.jsonl";
    const scratch = "append";
    const prepared = "journal";
    try writeInput(io, input, count);
    try appendWorkload(io, gpa, input, scratch, count, "append_no_fsync");
    try appendWorkload(io, gpa, input, scratch, synced, "append_fsync");
    inline for (.{ "group_commit", "atomic_commit", "atomic_commit_baseline", "append_if", "append_if_baseline" }) |workload| {
        try appendWorkload(io, gpa, input, scratch, count, workload);
    }
    try prepare(io, gpa, input, prepared, count);
    try replay(io, gpa, prepared, count, 1, "replay_all", 1);
    try replay(io, gpa, prepared, count, count - count / 10, "replay_from_n", if (smoke) 1 else 20);
    try reopen(io, gpa, prepared, if (smoke) 1 else 100);
    inline for (.{ "follow_replay", "follow_resume", "follow_rearm" }) |workload| {
        try follow(io, gpa, input, scratch, count, if (smoke) 2 else 10_000, workload);
    }
    const raw = "raw";
    try rawWorkload(io, gpa, input, raw, count, "raw_append");
    try rawWorkload(io, gpa, input, raw, count, "raw_replay_all");
    const streamed = "streams";
    try streamAppend(io, gpa, input, scratch, count, "append_to");
    try streamAppend(io, gpa, input, streamed, count, "stream_prepare");
    try readStream(io, gpa, streamed, count, if (smoke) 2 else 100);
    try streamVersion(io, gpa, streamed, count, if (smoke) 1 else 100);
    const indexed = "indexed";
    try indexedAppend(0, io, gpa, input, scratch, count, "append_indexes_0");
    try indexedAppend(1, io, gpa, input, scratch, count, "append_indexes_1");
    try indexedAppend(3, io, gpa, input, scratch, count, "append_indexes_3");
    try indexedAppend(3, io, gpa, input, indexed, count, "indexed_prepare");
    inline for (.{ "read_indexed", "read_indexed_baseline", "read_range", "read_range_baseline" }) |workload| {
        const baseline = comptime std.mem.endsWith(u8, workload, "_baseline");
        try indexedRead(io, gpa, indexed, count, if (smoke) 2 else if (baseline) 5 else 100, workload);
    }
    try indexedAppend(0, io, gpa, input, scratch, count, "unindexed_prepare");
    try buildIndexes(io, gpa, scratch);
    scrub(io, scratch);
    scrub(io, prepared);
    scrub(io, raw);
    scrub(io, streamed);
    scrub(io, indexed);
}

// Smoke exercises correctness without sampling a benchmark clock.
/// The smoke run's clock: one tick a reading, so a smoke run times nothing.
var smoke_ticks: aegis.Atomic(Ticks) = .init(.fromRaw(0));
const Ticks = aegis.units.Count(enum { tick }, u32);
fn benchmarkNow(io: std.Io) std.Io.Timestamp {
    if (smoke) return .{ .nanoseconds = smoke_ticks.fetchAddWrapping(.fromRaw(1), .monotonic).raw() };
    return std.Io.Clock.awake.now(io);
}
