//! Reading backwards, the whole log and one stream: every walk back is held
//! to the walk forwards over the same files, record by record, and damage met
//! from behind to the same damage met from the front.

const std = @import("std");
const testing = std.testing;
const expect = @import("shakedown").expect;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
const Seq = chronicle.Seq;
const StreamVersion = chronicle.StreamVersion;

const Event = union(enum) {
    counted: struct { n: u32, text: []const u8 = "" },
};
const Journal = chronicle.Journal(Event);

/// A journal's directory under a fresh temporary one, and what a test copies.
const Place = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: []const u8,

    fn init() !Place {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
        const path = try Io.Dir.path.join(arena.allocator(), &.{ root, "log" });
        return .{ .tmp = tmp, .arena = arena, .path = path };
    }

    fn deinit(p: *Place) void {
        p.arena.deinit();
        p.tmp.cleanup();
    }

    /// The name of segment `base`, from the temporary directory.
    fn segment(p: *Place, base: u64) ![]const u8 {
        return Io.Dir.path.join(p.arena.allocator(), &.{ "log", &chronicle.segmentName(.fromRaw(base)) });
    }

    fn read(p: *Place, name: []const u8) ![]u8 {
        return p.tmp.dir.readFileAlloc(testing.io, name, p.arena.allocator(), .unlimited);
    }

    fn write(p: *Place, name: []const u8, bytes: []const u8) !void {
        try p.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
    }
};

/// A walk's records, as their lines, and the error that ended it.
const Walked = struct {
    lines: std.ArrayList([]const u8) = .empty,
    seqs: std.ArrayList(Seq) = .empty,
    failed: ?anyerror = null,

    fn take(walked: *Walked, a: std.mem.Allocator, record: Journal.Record) !void {
        try walked.lines.append(a, try a.dupe(u8, record.bytes));
        try walked.seqs.append(a, record.seq);
    }
};

fn forwards(a: std.mem.Allocator, journal: *Journal) !Walked {
    const io = testing.io;
    var walked: Walked = .{};
    const walk = try journal.replay(io, chronicle.beginning);
    defer walk.deinit(io);
    while (walk.next(io) catch |err| {
        walked.failed = err;
        return walked;
    }) |record| try walked.take(a, record);
    return walked;
}

fn backwards(a: std.mem.Allocator, journal: *Journal, before: ?Seq) !Walked {
    const io = testing.io;
    var walked: Walked = .{};
    const walk = try journal.replayBack(io, before);
    defer walk.deinit(io);
    while (walk.next(io) catch |err| {
        walked.failed = err;
        return walked;
    }) |record| try walked.take(a, record);
    return walked;
}

/// From every record, and from past both ends, the walk back is the walk
/// forwards up to there turned round.
fn expectMirrored(p: *Place, journal: *Journal) !void {
    const a = p.arena.allocator();
    const there = try forwards(a, journal);
    try expect.equal(@as(?anyerror, null), there.failed);
    const newest = (try journal.lastSeq(testing.io)).raw();
    for (0..newest + 4) |number| {
        const before: ?Seq = if (number == newest + 3) null else .fromRaw(number);
        const back = try backwards(a, journal, before);
        try expect.equal(@as(?anyerror, null), back.failed);
        var n: usize = there.lines.items.len;
        if (before) |seq| while (n > 0 and there.seqs.items[n - 1].compare(seq) != .lt) {
            n -= 1;
        };
        try expect.equal(n, back.lines.items.len);
        for (back.lines.items, 0..) |line, i| try testing.expectEqualStrings(there.lines.items[n - 1 - i], line);
    }
}

fn counted(n: u32) Journal.Entry {
    return .{ .at = .fromRaw(n), .event = .{ .counted = .{ .n = n } } };
}

/// Twenty records: alone, in batches of both kinds, and in two streams.
fn fill(journal: *Journal) !void {
    const io = testing.io;
    const a = try chronicle.Stream.of("a");
    const b = try chronicle.Stream.of("b");
    var n: u32 = 1;
    for (0..2) |_| {
        _ = try journal.append(io, .fromRaw(n), counted(n).event, .{});
        _ = try journal.append(io, .fromRaw(n + 1), counted(n + 1).event, .{ .stream = .{ .id = a } });
        _ = try journal.appendAll(io, &.{ counted(n + 2), counted(n + 3), counted(n + 4), counted(n + 5) }, .{ .commit = .atomic, .stream = .{ .id = b } });
        _ = try journal.append(io, .fromRaw(n + 6), counted(n + 6).event, .{ .stream = .{ .id = a } });
        _ = try journal.appendAll(io, &.{ counted(n + 7), counted(n + 8) }, .{ .stream = .{ .id = a } });
        _ = try journal.append(io, .fromRaw(n + 9), .{ .counted = .{ .n = n + 9, .text = &@as([200]u8, @splat('t')) } }, .{});
        n += 10;
    }
}

/// One segment and many, an index entry for every record and for none after
/// the first, and blocks shorter than a line. None syncs: no test here asks
/// what a power cut leaves, and a sync is most of a run.
const shapes = [_]Journal.Options{
    .{ .sync = .never },
    .{ .sync = .never, .max_segment_records = .fromRaw(3) },
    .{ .sync = .never, .max_segment_records = .fromRaw(1), .index_interval_bytes = .fromRaw(0) },
    .{ .sync = .never, .max_segment_records = .fromRaw(7), .index_interval_bytes = .fromRaw(300), .read_buffer_size = .fromRaw(16) },
    .{ .sync = .never, .index_interval_bytes = .fromRaw(0), .read_buffer_size = .fromRaw(5) },
    .{ .sync = .never, .preallocate_bytes = .fromRaw(8192) },
};

test "a walk back from any record is the walk forwards turned round" {
    const io = testing.io;
    for (shapes) |options| {
        var p = try Place.init();
        defer p.deinit();
        const journal = try Journal.open(testing.allocator, io, p.path, options);
        defer journal.deinit(io);
        // Nothing yet.
        try expectMirrored(&p, journal);
        try fill(journal);
        try expectMirrored(&p, journal);
        // As another process reads it.
        var reading = options;
        reading.access = .read;
        const reader = try Journal.open(testing.allocator, io, p.path, reading);
        defer reader.deinit(io);
        try expectMirrored(&p, reader);
    }
}

test "a walk back goes over stubs, and into a batch whose start was dropped" {
    const io = testing.io;
    for (shapes) |options| for ([_]u64{ 1, 4, 8, 15, 20 }) |through| {
        var p = try Place.init();
        defer p.deinit();
        const journal = try Journal.open(testing.allocator, io, p.path, options);
        defer journal.deinit(io);
        try fill(journal);
        try journal.truncateStreamBefore(io, try .of("b"), .fromRaw(7));
        try journal.compact(io, .fromRaw(through));
        try expectMirrored(&p, journal);
        _ = try journal.append(io, .fromRaw(99), counted(99).event, .{});
        try expectMirrored(&p, journal);
    };
}

/// Both walks of a journal whose files were changed under it end in the same
/// error, having read all but `between` of the records between them.
fn expectSameDamage(p: *Place, journal: *Journal, total: usize, between: usize) !void {
    const there = try forwards(p.arena.allocator(), journal);
    const back = try backwards(p.arena.allocator(), journal, null);
    try testing.expect(there.failed != null);
    try expect.equal(there.failed, back.failed);
    try expect.equal(total, there.lines.items.len + back.lines.items.len + between);
}

test "damage to any byte of a record is the same error from both sides" {
    const io = testing.io;
    var p = try Place.init();
    defer p.deinit();
    const journal = try Journal.open(testing.allocator, io, p.path, .{ .max_segment_records = .fromRaw(4) });
    defer journal.deinit(io);
    for (1..13) |n| _ = try journal.append(io, .fromRaw(@intCast(n)), counted(@intCast(n)).event, .{});
    const name = try p.segment(5);
    const whole = try p.read(name);
    // The second record of the middle segment.
    var lines = std.mem.splitScalar(u8, whole, '\n');
    const from = lines.next().?.len + 1 + lines.next().?.len + 1;
    const to = from + lines.next().?.len;
    for (from..to) |at| {
        const damaged = try p.arena.allocator().dupe(u8, whole);
        damaged[at] ^= 1;
        try p.write(name, damaged);
        try expectSameDamage(&p, journal, 12, 1);
    }
    // A walk from before the damage meets none, and goes to the beginning.
    const changed = try p.arena.allocator().dupe(u8, whole);
    changed[from + 10] ^= 1;
    try p.write(name, changed);
    const back = try backwards(p.arena.allocator(), journal, .fromRaw(6));
    try expect.equal(@as(?anyerror, null), back.failed);
    try expect.equalSlices(Seq, &.{ .fromRaw(5), .fromRaw(4), .fromRaw(3), .fromRaw(2), .fromRaw(1) }, back.seqs.items);
    // The newline after it: two records in one line.
    const joined = try p.arena.allocator().dupe(u8, whole);
    joined[to] = ' ';
    try p.write(name, joined);
    try expectSameDamage(&p, journal, 12, 2);
    try p.write(name, whole);
    try expectMirrored(&p, journal);
}

test "a record changed with its checksum breaks the chain from both sides" {
    const io = testing.io;
    // Ten digits each, of which the last six are free to change.
    const base = 1_000_000_000;
    const a_record = "{\"counted\":{\"n\":1000";
    var p = try Place.init();
    defer p.deinit();
    const journal = try Journal.open(testing.allocator, io, p.path, .{ .max_segment_records = .fromRaw(4) });
    defer journal.deinit(io);
    for (1..13) |n| _ = try journal.append(io, .fromRaw(@intCast(n)), counted(@intCast(base + n)).event, .{});
    const name = try p.segment(5);
    const whole = try p.read(name);
    const digits = std.mem.find(u8, whole, a_record ++ "000006,").? + a_record.len;
    const start = std.mem.findScalarLast(u8, whole[0..digits], '\n').? + 1;
    const end = std.mem.findScalarPos(u8, whole, digits, '\n').?;
    const sum_at = std.mem.findLast(u8, whole[0..end], ",\"c\":").?;
    // Another number whose checksum has as many digits, so that nothing moves. Most have ten, and
    // one with fewer may take many numbers to meet.
    const found = try p.arena.allocator().dupe(u8, whole);
    const room = found[sum_at + 5 .. end - 1];
    for (0..1_000_000) |other| {
        if (other == 6) continue;
        _ = try std.mem.print(found[digits..][0..6], "{d:0>6}", .{other});
        var buffer: [20]u8 = undefined;
        const sum = try std.mem.print(&buffer, "{d}", .{chronicle.checksum(found[start..sum_at])});
        if (sum.len != room.len) continue;
        @memcpy(room, sum);
        break;
    } else return error.NoChecksumFits;
    try p.write(name, found);
    // Every record reads; the link between two of them does not hold.
    try expectSameDamage(&p, journal, 12, 0);
    const there = try forwards(p.arena.allocator(), journal);
    try expect.equal(@as(?anyerror, error.BrokenChain), there.failed);

    // The same between two segments, by what the later one says is before it.
    const root = std.mem.find(u8, whole, "\"root\":").? + "\"root\":".len;
    const cut = try p.arena.allocator().dupe(u8, whole);
    cut[root] = if (cut[root] == '1') '2' else '1';
    try p.write(name, cut);
    try expectSameDamage(&p, journal, 12, 0);
}

test "a walk back and a compaction, a cut and an append beside it" {
    const io = testing.io;
    var p = try Place.init();
    defer p.deinit();
    const journal = try Journal.open(testing.allocator, io, p.path, .{ .max_segment_records = .fromRaw(3) });
    defer journal.deinit(io);
    for (1..13) |n| _ = try journal.append(io, .fromRaw(@intCast(n)), counted(@intCast(n)).event, .{});

    const walk = try journal.replayBack(io, null);
    defer walk.deinit(io);
    try expect.equal(Seq.fromRaw(12), (try walk.next(io)).?.seq);
    _ = try journal.append(io, .fromRaw(13), counted(13).event, .{});
    try journal.compact(io, .fromRaw(4));
    // It goes on in the files there are now, to the oldest there is now.
    for (0..7) |i| try expect.equal(Seq.fromRaw(11 - i), (try walk.next(io)).?.seq);
    try testing.expect(try walk.next(io) == null);

    const cut = try journal.replayBack(io, null);
    defer cut.deinit(io);
    try expect.equal(Seq.fromRaw(13), (try cut.next(io)).?.seq);
    try journal.truncateAfter(io, .fromRaw(6));
    try testing.expectError(error.DiscontinuousSeq, cut.next(io));
}

fn expectVersions(walk: *Journal.StreamReadBack, versions: []const u64) !void {
    for (versions) |version| {
        const record = try walk.next(testing.io) orelse return error.RecordsMissing;
        try expect.equal(StreamVersion.fromRaw(version), record.stream.?.version);
    }
    if (try walk.next(testing.io) != null) return error.RecordFromNowhere;
}

test "a stream read back is the stream turned round, to its point" {
    const io = testing.io;
    for (shapes) |options| {
        var p = try Place.init();
        defer p.deinit();
        const arena = p.arena.allocator();
        const journal = try Journal.open(testing.allocator, io, p.path, options);
        defer journal.deinit(io);
        try fill(journal);
        for ([_][]const u8{ "a", "b", "none" }) |id| {
            const stream = try chronicle.Stream.of(id);
            var lines: std.ArrayList([]const u8) = .empty;
            const there = try journal.readStream(io, stream, chronicle.no_version);
            defer there.deinit();
            while (try there.next(io)) |record| try lines.append(arena, try arena.dupe(u8, record.bytes));
            for (0..lines.items.len + 3) |number| {
                const before: ?StreamVersion = if (number == lines.items.len + 2) null else .fromRaw(number);
                const back = try journal.readStreamBack(io, stream, before);
                defer back.deinit();
                var n = if (before == null) lines.items.len else @min(lines.items.len, number -| 1);
                while (try back.next(io)) |record| {
                    n -= 1;
                    try testing.expectEqualStrings(lines.items[n], record.bytes);
                }
                try expect.equal(@as(usize, 0), n);
            }
        }
        // Eight records each: the last three of one, and none before them.
        const b = try chronicle.Stream.of("b");
        const walk = try journal.readStreamBack(io, b, null);
        defer walk.deinit();
        try expect.equal(StreamVersion.fromRaw(8), (try walk.next(io)).?.stream.?.version);
        // One appended since is not in the read; what the journal moves is.
        _ = try journal.append(io, .fromRaw(21), counted(21).event, .{ .stream = .{ .id = b } });
        try journal.truncateStreamBefore(io, b, .fromRaw(6));
        try journal.compact(io, .fromRaw(3));
        try expectVersions(walk, &.{ 7, 6 });
        const after = try journal.readStreamBack(io, b, null);
        defer after.deinit();
        try expectVersions(after, &.{ 9, 8, 7, 6 });
    }
}

test "a walk back that memory runs out for says so, and leaves nothing" {
    const io = testing.io;
    var p = try Place.init();
    defer p.deinit();
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    const journal = try Journal.open(failing.allocator(), io, p.path, .{ .max_segment_records = .fromRaw(3) });
    defer journal.deinit(io);
    try fill(journal);
    const Walk = struct {
        fn log(j: *Journal) !void {
            const walk = try j.replayBack(testing.io, .fromRaw(12));
            defer walk.deinit(testing.io);
            var n: u64 = 11;
            while (try walk.next(testing.io)) |record| : (n -= 1) try expect.equal(Seq.fromRaw(n), record.seq);
            try expect.equal(@as(u64, 0), n);
        }
        fn stream(j: *Journal) !void {
            const walk = try j.readStreamBack(testing.io, try .of("a"), null);
            defer walk.deinit();
            var n: u64 = 8;
            while (try walk.next(testing.io)) |record| : (n -= 1) try expect.equal(StreamVersion.fromRaw(n), record.stream.?.version);
            try expect.equal(@as(u64, 0), n);
        }
    };
    inline for (.{ Walk.log, Walk.stream }) |walk| {
        var n: usize = 0;
        while (true) : (n += 1) {
            failing.fail_index = failing.alloc_index + n;
            failing.has_induced_failure = false;
            const done = walk(journal);
            const refused = failing.has_induced_failure;
            failing.fail_index = std.math.maxInt(usize);
            if (done) |_| {
                if (!refused) break;
            } else |err| if (err != error.OutOfMemory) return err;
        }
        try testing.expect(n > 0);
    }
}
