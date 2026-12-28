//! `streams`: the streams a journal holds, against what its records say, and
//! what is listed of a stream whose records are gone.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const seam = @import("airlock.testing");
const Stream = chronicle.Stream;
const StreamVersion = chronicle.StreamVersion;

const Event = union(enum) {
    counted: u32,
};
const Journal = chronicle.Journal(Event);

/// A stream as the list should give it.
const Want = struct { id: []const u8, first: u64, newest: u64 };

/// A journal's directory under a fresh temporary one.
const Place = struct {
    tmp: testing.TmpDir,
    path: []u8,

    fn init() !Place {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        return .{ .tmp = tmp, .path = try Io.Dir.path.join(testing.allocator, &.{ root, "log" }) };
    }

    fn deinit(p: *Place) void {
        testing.allocator.free(p.path);
        p.tmp.cleanup();
    }
};

fn expectListed(gpa: std.mem.Allocator, io: Io, journal: *Journal, want: []const Want) !void {
    const list = try journal.streams(gpa, io);
    defer list.deinit();
    try expect.equal(want.len, list.items().len);
    for (want, list.items()) |w, span| {
        try testing.expectEqualStrings(w.id, span.stream.bytes);
        try expect.equal(StreamVersion.fromRaw(w.first), span.first);
        try expect.equal(StreamVersion.fromRaw(w.newest), span.newest);
    }
}

/// Records 1 to 10, two a segment: "b", "a", "b", none, "a", "b", "c", "a",
/// none, "b".
fn fill(io: Io, journal: *Journal) !void {
    for ([_]?[]const u8{ "b", "a", "b", null, "a", "b", "c", "a", null, "b" }, 1..) |id, n| {
        _ = try journal.append(io, .fromRaw(@intCast(n)), .{ .counted = @intCast(n) }, .{
            .stream = if (id) |bytes| .{ .id = try .of(bytes) } else null,
        });
    }
}

const options: Journal.Options = .{ .sync = .never, .max_segment_records = .fromRaw(2) };

test "the streams listed are those the records are in, in the order of their ids, from any journal of the log" {
    const io = testing.io;
    var p = try Place.init();
    defer p.deinit();
    const want = [_]Want{
        .{ .id = "a", .first = 1, .newest = 3 },
        .{ .id = "b", .first = 1, .newest = 4 },
        .{ .id = "c", .first = 1, .newest = 1 },
    };
    {
        const journal = try Journal.open(testing.allocator, io, p.path, options);
        defer journal.deinit(io);
        try expectListed(testing.allocator, io, journal, &.{});
        try fill(io, journal);
        try expectListed(testing.allocator, io, journal, &want);
    }
    for ([_]chronicle.Access{ .read, .write }) |access| {
        var opened = options;
        opened.access = access;
        const journal = try Journal.open(testing.allocator, io, p.path, opened);
        const list = list: {
            defer journal.deinit(io);
            try expectListed(testing.allocator, io, journal, &want);
            break :list try journal.streams(testing.allocator, io);
        };
        // It outlives the journal.
        defer list.deinit();
        try testing.expectEqualStrings("c", list.items()[2].stream.bytes);
    }
}

test "a stream is listed from where a read of it may start, and one with no records left at the version it had" {
    const io = testing.io;
    var p = try Place.init();
    defer p.deinit();
    const want = [_]Want{
        .{ .id = "a", .first = 3, .newest = 3 },
        .{ .id = "b", .first = 3, .newest = 4 },
        .{ .id = "c", .first = 2, .newest = 1 },
    };
    {
        const journal = try Journal.open(testing.allocator, io, p.path, options);
        defer journal.deinit(io);
        try fill(io, journal);
        // Every record of "c", by its stream; of the others, by the segments.
        try journal.truncateStreamBefore(io, try .of("c"), .fromRaw(2));
        try expect.equal(@as(u64, 2), try journal.dropSegmentsBefore(io, .fromRaw(4)));
        try expectListed(testing.allocator, io, journal, &.{
            .{ .id = "a", .first = 2, .newest = 3 },
            .{ .id = "b", .first = 3, .newest = 4 },
            .{ .id = "c", .first = 2, .newest = 1 },
        });
        try journal.compact(io, .fromRaw(5));
        try expectListed(testing.allocator, io, journal, &want);
    }
    for ([_]chronicle.Access{ .read, .write }) |access| {
        var opened = options;
        opened.access = access;
        const journal = try Journal.open(testing.allocator, io, p.path, opened);
        defer journal.deinit(io);
        try expectListed(testing.allocator, io, journal, &want);
        const list = try journal.streams(testing.allocator, io);
        defer list.deinit();
        for (list.items()) |span| {
            // A read may start at `first`, and at none before it.
            const walk = try journal.readStream(io, span.stream, span.first);
            defer walk.deinit();
            var version = span.first;
            while (try walk.next(io)) |record| : (version = try version.successor()) try expect.equal(version, record.stream.?.version);
            try expect.equal(try span.newest.successor(), version);
            try expect.failure(error.StreamCompacted, journal.readStream(io, span.stream, try span.first.predecessor()));
        }
    }
    const journal = try Journal.open(testing.allocator, io, p.path, options);
    defer journal.deinit(io);
    const told = try journal.append(io, .fromRaw(11), .{ .counted = 11 }, .{ .stream = .{ .id = try .of("c") } });
    try expect.equal(@as(?StreamVersion, .fromRaw(2)), told.version);
}

test "a listing whose indexes are gone builds them, and one that memory runs out for leaves nothing" {
    const io = testing.io;
    var p = try Place.init();
    defer p.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, p.path, options);
        defer journal.deinit(io);
        try fill(io, journal);
    }
    {
        const dir = try p.tmp.dir.openDir(io, "log", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| if (std.mem.endsWith(u8, entry.name, ".sdx")) try dir.deleteFile(io, entry.name);
    }
    const want = [_]Want{
        .{ .id = "a", .first = 1, .newest = 3 },
        .{ .id = "b", .first = 1, .newest = 4 },
        .{ .id = "c", .first = 1, .newest = 1 },
    };
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    const journal = try Journal.open(failing.allocator(), io, p.path, options);
    defer journal.deinit(io);
    var n: usize = 0;
    while (true) : (n += 1) {
        failing.fail_index = failing.alloc_index + n;
        failing.has_induced_failure = false;
        const done = expectListed(failing.allocator(), io, journal, &want);
        const refused = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        if (done) |_| {
            if (!refused) break;
        } else |err| if (err != error.OutOfMemory) return err;
    }
    try testing.expect(n > 0);
}

const os = builtin.target.os.tag;
/// The simulated disk's names, as this platform's file systems compare them.
const names: @FieldType(shakedown.Sim.Fs.Options, "names") = if (os.isDarwin()) .darwin else if (os == .windows) .windows else .posix;

/// Records in "a", "b" and "a", one a segment. While they are listed, a
/// compaction removes the first, and one more is appended to "b": the list is
/// what the journal held before the two, between them or after them.
fn listedBeside(io: Io, unlocked: *bool) !void {
    const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
    defer h.destroy();
    const hooked = h.io();
    const journal = try Journal.open(testing.allocator, hooked, "log", .{ .sync = .never, .max_segment_records = .fromRaw(1) });
    defer journal.deinit(hooked);
    const Writer = struct {
        fn add(inner: Io, to: *Journal, id: []const u8) !void {
            _ = try to.append(inner, .fromRaw(0), .{ .counted = 0 }, .{ .stream = .{ .id = try .of(id) } });
        }
        fn run(inner: Io, to: *Journal, listing: *const bool, met: *bool) !void {
            if (listing.* and !to.state.state.isHeld()) met.* = true;
            try to.compact(inner, .fromRaw(1));
            try add(inner, to, "b");
        }
    };
    for ([_][]const u8{ "a", "b", "a" }) |id| try Writer.add(hooked, journal, id);

    var listing = false;
    var writing = try hooked.concurrent(Writer.run, .{ hooked, journal, &listing, unlocked });
    defer writing.cancel(hooked) catch |err| {
        // Cancellation joins the task; its error was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    listing = true;
    const list = try journal.streams(testing.allocator, hooked);
    listing = false;
    defer list.deinit();
    try writing.await(hooked);

    const moments = [_][2]Want{
        .{ .{ .id = "a", .first = 1, .newest = 2 }, .{ .id = "b", .first = 1, .newest = 1 } },
        .{ .{ .id = "a", .first = 2, .newest = 2 }, .{ .id = "b", .first = 1, .newest = 1 } },
        .{ .{ .id = "a", .first = 2, .newest = 2 }, .{ .id = "b", .first = 1, .newest = 2 } },
    };
    const items = list.items();
    if (items.len != 2) return error.StreamsMissing;
    for (moments) |moment| {
        for (moment, items) |want, item| {
            if (!std.mem.eql(u8, want.id, item.stream.bytes)) break;
            if (!item.first.eql(.fromRaw(want.first)) or !item.newest.eql(.fromRaw(want.newest))) break;
        } else return;
    }
    return error.OfNoMoment;
}

fn listedBody(unlocked: *bool, c: *shakedown.Case) anyerror!void {
    const sim = try c.sim(.{ .fs = .{ .names = names } });
    switch (sim.run(listedBeside, .{ sim.io(), unlocked })) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unfinished,
    }
}

test "a listing beside a compaction and an append is of one moment, in every order within one preemption" {
    var unlocked = false;
    const searched = try shakedown.explore(testing.allocator, &unlocked, listedBody, .{ .preemptions = 1 });
    try testing.expect(searched.complete);
    // The writer had its turn in the middle of a listing, with the lock free.
    try testing.expect(unlocked);
}
