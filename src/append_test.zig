//! The two append verbs: what each option asks for, what a refusal says, and
//! what a record or a batch whose durability is left to a later sync promises.

const std = @import("std");
const testing = std.testing;
const expect = @import("shakedown").expect;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
const Seam = @import("airlock.testing").Seam;
const Seq = chronicle.Seq;
const StreamVersion = chronicle.StreamVersion;

const Event = union(enum) {
    counted: u32,
};

const Journal = chronicle.Journal(Event);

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

const Verb = enum { append, append_all };

/// One append through `verb`, a batch of two where that is what it takes.
fn offer(journal: *Journal, verb: Verb, options: Journal.AppendOptions) Journal.AppendError!Journal.Appended {
    const io = testing.io;
    return switch (verb) {
        .append => journal.append(io, .fromRaw(9), .{ .counted = 9 }, options),
        .append_all => journal.appendAll(io, &.{
            .{ .at = .fromRaw(9), .event = .{ .counted = 9 } },
            .{ .at = .fromRaw(9), .event = .{ .counted = 10 } },
        }, .{ .expect = options.expect, .stream = options.stream, .durability = options.durability, .diagnostics = options.diagnostics }),
    };
}

test "a refused append names the newest seq and the stream's version" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, .{ .max_segment_records = .fromRaw(2) });
    defer journal.deinit(io);
    const a = try chronicle.Stream.of("a");
    const b = try chronicle.Stream.of("b");
    for (1..4) |i| _ = try journal.append(io, .fromRaw(1), .{ .counted = @intCast(i) }, .{ .stream = .{ .id = a } });
    _ = try journal.append(io, .fromRaw(1), .{ .counted = 4 }, .{});

    for (std.enums.values(Verb)) |verb| {
        // Both expectations fail: the journal's is the one it is refused by.
        var met: Journal.AppendDiagnostics = .{};
        try expect.failure(error.WrongExpectedSeq, offer(journal, verb, .{ .expect = .fromRaw(3), .stream = .{ .id = a, .expect = .no_stream }, .diagnostics = &met }));
        try expect.equal(Seq.fromRaw(4), met.newest);
        try expect.equal(StreamVersion.fromRaw(3), met.version);

        met = .{};
        try expect.failure(error.WrongExpectedVersion, offer(journal, verb, .{ .expect = .fromRaw(4), .stream = .{ .id = a, .expect = .{ .exact = .fromRaw(2) } }, .diagnostics = &met }));
        try expect.equal(Seq.fromRaw(4), met.newest);
        try expect.equal(StreamVersion.fromRaw(3), met.version);

        // No stream named, and one that holds nothing.
        met = .{ .version = .fromRaw(99) };
        try expect.failure(error.WrongExpectedSeq, offer(journal, verb, .{ .expect = chronicle.beginning, .diagnostics = &met }));
        try expect.equal(Seq.fromRaw(4), met.newest);
        try expect.equal(StreamVersion.fromRaw(0), met.version);
        met = .{ .version = .fromRaw(99) };
        try expect.failure(error.WrongExpectedVersion, offer(journal, verb, .{ .stream = .{ .id = b, .expect = .exists }, .diagnostics = &met }));
        try expect.equal(Seq.fromRaw(4), met.newest);
        try expect.equal(StreamVersion.fromRaw(0), met.version);

        // Nothing written, and nothing latched.
        try expect.equal(Seq.fromRaw(4), try journal.lastSeq(io));
        try testing.expect(!(try journal.status(io)).persistence_failed);
    }

    // An append that goes ahead says nothing there, and neither does one
    // refused for another reason.
    var untouched: Journal.AppendDiagnostics = .{ .newest = .fromRaw(99), .version = .fromRaw(98) };
    const both: Journal.AppendOptions = .{ .expect = .fromRaw(4), .stream = .{ .id = a, .expect = .{ .exact = .fromRaw(3) } }, .diagnostics = &untouched };
    const appended = try offer(journal, .append, both);
    try expect.equal(Seq.fromRaw(5), appended.seq);
    try expect.equal(StreamVersion.fromRaw(4), appended.version.?);
    const reader = try Journal.open(testing.allocator, io, place.path, .{ .access = .read });
    defer reader.deinit(io);
    try expect.failure(error.ReadOnly, offer(reader, .append, both));
    try expect.equal(Seq.fromRaw(99), untouched.newest);
    try expect.equal(StreamVersion.fromRaw(98), untouched.version);
}

test "an empty batch checks both expectations and says where the journal and the stream are" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, .{});
    defer journal.deinit(io);
    const a = try chronicle.Stream.of("a");
    const none = try journal.appendAll(io, &.{}, .{ .expect = chronicle.beginning, .stream = .{ .id = a, .expect = .no_stream } });
    try expect.equal(chronicle.beginning, none.seq);
    try expect.equal(chronicle.no_version, none.version.?);

    _ = try journal.append(io, .fromRaw(1), .{ .counted = 1 }, .{ .stream = .{ .id = a } });
    _ = try journal.append(io, .fromRaw(2), .{ .counted = 2 }, .{});
    const there = try journal.appendAll(io, &.{}, .{ .expect = .fromRaw(2), .stream = .{ .id = a, .expect = .{ .exact = .fromRaw(1) } } });
    try expect.equal(Seq.fromRaw(2), there.seq);
    try expect.equal(StreamVersion.fromRaw(1), there.version.?);
    try testing.expect((try journal.appendAll(io, &.{}, .{})).version == null);

    try expect.failure(error.WrongExpectedSeq, journal.appendAll(io, &.{}, .{ .expect = .fromRaw(1), .stream = .{ .id = a, .expect = .{ .exact = .fromRaw(1) } } }));
    try expect.failure(error.WrongExpectedVersion, journal.appendAll(io, &.{}, .{ .expect = .fromRaw(2), .stream = .{ .id = a, .expect = .no_stream } }));
    try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
}

test "a deferred batch is published at once, syncs nothing, and is durable with the next append that is" {
    for (std.enums.values(Journal.Commit)) |commit| {
        const hooked = try Seam.create(testing.allocator, testing.io, .{});
        defer hooked.destroy();
        const io = hooked.io();
        var place = try Place.init();
        defer place.deinit();
        {
            // A record no sync covered: the first that is to be durable
            // after it waits for a sync of it, and a deferred one does not.
            const journal = try Journal.open(testing.allocator, io, place.path, .{ .sync = .never });
            defer journal.deinit(io);
            _ = try journal.append(io, .fromRaw(1), .{ .counted = 1 }, .{});
        }
        const journal = try Journal.open(testing.allocator, io, place.path, .{});
        defer journal.deinit(io);
        const before = hooked.syncs();
        const last = try journal.appendAll(io, &.{
            .{ .at = .fromRaw(2), .event = .{ .counted = 2 } },
            .{ .at = .fromRaw(3), .event = .{ .counted = 3 } },
            .{ .at = .fromRaw(4), .event = .{ .counted = 4 } },
        }, .{ .commit = commit, .durability = .deferred });
        try expect.equal(Seq.fromRaw(4), last.seq);
        try expect.equal(before, hooked.syncs());
        try expect.equal(Seq.fromRaw(4), try journal.lastSeq(io));
        {
            // The operating system has them: a reader of the files does too.
            const reader = try Journal.open(testing.allocator, io, place.path, .{ .access = .read });
            defer reader.deinit(io);
            try expect.equal(Seq.fromRaw(4), try reader.lastSeq(io));
        }
        _ = try journal.append(io, .fromRaw(5), .{ .counted = 5 }, .{});
        try testing.expect(hooked.syncs() > before);
        try expect.equal(chronicle.Records.fromRaw(5), try journal.verify(io));
    }
}
