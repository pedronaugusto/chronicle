//! Many streams in one journal: versions, expectations, reads of one
//! stream, the stream indexes beside sealed segments, the heads kept in
//! memory, and truncation. Every test opens a real journal on a real
//! directory, except the one that runs the model on a simulated disk.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const expect = @import("shakedown").expect;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
const shakedown = @import("shakedown");
const seam = @import("airlock.testing");

const os = builtin.target.os.tag;
/// The simulated disk's names, as this platform's file systems compare them.
const names: @FieldType(shakedown.Sim.Fs.Options, "names") = if (os.isDarwin()) .darwin else if (os == .windows) .windows else .posix;

const Event = union(enum) {
    deposited: struct { amount: u32 },
    withdrew: struct { amount: u32 },
};

const Journal = chronicle.Journal(Event);
const Stream = chronicle.Stream;
const StreamVersion = chronicle.StreamVersion;
const Seq = chronicle.Seq;

fn stream(id: []const u8) Stream {
    return Stream.of(id) catch unreachable; // unreachable: the tests name valid ids
}

fn deposit(amount: u32) Event {
    return .{ .deposited = .{ .amount = amount } };
}

/// A journal's directory under a fresh temporary one.
const Place = struct {
    tmp: testing.TmpDir,
    path: []u8,

    fn init() !Place {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        return .{ .tmp = tmp, .path = try std.Io.Dir.path.join(testing.allocator, &.{ root, "log" }) };
    }

    fn deinit(p: *Place) void {
        testing.allocator.free(p.path);
        p.tmp.cleanup();
    }
};

/// The name of segment `base`'s stream index.
fn sdxName(buf: *[64]u8, base: u64) []const u8 {
    const log_name = chronicle.segmentName(.fromRaw(base));
    const stem = log_name[0 .. log_name.len - chronicle.segment_extension.len];
    return std.mem.print(buf, "{s}.sdx", .{stem}) catch unreachable; // unreachable: 64 bytes hold any segment's name
}

/// The amounts of `id`'s records from `from` on, in order.
fn amounts(io: Io, journal: *Journal, id: []const u8, from: StreamVersion, out: []u32) ![]u32 {
    const walk = try journal.readStream(io, stream(id), from);
    defer walk.deinit();
    var n: usize = 0;
    var expect_version: ?StreamVersion = null;
    while (try walk.next(io)) |record| {
        const at = record.stream.?;
        try testing.expectEqualStrings(id, at.id);
        if (expect_version) |v| try expect.equal(v, at.version);
        expect_version = try at.version.successor();
        out[n] = record.event.deposited.amount;
        n += 1;
    }
    return out[0..n];
}

test "each stream numbers its own records, and a record carries its stream inside its checksum" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, .{});
    defer journal.deinit(io);

    const a1 = try journal.append(io, .fromRaw(1), deposit(10), .{ .stream = .{ .id = stream("acct-a"), .expect = .no_stream } });
    const b1 = try journal.append(io, .fromRaw(2), deposit(20), .{ .stream = .{ .id = stream("acct-b") } });
    _ = try journal.append(io, .fromRaw(3), deposit(99), .{});
    const a2 = try journal.append(io, .fromRaw(4), deposit(11), .{ .stream = .{ .id = stream("acct-a"), .expect = .{ .exact = .fromRaw(1) } } });
    try expect.equal(Seq.fromRaw(1), a1.seq);
    try expect.equal(StreamVersion.fromRaw(1), a1.version.?);
    try expect.equal(StreamVersion.fromRaw(1), b1.version.?);
    try expect.equal(Seq.fromRaw(4), a2.seq);
    try expect.equal(StreamVersion.fromRaw(2), a2.version.?);

    // The global sequence holds every record; each says its stream.
    const walk = try journal.replay(io, chronicle.beginning);
    defer walk.deinit(io);
    var streams_seen: [4]?u64 = undefined;
    var n: usize = 0;
    while (try walk.next(io)) |record| : (n += 1) {
        streams_seen[n] = if (record.stream) |at| at.version.raw() else null;
        if (record.stream) |at| try testing.expect(std.mem.find(u8, record.bytes, at.id) != null);
    }
    try expect.equal(4, n);
    try expect.equal(@as(?u64, null), streams_seen[2]);
    try expect.equal(@as(?u64, 2), streams_seen[3]);

    var buf: [8]u32 = undefined;
    try expect.equalSlices(u32, &.{ 10, 11 }, try amounts(io, journal, "acct-a", chronicle.no_version, &buf));
    try expect.equalSlices(u32, &.{11}, try amounts(io, journal, "acct-a", .fromRaw(2), &buf));
    try expect.equalSlices(u32, &.{20}, try amounts(io, journal, "acct-b", chronicle.no_version, &buf));
    try expect.equalSlices(u32, &.{}, try amounts(io, journal, "acct-c", chronicle.no_version, &buf));
    try expect.equal(StreamVersion.fromRaw(2), try journal.streamVersion(io, stream("acct-a")));
    try expect.equal(chronicle.no_version, try journal.streamVersion(io, stream("acct-c")));
}

test "a copied record's stream is the copy's own, and outlives the journal" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const batch = batch: {
        const journal = try Journal.open(testing.allocator, io, place.path, .{});
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), deposit(1), .{});
        _ = try journal.append(io, .fromRaw(2), deposit(2), .{ .stream = .{ .id = stream("acct-a") } });
        break :batch try journal.copySince(testing.allocator, io, chronicle.beginning);
    };
    defer batch.deinit();
    const records = batch.records();
    try expect.equal(2, records.len);
    try testing.expect(records[0].stream == null);
    const in = records[1].stream.?;
    try testing.expectEqualStrings("acct-a", in.id);
    try expect.equal(StreamVersion.fromRaw(1), in.version);
    // A slice of the record's own line, as every record's is.
    const at = std.mem.find(u8, records[1].bytes, "acct-a").?;
    try testing.expect(in.id.ptr == records[1].bytes.ptr + at);
}

test "an append that expects what the stream does not hold writes nothing" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, .{});
    defer journal.deinit(io);

    try expect.failure(error.WrongExpectedVersion, journal.append(io, .fromRaw(1), deposit(1), .{ .stream = .{ .id = stream("s"), .expect = .exists } }));
    try expect.failure(error.WrongExpectedVersion, journal.append(io, .fromRaw(1), deposit(1), .{ .stream = .{ .id = stream("s"), .expect = .{ .exact = .fromRaw(1) } } }));
    _ = try journal.append(io, .fromRaw(1), deposit(1), .{ .stream = .{ .id = stream("s"), .expect = .no_stream } });
    try expect.failure(error.WrongExpectedVersion, journal.append(io, .fromRaw(2), deposit(2), .{ .stream = .{ .id = stream("s"), .expect = .no_stream } }));
    try expect.failure(error.WrongExpectedVersion, journal.append(io, .fromRaw(2), deposit(2), .{ .stream = .{ .id = stream("s"), .expect = .{ .exact = .fromRaw(2) } } }));
    _ = try journal.append(io, .fromRaw(2), deposit(2), .{ .stream = .{ .id = stream("s"), .expect = .exists } });
    try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
    try expect.equal(StreamVersion.fromRaw(2), try journal.streamVersion(io, stream("s")));
}

test "a stream's records in sealed segments are found through their stream indexes, after a reopen too" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const options: Journal.Options = .{ .max_segment_records = .fromRaw(3) };
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options);
        defer journal.deinit(io);
        for (0..10) |i| {
            const id: []const u8 = if (i % 2 == 0) "even" else "odd";
            _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream(id) } });
        }
        try testing.expect(try journal.segmentCount(io) >= 3);
        var buf: [8]u32 = undefined;
        try expect.equalSlices(u32, &.{ 0, 2, 4, 6, 8 }, try amounts(io, journal, "even", chronicle.no_version, &buf));
    }
    // Every sealed segment has its stream index.
    var dir = try Io.Dir.cwd().openDir(io, place.path, .{ .iterate = true });
    defer dir.close(io);
    var sidecars: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".sdx")) sidecars += 1;
    }
    try testing.expect(sidecars >= 2);

    const journal = try Journal.open(testing.allocator, io, place.path, options);
    defer journal.deinit(io);
    try expect.equal(StreamVersion.fromRaw(5), try journal.streamVersion(io, stream("even")));
    try expect.equal(StreamVersion.fromRaw(5), try journal.streamVersion(io, stream("odd")));
    var buf: [8]u32 = undefined;
    try expect.equalSlices(u32, &.{ 1, 3, 5, 7, 9 }, try amounts(io, journal, "odd", chronicle.no_version, &buf));
    try expect.equalSlices(u32, &.{ 7, 9 }, try amounts(io, journal, "odd", .fromRaw(4), &buf));
    const next = try journal.append(io, .fromRaw(10), deposit(10), .{ .stream = .{ .id = stream("odd"), .expect = .{ .exact = .fromRaw(5) } } });
    try expect.equal(StreamVersion.fromRaw(6), next.version.?);
}

test "a stream index that is missing or damaged is rebuilt from its segment" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const options: Journal.Options = .{ .max_segment_records = .fromRaw(2) };
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options);
        defer journal.deinit(io);
        for (0..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream("s") } });
    }
    var dir = try Io.Dir.cwd().openDir(io, place.path, .{ .iterate = true });
    defer dir.close(io);
    var name: [64]u8 = undefined;
    try dir.deleteFile(io, sdxName(&name, 1));
    try dir.writeFile(io, .{ .sub_path = sdxName(&name, 3), .data = "not an index" });

    const journal = try Journal.open(testing.allocator, io, place.path, options);
    defer journal.deinit(io);
    var buf: [8]u32 = undefined;
    try expect.equalSlices(u32, &.{ 0, 1, 2, 3, 4, 5 }, try amounts(io, journal, "s", chronicle.no_version, &buf));
}

/// A stream index in the format before, as its encoder wrote it, of segment `base` whose file is `segment_bytes` long: one stream,
/// `id`, with one record at `version`, `seq` and `offset`.
fn oldStreamIndex(buf: []u8, base: u64, segment_bytes: u64, id: []const u8, version: u64, seq: u64, offset: u64) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("chronsdx") catch unreachable; // unreachable: the tests give room
    for ([_]u32{ 1, 1, 1, 0 }) |v| w.writeInt(u32, v, .little) catch unreachable; // format, streams, filter words, pad
    w.writeInt(u64, base, .little) catch unreachable;
    w.writeInt(u64, segment_bytes, .little) catch unreachable;
    w.writeInt(u64, std.math.maxInt(u64), .little) catch unreachable; // a filter that holds every id
    w.writeByte(@intCast(id.len)) catch unreachable;
    w.writeAll(id) catch unreachable;
    w.writeInt(u32, 1, .little) catch unreachable;
    for ([_]u64{ version, seq, offset }) |v| w.writeInt(u64, v, .little) catch unreachable;
    const body = w.buffered();
    w.writeInt(u32, std.hash.crc.@"CRC-32/ISCSI".hash(body), .little) catch unreachable;
    return w.buffered();
}

test "a stream index of the format before, whole and checked as it was, is read as none and rebuilt" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const options: Journal.Options = .{ .max_segment_records = .fromRaw(2) };
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options);
        defer journal.deinit(io);
        for (0..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream("s") } });
    }
    var dir = try Io.Dir.cwd().openDir(io, place.path, .{ .iterate = true });
    defer dir.close(io);
    var name: [64]u8 = undefined;
    // Segment 1's index in the old format, saying what its records do not: stream "s" at version 9.
    const segment = try dir.readFileAlloc(io, &chronicle.segmentName(.fromRaw(1)), testing.allocator, .unlimited);
    defer testing.allocator.free(segment);
    var old: [128]u8 = undefined;
    try dir.writeFile(io, .{ .sub_path = sdxName(&name, 1), .data = oldStreamIndex(&old, 1, segment.len, "s", 9, 1, 0) });

    const journal = try Journal.open(testing.allocator, io, place.path, options);
    defer journal.deinit(io);
    var buf: [8]u32 = undefined;
    try expect.equalSlices(u32, &.{ 0, 1, 2, 3, 4, 5 }, try amounts(io, journal, "s", chronicle.no_version, &buf));
    try expect.equal(StreamVersion.fromRaw(6), try journal.streamVersion(io, stream("s")));
    // The one read in its place is this format's.
    const rebuilt = try dir.readFileAlloc(io, sdxName(&name, 1), testing.allocator, .unlimited);
    defer testing.allocator.free(rebuilt);
    try testing.expectEqualStrings("chroncdx", rebuilt[0..8]);
}

test "streams past the heads kept in memory are found in the segments, each at its version" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, .{ .max_segment_records = .fromRaw(4), .stream_heads = 2 });
    defer journal.deinit(io);
    var name: [16]u8 = undefined;
    for (0..3) |round| {
        for (0..12) |i| {
            const id = try std.mem.print(&name, "s{d}", .{i});
            const appended = try journal.append(io, .fromRaw(0), deposit(@intCast(i)), .{ .stream = .{ .id = stream(id), .expect = .{ .exact = .fromRaw(round) } } });
            try expect.equal(StreamVersion.fromRaw(round + 1), appended.version.?);
        }
    }
    for (0..12) |i| {
        const id = try std.mem.print(&name, "s{d}", .{i});
        try expect.equal(StreamVersion.fromRaw(3), try journal.streamVersion(io, stream(id)));
    }
    try expect.equal(chronicle.no_version, try journal.streamVersion(io, stream("s12")));
}

test "a stream no segment holds is looked up in the filters kept in memory, however many segments there are" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    for ([_]usize{ 4, 8 }) |sealed| {
        var place = try Place.init();
        defer place.deinit();
        const journal = try Journal.open(testing.allocator, io, place.path, .{ .sync = .never, .max_segment_records = .fromRaw(2) });
        defer journal.deinit(io);
        for (0..2 * sealed + 1) |i| _ = try journal.append(io, .fromRaw(0), deposit(@intCast(i)), .{ .stream = .{ .id = stream("held") } });
        try expect.equal(sealed + 1, try journal.segmentCount(io));

        // The first lookup reads each sealed segment's stream index, once.
        var opened = fio.count(.dirOpenFile);
        try expect.equal(chronicle.no_version, try journal.streamVersion(io, stream("first")));
        try expect.equal(opened + sealed, fio.count(.dirOpenFile));
        // Every one after it, a new stream's append and a read among them, opens none.
        opened = fio.count(.dirOpenFile);
        try expect.equal(chronicle.no_version, try journal.streamVersion(io, stream("second")));
        _ = try journal.append(io, .fromRaw(0), deposit(1), .{ .stream = .{ .id = stream("third"), .expect = .no_stream } });
        const none = try journal.readStream(io, stream("fourth"), chronicle.no_version);
        defer none.deinit();
        try testing.expect(try none.next(io) == null);
        try expect.equal(opened, fio.count(.dirOpenFile));
        // What the segments do hold is still found in them.
        const held = try journal.readStream(io, stream("held"), chronicle.no_version);
        defer held.deinit();
        var n: usize = 0;
        while (try held.next(io)) |_| n += 1;
        try expect.equal(2 * sealed + 1, n);
    }
}

test "a clean close leaves the newest segment's stream index, and the first call after an open takes it" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    // An entry for each record, or the open's tail of one would read the others.
    const options: Journal.Options = .{ .tail_records = .fromRaw(1), .index_interval_bytes = .fromRaw(16) };
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options);
        defer journal.deinit(io);
        for (0..6) |i| _ = try journal.append(io, .fromRaw(0), deposit(@intCast(1000 + i)), .{ .stream = .{ .id = stream(if (i % 2 == 0) "even" else "odd") } });
    }
    var dir = try Io.Dir.cwd().openDir(io, place.path, .{});
    defer dir.close(io);
    var name: [64]u8 = undefined;
    // A record changed since: what reads the segment is refused, and only that.
    const segment = try dir.readFileAlloc(io, &chronicle.segmentName(.fromRaw(1)), testing.allocator, .unlimited);
    defer testing.allocator.free(segment);
    segment[std.mem.find(u8, segment, ":1002}").? + 1] = '9';
    try dir.writeFile(io, .{ .sub_path = &chronicle.segmentName(.fromRaw(1)), .data = segment });
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options);
        defer journal.deinit(io);
        try expect.equal(StreamVersion.fromRaw(3), try journal.streamVersion(io, stream("even")));
        try expect.equal(StreamVersion.fromRaw(3), try journal.streamVersion(io, stream("odd")));
        var buf: [4]u32 = undefined;
        try expect.equalSlices(u32, &.{ 1001, 1003, 1005 }, try amounts(io, journal, "odd", chronicle.no_version, &buf));
    }
    // Without it, the first call that names a stream reads the segment.
    try dir.deleteFile(io, sdxName(&name, 1));
    const journal = try Journal.open(testing.allocator, io, place.path, options);
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(6), try journal.lastSeq(io));
    try expect.failure(error.ChecksumMismatch, journal.streamVersion(io, stream("odd")));
}

test "the newest segment's stream index goes when nothing says the segment was synced, and is not taken past an append" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, place.path, .{});
        defer journal.deinit(io);
        for (0..3) |i| _ = try journal.append(io, .fromRaw(0), deposit(@intCast(i)), .{ .stream = .{ .id = stream("s") } });
    }
    var dir = try Io.Dir.cwd().openDir(io, place.path, .{});
    defer dir.close(io);
    var name: [64]u8 = undefined;
    try dir.access(io, sdxName(&name, 1), .{});
    {
        // It stays for a journal that appends to no stream, and says less than there is.
        const journal = try Journal.open(testing.allocator, io, place.path, .{});
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(0), deposit(3), .{});
        _ = try journal.append(io, .fromRaw(0), deposit(4), .{ .stream = .{ .id = stream("s"), .expect = .{ .exact = .fromRaw(3) } } });
        try expect.equal(StreamVersion.fromRaw(4), try journal.streamVersion(io, stream("s")));
    }
    try dir.access(io, sdxName(&name, 1), .{});
    // As a writer that was killed leaves it: an index that says nothing yet.
    try dir.writeFile(io, .{ .sub_path = &chronicle.indexName(.fromRaw(1)), .data = "" });
    const journal = try Journal.open(testing.allocator, io, place.path, .{});
    defer journal.deinit(io);
    try expect.failure(error.FileNotFound, dir.access(io, sdxName(&name, 1), .{}));
    try expect.equal(StreamVersion.fromRaw(4), try journal.streamVersion(io, stream("s")));
}

test "a batch into a stream takes its next versions, all or none" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, .{});
    defer journal.deinit(io);
    const entries = [_]Journal.Entry{
        .{ .at = .fromRaw(1), .event = deposit(1) },
        .{ .at = .fromRaw(2), .event = deposit(2) },
        .{ .at = .fromRaw(3), .event = deposit(3) },
    };
    const last = try journal.appendAll(io, &entries, .{ .stream = .{ .id = stream("b"), .expect = .no_stream }, .commit = .atomic });
    try expect.equal(StreamVersion.fromRaw(3), last.version.?);
    try expect.equal(Seq.fromRaw(3), last.seq);
    try expect.failure(error.WrongExpectedVersion, journal.appendAll(io, &entries, .{ .stream = .{ .id = stream("b"), .expect = .{ .exact = .fromRaw(2) } }, .commit = .atomic }));
    const again = try journal.appendAll(io, entries[0..2], .{ .stream = .{ .id = stream("b"), .expect = .{ .exact = .fromRaw(3) } } });
    try expect.equal(StreamVersion.fromRaw(5), again.version.?);
    var buf: [8]u32 = undefined;
    try expect.equalSlices(u32, &.{ 1, 2, 3, 1, 2 }, try amounts(io, journal, "b", chronicle.no_version, &buf));
}

test "a stream truncated before a version is read from there, keeps its version, and stays so after a reopen" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const options: Journal.Options = .{ .max_segment_records = .fromRaw(3) };
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options);
        defer journal.deinit(io);
        for (0..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream("person-7") } });
        try journal.truncateStreamBefore(io, stream("person-7"), .fromRaw(5));
        var buf: [8]u32 = undefined;
        try expect.equalSlices(u32, &.{ 4, 5 }, try amounts(io, journal, "person-7", chronicle.no_version, &buf));
        try expect.failure(error.StreamCompacted, journal.readStream(io, stream("person-7"), .fromRaw(2)));
        try expect.equal(StreamVersion.fromRaw(6), try journal.streamVersion(io, stream("person-7")));
    }
    const journal = try Journal.open(testing.allocator, io, place.path, options);
    defer journal.deinit(io);
    var buf: [8]u32 = undefined;
    try expect.equalSlices(u32, &.{ 4, 5 }, try amounts(io, journal, "person-7", chronicle.no_version, &buf));
    // Truncated past every record: the stream keeps its place.
    try journal.truncateStreamBefore(io, stream("person-7"), .fromRaw(7));
    try expect.equalSlices(u32, &.{}, try amounts(io, journal, "person-7", chronicle.no_version, &buf));
    try expect.equal(StreamVersion.fromRaw(6), try journal.streamVersion(io, stream("person-7")));
    try expect.failure(error.WrongExpectedVersion, journal.append(io, .fromRaw(9), deposit(9), .{ .stream = .{ .id = stream("person-7"), .expect = .no_stream } }));
    const after = try journal.append(io, .fromRaw(9), deposit(9), .{ .stream = .{ .id = stream("person-7"), .expect = .{ .exact = .fromRaw(6) } } });
    try expect.equal(StreamVersion.fromRaw(7), after.version.?);
}

test "a truncation past a stream's newest record takes what it holds, and leaves its version and its next appends" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    for ([_]StreamVersion{ .fromRaw(100), .fromRaw(std.math.maxInt(u64)) }, [_][]const u8{ "p", "q" }) |before, id| {
        {
            const journal = try Journal.open(testing.allocator, io, place.path, .{});
            defer journal.deinit(io);
            // A stream with no record has none to take, and starts at 1.
            try journal.truncateStreamBefore(io, stream(id), before);
            try expect.equal(chronicle.no_version, try journal.streamVersion(io, stream(id)));
            for (1..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream(id) } });
            try journal.truncateStreamBefore(io, stream(id), before);
            try expect.equal(StreamVersion.fromRaw(5), try journal.streamVersion(io, stream(id)));
        }
        const journal = try Journal.open(testing.allocator, io, place.path, .{});
        defer journal.deinit(io);
        var buf: [8]u32 = undefined;
        try expect.equalSlices(u32, &.{}, try amounts(io, journal, id, chronicle.no_version, &buf));
        const next = try journal.append(io, .fromRaw(6), deposit(6), .{ .stream = .{ .id = stream(id), .expect = .{ .exact = .fromRaw(5) } } });
        try expect.equal(StreamVersion.fromRaw(6), next.version.?);
        try expect.equalSlices(u32, &.{6}, try amounts(io, journal, id, chronicle.no_version, &buf));
    }
}

test "a truncation point is added to its file, which stays in proportion to the streams truncated" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, .{ .sync = .never });
    defer journal.deinit(io);
    var dir = try Io.Dir.cwd().openDir(io, place.path, .{});
    defer dir.close(io);
    var name: [16]u8 = undefined;
    for (0..200) |i| {
        const id = try std.mem.print(&name, "s{d}", .{i});
        _ = try journal.append(io, .fromRaw(0), deposit(1), .{ .stream = .{ .id = stream(id) } });
    }
    try journal.truncateStreamBefore(io, stream("s0"), .fromRaw(2));
    const first = try dir.statFile(io, "truncations", .{});
    var bytes: u64 = first.size;
    for (1..200) |i| {
        const id = try std.mem.print(&name, "s{d}", .{i});
        try journal.truncateStreamBefore(io, stream(id), .fromRaw(2));
        bytes += "{\"s\":\"\",\"tb\":2}\n".len + id.len;
    }
    // The file of the first point still, with one line more for each: nothing
    // was written twice. Each lies within 512 bytes a disk writes at once,
    // with empty lines, fewer than a line is long, where one would not.
    const last = try dir.statFile(io, "truncations", .{});
    try expect.equal(first.inode, last.inode);
    const added = try dir.readFileAlloc(io, "truncations", testing.allocator, .unlimited);
    defer testing.allocator.free(added);
    var filled: u64 = 0;
    var start: usize = 0;
    while (std.mem.findScalarPos(u8, added, start, '\n')) |newline| : (start = newline + 1) {
        if (newline == start) filled += 1;
        try expect.equal(start / 512, newline / 512);
    }
    try expect.equal(added.len, start);
    try expect.equal(bytes + filled, last.size);
    try testing.expect(filled > 0 and filled < (last.size / 512 + 1) * "{\"s\":\"s199\",\"tb\":2}\n".len);
    // One stream's point moved again and again leaves no more lines than twice the streams and some.
    for (2..1002) |_| _ = try journal.append(io, .fromRaw(0), deposit(1), .{ .stream = .{ .id = stream("s0") } });
    for (3..1003) |version| try journal.truncateStreamBefore(io, stream("s0"), .fromRaw(version));
    const file = try dir.readFileAlloc(io, "truncations", testing.allocator, .unlimited);
    defer testing.allocator.free(file);
    // The empty lines that keep one within its 512 bytes are counted apart.
    var points: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, file, '\n');
    while (lines.next()) |_| points += 1;
    try testing.expect(points <= 2 * 200 + 64);
    try testing.expect(std.mem.countScalar(u8, file, '\n') - points < (file.len / 512 + 1) * "{\"s\":\"s199\",\"tb\":1002}\n".len);

    const reader = try Journal.open(testing.allocator, io, place.path, .{ .access = .read });
    defer reader.deinit(io);
    try expect.equal(StreamVersion.fromRaw(1001), try reader.streamVersion(io, stream("s0")));
    try expect.failure(error.StreamCompacted, reader.readStream(io, stream("s199"), .fromRaw(1)));
}

test "a truncation point whose line a power cut left unfinished is passed over, and a damaged one is refused" {
    const io = testing.io;
    const whole = "{\"s\":\"a\",\"tb\":3}\n";
    const Left = struct { end: []const u8, refused: bool };
    for ([_]Left{
        .{ .end = "", .refused = false },
        .{ .end = "{\"s\":\"b\",\"tb\":2", .refused = false },
        .{ .end = "\x00\x00\x00\x00", .refused = false },
        .{ .end = "\n\n\n{\"s\":\"b\"", .refused = false },
        // Damage: a line with its newline, the last or not.
        .{ .end = "{\"s\":\"b\",\"tb\":x}\n", .refused = true },
        .{ .end = "{\"s\":\x00\x00\x00\"tb\":2}\n", .refused = true },
        .{ .end = "{\"s\":\"b\"\n" ++ whole, .refused = true },
        .{ .end = "{\"s\":\"b\",\"tb\":x}\n{\"s\":\"b\"", .refused = true },
    }) |left| {
        var place = try Place.init();
        defer place.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, place.path, .{});
            defer journal.deinit(io);
            for ([_][]const u8{ "a", "a", "a", "b", "b" }) |id| _ = try journal.append(io, .fromRaw(0), deposit(1), .{ .stream = .{ .id = stream(id) } });
        }
        var dir = try Io.Dir.cwd().openDir(io, place.path, .{});
        defer dir.close(io);
        const text = try std.mem.concat(testing.allocator, u8, &.{ whole, left.end });
        defer testing.allocator.free(text);
        try dir.writeFile(io, .{ .sub_path = "truncations", .data = text });
        if (left.refused) {
            try expect.failure(error.CorruptRecord, Journal.open(testing.allocator, io, place.path, .{}));
            continue;
        }
        const journal = try Journal.open(testing.allocator, io, place.path, .{});
        defer journal.deinit(io);
        try expect.failure(error.StreamCompacted, journal.readStream(io, stream("a"), .fromRaw(2)));
        const b = try journal.readStream(io, stream("b"), .fromRaw(1));
        b.deinit();
        // The next point is written with a file whole again.
        try journal.truncateStreamBefore(io, stream("b"), .fromRaw(2));
        const after = try dir.readFileAlloc(io, "truncations", testing.allocator, .unlimited);
        defer testing.allocator.free(after);
        try expect.equal(text.len - left.end.len + "{\"s\":\"b\",\"tb\":2}\n".len, after.len);
        try testing.expect(std.mem.find(u8, after, "{\"s\":\"b\",\"tb\":2}\n") != null);
    }
}

test "a stream id is refused unless it has one plain spelling" {
    try expect.failure(error.InvalidStream, Stream.of(""));
    try expect.failure(error.InvalidStream, Stream.of("a\"b"));
    try expect.failure(error.InvalidStream, Stream.of("new\nline"));
    _ = try Stream.of("order-7/line:2");
}

/// Every byte of the journal's segment files, concatenated.
fn segmentBytes(path: []const u8, gpa: std.mem.Allocator) ![]u8 {
    const io = testing.io;
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var all: std.ArrayList(u8) = .empty;
    errdefer all.deinit(gpa);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, chronicle.segment_extension)) continue;
        const bytes = try dir.readFileAlloc(io, entry.name, gpa, .unlimited);
        defer gpa.free(bytes);
        try all.appendSlice(gpa, bytes);
    }
    return all.toOwnedSlice(gpa);
}

test "compaction takes a truncated stream's events out of the files and leaves each one's place, the chain whole" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const options: Journal.Options = .{ .max_segment_records = .fromRaw(3) };
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options);
        defer journal.deinit(io);
        for (0..8) |i| {
            const id: []const u8 = if (i % 2 == 0) "person-7" else "keep";
            _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(1000 + i)), .{ .stream = .{ .id = stream(id) } });
        }
        try journal.truncateStreamBefore(io, stream("person-7"), .fromRaw(4));
        // Until the compaction the events are still in the files.
        const before = try segmentBytes(place.path, testing.allocator);
        defer testing.allocator.free(before);
        try testing.expect(std.mem.find(u8, before, "\"amount\":1000") != null);

        try journal.compact(io, chronicle.beginning);
        const after = try segmentBytes(place.path, testing.allocator);
        defer testing.allocator.free(after);
        // person-7's versions 1 to 3 were the amounts 1000, 1002, 1004, looked for
        // as the event writes them: a bare number can be a time's or a checksum's digits.
        for ([_][]const u8{ "\"amount\":1000", "\"amount\":1002", "\"amount\":1004" }) |gone| try testing.expect(std.mem.find(u8, after, gone) == null);
        try testing.expect(std.mem.find(u8, after, "\"amount\":1006") != null);
        try testing.expect(std.mem.find(u8, after, "\"chronicle\":2") != null);

        // The global walk steps over the stubs; the sequence keeps its places.
        const walk = try journal.replay(io, chronicle.beginning);
        defer walk.deinit(io);
        var seqs: [8]u64 = undefined;
        var n: usize = 0;
        while (try walk.next(io)) |record| : (n += 1) seqs[n] = record.seq.raw();
        try expect.equalSlices(u64, &.{ 2, 4, 6, 7, 8 }, seqs[0..n]);
        var buf: [8]u32 = undefined;
        try expect.equalSlices(u32, &.{1006}, try amounts(io, journal, "person-7", chronicle.no_version, &buf));
        try expect.equalSlices(u32, &.{ 1001, 1003, 1005, 1007 }, try amounts(io, journal, "keep", chronicle.no_version, &buf));
        _ = try journal.append(io, .fromRaw(9), deposit(9), .{ .stream = .{ .id = stream("person-7"), .expect = .{ .exact = .fromRaw(4) } } });
    }
    // Reopened and checked through: every link holds across the stubs.
    var full = options;
    full.verify = .full;
    const journal = try Journal.open(testing.allocator, io, place.path, full);
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(9), try journal.lastSeq(io));
    try expect.equal(StreamVersion.fromRaw(5), try journal.streamVersion(io, stream("person-7")));
}

test "a segment cut by a compaction says in its header that it holds stubs, and that the log begins there" {
    const io = testing.io;
    const gpa = testing.allocator;
    var place = try Place.init();
    defer place.deinit();
    const options: Journal.Options = .{ .max_segment_records = .fromRaw(4) };
    const journal = try Journal.open(gpa, io, place.path, options);
    defer journal.deinit(io);
    for ([_][]const u8{ "p", "keep", "p", "keep", "keep" }, 1..) |id, i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream(id) } });
    try journal.truncateStreamBefore(io, stream("p"), .fromRaw(3));
    try journal.compact(io, chronicle.beginning);
    {
        var dir = try Io.Dir.cwd().openDir(io, place.path, .{});
        defer dir.close(io);
        const bytes = try dir.readFileAlloc(io, &chronicle.segmentName(.fromRaw(1)), gpa, .unlimited);
        defer gpa.free(bytes);
        try testing.expect(std.mem.startsWith(u8, bytes, "{\"chronicle\":2,\"base\":1,"));
    }
    // Record 1 goes with its segment's name, and record 3 stays, a stub.
    try journal.compact(io, .fromRaw(1));

    var dir = try Io.Dir.cwd().openDir(io, place.path, .{});
    defer dir.close(io);
    const bytes = try dir.readFileAlloc(io, &chronicle.segmentName(.fromRaw(2)), gpa, .unlimited);
    defer gpa.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "{\"chronicle\":3,\"base\":2,"));
    try testing.expect(std.mem.find(u8, bytes, "\"sc\":") != null);
    // The stub is stepped over.
    try expect.equal(chronicle.Records.fromRaw(3), try journal.verify(io));
}

/// Every write to a file so far: at an offset, as the log appends, and one
/// after the other, as a segment is copied into the file that replaces it.
fn fileWrites(fio: *const shakedown.FaultIo) u64 {
    return fio.count(.fileWritePositional) + fio.count(.file_write_streaming);
}

test "a compaction that finds only stubs below the truncation points writes no segment, and opens none for them" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    // A buffer shorter than a record's line, so that a segment copied is seen
    // to be, whatever becomes of the copy.
    const options: Journal.Options = .{ .max_segment_records = .fromRaw(3), .write_buffer_size = .fromRaw(64) };
    // The compactions of a journal with stubs in it, and of one with none.
    var writes: [2][2]u64 = undefined;
    var opens: [2]u64 = undefined;
    for ([_]bool{ true, false }, &writes, &opens) |truncated, *written, *opened| {
        var place = try Place.init();
        defer place.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, place.path, options);
            defer journal.deinit(io);
            for (0..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(1000 + i)), .{ .stream = .{ .id = stream(if (i % 2 == 0) "person-7" else "keep") } });
            if (truncated) try journal.truncateStreamBefore(io, stream("person-7"), .fromRaw(4));
            try journal.compact(io, chronicle.beginning);
            // The stream indexes that went with the segments rewritten are built again here, not in what is counted.
            const warm = try journal.readStream(io, stream("keep"), chronicle.no_version);
            warm.deinit();
            const before = fileWrites(fio);
            const opened_before = fio.count(.dirOpenFile);
            try journal.compact(io, chronicle.beginning);
            written[0] = fileWrites(fio) - before;
            opened.* = fio.count(.dirOpenFile) - opened_before;
        }
        // An open does not know what is a stub: the segments are looked at, and not written.
        const journal = try Journal.open(testing.allocator, io, place.path, options);
        defer journal.deinit(io);
        const before = fileWrites(fio);
        try journal.compact(io, chronicle.beginning);
        written[1] = fileWrites(fio) - before;
        if (!truncated) continue;
        // A point that moves on makes stubs of what it passed.
        try journal.truncateStreamBefore(io, stream("person-7"), .fromRaw(6));
        try journal.compact(io, chronicle.beginning);
        const bytes = try segmentBytes(place.path, testing.allocator);
        defer testing.allocator.free(bytes);
        for ([_][]const u8{ "\"amount\":1000", "\"amount\":1006", "\"amount\":1008" }) |gone| try testing.expect(std.mem.find(u8, bytes, gone) == null);
        try testing.expect(std.mem.find(u8, bytes, "\"amount\":1010") != null);
    }
    try expect.equal(writes[1][0], writes[0][0]);
    // The truncation points alone, which the first compaction after an open writes again.
    try testing.expect(writes[0][1] <= writes[1][1] + 2);
    try expect.equal(opens[1], opens[0]);
}

/// The amounts `walk` has still to give, in order.
fn rest(walk: *Journal.StreamRead, out: []u32) ![]u32 {
    var n: usize = 0;
    while (try walk.next(testing.io)) |record| : (n += 1) out[n] = record.event.deposited.amount;
    return out[0..n];
}

test "a stream read goes on through a compaction that moves its records" {
    const io = testing.io;
    var buf: [8]u32 = undefined;
    {
        // The cut falls inside a segment, which is rewritten under the name
        // of the first record kept.
        var place = try Place.init();
        defer place.deinit();
        const journal = try Journal.open(testing.allocator, io, place.path, .{ .max_segment_records = .fromRaw(4) });
        defer journal.deinit(io);
        for (1..9) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream("a") } });
        const walk = try journal.readStream(io, stream("a"), chronicle.no_version);
        defer walk.deinit();
        try expect.equal(@as(u32, 1), (try walk.next(io)).?.event.deposited.amount);
        try journal.compact(io, .fromRaw(2));
        // One appended since is not among the read's.
        _ = try journal.append(io, .fromRaw(9), deposit(9), .{ .stream = .{ .id = stream("a") } });
        try expect.equalSlices(u32, &.{ 3, 4, 5, 6, 7, 8 }, try rest(walk, &buf));
    }
    {
        // Another stream's stubs are shorter than its records were, and the
        // lines after them begin elsewhere.
        var place = try Place.init();
        defer place.deinit();
        const journal = try Journal.open(testing.allocator, io, place.path, .{ .max_segment_records = .fromRaw(4) });
        defer journal.deinit(io);
        for (1..9) |i| {
            const id: []const u8 = if (i % 2 == 1) "gone" else "kept";
            _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream(id) } });
        }
        const walk = try journal.readStream(io, stream("kept"), chronicle.no_version);
        defer walk.deinit();
        try journal.truncateStreamBefore(io, stream("gone"), .fromRaw(5));
        try journal.compact(io, chronicle.beginning);
        try expect.equalSlices(u32, &.{ 2, 4, 6, 8 }, try rest(walk, &buf));
    }
}

test "a stream read opens a segment once, however many of its records it reads" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    for ([_]usize{ 10, 100 }) |records| {
        var place = try Place.init();
        defer place.deinit();
        const journal = try Journal.open(testing.allocator, io, place.path, .{ .sync = .never });
        defer journal.deinit(io);
        for (0..records) |i| _ = try journal.append(io, .fromRaw(0), deposit(@intCast(i)), .{ .stream = .{ .id = stream("s") } });
        const before = fio.count(.dirOpenFile);
        const walk = try journal.readStream(io, stream("s"), chronicle.no_version);
        defer walk.deinit();
        var n: usize = 0;
        while (try walk.next(io)) |record| : (n += 1) try expect.equal(@as(u32, @intCast(n)), record.event.deposited.amount);
        try expect.equal(records, n);
        try expect.equal(before + 1, fio.count(.dirOpenFile));
    }
}

test "a stream read never gives another stream's record written where its own was" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, .{});
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), deposit(1), .{ .stream = .{ .id = stream("a") } });
    _ = try journal.append(io, .fromRaw(2), deposit(2), .{ .stream = .{ .id = stream("b") } });
    const walk = try journal.readStream(io, stream("b"), chronicle.no_version);
    defer walk.deinit();
    // The same number, the same version, the same place in the file.
    try journal.truncateAfter(io, .fromRaw(1));
    _ = try journal.append(io, .fromRaw(2), deposit(3), .{ .stream = .{ .id = stream("c") } });
    try testing.expect(try walk.next(io) == null);
}

/// A `migrate` hook that can be made to refuse the next record it is given.
const Refusing = struct {
    var next: bool = false;

    fn migrate(arena: std.mem.Allocator, _: u32, event: chronicle.Raw) Journal.MigrateError!Event {
        if (next) {
            next = false;
            return error.Unmigratable;
        }
        return event.parse(Event, arena, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unmigratable,
        };
    }
};

test "a stream read whose next failed reads the same record when asked again" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, place.path, .{});
        defer journal.deinit(io);
        for (1..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream("a") } });
    }
    const journal = try Journal.open(testing.allocator, io, place.path, .{ .schema_version = 2, .migrate = Refusing.migrate });
    defer journal.deinit(io);
    const walk = try journal.readStream(io, stream("a"), chronicle.no_version);
    defer walk.deinit();
    try expect.equal(@as(u32, 1), (try walk.next(io)).?.event.deposited.amount);
    Refusing.next = true;
    try expect.failure(error.Unmigratable, walk.next(io));
    var buf: [8]u32 = undefined;
    try expect.equalSlices(u32, &.{ 2, 3 }, try rest(walk, &buf));
}

test "a cut whose records could not be read back leaves each stream at the version its records left say" {
    const io = testing.io;
    for ([_]enum { truncate, compact }{ .truncate, .compact }) |cut| {
        var place = try Place.init();
        defer place.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, place.path, .{});
            defer journal.deinit(io);
            // The compaction takes two records of no stream, so it raises no stream's truncation point.
            for (1..7) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{
                .stream = if (cut == .compact and i <= 2) null else .{ .id = stream("a") },
            });
        }
        const journal = try Journal.open(testing.allocator, io, place.path, .{ .schema_version = 2, .migrate = Refusing.migrate, .tail_records = .fromRaw(2) });
        defer journal.deinit(io);
        const whole: u64 = if (cut == .compact) 4 else 6;
        try expect.equal(StreamVersion.fromRaw(whole), try journal.streamVersion(io, stream("a")));

        Refusing.next = true;
        switch (cut) {
            .truncate => try expect.failure(error.Unmigratable, journal.truncateAfter(io, .fromRaw(3))),
            .compact => try expect.failure(error.Unmigratable, journal.compact(io, .fromRaw(2))),
        }
        // The files are cut, and the journal goes on.
        try testing.expect(!(try journal.status(io)).persistence_failed);
        const left: u64 = if (cut == .compact) 4 else 3;
        const next = try journal.append(io, .fromRaw(7), deposit(7), .{ .stream = .{ .id = stream("a"), .expect = .{ .exact = .fromRaw(left) } } });
        try expect.equal(StreamVersion.fromRaw(left + 1), next.version.?);
        var buf: [8]u32 = undefined;
        const held: []const u32 = if (cut == .compact) &.{ 3, 4, 5, 6, 7 } else &.{ 1, 2, 3, 7 };
        try expect.equalSlices(u32, held, try amounts(io, journal, "a", chronicle.no_version, &buf));
    }
}

test "a stream read says when one of its records is damaged" {
    const io = testing.io;
    const gpa = testing.allocator;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(gpa, io, place.path, .{ .max_segment_records = .fromRaw(2) });
    defer journal.deinit(io);
    for (1..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(10 + i)), .{ .stream = .{ .id = stream("a") } });
    // The second record of the sealed segment, one digit changed.
    var dir = try Io.Dir.cwd().openDir(io, place.path, .{});
    defer dir.close(io);
    const name = chronicle.segmentName(.fromRaw(1));
    const bytes = try dir.readFileAlloc(io, &name, gpa, .unlimited);
    defer gpa.free(bytes);
    const at = std.mem.find(u8, bytes, "\"amount\":12").?;
    bytes[at + "\"amount\":".len] = '7';
    try dir.writeFile(io, .{ .sub_path = &name, .data = bytes });

    const walk = try journal.readStream(io, stream("a"), chronicle.no_version);
    defer walk.deinit();
    try expect.equal(@as(u32, 11), (try walk.next(io)).?.event.deposited.amount);
    try expect.failure(error.CorruptRecord, walk.next(io));
}

test "a stream whose records are dropped with their segments keeps its version, and reads below what is left are refused" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const options: Journal.Options = .{ .max_segment_records = .fromRaw(2) };
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options);
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), deposit(1), .{ .stream = .{ .id = stream("old"), .expect = .no_stream } });
        _ = try journal.append(io, .fromRaw(2), deposit(2), .{ .stream = .{ .id = stream("old") } });
        _ = try journal.append(io, .fromRaw(3), deposit(3), .{ .stream = .{ .id = stream("both"), .expect = .no_stream } });
        _ = try journal.append(io, .fromRaw(4), deposit(4), .{ .stream = .{ .id = stream("both") } });
        _ = try journal.append(io, .fromRaw(5), deposit(5), .{ .stream = .{ .id = stream("both") } });
        _ = try journal.append(io, .fromRaw(6), deposit(6), .{});
        _ = try journal.append(io, .fromRaw(7), deposit(7), .{});
        try testing.expect(try journal.dropSegmentsBefore(io, .fromRaw(4)) >= 2);
    }
    const journal = try Journal.open(testing.allocator, io, place.path, options);
    defer journal.deinit(io);
    try expect.equal(StreamVersion.fromRaw(2), try journal.streamVersion(io, stream("old")));
    try expect.failure(error.WrongExpectedVersion, journal.append(io, .fromRaw(8), deposit(8), .{ .stream = .{ .id = stream("old"), .expect = .no_stream } }));
    try expect.failure(error.StreamCompacted, journal.readStream(io, stream("both"), .fromRaw(1)));
    var buf: [8]u32 = undefined;
    try expect.equalSlices(u32, &.{5}, try amounts(io, journal, "both", chronicle.no_version, &buf));
    try expect.equal(StreamVersion.fromRaw(3), try journal.streamVersion(io, stream("both")));
}

/// Every write to a file fails, until the plan is cleared.
const writes_fail: shakedown.IoPlan.Entry = .{
    .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } },
    .fault = .{ .fail = error.InputOutput },
    .times = 0,
};

test "a cut whose truncation points cannot be written removes nothing, and the next one writes them" {
    for ([_]enum { drop, compact }{ .drop, .compact }) |cut| {
        const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
        defer fio.deinit();
        const io = fio.io();
        var place = try Place.init();
        defer place.deinit();
        const options: Journal.Options = .{ .max_segment_records = .fromRaw(2) };
        {
            const journal = try Journal.open(testing.allocator, io, place.path, options);
            defer journal.deinit(io);
            for (1..5) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream("old") } });
            _ = try journal.append(io, .fromRaw(5), deposit(5), .{});

            try fio.setPlan(&.{writes_fail});
            switch (cut) {
                .drop => try expect.failure(error.InputOutput, journal.dropSegmentsBefore(io, .fromRaw(4))),
                .compact => try expect.failure(error.InputOutput, journal.compact(io, .fromRaw(4))),
            }
            try fio.setPlan(&.{});
            // The records are there, and are read.
            try expect.equal(Seq.fromRaw(1), try journal.oldestSeq(io));
            var buf: [8]u32 = undefined;
            try expect.equalSlices(u32, &.{ 1, 2, 3, 4 }, try amounts(io, journal, "old", .fromRaw(1), &buf));

            switch (cut) {
                .drop => _ = try journal.dropSegmentsBefore(io, .fromRaw(4)),
                .compact => try journal.compact(io, .fromRaw(4)),
            }
        }
        // The stream stands where it stood, in the files too.
        const journal = try Journal.open(testing.allocator, io, place.path, options);
        defer journal.deinit(io);
        try expect.equal(StreamVersion.fromRaw(4), try journal.streamVersion(io, stream("old")));
        try expect.failure(error.WrongExpectedVersion, journal.append(io, .fromRaw(6), deposit(6), .{ .stream = .{ .id = stream("old"), .expect = .no_stream } }));
    }
}

test "a reader's refresh reads the streams' truncation points again" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const options: Journal.Options = .{ .max_segment_records = .fromRaw(2) };
    const writer = try Journal.open(testing.allocator, io, place.path, options);
    defer writer.deinit(io);
    for (1..7) |i| _ = try writer.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream("p") } });
    _ = try writer.append(io, .fromRaw(7), deposit(7), .{});
    var reading = options;
    reading.access = .read;
    const reader = try Journal.open(testing.allocator, io, place.path, reading);
    defer reader.deinit(io);

    try writer.truncateStreamBefore(io, stream("p"), .fromRaw(3));
    try reader.refresh(io);
    var buf: [8]u32 = undefined;
    try expect.failure(error.StreamCompacted, reader.readStream(io, stream("p"), .fromRaw(1)));
    try expect.equalSlices(u32, &.{ 3, 4, 5, 6 }, try amounts(io, reader, "p", chronicle.no_version, &buf));

    // Every record of the stream gone: it stands at the version it had.
    try writer.compact(io, .fromRaw(6));
    try reader.refresh(io);
    try expect.equal(StreamVersion.fromRaw(6), try reader.streamVersion(io, stream("p")));
    try expect.failure(error.StreamCompacted, reader.readStream(io, stream("p"), .fromRaw(1)));
}

test "a reader whose refresh did not get to the truncation points reads them before it answers for a stream" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var place = try Place.init();
    defer place.deinit();
    const options: Journal.Options = .{ .max_segment_records = .fromRaw(2) };
    const writer = try Journal.open(testing.allocator, io, place.path, options);
    defer writer.deinit(io);
    for (1..5) |i| _ = try writer.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream("p") } });
    _ = try writer.append(io, .fromRaw(5), deposit(5), .{});
    var reading = options;
    reading.access = .read;
    const reader = try Journal.open(testing.allocator, io, place.path, reading);
    defer reader.deinit(io);

    // Every record of the stream goes.
    try writer.compact(io, .fromRaw(4));
    try fio.setPlan(&.{.{
        .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .suffix = "truncations" } } },
        .fault = .{ .fail = error.AccessDenied },
    }});
    try expect.failure(error.CorruptRecord, reader.refresh(io));
    try fio.setPlan(&.{});
    try expect.failure(error.StreamCompacted, reader.readStream(io, stream("p"), .fromRaw(1)));
    try expect.equal(StreamVersion.fromRaw(4), try reader.streamVersion(io, stream("p")));
}

test "a backup carries the streams' truncation points" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const copy = try testing.allocator.print("{s}-copy", .{place.path});
    defer testing.allocator.free(copy);
    {
        const journal = try Journal.open(testing.allocator, io, place.path, .{});
        defer journal.deinit(io);
        for (0..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream("p") } });
        try journal.truncateStreamBefore(io, stream("p"), .fromRaw(3));
        _ = try journal.backup(io, copy);
    }
    const journal = try Journal.open(testing.allocator, io, copy, .{});
    defer journal.deinit(io);
    var buf: [8]u32 = undefined;
    try expect.equalSlices(u32, &.{ 2, 3 }, try amounts(io, journal, "p", chronicle.no_version, &buf));
}

test "a backup into the directory of an earlier one leaves none of the indexes built there" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const copy = try testing.allocator.print("{s}-copy", .{place.path});
    defer testing.allocator.free(copy);
    const options: Journal.Options = .{ .max_segment_records = .fromRaw(2) };
    const journal = try Journal.open(testing.allocator, io, place.path, options);
    defer journal.deinit(io);
    for (1..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), deposit(@intCast(i)), .{ .stream = .{ .id = stream("p") } });
    _ = try journal.backup(io, copy);
    var dir = try Io.Dir.cwd().openDir(io, copy, .{});
    defer dir.close(io);
    var buf: [8]u32 = undefined;
    {
        const copied = try Journal.open(testing.allocator, io, copy, options);
        defer copied.deinit(io);
        try expect.equalSlices(u32, &.{ 1, 2, 3, 4, 5 }, try amounts(io, copied, "p", chronicle.no_version, &buf));
    }
    var name: [64]u8 = undefined;
    try dir.access(io, sdxName(&name, 1), .{});
    // An index another program that opened the copy declares, and files that are nobody's index.
    try dir.writeFile(io, .{ .sub_path = "00000000000000000001.account.cdx", .data = "an index" });
    const others = [_][]const u8{ "1.account.cdx", "00000000000000000001.cdx", "00000000000000000001.Notes.cdx" };
    for (others) |other| try dir.writeFile(io, .{ .sub_path = other, .data = "a note" });

    _ = try journal.backup(io, copy);
    for ([_]u64{ 1, 3 }) |base| try expect.failure(error.FileNotFound, dir.access(io, sdxName(&name, base), .{}));
    try expect.failure(error.FileNotFound, dir.access(io, "00000000000000000001.account.cdx", .{}));
    for (others) |other| try dir.access(io, other, .{});
}

/// Appends into three streams with any expectation, a reopen now and then,
/// against a model of each stream's version and records: an append writes
/// only while its stream holds what it expected, all of a batch or none,
/// and otherwise is `WrongExpectedVersion` with nothing written; each stream
/// reads back its own records in order, the global sequence holding them all.
fn streamProgram(io: Io, path: []const u8, s: *shakedown.Source) !void {
    const options: Journal.Options = .{ .max_segment_records = .fromRaw(3) };
    var journal = try Journal.open(testing.allocator, io, path, options);
    defer journal.deinit(io);
    const ids = [_][]const u8{ "s0", "s1", "s2" };
    var versions: [3]u64 = @splat(0);
    var written: [3][64]u32 = undefined;
    var counts: [3]usize = @splat(0);
    var seq: u64 = 0;
    var next: u32 = 1;
    var time: i64 = 1;
    while (s.more(30)) {
        if (shakedown.gen.intRange(s, u8, 0, 9) == 0) {
            journal.deinit(io);
            journal = try Journal.open(testing.allocator, io, path, options);
            continue;
        }
        const k = shakedown.gen.intRange(s, usize, 0, ids.len - 1);
        const expected: Journal.StreamExpected = switch (shakedown.gen.intRange(s, u8, 0, 3)) {
            0 => .any,
            1 => .no_stream,
            2 => .exists,
            else => .{ .exact = .fromRaw(shakedown.gen.intRange(s, u64, 1, versions[k] + 1)) },
        };
        const holds = switch (expected) {
            .any => true,
            .no_stream => versions[k] == 0,
            .exists => versions[k] != 0,
            .exact => |v| v.eql(.fromRaw(versions[k])),
        };
        const n = shakedown.gen.intRange(s, usize, 1, 3);
        if (counts[k] + n > written[k].len) break;
        var entries: [3]Journal.Entry = undefined;
        for (entries[0..n], 0..) |*e, i| e.* = .{ .at = .fromRaw(time + @as(i64, @intCast(i))), .event = deposit(next + @as(u32, @intCast(i))) };
        const result = if (n == 1 and shakedown.gen.boolean(s))
            journal.append(io, entries[0].at, entries[0].event, .{ .stream = .{ .id = stream(ids[k]), .expect = expected } })
        else
            journal.appendAll(io, entries[0..n], .{ .stream = .{ .id = stream(ids[k]), .expect = expected }, .commit = if (shakedown.gen.boolean(s)) .atomic else .group });
        if (!holds) {
            try expect.failure(error.WrongExpectedVersion, result);
        } else {
            const appended = try result;
            seq += n;
            versions[k] += n;
            try expect.equal(Seq.fromRaw(seq), appended.seq);
            try expect.equal(StreamVersion.fromRaw(versions[k]), appended.version.?);
            for (0..n) |i| written[k][counts[k] + i] = next + @as(u32, @intCast(i));
            counts[k] += n;
        }
        next += @intCast(n);
        time += @intCast(n);
        try expect.equal(Seq.fromRaw(seq), try journal.lastSeq(io));
    }
    var buf: [64]u32 = undefined;
    for (ids, 0..) |id, k| {
        try expect.equalSlices(u32, written[k][0..counts[k]], try amounts(io, journal, id, chronicle.no_version, &buf));
        const version = try journal.streamVersion(io, stream(id));
        if (versions[k] == 0) try expect.equal(chronicle.no_version, version) else try expect.equal(StreamVersion.fromRaw(versions[k]), version);
    }
}

/// `streamProgram` on a simulated disk, where a sync costs no time.
fn simulatedStreams(_: void, c: *shakedown.Case) anyerror!void {
    const Run = struct {
        fn run(io: Io, s: *shakedown.Source) !void {
            const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
            defer h.destroy();
            try streamProgram(h.io(), "log", s);
        }
    };
    const sim = try c.sim(.{ .fs = .{ .names = names } });
    switch (sim.run(Run.run, .{ sim.io(), c.source })) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unfinished,
    }
}

test "appends into streams hold to their expectations, all or none, against a model" {
    try shakedown.check(testing.allocator, {}, simulatedStreams, .{ .cases = 1000 });
}

/// `streamProgram` on a real directory, every append synced.
fn realStreams(_: void, c: *shakedown.Case) anyerror!void {
    var place = try Place.init();
    defer place.deinit();
    try streamProgram(testing.io, place.path, c.source);
}

test "appends into streams hold to their expectations on a real disk" {
    try shakedown.check(testing.allocator, {}, realStreams, .{ .cases = 8 });
}
