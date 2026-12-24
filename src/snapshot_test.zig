//! The snapshot at open and after it: what an open checks before it repairs
//! anything, and what `loadSnapshot` hands out.

const std = @import("std");
const testing = std.testing;
const expect = @import("shakedown").expect;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
const Seq = chronicle.Seq;

const Event = union(enum) {
    counted: u32,
};

const Journal = chronicle.Journal(Event);

/// A journal's directory under a fresh temporary one.
const Place = struct {
    tmp: testing.TmpDir,
    path: []u8,
    arena: std.heap.ArenaAllocator,

    fn init() !Place {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        return .{
            .tmp = tmp,
            .path = try Io.Dir.path.join(testing.allocator, &.{ root, "log" }),
            .arena = .init(testing.allocator),
        };
    }

    fn deinit(p: *Place) void {
        p.arena.deinit();
        testing.allocator.free(p.path);
        p.tmp.cleanup();
    }

    /// The journal's file `name`, relative to the temporary directory.
    fn sub(p: *Place, name: []const u8) ![]const u8 {
        return Io.Dir.path.join(p.arena.allocator(), &.{ "log", name });
    }

    fn read(p: *Place, name: []const u8) ![]u8 {
        return p.tmp.dir.readFileAlloc(testing.io, try p.sub(name), p.arena.allocator(), .unlimited);
    }

    fn write(p: *Place, name: []const u8, data: []const u8) !void {
        return p.tmp.dir.writeFile(testing.io, .{ .sub_path = try p.sub(name), .data = data });
    }

    fn remove(p: *Place, name: []const u8) !void {
        return p.tmp.dir.deleteFile(testing.io, try p.sub(name));
    }

    const File = struct { name: []const u8, bytes: []const u8 };

    /// Every file of the journal but the segments' indexes and their stream
    /// indexes, which are caches: any open may build the first again, and
    /// removes a stream index beside a segment whose index does not say that
    /// it was closed.
    fn files(p: *Place) ![]const File {
        const a = p.arena.allocator();
        var found: std.ArrayList(File) = .empty;
        var dir = try p.tmp.dir.openDir(testing.io, "log", .{ .iterate = true });
        defer dir.close(testing.io);
        var it = dir.iterate();
        while (try it.next(testing.io)) |entry| {
            if (std.mem.endsWith(u8, entry.name, chronicle.index_extension) or std.mem.endsWith(u8, entry.name, ".sdx")) continue;
            const name = try a.dupe(u8, entry.name);
            try found.append(a, .{ .name = name, .bytes = try p.read(name) });
        }
        return found.items;
    }
};

/// What a writer that was stopped left for the next open to put right.
const Left = enum {
    /// The newest record, cut short.
    torn_tail,
    /// An atomic batch without its last record.
    cut_batch,
    /// A segment that is not the newest with the zeros reserved past its
    /// records.
    untrimmed_segment,
};

const by_four: Journal.Options = .{ .sync = .on_segment, .max_segment_records = .fromRaw(4) };

/// A journal of two segments of four records with a snapshot that cannot be
/// read, and `left` in it. Returns the newest record an open keeps.
fn leave(place: *Place, left: Left) !Seq {
    const io = testing.io;
    const first: []const u8 = &chronicle.segmentName(.fromRaw(1));
    const second: []const u8 = &chronicle.segmentName(.fromRaw(5));
    {
        const journal = try Journal.open(testing.allocator, io, place.path, by_four);
        defer journal.deinit(io);
        for (1..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), .{ .counted = @intCast(i) }, .{});
        _ = try journal.appendAll(io, &.{
            .{ .at = .fromRaw(6), .event = .{ .counted = 6 } },
            .{ .at = .fromRaw(7), .event = .{ .counted = 7 } },
            .{ .at = .fromRaw(8), .event = .{ .counted = 8 } },
        }, .{ .commit = if (left == .cut_batch) .atomic else .group });
    }
    try place.write(chronicle.snapshot_name, "not a snapshot");
    switch (left) {
        .torn_tail => {
            try place.remove(&chronicle.indexName(.fromRaw(5)));
            const bytes = try place.read(second);
            try place.write(second, bytes[0 .. bytes.len - 10]);
            return .fromRaw(7);
        },
        .cut_batch => {
            try place.remove(&chronicle.indexName(.fromRaw(5)));
            const bytes = try place.read(second);
            try place.write(second, bytes[0..std.mem.find(u8, bytes, "{\"seq\":8,").?]);
            return .fromRaw(5);
        },
        .untrimmed_segment => {
            try place.remove(&chronicle.indexName(.fromRaw(1)));
            const zeros: [64]u8 = @splat(0);
            try place.write(first, try std.mem.concat(place.arena.allocator(), u8, &.{ try place.read(first), &zeros }));
            return .fromRaw(8);
        },
    }
}

test "an open that refuses its snapshot leaves every file as it was" {
    const io = testing.io;
    for (std.enums.values(Left)) |left| {
        var place = try Place.init();
        defer place.deinit();
        const kept = try leave(&place, left);
        const found = try place.files();

        try expect.failure(error.CorruptSnapshot, Journal.open(testing.allocator, io, place.path, by_four));
        try expect.equal(found.len, (try place.files()).len);
        for (found) |file| try testing.expectEqualStrings(file.bytes, try place.read(file.name));

        // With the snapshot gone the open goes on, and what was left is put
        // right: there was something to change.
        try place.remove(chronicle.snapshot_name);
        const journal = try Journal.open(testing.allocator, io, place.path, by_four);
        defer journal.deinit(io);
        try expect.equal(kept, try journal.lastSeq(io));
        var changed = false;
        for (found) |file| {
            if (std.mem.eql(u8, file.name, chronicle.snapshot_name)) continue;
            if (!std.mem.eql(u8, file.bytes, try place.read(file.name))) changed = true;
        }
        try testing.expect(changed);
    }
}

test "check_snapshot false opens, and loadSnapshot says what is wrong" {
    const io = testing.io;
    const Bad = struct { document: []const u8, says: Journal.LoadSnapshotError };
    for ([_]Bad{
        .{ .document = "not a snapshot", .says = error.CorruptSnapshot },
        .{ .document = "{\"fmt\":1,\"seq\":1,\"state\":\"not base64!\"}", .says = error.CorruptSnapshot },
        .{ .document = "{\"fmt\":2,\"seq\":1,\"state\":\"aGk=\"}", .says = error.UnsupportedFormat },
        .{ .document = "{\"fmt\":1,\"seq\":1,\"state\":\"aGk=\"}" ++ @as([64]u8, @splat(' ')), .says = error.SnapshotTooLarge },
    }) |bad| {
        var place = try Place.init();
        defer place.deinit();
        var options: Journal.Options = .{ .max_snapshot_bytes = .fromRaw(64) };
        {
            const journal = try Journal.open(testing.allocator, io, place.path, options);
            defer journal.deinit(io);
            _ = try journal.append(io, .fromRaw(1), .{ .counted = 1 }, .{});
        }
        try place.write(chronicle.snapshot_name, bad.document);
        try expect.failure(bad.says, Journal.open(testing.allocator, io, place.path, options));

        options.check_snapshot = false;
        {
            const journal = try Journal.open(testing.allocator, io, place.path, options);
            defer journal.deinit(io);
            try expect.equal(chronicle.Records.fromRaw(1), try journal.verify(io));
            try expect.failure(bad.says, journal.loadSnapshot(testing.allocator, io));
            try testing.expectEqualStrings(bad.document, try place.read(chronicle.snapshot_name));
            // A new one replaces it.
            try journal.snapshot(io, "hi");
        }
        options.check_snapshot = true;
        const journal = try Journal.open(testing.allocator, io, place.path, options);
        defer journal.deinit(io);
        const snapshot = (try journal.loadSnapshot(testing.allocator, io)).?;
        defer snapshot.deinit();
        try testing.expectEqualStrings("hi", snapshot.state);
    }
}

test "loadSnapshot reads the snapshot there is at each call, and what it returns outlives the journal" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    var held: ?Journal.Snapshot = null;
    defer if (held) |snapshot| snapshot.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, place.path, .{});
        defer journal.deinit(io);
        try testing.expect((try journal.loadSnapshot(testing.allocator, io)) == null);
        for (1..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), .{ .counted = @intCast(i) }, .{});
        try journal.snapshot(io, "through three");
        try journal.compact(io, .fromRaw(3));
        held = try journal.loadSnapshot(testing.allocator, io);
        // One of a record past the newest is of no history the journal has.
        try place.write(chronicle.snapshot_name, "{\"fmt\":1,\"seq\":4,\"state\":\"aGk=\"}");
        try testing.expect((try journal.loadSnapshot(testing.allocator, io)) == null);
    }
    try expect.equal(Seq.fromRaw(3), held.?.seq);
    try testing.expectEqualStrings("through three", held.?.state);
}
