//! Where a log begins: what a drop writes before it unlinks, what an open
//! makes of a log whose start is gone, and `retain`'s limits. Each test opens
//! a real journal on a real directory; the crashes are in `crash_test.zig`.

const std = @import("std");
const testing = std.testing;
const expect = @import("shakedown").expect;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
const seam = @import("airlock.testing");

const Event = union(enum) {
    counted: struct { n: u32 },
};
const Journal = chronicle.Journal(Event);
const Seq = chronicle.Seq;
const Records = chronicle.Records;
const Bytes = chronicle.Bytes;

/// Where the version's digit is in a header this package writes.
const digit_at = "{\"chronicle\":".len;

/// A journal's directory under a fresh temporary one.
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
        const path = try std.Io.Dir.path.join(arena.allocator(), &.{ root, "log" });
        return .{ .tmp = tmp, .arena = arena, .path = path };
    }

    fn deinit(p: *Place) void {
        p.arena.deinit();
        p.tmp.cleanup();
    }

    /// The name of segment `base`, from the temporary directory.
    fn segment(p: *Place, base: u64) ![]const u8 {
        return std.Io.Dir.path.join(p.arena.allocator(), &.{ "log", &chronicle.segmentName(.fromRaw(base)) });
    }

    fn index(p: *Place, base: u64) ![]const u8 {
        return std.Io.Dir.path.join(p.arena.allocator(), &.{ "log", &chronicle.indexName(.fromRaw(base)) });
    }

    fn read(p: *Place, name: []const u8) ![]u8 {
        return p.tmp.dir.readFileAlloc(testing.io, name, p.arena.allocator(), .unlimited);
    }

    fn write(p: *Place, name: []const u8, bytes: []const u8) !void {
        try p.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
    }

    fn remove(p: *Place, name: []const u8) !void {
        try p.tmp.dir.deleteFile(testing.io, name);
    }

    fn exists(p: *Place, name: []const u8) bool {
        p.tmp.dir.access(testing.io, name, .{}) catch return false;
        return true;
    }

    /// The version digit of segment `base`'s header.
    fn digit(p: *Place, base: u64) !u8 {
        return (try p.read(try p.segment(base)))[digit_at];
    }

    /// The first line of segment `base`.
    fn header(p: *Place, base: u64) ![]const u8 {
        const bytes = try p.read(try p.segment(base));
        return bytes[0..std.mem.findScalar(u8, bytes, '\n').?];
    }

    /// Segment `base` as chronicle 0.13 wrote it: its first line says nothing
    /// of where the log began, and its index is of a file that long.
    fn asBefore(p: *Place, base: u64) !void {
        const name = try p.segment(base);
        const bytes = try p.read(name);
        const said = ",\"oldest\":1";
        const at = std.mem.find(u8, bytes, said).?;
        try p.write(name, try std.mem.concat(p.arena.allocator(), u8, &.{ bytes[0..at], bytes[at + said.len ..] }));
        try p.remove(try p.index(base));
    }

    /// A journal of records 1 to `last`, three in a segment, closed.
    fn fill(p: *Place, last: u64) !void {
        const journal = try Journal.open(testing.allocator, testing.io, p.path, options());
        defer journal.deinit(testing.io);
        try append(testing.io, journal, 1, last);
    }
};

/// Under `.never`: a sync is most of a run, and what is synced when is asked
/// where a test sets the policy itself, and by the crashes.
fn options() Journal.Options {
    return .{ .sync = .never, .max_segment_records = .fromRaw(3) };
}

/// Records `first` to `last`, each stamped ten times its number.
fn append(io: Io, journal: *Journal, first: u64, last: u64) !void {
    for (first..last + 1) |n| {
        const made = try journal.append(io, .fromRaw(@intCast(n * 10)), .{ .counted = .{ .n = @intCast(n) } }, .{});
        try expect.equal(Seq.fromRaw(n), made.seq);
    }
}

/// That the log opens as it is under every access, holds `first` to `last`, and
/// says `history` of what was before.
fn expectHolds(path: []const u8, first: u64, last: u64, history: chronicle.History) !void {
    const io = testing.io;
    for ([_]chronicle.Access{ .read, .write }) |access| {
        var opened = options();
        opened.access = access;
        opened.verify = .full;
        const journal = try Journal.open(testing.allocator, io, path, opened);
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(first), try journal.oldestSeq(io));
        try expect.equal(Seq.fromRaw(last), try journal.lastSeq(io));
        try expect.equal(history, (try journal.status(io)).history);
    }
}

test "a drop has the oldest segment it keeps say that the log begins there, by one digit" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    try place.fill(10);
    const before = try place.read(try place.segment(7));
    const next = try place.read(try place.segment(10));
    try testing.expectEqualStrings("{\"chronicle\":1,\"base\":7,", before[0..24]);
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options());
        defer journal.deinit(io);
        try expect.equal(.whole, (try journal.status(io)).history);
        try expect.equal(@as(u64, 2), try journal.dropSegmentsBefore(io, .fromRaw(6)));
        try expect.equal(Seq.fromRaw(7), try journal.oldestSeq(io));
        try expect.equal(.dropped, (try journal.status(io)).history);
        // A second drop with nothing to take writes nothing.
        try expect.equal(@as(u64, 0), try journal.dropSegmentsBefore(io, .fromRaw(6)));
    }
    before[digit_at] = '3';
    try testing.expectEqualStrings(before, try place.read(try place.segment(7)));
    try testing.expectEqualStrings(next, try place.read(try place.segment(10)));
    try expectHolds(place.path, 7, 10, .dropped);
}

test "a compaction's oldest segment says that the log begins there, wherever its cut falls, under every policy" {
    const io = testing.io;
    for ([_]chronicle.Sync{ .always, .on_segment, .never }) |sync| {
        // Between two segments, inside one, and past every record.
        for ([_]u64{ 3, 4, 10 }) |keep_after| {
            var place = try Place.init();
            defer place.deinit();
            var opened = options();
            opened.sync = sync;
            {
                const journal = try Journal.open(testing.allocator, io, place.path, opened);
                defer journal.deinit(io);
                try append(io, journal, 1, 10);
                try journal.compact(io, .fromRaw(keep_after));
                try expect.equal(Seq.fromRaw(keep_after + 1), try journal.oldestSeq(io));
                try append(io, journal, 11, 11);
            }
            try expect.equal('3', try place.digit(keep_after + 1));
            try expectHolds(place.path, keep_after + 1, 11, .dropped);
        }
    }
}

test "a rotation has its segment say where the log began then, and not that it may begin there" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options());
        defer journal.deinit(io);
        try append(io, journal, 1, 8);
        try expect.equal(@as(u64, 1), try journal.dropSegmentsBefore(io, .fromRaw(3)));
        try append(io, journal, 9, 10);
    }
    try testing.expect(std.mem.startsWith(u8, try place.header(4), "{\"chronicle\":3,\"base\":4,\"oldest\":1,\"root\":"));
    try testing.expect(std.mem.startsWith(u8, try place.header(7), "{\"chronicle\":1,\"base\":7,\"oldest\":1,\"root\":"));
    try testing.expect(std.mem.startsWith(u8, try place.header(10), "{\"chronicle\":1,\"base\":10,\"oldest\":4,\"root\":"));
}

test "a log that began later before it was written here opens, and says that it does not know why" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    try place.fill(10);
    for ([_]u64{ 4, 7, 10 }) |base| try place.asBefore(base);
    try place.remove(try place.segment(1));
    const before = try place.read(try place.segment(4));
    try expectHolds(place.path, 4, 10, .unknown);
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options());
        defer journal.deinit(io);
        // A cut that takes nothing from the start says nothing of it.
        try journal.truncateAfter(io, .fromRaw(9));
        try append(io, journal, 10, 13);
        try expect.equal(.unknown, (try journal.status(io)).history);
    }
    try testing.expectEqualStrings(before, try place.read(try place.segment(4)));
    try expectHolds(place.path, 4, 13, .unknown);

    // What is lost from now on is known to be: a segment begun here says that
    // the log began at 4.
    try place.remove(try place.segment(4));
    try expect.failure(error.HistoryMissing, Journal.open(testing.allocator, io, place.path, options()));
    try place.write(try place.segment(4), before);
    try expectHolds(place.path, 4, 13, .unknown);

    // What is dropped from now on is said, and so is a start that is accepted.
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options());
        defer journal.deinit(io);
        try expect.equal(@as(u64, 1), try journal.dropSegmentsBefore(io, .fromRaw(6)));
        try expect.equal(.dropped, (try journal.status(io)).history);
    }
    try expectHolds(place.path, 7, 13, .dropped);
}

test "a start that is not known is said once it is accepted" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    try place.fill(6);
    try place.asBefore(4);
    try place.remove(try place.segment(1));
    var opened = options();
    opened.on_missing = .accept;
    for ([_]chronicle.Access{ .read, .write }) |access| {
        opened.access = access;
        const journal = try Journal.open(testing.allocator, io, place.path, opened);
        defer journal.deinit(io);
        try expect.equal(if (access == .read) .unknown else chronicle.History.dropped, (try journal.status(io)).history);
    }
    try expectHolds(place.path, 4, 6, .dropped);
}

test "a lone segment past record 1 without its first line is refused" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    try place.fill(6);
    try place.remove(try place.segment(1));
    try place.write(try place.segment(4), "{\"chron");
    for ([_]chronicle.Access{ .read, .write }) |access| {
        var opened = options();
        opened.access = access;
        try expect.failure(error.HistoryMissing, Journal.open(testing.allocator, io, place.path, opened));
    }
    try testing.expectEqualStrings("{\"chron", try place.read(try place.segment(4)));
}

test "a header whose oldest record is not before its segment is refused" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    try place.fill(6);
    const written = try place.read(try place.segment(4));
    const digit_of_oldest = std.mem.find(u8, written, "\"oldest\":1").? + "\"oldest\":".len;
    for ("0459") |other| {
        const changed = try place.arena.allocator().dupe(u8, written);
        changed[digit_of_oldest] = other;
        try place.write(try place.segment(4), changed);
        try expect.failure(error.UnsupportedFormat, Journal.open(testing.allocator, io, place.path, options()));
    }
}

test "a log whose first files are gone is refused, and nothing in it changes" {
    const io = testing.io;
    // Of a log never dropped from, of one dropped from, and of one whose
    // oldest segment left is the one it was writing.
    for ([_]enum { whole, dropped, newest }{ .whole, .dropped, .newest }) |start| {
        var place = try Place.init();
        defer place.deinit();
        try place.fill(10);
        if (start == .dropped) {
            const journal = try Journal.open(testing.allocator, io, place.path, options());
            defer journal.deinit(io);
            _ = try journal.dropSegmentsBefore(io, .fromRaw(3));
        }
        const gone: []const u64 = switch (start) {
            .whole => &.{1},
            .dropped => &.{4},
            .newest => &.{ 1, 4, 7 },
        };
        for (gone) |base| try place.remove(try place.segment(base));
        const oldest: u64 = switch (start) {
            .whole => 4,
            .dropped => 7,
            .newest => 10,
        };
        const held = try place.read(try place.segment(oldest));
        for ([_]chronicle.Access{ .read, .write }) |access| {
            var opened = options();
            opened.access = access;
            try expect.failure(error.HistoryMissing, Journal.open(testing.allocator, io, place.path, opened));
            try testing.expectEqualStrings(held, try place.read(try place.segment(oldest)));
        }
        // A reader told to takes what there is, and writes nothing.
        var opened = options();
        opened.on_missing = .accept;
        opened.access = .read;
        {
            const reader = try Journal.open(testing.allocator, io, place.path, opened);
            defer reader.deinit(io);
            try expect.equal(Seq.fromRaw(oldest), try reader.oldestSeq(io));
            try reader.refresh(io);
            try expect.equal(.unknown, (try reader.status(io)).history);
        }
        try testing.expectEqualStrings(held, try place.read(try place.segment(oldest)));
        // A writer told once has the log say it from then on.
        opened.access = .write;
        {
            const journal = try Journal.open(testing.allocator, io, place.path, opened);
            defer journal.deinit(io);
            try append(io, journal, 11, 11);
        }
        try expect.equal('3', try place.digit(oldest));
        try expectHolds(place.path, oldest, 11, .dropped);
    }
}

test "a journal that loses its first files while it is open is told so by a refresh" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    try place.fill(10);
    var opened = options();
    opened.access = .read;
    const reader = try Journal.open(testing.allocator, io, place.path, opened);
    defer reader.deinit(io);
    try place.remove(try place.segment(1));
    try expect.failure(error.HistoryMissing, reader.refresh(io));
}

test "a drop cut short between two unlinks is no loss, and a writer has the oldest segment say so" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    try place.fill(10);
    const fourth = try place.read(try place.segment(4));
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options());
        defer journal.deinit(io);
        _ = try journal.dropSegmentsBefore(io, .fromRaw(6));
    }
    // As the crash left it: the first segment gone, the second not yet.
    try place.write(try place.segment(4), fourth);
    {
        var opened = options();
        opened.access = .read;
        const reader = try Journal.open(testing.allocator, io, place.path, opened);
        defer reader.deinit(io);
        try expect.equal(Seq.fromRaw(4), try reader.oldestSeq(io));
    }
    try expect.equal('1', try place.digit(4));
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options());
        defer journal.deinit(io);
        try expect.equal('3', try place.digit(4));
        // The segment the drop had marked goes: what is left says it itself.
        try journal.truncateAfter(io, .fromRaw(5));
    }
    try testing.expect(!place.exists(try place.segment(7)));
    try expectHolds(place.path, 4, 5, .dropped);
}

test "the digit is found in a header spelled another way" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    try place.fill(7);
    const written = try place.read(try place.segment(4));
    const newline = std.mem.findScalar(u8, written, '\n').?;
    const root_at = std.mem.find(u8, written, "\"root\":").? + "\"root\":".len;
    const root = written[root_at .. newline - 1];
    const spelled = try place.arena.allocator().print("{{ \"root\" : {s}, \"base\":4 ,\"chr\\u006fnicle\": 1 }}{s}", .{ root, written[newline..] });
    try place.write(try place.segment(4), spelled);
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options());
        defer journal.deinit(io);
        try expect.equal(@as(u64, 1), try journal.dropSegmentsBefore(io, .fromRaw(3)));
    }
    spelled[std.mem.find(u8, spelled, ": 1 }").? + 2] = '3';
    try testing.expectEqualStrings(spelled, try place.read(try place.segment(4)));
    try expectHolds(place.path, 4, 7, .dropped);
}

test "a segment of a format after this one's is refused by its header" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    try place.fill(2);
    const bytes = try place.read(try place.segment(1));
    bytes[digit_at] = '4';
    try place.write(try place.segment(1), bytes);
    try expect.failure(error.UnsupportedFormat, Journal.open(testing.allocator, io, place.path, options()));
}

test "nothing is unlinked until the mark is synced, under .never too" {
    const io = testing.io;
    const failed = [_]seam.Plan.Entry{ seam.fail(.sync_full, 1, seam.io_error), seam.fail(.sync_data, 1, seam.io_error), seam.fail(.sync_plain, 1, seam.io_error) };
    for ([_]chronicle.Sync{ .always, .never }) |sync| {
        var place = try Place.init();
        defer place.deinit();
        {
            // Every record durable, so that the mark's sync is the one there is.
            var filled = options();
            filled.sync = .always;
            const journal = try Journal.open(testing.allocator, io, place.path, filled);
            defer journal.deinit(io);
            try append(io, journal, 1, 10);
        }
        const hooked = try seam.Seam.create(testing.allocator, io, .{});
        defer hooked.destroy();
        var opened = options();
        opened.sync = sync;
        const journal = try Journal.open(testing.allocator, hooked.io(), place.path, opened);
        defer journal.deinit(hooked.io());
        hooked.setPlan(&failed);
        try expect.failure(error.InputOutput, journal.dropSegmentsBefore(hooked.io(), .fromRaw(6)));
        hooked.setPlan(&.{});
        try testing.expect(place.exists(try place.segment(1)));
        try expect.equal(Seq.fromRaw(1), try journal.oldestSeq(hooked.io()));

        const before = hooked.syncs();
        try expect.equal(@as(u64, 2), try journal.dropSegmentsBefore(hooked.io(), .fromRaw(6)));
        try testing.expect(hooked.syncs() > before);
        try expect.equal(Seq.fromRaw(7), try journal.oldestSeq(hooked.io()));
    }
}

/// What one `retain` drops from a log of records 1 to 10 in segments of three.
fn retained(retention: chronicle.Retention) ![2]u64 {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, options());
    defer journal.deinit(io);
    try append(io, journal, 1, 10);
    const dropped = try journal.retain(io, retention);
    const oldest = (try journal.oldestSeq(io)).raw();
    try expect.equal(Records.fromRaw(11 - oldest), try journal.verify(io));
    try expect.equal(Seq.fromRaw(11), (try journal.append(io, .fromRaw(110), .{ .counted = .{ .n = 11 } }, .{})).seq);
    return .{ dropped, oldest };
}

test "retain drops whole segments by age, by count and by either, never past keep_after nor the newest" {
    const cases = [_]struct { chronicle.Retention, [2]u64 }{
        .{ .{}, .{ 0, 1 } },
        // The third record is stamped 30: a limit is the first moment kept.
        .{ .{ .before = .fromRaw(30) }, .{ 0, 1 } },
        .{ .{ .before = .fromRaw(31) }, .{ 1, 4 } },
        .{ .{ .before = .fromRaw(60) }, .{ 1, 4 } },
        .{ .{ .before = .fromRaw(1_000) }, .{ 3, 10 } },
        .{ .{ .max_records = .fromRaw(10) }, .{ 0, 1 } },
        .{ .{ .max_records = .fromRaw(9) }, .{ 1, 4 } },
        .{ .{ .max_records = .fromRaw(7) }, .{ 1, 4 } },
        .{ .{ .max_records = .fromRaw(0) }, .{ 3, 10 } },
        .{ .{ .max_bytes = .fromRaw(0) }, .{ 3, 10 } },
        // Either limit is enough.
        .{ .{ .before = .fromRaw(31), .max_records = .fromRaw(5) }, .{ 2, 7 } },
        .{ .{ .before = .fromRaw(61), .max_records = .fromRaw(9) }, .{ 2, 7 } },
        // A reader that has the fifth record holds the segment it is in.
        .{ .{ .max_records = .fromRaw(0), .keep_after = .fromRaw(5) }, .{ 1, 4 } },
        .{ .{ .max_records = .fromRaw(0), .keep_after = .fromRaw(6) }, .{ 2, 7 } },
        .{ .{ .max_records = .fromRaw(0), .keep_after = chronicle.beginning }, .{ 0, 1 } },
    };
    for (cases) |case| {
        const got = try retained(case[0]);
        expect.equalSlices(u64, &case[1], &got) catch |err| {
            std.debug.print("{any}\n", .{case[0]});
            return err;
        };
    }
}

test "retain holds the bytes stats counts" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, options());
    defer journal.deinit(io);
    try append(io, journal, 1, 10);
    const all = (try journal.stats(io)).bytes;
    try expect.equal(@as(u64, 0), try journal.retain(io, .{ .max_bytes = all }));
    try expect.equal(@as(u64, 1), try journal.retain(io, .{ .max_bytes = try all.sub(.fromRaw(1)) }));
    const left = (try journal.stats(io)).bytes;
    try testing.expect(left.compare(all) == .lt);
    try expect.equal(@as(u64, 0), try journal.retain(io, .{ .max_bytes = left }));
}

test "retain by age goes by a segment's newest time, whatever order its times are in and whether or not its index is there" {
    const io = testing.io;
    for ([_]bool{ true, false }) |indexed| {
        var place = try Place.init();
        defer place.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, place.path, options());
            defer journal.deinit(io);
            for ([_]i64{ 5, 3, 4, 6, 900, 7, 8, 9, 10, 11 }, 1..) |at, n| _ = try journal.append(io, .fromRaw(at), .{ .counted = .{ .n = @intCast(n) } }, .{});
        }
        if (!indexed) for ([_]u64{ 1, 4, 7 }) |base| try place.remove(try place.index(base));
        const journal = try Journal.open(testing.allocator, io, place.path, options());
        defer journal.deinit(io);
        try expect.equal(@as(u64, 0), try journal.retain(io, .{ .before = .fromRaw(5) }));
        // The second segment holds one record that is young, and stays, with
        // the older ones after it.
        try expect.equal(@as(u64, 1), try journal.retain(io, .{ .before = .fromRaw(100) }));
        try expect.equal(Seq.fromRaw(4), try journal.oldestSeq(io));
    }
}

test "a stream whose records retain dropped keeps its version, and a reader retains nothing" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const id = try chronicle.Stream.of("orders");
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options());
        defer journal.deinit(io);
        for (1..4) |n| _ = try journal.append(io, .fromRaw(@intCast(n)), .{ .counted = .{ .n = @intCast(n) } }, .{ .stream = .{ .id = id } });
        try append(io, journal, 4, 5);
        try expect.equal(@as(u64, 1), try journal.retain(io, .{ .max_records = .fromRaw(2) }));
        try expect.equal(chronicle.StreamVersion.fromRaw(3), try journal.streamVersion(io, id));
    }
    var opened = options();
    opened.access = .read;
    const reader = try Journal.open(testing.allocator, io, place.path, opened);
    defer reader.deinit(io);
    try expect.failure(error.ReadOnly, reader.retain(io, .{}));
    try expect.equal(chronicle.StreamVersion.fromRaw(3), try reader.streamVersion(io, id));
}

test "retain out of memory drops nothing, and asked again it finishes" {
    const io = testing.io;
    var fail_at: usize = 0;
    while (true) : (fail_at += 1) {
        var place = try Place.init();
        defer place.deinit();
        try place.fill(10);
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        const journal = try Journal.open(failing.allocator(), io, place.path, options());
        defer journal.deinit(io);
        failing.fail_index = failing.alloc_index + fail_at;
        const dropped = journal.retain(io, .{ .max_records = .fromRaw(4) });
        const induced = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        if (dropped) |segments| {
            try expect.equal(@as(u64, 2), segments);
        } else |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(Seq.fromRaw(1), try journal.oldestSeq(io));
            try expect.equal(@as(u64, 2), try journal.retain(io, .{ .max_records = .fromRaw(4) }));
        }
        try expect.equal(Seq.fromRaw(7), try journal.oldestSeq(io));
        if (!induced) break;
    }
    try testing.expect(fail_at > 0);
}

test "a backup of a log that was dropped from opens as the log does" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const copy = try std.Io.Dir.path.join(place.arena.allocator(), &.{ std.Io.Dir.path.dirname(place.path).?, "copy" });
    try place.fill(10);
    {
        const journal = try Journal.open(testing.allocator, io, place.path, options());
        defer journal.deinit(io);
        _ = try journal.retain(io, .{ .max_records = .fromRaw(4) });
        try expect.equal(Seq.fromRaw(10), try journal.backup(io, copy));
    }
    try expectHolds(copy, 7, 10, .dropped);
}
