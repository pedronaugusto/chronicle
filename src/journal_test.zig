//! The suite. Every test opens a real journal on a real directory through
//! `std.testing.io`, because what this package promises is about files.

const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const expect = @import("shakedown").expect;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
const strand = @import("journal/jsonl.zig").strand;
const Seq = chronicle.Seq;
const Bytes = chronicle.Bytes;
const Records = chronicle.Records;
const scalar = @import("journal/values.zig");
const airlock = @import("airlock");
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const aegis = @import("aegis");
/// A one-way flag between a test and the task it starts: down until the task says.
const Flag = enum(u8) { down, up };
const seam = @import("airlock.testing");
const Seam = seam.Seam;
/// The lock helper's path, which the run gives the tests: the build compiles
/// it beside this suite.
fn lockHelper() ![]const u8 {
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    return testing.allocator.dupe(u8, env.get("CHRONICLE_LOCK_HELPER") orelse return error.NoLockHelper);
}

/// The events of a tiny registry: enough shape to fold, and an `unknown` arm
/// so a record from an older schema has somewhere to land.
const Event = union(enum) {
    created: struct { id: u32, name: []const u8 },
    renamed: struct { id: u32, name: []const u8 },
    removed: struct { id: u32 },
    unknown: strand.json.Value,
};

const Journal = chronicle.Journal(Event);

/// The start of the name of every temporary the journal writes beside its files.
const temporary_prefix = ".chronicle-tmp-";
/// A temporary's name as the journal draws one: the prefix and 26 base32
/// characters.
const temporary_name = temporary_prefix ++ shakedown.corpus.repeat("a", 26);

const implementation = @import("journal.zig");

fn journalState(owner: anytype) *implementation.Journal(@FieldType(@typeInfo(@TypeOf(owner)).pointer.child.Record, "event")) {
    return &owner.state;
}

/// A journal's state with no lock taken, for a test that looks inside it
/// between calls, when no task is using the journal.
fn quiescent(owner: anytype) @TypeOf(journalState(owner).state.teardown()) {
    return journalState(owner).state.teardown();
}

fn replayState(comptime E: type, walk: *chronicle.Journal(E).Replay) *implementation.Journal(E).Replay {
    return &walk.state;
}

/// A fold: the state the log adds up to. Two folds of the same records are
/// equal whether the records came off the disk or arrived live, which is what
/// several tests below check.
const Registry = struct {
    totals: Totals = .{},
    sink: Journal.Sink = .{ .applyFn = apply },

    /// What a snapshot holds, and what two folds are compared by.
    const Totals = struct {
        live: u32 = 0,
        events: u32 = 0,
        unknown: u32 = 0,
        names: u64 = 0,
        last: u64 = 0,
    };

    fn apply(sink: *Journal.Sink, _: Io, record: Journal.Record) Journal.SinkError!void {
        const self: *Registry = @fieldParentPtr("sink", sink);
        const totals = &self.totals;
        totals.events += 1;
        totals.last = record.seq.raw();
        switch (record.event) {
            .created => |e| {
                totals.live += 1;
                totals.names ^= std.hash.Wyhash.hash(e.id, e.name);
            },
            .renamed => |e| totals.names ^= std.hash.Wyhash.hash(e.id, e.name),
            .removed => totals.live -= 1,
            .unknown => totals.unknown += 1,
        }
    }
};

/// `testing.allocator` for a fixture of tens of thousands of records: it
/// finds leaks the same way, but captures no stack trace per allocation,
/// which is where a Debug build of that many appends spends most of a
/// minute. Deinit through `expectNoLeak`, after the journal that used it.
fn fixtureAllocator() std.heap.SafeAllocator {
    return .init(std.heap.page_allocator, .{ .stack_trace_frames = 0 });
}

fn expectNoLeak(gpa: *std.heap.SafeAllocator) void {
    if (gpa.deinit() != 0) @panic("the fixture allocator found a leak");
}

/// Every time an allocator was asked for memory it did not already hold: an
/// allocation, a remap, or a resize in place.
fn grown(counting: *const shakedown.alloc.Counting) u64 {
    return counting.allocations + counting.remaps + counting.resizes;
}

/// Append the records `first` through `last`, each stamped with its own
/// number, in batches: a fixture of tens of thousands of records written one
/// flush per batch rather than one per record, and otherwise byte for byte
/// what `append` would have written.
fn fill(io: Io, journal: *Journal, first: u64, last: u64, name: []const u8) !void {
    var batch: [500]Journal.Entry = undefined;
    var next = first;
    while (next <= last) {
        var n: usize = 0;
        while (n < batch.len and next <= last) : (next += 1) {
            batch[n] = .{ .at = .fromRaw(@intCast(next)), .event = created(@intCast(next), name) };
            n += 1;
        }
        _ = try journal.appendAll(io, batch[0..n], .{});
    }
}

fn created(id: u32, name: []const u8) Event {
    return .{ .created = .{ .id = id, .name = name } };
}

/// Counts the workspaces this process has named, so that two of them in the
/// same test binary differ in name before any randomness.
var workspaces: aegis.Atomic(Workspaces) = .init(.fromRaw(0));
const Workspaces = aegis.units.Count(enum { workspace }, u64);

/// Where every workspace is made.
const workspace_parent = ".zig-cache/tmp";

/// A directory name for a workspace, which `createWorkspace` makes only if no
/// other process holds it.
///
/// `std.testing.tmpDir` names its directory from the test runner's random
/// stream. A fuzzing run forks several workers, each inheriting that stream at
/// the point it was forked, so every worker asks for the same directory in the
/// same order: one of them removes the directory another is working in, and
/// the failure that comes back is whatever the loser happened to be doing —
/// `error.FileNotFound`, `error.Locked`, `error.BadPathName`. The trailing
/// bytes come from `randomSecure`, which reads fresh entropy rather than a
/// stored state a fork could have copied; and since a name is taken only by
/// creating its directory, which fails where it exists, two workers that drew
/// the same name still never share it.
fn workspaceName(buffer: *[64]u8) []const u8 {
    var fresh: [8]u8 = undefined;
    testing.io.randomSecure(&fresh) catch testing.io.random(&fresh);
    return std.mem.print(buffer, workspace_parent ++ "/chronicle-{d}-{x}", .{
        workspaces.fetchAddWrapping(.fromRaw(1), .monotonic).raw(),
        std.mem.readInt(u64, &fresh, .little),
    }) catch unreachable;
}

/// Makes a workspace directory no other process holds: a name is drawn again
/// while its directory exists already.
fn createWorkspace(io: Io, buffer: *[64]u8) ![]const u8 {
    const cwd: Io.Dir = .cwd();
    try cwd.createDirPath(io, workspace_parent);
    while (true) {
        const name = workspaceName(buffer);
        cwd.createDir(io, name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => |e| return e,
        };
        return name;
    }
}

/// A temporary directory plus the absolute path of a journal inside it, torn
/// down together. `sub` names a file relative to the temporary directory, so a
/// test can write the file shapes a crash produces and open them.
const Workspace = struct {
    root: Io.Dir,
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    path: []const u8,
    /// Where `root` is, relative to the current directory, for `deleteTree`.
    root_path: []const u8,

    fn init(name: []const u8) !Workspace {
        const io = testing.io;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();

        var buffer: [64]u8 = undefined;
        const root_path = try arena.allocator().dupe(u8, try createWorkspace(io, &buffer));
        const cwd: Io.Dir = .cwd();
        errdefer cwd.deleteTree(io, root_path) catch |err| {
            // Rollback must preserve the original setup failure.
            std.log.debug("fixture rollback: {t}", .{err});
        };
        const root = try cwd.openDir(io, root_path, .{ .iterate = true });
        errdefer root.close(io);

        const absolute = try root.realPathFileAlloc(io, ".", arena.allocator());
        const path = try std.Io.Dir.path.join(arena.allocator(), &.{ absolute, name });
        return .{ .root = root, .arena = arena, .name = name, .path = path, .root_path = root_path };
    }

    fn deinit(self: *Workspace) void {
        const io = testing.io;
        self.root.close(io);
        Io.Dir.cwd().deleteTree(io, self.root_path) catch |err| {
            // A fixture operation must fail the test when it cannot complete.
            std.log.err("fixture operation: {t}", .{err});
        };
        self.arena.deinit();
        self.* = undefined;
    }

    /// `<journal>/<file>`, relative to the temporary directory.
    fn sub(self: *Workspace, file: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(self.arena.allocator(), &.{ self.name, file });
    }

    /// An absolute path beside the journal, for a second directory a test
    /// needs — somewhere to copy into, and never inside the journal.
    fn beside(self: *Workspace, other: []const u8) ![]const u8 {
        const root = std.Io.Dir.path.dirname(self.path).?;
        return std.Io.Dir.path.join(self.arena.allocator(), &.{ root, other });
    }

    fn segment(self: *Workspace, base_seq: u64) ![]const u8 {
        return self.sub(&chronicle.segmentName(Seq.fromRaw(base_seq)));
    }

    fn index(self: *Workspace, base_seq: u64) ![]const u8 {
        return self.sub(&chronicle.indexName(Seq.fromRaw(base_seq)));
    }

    fn read(self: *Workspace, sub_path: []const u8) ![]u8 {
        return self.root.readFileAlloc(testing.io, sub_path, self.arena.allocator(), .unlimited);
    }

    fn write(self: *Workspace, sub_path: []const u8, data: []const u8) !void {
        try self.root.createDirPath(testing.io, self.name);
        return self.root.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
    }

    /// How many temporaries the journal's own writes left in its directory.
    fn temporaries(self: *Workspace) !usize {
        var dir = try self.root.openDir(testing.io, self.name, .{ .iterate = true });
        defer dir.close(testing.io);
        var count: usize = 0;
        var it = dir.iterate();
        while (try it.next(testing.io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, temporary_prefix)) count += 1;
        }
        return count;
    }

    fn exists(self: *Workspace, sub_path: []const u8) bool {
        self.root.access(testing.io, sub_path, .{}) catch return false;
        return true;
    }

    /// One record, as a test writes them by hand.
    const Line = struct {
        seq: u64,
        at: i64 = 1,
        v: u32 = 1,
        /// The event, as JSON.
        ev: []const u8,
    };

    /// Write a segment file holding exactly these records, behind the line
    /// that says what the file is.
    fn writeRecords(self: *Workspace, base_seq: u64, root: u32, lines: []const Line) !void {
        var written: Handwritten = try .init(base_seq, root);
        defer written.deinit();
        for (lines) |line| try written.record(line.seq, line.at, line.v, line.ev);
        try self.write(try self.segment(base_seq), written.written());
    }

    /// Write a segment file holding exactly these bytes, behind that line:
    /// for the shapes that are not records at all.
    fn writeRaw(self: *Workspace, base_seq: u64, bytes: []const u8) !void {
        var written: Handwritten = try .init(base_seq, 1);
        defer written.deinit();
        try written.raw(bytes);
        try self.write(try self.segment(base_seq), written.written());
    }
};

/// The `p` a record line carries: the checksum of the record before it.
fn backLinkOf(line: []const u8) !u32 {
    const opening = ",\"p\":";
    const at = std.mem.find(u8, line, opening) orelse return error.TestExpectedRecord;
    var end = at + opening.len;
    while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
    return std.fmt.parseInt(u32, line[at + opening.len .. end], 10);
}

/// A segment file's records, without the line at its head that says what the
/// file is.
fn recordBytes(segment_bytes: []const u8) u64 {
    const newline = std.mem.findScalar(u8, segment_bytes, '\n') orelse return 0;
    return segment_bytes.len - (newline + 1);
}

/// The chain root a segment file's first line names, for a test that has to
/// rebuild what the journal wrote.
fn rootOf(segment_bytes: []const u8) !u32 {
    const newline = std.mem.findScalar(u8, segment_bytes, '\n') orelse return error.TestExpectedHeader;
    const opening = "\"root\":";
    const at = std.mem.find(u8, segment_bytes[0..newline], opening) orelse return error.TestExpectedHeader;
    const digits = segment_bytes[at + opening.len .. newline - 1];
    return std.fmt.parseInt(u32, digits, 10);
}

/// A segment file built by hand, for the tests that make the shapes a crash
/// produces rather than simulating them.
///
/// It writes the line that says what the file is, and then records linked to
/// each other exactly as `append` links them: each carries the checksum of
/// the one before it, and the first carries the file's root.
const Handwritten = struct {
    bytes: std.ArrayList(u8),
    link: u32,

    fn init(base_seq: u64, root: u32) !Handwritten {
        return initAs(1, base_seq, root);
    }

    /// A segment that says the log begins at it: what a compaction and a drop
    /// leave oldest.
    fn initStart(base_seq: u64, root: u32) !Handwritten {
        return initAs(3, base_seq, root);
    }

    fn initAs(version: u32, base_seq: u64, root: u32) !Handwritten {
        var self: Handwritten = .{ .bytes = .empty, .link = root };
        errdefer self.bytes.deinit(testing.allocator);
        try self.print("{{\"chronicle\":{d},\"base\":{d},\"root\":{d}}}\n", .{ version, base_seq, root });
        return self;
    }

    fn print(self: *Handwritten, comptime format: []const u8, args: anytype) !void {
        const text = try testing.allocator.print(format, args);
        defer testing.allocator.free(text);
        try self.bytes.appendSlice(testing.allocator, text);
    }

    fn deinit(self: *Handwritten) void {
        self.bytes.deinit(testing.allocator);
        self.* = undefined;
    }

    /// One record, checksummed and linked. `ev` is its event as JSON.
    fn record(self: *Handwritten, seq: u64, at: i64, version: u32, ev: []const u8) !void {
        const covered = try testing.allocator.print(
            "{{\"seq\":{d},\"at\":{d},\"v\":{d},\"p\":{d},\"ev\":{s}",
            .{ seq, at, version, self.link, ev },
        );
        defer testing.allocator.free(covered);
        const sum = chronicle.checksum(covered);
        try self.bytes.appendSlice(testing.allocator, covered);
        try self.print(",\"c\":{d}}}\n", .{sum});
        self.link = sum;
    }

    /// Bytes exactly as given: a torn line, a line that is not a record, the
    /// half of a record a crash left.
    fn raw(self: *Handwritten, bytes: []const u8) !void {
        try self.bytes.appendSlice(testing.allocator, bytes);
    }

    /// A line of the caller's own making, closed with the checksum it should
    /// carry: for the envelopes this package would never write, where the
    /// checksum must not be what is wrong with them.
    fn checked(self: *Handwritten, covered: []const u8) !void {
        const sum = chronicle.checksum(covered);
        try self.bytes.appendSlice(testing.allocator, covered);
        try self.print(",\"c\":{d}}}\n", .{sum});
        self.link = sum;
    }

    fn written(self: *const Handwritten) []const u8 {
        return self.bytes.items;
    }
};

/// The checksum the last record of a segment ends with.
fn lastSum(segment: []const u8) !u32 {
    const from = std.mem.findLast(u8, segment, ",\"c\":").? + ",\"c\":".len;
    return std.fmt.parseInt(u32, segment[from..std.mem.findScalarPos(u8, segment, from, '}').?], 10);
}

/// Make the two checksums of an index agree with its bytes: the entries', and
/// the header's, which leaves out its own four.
fn sealIndexBytes(index: []u8) void {
    std.mem.writeInt(u32, index[92..96], chronicle.checksum(index[96..]), .little);
    var header: [92]u8 = undefined;
    @memcpy(header[0..88], index[0..88]);
    @memcpy(header[88..92], index[92..96]);
    std.mem.writeInt(u32, index[88..92], chronicle.checksum(&header), .little);
}

/// A dense v4 index for a handwritten segment whose timestamps equal its
/// sequence numbers, none of its records with `u`.
fn denseIndex(segment: []const u8, base_seq: u64, records: u64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    try out.appendNTimes(testing.allocator, 0, 96);
    @memcpy(out.items[0..8], "chridx\x04\n");
    std.mem.writeInt(u64, out.items[8..16], segment.len, .little);
    std.mem.writeInt(i64, out.items[16..24], @intCast(base_seq), .little);
    std.mem.writeInt(i64, out.items[24..32], @intCast(base_seq + records - 1), .little);
    std.mem.writeInt(u64, out.items[32..40], base_seq, .little);
    std.mem.writeInt(u64, out.items[40..48], records, .little);
    std.mem.writeInt(u32, out.items[48..52], 0, .little);
    // The timestamps rise, and the segment was synced.
    std.mem.writeInt(u32, out.items[52..56], 3, .little);

    var offset = std.mem.findScalar(u8, segment, '\n').? + 1;
    for (0..records) |ordinal| {
        const start = out.items.len;
        try out.appendNTimes(testing.allocator, 0, 24);
        const seq = base_seq + ordinal;
        std.mem.writeInt(u64, out.items[start..][0..8], seq, .little);
        std.mem.writeInt(u64, out.items[start + 8 ..][0..8], offset, .little);
        std.mem.writeInt(i64, out.items[start + 16 ..][0..8], @intCast(seq), .little);
        offset = std.mem.findScalarPos(u8, segment, offset, '\n').? + 1;
    }
    std.mem.writeInt(u64, out.items[56..64], base_seq + records - 1, .little);
    std.mem.writeInt(u32, out.items[64..68], try lastSum(segment), .little);
    sealIndexBytes(out.items);
    return out.toOwnedSlice(testing.allocator);
}

//========================================================================
// The shape of the thing on the disk.
//========================================================================

test "an append returns the sequence number and puts one line in the first segment" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);

    try expect.equal(Seq.fromRaw(1), (try journal.append(io, .fromRaw(1_000), created(1, "one"), .{})).seq);
    try expect.equal(Seq.fromRaw(2), (try journal.append(io, .fromRaw(2_000), created(2, "two"), .{})).seq);

    // What is on the disk: the line that says what the file is, then the
    // records, each carrying the checksum of the one before it. `c` is the
    // CRC32C of everything in the line before it, so a line with a known
    // back-link is the definition of the format.
    var shape: Handwritten = try .init(1, 0);
    defer shape.deinit();
    try shape.record(1, 1000, 1,
        \\{"created":{"id":1,"name":"one"}}
    );
    try testing.expectEqualStrings(
        \\{"chronicle":1,"base":1,"root":0}
        \\{"seq":1,"at":1000,"v":1,"p":0,"ev":{"created":{"id":1,"name":"one"}},"c":3839747689}
        \\
    , shape.written());

    // And the file this journal wrote is that, with the root it was given.
    const on_disk = try ws.read(try ws.segment(1));
    var expected: Handwritten = try .init(1, try rootOf(on_disk));
    defer expected.deinit();
    try expected.record(1, 1000, 1,
        \\{"created":{"id":1,"name":"one"}}
    );
    try expected.record(2, 2000, 1,
        \\{"created":{"id":2,"name":"two"}}
    );
    try testing.expectEqualStrings(expected.written(), on_disk);

    // The record in memory is the line on the disk, parsed.
    const all = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer all.deinit();
    try testing.expect(all.complete());
    try expect.equal(@as(usize, 2), all.records().len);
    try testing.expectEqualStrings("two", all.records()[1].event.created.name);
    try expect.equal(@as(i64, 2_000), all.records()[1].at.raw());

    // A cursor is where a reader got to, so `copySince` is the rest of the tail --
    // and a cursor past the end is a reader ahead of this process, not an
    // error.
    const copied_tail_2 = try journal.copySince(testing.allocator, io, Seq.fromRaw(1));
    defer copied_tail_2.deinit();
    try expect.equal(@as(usize, 1), copied_tail_2.records().len);
    const copied_tail_3 = try journal.copySince(testing.allocator, io, Seq.fromRaw(2));
    defer copied_tail_3.deinit();
    try expect.equal(@as(usize, 0), copied_tail_3.records().len);
    const copied_tail_4 = try journal.copySince(testing.allocator, io, Seq.fromRaw(99));
    defer copied_tail_4.deinit();
    try expect.equal(@as(usize, 0), copied_tail_4.records().len);
    const copied_tail_5 = try journal.copySince(testing.allocator, io, Seq.fromRaw(99));
    defer copied_tail_5.deinit();
    try testing.expect(copied_tail_5.complete());

    // The directory is meant to be read by a person: one lock, one segment,
    // one index.
    try testing.expect(ws.exists(try ws.sub(chronicle.lock_name)));
    try testing.expect(ws.exists(try ws.index(1)));
    try expect.equal(@as(usize, 1), (try journal.segmentCount(io)));
}

test "a reopened journal continues the sequence and appends after the last line" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const first = try Journal.open(testing.allocator, io, ws.path, .{});
        defer first.deinit(io);
        _ = try first.append(io, .fromRaw(1), created(1, "before"), .{});
        _ = try first.append(io, .fromRaw(2), created(2, "also before"), .{});
    }

    const second = try Journal.open(testing.allocator, io, ws.path, .{});
    defer second.deinit(io);
    try expect.equal(Seq.fromRaw(2), try second.lastSeq(io));
    const copied_tail_6 = try second.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_6.deinit();
    try expect.equal(@as(usize, 2), copied_tail_6.records().len);
    const copied_tail_7 = try second.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_7.deinit();
    try testing.expectEqualStrings("before", copied_tail_7.records()[0].event.created.name);

    // Two records sharing a number would make a cursor ambiguous, so the seq
    // continues rather than starting again -- and the line lands after the
    // history rather than over it.
    try expect.equal(Seq.fromRaw(3), (try second.append(io, .fromRaw(3), created(3, "after"), .{})).seq);
    const on_disk = try ws.read(try ws.segment(1));
    try expect.equal(@as(usize, 4), std.mem.count(u8, on_disk, "\n"));
    try testing.expect(std.mem.find(u8, on_disk, "\"seq\":3") != null);
}

//========================================================================
// Batches.
//========================================================================

test "appendAll writes every entry and numbers them in order" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    var folded: Registry = .{};
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    try journal.subscribe(io, &.{&folded.sink}, chronicle.beginning);

    // An empty batch writes nothing and says where the log got to.
    try expect.equal(Seq.fromRaw(0), (try journal.appendAll(io, &.{}, .{})).seq);

    _ = try journal.append(io, .fromRaw(1), created(1, "alone"), .{});
    const batch = [_]Journal.Entry{
        .{ .at = .fromRaw(20), .event = created(2, "two") },
        .{ .at = .fromRaw(30), .event = .{ .renamed = .{ .id = 2, .name = "three" } } },
        .{ .at = .fromRaw(40), .event = .{ .removed = .{ .id = 2 } } },
    };
    // The returned number is the last of the batch, so the records it wrote
    // are the three sequence numbers ending there.
    try expect.equal(Seq.fromRaw(4), (try journal.appendAll(io, &batch, .{})).seq);
    try expect.equal(Seq.fromRaw(4), try journal.lastSeq(io));

    // Every record went to the sinks, in order, as if appended one at a time.
    try expect.equal(@as(u32, 4), folded.totals.events);
    try expect.equal(@as(u64, 4), folded.totals.last);
    try expect.equal(@as(u32, 1), folded.totals.live);

    // And the lines are on the disk with their own timestamps and checksums.
    const on_disk = try ws.read(try ws.segment(1));
    try expect.equal(@as(usize, 5), std.mem.count(u8, on_disk, "\n"));
    try expect.equal(@as(usize, 4), std.mem.count(u8, on_disk, ",\"c\":"));
    try testing.expect(std.mem.find(u8, on_disk, "\"seq\":3,\"at\":30") != null);
    try expect.equal(Records.fromRaw(4), try journal.verify(io));

    // A batch crossing a rotation is still one batch.
    var rolled = try Workspace.init("rolled");
    defer rolled.deinit();
    const rolling = try Journal.open(testing.allocator, io, rolled.path, small(2, 1024));
    defer rolling.deinit(io);
    var many: [7]Journal.Entry = undefined;
    for (&many, 0..) |*entry, i| entry.* = .{ .at = .fromRaw(@intCast(i)), .event = created(@intCast(i), "n") };
    try expect.equal(Seq.fromRaw(7), (try rolling.appendAll(io, &many, .{})).seq);
    try expect.equal(@as(usize, 4), (try rolling.segmentCount(io)));
    try expect.equal(Records.fromRaw(7), try rolling.verify(io));
}

test "a batch this journal cannot form leaves the log exactly as it was" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const cap = 256;
    const journal = try Journal.open(testing.allocator, io, ws.path, .{
        .sync = .never,
        .max_record_bytes = Bytes.fromRaw(cap),
        .max_segment_records = Records.fromRaw(2),
        .max_segment_bytes = Bytes.fromRaw(1 << 20),
    });
    defer journal.deinit(io);

    _ = try journal.append(io, .fromRaw(1), created(1, "before"), .{});
    const was = try ws.read(try ws.segment(1));

    // The fourth entry is a record this journal will not write. The three in
    // front of it have been staged by then, and crossed a rotation on the
    // way, so taking them back means unlinking a segment as well as
    // shortening one.
    const long: [cap]u8 = @splat('n');
    const batch = [_]Journal.Entry{
        .{ .at = .fromRaw(2), .event = created(2, "two") },
        .{ .at = .fromRaw(3), .event = created(3, "three") },
        .{ .at = .fromRaw(4), .event = created(4, "four") },
        .{ .at = .fromRaw(5), .event = created(5, &long) },
    };
    try expect.failure(error.RecordTooLarge, journal.appendAll(io, &batch, .{}));

    try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));
    try expect.equal(@as(usize, 1), (try journal.segmentCount(io)));
    try testing.expectEqualStrings(was, try ws.read(try ws.segment(1)));
    try expect.equal(Records.fromRaw(1), try journal.verify(io));

    // And the log goes on from where it was.
    try expect.equal(Seq.fromRaw(2), (try journal.append(io, .fromRaw(6), created(6, "after"), .{})).seq);
}

test "a refused batch whose records outgrow the write buffer is taken back whole" {
    // With nothing reserved the file is cut back; with space reserved ahead
    // the staged bytes are zeroed back into reserve.
    for ([_]u64{ 0, 1 << 14 }) |reserve| try refusedBatchOutgrowingTheBuffer(reserve);
}

fn refusedBatchOutgrowingTheBuffer(reserve: u64) !void {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // The staged record is longer than the buffer, so its bytes reach the
    // file while its newline is still buffered: the batch is half on the
    // disk and half in memory when the entry after it is refused.
    const cap = 256;
    const sized: [cap / 2]u8 = @splat('s');
    const long: [cap]u8 = @splat('n');
    const batch = [_]Journal.Entry{
        .{ .at = .fromRaw(2), .event = created(2, &sized) },
        .{ .at = .fromRaw(3), .event = created(3, &long) },
    };
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{
            .sync = .never,
            .max_record_bytes = Bytes.fromRaw(cap),
            .write_buffer_size = Bytes.fromRaw(8),
            .preallocate_bytes = Bytes.fromRaw(reserve),
        });
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "before"), .{});
        const was = try ws.read(try ws.segment(1));

        try expect.failure(error.RecordTooLarge, journal.appendAll(io, &batch, .{}));
        try testing.expect(!(try journal.status(io)).persistence_failed);
        try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));
        try expect.equal(Seq.fromRaw(1), try journal.reconcile(io));
        try testing.expectEqualStrings(was, try ws.read(try ws.segment(1)));
        try expect.equal(Seq.fromRaw(2), (try journal.append(io, .fromRaw(5), created(5, "after"), .{})).seq);
    }
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
    try expect.equal(Records.fromRaw(2), try journal.verify(io));
}

test "a batch cut off at any byte leaves a prefix of it, and the log goes on" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // The bytes one batch puts on the disk. Every one of them is a moment a
    // crash could have happened in.
    const batch = [_]Journal.Entry{
        .{ .at = .fromRaw(10), .event = created(1, "one") },
        .{ .at = .fromRaw(20), .event = created(2, "two") },
        .{ .at = .fromRaw(30), .event = created(3, "three") },
        .{ .at = .fromRaw(40), .event = created(4, "four") },
    };
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(4), (try journal.appendAll(io, &batch, .{})).seq);
    }
    const whole = try ws.read(try ws.segment(1));
    try expect.equal(@as(usize, 5), std.mem.count(u8, whole, "\n"));

    const name = try ws.segment(1);
    // From the end of the line that says what the file is: a crash before
    // that leaves a file that is not a segment yet, which is the case below.
    var cut = std.mem.findScalar(u8, whole, '\n').? + 1;
    while (cut <= whole.len) : (cut += 1) {
        const stopped = whole[0..cut];
        // A prefix of the batch is whole records up to the last newline; the
        // bytes after it are the line the writer was in the middle of.
        const complete = std.mem.findScalarLast(u8, stopped, '\n');
        const kept = if (complete) |at| stopped[0 .. at + 1] else stopped[0..0];
        const records = std.mem.count(u8, kept, "\n") - 1;

        try ws.write(name, stopped);
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);

        // What survived is a prefix of the batch, byte for byte -- not a
        // rewritten one, and never a record the batch did not write.
        try testing.expectEqualStrings(kept, try ws.read(name));
        try expect.equal(Bytes.fromRaw(stopped.len - kept.len), (try journal.status(io)).dropped_bytes);
        try expect.equal(Seq.fromRaw(records), try journal.lastSeq(io));
        try expect.equal(Records.fromRaw(records), try journal.verify(io));

        // And the log the crash left is one that continues: the next record
        // takes the number after the last one that survived.
        try expect.equal(
            Seq.fromRaw(records + 1),
            (try journal.append(io, .fromRaw(99), created(9, "after the crash"), .{})).seq,
        );
    }

    // A crash inside the first line leaves a file that does not say what it
    // is, which is a segment whose creation did not finish rather than a log
    // with a record in it. The next open writes that line again and starts.
    const head = std.mem.findScalar(u8, whole, '\n').?;
    try ws.write(name, whole[0 .. head - 3]);
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(0), try journal.lastSeq(io));
    try expect.equal(Bytes.fromRaw(head - 3), (try journal.status(io)).dropped_bytes);
    try expect.equal(Seq.fromRaw(1), (try journal.append(io, .fromRaw(99), created(9, "the first"), .{})).seq);
}

//========================================================================
// The crash cases.
//========================================================================

test "a final line the writer did not finish is dropped and the segment repaired" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const partial = "{\"seq\":2,\"at\":2,\"v\":1,\"p\":7,\"ev\":{\"crea";
    var crashed: Handwritten = try .init(1, 7);
    defer crashed.deinit();
    try crashed.record(1, 1, 1,
        \\{"created":{"id":1,"name":"kept"}}
    );
    try crashed.raw(partial);
    try ws.write(try ws.segment(1), crashed.written());

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);

        try expect.equal(Bytes.fromRaw(partial.len), (try journal.status(io)).dropped_bytes);
        const copied_tail_8 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
        defer copied_tail_8.deinit();
        try expect.equal(@as(usize, 1), copied_tail_8.records().len);
        try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));

        // Repaired means the next append is well formed, not merely that this
        // process ignored the tail.
        _ = try journal.append(io, .fromRaw(3), created(2, "next"), .{});
        const on_disk = try ws.read(try ws.segment(1));
        try testing.expect(std.mem.find(u8, on_disk, "crea\"") == null);
        try expect.equal(@as(usize, 3), std.mem.count(u8, on_disk, "\n"));
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, .{});
    defer reopened.deinit(io);
    const copied_tail_9 = try reopened.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_9.deinit();
    try expect.equal(@as(usize, 2), copied_tail_9.records().len);
    try expect.equal(Bytes.fromRaw(0), (try reopened.status(io)).dropped_bytes);
}

test "on_truncated .fail refuses the journal and leaves the segment as found" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    var crashed: Handwritten = try .init(1, 3);
    defer crashed.deinit();
    try crashed.record(1, 1, 1,
        \\{"removed":{"id":1}}
    );
    try crashed.raw("{\"seq\":2");
    const bytes = try testing.allocator.dupe(u8, crashed.written());
    defer testing.allocator.free(bytes);
    try ws.write(try ws.segment(1), bytes);
    try expect.failure(
        error.TruncatedRecord,
        Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail }),
    );
    try testing.expectEqualStrings(bytes, try ws.read(try ws.segment(1)));
}

/// A journal of three records whose third has had eight bytes in its middle
/// zeroed with its newline kept: a power cut that wrote the page holding the
/// newline and not the one before it. Returns the segment as written.
fn tornFinalRecord(io: Io, ws: *Workspace) ![]u8 {
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        for (1..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "a record long enough to tear"), .{});
    }
    const bytes = try ws.read(try ws.segment(1));
    const last = std.mem.findScalarLast(u8, bytes[0 .. bytes.len - 1], '\n').? + 1;
    const middle = last + (bytes.len - last) / 2;
    @memset(bytes[middle .. middle + 8], 0);
    try ws.write(try ws.segment(1), bytes);
    try ws.root.deleteFile(io, try ws.index(1));
    return bytes;
}

test "a final record torn with its newline kept is dropped on open" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const torn = try tornFinalRecord(io, &ws);
    const last = std.mem.findScalarLast(u8, torn[0 .. torn.len - 1], '\n').? + 1;

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
        try expect.equal(Bytes.fromRaw(torn.len - last), (try journal.status(io)).dropped_bytes);
        try testing.expectEqualStrings(torn[0..last], try ws.read(try ws.segment(1)));
        try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(4), created(3, "again"), .{})).seq);
    }
    const reopened = try Journal.open(testing.allocator, io, ws.path, .{ .verify = .full });
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(3), try reopened.lastSeq(io));
    try expect.equal(Bytes.fromRaw(0), (try reopened.status(io)).dropped_bytes);
}

test "on_truncated .fail refuses a final record torn with its newline kept" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const torn = try tornFinalRecord(io, &ws);
    // The zeros are no JSON: the line is not a record before any checksum
    // can be found in it.
    try expect.failure(
        error.CorruptRecord,
        Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail }),
    );
    try testing.expectEqualStrings(torn, try ws.read(try ws.segment(1)));
}

test "a damaged record before the final one is refused, not dropped" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        // Each synced before the next was written, which the next one says.
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .always });
        defer journal.deinit(io);
        for (1..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "a record long enough to tear"), .{});
    }
    const bytes = try ws.read(try ws.segment(1));
    const second = std.mem.find(u8, bytes, "\"seq\":2").?;
    @memset(bytes[second + 20 .. second + 28], 0);
    try ws.write(try ws.segment(1), bytes);
    try ws.root.deleteFile(io, try ws.index(1));
    // Zeros inside a string are no JSON: the record is refused as damage
    // before its checksum is read.
    try expect.failure(error.CorruptRecord, Journal.open(testing.allocator, io, ws.path, .{}));
    try testing.expectEqualStrings(bytes, try ws.read(try ws.segment(1)));
}

test "a reader opening while the writer creates the journal finds it empty" {
    const io = testing.io;
    // The segment file exists and its header has not reached it, wholly or
    // in part: the moment between a writer creating the file and writing
    // the line that says what it is.
    for ([_][]const u8{ "", "{\"chronicle\":1,\"ba" }) |begun| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        try ws.write(try ws.segment(1), begun);

        const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read });
        defer reader.deinit(io);
        try expect.equal(Seq.fromRaw(0), try reader.lastSeq(io));

        const writer = try Journal.open(testing.allocator, io, ws.path, .{});
        defer writer.deinit(io);
        _ = try writer.append(io, .fromRaw(1), created(1, "first"), .{});
        try reader.refresh(io);
        try expect.equal(Seq.fromRaw(1), try reader.lastSeq(io));
    }
}

test "a torn line in a sealed segment is refused when something reads it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // Only the newest segment can end mid-record: an older one was made
    // durable before the next was created. A hole in one is damage.
    var torn: Handwritten = try .init(1, 3);
    defer torn.deinit();
    try torn.record(1, 1, 1,
        \\{"removed":{"id":1}}
    );
    try torn.record(2, 1, 1,
        \\{"removed":{"id":1}}
    );
    try torn.raw("{\"seq\":3,\"at\":1,\"v\":1,\"p\":1,\"ev\":{\"remo");
    try ws.write(try ws.segment(1), torn.written());

    var newest: Handwritten = try .init(4, torn.link);
    defer newest.deinit();
    try newest.record(4, 1, 1,
        \\{"removed":{"id":1}}
    );
    try ws.write(try ws.segment(4), newest.written());
    try expect.failure(
        error.TruncatedRecord,
        Journal.open(testing.allocator, io, ws.path, .{}),
    );
}

test "a corrupt or discontinuous line is refused" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const removed =
        \\{"removed":{"id":1}}
    ;
    // Lines that are not records, behind a header that says they should be.
    const raw = [_]struct { bytes: []const u8, want: anyerror }{
        .{ .bytes = "not json\n", .want = error.CorruptRecord },
        .{ .bytes = "{\"seq\":1,\"at\":1,\"v\":1}\n", .want = error.CorruptRecord },
    };
    for (raw) |case| {
        try ws.writeRaw(1, case.bytes);
        try expect.failure(case.want, Journal.open(testing.allocator, io, ws.path, .{}));
    }

    // Every member but the back-link, and the checksum it should carry --
    // so the checksum is not what is wrong with it.
    var unlinked: Handwritten = try .init(1, 1);
    defer unlinked.deinit();
    try unlinked.checked(
        \\{"seq":1,"at":1,"v":1,"ev":{"removed":{"id":1}}
    );
    try ws.write(try ws.segment(1), unlinked.written());
    try expect.failure(error.CorruptRecord, Journal.open(testing.allocator, io, ws.path, .{}));

    // Records that are records, in an order that cannot be.
    try ws.writeRecords(2, 1, &.{
        .{ .seq = 2, .ev = removed },
        .{ .seq = 4, .ev = removed },
    });
    try ws.root.deleteFile(io, try ws.segment(1));
    try expect.failure(error.DiscontinuousSeq, Journal.open(testing.allocator, io, ws.path, .{}));

    // A segment whose records disagree with the name it is under: a cursor
    // into it would point at a record that is not there.
    try ws.root.deleteFile(io, try ws.segment(2));
    try ws.writeRecords(1, 1, &.{.{ .seq = 9, .ev = removed }});
    try expect.failure(error.DiscontinuousSeq, Journal.open(testing.allocator, io, ws.path, .{}));
}

test "a gap between two segments is refused" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const removed =
        \\{"removed":{"id":1}}
    ;
    try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev = removed }});
    try ws.writeRecords(7, 1, &.{.{ .seq = 7, .ev = removed }});
    try expect.failure(error.DiscontinuousSeq, Journal.open(testing.allocator, io, ws.path, .{}));
}

test "a write that does not reach the disk publishes nothing and latches" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .write_buffer_size = Bytes.fromRaw(0) });
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), created(1, "durable"), .{});

    // Refuse an unbuffered write before any bytes reach disk. No staged
    // bytes remain for the reopen to flush after the seam is restored.
    try fio.setPlan(&.{writes_fail});
    try expect.failure(error.WriteFailed, journal.append(io, .fromRaw(2), created(2, "lost"), .{}));
    try testing.expect((try journal.status(io)).persistence_failed);
    try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));
    const copied_tail_10 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_10.deinit();
    try expect.equal(@as(usize, 1), copied_tail_10.records().len);
    try expect.failure(error.PersistenceFailed, journal.append(io, .fromRaw(3), created(3, "also refused"), .{}));
    try expect.failure(error.PersistenceFailed, journal.compact(io, Seq.fromRaw(0)));

    // Reconciliation reopens the authoritative bytes, clears the latch and
    // tells the caller whether the attempted sequence actually survived.
    try fio.setPlan(&.{});
    try expect.equal(Seq.fromRaw(1), try journal.reconcile(io));
    try testing.expect(!(try journal.status(io)).persistence_failed);
    try expect.equal(Seq.fromRaw(2), (try journal.append(io, .fromRaw(2), created(2, "retried"), .{})).seq);
}

/// Refuse the first `call` on the file named `name`.
fn refuses(call: shakedown.IoCall, name: []const u8) shakedown.IoPlan.Entry {
    return .{ .at = .{ .nth = .{ .call = call, .n = 1, .path = .{ .suffix = name } } }, .fault = .{ .fail = error.AccessDenied } };
}

/// A journal whose files were left part-way through a change refuses
/// everything that would go by its view of them.
fn expectLatched(io: std.Io, ws: *Workspace, journal: *Journal) !void {
    try testing.expect((try journal.status(io)).persistence_failed);
    try expect.failure(error.PersistenceFailed, journal.append(io, .fromRaw(90), created(90, "refused"), .{}));
    try expect.failure(error.PersistenceFailed, journal.appendAll(io, &.{.{ .at = .fromRaw(90), .event = created(90, "refused") }}, .{}));
    try expect.failure(error.PersistenceFailed, journal.compact(io, Seq.fromRaw(1)));
    try expect.failure(error.PersistenceFailed, journal.truncateAfter(io, Seq.fromRaw(1)));
    try expect.failure(error.WriteFailed, journal.dropSegmentsBefore(io, Seq.fromRaw(8)));
    try expect.failure(error.WriteFailed, journal.snapshot(io, "state"));
    try expect.failure(error.WriteFailed, journal.backup(io, try ws.beside("copy")));
    try expect.failure(error.WriteFailed, journal.finish(io));
}

/// Two records of which, with `preallocate_bytes` at 1000, both fit in the space
/// reserved and a third does not.
const reserving: Journal.Options = .{ .preallocate_bytes = Bytes.fromRaw(1000) };
const fills: [300]u8 = @splat('n');

/// Append a batch whose third record finds the disk full as space is reserved
/// for it, the two before it still in the write buffer.
fn appendPartOfABatch(io: Io, fio: *shakedown.FaultIo, journal: *Journal) !void {
    _ = try journal.append(io, .fromRaw(1), created(1, "before"), .{});
    const segment: []const u8 = &chronicle.segmentName(Seq.fromRaw(1));
    try fio.setPlan(&.{.{
        .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1, .path = .{ .suffix = segment } } },
        .fault = .{ .fail = error.NoSpaceLeft },
    }});
    var batch: [3]Journal.Entry = undefined;
    for (&batch, 2..) |*entry, id| entry.* = .{ .at = .fromRaw(@intCast(id)), .event = created(@intCast(id), &fills) };
    try expect.failure(error.NoSpaceLeft, journal.appendAll(io, &batch, .{ .commit = .atomic }));
    try testing.expect((try journal.status(io)).persistence_failed);
    // The two that fit are in the buffer, and counted.
    try expect.equal(Seq.fromRaw(3), quiescent(journal).log.lastSeq());
    try fio.setPlan(&.{});
}

test "a journal closed after part of an atomic batch was staged opens with none of it" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    for ([_]chronicle.Sync{ .always, .on_segment }) |sync| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        var options = reserving;
        options.sync = sync;
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            try appendPartOfABatch(io, fio, journal);
        }
        try testing.expect(!try sealedSynced(&ws, 1));
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));
            try expect.equal(Seq.fromRaw(2), (try journal.append(io, .fromRaw(2), created(2, "after"), .{})).seq);
        }
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .verify = .full });
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
    }
}

test "a close whose flush fails syncs nothing" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const hooked = try Seam.create(testing.allocator, fio.io(), .{});
    defer hooked.destroy();
    const io = hooked.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, reserving);
    var open = true;
    defer if (open) journal.deinit(io);
    try appendPartOfABatch(io, fio, journal);

    // The disk is full still, for the two records in the buffer.
    try fio.setPlan(&.{writes_fail});
    const before = hooked.syncs();
    open = false;
    journal.deinit(io);
    try expect.equal(before, hooked.syncs());
    try fio.setPlan(&.{});

    const again = try Journal.open(testing.allocator, io, ws.path, .{});
    defer again.deinit(io);
    try expect.equal(Seq.fromRaw(1), try again.lastSeq(io));
}

test "a refused batch that any one write fails is not there after a close" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    // Longer than the write buffer, so its bytes are in the file when the
    // entry after it is refused, and are zeroed back into the reserve.
    const cap = 256;
    const sized: [cap / 2]u8 = @splat('s');
    const long: [cap]u8 = @splat('n');
    const batch = [_]Journal.Entry{
        .{ .at = .fromRaw(2), .event = created(2, &sized) },
        .{ .at = .fromRaw(3), .event = created(3, &long) },
    };
    const options: Journal.Options = .{
        .max_record_bytes = Bytes.fromRaw(cap),
        .write_buffer_size = Bytes.fromRaw(8),
        .preallocate_bytes = Bytes.fromRaw(1 << 14),
    };
    var zeros_failed = false;
    var n: u32 = 1;
    while (true) : (n += 1) {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        var latched = false;
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            _ = try journal.append(io, .fromRaw(1), created(1, "before"), .{});
            const segment: []const u8 = &chronicle.segmentName(Seq.fromRaw(1));
            try fio.setPlan(&.{.{
                .at = .{ .nth = .{ .call = .fileWritePositional, .n = n, .path = .{ .suffix = segment } } },
                .fault = .{ .fail = error.InputOutput },
            }});
            const outcome: anyerror = if (journal.appendAll(io, &batch, .{ .commit = .atomic })) |_| return error.TestExpectedError else |err| err;
            latched = (try journal.status(io)).persistence_failed;
            // Refused for its length, and latched by what taking it back met.
            if (outcome == error.RecordTooLarge and latched) zeros_failed = true;
            try fio.setPlan(&.{});
        }
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));
            try expect.equal(Seq.fromRaw(2), (try journal.append(io, .fromRaw(2), created(2, "after"), .{})).seq);
        }
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .verify = .full });
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
        // Past the last write there is.
        if (!latched) break;
    }
    try testing.expect(zeros_failed);
}

test "a batch taken back by a sync that fails has the records before it written again" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    const cap = 256;
    const sized: [cap / 2]u8 = @splat('s');
    const long: [cap]u8 = @splat('n');
    const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, .{
        .max_record_bytes = Bytes.fromRaw(cap),
        .write_buffer_size = Bytes.fromRaw(8),
    });
    var open = true;
    defer if (open) journal.deinit(hooked.io());
    _ = try journal.append(hooked.io(), .fromRaw(1), created(1, "synced"), .{});
    // Only in memory, as the sync that takes the batch back finds it.
    _ = try journal.append(hooked.io(), .fromRaw(2), created(2, "deferred"), .{ .durability = .deferred });

    const refused = [_]Journal.Entry{
        .{ .at = .fromRaw(3), .event = created(3, &sized) },
        .{ .at = .fromRaw(4), .event = created(4, &long) },
    };
    // The first entry of a batch is not synced behind: record 1 proved its
    // segment, so the only sync there is is the one that takes it back.
    hooked.setPlan(&.{ seam.fail(.sync_full, 1, seam.io_error), seam.fail(.sync_data, 1, seam.io_error), seam.fail(.sync_plain, 1, seam.io_error) });
    try expect.failure(error.RecordTooLarge, journal.appendAll(hooked.io(), &refused, .{}));
    hooked.setPlan(&.{});
    try testing.expect((try journal.status(hooked.io())).persistence_failed);
    try testing.expect(quiescent(journal).log.sync_failed);

    // Another sync could come back clean over the record that one lost.
    const before = hooked.syncs();
    open = false;
    journal.deinit(hooked.io());
    try expect.equal(before, hooked.syncs());
}

test "a compaction that stops part-way inside a segment latches the journal, and reconcile finishes it" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    const keep_after = 6;
    // The segment before the one the cut falls inside, and that one, which the
    // rewrite replaces.
    for ([_]u64{ 1, 5 }) |stops| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
            defer journal.deinit(io);
            for (1..13) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

            const stuck: []const u8 = &chronicle.segmentName(Seq.fromRaw(stops));
            try fio.setPlan(&.{refuses(.dirDeleteFile, stuck)});
            try expect.failure(error.AccessDenied, journal.compact(io, Seq.fromRaw(keep_after)));
            try fio.setPlan(&.{});
            try expectLatched(io, &ws, journal);

            // The new segment is in place, so the open's repair is the rest.
            try expect.equal(Seq.fromRaw(12), try journal.reconcile(io));
            try testing.expect(!(try journal.status(io)).persistence_failed);
            try expect.equal(Seq.fromRaw(keep_after + 1), try journal.oldestSeq(io));
            try testing.expect(!ws.exists(try ws.segment(1)) and !ws.exists(try ws.segment(5)));
            try expect.equal(Seq.fromRaw(13), (try journal.append(io, .fromRaw(13), created(13, "after"), .{})).seq);
            try journal.finish(io);
        }
        const reopened = try Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail, .verify = .full });
        defer reopened.deinit(io);
        try expect.equal(Records.fromRaw(13 - keep_after), try reopened.verify(io));
    }
}

/// The journal holds the records `first` through `last`, each once and in order.
fn expectHolds(io: std.Io, journal: *Journal, first: u64, last: u64) !void {
    try expect.equal(Seq.fromRaw(first), try journal.oldestSeq(io));
    try expect.equal(Seq.fromRaw(last), try journal.lastSeq(io));
    try expect.equal(Records.fromRaw(last + 1 - first), try journal.verify(io));
    const walk = try journal.replay(io, Seq.fromRaw(0));
    defer walk.deinit(io);
    for (first..last + 1) |seq| try expect.equal(Seq.fromRaw(seq), ((try walk.next(io)) orelse return error.TestExpectedRecord).seq);
    try testing.expect((try walk.next(io)) == null);
}

test "a compaction that keeps nothing and stops part-way leaves the newest records in one run, and the next one finishes it" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var options = small(4, 1024);
    options.on_truncated = .fail;
    options.verify = .full;
    // Each unlink in turn: the segments go oldest first, so what is left when
    // one cannot go starts with it.
    for ([_]u64{ 1, 5, 9 }) |stops| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            for (1..13) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

            const stuck: []const u8 = &chronicle.segmentName(Seq.fromRaw(stops));
            try fio.setPlan(&.{refuses(.dirDeleteFile, stuck)});
            try expect.failure(error.AccessDenied, journal.compact(io, Seq.fromRaw(12)));
            try fio.setPlan(&.{});
            try expectLatched(io, &ws, journal);

            try expect.equal(Seq.fromRaw(12), try journal.reconcile(io));
            try testing.expect(!(try journal.status(io)).persistence_failed);
            try expectHolds(io, journal, stops, 12);
        }
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            try expectHolds(io, journal, stops, 12);
            try expect.equal(Seq.fromRaw(13), (try journal.append(io, .fromRaw(13), created(13, "between"), .{})).seq);
        }
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            try expectHolds(io, journal, stops, 13);
            try journal.compact(io, Seq.fromRaw(12));
            try expectHolds(io, journal, 13, 13);
        }
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        try expectHolds(io, journal, 13, 13);
    }
}

test "a truncation that stops part-way latches the journal, and is done by asking again" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer journal.deinit(io);
    for (1..13) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    const second: []const u8 = &chronicle.segmentName(Seq.fromRaw(5));
    try fio.setPlan(&.{refuses(.dirDeleteFile, second)});
    try expect.failure(error.AccessDenied, journal.truncateAfter(io, Seq.fromRaw(2)));
    try fio.setPlan(&.{});
    try expectLatched(io, &ws, journal);
    try testing.expect(ws.exists(try ws.segment(1)));
    try testing.expect(ws.exists(try ws.segment(5)));

    // The newest segment had gone, and the one before it had not.
    try expect.equal(Seq.fromRaw(8), try journal.reconcile(io));
    try journal.truncateAfter(io, Seq.fromRaw(2));
    try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(3), created(3, "after"), .{})).seq);
    try expect.equal(Records.fromRaw(3), try journal.verify(io));
}

test "a writer whose refresh fails is latched until it has read its files" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer journal.deinit(io);
    for (1..7) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    const active: []const u8 = &chronicle.segmentName(Seq.fromRaw(5));
    try fio.setPlan(&.{refuses(.dirCreateFile, active)});
    try expect.failure(error.AccessDenied, journal.refresh(io));
    try fio.setPlan(&.{});
    try expectLatched(io, &ws, journal);

    try expect.equal(Seq.fromRaw(6), try journal.reconcile(io));
    try expect.equal(Seq.fromRaw(7), (try journal.append(io, .fromRaw(7), created(7, "after"), .{})).seq);
    try expect.equal(Records.fromRaw(7), try journal.verify(io));
}

test "a refresh that fails part-way passes over no record: the next read finds every one the journal knew" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    const middle: []const u8 = &chronicle.segmentName(Seq.fromRaw(5));
    for ([_]enum { reader, writer }{ .reader, .writer }) |who| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const writer = try Journal.open(testing.allocator, io, ws.path, small(4, 1));
        defer writer.deinit(io);
        for (1..7) |i| _ = try writer.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        var reading = small(4, 1);
        reading.access = .read;
        const reader = try Journal.open(testing.allocator, io, ws.path, reading);
        defer reader.deinit(io);
        // Segment 5, the newest the reader knows, is sealed and two follow it.
        for (7..14) |i| _ = try writer.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

        const journal = if (who == .reader) reader else writer;
        try fio.setPlan(&.{refuses(.dirOpenFile, middle)});
        try expect.failure(error.AccessDenied, journal.refresh(io));
        try fio.setPlan(&.{});

        // The reader knows no segment past the one it had, and reads that to its end.
        const last: u64 = if (who == .reader) 8 else 13;
        for (4..7) |cursor| {
            const walk = try journal.replay(io, Seq.fromRaw(cursor));
            defer walk.deinit(io);
            for (cursor + 1..last + 1) |seq| {
                const record = (try walk.next(io)) orelse return error.TestExpectedRecord;
                try expect.equal(Seq.fromRaw(seq), record.seq);
            }
            try testing.expect(try walk.next(io) == null);
        }

        if (who == .reader) try journal.refresh(io) else _ = try journal.reconcile(io);
        try expectHolds(io, journal, 1, 13);
    }
}

test "a truncation whose segments cannot be read back leaves the journal reading what is left" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1));
    defer journal.deinit(io);
    for (1..13) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    // The cut is made, and the segment the cut fell inside is opened for it
    // first, then to be appended to.
    const cut: []const u8 = &chronicle.segmentName(Seq.fromRaw(5));
    try fio.setPlan(&.{.{
        .at = .{ .nth = .{ .call = .dirCreateFile, .n = 2, .path = .{ .suffix = cut } } },
        .fault = .{ .fail = error.AccessDenied },
    }});
    try expect.failure(error.AccessDenied, journal.truncateAfter(io, Seq.fromRaw(6)));
    try fio.setPlan(&.{});
    try expectLatched(io, &ws, journal);

    const walk = try journal.replay(io, Seq.fromRaw(3));
    defer walk.deinit(io);
    for (4..7) |seq| {
        const record = (try walk.next(io)) orelse return error.TestExpectedRecord;
        try expect.equal(Seq.fromRaw(seq), record.seq);
    }
    try testing.expect(try walk.next(io) == null);

    try expect.equal(Seq.fromRaw(6), try journal.reconcile(io));
    try expectHolds(io, journal, 1, 6);
}

test "a segment dropped whose unlink was not synced is out of the log, and the next drop syncs it first" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, small(4, 1024));
    defer journal.deinit(hooked.io());
    for (1..13) |i| _ = try journal.append(hooked.io(), .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    // The newest segment's name is made durable before anything goes: where
    // that sync fails nothing has gone, and every record is there to read.
    const name_failed = [_]seam.Plan.Entry{seam.fail(.sync_dir, 1, seam.io_error)};
    hooked.setPlan(&name_failed);
    try expect.failure(error.InputOutput, journal.dropSegmentsBefore(hooked.io(), Seq.fromRaw(8)));
    hooked.setPlan(&.{});
    try testing.expect(ws.exists(try ws.segment(1)));
    try expect.equal(Seq.fromRaw(1), try journal.oldestSeq(hooked.io()));
    try expect.equal(Records.fromRaw(12), try journal.verify(hooked.io()));

    // The sync after the first unlink fails.
    const unlink_failed = [_]seam.Plan.Entry{seam.fail(.sync_dir, 2, seam.io_error)};
    hooked.setPlan(&unlink_failed);
    try expect.failure(error.InputOutput, journal.dropSegmentsBefore(hooked.io(), Seq.fromRaw(8)));
    hooked.setPlan(&.{});

    // The one that went is not read for, and the one after it is still here.
    try expect.equal(Seq.fromRaw(5), try journal.oldestSeq(hooked.io()));
    try expect.equal(Records.fromRaw(8), try journal.verify(hooked.io()));
    try testing.expect(!ws.exists(try ws.segment(1)));
    try testing.expect(ws.exists(try ws.segment(5)));

    const before = hooked.count(.sync_dir);
    try expect.equal(@as(u64, 1), try journal.dropSegmentsBefore(hooked.io(), Seq.fromRaw(8)));
    try expect.equal(before + 2, hooked.count(.sync_dir));
    try expect.equal(Seq.fromRaw(9), try journal.oldestSeq(hooked.io()));
    try expect.equal(Seq.fromRaw(13), (try journal.append(hooked.io(), .fromRaw(13), created(13, "after"), .{})).seq);
}

test "a truncation whose unlink was not synced is synced before the journal goes on" {
    const io = testing.io;
    // The newest segment's name is made durable before anything goes, so the
    // first sync is made with every segment there, and the second is the one
    // after the unlink.
    for ([_]enum { before_the_unlink, after_it }{ .before_the_unlink, .after_it }) |when| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const hooked = try Seam.create(testing.allocator, io, .{});
        defer hooked.destroy();
        const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, small(4, 1024));
        defer journal.deinit(hooked.io());
        for (1..13) |i| _ = try journal.append(hooked.io(), .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

        const failed = [_]seam.Plan.Entry{seam.fail(.sync_dir, if (when == .before_the_unlink) 1 else 2, seam.io_error)};
        hooked.setPlan(&failed);
        try expect.failure(error.InputOutput, journal.truncateAfter(hooked.io(), Seq.fromRaw(8)));
        hooked.setPlan(&.{});
        try testing.expect((try journal.status(hooked.io())).persistence_failed);

        // With nothing gone, every record is there to read.
        try expect.equal(when == .before_the_unlink, ws.exists(try ws.segment(9)));
        const last: u32 = if (when == .before_the_unlink) 12 else 8;

        // A file gone whose going is not durable, brought back by a power
        // cut, would stand beside the records appended after it. The second
        // sync is of the stream index gone that the rotation left beside the
        // segment now the newest, which no index says was closed.
        const before = hooked.count(.sync_dir);
        try expect.equal(Seq.fromRaw(last), try journal.reconcile(hooked.io()));
        if (when == .after_it) try expect.equal(before + 2, hooked.count(.sync_dir));
        try expect.equal(Seq.fromRaw(last + 1), (try journal.append(hooked.io(), .fromRaw(last + 1), created(last + 1, "after"), .{})).seq);
        try expect.equal(Records.fromRaw(last + 1), try journal.verify(hooked.io()));
    }
}

test "nothing is unlinked before the newest segment's name is durable" {
    const io = testing.io;
    const failed = [_]seam.Plan.Entry{seam.fail(.sync_dir, 1, seam.io_error)};
    for ([_]enum { drop, compact }{ .drop, .compact }) |how| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const hooked = try Seam.create(testing.allocator, io, .{});
        defer hooked.destroy();
        var options = small(4, 1024);
        options.sync = .always;
        {
            const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, options);
            defer journal.deinit(hooked.io());
            for (1..5) |i| _ = try journal.append(hooked.io(), .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
            // The rotation has created the segment, and stops before its name
            // is durable, as a process killed there does.
            hooked.setPlan(&failed);
            try expect.failure(error.InputOutput, journal.append(hooked.io(), .fromRaw(5), created(5, "n"), .{}));
            hooked.setPlan(&.{});
        }
        const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, options);
        defer journal.deinit(hooked.io());
        try testing.expect(ws.exists(try ws.segment(5)));
        try expect.equal(Seq.fromRaw(4), try journal.lastSeq(hooked.io()));

        hooked.setPlan(&failed);
        try expect.failure(error.InputOutput, switch (how) {
            .drop => if (journal.dropSegmentsBefore(hooked.io(), Seq.fromRaw(4))) |_| {} else |err| @as(anyerror!void, err),
            .compact => @as(anyerror!void, journal.compact(hooked.io(), Seq.fromRaw(4))),
        });
        hooked.setPlan(&.{});
        try testing.expect(ws.exists(try ws.segment(1)));

        try expect.equal(@as(u64, 1), try journal.dropSegmentsBefore(hooked.io(), Seq.fromRaw(4)));
        try expect.equal(Seq.fromRaw(5), (try journal.append(hooked.io(), .fromRaw(5), created(5, "after"), .{})).seq);
    }
}

test "a truncation removes the indexes of the segment before it cuts it, or cuts nothing" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    for ([_]enum { remove, cut }{ .remove, .cut }) |stopped| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        for (1..5) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        try journal.finish(io);
        const was = try ws.read(try ws.segment(1));

        const index: []const u8 = &chronicle.indexName(Seq.fromRaw(1));
        const segment: []const u8 = &chronicle.segmentName(Seq.fromRaw(1));
        try fio.setPlan(&.{switch (stopped) {
            .remove => refuses(.dirDeleteFile, index),
            .cut => refuses(.fileSetLength, segment),
        }});
        try expect.failure(error.AccessDenied, journal.truncateAfter(io, Seq.fromRaw(2)));
        try fio.setPlan(&.{});
        // Whole beside its index, or whole with none: never cut beside one.
        try testing.expectEqualStrings(was, try ws.read(try ws.segment(1)));
        try expect.equal(stopped == .remove, ws.exists(try ws.index(1)));

        try expect.equal(Seq.fromRaw(4), try journal.reconcile(io));
        try journal.truncateAfter(io, Seq.fromRaw(2));
        try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(3), created(3, "after"), .{})).seq);
    }
}

test "a segment is named once nothing an earlier one of its name left is beside it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    var options = small(4, 1024);
    options.sync = .always;
    const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, options);
    defer journal.deinit(hooked.io());
    for (1..5) |i| _ = try journal.append(hooked.io(), .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    // As a removal stopped after the segment's own file leaves it.
    try ws.write(try ws.index(5), try ws.read(try ws.index(1)));
    const failed = [_]seam.Plan.Entry{seam.fail(.sync_dir, 1, seam.io_error)};
    hooked.setPlan(&failed);
    try expect.failure(error.InputOutput, journal.append(hooked.io(), .fromRaw(5), created(5, "n"), .{}));
    hooked.setPlan(&.{});
    try testing.expect(!ws.exists(try ws.segment(5)));
    try testing.expect(!ws.exists(try ws.index(5)));

    try expect.equal(Seq.fromRaw(4), try journal.reconcile(hooked.io()));
    try expect.equal(Seq.fromRaw(5), (try journal.append(hooked.io(), .fromRaw(5), created(5, "after"), .{})).seq);
}

test "reconcile hands a sink the record that survived a failed write" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    var fold: Sequenced = .{};
    try journal.subscribe(io, &.{&fold.sink}, chronicle.beginning);
    _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});

    // The record reaches the file and the answer saying so is lost.
    try fio.setPlan(&.{.{
        .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } },
        .fault = .{ .fail_after = error.InputOutput },
    }});
    try expect.failure(error.WriteFailed, journal.append(io, .fromRaw(2), created(2, "two"), .{}));
    try fio.setPlan(&.{});
    try expect.equal(@as(u64, 1), fold.last);

    try expect.equal(Seq.fromRaw(2), try journal.reconcile(io));
    try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(3), created(3, "three"), .{})).seq);
    // The fold saw exactly the records the log holds.
    try testing.expect(fold.ok);
    try expect.equal(@as(u64, 3), fold.seen);
    try expect.equal(Records.fromRaw(3), try journal.verify(io));
}

test "a reconcile that runs out of memory is made again, and each sink has every record once" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var reached_end = false;
    for (0..200) |offset| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        // No tail: what a sink missed is read from the disk.
        const journal = try Journal.open(failing.allocator(), io, ws.path, .{ .sync = .never, .tail_records = .fromRaw(0) });
        defer journal.deinit(io);
        var fold: Sequenced = .{};
        try journal.subscribe(io, &.{&fold.sink}, chronicle.beginning);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});

        // The record reaches the file and the answer saying so is lost.
        try fio.setPlan(&.{.{
            .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } },
            .fault = .{ .fail_after = error.InputOutput },
        }});
        try expect.failure(error.WriteFailed, journal.append(io, .fromRaw(2), created(2, "two"), .{}));
        try fio.setPlan(&.{});

        failing.fail_index = failing.alloc_index + offset;
        if (journal.reconcile(io)) |_| {
            reached_end = true;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            failing.fail_index = std.math.maxInt(usize);
            // Appends stay refused until the sinks have what was found.
            try expect.failure(error.PersistenceFailed, journal.append(io, .fromRaw(3), created(3, "three"), .{}));
            try expect.equal(Seq.fromRaw(2), try journal.reconcile(io));
        }
        failing.fail_index = std.math.maxInt(usize);
        try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(3), created(3, "three"), .{})).seq);
        try testing.expect(fold.ok);
        try expect.equal(@as(u64, 3), fold.seen);
        if (reached_end) break;
    }
    try testing.expect(reached_end);
}

test "a sink a reader subscribes is handed the records the reader knows, and refresh hands on the rest" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const writer = try Journal.open(testing.allocator, io, ws.path, small(100, 1));
    defer writer.deinit(io);
    try fill(io, writer, 1, 3, "before");
    var options = small(100, 1);
    options.access = .read;
    const reader = try Journal.open(testing.allocator, io, ws.path, options);
    defer reader.deinit(io);

    // In the segment the reader has open, and past the newest it knows.
    try fill(io, writer, 4, 6, "after");
    var fold: Sequenced = .{};
    try reader.subscribe(io, &.{&fold.sink}, chronicle.beginning);
    try expect.equal(@as(u64, 3), fold.last);
    try reader.refresh(io);
    try testing.expect(fold.ok);
    try expect.equal(@as(u64, 6), fold.seen);
}

test "refresh wakes a waiter and hands a read journal's sinks what arrived" {
    try followsWriter(.refresh);
}

test "a reader's backup wakes a waiter and hands its sinks what arrived" {
    try followsWriter(.backup);
}

/// A reader's waiter woken and its sinks handed what a writer appended, by
/// the call that reads the files again.
fn followsWriter(comptime by: enum { refresh, backup }) !void {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const writer = try Journal.open(testing.allocator, io, ws.path, .{});
    defer writer.deinit(io);
    const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read });
    defer reader.deinit(io);
    var fold: Sequenced = .{};
    try reader.subscribe(io, &.{&fold.sink}, chronicle.beginning);

    var returned: aegis.Atomic(Flag) = .init(.down);
    const wait = struct {
        fn run(inner: Io, j: *Journal, done: *aegis.Atomic(Flag)) Journal.WaitError!Seq {
            defer done.store(.up, .release);
            return j.waitPast(inner, Seq.fromRaw(0), .none);
        }
    }.run;
    var future = try io.concurrent(wait, .{ io, reader, &returned });
    defer _ = future.cancel(io) catch |err| {
        // Cancellation joins the task; its error is expected during cleanup or was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    try untilParked(io, fio, 1);

    _ = try writer.append(io, .fromRaw(1), created(1, "from the writer"), .{});
    switch (by) {
        .refresh => try reader.refresh(io),
        .backup => _ = try reader.backup(io, try ws.beside("copy")),
    }
    // Bounded: a waiter not woken would sleep until a nudge.
    var waited: usize = 0;
    while (returned.load(.acquire) != .up and waited < 5000) : (waited += 1) {
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(returned.load(.acquire) == .up);
    try expect.equal(Seq.fromRaw(1), try future.await(io));
    try testing.expect(fold.ok);
    try expect.equal(@as(u64, 1), fold.last);
}

/// Every file write fails before any byte reaches the disk, through the same
/// seam every real file write uses.
const writes_fail: shakedown.IoPlan.Entry = .{
    .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } },
    .fault = .{ .fail = error.InputOutput },
    .times = 0,
};

/// The writes of a journal's life, each one a cancel point that fires: on a
/// task of its own, since a task is what has a cancel protection to block.
fn writeThroughCancels(io: Io, journal: *Journal, fold: *Registry) !void {
    try expect.equal(Seq.fromRaw(1), (try journal.append(io, .fromRaw(1), created(1, "one"), .{})).seq);
    try expect.equal(Seq.fromRaw(3), (try journal.appendAll(io, &.{
        .{ .at = .fromRaw(2), .event = created(2, "two") },
        .{ .at = .fromRaw(3), .event = created(3, "three") },
    }, .{})).seq);
    try testing.expect(!(try journal.status(io)).persistence_failed);
    try expect.equal(@as(u32, 3), fold.totals.events);
    try journal.snapshot(io, "state");
    try journal.truncateAfter(io, Seq.fromRaw(2));
    try journal.compact(io, Seq.fromRaw(1));
    try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(3), created(3, "again"), .{})).seq);
    try expect.equal(Seq.fromRaw(4), (try journal.append(io, .fromRaw(4), created(4, "deferred"), .{ .durability = .deferred })).seq);
    // and nothing swallowed the cancel: a write outside the journal's is
    // still where it lands
    try expect.failure(error.Canceled, io.vtable.fileWritePositional(io.userdata, quiescent(journal).log.active.?.file.borrow().*, "", &.{""}, 1, 0));
}

test "a cancel that lands on a write is not a failed write" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        var fold: Registry = .{};
        try journal.subscribe(io, &.{&fold.sink}, chronicle.beginning);

        // Every write from here is where a cancel would land. Each record
        // still goes down whole, the journal is not latched, and the sink
        // sees each once: a write that has begun runs to its end.
        try fio.setPlan(&.{.{
            .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } },
            .fault = .cancel,
            .times = 0,
        }});
        var task = try io.concurrent(writeThroughCancels, .{ io, journal, &fold });
        try task.await(io);
        try fio.setPlan(&.{});
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, .{ .verify = .full });
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(4), try reopened.lastSeq(io));
}

//========================================================================
// Schema versions.
//========================================================================

test "a deferred record is published at once and made durable with the next flush" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    var fold: Registry = .{};
    try journal.subscribe(io, &.{&fold.sink}, chronicle.beginning);

    const syncs = quiescent(journal).log.record_syncs;
    try expect.equal(Seq.fromRaw(1), (try journal.append(io, .fromRaw(1), created(1, "one"), .{ .durability = .deferred })).seq);
    try expect.equal(Seq.fromRaw(2), (try journal.append(io, .fromRaw(2), created(2, "two"), .{ .durability = .deferred })).seq);
    // Published at once: the fold has both, and a reader of the files
    // beside the writer finds them there.
    try expect.equal(@as(u32, 2), fold.totals.events);
    try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
    {
        const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read });
        defer reader.deinit(io);
        try expect.equal(Seq.fromRaw(2), try reader.lastSeq(io));
    }
    // Nothing was made durable for them, and the next record that asks
    // for it makes all three durable with one flush.
    try expect.equal(syncs, quiescent(journal).log.record_syncs);
    try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(3), created(3, "three"), .{})).seq);
    try expect.equal(syncs + 1, quiescent(journal).log.record_syncs);
    try expect.equal(@as(u32, 3), fold.totals.events);
}

test "every fsync policy writes a log that opens with the same records" {
    const io = testing.io;
    // When the bytes reach the platter is not something a test on a running
    // kernel can watch. What this checks is the other half of the promise:
    // that the code path each policy takes -- the seal at a rotation, the one
    // at a close, and neither -- still leaves a whole log behind it.
    for ([_]chronicle.Sync{ .always, .on_segment, .never }) |policy| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, .{
                .sync = policy,
                .max_segment_records = Records.fromRaw(3),
            });
            defer journal.deinit(io);
            for (1..8) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        }
        const reopened = try Journal.open(testing.allocator, io, ws.path, .{ .verify = .full });
        defer reopened.deinit(io);
        try expect.equal(Seq.fromRaw(7), try reopened.lastSeq(io));
        try expect.equal(@as(usize, 3), (try reopened.segmentCount(io)));
    }
}

test "the durable write is the one this platform needs" {
    // A durable write reaches everything, timestamps included, on every
    // platform: `F_FULLFSYNC` on Darwin, where `fsync` returns with the bytes
    // still in the drive's cache, `fsync` on Linux and the full flush on
    // Windows. This is the assertion behind README.md's durability rules: if
    // the platform row changes, this fails rather than the document going
    // quietly out of date.
    try expect.equal(chronicle.Flush.full, chronicle.flush);
    // And it is airlock's answer, not one restated here.
    try expect.equal(airlock.Reached.expected(.full), chronicle.flush);

    // What a record got is what the filesystem answered: the call asked for
    // where it takes it, which the one under the suite does.
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    try expect.equal(@as(?chronicle.Flush, null), (try journal.status(io)).flushed);
    _ = try journal.append(io, .fromRaw(1), created(1, "n"), .{});
    try expect.equal(@as(?chronicle.Flush, chronicle.flush), (try journal.status(io)).flushed);
}

test "a sync that fails on an append latches the journal, and nothing is synced past it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, .{});
    defer journal.deinit(hooked.io());
    _ = try journal.append(hooked.io(), .fromRaw(1), created(1, "durable"), .{});

    // The disk loses the next record's sync, whichever call the platform makes for it: a
    // full or data sync, or the BSDs' plain fsync.
    const failed = [_]seam.Plan.Entry{ seam.fail(.sync_full, 1, seam.io_error), seam.fail(.sync_data, 1, seam.io_error), seam.fail(.sync_plain, 1, seam.io_error) };
    hooked.setPlan(&failed);
    const before = hooked.syncs();
    try expect.failure(error.InputOutput, journal.append(hooked.io(), .fromRaw(2), created(2, "lost"), .{}));
    try testing.expect((try journal.status(hooked.io())).persistence_failed);
    // A second sync could come back clean over the lost record: there is none.
    try expect.failure(error.PersistenceFailed, journal.append(hooked.io(), .fromRaw(3), created(3, "refused"), .{}));
    try expect.equal(before + 1, hooked.syncs());
}

test "a finish refuses while the journal is latched, and one that fails latches it" {
    const io = testing.io;
    const failed = [_]seam.Plan.Entry{ seam.fail(.sync_full, 1, seam.io_error), seam.fail(.sync_data, 1, seam.io_error), seam.fail(.sync_plain, 1, seam.io_error) };
    for ([_]enum { append, finish }{ .append, .finish }) |first| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const hooked = try Seam.create(testing.allocator, io, .{});
        defer hooked.destroy();
        const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, .{});
        defer journal.deinit(hooked.io());
        const reader = try journal.tailer(hooked.io(), "reports");
        defer reader.deinit();
        _ = try journal.append(hooked.io(), .fromRaw(1), created(1, "deferred"), .{ .durability = .deferred });

        hooked.setPlan(&failed);
        switch (first) {
            .append => try expect.failure(error.InputOutput, journal.append(hooked.io(), .fromRaw(2), created(2, "lost"), .{})),
            .finish => try expect.failure(error.InputOutput, journal.finish(hooked.io())),
        }
        hooked.setPlan(&.{});
        try testing.expect((try journal.status(hooked.io())).persistence_failed);

        // Another sync would come back clean, and nobody is to be told so.
        const before = hooked.syncs();
        try expect.failure(error.WriteFailed, journal.finish(hooked.io()));
        try expect.failure(error.PersistenceFailed, journal.append(hooked.io(), .fromRaw(3), created(3, "refused"), .{}));
        try expect.failure(error.Poisoned, reader.commit(hooked.io(), .fromRaw(1)));
        try expect.equal(before, hooked.syncs());

        const last: u64 = if (first == .append) 2 else 1;
        try expect.equal(Seq.fromRaw(last), try journal.reconcile(hooked.io()));
        try journal.finish(hooked.io());
        try reader.commit(hooked.io(), .fromRaw(1));
        try expect.equal(Seq.fromRaw(last + 1), (try journal.append(hooked.io(), .fromRaw(3), created(3, "after"), .{})).seq);
    }
}

test "a finish refuses while the journal is latched by a write that failed, and syncs nothing" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const hooked = try Seam.create(testing.allocator, fio.io(), .{});
    defer hooked.destroy();
    const io = hooked.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), created(1, "before"), .{});
    try fio.setPlan(&.{writes_fail});
    const refused = journal.append(io, .fromRaw(2), created(2, "refused"), .{});
    try fio.setPlan(&.{});
    try expect.failure(error.WriteFailed, refused);
    try testing.expect((try journal.status(io)).persistence_failed);

    // The record refused is in the buffer still, and would go to the disk.
    const before = hooked.syncs();
    try expect.failure(error.WriteFailed, journal.finish(io));
    try expect.equal(before, hooked.syncs());
    // It goes there now, and the caller is told so.
    try expect.equal(Seq.fromRaw(2), try journal.reconcile(io));
    try journal.finish(io);
}

test "a cursor waits for the records it covers to be durable, and for no others" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, .{});
    defer journal.deinit(hooked.io());
    const reader = try journal.tailer(hooked.io(), "reports");
    defer reader.deinit();
    _ = try journal.append(hooked.io(), .fromRaw(1), created(1, "durable"), .{});

    // Durable already: the syncs are the cursor file's own.
    var before = hooked.syncs();
    try reader.commit(hooked.io(), .fromRaw(1));
    const own = hooked.syncs() - before;

    _ = try journal.append(hooked.io(), .fromRaw(2), created(2, "deferred"), .{ .durability = .deferred });
    before = hooked.syncs();
    try reader.commit(hooked.io(), .fromRaw(1));
    try expect.equal(before + own, hooked.syncs());
    before = hooked.syncs();
    try reader.commit(hooked.io(), .fromRaw(2));
    try expect.equal(before + own + 1, hooked.syncs());
    before = hooked.syncs();
    try reader.commit(hooked.io(), .fromRaw(2));
    try expect.equal(before + own, hooked.syncs());
}

test "reconcile writes the records a failed sync may have lost again before it answers for them" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, fio.io(), .{});
    defer hooked.destroy();
    const io = hooked.io();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    var fold: Sequenced = .{};
    try journal.subscribe(io, &.{&fold.sink}, chronicle.beginning);
    _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});

    const no_sync = [_]seam.Plan.Entry{ seam.fail(.sync_full, 1, seam.io_error), seam.fail(.sync_data, 1, seam.io_error), seam.fail(.sync_plain, 1, seam.io_error) };
    hooked.setPlan(&no_sync);
    try expect.failure(error.InputOutput, journal.append(io, .fromRaw(2), created(2, "two"), .{}));
    hooked.setPlan(&.{});
    const bytes = try ws.read(try ws.segment(1));

    // The segment is written, not only read and synced: a write that fails
    // leaves the journal latched, and nobody told of the record.
    try fio.setPlan(&.{.{
        .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1, .path = .{ .suffix = ".log" } } },
        .fault = .{ .fail = error.InputOutput },
    }});
    try expect.failure(error.WriteFailed, journal.reconcile(io));
    try fio.setPlan(&.{});
    try testing.expect((try journal.status(io)).persistence_failed);
    try expect.equal(@as(u64, 1), fold.last);
    // Nor is it told when the second sync fails.
    hooked.setPlan(&no_sync);
    try expect.failure(error.InputOutput, journal.reconcile(io));
    hooked.setPlan(&.{});
    try expect.equal(@as(u64, 1), fold.last);

    try expect.equal(Seq.fromRaw(2), try journal.reconcile(io));
    try expect.equal(@as(u64, 2), fold.last);
    try testing.expectEqualStrings(bytes, try ws.read(try ws.segment(1)));
    // Durable, and the next record says so.
    _ = try journal.append(io, .fromRaw(3), created(3, "three"), .{});
    var marks: [8]u8 = undefined;
    try testing.expectEqualStrings("...", try unsyncedMarks(try ws.read(try ws.segment(1)), &marks));
}

test "a refresh after a failed sync tells a sink of no record before it is durable" {
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, testing.io, .{});
    defer hooked.destroy();
    const io = hooked.io();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    var fold: Sequenced = .{};
    try journal.subscribe(io, &.{&fold.sink}, chronicle.beginning);
    _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});

    const no_sync = [_]seam.Plan.Entry{ seam.fail(.sync_full, 1, seam.io_error), seam.fail(.sync_data, 1, seam.io_error), seam.fail(.sync_plain, 1, seam.io_error) };
    hooked.setPlan(&no_sync);
    try expect.failure(error.InputOutput, journal.append(io, .fromRaw(2), created(2, "two"), .{}));
    // The refresh syncs the record it found, and is refused that too.
    hooked.setPlan(&no_sync);
    try expect.failure(error.InputOutput, journal.refresh(io));
    hooked.setPlan(&.{});
    try expect.equal(@as(u64, 1), fold.last);
    try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));

    try journal.refresh(io);
    try expect.equal(@as(u64, 2), fold.last);
    // Appends go on once `reconcile` has said so, as after any failed write.
    try expect.failure(error.PersistenceFailed, journal.append(io, .fromRaw(3), created(3, "three"), .{}));
    try expect.equal(Seq.fromRaw(2), try journal.reconcile(io));
    _ = try journal.append(io, .fromRaw(3), created(3, "three"), .{});
    try expect.equal(@as(u64, 3), fold.last);
}

/// A `.never` journal of five records in segments of two, whose cursor asked
/// for their sync and was refused it.
fn failedCursor(hooked: *Seam, ws: *Workspace) !*Journal {
    const io = hooked.io();
    const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
    errdefer journal.deinit(io);
    for (1..6) |seq| _ = try journal.append(io, .fromRaw(@intCast(seq)), created(@intCast(seq), "name"), .{});
    const reader = try journal.tailer(io, "reports");
    defer reader.deinit();
    hooked.setPlan(&.{ seam.fail(.sync_full, 1, seam.io_error), seam.fail(.sync_data, 1, seam.io_error), seam.fail(.sync_plain, 1, seam.io_error) });
    try expect.failure(error.InputOutput, reader.commit(io, .fromRaw(5)));
    hooked.setPlan(&.{});
    return journal;
}

test "reconcile writes every segment a failed sync may have lost again, the sealed ones too" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, fio.io(), .{});
    defer hooked.destroy();
    const io = hooked.io();
    const journal = try failedCursor(hooked, &ws);
    defer journal.deinit(io);

    for ([_][]const u8{ "00000000000000000001.log", "00000000000000000003.log", "00000000000000000005.log" }) |name| {
        try fio.setPlan(&.{.{
            .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1, .path = .{ .suffix = name } } },
            .fault = .{ .fail = error.InputOutput },
        }});
        try expect.failure(error.WriteFailed, journal.reconcile(io));
        try testing.expect((try journal.status(io)).persistence_failed);
    }
    try fio.setPlan(&.{});
    try expect.equal(Seq.fromRaw(5), try journal.reconcile(io));
    const reader = try journal.tailer(io, "reports");
    defer reader.deinit();
    try reader.commit(io, .fromRaw(5));
    try expect.equal(Records.fromRaw(5), try journal.verify(io));
}

test "reconcile writes over no segment that reads back changed" {
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, testing.io, .{});
    defer hooked.destroy();
    const io = hooked.io();
    const journal = try failedCursor(hooked, &ws);
    defer journal.deinit(io);

    const path = try ws.segment(1);
    const whole = try ws.read(path);
    const changed = try testing.allocator.dupe(u8, whole);
    defer testing.allocator.free(changed);
    // The second record's: the first has been checked by then.
    changed[std.mem.findLast(u8, changed, "name\"}").?] = 'N';
    try ws.write(path, changed);
    try expect.failure(error.ChecksumMismatch, journal.reconcile(io));
    try testing.expect((try journal.status(io)).persistence_failed);
    try testing.expectEqualStrings(changed, try ws.read(path));

    try ws.write(path, whole);
    try expect.equal(Seq.fromRaw(5), try journal.reconcile(io));
}

test "a cursor whose records cannot be synced stays where it was, until reconcile" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, .{});
    defer journal.deinit(hooked.io());
    const reader = try journal.tailer(hooked.io(), "reports");
    defer reader.deinit();
    _ = try journal.append(hooked.io(), .fromRaw(1), created(1, "durable"), .{});
    _ = try journal.append(hooked.io(), .fromRaw(2), created(2, "deferred"), .{ .durability = .deferred });

    const failed = [_]seam.Plan.Entry{ seam.fail(.sync_full, 1, seam.io_error), seam.fail(.sync_data, 1, seam.io_error), seam.fail(.sync_plain, 1, seam.io_error) };
    hooked.setPlan(&failed);
    try expect.failure(error.InputOutput, reader.commit(hooked.io(), .fromRaw(2)));
    hooked.setPlan(&.{});
    try expect.equal(Seq.fromRaw(0), try reader.cursor(hooked.io()));
    try testing.expect((try journal.status(hooked.io())).persistence_failed);
    // A second sync could come back clean over a lost record: there is none.
    try expect.failure(error.Poisoned, reader.commit(hooked.io(), .fromRaw(2)));
    try reader.commit(hooked.io(), .fromRaw(1));

    try expect.equal(Seq.fromRaw(2), try journal.reconcile(hooked.io()));
    try reader.commit(hooked.io(), .fromRaw(2));
    try expect.equal(Seq.fromRaw(2), try reader.cursor(hooked.io()));
}

test "a cursor syncs the segments a journal that never syncs has sealed" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, small(2, 1024));
    defer journal.deinit(hooked.io());
    const reader = try journal.tailer(hooked.io(), "reports");
    defer reader.deinit();
    var before = hooked.syncs();
    try reader.commit(hooked.io(), .fromRaw(0));
    const own = hooked.syncs() - before;

    for (1..6) |seq| _ = try journal.append(hooked.io(), .fromRaw(@intCast(seq)), created(@intCast(seq), "n"), .{});
    before = hooked.syncs();
    try reader.commit(hooked.io(), .fromRaw(5));
    // Two sealed segments, their names and the active one.
    try testing.expect(hooked.syncs() - before >= own + 4);
    // And a snapshot of the same records syncs none of them again.
    before = hooked.syncs();
    try journal.snapshot(hooked.io(), "state");
    try expect.equal(before + own, hooked.syncs());

    // Every sealed record durable already, and a segment begun since: its
    // name is synced with it.
    _ = try journal.append(hooked.io(), .fromRaw(6), created(6, "n"), .{});
    try reader.commit(hooked.io(), .fromRaw(6));
    _ = try journal.append(hooked.io(), .fromRaw(7), created(7, "n"), .{});
    before = hooked.syncs();
    try reader.commit(hooked.io(), .fromRaw(7));
    try testing.expect(hooked.syncs() - before >= own + 2);
}

test "a cache's file is renamed into place whole, with no sync" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, .{});
    defer journal.deinit(hooked.io());
    const log = &quiescent(journal).log;
    const before = hooked.syncs();
    try log.writeCache(hooked.io(), "00000000000000000001.kind.cdx", "first");
    try log.writeCache(hooked.io(), "00000000000000000001.kind.cdx", "second, longer");
    try expect.equal(before, hooked.syncs());
    const bytes = try ws.root.readFileAlloc(io, "log/00000000000000000001.kind.cdx", testing.allocator, .limited(64));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("second, longer", bytes);
    // No temporary is left beside it.
    var listing = try ws.root.openDir(io, "log", .{ .iterate = true });
    defer listing.close(io);
    var walk = listing.iterate();
    while (try walk.next(io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, ".chronicle-tmp-"));
}

test "a backup makes every copy durable, a clone too, with the device flushes airlock's batch plan takes" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const copy_path = try ws.beside("copy");
    const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer journal.deinit(io);
    for (1..14) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    try journal.snapshot(io, "state");

    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    _ = try journal.backup(hooked.io(), copy_path);

    var copied: u32 = 0;
    var listing = try ws.root.openDir(io, "copy", .{ .iterate = true });
    defer listing.close(io);
    var walk = listing.iterate();
    while (try walk.next(io)) |_| copied += 1;
    try testing.expect(copied >= 4);

    // Each file is synced once, shared extents or not: a writeout of each where the platform
    // has a cheaper call than a flush (macOS, Windows), a data sync of each on Linux, a plain
    // fsync of each on the BSDs. The device calls are one batch's, as airlock plans them: a
    // barrier and one flush on macOS, a flush before the renames and one after on Windows,
    // none on Linux or the BSDs.
    const os = builtin.target.os.tag;
    const per_file: seam.Call = if (os == .linux) .sync_data else if (os.isDarwin() or os == .windows) .sync_writeout else .sync_plain;
    try testing.expect(hooked.count(per_file) >= copied);
    try expect.equal(airlock.Batch.device_calls.full, hooked.count(.sync_full));
    try expect.equal(airlock.Batch.device_calls.barrier, hooked.count(.sync_barrier));
}

test "writing a file beside the log never writes into another writer's temporary" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);

    // The name a fixed suffix would give every writer of the snapshot, held
    // by someone part-way through writing it.
    try ws.write(try ws.sub(chronicle.snapshot_name ++ ".tmp"), "someone else's");
    try journal.snapshot(io, "state");
    try testing.expectEqualStrings("someone else's", try ws.read(try ws.sub(chronicle.snapshot_name ++ ".tmp")));
    try testing.expect(std.mem.endsWith(u8, try ws.read(try ws.sub(chronicle.snapshot_name)), "\"state\":\"c3RhdGU=\"}"));
    try expect.equal(@as(usize, 0), try ws.temporaries());
}

test "a writer's open removes the temporaries a crash left, and none still being written" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "n"), .{});
    }
    // Left by a writer that crashed before its rename, two hours before the
    // opens below: the clock they read is that far on, since no test can set
    // the time a file last changed.
    const Later = struct {
        by: i96,

        const Layer = shakedown.Layer(@This(), .{ .now = now });

        fn now(u: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            const layer = Layer.of(u);
            const at = layer.base.vtable.now(layer.base.userdata, clock);
            return if (clock == .real) .{ .nanoseconds = at.nanoseconds + layer.state.by } else at;
        }
    };
    var layer: Later.Layer = .init(io, .{ .by = 2 * std.time.ns_per_hour });
    const later = layer.io();
    const stale = temporary_prefix ++ shakedown.corpus.repeat("b", 26);
    try ws.write(try ws.sub(stale), "half a snapshot");
    try ws.write(try ws.sub(temporary_name), "a cursor a reader is writing now");
    {
        // Written now, by that clock.
        const file = try ws.root.openFile(io, try ws.sub(temporary_name), .{ .mode = .write_only });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = Io.Timestamp.now(later, .real) } });
    }

    // A reader removes nothing: it writes nothing at all to the log.
    {
        const reader = try Journal.open(testing.allocator, later, ws.path, .{ .access = .read });
        defer reader.deinit(later);
    }
    try expect.equal(@as(usize, 2), try ws.temporaries());

    const journal = try Journal.open(testing.allocator, later, ws.path, .{});
    defer journal.deinit(later);
    try testing.expect(!ws.exists(try ws.sub(stale)));
    try testing.expect(ws.exists(try ws.sub(temporary_name)));
}

test "a reserved segment is written into rather than extended, and reserves nothing when closed" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const reserve = 64 * 1024;
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{
            .sync = .always,
            .preallocate_bytes = Bytes.fromRaw(reserve),
        });
        defer journal.deinit(io);
        for (1..51) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

        // The file is already longer than its records: the space after them
        // is zeros, and the next append goes into it.
        const held = (try ws.read(try ws.segment(1))).len;
        try testing.expect(held >= reserve);
        try expect.equal(Seq.fromRaw(50), try journal.lastSeq(io));
    }

    // A close cuts the reservation back, so a segment on the disk is its
    // records and nothing else.
    const closed = try ws.read(try ws.segment(1));
    try testing.expect(closed.len < reserve);
    try expect.equal(@as(u8, '\n'), closed[closed.len - 1]);

    const reopened = try Journal.open(testing.allocator, io, ws.path, .{ .preallocate_bytes = Bytes.fromRaw(reserve) });
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(50), try reopened.lastSeq(io));
    try expect.equal(Bytes.fromRaw(0), (try reopened.status(io)).dropped_bytes);
}

test "space a writer reserved and never filled is not a record it did not finish" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // What a crash leaves behind with a reservation outstanding: whole
    // records, then the zeros nothing was written into.
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        for (1..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }
    const records = try ws.read(try ws.segment(1));
    const crashed = try testing.allocator.alloc(u8, records.len + 4096);
    defer testing.allocator.free(crashed);
    @memcpy(crashed[0..records.len], records);
    @memset(crashed[records.len..], 0);
    try ws.write(try ws.segment(1), crashed);

    // Nothing was dropped, nothing was rewritten, and `.fail` -- which
    // refuses a record the writer did not finish -- has nothing to refuse.
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail });
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(3), try journal.lastSeq(io));
        try expect.equal(Bytes.fromRaw(0), (try journal.status(io)).dropped_bytes);
        _ = try journal.append(io, .fromRaw(4), created(4, "into the space"), .{});
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail });
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(4), try reopened.lastSeq(io));
    try expect.equal(Bytes.fromRaw(0), (try reopened.status(io)).dropped_bytes);
}

test "an open refused after a repair it found writes none of it, and an accepted one writes it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // Three segments of two records, and the oldest with the zeros a crash
    // left after its records: a repair a writer's open makes.
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 2));
        defer journal.deinit(io);
        for (1..7) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }
    const records = try ws.read(try ws.segment(1));
    const crashed = try testing.allocator.alloc(u8, records.len + 64);
    defer testing.allocator.free(crashed);
    @memcpy(crashed[0..records.len], records);
    @memset(crashed[records.len..], 0);
    try ws.write(try ws.segment(1), crashed);

    // The middle segment gone: a gap, which every open refuses, found after
    // the zeros. Neither way of opening cuts them.
    const middle = try ws.read(try ws.segment(3));
    try ws.root.deleteFile(io, try ws.segment(3));
    for ([_]chronicle.OnTruncated{ .fail, .drop }) |on_truncated| {
        try expect.failure(error.DiscontinuousSeq, Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = on_truncated, .sync = .never }));
        try testing.expectEqualStrings(crashed, try ws.read(try ws.segment(1)));
    }

    // With the gap closed the open is accepted, and the zeros go.
    try ws.write(try ws.segment(3), middle);
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail, .sync = .never });
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(6), try journal.lastSeq(io));
        try expect.equal(@as(u64, 6), (try journal.verify(io)).raw());
    }
    try testing.expectEqualStrings(records, try ws.read(try ws.segment(1)));
}

test "a reader stops at a live writer's oversized zero reservation" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const writer = try Journal.open(testing.allocator, io, ws.path, .{
        .sync = .never,
        .preallocate_bytes = Bytes.fromRaw(4096),
        .max_record_bytes = Bytes.fromRaw(512),
    });
    defer writer.deinit(io);
    _ = try writer.append(io, .fromRaw(1), created(1, "one"), .{});

    const reader = try Journal.open(testing.allocator, io, ws.path, .{
        .access = .read,
        .max_record_bytes = Bytes.fromRaw(512),
    });
    defer reader.deinit(io);
    const replay = try reader.replay(io, Seq.fromRaw(0));
    defer replay.deinit(io);
    try expect.equal(Seq.fromRaw(1), (try replay.next(io)).?.seq);
    try testing.expect((try replay.next(io)) == null);
}

test "a half-written record before the reserved zeros is dropped, and only it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        for (1..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }
    const records = try ws.read(try ws.segment(1));
    const torn = "{\"seq\":4,\"at\":4,\"v\":1,\"ev\":{\"crea";
    const crashed = try testing.allocator.alloc(u8, records.len + torn.len + 4096);
    defer testing.allocator.free(crashed);
    @memcpy(crashed[0..records.len], records);
    @memcpy(crashed[records.len..][0..torn.len], torn);
    @memset(crashed[records.len + torn.len ..], 0);
    try ws.write(try ws.segment(1), crashed);

    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(3), try journal.lastSeq(io));
    // The count is the bytes somebody wrote, not the zeros nobody did.
    try expect.equal(Bytes.fromRaw(torn.len), (try journal.status(io)).dropped_bytes);
}

test "a record from a newer schema is refused rather than guessed at" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    try ws.writeRecords(1, 1, &.{.{ .seq = 1, .v = 9, .ev =
        \\{"removed":{"id":1}}
    }});
    try expect.failure(
        error.NewerSchema,
        Journal.open(testing.allocator, io, ws.path, .{ .schema_version = 2 }),
    );
}

test "a record from an older schema goes through migrate" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // Version 1 called the member `title`; version 2 calls it `name`.
    try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev =
        \\{"created":{"id":7,"title":"old"}}
    }});

    // The hook reads the old shape as a type, and puts the new name
    // together, both in the record's arena.
    const migrate = struct {
        const V1 = union(enum) { created: struct { id: u32, title: []const u8 } };

        fn f(arena: std.mem.Allocator, from_version: u32, event: chronicle.Raw) Journal.MigrateError!Event {
            if (from_version != 1) return error.Unmigratable;
            const old = strand.json.parseLeaky(V1, arena, event.bytes, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Unmigratable,
            };
            return .{ .created = .{
                .id = old.created.id,
                .name = try arena.print("{s} (v1)", .{old.created.title}),
            } };
        }
    }.f;

    const journal = try Journal.open(testing.allocator, io, ws.path, .{
        .schema_version = 2,
        .migrate = migrate,
    });
    defer journal.deinit(io);

    const copied_tail_11 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_11.deinit();
    const record = copied_tail_11.records()[0];
    try expect.equal(@as(u32, 1), record.version);
    try expect.equal(@as(u32, 7), record.event.created.id);
    try testing.expectEqualStrings("old (v1)", record.event.created.name);

    // What the hook made lives in the record's own arena, so it is still there
    // after the bytes it was read from would have gone, and nothing leaks
    // under the testing allocator when the record goes.
    _ = try journal.append(io, .fromRaw(2), created(8, "new"), .{});
    const copied_tail_12 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_12.deinit();
    try testing.expectEqualStrings("old (v1)", copied_tail_12.records()[0].event.created.name);
}

test "without a migrate hook an older record lands in the unknown arm" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev =
        \\{"retired":{"id":7}}
    }});

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .schema_version = 2 });
    defer journal.deinit(io);

    const copied_tail_13 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_13.deinit();
    const record = copied_tail_13.records()[0];
    try expect.equal(@as(u32, 1), record.version);
    try testing.expect(record.event == .unknown);
    try testing.expectEqualStrings("retired", record.event.unknown.object[0].key);
}

test "an older record kept as its bytes is a slice of its line, and checked" {
    const io = testing.io;
    const Keeping = union(enum) { created: struct { id: u32, name: []const u8 }, unknown: chronicle.Raw };

    // In the `unknown` arm: the event's bytes as they are in the line.
    {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev =
            \\{"retired": {"id":7}}
        }});
        var journal = try chronicle.Journal(Keeping).open(testing.allocator, io, ws.path, .{ .schema_version = 2 });
        defer journal.deinit(io);
        const walk = try journal.replay(io, Seq.fromRaw(0));
        defer walk.deinit(io);
        const record = (try walk.next(io)).?;
        try testing.expectEqualStrings("{\"retired\": {\"id\":7}}", record.event.unknown.bytes);
        const at = @intFromPtr(record.event.unknown.bytes.ptr);
        try testing.expect(at > @intFromPtr(record.bytes.ptr) and at < @intFromPtr(record.bytes.ptr) + record.bytes.len);
    }

    // Through the hook: what it reads borrows from the line too, where it
    // needs no unescaping.
    {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev =
            \\{"created":{"id":7,"title":"old"}}
        }});
        const migrate = struct {
            fn f(arena: std.mem.Allocator, from_version: u32, event: chronicle.Raw) chronicle.Journal(Keeping).MigrateError!Keeping {
                if (from_version != 1) return error.Unmigratable;
                const V1 = union(enum) { created: struct { id: u32, title: []const u8 } };
                const old = strand.json.parseLeaky(V1, arena, event.bytes, .{}) catch return error.Unmigratable;
                return .{ .created = .{ .id = old.created.id, .name = old.created.title } };
            }
        }.f;
        var journal = try chronicle.Journal(Keeping).open(testing.allocator, io, ws.path, .{ .schema_version = 2, .migrate = migrate });
        defer journal.deinit(io);
        const walk = try journal.replay(io, Seq.fromRaw(0));
        defer walk.deinit(io);
        const record = (try walk.next(io)).?;
        try testing.expectEqualStrings("old", record.event.created.name);
        const at = @intFromPtr(record.event.created.name.ptr);
        try testing.expect(at > @intFromPtr(record.bytes.ptr) and at < @intFromPtr(record.bytes.ptr) + record.bytes.len);
    }

    // An older event that is not JSON is a corrupt record, whether a hook
    // or an arm was to take it: the bytes are checked before either sees
    // them.
    {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev =
            \\{"retired":{"id":7}
        }});
        try expect.failure(error.CorruptRecord, chronicle.Journal(Keeping).open(testing.allocator, io, ws.path, .{ .schema_version = 2 }));
    }
}

test "without a migrate hook and without an unknown arm an older record is refused" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev =
        \\{"removed":{"id":1}}
    }});

    const Strict = union(enum) { removed: struct { id: u32 } };
    try expect.failure(
        error.OlderSchema,
        chronicle.Journal(Strict).open(testing.allocator, io, ws.path, .{ .schema_version = 2 }),
    );
}

test "finish reports a failure while finalizing the active segment and leaves the journal to deinit" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{
        .sync = .on_segment,
        .preallocate_bytes = Bytes.fromRaw(4096),
    });
    _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});

    // Leave finish a read-only handle to the still-preallocated segment. Its
    // mandatory trim cannot succeed, and the error must reach the caller,
    // with the journal still whole for `deinit` to release with its lock.
    const active = &quiescent(journal).log.active.?;
    const position = active.writer.pos;
    active.file.deinit(io);
    active.file = .init(try quiescent(journal).log.dir.borrow().openFile(io, &chronicle.segmentName(Seq.fromRaw(1)), .{}));
    active.writer = active.file.borrow().writer(io, quiescent(journal).log.write_buf);
    active.writer.pos = position;
    // Which error names the refusal is the platform's: POSIX says the file
    // cannot be resized, Windows that the handle may not do it.
    if (journal.finish(io)) |_| {
        journal.deinit(io);
        return error.TestExpectedError;
    } else |err| switch (err) {
        error.NonResizable, error.AccessDenied => {},
        else => {
            journal.deinit(io);
            return err;
        },
    }
    try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));
    journal.deinit(io);

    const reopened = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(1), try reopened.lastSeq(io));
}

//========================================================================
// Folds, live and from the disk.
//========================================================================

test "a fold built from the disk equals the fold built live" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    var live: Registry = .{};
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        try journal.subscribe(io, &.{&live.sink}, chronicle.beginning);
        _ = try journal.append(io, .fromRaw(1), created(1, "alpha"), .{});
        _ = try journal.append(io, .fromRaw(2), created(2, "beta"), .{});
        _ = try journal.append(io, .fromRaw(3), .{ .renamed = .{ .id = 1, .name = "gamma" } }, .{});
        _ = try journal.append(io, .fromRaw(4), .{ .removed = .{ .id = 2 } }, .{});
    }

    var replayed: Registry = .{};
    const reopened = try Journal.open(testing.allocator, io, ws.path, .{});
    defer reopened.deinit(io);
    try reopened.subscribe(io, &.{&replayed.sink}, chronicle.beginning);

    try expect.equal(@as(u32, 4), replayed.totals.events);
    try expect.equal(live.totals, replayed.totals);

    // And a sink keeps seeing records after it has caught up.
    _ = try reopened.append(io, .fromRaw(5), created(3, "delta"), .{});
    try expect.equal(@as(u32, 5), replayed.totals.events);
    try expect.equal(@as(u32, 2), replayed.totals.live);
}

test "one pass feeds every fold, and equals the folds fed one at a time" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never, .tail_records = Records.fromRaw(4) });
    defer journal.deinit(io);
    for (1..301) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    var one_at_a_time: [5]Registry = @splat(.{});
    for (&one_at_a_time) |*fold| try journal.subscribe(io, &.{&fold.sink}, chronicle.beginning);

    var together: [5]Registry = @splat(.{});
    var sinks: [5]*Journal.Sink = undefined;
    for (&together, &sinks) |*fold, *sink| sink.* = &fold.sink;
    try journal.subscribe(io, &sinks, chronicle.beginning);

    for (&together, &one_at_a_time) |shared, separate| {
        try expect.equal(separate.totals, shared.totals);
        try expect.equal(@as(u32, 300), shared.totals.events);
    }

    // And every fold, however it was registered, takes the records that come
    // after it.
    _ = try journal.append(io, .fromRaw(301), created(301, "n"), .{});
    for (&together, &one_at_a_time) |shared, separate| {
        try expect.equal(@as(u64, 301), shared.totals.last);
        try expect.equal(@as(u64, 301), separate.totals.last);
    }
}

test "a fold can be dropped, and stops being called" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);

    var leaving: Registry = .{};
    var staying: Registry = .{};
    try journal.subscribe(io, &.{&leaving.sink}, chronicle.beginning);
    try journal.subscribe(io, &.{&staying.sink}, chronicle.beginning);

    _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
    journal.unsubscribe(io, &leaving.sink);
    _ = try journal.append(io, .fromRaw(2), created(2, "two"), .{});

    try expect.equal(@as(u64, 1), leaving.totals.last);
    try expect.equal(@as(u64, 2), staying.totals.last);
    // Dropping one that is not registered does nothing to the others.
    journal.unsubscribe(io, &leaving.sink);
    _ = try journal.append(io, .fromRaw(3), created(3, "three"), .{});
    try expect.equal(@as(u64, 1), leaving.totals.last);
    try expect.equal(@as(u64, 3), staying.totals.last);
}

test "a record appended beside a shared subscribe lands in every fold exactly once" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never, .tail_records = Records.fromRaw(2) });
    defer journal.deinit(io);
    for (1..2_001) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    // The appender runs while the replay does. Whichever side of the
    // hand-over the record falls on, each fold must see it once and the
    // sequence each fold saw must have no gap and no repeat in it.
    const appender = struct {
        fn f(inner: Io, j: *Journal) void {
            _ = j.append(inner, .fromRaw(2_001), created(2_001, "beside"), .{}) catch |err| {
                // A fixture operation must fail the test when it cannot complete.
                std.log.err("fixture operation: {t}", .{err});
            };
        }
    }.f;

    var folds: [4]Sequenced = @splat(.{});
    var sinks: [4]*Journal.Sink = undefined;
    for (&folds, &sinks) |*fold, *sink| sink.* = &fold.sink;

    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, appender, .{ io, journal });
    try journal.subscribe(io, &sinks, chronicle.beginning);
    try group.await(io);

    for (&folds) |fold| {
        try testing.expect(fold.ok);
        try testing.expect(fold.seen == 2_000 or fold.seen == 2_001);
        try expect.equal(fold.seen, fold.last);
    }
    // The append either landed in the replay or arrived live, but every fold
    // has to agree about which.
    for (&folds) |fold| try expect.equal(folds[0].seen, fold.seen);
}

/// A fold that only checks the shape of what it is handed: the sequence
/// numbers must arrive in order, one after another, with nothing missing and
/// nothing twice.
const Sequenced = struct {
    seen: u64 = 0,
    last: u64 = 0,
    ok: bool = true,
    sink: Journal.Sink = .{ .applyFn = apply },

    fn apply(sink: *Journal.Sink, _: Io, record: Journal.Record) Journal.SinkError!void {
        const self: *Sequenced = @fieldParentPtr("sink", sink);
        if (record.seq != Seq.fromRaw(self.last + 1)) self.ok = false;
        self.last = record.seq.raw();
        self.seen += 1;
    }
};

/// Wait until a reader has parked on the journal's condition. `waitPast`
/// registers on it with the journal's lock held and parks in a futex wait
/// once the lock is let go, so a futex wait seen through `fio`, while the
/// test touches neither the lock nor anything else that waits, is the reader
/// parked and an append after it finds it, independent of scheduling.
fn untilParked(io: Io, fio: *shakedown.FaultIo, waits: u64) !void {
    while (fio.count(.futexWait) < waits) try io.sleep(.fromMilliseconds(1), .awake);
}

/// Wait until the journal has registered a reader before letting the append
/// run.
fn appendToWaitingReader(fio: *shakedown.FaultIo, journal: *Journal, event: Event) !Seq {
    const io = fio.io();
    const reader = struct {
        fn run(inner: Io, j: *Journal) Journal.WaitError!Seq {
            return j.waitPast(inner, Seq.fromRaw(0), .none);
        }
    }.run;
    var future = try io.concurrent(reader, .{ io, journal });
    defer _ = future.cancel(io) catch |err| {
        // Cancellation joins the task; its error is expected during cleanup or was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };

    try untilParked(io, fio, 1);
    _ = try journal.append(io, .fromRaw(1), event, .{});
    return future.await(io);
}

test "waitPast blocks until an append arrives" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);

    try expect.equal(Seq.fromRaw(1), try appendToWaitingReader(fio, journal, created(1, "awaited")));
    const batch = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer batch.deinit();
    try expect.equal(@as(usize, 1), batch.records().len);
    try testing.expectEqualStrings("awaited", batch.records()[0].event.created.name);
}

test "a refused append cancels its blocked waiter" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .max_record_bytes = Bytes.fromRaw(512) });
    defer journal.deinit(io);

    const name: [512]u8 = @splat('x');
    try expect.failure(error.RecordTooLarge, appendToWaitingReader(fio, journal, created(1, &name)));
    try expect.equal(Seq.fromRaw(0), try journal.lastSeq(io));
    // The canceled reader left the condition: an append finds nobody to wake.
    const wakes = fio.count(.futexWake);
    _ = try journal.append(io, .fromRaw(1), created(1, "alone"), .{});
    try expect.equal(wakes, fio.count(.futexWake));
}

test "an append nobody waits on wakes nobody, and one somebody waits on wakes them" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);

    // No reader: nothing is signaled and no system call is made for it.
    for (1..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "alone"), .{});
    journal.nudge(io);
    try expect.equal(@as(u64, 0), fio.count(.futexWake));

    const reader = struct {
        fn f(inner: Io, j: *Journal, cursor: u64) Journal.WaitError!Seq {
            return j.waitPast(inner, Seq.fromRaw(cursor), .none);
        }
    }.f;
    var future = try io.concurrent(reader, .{ io, journal, @as(u64, 3) });
    defer _ = future.cancel(io) catch |err| {
        // Cancellation joins the task; its error is expected during cleanup or was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };

    // Once the reader has parked the next append has somebody to wake, and does.
    try untilParked(io, fio, 1);
    _ = try journal.append(io, .fromRaw(4), created(4, "awaited"), .{});
    try expect.equal(Seq.fromRaw(4), try future.await(io));
    // At least the reader's; the lock it took back while the append held it
    // may have made one more.
    try testing.expect(fio.count(.futexWake) >= 1);
}

test "one append wakes every reader parked on the journal" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);

    const reader = struct {
        fn f(inner: Io, j: *Journal) Journal.WaitError!Seq {
            return j.waitPast(inner, Seq.fromRaw(0), .none);
        }
    }.f;
    // One at a time, each parked before the next starts, so that no two
    // readers meet at the condition's registry and every futex wait seen is
    // a reader parking.
    var woken: [3]Io.Future(Journal.WaitError!Seq) = undefined;
    var started: usize = 0;
    defer for (woken[0..started]) |*future| {
        _ = future.cancel(io) catch |err| {
            // Cancellation joins the task; its error is expected during cleanup or was checked by await.
            std.log.debug("task cleanup: {t}", .{err});
        };
    };
    for (&woken, 1..) |*future, parked| {
        future.* = try io.concurrent(reader, .{ io, journal });
        started += 1;
        try untilParked(io, fio, parked);
    }

    _ = try journal.append(io, .fromRaw(1), created(1, "for all"), .{});
    for (&woken) |*future| try expect.equal(Seq.fromRaw(1), try future.await(io));
    // Each was signaled; the lock they took back while the append held it
    // may have made more.
    try testing.expect(fio.count(.futexWake) >= 3);
}

test "waitPast is woken by a nudge with no record behind it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);

    // A nudge wakes whoever is waiting when it happens and is not remembered
    // for a waiter that arrives later, so the nudger repeats until the waiter
    // reports through.
    var woken: aegis.Atomic(Flag) = .init(.down);
    const nudger = struct {
        fn f(inner: Io, j: *Journal, done: *aegis.Atomic(Flag)) void {
            while (done.load(.acquire) != .up) {
                j.nudge(inner);
                std.atomic.spinLoopHint();
            }
        }
    }.f;

    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, nudger, .{ io, journal, &woken });

    // Set however the wait ends: the nudger stops on it and nothing else,
    // so a wait that failed would otherwise leave it spinning under the
    // group's cancel.
    const nothing = nothing: {
        defer woken.store(.up, .release);
        break :nothing try journal.waitPast(io, Seq.fromRaw(0), .none);
    };
    try expect.equal(Seq.fromRaw(0), nothing);
    try group.await(io);
}

test "a reader stopped as a record arrives is stopped" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);

    // A reader waiting past the newest record, canceled while a nudge lands
    // on it: the two race, and whichever wins the reader must return
    // `error.Canceled` or a sequence number, never wait on. `Io.Condition` in Zig
    // 0.16.0 let the broadcast swallow the cancel and hung here within a
    // few hundred rounds; awaiting cancelation must finish every round.
    const reader = struct {
        fn f(inner: Io, j: *Journal, waiting: *aegis.Atomic(Flag)) Journal.WaitError!void {
            while (true) {
                waiting.store(.up, .release);
                _ = try j.waitPast(inner, try j.lastSeq(inner), .none);
            }
        }
    }.f;
    const nudger = struct {
        fn f(inner: Io, j: *Journal, go: *aegis.Atomic(Flag), spins: u32) void {
            while (go.load(.acquire) != .up) std.atomic.spinLoopHint();
            for (0..spins) |_| std.atomic.spinLoopHint();
            j.nudge(inner);
        }
    }.f;

    for (0..3000) |round| {
        var waiting: aegis.Atomic(Flag) = .init(.down);
        var go: aegis.Atomic(Flag) = .init(.down);
        var future = try io.concurrent(reader, .{ io, journal, &waiting });
        while (waiting.load(.acquire) != .up) std.atomic.spinLoopHint();
        const other = try std.Thread.spawn(.{}, nudger, .{ io, journal, &go, @as(u32, @intCast(round % 64)) * 50 });
        go.store(.up, .release);
        future.cancel(io) catch |err| {
            // Cancellation joins the task; its error is expected during cleanup or was checked by await.
            std.log.debug("task cleanup: {t}", .{err});
        };
        other.join();
    }
}

test "a walk canceled as it reads an index is canceled" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // Sealed segments with an entry every record, and the tail too small to
    // hold them: a walk from the middle looks its start up in an index.
    var options = small(20, 4);
    options.index_interval_bytes = Bytes.fromRaw(0);
    const journal = try Journal.open(testing.allocator, io, ws.path, options);
    defer journal.deinit(io);
    for (0..200) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "indexed"), .{});

    // A reader walking from record 150 until it is canceled. A cancel that
    // lands on the index's read is a cancel, not a missing index: taken as
    // the second, the walk went on from the segment's start and never saw
    // the cancel again. The task must report the cancel when it is awaited.
    const reader = struct {
        fn f(inner: Io, j: *Journal, started: *aegis.Atomic(Flag)) Journal.ReplayError!void {
            while (true) {
                started.store(.up, .release);
                const walk = try j.replay(inner, Seq.fromRaw(150));
                defer walk.deinit(inner);
                while (try walk.next(inner)) |_| {}
            }
        }
    }.f;

    for (0..500) |round| {
        var started: aegis.Atomic(Flag) = .init(.down);
        var future = try io.concurrent(reader, .{ io, journal, &started });
        while (started.load(.acquire) != .up) std.atomic.spinLoopHint();
        for (0..(round % 32) * 20) |_| std.atomic.spinLoopHint();
        if (future.cancel(io)) |_| {} else |err| try expect.equal(error.Canceled, err);
    }
}

//========================================================================
// Segments, the tail, and reading from the disk.
//========================================================================

/// Options that rotate every few records, so a test can hold several segments
/// without writing megabytes.
fn small(records_per_segment: u64, tail_records: usize) Journal.Options {
    return .{
        .sync = .never,
        .max_segment_records = Records.fromRaw(records_per_segment),
        .tail_records = Records.fromRaw(tail_records),
        .max_segment_bytes = Bytes.fromRaw(1 << 30),
    };
}

test "the log rotates into segments named after their first record" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
        defer journal.deinit(io);
        for (1..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

        try expect.equal(@as(usize, 3), (try journal.segmentCount(io)));
        try testing.expect(ws.exists(try ws.segment(1)));
        try testing.expect(ws.exists(try ws.segment(5)));
        try testing.expect(ws.exists(try ws.segment(9)));
        // One line saying what the file is, then its records.
        try expect.equal(@as(usize, 5), std.mem.count(u8, try ws.read(try ws.segment(1)), "\n"));
        try expect.equal(@as(usize, 3), std.mem.count(u8, try ws.read(try ws.segment(9)), "\n"));
    }

    // And a reopen walks them in order.
    const reopened = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(10), try reopened.lastSeq(io));
    const all = try reopened.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer all.deinit();
    try testing.expect(all.complete());
    try expect.equal(@as(usize, 10), all.records().len);
    try expect.equal(Seq.fromRaw(1), all.records()[0].seq);
    try expect.equal(Seq.fromRaw(10), all.records()[9].seq);
}

test "stats counts the segments, the records and the bytes they take" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer journal.deinit(io);
    // An empty log has one segment and no records, and says so in numbers
    // rather than in a zero that could mean either.
    try expect.equal(Journal.Stats{
        .segments = 1,
        .records = Records.fromRaw(0),
        .bytes = Bytes.fromRaw(0),
        .oldest_seq = Seq.fromRaw(0),
        .newest_seq = Seq.fromRaw(0),
    }, try journal.stats(io));

    for (1..8) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    const full = try journal.stats(io);
    try expect.equal(@as(usize, 3), full.segments);
    try expect.equal(Records.fromRaw(7), full.records);
    try expect.equal(Seq.fromRaw(1), full.oldest_seq);
    try expect.equal(Seq.fromRaw(7), full.newest_seq);
    // The bytes are the segment files: the lines and the newlines that end
    // them, and nothing else in the directory.
    const on_disk = recordBytes(try ws.read(try ws.segment(1))) +
        recordBytes(try ws.read(try ws.segment(4))) +
        recordBytes(try ws.read(try ws.segment(7)));
    try expect.equal(Bytes.fromRaw(on_disk), full.bytes);

    // Dropping a prefix moves the oldest sequence number and takes the bytes
    // of the segments it unlinked with it.
    _ = try journal.dropSegmentsBefore(io, Seq.fromRaw(3));
    const dropped = try journal.stats(io);
    try expect.equal(@as(usize, 2), dropped.segments);
    try expect.equal(Seq.fromRaw(4), dropped.oldest_seq);
    try expect.equal(Records.fromRaw(4), dropped.records);
    try testing.expect(scalar.below(dropped.bytes, full.bytes));
}

test "the tail is bounded and a cursor older than it is an incomplete window" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, small(8, 4));
    defer journal.deinit(io);
    for (1..41) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    // At most four records in memory for forty on the disk.
    try testing.expect(quiescent(journal).tail.entries.items.len <= 4);
    const stale = try journal.copySince(testing.allocator, io, Seq.fromRaw(1));
    defer stale.deinit();
    try testing.expect(!stale.complete());
    const fresh = try journal.copySince(testing.allocator, io, Seq.fromRaw(39));
    defer fresh.deinit();
    try testing.expect(fresh.complete());
    try expect.equal(@as(usize, 1), fresh.records().len);
    try expect.equal(Seq.fromRaw(40), fresh.records()[0].seq);

    // What the window does not reach is on the disk, in order, entire.
    const walk = try journal.replay(io, Seq.fromRaw(0));
    defer walk.deinit(io);
    var seen: u64 = 0;
    while (try walk.next(io)) |record| {
        seen += 1;
        try expect.equal(Seq.fromRaw(seen), record.seq);
    }
    try expect.equal(@as(u64, 40), seen);

    // And a replay from a cursor starts at the record straight after it.
    const from_thirty = try journal.replay(io, Seq.fromRaw(30));
    defer from_thirty.deinit(io);
    const first = (try from_thirty.next(io)) orelse return error.TestExpectedRecord;
    try expect.equal(Seq.fromRaw(31), first.seq);
}

test "a reopened journal fills its tail from the newest records only" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(8, 4));
        defer journal.deinit(io);
        for (1..41) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, small(8, 4));
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(40), try reopened.lastSeq(io));
    try testing.expect(quiescent(reopened).tail.entries.items.len <= 4);
    try testing.expect(quiescent(reopened).tail.entries.items.len >= 1);
    const window = try reopened.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer window.deinit();
    try testing.expect(!window.complete());
    try expect.equal(Seq.fromRaw(40), window.records()[window.records().len - 1].seq);
    try expect.equal(Seq.fromRaw(41), (try reopened.append(io, .fromRaw(41), created(41, "n"), .{})).seq);
}

test "subscribe folds a history longer than the tail, streaming from the disk" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    var live: Registry = .{};
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(7, 3));
        defer journal.deinit(io);
        try journal.subscribe(io, &.{&live.sink}, chronicle.beginning);
        for (1..51) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    var replayed: Registry = .{};
    const reopened = try Journal.open(testing.allocator, io, ws.path, small(7, 3));
    defer reopened.deinit(io);
    try reopened.subscribe(io, &.{&replayed.sink}, chronicle.beginning);

    try expect.equal(@as(u32, 50), replayed.totals.events);
    try expect.equal(@as(u64, 50), replayed.totals.last);
    try expect.equal(live.totals, replayed.totals);

    // No record twice at the seam between the disk and the tail.
    var from_forty: Registry = .{};
    try reopened.subscribe(io, &.{&from_forty.sink}, Seq.fromRaw(40));
    try expect.equal(@as(u32, 10), from_forty.totals.events);
}

/// An event that writes and cannot read back: written as a string, read as
/// a number. It is the shape that tells a record parsed back out of its own
/// bytes from a record that was not.
const NotRoundTrippable = union(enum) {
    m: Fickle,
};
pub const Fickle = struct {
    pub fn strandSerialize(_: Fickle, access: anytype) @TypeOf(access.*).Error!void {
        try access.write(@as([]const u8, "oops"));
    }
    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Fickle {
        _ = try access.read(u32);
        return .{};
    }
};
const Fragile = chronicle.Journal(NotRoundTrippable);

fn fragile() NotRoundTrippable {
    return .{ .m = .{} };
}

test "a record nothing will read is not parsed back, and one something will read is" {
    const io = testing.io;

    {
        var ws = try Workspace.init("kept");
        defer ws.deinit();
        // A tail means the record is read back in memory, so it is built from
        // the bytes that are about to be written -- and an event that does
        // not survive that is refused before anything reaches the disk.
        const journal = try Fragile.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        try expect.failure(error.NotRoundTrippable, journal.append(io, .fromRaw(1), fragile(), .{}));
        try expect.equal(Seq.fromRaw(0), try journal.lastSeq(io));
    }

    {
        var ws = try Workspace.init("asked");
        defer ws.deinit();
        // No tail and no sink, but the check asked for: same answer.
        const journal = try Fragile.open(testing.allocator, io, ws.path, .{
            .sync = .never,
            .tail_records = Records.fromRaw(0),
            .verify_round_trip = true,
        });
        defer journal.deinit(io);
        try expect.failure(error.NotRoundTrippable, journal.append(io, .fromRaw(1), fragile(), .{}));
    }

    {
        var ws = try Workspace.init("unread");
        defer ws.deinit();
        // Nothing will read the record, so nothing parses it back: the line
        // goes to the disk, and the fold that has to read it is the one that
        // finds out. That is the trade `verify_round_trip` names.
        const journal = try Fragile.open(testing.allocator, io, ws.path, .{
            .sync = .never,
            .tail_records = Records.fromRaw(0),
        });
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(1), (try journal.append(io, .fromRaw(1), fragile(), .{})).seq);

        const walk = try journal.replay(io, Seq.fromRaw(0));
        defer walk.deinit(io);
        try expect.failure(error.CorruptRecord, walk.next(io));
    }
}

/// An event that writes a member it does not read: a derived figure beside
/// the one it is derived from. A read that ignored unknown members would take
/// it back; every read of this journal is strict, so the append must be too.
pub const Derived = struct {
    id: u32,

    pub fn strandSerialize(self: Derived, access: anytype) @TypeOf(access.*).Error!void {
        try access.write(struct { id: u32, note: []const u8 }{ .id = self.id, .note = "derived" });
    }
    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Derived {
        const value = try access.read(struct { id: u32 });
        return .{ .id = value.id };
    }
};

test "an event with a member it does not read back is refused before it is written" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const J = chronicle.Journal(Derived);
    {
        const journal = try J.open(testing.allocator, io, ws.path, .{
            .sync = .never,
            .tail_records = Records.fromRaw(0),
            .verify_round_trip = true,
        });
        defer journal.deinit(io);
        try expect.failure(error.NotRoundTrippable, journal.append(io, .fromRaw(1), .{ .id = 7 }, .{}));
        try expect.equal(Seq.fromRaw(0), try journal.lastSeq(io));
        try expect.equal(Records.fromRaw(0), try journal.verify(io));
    }
    // The journal still opens: nothing it refuses to read was written.
    const journal = try J.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(0), try journal.lastSeq(io));
}

test "a journal with no tail still appends, and a sink still gets every record" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{
        .sync = .never,
        .tail_records = Records.fromRaw(0),
    });
    defer journal.deinit(io);

    for (1..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    const copied_tail_20 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_20.deinit();
    try expect.equal(@as(usize, 0), copied_tail_20.records().len);

    // Subscribing makes the records needed again, from the disk and then
    // live, and an event whose slices point at a stack buffer is still safe
    // to append: what the sink is handed is parsed out of the bytes that were
    // written, not out of the caller's memory.
    var fold: LastName = .{};
    try journal.subscribe(io, &.{&fold.sink}, chronicle.beginning);
    var name: [8]u8 = "onstackk".*;
    _ = try journal.append(io, .fromRaw(11), created(11, &name), .{});
    @memset(&name, 'z');
    try expect.equal(@as(u32, 11), fold.seen);
    try testing.expectEqualStrings("onstackk", fold.name[0..fold.length]);
}

/// A fold that keeps a copy of the last name it was handed, taken during the
/// call, so a test can change the caller's buffer afterwards and see whether
/// the record was pointing at it.
const LastName = struct {
    name: [64]u8 = undefined,
    length: usize = 0,
    seen: u32 = 0,
    sink: Journal.Sink = .{ .applyFn = apply },

    fn apply(sink: *Journal.Sink, _: Io, record: Journal.Record) Journal.SinkError!void {
        const self: *LastName = @fieldParentPtr("sink", sink);
        self.seen += 1;
        const found = switch (record.event) {
            .created => |e| e.name,
            .renamed => |e| e.name,
            else => return,
        };
        self.length = @min(found.len, self.name.len);
        @memcpy(self.name[0..self.length], found[0..self.length]);
    }
};

//========================================================================
// Named readers.
//========================================================================

test "a tailer remembers where it got to, in a file of its own" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer journal.deinit(io);
    for (1..10) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    // A name that has never committed a cursor starts at the beginning.
    const reports = try journal.tailer(io, "reports");
    defer reports.deinit();
    try expect.equal(Seq.fromRaw(0), (try reports.cursor(io)));
    try testing.expect(!ws.exists(try ws.sub("reports.cursor")));

    // Read some records, then say so.
    {
        const walk = try reports.replay(io);
        defer walk.deinit(io);
        var seen: u64 = 0;
        while (try walk.next(io)) |record| {
            seen = record.seq.raw();
            if (seen == 4) break;
        }
        try reports.commit(io, Seq.fromRaw(seen));
    }
    try expect.equal(Seq.fromRaw(4), (try reports.cursor(io)));
    try testing.expectEqualStrings("{\"fmt\":1,\"seq\":4}", try ws.read(try ws.sub("reports.cursor")));
    try expect.equal(@as(usize, 0), try ws.temporaries());

    // A tailer opened again under the same name is that reader again, and it
    // reads on from where it stopped.
    const again = try journal.tailer(io, "reports");
    defer again.deinit();
    try expect.equal(Seq.fromRaw(4), (try again.cursor(io)));
    const walk = try again.replay(io);
    defer walk.deinit(io);
    const next = (try walk.next(io)) orelse return error.TestExpectedRecord;
    try expect.equal(Seq.fromRaw(5), next.seq);

    // Two names are two readers, and neither moves the other.
    const audit = try journal.tailer(io, "audit");
    defer audit.deinit();
    try expect.equal(Seq.fromRaw(0), (try audit.cursor(io)));
    try audit.commit(io, Seq.fromRaw(9));
    const unmoved = try journal.tailer(io, "reports");
    defer unmoved.deinit();
    try expect.equal(Seq.fromRaw(4), (try unmoved.cursor(io)));

    // A cursor may go backwards, which is how a reader is asked to do a
    // stretch of history over.
    try audit.commit(io, Seq.fromRaw(2));
    try expect.equal(Seq.fromRaw(2), (try audit.cursor(io)));

    // And forgetting a name puts it back where it started.
    try audit.forget(io);
    try testing.expect(!ws.exists(try ws.sub("audit.cursor")));
    const fresh = try journal.tailer(io, "audit");
    defer fresh.deinit();
    try expect.equal(Seq.fromRaw(0), (try fresh.cursor(io)));

    // The cursor files sit beside the log and are not part of it.
    try expect.equal(@as(usize, 3), (try journal.segmentCount(io)));
    try expect.equal(Records.fromRaw(9), try journal.verify(io));
}

test "an open takes a cancel at each line of a segment it scans" {
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const records = 300;
    {
        const journal = try Journal.open(testing.allocator, testing.io, ws.path, .{ .sync = .never });
        defer journal.deinit(testing.io);
        for (1..records + 1) |i| _ = try journal.append(testing.io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }
    // With no index to trust, a reader's open reads the segment's lines.
    try ws.root.deleteFile(testing.io, try ws.index(1));
    // Each cancel point the open offers, counted, and one of them taken.
    const Points = struct {
        seen: usize = 0,
        cancel_at: ?usize = null,

        const Layer = shakedown.Layer(@This(), .{ .checkCancel = check });

        fn check(u: ?*anyopaque) Io.Cancelable!void {
            const layer = Layer.of(u);
            layer.state.seen += 1;
            if (layer.state.cancel_at) |at| if (layer.state.seen == at) return error.Canceled;
            return layer.base.checkCancel();
        }
    };
    var points: Points.Layer = .init(testing.io, .{});
    {
        const journal = try Journal.open(testing.allocator, points.io(), ws.path, .{ .access = .read });
        journal.deinit(points.io());
    }
    // The segment's buffered read reaches the file once for all of its
    // lines: without a point at each line, a cancel waited for the end.
    try testing.expect(points.state.seen >= records);
    points.state = .{ .cancel_at = records / 2 };
    try expect.failure(error.Canceled, Journal.open(testing.allocator, points.io(), ws.path, .{ .access = .read }));
}

test "a cancel that lands on a cursor file's length is the tailer's Canceled, not lost" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
    {
        const kept = try journal.tailer(io, "kept");
        defer kept.deinit();
        try kept.commit(io, .fromRaw(1));
    }

    // The cursor file's length is the one length the tailer reads. std's
    // whole-file read took a cancel there for a length it could not learn,
    // and read on.
    try fio.setPlan(&.{.{
        .at = .{ .nth = .{ .call = .fileStat, .n = 1 } },
        .fault = .cancel,
    }});
    try expect.failure(error.Canceled, journal.tailer(io, "kept"));
    try fio.setPlan(&.{});
    const again = try journal.tailer(io, "kept");
    defer again.deinit();
    try expect.equal(Seq.fromRaw(1), try again.cursor(io));
}

test "a reader's tailer writes its cursor and nothing else" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const writer = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer writer.deinit(io);
    for (1..7) |i| _ = try writer.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    // A `.read` journal takes no lock and writes nothing to the log. Its
    // tailer's cursor is the one file it may create.
    const reader = try Journal.open(testing.allocator, io, ws.path, .{
        .access = .read,
        .tail_records = Records.fromRaw(1024),
    });
    defer reader.deinit(io);

    var before: [8][]const u8 = undefined;
    var count: usize = 0;
    {
        var it = ws.root.openDir(io, "log", .{ .iterate = true }) catch unreachable;
        defer it.close(io);
        var walk = it.iterate();
        while (try walk.next(io)) |entry| : (count += 1) {
            before[count] = try ws.arena.allocator().dupe(u8, entry.name);
        }
    }

    const follower = try reader.tailer(io, "follower");
    defer follower.deinit();
    try follower.commit(io, Seq.fromRaw(6));
    try testing.expectEqualStrings("{\"fmt\":1,\"seq\":6}", try ws.read(try ws.sub("follower.cursor")));

    // Exactly one new name in the directory, and it is the cursor.
    var added: usize = 0;
    {
        var it = ws.root.openDir(io, "log", .{ .iterate = true }) catch unreachable;
        defer it.close(io);
        var walk = it.iterate();
        while (try walk.next(io)) |entry| {
            var known = false;
            for (before[0..count]) |name| known = known or std.mem.eql(u8, name, entry.name);
            if (!known) {
                added += 1;
                try testing.expectEqualStrings("follower.cursor", entry.name);
            }
        }
    }
    try expect.equal(@as(usize, 1), added);

    // Everything else a reader is refused is still refused.
    try expect.failure(error.ReadOnly, reader.append(io, .fromRaw(7), created(7, "no"), .{}));
    try expect.failure(error.ReadOnly, reader.snapshot(io, "no"));
}

test "retention can see what its readers have consumed" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer journal.deinit(io);
    for (1..13) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    // Nothing has committed a cursor, so there is nothing to keep for.
    try expect.equal(@as(?Seq, null), try journal.minCursor(io));
    {
        const none = try journal.readers(testing.allocator, io);
        defer none.deinit();
        try expect.equal(@as(usize, 0), none.items().len);
    }

    {
        const reports = try journal.tailer(io, "reports");
        defer reports.deinit();
        try reports.commit(io, Seq.fromRaw(9));
        const billing = try journal.tailer(io, "billing");
        defer billing.deinit();
        try billing.commit(io, Seq.fromRaw(5));
    }

    // Both are in the list, whoever opened them, because the list is the
    // directory rather than a register this journal keeps.
    const list = try journal.readers(testing.allocator, io);
    defer list.deinit();
    try expect.equal(@as(usize, 2), list.items().len);
    for (list.items()) |reader| {
        if (std.mem.eql(u8, reader.name, "reports")) try expect.equal(Seq.fromRaw(9), reader.cursor);
        if (std.mem.eql(u8, reader.name, "billing")) try expect.equal(Seq.fromRaw(5), reader.cursor);
    }

    // And the lowest of them is what retention may drop up to: the records
    // every reader is past.
    const behind = (try journal.minCursor(io)).?;
    try expect.equal(Seq.fromRaw(5), behind);
    _ = try journal.dropSegmentsBefore(io, behind);
    try expect.equal(Seq.fromRaw(5), (try journal.oldestSeq(io)));
}

test "a reader forgotten while the readers are listed is not listed at cursor zero" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);
    for (1..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    inline for (.{ .{ "kept", 3 }, .{ "gone", 2 } }) |reader| {
        const tail = try journal.tailer(io, reader[0]);
        defer tail.deinit();
        try tail.commit(io, Seq.fromRaw(reader[1]));
    }

    // The open of the cursor `gone` finds it forgotten first: what a `forget`
    // from another process looks like when it lands between the directory
    // listing `readers` reads and the open of the file it listed.
    const Forget = struct {
        dir: Io.Dir,
        hook: shakedown.Hook = .{ .run = run },

        fn run(hook: *shakedown.Hook, inner: Io) void {
            const self: *@This() = @fieldParentPtr("hook", hook);
            self.dir.deleteFile(inner, "gone" ++ chronicle.cursor_extension) catch @panic("could not forget the cursor");
        }
    };
    var forget: Forget = .{ .dir = try Io.Dir.cwd().openDir(io, ws.path, .{}) };
    defer forget.dir.close(io);
    const fio = try shakedown.FaultIo.init(testing.allocator, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .suffix = "gone" ++ chronicle.cursor_extension } } },
        .fault = .{ .call = .{ .hook = &forget.hook } },
    }} });
    defer fio.deinit();
    const racing = fio.io();

    // A cursor that is not there has consumed nothing a retention decision
    // can wait for; listing it at zero would hold every record back.
    const list = try journal.readers(testing.allocator, racing);
    defer list.deinit();
    try expect.equal(@as(usize, 1), list.items().len);
    try testing.expectEqualStrings("kept", list.items()[0].name);
    try expect.equal(@as(?Seq, Seq.fromRaw(3)), try journal.minCursor(io));
}

test "a tailer's name has to be one that can be a file" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), created(1, "n"), .{});

    // Uppercase too: a filesystem that folds case would give "Reports" and
    // "reports" one cursor file.
    for ([_][]const u8{ "", "..", "a/b", "a\\b", ".hidden", "with space", "sub/dir", &@as([65]u8, @splat('a')), "Reports" }) |name| {
        try expect.failure(error.InvalidName, journal.tailer(io, name));
    }
    const fine = try journal.tailer(io, "a_fine-name9");
    defer fine.deinit();
    try expect.equal(Seq.fromRaw(0), (try fine.cursor(io)));

    // A cursor file that is not the object `commit` writes is named, never
    // read as a number that was never reached.
    try ws.write(try ws.sub("broken.cursor"), "{\"seq\":");
    try expect.failure(error.CorruptCursor, journal.tailer(io, "broken"));
}

//========================================================================
// The index.
//========================================================================

test "a missing index is rebuilt and a stale one is not trusted" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(5, 1024));
        defer journal.deinit(io);
        for (1..21) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    // An index a crash never finished, and one in the format an older
    // version wrote -- which is stale by the same rule and rebuilt the same
    // way, so an old journal opens and keeps working.
    try ws.root.deleteFile(io, try ws.index(1));
    try ws.write(try ws.index(6), "chridx\x02\n" ++ @as([8]u8, @splat(0xff)) ++ @as([24]u8, @splat(0)));

    const journal = try Journal.open(testing.allocator, io, ws.path, small(5, 2));
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(20), try journal.lastSeq(io));

    // A seek into either of those segments still lands on the right record,
    // index or no index.
    for ([_]u64{ 0, 2, 5, 7, 12, 19 }) |cursor| {
        const walk = try journal.replay(io, Seq.fromRaw(cursor));
        defer walk.deinit(io);
        const record = (try walk.next(io)) orelse return error.TestExpectedRecord;
        try expect.equal(Seq.fromRaw(cursor + 1), record.seq);
    }

    // A call that holds the journal's lock is what builds one: a walk takes
    // no lock and writes nothing.
    try expect.equal(@as(?Seq, Seq.fromRaw(1)), try journal.seqAtOrAfter(io, .fromRaw(1)));

    // The missing one was rebuilt on the way, and it describes its segment.
    // These five records are well under one interval apart, so one entry
    // names the first of them and the bisection walks to the rest.
    try testing.expect(ws.exists(try ws.index(1)));
    const rebuilt = try ws.read(try ws.index(1));
    try expect.equal(@as(usize, 96 + 24), rebuilt.len);
    try testing.expectEqualStrings("chridx\x04\n", rebuilt[0..8]);
    try expect.equal(@as(i64, 1), std.mem.readInt(i64, rebuilt[16..24], .little));
    try expect.equal(@as(i64, 5), std.mem.readInt(i64, rebuilt[24..32], .little));
    try expect.equal(@as(u64, 1), std.mem.readInt(u64, rebuilt[32..40], .little));
    try expect.equal(@as(u64, 5), std.mem.readInt(u64, rebuilt[40..48], .little));
    try expect.equal(@as(u32, 4096), std.mem.readInt(u32, rebuilt[48..52], .little));
    // The timestamps rise, which is the bit that lets a lookup by time
    // bisect rather than read every entry.
    try expect.equal(@as(u32, 1), std.mem.readInt(u32, rebuilt[52..56], .little));
    // Written under `.never`, where every record says that something before
    // it, or its segment's name, was not durable.
    try expect.equal(@as(u64, 0), std.mem.readInt(u64, rebuilt[56..64], .little));
    try expect.equal(try lastSum(try ws.read(try ws.segment(1))), std.mem.readInt(u32, rebuilt[64..68], .little));
    // The spare bytes are zero, and the last two words are the checksums of
    // the header and of the entries.
    for (rebuilt[68..88]) |byte| try expect.equal(@as(u8, 0), byte);
    try expect.equal(
        chronicle.checksum(rebuilt[96..]),
        std.mem.readInt(u32, rebuilt[92..96], .little),
    );
    // One entry: the sequence number, the byte offset and the timestamp of
    // the first record.
    try expect.equal(@as(u64, 1), std.mem.readInt(u64, rebuilt[96..104], .little));
    try expect.equal(@as(i64, 1), std.mem.readInt(i64, rebuilt[112..120], .little));
}

test "an index interval too wide for its on-disk field is refused" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    try expect.failure(
        error.IndexIntervalTooLarge,
        Journal.open(testing.allocator, io, ws.path, .{
            .index_interval_bytes = Bytes.fromRaw(@as(u64, std.math.maxInt(u32)) + 1),
        }),
    );
    try testing.expect(!ws.exists(ws.name));
}

test "an indexed replay checks the record before its cursor" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    var original: Handwritten = try .init(1, 91);
    defer original.deinit();
    var foreign: Handwritten = try .init(1, 91);
    defer foreign.deinit();
    for (1..6) |seq| {
        try original.record(seq, @intCast(seq), 1,
            \\{"removed":{"id":1}}
        );
        try foreign.record(seq, @intCast(seq), 1,
            \\{"removed":{"id":2}}
        );
    }

    const original_third = std.mem.find(u8, original.written(), "{\"seq\":3").?;
    const foreign_third = std.mem.find(u8, foreign.written(), "{\"seq\":3").?;
    const spliced = try std.mem.concat(testing.allocator, u8, &.{
        original.written()[0..original_third],
        foreign.written()[foreign_third..],
    });
    defer testing.allocator.free(spliced);
    try ws.write(try ws.segment(1), spliced);
    const index = try denseIndex(spliced, 1, 5);
    defer testing.allocator.free(index);
    try ws.write(try ws.index(1), index);

    const journal = try Journal.open(testing.allocator, io, ws.path, .{
        .sync = .never,
        .tail_records = Records.fromRaw(1),
        .index_interval_bytes = Bytes.fromRaw(0),
    });
    defer journal.deinit(io);
    const walk = try journal.replay(io, Seq.fromRaw(2));
    defer walk.deinit(io);
    try expect.failure(error.BrokenChain, walk.next(io));
}

test "a clean close leaves an index the next open takes rather than rebuilds" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .on_segment });
        defer journal.deinit(io);
        for (1..2_001) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        try expect.equal(@as(usize, 1), (try journal.segmentCount(io)));
    }

    // A mark a rescan would overwrite: the timestamp beside the first
    // record's offset, with the entries' checksum put right afterwards so the
    // index is still a valid one. If the next open rebuilds it, the mark
    // goes; if it takes the one the close left, the mark stays.
    const sealed = try ws.read(try ws.index(1));
    const marked = try testing.allocator.dupe(u8, sealed);
    defer testing.allocator.free(marked);
    const entry_at = 96 + 16;
    std.mem.writeInt(i64, marked[entry_at..][0..8], -777, .little);
    sealIndexBytes(marked);
    try ws.write(try ws.index(1), marked);

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .on_segment });
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(2_000), try journal.lastSeq(io));
        _ = try journal.append(io, .fromRaw(2_001), created(2_001, "n"), .{});
    }

    const after = try ws.read(try ws.index(1));
    try expect.equal(@as(i64, -777), std.mem.readInt(i64, after[entry_at..][0..8], .little));
    // And the index is still the one the close left: the record appended
    // after the reopen is inside the same interval, so it earns no entry.
    try expect.equal(marked.len, after.len);
    try testing.expectEqualStrings(marked[0..8], after[0..8]);
}

test "the index of a sealed segment is checked once, not once a seek" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(5, 1024));
        defer journal.deinit(io);
        for (1..21) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    const journal = try Journal.open(testing.allocator, io, ws.path, small(5, 1));
    defer journal.deinit(io);

    // The first seek into a segment is what checks its index. Every seek
    // after it is a read of eight bytes through a handle that is already
    // open: the index was proved good once and the proof does not expire,
    // because nothing but this process writes the segment.
    {
        const warm = try journal.replay(io, Seq.fromRaw(2));
        defer warm.deinit(io);
        _ = try warm.next(io);
    }
    const before = quiescent(journal).log.index_opens;
    for (0..10) |_| {
        const walk = try journal.replay(io, Seq.fromRaw(2));
        defer walk.deinit(io);
        const record = (try walk.next(io)) orelse return error.TestExpectedRecord;
        try expect.equal(Seq.fromRaw(3), record.seq);
    }
    try expect.equal(before, quiescent(journal).log.index_opens);
}

test "a seek into the segment being written to reads its index, not the segment" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // One segment, many records, and a cursor near the end of it. The index of
    // the segment being appended to is the only thing that can turn that into
    // a seek; without it the walk starts at the first record and steps over
    // every one of them.
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never, .tail_records = Records.fromRaw(4) });
    defer journal.deinit(io);
    const count = 5_000;
    for (1..count + 1) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    try expect.equal(@as(usize, 1), (try journal.segmentCount(io)));

    const walk = try journal.replay(io, Seq.fromRaw(count - 2));
    defer walk.deinit(io);
    const landed = replayState(Event, walk).scan.position;
    const record = (try walk.next(io)) orelse return error.TestExpectedRecord;
    try expect.equal(Seq.fromRaw(count - 1), record.seq);

    // Where the walk began: inside the last percent of the segment, which is
    // where the record it was asked for is.
    const bytes = quiescent(journal).log.segments.items[0].bytes.raw();
    try testing.expect(scalar.below(Bytes.fromRaw(bytes - bytes / 100), landed));
}

test "an index for the wrong segment length is refused and rebuilt" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(5, 1024));
        defer journal.deinit(io);
        for (1..16) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    // Same shape, same count, a length that belongs to nothing: the header is
    // what says which bytes an index was built from.
    const good = try ws.read(try ws.index(1));
    const bad = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(bad);
    std.mem.writeInt(u64, bad[8..16], 999_999, .little);
    try ws.write(try ws.index(1), bad);

    const journal = try Journal.open(testing.allocator, io, ws.path, small(5, 1));
    defer journal.deinit(io);
    {
        const walk = try journal.replay(io, Seq.fromRaw(2));
        defer walk.deinit(io);
        const record = (try walk.next(io)) orelse return error.TestExpectedRecord;
        try expect.equal(Seq.fromRaw(3), record.seq);
    }
    try expect.equal(@as(?Seq, Seq.fromRaw(1)), try journal.seqAtOrAfter(io, .fromRaw(1)));
    try testing.expectEqualStrings(good, try ws.read(try ws.index(1)));
}

test "an index that counts more records than the sequence can number is a stale cache, not a crash" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(5, 1024));
        defer journal.deinit(io);
        for (1..13) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    // The header's record count is a word the entries' checksum does not
    // cover, so a flipped bit leaves an index that every other check passes.
    // Twelve records are three segments: the first two sealed by a rotation,
    // the last sealed by the close.
    const sealed = try ws.read(try ws.index(1));
    const active = try ws.read(try ws.index(11));
    for ([_]struct { base: u64, good: []const u8 }{ .{ .base = 1, .good = sealed }, .{ .base = 11, .good = active } }) |each| {
        const bad = try testing.allocator.dupe(u8, each.good);
        defer testing.allocator.free(bad);
        std.mem.writeInt(u64, bad[40..48], std.math.maxInt(u64), .little);
        try ws.write(try ws.index(each.base), bad);
    }

    const journal = try Journal.open(testing.allocator, io, ws.path, small(5, 1024));
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(12), try journal.lastSeq(io));
    try expect.equal(Bytes.fromRaw(0), (try journal.status(io)).dropped_bytes);
    // A seek into the segment whose index lied reads the records, and rebuilds
    // the index it did not trust.
    const walk = try journal.replay(io, Seq.fromRaw(2));
    defer walk.deinit(io);
    const record = (try walk.next(io)) orelse return error.TestExpectedRecord;
    try expect.equal(Seq.fromRaw(3), record.seq);
    try expect.equal(@as(?Seq, Seq.fromRaw(1)), try journal.seqAtOrAfter(io, .fromRaw(1)));
    try testing.expectEqualStrings(sealed, try ws.read(try ws.index(1)));
}

test "an index whose last entry lies past its segment is a stale cache, not a crash" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const options: Journal.Options = .{ .sync = .never, .index_interval_bytes = Bytes.fromRaw(0) };
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        for (1..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    // One entry per record, the last of them moved beyond the end of the
    // segment, and the checksum over the entries made to agree: every check the
    // header can make passes.
    const good = try ws.read(try ws.index(1));
    const bad = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(bad);
    try expect.equal(@as(usize, 96 + 3 * 24), bad.len);
    std.mem.writeInt(u64, bad[96 + 2 * 24 + 8 ..][0..8], 1 << 40, .little);
    sealIndexBytes(bad);
    try ws.write(try ws.index(1), bad);

    const journal = try Journal.open(testing.allocator, io, ws.path, options);
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(4), (try journal.append(io, .fromRaw(4), created(4, "after"), .{})).seq);
    try expect.equal(Records.fromRaw(4), try journal.verify(io));
}

test "a preallocation as large as a number can be reserves up to the segment limit" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const options: Journal.Options = .{
        .sync = .never,
        .preallocate_bytes = Bytes.fromRaw(std.math.maxInt(u64)),
        .max_segment_bytes = Bytes.fromRaw(4096),
    };
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
        _ = try journal.append(io, .fromRaw(2), created(2, "two"), .{});
        // Reserved to the limit and no further: the zeros are the segment's
        // whole allowance.
        try expect.equal(@as(usize, 4096), (try ws.read(try ws.segment(1))).len);
    }
    // A close cuts the reservation back to the records.
    const journal = try Journal.open(testing.allocator, io, ws.path, options);
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
    try expect.equal(Records.fromRaw(2), try journal.verify(io));
}

test "a file named like a segment but past the last sequence number is not one" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(5, 1024));
        defer journal.deinit(io);
        for (1..3) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }
    // Twenty digits fit the name's width, and neither is a number a record can
    // carry: one is the first above an i64, the other the largest u64.
    try ws.write(try ws.sub("09223372036854775808.log"), "not a segment\n");
    try ws.write(try ws.sub("18446744073709551615.log"), "not a segment\n");

    const journal = try Journal.open(testing.allocator, io, ws.path, small(5, 1024));
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
    try expect.equal(@as(usize, 1), try journal.segmentCount(io));
    try expect.equal(Records.fromRaw(2), try journal.verify(io));
}

//========================================================================
// Lookup by time.
//========================================================================

test "seqAtOrAfter finds the first record at or after a moment" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
        defer journal.deinit(io);

        // An empty log has nothing at any moment.
        try expect.equal(@as(?Seq, null), try journal.seqAtOrAfter(io, .fromRaw(0)));

        // Nine records at 100, 200, ... 900, over three segments.
        for (1..10) |i| _ = try journal.append(io, .fromRaw(@intCast(i * 100)), created(@intCast(i), "n"), .{});
        try expect.equal(@as(usize, 3), (try journal.segmentCount(io)));

        // Before everything, exactly on a record, and between two of them.
        try expect.equal(@as(?Seq, Seq.fromRaw(1)), try journal.seqAtOrAfter(io, .fromRaw(std.math.minInt(i64))));
        try expect.equal(@as(?Seq, Seq.fromRaw(1)), try journal.seqAtOrAfter(io, .fromRaw(100)));
        try expect.equal(@as(?Seq, Seq.fromRaw(2)), try journal.seqAtOrAfter(io, .fromRaw(101)));
        try expect.equal(@as(?Seq, Seq.fromRaw(5)), try journal.seqAtOrAfter(io, .fromRaw(500)));
        try expect.equal(@as(?Seq, Seq.fromRaw(9)), try journal.seqAtOrAfter(io, .fromRaw(900)));

        // Past the newest record there is nothing yet -- not record nine.
        try expect.equal(@as(?Seq, null), try journal.seqAtOrAfter(io, .fromRaw(901)));
        try expect.equal(@as(?Seq, null), try journal.seqAtOrAfter(io, .fromRaw(std.math.maxInt(i64))));
    }

    // The answer survives a reopen, where the timestamps of the sealed
    // segments come back from their index headers rather than from appends.
    const reopened = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer reopened.deinit(io);
    try expect.equal(@as(?Seq, Seq.fromRaw(4)), try reopened.seqAtOrAfter(io, .fromRaw(350)));
    try expect.equal(@as(?Seq, Seq.fromRaw(9)), try reopened.seqAtOrAfter(io, .fromRaw(850)));
    try expect.equal(@as(?Seq, null), try reopened.seqAtOrAfter(io, .fromRaw(901)));
}

test "an out-of-order timestamp is found, not assumed away" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
    defer journal.deinit(io);

    // Nothing makes a caller pass its timestamps in order, so nothing here
    // bisects: record 2 is older than record 1, and record 5 is older than
    // everything before it.
    const stamps = [_]i64{ 500, 100, 600, 700, 50, 800 };
    for (stamps, 1..) |at, i| _ = try journal.append(io, .fromRaw(at), created(@intCast(i), "n"), .{});

    // The lowest sequence number whose `at` reaches the moment -- which for 50
    // is record 5, sitting in the middle of the log.
    try expect.equal(@as(?Seq, Seq.fromRaw(1)), try journal.seqAtOrAfter(io, .fromRaw(50)));
    try expect.equal(@as(?Seq, Seq.fromRaw(1)), try journal.seqAtOrAfter(io, .fromRaw(500)));
    try expect.equal(@as(?Seq, Seq.fromRaw(3)), try journal.seqAtOrAfter(io, .fromRaw(501)));
    try expect.equal(@as(?Seq, Seq.fromRaw(6)), try journal.seqAtOrAfter(io, .fromRaw(750)));
    try expect.equal(@as(?Seq, null), try journal.seqAtOrAfter(io, .fromRaw(801)));
    // Record 5, at 50, is the oldest moment in the log and sits in the middle
    // of it. Asking for 750 still answers 6 and not 5, and asking for 801
    // still answers nothing, both of which a search that assumed the stamps
    // rose with the sequence could get wrong.
    try expect.equal(@as(?Seq, Seq.fromRaw(4)), try journal.seqAtOrAfter(io, .fromRaw(700)));

    // A negative timestamp is a timestamp.
    var back = try Workspace.init("back");
    defer back.deinit();
    const earlier = try Journal.open(testing.allocator, io, back.path, small(2, 1024));
    defer earlier.deinit(io);
    for ([_]i64{ -500, -100, -900 }, 1..) |at, i| {
        _ = try earlier.append(io, .fromRaw(at), created(@intCast(i), "n"), .{});
    }
    try expect.equal(@as(?Seq, Seq.fromRaw(1)), try earlier.seqAtOrAfter(io, .fromRaw(-1_000)));
    try expect.equal(@as(?Seq, Seq.fromRaw(1)), try earlier.seqAtOrAfter(io, .fromRaw(-500)));
    try expect.equal(@as(?Seq, Seq.fromRaw(2)), try earlier.seqAtOrAfter(io, .fromRaw(-499)));
    try expect.equal(@as(?Seq, null), try earlier.seqAtOrAfter(io, .fromRaw(0)));
}

test "a lookup by time rebuilds a stale index and reads the rest from it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
        defer journal.deinit(io);
        for (1..13) |i| _ = try journal.append(io, .fromRaw(@intCast(i * 10)), created(@intCast(i), "n"), .{});
    }

    // One index gone, one in the older format, one full of nonsense: none of
    // them is an answer, and all of them are rebuilt on the way past.
    try ws.root.deleteFile(io, try ws.index(1));
    try ws.write(try ws.index(5), "chridx\x02\n" ++ @as([24]u8, @splat(0)));
    try ws.write(try ws.index(9), "not an index");

    const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1));
    defer journal.deinit(io);
    try expect.equal(@as(?Seq, Seq.fromRaw(3)), try journal.seqAtOrAfter(io, .fromRaw(25)));
    try expect.equal(@as(?Seq, Seq.fromRaw(7)), try journal.seqAtOrAfter(io, .fromRaw(65)));
    try expect.equal(@as(?Seq, Seq.fromRaw(11)), try journal.seqAtOrAfter(io, .fromRaw(105)));

    // The two sealed ones now describe their segments in the current format,
    // timestamps and all. The newest is the active segment, whose index is
    // not sealed until it is rotated away from or the journal is closed.
    for ([_]u64{ 1, 5 }) |base| {
        const bytes = try ws.read(try ws.index(base));
        try testing.expectEqualStrings("chridx\x04\n", bytes[0..8]);
        try expect.equal(@as(usize, 96 + 24), bytes.len);
        try expect.equal(@as(i64, @intCast(base * 10)), std.mem.readInt(i64, bytes[16..24], .little));
        try expect.equal(@as(i64, @intCast((base + 3) * 10)), std.mem.readInt(i64, bytes[24..32], .little));
    }

    // A reader cannot write an index, and answers anyway.
    const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read, .tail_records = Records.fromRaw(4) });
    defer reader.deinit(io);
    try ws.write(try ws.index(1), "gone again");
    try expect.equal(@as(?Seq, Seq.fromRaw(3)), try reader.seqAtOrAfter(io, .fromRaw(25)));
    try testing.expectEqualStrings("gone again", try ws.read(try ws.index(1)));
}

test "a lookup that builds a sealed segment's index leaves the newest segment's as it was" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var options = small(4, 1);
    options.index_interval_bytes = Bytes.fromRaw(0);
    // Segment 1's records are long, so that an offset of theirs is past the
    // end of the newest segment.
    const long: [2000]u8 = @splat('n');
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        for (1..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i * 10)), created(@intCast(i), if (i < 5) &long else "n"), .{});
    }
    try ws.root.deleteFile(io, try ws.index(1));

    const journal = try Journal.open(testing.allocator, io, ws.path, options);
    defer journal.deinit(io);
    // Segment 9 starts here, and its index's entries are not written yet.
    for (6..12) |i| _ = try journal.append(io, .fromRaw(@intCast(i * 10)), created(@intCast(i), "n"), .{});
    try testing.expect(!ws.exists(try ws.index(1)));
    try expect.equal(@as(?Seq, Seq.fromRaw(2)), try journal.seqAtOrAfter(io, .fromRaw(20)));
    try testing.expect(ws.exists(try ws.index(1)));

    for (8..11) |cursor| {
        const walk = try journal.replay(io, Seq.fromRaw(cursor));
        defer walk.deinit(io);
        for (cursor + 1..12) |seq| {
            const record = (try walk.next(io)) orelse return error.TestExpectedRecord;
            try expect.equal(Seq.fromRaw(seq), record.seq);
        }
        try testing.expect(try walk.next(io) == null);
    }
}

test "a record with no timestamp is named rather than stepped over" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // A hand-written record with no `at`, in a sealed segment, in a journal
    // whose tail does not reach back far enough to have read it. Every path
    // that does read one refuses it as `CorruptRecord` already; this is the
    // one that goes looking for records it has not parsed.
    var untimed: Handwritten = try .init(1, 1);
    defer untimed.deinit();
    try untimed.record(1, 10, 1,
        \\{"removed":{"id":1}}
    );
    // The second carries no `at` at all, so it is written out rather than
    // composed: nothing this package writes looks like this.
    try untimed.raw("{\"seq\":2,\"v\":1,\"p\":0,\"ev\":{\"removed\":{\"id\":2}},\"c\":0}\n");
    untimed.link = 0;
    try untimed.record(3, 30, 1,
        \\{"removed":{"id":3}}
    );
    try ws.write(try ws.segment(1), untimed.written());
    try ws.writeRecords(4, untimed.link, &.{.{ .seq = 4, .at = 40, .ev =
        \\{"removed":{"id":4}}
    }});

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .tail_records = Records.fromRaw(0) });
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(4), try journal.lastSeq(io));

    // The segment holding it has no range to skip by, so the lookup goes into
    // it and says what it found rather than stepping over the record.
    try expect.failure(error.CorruptRecord, journal.seqAtOrAfter(io, .fromRaw(25)));
    // And the segment after it still answers, because the refusal is about
    // one segment and not about the log.
    try expect.equal(@as(?Seq, Seq.fromRaw(1)), try journal.seqAtOrAfter(io, .fromRaw(5)));
}

test "a lookup by time halves the index when the timestamps rise" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // One sealed segment with an entry per record, so there is something to
    // halve: the entries are what a lookup by time reads.
    const count = 4_000;
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{
            .sync = .never,
            .index_interval_bytes = Bytes.fromRaw(0),
            .max_segment_records = Records.fromRaw(count),
        });
        defer journal.deinit(io);
        for (1..count + 1) |i| _ = try journal.append(io, .fromRaw(@intCast(i * 10)), created(@intCast(i), "n"), .{});
        // One more, to seal the segment above by rotating away from it.
        _ = try journal.append(io, .fromRaw((count + 1) * 10), created(1, "n"), .{});
    }

    const journal = try Journal.open(testing.allocator, io, ws.path, .{
        .sync = .never,
        .index_interval_bytes = Bytes.fromRaw(0),
        .max_segment_records = Records.fromRaw(count),
        .tail_records = Records.fromRaw(1),
    });
    defer journal.deinit(io);

    const before = quiescent(journal).log.index_reads;
    try expect.equal(@as(?Seq, Seq.fromRaw(3_000)), try journal.seqAtOrAfter(io, .fromRaw(30_000)));
    const read = quiescent(journal).log.index_reads - before;
    // Halving four thousand entries is twelve reads and a bit, not four
    // thousand. The budget is loose enough not to be a transcription of the
    // implementation and tight enough to fail if the bisection goes.
    try testing.expect(read <= 20);

    // The timestamps rose, which is what the index header says and what the
    // lookup relied on.
    const bytes = try ws.read(try ws.index(1));
    try expect.equal(@as(u32, 1), std.mem.readInt(u32, bytes[52..56], .little));
}

test "a reader's lookup by time answers with a record the reader knows" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const writer = try Journal.open(testing.allocator, io, ws.path, .{});
    defer writer.deinit(io);
    _ = try writer.append(io, .fromRaw(10), created(1, "n"), .{});
    _ = try writer.append(io, .fromRaw(30), created(2, "n"), .{});
    const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read });
    defer reader.deinit(io);
    // A third record, in the file the reader has open, whose time is between the two.
    _ = try writer.append(io, .fromRaw(15), created(3, "n"), .{});

    try expect.equal(@as(?Seq, Seq.fromRaw(1)), try reader.seqAtOrBefore(io, .fromRaw(20)));
    try expect.equal(@as(?Seq, Seq.fromRaw(2)), try reader.seqAtOrAfter(io, .fromRaw(15)));
    try expect.equal(Seq.fromRaw(2), try reader.lastSeq(io));
    try reader.refresh(io);
    try expect.equal(@as(?Seq, Seq.fromRaw(3)), try reader.seqAtOrBefore(io, .fromRaw(20)));
}

test "seqAtOrBefore finds the last record at or before a moment" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
        defer journal.deinit(io);

        // An empty log has nothing at any moment.
        try expect.equal(@as(?Seq, null), try journal.seqAtOrBefore(io, .fromRaw(0)));

        // Nine records at 100, 200, ... 900, over three segments.
        for (1..10) |i| _ = try journal.append(io, .fromRaw(@intCast(i * 100)), created(@intCast(i), "n"), .{});

        // Before everything there is nothing, not record one.
        try expect.equal(@as(?Seq, null), try journal.seqAtOrBefore(io, .fromRaw(std.math.minInt(i64))));
        try expect.equal(@as(?Seq, null), try journal.seqAtOrBefore(io, .fromRaw(99)));
        // Exactly on a record, and between two of them.
        try expect.equal(@as(?Seq, Seq.fromRaw(1)), try journal.seqAtOrBefore(io, .fromRaw(100)));
        try expect.equal(@as(?Seq, Seq.fromRaw(1)), try journal.seqAtOrBefore(io, .fromRaw(199)));
        try expect.equal(@as(?Seq, Seq.fromRaw(5)), try journal.seqAtOrBefore(io, .fromRaw(500)));
        try expect.equal(@as(?Seq, Seq.fromRaw(8)), try journal.seqAtOrBefore(io, .fromRaw(899)));
        // At and past the newest record, the newest.
        try expect.equal(@as(?Seq, Seq.fromRaw(9)), try journal.seqAtOrBefore(io, .fromRaw(900)));
        try expect.equal(@as(?Seq, Seq.fromRaw(9)), try journal.seqAtOrBefore(io, .fromRaw(std.math.maxInt(i64))));
    }

    // The answer survives a reopen, where the timestamps of the sealed
    // segments come back from their index headers rather than from appends.
    const reopened = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer reopened.deinit(io);
    try expect.equal(@as(?Seq, Seq.fromRaw(3)), try reopened.seqAtOrBefore(io, .fromRaw(350)));
    try expect.equal(@as(?Seq, Seq.fromRaw(8)), try reopened.seqAtOrBefore(io, .fromRaw(850)));
    try expect.equal(@as(?Seq, null), try reopened.seqAtOrBefore(io, .fromRaw(99)));
}

test "seqAtOrBefore answers the newest record at or before a moment when the timestamps do not rise" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
    defer journal.deinit(io);

    // Record 2 is older than record 1, and record 5 is older than everything
    // before it, so a record with a later `at` sits below most answers.
    const stamps = [_]i64{ 500, 100, 600, 700, 50, 800 };
    for (stamps, 1..) |at, i| _ = try journal.append(io, .fromRaw(at), created(@intCast(i), "n"), .{});

    try expect.equal(@as(?Seq, null), try journal.seqAtOrBefore(io, .fromRaw(49)));
    // Record 5, at 50, is the newest record at or before every moment from 50
    // to 799: a search that assumed the stamps rose would answer 1, 2, 3 or 4.
    try expect.equal(@as(?Seq, Seq.fromRaw(5)), try journal.seqAtOrBefore(io, .fromRaw(50)));
    try expect.equal(@as(?Seq, Seq.fromRaw(5)), try journal.seqAtOrBefore(io, .fromRaw(100)));
    try expect.equal(@as(?Seq, Seq.fromRaw(5)), try journal.seqAtOrBefore(io, .fromRaw(700)));
    try expect.equal(@as(?Seq, Seq.fromRaw(6)), try journal.seqAtOrBefore(io, .fromRaw(800)));

    // A negative timestamp is a timestamp.
    var back = try Workspace.init("back");
    defer back.deinit();
    const earlier = try Journal.open(testing.allocator, io, back.path, small(2, 1024));
    defer earlier.deinit(io);
    for ([_]i64{ -500, -100, -900 }, 1..) |at, i| {
        _ = try earlier.append(io, .fromRaw(at), created(@intCast(i), "n"), .{});
    }
    try expect.equal(@as(?Seq, null), try earlier.seqAtOrBefore(io, .fromRaw(-1_000)));
    try expect.equal(@as(?Seq, Seq.fromRaw(3)), try earlier.seqAtOrBefore(io, .fromRaw(-900)));
    try expect.equal(@as(?Seq, Seq.fromRaw(3)), try earlier.seqAtOrBefore(io, .fromRaw(-101)));
    try expect.equal(@as(?Seq, Seq.fromRaw(3)), try earlier.seqAtOrBefore(io, .fromRaw(0)));
}

test "seqAtOrBefore equals the newest record at or before the moment, read from every record" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // Timestamps that mostly rise and sometimes jump back, over segments of
    // four records with an index entry every 64 bytes, so every path is taken:
    // segments skipped whole, a segment's last record, a rising segment's
    // index halved and its run walked, a falling one walked, the active one.
    var prng: std.Random.DefaultPrng = .init(0x7365_7142_6566);
    const random = prng.random();
    const count = 41;
    var stamps: [count]i64 = undefined;
    var clock: i64 = 0;
    for (&stamps) |*at| {
        clock += random.intRangeAtMost(i64, 1, 30);
        at.* = if (random.uintLessThan(u8, 5) == 0) clock - random.intRangeAtMost(i64, 0, 200) else clock;
    }
    const options: Journal.Options = .{ .sync = .never, .max_segment_records = Records.fromRaw(4), .index_interval_bytes = Bytes.fromRaw(64), .tail_records = Records.fromRaw(2) };
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        for (stamps, 1..) |at, i| _ = try journal.append(io, .fromRaw(at), created(@intCast(i), "n"), .{});
        try expectEveryMoment(journal, &stamps);
    }
    const reopened = try Journal.open(testing.allocator, io, ws.path, options);
    defer reopened.deinit(io);
    try expectEveryMoment(reopened, &stamps);
}

fn expectEveryMoment(journal: *Journal, stamps: []const i64) !void {
    var want: i64 = -250;
    const last = stamps[stamps.len - 1] + 5;
    while (want <= last) : (want += 1) {
        var expected: ?Seq = null;
        for (stamps, 1..) |at, i| if (at <= want) {
            expected = Seq.fromRaw(i);
        };
        try expect.equal(expected, try journal.seqAtOrBefore(testing.io, .fromRaw(want)));
    }
}

/// Every record `replayBetween(lo, hi)` hands on, in order, against the
/// records of `stamps` whose `at` is in the window, read from every record.
fn expectWindow(journal: *Journal, stamps: []const i64, lo: i64, hi: i64) !void {
    var expected: std.ArrayList(Seq) = .empty;
    defer expected.deinit(testing.allocator);
    for (stamps, 1..) |at, i| if (lo <= at and at <= hi) try expected.append(testing.allocator, Seq.fromRaw(i));
    const walk = try journal.replayBetween(testing.io, .fromRaw(lo), .fromRaw(hi));
    defer walk.deinit(testing.io);
    var handed: std.ArrayList(Seq) = .empty;
    defer handed.deinit(testing.allocator);
    while (try walk.next(testing.io)) |record| try handed.append(testing.allocator, record.seq);
    try expect.equalSlices(Seq, expected.items, handed.items);
}

test "replayBetween hands on the records whose at is in the window, read from every record" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // As seqAtOrBefore's model: timestamps that mostly rise and sometimes jump
    // back, over segments of four records, so a window's records lie across
    // segments, below records outside it, and in the active segment.
    var prng: std.Random.DefaultPrng = .init(0x6265_7477_6565_6e00);
    const random = prng.random();
    const count = 41;
    var stamps: [count]i64 = undefined;
    var clock: i64 = 0;
    for (&stamps) |*at| {
        clock += random.intRangeAtMost(i64, 1, 30);
        at.* = if (random.uintLessThan(u8, 5) == 0) clock - random.intRangeAtMost(i64, 0, 200) else clock;
    }
    const options: Journal.Options = .{ .sync = .never, .max_segment_records = Records.fromRaw(4), .index_interval_bytes = Bytes.fromRaw(64), .tail_records = Records.fromRaw(2) };
    const last = stamps[count - 1];
    // The edges: the whole log, a single moment, nothing before it, nothing
    // after it, and a window whose low end is above its high end.
    const edges = [_][2]i64{ .{ -1_000, last + 1_000 }, .{ stamps[7], stamps[7] }, .{ -1_000, -1 }, .{ last + 1, last + 1_000 }, .{ 300, 200 } };
    var windows: [300][2]i64 = undefined;
    for (&windows) |*window| {
        const lo = random.intRangeAtMost(i64, -250, last + 5);
        window.* = .{ lo, lo + random.intRangeAtMost(i64, 0, 400) };
    }
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        for (stamps, 1..) |at, i| _ = try journal.append(io, .fromRaw(at), created(@intCast(i), "n"), .{});
        for (edges ++ windows) |window| try expectWindow(journal, &stamps, window[0], window[1]);
    }
    // Reopened, the sealed segments' times come from their index headers;
    // read-only, the newest segment is read past the inventory, never left
    // out or left early, since a writer may add to it.
    for ([_]chronicle.Access{ .write, .read }) |access| {
        var reopened_options = options;
        reopened_options.access = access;
        const reopened = try Journal.open(testing.allocator, io, ws.path, reopened_options);
        defer reopened.deinit(io);
        for (edges ++ windows) |window| try expectWindow(reopened, &stamps, window[0], window[1]);
    }
}

test "replayBetween over rising times opens no segment past the window and reads nothing after its first record past hi" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const options: Journal.Options = .{ .sync = .never, .max_segment_records = Records.fromRaw(4), .index_interval_bytes = Bytes.fromRaw(64), .tail_records = Records.fromRaw(2) };
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        // Forty records at 10, 20, ... 400, over ten segments of four.
        for (1..41) |i| _ = try journal.append(io, .fromRaw(@intCast(i * 10)), created(@intCast(i), "n"), .{});
    }
    const journal = try Journal.open(testing.allocator, io, ws.path, options);
    defer journal.deinit(io);
    // Every segment file the walk opens, by its base.
    const Opens = struct {
        bases: std.ArrayList(u64) = .empty,

        const Layer = shakedown.Layer(@This(), .{ .dirOpenFile = open });

        fn open(u: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            const layer = Layer.of(u);
            if (std.mem.endsWith(u8, path, chronicle.segment_extension)) {
                const base = std.fmt.parseInt(u64, path[0 .. path.len - chronicle.segment_extension.len], 10) catch 0;
                layer.state.bases.append(testing.allocator, base) catch return error.SystemResources;
            }
            return layer.base.vtable.dirOpenFile(layer.base.userdata, dir, path, opts);
        }
    };
    var opens: Opens.Layer = .init(io, .{});
    defer opens.state.bases.deinit(testing.allocator);
    // The walk's reads alone: the seek before it (`seqAtOrAfter`) is given
    // the plain Io, and opens what it opens to find the first record.
    // [125, 205]: records 13 to 20, the segments based at 13 and 17 whole.
    // The next, from 21 at 210, is past the window by its times and is left
    // out unopened, and every one after it.
    {
        const walk = try journal.replayBetween(io, .fromRaw(125), .fromRaw(205));
        defer walk.deinit(opens.io());
        var seq: u64 = 13;
        while (try walk.next(opens.io())) |record| : (seq += 1) try expect.equal(Seq.fromRaw(seq), record.seq);
        try expect.equal(@as(u64, 21), seq);
        try expect.equalSlices(u64, &.{ 13, 17 }, opens.state.bases.items);
        try expect.equal(Seq.fromRaw(20), walk.position().cursor);
    }
    // [135, 195]: the window ends inside a segment, at 19 (190); 20 at 200
    // is past it, and nothing after it is read, the rest of the log unopened.
    opens.state.bases.clearRetainingCapacity();
    {
        const walk = try journal.replayBetween(io, .fromRaw(135), .fromRaw(195));
        defer walk.deinit(opens.io());
        var seq: u64 = 14;
        while (try walk.next(opens.io())) |record| : (seq += 1) try expect.equal(Seq.fromRaw(seq), record.seq);
        try expect.equal(@as(u64, 20), seq);
        try expect.equalSlices(u64, &.{ 13, 17 }, opens.state.bases.items);
        try expect.equal(Seq.fromRaw(20), walk.position().cursor);
    }
}

test "seqAtOrBefore rebuilds a stale index and halves it when the timestamps rise" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const count = 4_000;
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{
            .sync = .never,
            .index_interval_bytes = Bytes.fromRaw(0),
            .max_segment_records = Records.fromRaw(count),
        });
        defer journal.deinit(io);
        for (1..count + 1) |i| _ = try journal.append(io, .fromRaw(@intCast(i * 10)), created(@intCast(i), "n"), .{});
        // One more, to seal the segment above by rotating away from it.
        _ = try journal.append(io, .fromRaw((count + 1) * 10), created(1, "n"), .{});
    }
    // The sealed segment's index gone: the lookup builds it on the way.
    try ws.root.deleteFile(io, try ws.index(1));

    const journal = try Journal.open(testing.allocator, io, ws.path, .{
        .sync = .never,
        .index_interval_bytes = Bytes.fromRaw(0),
        .max_segment_records = Records.fromRaw(count),
        .tail_records = Records.fromRaw(1),
    });
    defer journal.deinit(io);
    try expect.equal(@as(?Seq, Seq.fromRaw(2_999)), try journal.seqAtOrBefore(io, .fromRaw(29_995)));

    // Rebuilt, the index is halved: a dozen reads and a bit, not four thousand.
    const before = quiescent(journal).log.index_reads;
    try expect.equal(@as(?Seq, Seq.fromRaw(3_000)), try journal.seqAtOrBefore(io, .fromRaw(30_005)));
    try testing.expect(quiescent(journal).log.index_reads - before <= 20);
}

test "seqAtOrBefore names a record with no timestamp rather than stepping over it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    var untimed: Handwritten = try .init(1, 1);
    defer untimed.deinit();
    try untimed.record(1, 10, 1,
        \\{"removed":{"id":1}}
    );
    try untimed.raw("{\"seq\":2,\"v\":1,\"p\":0,\"ev\":{\"removed\":{\"id\":2}},\"c\":0}\n");
    untimed.link = 0;
    try untimed.record(3, 30, 1,
        \\{"removed":{"id":3}}
    );
    try ws.write(try ws.segment(1), untimed.written());
    try ws.writeRecords(4, untimed.link, &.{.{ .seq = 4, .at = 40, .ev =
        \\{"removed":{"id":4}}
    }});

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .tail_records = Records.fromRaw(0) });
    defer journal.deinit(io);

    // The newest segment answers when it can, without the one before it.
    try expect.equal(@as(?Seq, Seq.fromRaw(4)), try journal.seqAtOrBefore(io, .fromRaw(45)));
    // Below its lowest, the lookup goes into the segment holding the untimed
    // record and says what it found.
    try expect.failure(error.CorruptRecord, journal.seqAtOrBefore(io, .fromRaw(35)));
}

/// How many entries the index of a segment has: one for its first record, and
/// one for each that starts `interval` bytes or more after the last with one.
fn indexEntries(segment_bytes: []const u8, interval: u64) u64 {
    var at: usize = segment_bytes.len - @as(usize, @intCast(recordBytes(segment_bytes)));
    var entries: u64 = 0;
    var last: usize = 0;
    while (std.mem.findScalarPos(u8, segment_bytes, at, '\n')) |newline| : (at = newline + 1) {
        if (entries != 0 and at - last < interval) continue;
        entries += 1;
        last = at;
    }
    return entries;
}

test "an index has one entry per interval of its segment, or one per record" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const count = 20_000;

    for ([_]u64{ 0, 4096 }) |interval| {
        var each = try Workspace.init("log");
        defer each.deinit();
        var gpa = fixtureAllocator();
        defer expectNoLeak(&gpa);
        const journal = try Journal.open(gpa.allocator(), io, each.path, .{
            .sync = .never,
            .index_interval_bytes = Bytes.fromRaw(interval),
            .tail_records = Records.fromRaw(1),
            .max_segment_bytes = Bytes.fromRaw(1 << 30),
        });
        defer journal.deinit(io);
        try fill(io, journal, 1, count, "n");
        try expect.equal(@as(usize, 1), (try journal.segmentCount(io)));

        // Whatever the index holds, a seek lands on the record asked for:
        // with one entry per interval the walk starts at the entry before it
        // and steps over what is in between.
        var cursor: u64 = 0;
        while (cursor < count) : (cursor += 1) {
            const walk = try journal.replay(io, Seq.fromRaw(cursor));
            defer walk.deinit(io);
            const record = (try walk.next(io)) orelse return error.TestExpectedRecord;
            try expect.equal(Seq.fromRaw(cursor + 1), record.seq);
        }

        const active = &quiescent(journal).log.active.?;
        try active.writer.interface.flush();
        try active.index_writer.interface.flush();
        const segment = try each.read(try each.segment(1));
        const entries = indexEntries(segment, interval);
        // A header of 96 bytes, and 24 for each entry.
        try expect.equal(96 + 24 * entries, @as(u64, (try each.read(try each.index(1))).len));
        if (interval == 0) {
            try expect.equal(@as(u64, count), entries);
        } else {
            try testing.expect(entries <= recordBytes(segment) / interval + 1);
        }
    }
}

//========================================================================
// Snapshots, compaction and retention.
//========================================================================

test "a snapshot plus the records after it folds to the whole log" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    var whole: Registry = .{};
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
        defer journal.deinit(io);
        try journal.subscribe(io, &.{&whole.sink}, chronicle.beginning);
        for (1..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

        // Halfway through, write the fold out and drop what it already covers.
        var half: Registry = .{};
        try journal.subscribe(io, &.{&half.sink}, Seq.fromRaw(0));
        try journal.snapshot(io, std.mem.asBytes(&half.totals));
        try journal.compact(io, try journal.lastSeq(io));

        for (11..16) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer reopened.deinit(io);

    const snapshot = (try reopened.loadSnapshot(testing.allocator, io)) orelse return error.TestExpectedSnapshot;
    defer snapshot.deinit();
    try expect.equal(Seq.fromRaw(10), snapshot.seq);
    var restored: Registry = .{ .totals = std.mem.bytesToValue(Registry.Totals, snapshot.state[0..@sizeOf(Registry.Totals)]) };
    try reopened.subscribe(io, &.{&restored.sink}, snapshot.seq);

    try expect.equal(whole.totals, restored.totals);
    try expect.equal(Seq.fromRaw(15), try reopened.lastSeq(io));
}

test "a fold restored to a cursor older than the log's history is told" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer journal.deinit(io);
    for (1..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    _ = try journal.dropSegmentsBefore(io, Seq.fromRaw(6));
    try expect.equal(Seq.fromRaw(7), try journal.oldestSeq(io));

    var stale: Sequenced = .{ .last = 2 };
    try expect.failure(error.HistoryDropped, journal.subscribe(io, &.{&stale.sink}, Seq.fromRaw(2)));
    try expect.equal(@as(u64, 0), stale.seen);
    // Nothing was registered: an append reaches no sink.
    _ = try journal.append(io, .fromRaw(11), created(11, "n"), .{});
    try expect.equal(@as(u64, 0), stale.seen);

    // From just before the oldest record, nothing is missed.
    var exact: Sequenced = .{ .last = 6 };
    try journal.subscribe(io, &.{&exact.sink}, Seq.fromRaw(6));
    try testing.expect(exact.ok);
    try expect.equal(@as(u64, 11), exact.last);
    // And an empty fold is told that the start is gone, unless it asks for
    // what is left.
    var everything: Registry = .{};
    try expect.failure(error.HistoryDropped, journal.subscribe(io, &.{&everything.sink}, chronicle.beginning));
    try expect.equal(@as(u32, 0), everything.totals.events);
    try journal.subscribe(io, &.{&everything.sink}, try (try journal.oldestSeq(io)).predecessor());
    try expect.equal(@as(u32, 5), everything.totals.events);
}

test "a snapshot newer than a truncated log is not restored" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
        defer journal.deinit(io);
        for (1..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        try journal.snapshot(io, "state through ten");
        try journal.truncateAfter(io, Seq.fromRaw(5));
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(5), try reopened.lastSeq(io));
    try testing.expect((try reopened.loadSnapshot(testing.allocator, io)) == null);
}

test "a snapshot past a truncation is not restored over the history that replaced it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
        defer journal.deinit(io);
        for (1..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "old"), .{});
        try journal.snapshot(io, "state through ten (old history)");
        try journal.truncateAfter(io, Seq.fromRaw(5));
        // New records pass the snapshot's number again.
        for (6..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "new"), .{});
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(10), try reopened.lastSeq(io));
    try testing.expect((try reopened.loadSnapshot(testing.allocator, io)) == null);
}

test "a truncation that keeps a snapshot's records keeps the snapshot" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
        defer journal.deinit(io);
        for (1..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        try journal.snapshot(io, "state through five");
        for (6..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        try journal.truncateAfter(io, Seq.fromRaw(5));
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer reopened.deinit(io);
    const snapshot = (try reopened.loadSnapshot(testing.allocator, io)) orelse return error.TestExpectedSnapshot;
    defer snapshot.deinit();
    try expect.equal(Seq.fromRaw(5), snapshot.seq);
}

test "snapshot refuses a document larger than its read limit" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const options: Journal.Options = .{ .sync = .never, .max_snapshot_bytes = Bytes.fromRaw(64) };
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
        try journal.snapshot(io, "ok");
        try expect.failure(error.SnapshotTooLarge, journal.snapshot(io, &@as([64]u8, @splat('x'))));
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, options);
    defer reopened.deinit(io);
    const snapshot = (try reopened.loadSnapshot(testing.allocator, io)) orelse return error.TestExpectedSnapshot;
    defer snapshot.deinit();
    try testing.expectEqualStrings("ok", snapshot.state);
}

test "compact empties the log and the sequence still continues" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
        defer journal.deinit(io);
        for (1..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

        // A segment's name is the record that will go into it, so a log with
        // nothing in it still knows where it got to.
        try journal.compact(io, Seq.fromRaw(999));
        const copied_tail_21 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
        defer copied_tail_21.deinit();
        try expect.equal(@as(usize, 0), copied_tail_21.records().len);
        try expect.equal(@as(usize, 1), (try journal.segmentCount(io)));
        try expect.equal(Seq.fromRaw(5), try journal.lastSeq(io));
        const empty = try journal.stats(io);
        try expect.equal(Records.fromRaw(0), empty.records);
        try expect.equal(Seq.fromRaw(0), empty.oldest_seq);
        try expect.equal(Seq.fromRaw(0), empty.newest_seq);
        try expect.equal(Seq.fromRaw(6), (try journal.append(io, .fromRaw(6), created(6, "n"), .{})).seq);
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(6), try reopened.lastSeq(io));
    try expect.equal(Seq.fromRaw(7), (try reopened.append(io, .fromRaw(7), created(7, "n"), .{})).seq);
}

test "compact keeps the records after the cut, byte for byte" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
        defer journal.deinit(io);
        for (1..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        const copied_tail_22 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
        defer copied_tail_22.deinit();
        const kept = try ws.arena.allocator().dupe(u8, copied_tail_22.records()[6].bytes);

        try journal.compact(io, Seq.fromRaw(6));
        try expect.equal(Seq.fromRaw(7), (try journal.oldestSeq(io)));
        try expect.equal(Seq.fromRaw(10), try journal.lastSeq(io));
        const window = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
        defer window.deinit();
        try expect.equal(@as(usize, 4), window.records().len);
        try testing.expectEqualStrings(kept, window.records()[0].bytes);
        try testing.expect(!ws.exists(try ws.segment(1)));
        try testing.expect(ws.exists(try ws.segment(7)));

        // A cursor from before the cut gets what is left and says it is
        // partial.
        const copied_tail_24 = try journal.copySince(testing.allocator, io, Seq.fromRaw(1));
        defer copied_tail_24.deinit();
        try testing.expect(!copied_tail_24.complete());
        const copied_tail_25 = try journal.copySince(testing.allocator, io, Seq.fromRaw(7));
        defer copied_tail_25.deinit();
        try testing.expect(copied_tail_25.complete());
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer reopened.deinit(io);
    const copied_tail_26 = try reopened.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_26.deinit();
    try expect.equal(@as(usize, 4), copied_tail_26.records().len);
    try expect.equal(Seq.fromRaw(11), (try reopened.append(io, .fromRaw(11), created(11, "n"), .{})).seq);
}

test "compact can cut inside the segment being written to" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer journal.deinit(io);
    for (1..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    try expect.equal(@as(usize, 2), (try journal.segmentCount(io)));

    // The cut falls inside segment 4, which is the one open for appending: it
    // is let go of before the replacement is renamed over it, and picked up
    // again afterwards.
    try journal.compact(io, Seq.fromRaw(4));
    try expect.equal(@as(usize, 1), (try journal.segmentCount(io)));
    try expect.equal(Seq.fromRaw(5), (try journal.oldestSeq(io)));
    const copied_tail_27 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_27.deinit();
    try expect.equal(@as(usize, 1), copied_tail_27.records().len);
    try expect.equal(Seq.fromRaw(6), (try journal.append(io, .fromRaw(6), created(6, "n"), .{})).seq);
    try testing.expect(ws.exists(try ws.segment(5)));
    try testing.expect(!ws.exists(try ws.segment(1)));
    try expect.equal(@as(usize, 0), try ws.temporaries());
}

test "the tail gives way by bytes as well as by count" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, .{
        .sync = .never,
        .tail_records = Records.fromRaw(1_000),
        .tail_bytes = Bytes.fromRaw(512),
    });
    defer journal.deinit(io);

    const long = "a name long enough that a handful of these is already more than the tail may hold";
    for (1..41) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), long), .{});

    try testing.expect(quiescent(journal).tail.bytes <= 512);
    try testing.expect(quiescent(journal).tail.entries.items.len < 40);
    const copied_tail_28 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_28.deinit();
    try testing.expect(!copied_tail_28.complete());
    const copied_tail_29 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_29.deinit();
    const copied_tail_30 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_30.deinit();
    try expect.equal(Seq.fromRaw(40), copied_tail_29.records()[copied_tail_30.records().len - 1].seq);

    // Everything the tail let go of is still on the disk, in order.
    const walk = try journal.replay(io, Seq.fromRaw(0));
    defer walk.deinit(io);
    var seen: u64 = 0;
    while (try walk.next(io)) |record| {
        seen += 1;
        try expect.equal(Seq.fromRaw(seen), record.seq);
    }
    try expect.equal(@as(u64, 40), seen);
}

test "truncateAfter drops the records past the cut and hands the numbers back" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer journal.deinit(io);
    for (1..10) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    try expect.equal(@as(usize, 3), (try journal.segmentCount(io)));

    // A cut past the newest record is not a cut.
    try journal.truncateAfter(io, Seq.fromRaw(99));
    try expect.equal(Seq.fromRaw(9), try journal.lastSeq(io));

    // Inside a segment: the whole segments past it are unlinked, and the one
    // holding the cut is shortened to the record boundary.
    try journal.truncateAfter(io, Seq.fromRaw(5));
    try expect.equal(Seq.fromRaw(5), try journal.lastSeq(io));
    try expect.equal(@as(usize, 2), (try journal.segmentCount(io)));
    try testing.expect(!ws.exists(try ws.segment(7)));
    try expect.equal(Records.fromRaw(5), try journal.verify(io));

    // The number comes back, which is the one thing this call is for.
    try expect.equal(Seq.fromRaw(6), (try journal.append(io, .fromRaw(6), created(6, "again"), .{})).seq);

    // On a segment boundary nothing is rewritten, only unlinked.
    try journal.truncateAfter(io, Seq.fromRaw(3));
    try expect.equal(Seq.fromRaw(3), try journal.lastSeq(io));
    try expect.equal(@as(usize, 1), (try journal.segmentCount(io)));

    // To nothing, which leaves the sequence exactly where it was told to.
    try journal.truncateAfter(io, Seq.fromRaw(0));
    try expect.equal(Seq.fromRaw(0), try journal.lastSeq(io));
    const copied_tail_31 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_31.deinit();
    try expect.equal(@as(usize, 0), copied_tail_31.records().len);
    try expect.equal(Seq.fromRaw(1), (try journal.append(io, .fromRaw(1), created(1, "from the top"), .{})).seq);

    // And below the oldest record the log still holds there is nothing to
    // truncate to, because the history it would claim has been dropped.
    for (2..8) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    _ = try journal.dropSegmentsBefore(io, Seq.fromRaw(3));
    try expect.failure(error.SeqTooOld, journal.truncateAfter(io, Seq.fromRaw(1)));
}

test "a compaction interrupted after its rename leaves a segment the next open removes" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
        defer journal.deinit(io);
        for (1..9) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    // What the disk holds between the rename and the unlink: the replacement
    // for records 3..4, and the segment it replaces, still there.
    const whole = try ws.read(try ws.segment(1));
    const cut = std.mem.findPos(u8, whole, 0, "{\"seq\":3").?;
    const link = try backLinkOf(whole[cut..]);
    var replacement: Handwritten = try .initStart(3, link);
    defer replacement.deinit();
    try replacement.raw(whole[cut..]);
    try ws.write(try ws.segment(3), replacement.written());

    const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer journal.deinit(io);
    try testing.expect(!ws.exists(try ws.segment(1)));
    try expect.equal(Seq.fromRaw(3), (try journal.oldestSeq(io)));
    try expect.equal(Seq.fromRaw(8), try journal.lastSeq(io));
    const copied_tail_32 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_32.deinit();
    try expect.equal(@as(usize, 6), copied_tail_32.records().len);
}

test "a compaction interrupted after its rename takes the older segments with it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
        defer journal.deinit(io);
        for (1..13) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        try expect.equal(@as(usize, 3), (try journal.segmentCount(io)));
    }

    // A compaction keeping the records after 9 renamed its rewrite of the
    // third segment into place and was killed before any unlink: the two
    // whole segments before the cut still stand, and so does the one the
    // rewrite replaced. The crash fuzz found this shape.
    const whole = try ws.read(try ws.segment(9));
    const cut = std.mem.findPos(u8, whole, 0, "{\"seq\":10").?;
    var replacement: Handwritten = try .initStart(10, try backLinkOf(whole[cut..]));
    defer replacement.deinit();
    try replacement.raw(whole[cut..]);
    try ws.write(try ws.segment(10), replacement.written());

    // A reader unlinks nothing and still reads what the compaction meant.
    {
        const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read });
        defer reader.deinit(io);
        try expect.equal(Seq.fromRaw(10), (try reader.oldestSeq(io)));
        try expect.equal(Seq.fromRaw(12), try reader.lastSeq(io));
        try expect.equal(Records.fromRaw(3), try reader.verify(io));
        try testing.expect(ws.exists(try ws.segment(1)));
    }

    // The writer finishes what the compaction started.
    const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer journal.deinit(io);
    for ([_]u64{ 1, 5, 9 }) |base| try testing.expect(!ws.exists(try ws.segment(base)));
    try expect.equal(Seq.fromRaw(10), (try journal.oldestSeq(io)));
    try expect.equal(Seq.fromRaw(12), try journal.lastSeq(io));
    try expect.equal(Records.fromRaw(3), try journal.verify(io));
    try expect.equal(Seq.fromRaw(13), (try journal.append(io, .fromRaw(13), created(13, "n"), .{})).seq);
}

test "a compaction that keeps nothing, cut short, leaves the records it had not dropped" {
    const io = testing.io;
    // The segments still there when the crash came: all of them, and the
    // newest of them alone.
    for ([_]u64{ 1, 3 }) |oldest| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
            defer journal.deinit(io);
            for (1..5) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        }
        const first = try ws.read(try ws.segment(1));
        const second = try ws.read(try ws.segment(3));
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
            defer journal.deinit(io);
            try journal.compact(io, Seq.fromRaw(4));
        }
        if (oldest == 1) try ws.write(try ws.segment(1), first);
        try ws.write(try ws.segment(3), second);

        const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(oldest), try journal.oldestSeq(io));
        try expect.equal(Seq.fromRaw(4), try journal.lastSeq(io));
        try expect.equal(Records.fromRaw(5 - oldest), try journal.verify(io));
        // Asked again, it finishes, and the chain goes on across it.
        try journal.compact(io, Seq.fromRaw(4));
        try testing.expect(!ws.exists(try ws.segment(1)));
        try testing.expect(!ws.exists(try ws.segment(3)));
        try expect.equal(Seq.fromRaw(5), (try journal.append(io, .fromRaw(5), created(5, "after"), .{})).seq);
        try expect.equal(Records.fromRaw(1), try journal.verify(io));
    }
}

test "an empty newest segment that does not link to the one before it is refused, and nothing goes" {
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var old: Handwritten = try .init(1, 17);
    defer old.deinit();
    for (1..5) |seq| try old.record(seq, @intCast(seq), 1,
        \\{"removed":{"id":1}}
    );
    try ws.write(try ws.segment(1), old.written());
    // What 0.11 left when a compaction that kept nothing was cut short, and
    // what a changed digit in a root leaves: they look the same.
    var empty: Handwritten = try .init(5, old.link +% 1);
    defer empty.deinit();
    try ws.write(try ws.segment(5), empty.written());
    try expectRefusedWhole(&ws, &.{ 1, 5 }, 1024, error.BrokenChain);
}

/// Change the last digit of the number `bytes` holds at `at` to another: the
/// same length and the same shape, and another value.
fn changeNumber(bytes: []u8, at: usize) void {
    var end = at;
    while (end < bytes.len and std.ascii.isDigit(bytes[end])) end += 1;
    const digit = &bytes[end - 1];
    digit.* = if (digit.* == '0') '1' else digit.* - 1;
}

/// Every way of opening the journal in `ws` answers `want`, and leaves the
/// segments `bases` names as they are.
fn expectRefusedWhole(ws: *Workspace, bases: []const u64, tail_records: usize, want: anyerror) !void {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const before = try arena.allocator().alloc([]const u8, bases.len);
    for (bases, before) |base, *bytes| bytes.* = try ws.read(try ws.segment(base));
    for ([_]chronicle.Access{ .read, .write }) |access| for ([_]chronicle.OnTruncated{ .fail, .drop }) |on_truncated| {
        var options = small(2, tail_records);
        options.access = access;
        options.on_truncated = on_truncated;
        try expect.failure(want, Journal.open(testing.allocator, io, ws.path, options));
        for (bases, before) |base, bytes| try testing.expectEqualStrings(bytes, try ws.read(try ws.segment(base)));
    };
}

test "a changed checksum or root where two segments meet is refused, and no segment goes" {
    const io = testing.io;
    const Place = enum { last_checksum, next_root };
    for ([_]Place{ .last_checksum, .next_root }) |place| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1));
            defer journal.deinit(io);
            for (1..7) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        }

        // One digit, where the segment before the newest ends or where the
        // newest says what it follows. No length changed, so each index still
        // describes its segment.
        const base: u64 = switch (place) {
            .last_checksum => 3,
            .next_root => 5,
        };
        const bytes = try ws.read(try ws.segment(base));
        const at = switch (place) {
            .last_checksum => std.mem.findLast(u8, bytes, ",\"c\":").? + ",\"c\":".len,
            .next_root => std.mem.find(u8, bytes, "\"root\":").? + "\"root\":".len,
        };
        changeNumber(bytes, at);
        try ws.write(try ws.segment(base), bytes);

        try expectRefusedWhole(&ws, &.{ 1, 3, 5 }, 1, switch (place) {
            .last_checksum => error.ChecksumMismatch,
            .next_root => error.BrokenChain,
        });
    }
}

test "a sealed segment's last number is taken only from a line that matches its checksum" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1));
        defer journal.deinit(io);
        for (1..7) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    // Record 2 says it is record 4, which is where the segment after it
    // ends: the shape of a segment a compaction has replaced, on its numbers.
    const bytes = try ws.read(try ws.segment(1));
    bytes[std.mem.find(u8, bytes, "{\"seq\":2,").? + "{\"seq\":".len] = '4';
    try ws.write(try ws.segment(1), bytes);
    try ws.root.deleteFile(io, try ws.index(1));
    try expectRefusedWhole(&ws, &.{ 1, 3, 5 }, 1, error.ChecksumMismatch);
}

test "a segment is replaced only by one that ends in the same record" {
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // The second starts inside the first and ends at the same number, as a
    // compaction's rewrite does, and its records are others.
    const removed = "{\"removed\":{\"id\":1}}";
    try ws.writeRecords(1, 7, &.{
        .{ .seq = 1, .ev = removed },
        .{ .seq = 2, .ev = removed },
        .{ .seq = 3, .ev = removed },
        .{ .seq = 4, .ev = removed },
    });
    try ws.writeRecords(3, 8, &.{
        .{ .seq = 3, .ev = removed },
        .{ .seq = 4, .ev = removed },
    });
    try expectRefusedWhole(&ws, &.{ 1, 3 }, 1, error.DiscontinuousSeq);
}

test "a temporary file a crash left behind is ignored" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
        defer journal.deinit(io);
        for (1..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

        try ws.write(try ws.sub(temporary_name), "half a segment, no newline");
        try ws.write(try ws.sub(chronicle.snapshot_name ++ ".tmp"), "{ not a snapshot");
        try journal.refresh(io);
        try expect.equal(Seq.fromRaw(5), try journal.lastSeq(io));
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer reopened.deinit(io);
    try testing.expect((try reopened.loadSnapshot(testing.allocator, io)) == null);
    try expect.equal(Seq.fromRaw(5), try reopened.lastSeq(io));
}

test "dropSegmentsBefore unlinks whole segments and never the newest one" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
        defer journal.deinit(io);
        for (1..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        try expect.equal(@as(usize, 3), (try journal.segmentCount(io)));

        // Only segments whose every record is covered go, so a cut inside one
        // leaves it alone.
        try expect.equal(@as(u64, 1), try journal.dropSegmentsBefore(io, Seq.fromRaw(5)));
        try expect.equal(Seq.fromRaw(5), (try journal.oldestSeq(io)));
        try testing.expect(!ws.exists(try ws.segment(1)));
        try testing.expect(!ws.exists(try ws.index(1)));
        const retained = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
        defer retained.deinit();
        try testing.expect(!retained.complete());
        try expect.equal(Seq.fromRaw(5), retained.records()[0].seq);

        // Asked to drop everything, it keeps the segment being written to.
        try expect.equal(@as(u64, 1), try journal.dropSegmentsBefore(io, Seq.fromRaw(1_000)));
        try expect.equal(@as(usize, 1), (try journal.segmentCount(io)));
        try expect.equal(Seq.fromRaw(10), try journal.lastSeq(io));
        try expect.equal(Seq.fromRaw(11), (try journal.append(io, .fromRaw(11), created(11, "n"), .{})).seq);
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(9), (try reopened.oldestSeq(io)));
    try expect.equal(Seq.fromRaw(11), try reopened.lastSeq(io));
}

//========================================================================
// Backup.
//========================================================================

test "a backup is a whole journal, snapshot and indexes and all" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const copy_path = try ws.beside("copy");

    var whole: Registry = .{};
    var copied: Seq = chronicle.beginning;
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
        defer journal.deinit(io);
        try journal.subscribe(io, &.{&whole.sink}, chronicle.beginning);
        for (1..12) |i| _ = try journal.append(io, .fromRaw(@intCast(i * 10)), created(@intCast(i), "n"), .{});
        try journal.snapshot(io, std.mem.asBytes(&whole.totals));
        _ = try journal.append(io, .fromRaw(120), created(12, "after the snapshot"), .{});

        copied = try journal.backup(io, copy_path);
        try expect.equal(Seq.fromRaw(12), copied);

        // A copy over the journal's own directory would truncate the segments
        // it was reading, so it is refused by name.
        try expect.failure(error.BackupInPlace, journal.backup(io, ws.path));
    }

    // What went into the copy, before anything opens it and adds to it: the
    // three segments, the snapshot, the indexes of the two sealed segments --
    // and no lock, which is this directory's and not the copy's.
    {
        var listing = try ws.root.openDir(io, "copy", .{ .iterate = true });
        defer listing.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(testing.allocator);
        var walk = listing.iterate();
        while (try walk.next(io)) |entry| {
            try names.append(testing.allocator, try ws.arena.allocator().dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        try expect.equal(@as(usize, 6), names.items.len);
        try testing.expectEqualStrings("00000000000000000001.idx", names.items[0]);
        try testing.expectEqualStrings("00000000000000000001.log", names.items[1]);
        try testing.expectEqualStrings("00000000000000000005.idx", names.items[2]);
        try testing.expectEqualStrings("00000000000000000005.log", names.items[3]);
        // The newest segment's index describes bytes that were still
        // arriving, so it is left behind and the copy builds its own.
        try testing.expectEqualStrings("00000000000000000009.log", names.items[4]);
        try testing.expectEqualStrings(chronicle.snapshot_name, names.items[5]);
    }

    // The copy opens, holds the same records byte for byte, and carries the
    // snapshot that was beside them.
    const copy = try Journal.open(testing.allocator, io, copy_path, small(4, 1024));
    defer copy.deinit(io);
    const snapshot = (try copy.loadSnapshot(testing.allocator, io)) orelse return error.TestExpectedSnapshot;
    defer snapshot.deinit();
    try expect.equal(Seq.fromRaw(11), snapshot.seq);

    try expect.equal(copied, try copy.lastSeq(io));
    try expect.equal(scalar.span(scalar.first_record, copied).?, try copy.verify(io));
    try expect.equal(@as(usize, 3), (try copy.segmentCount(io)));

    var refolded: Registry = .{};
    try copy.subscribe(io, &.{&refolded.sink}, chronicle.beginning);
    try expect.equal(whole.totals, refolded.totals);

    // And the copy goes on from where it was cut.
    try expect.equal(Seq.fromRaw(13), (try copy.append(io, .fromRaw(130), created(13, "onwards"), .{})).seq);
}

test "a backup refuses its own directory reached through a symbolic link" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, small(1, 8));
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
    _ = try journal.append(io, .fromRaw(2), created(2, "two"), .{});
    const before = try ws.read(try ws.segment(1));

    // A second name for the journal's directory. Its path is not the
    // journal's, so only the directory's identity says they are one.
    const link = try ws.beside("alias");
    const cwd: Io.Dir = .cwd();
    cwd.symLink(io, ws.path, link, .{ .is_directory = true }) catch |err| switch (err) {
        // Windows lets a process make a symbolic link only with the
        // privilege for it or in developer mode.
        error.AccessDenied, error.PermissionDenied => if (builtin.target.os.tag == .windows)
            return error.SkipZigTest
        else
            return err,
        else => return err,
    };

    // The link itself, and a path that passes through a link to the
    // directory above: neither spells the journal's path.
    try expect.failure(error.BackupInPlace, journal.backup(io, link));
    const root_link = try ws.beside("root-alias");
    try cwd.symLink(io, std.Io.Dir.path.dirname(ws.path).?, root_link, .{ .is_directory = true });
    const through = try std.Io.Dir.path.join(ws.arena.allocator(), &.{ root_link, ws.name });
    try expect.failure(error.BackupInPlace, journal.backup(io, through));

    // Nothing was cleared or copied over: the segments are as they were, and
    // the journal reads back whole.
    const after = try ws.read(try ws.segment(1));
    try testing.expectEqualStrings(before, after);
    try expect.equal(Records.fromRaw(2), try journal.verify(io));

    // And a directory that is not the journal's, beside it, is still a
    // destination.
    try expect.equal(Seq.fromRaw(2), try journal.backup(io, try ws.beside("copy")));
}

/// One line of a helper's output. `takeDelimiterExclusive` leaves the newline
/// where it is, so the next call would answer with nothing at all.
fn helperLine(reader: *Io.Reader) ![]const u8 {
    const text = try reader.takeDelimiterExclusive('\n');
    _ = reader.takeByte() catch |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    };
    return text;
}

/// The helper's event type, so a test can read back what the second process
/// wrote. The helper appends nothing else.
const Ping = union(enum) { ping: u32 };
const PingJournal = chronicle.Journal(Ping);

test "a backup shares the bytes of a sealed segment where the filesystem can" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer journal.deinit(io);
    for (1..13) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    // Twice into the same directory: the second copy has to replace the
    // first, whichever way the bytes got there.
    const dest = try ws.beside("copy");
    const clones = quiescent(journal).log.clones;
    _ = try journal.backup(io, dest);
    // APFS clones whole files: the two sealed segments and their indexes.
    if (builtin.target.os.tag.isDarwin()) {
        try expect.equal(clones + 4, quiescent(journal).log.clones);
    }
    try expect.equal(Seq.fromRaw(12), try journal.backup(io, dest));

    const copied = try Journal.open(testing.allocator, io, dest, .{ .verify = .full });
    defer copied.deinit(io);
    try expect.equal(Seq.fromRaw(12), try copied.lastSeq(io));
    try expect.equal(Records.fromRaw(12), try copied.verify(io));

    // Byte for byte, whether the filesystem shared the extents or this
    // process moved them.
    const here = try ws.read(try ws.segment(1));
    const there = try ws.root.readFileAlloc(
        io,
        try std.Io.Dir.path.join(ws.arena.allocator(), &.{ "copy", &chronicle.segmentName(Seq.fromRaw(1)) }),
        ws.arena.allocator(),
        .unlimited,
    );
    try testing.expectEqualStrings(here, there);
}

test "a backup returns what stops a copy, and leaves no temp and no torn copy behind" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer journal.deinit(io);
    for (1..13) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    const first: []const u8 = &chronicle.segmentName(Seq.fromRaw(1));
    const dest = try ws.beside("copy");
    try expect.equal(Seq.fromRaw(12), try journal.backup(io, dest));

    // The earlier backup's segment cannot be removed: the new one stops
    // there rather than leave it beside a backup it is not part of.
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirDeleteFile, .n = 1, .path = .{ .suffix = first } } }, .fault = .{ .fail = error.AccessDenied } }});
    try expect.failure(error.AccessDenied, journal.backup(io, dest));

    // A source that cannot be opened is the backup's failure, and the copies
    // already made in its chunk are not published.
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .suffix = first } } }, .fault = .{ .fail = error.SystemResources } }});
    try expect.failure(error.SystemResources, journal.backup(io, dest));
    var dir = try std.Io.Dir.cwd().openDir(testing.io, dest, .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, ".backup-"));

    try fio.setPlan(&.{});
    try expect.equal(Seq.fromRaw(12), try journal.backup(io, dest));
}

test "a second backup removes segments no longer in the source" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const dest = try ws.beside("copy");

    const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer journal.deinit(io);
    for (1..13) |seq| _ = try journal.append(io, .fromRaw(@intCast(seq)), created(@intCast(seq), "n"), .{});
    try expect.equal(Seq.fromRaw(12), try journal.backup(io, dest));
    try testing.expect(ws.exists(try ws.sub("../copy/00000000000000000009.log")));

    try journal.truncateAfter(io, Seq.fromRaw(5));
    try expect.equal(Seq.fromRaw(5), try journal.backup(io, dest));
    try testing.expect(!ws.exists(try ws.sub("../copy/00000000000000000009.log")));

    const copied = try Journal.open(testing.allocator, io, dest, .{ .verify = .full });
    defer copied.deinit(io);
    try expect.equal(Seq.fromRaw(5), try copied.lastSeq(io));
}

test "a backup copies no part of a sealed segment that was replaced by a longer one" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const dest = try ws.beside("copy");
    {
        const writer = try Journal.open(testing.allocator, io, ws.path, small(4, 1));
        defer writer.deinit(io);
        for (1..7) |seq| _ = try writer.append(io, .fromRaw(@intCast(seq)), created(@intCast(seq), "n"), .{});
    }
    var reading = small(4, 1);
    reading.access = .read;
    const reader = try Journal.open(testing.allocator, io, ws.path, reading);
    defer reader.deinit(io);
    const sealed = try ws.read(try ws.segment(1));

    // Under the reader's view of the segment, once it was taken: zeros after
    // the records, which are not copied, and then a file whose lines go on.
    const zeros: [512]u8 = @splat(0);
    try ws.write(try ws.segment(1), try std.mem.concat(ws.arena.allocator(), u8, &.{ sealed, &zeros }));
    try expect.equal(Seq.fromRaw(6), try quiescent(reader).log.backup(io, dest));
    try testing.expectEqualStrings(sealed, try ws.read(try ws.sub("../copy/00000000000000000001.log")));

    try ws.write(try ws.segment(1), try std.mem.concat(ws.arena.allocator(), u8, &.{ sealed, "{\"seq\":4}\n" }));
    try expect.failure(error.TruncatedRecord, quiescent(reader).log.backup(io, dest));
    // And one shorter than the view.
    try ws.write(try ws.segment(1), sealed[0 .. sealed.len - 1]);
    try expect.failure(error.TruncatedRecord, quiescent(reader).log.backup(io, dest));
}

test "a backup taken while another process appends opens as a journal" {
    const io = testing.io;
    const helper = try lockHelper();
    defer testing.allocator.free(helper);

    var ws = try Workspace.init("log");
    defer ws.deinit();

    // A writer in another process, appending as fast as it can. Nothing in
    // this process can hold it still: that is what makes the copy hot.
    var child = try std.process.spawn(io, .{
        .argv = &.{ helper, ws.path, "20000" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    defer child.kill(io);

    var buffer: [64]u8 = undefined;
    var out = child.stdout.?.readerStreaming(io, &buffer);
    try testing.expectEqualStrings("locked", try helperLine(&out.interface));
    try testing.expectEqualStrings("appending", try helperLine(&out.interface));

    // A reader takes no lock, so this one runs beside the writer.
    const reader = try PingJournal.open(testing.allocator, io, ws.path, .{
        .access = .read,
        .tail_records = Records.fromRaw(0),
    });
    defer reader.deinit(io);

    // Three copies at three moments. Each has to be a journal: a continuous
    // run of records from the first to the last, every checksum right, and
    // able to carry on.
    var previous: Seq = chronicle.beginning;
    for (0..3) |round| {
        var destination: [16]u8 = undefined;
        const copy_path = try ws.beside(try std.mem.print(&destination, "copy{d}", .{round}));

        // Read the growing log back repeatedly first. A walk that runs out of
        // file part-way through a record has to say so, even when the writer
        // has appended more by the time it looks again: the record it was
        // reading is still half a record.
        for (0..8) |_| try reader.refresh(io);
        const copied = try reader.backup(io, copy_path);
        try testing.expect(scalar.atMost(previous, copied));
        previous = copied;

        const copy = try PingJournal.open(testing.allocator, io, copy_path, .{
            .verify = .full,
            .tail_records = Records.fromRaw(4),
        });
        defer copy.deinit(io);

        // `.verify = .full` has already read every record of every segment
        // through the checksum and the sequence; this says how many there
        // were and that the copy agrees with what backup reported.
        try expect.equal(copied, try copy.lastSeq(io));
        try expect.equal(scalar.span(scalar.first_record, copied).?, try copy.verify(io));
        try expect.equal(Seq.fromRaw(1), (try copy.oldestSeq(io)));
        try expect.equal(scalar.following(copied), (try copy.append(io, .fromRaw(0), .{ .ping = 7 }, .{})).seq);
    }

    // The writer is still the writer, and this process still cannot be one.
    try expect.failure(error.Locked, PingJournal.open(testing.allocator, io, ws.path, .{}));

    child.stdin.?.close(io);
    child.stdin = null;
    _ = try child.wait(io);
}

test "a reader backup refreshes rotations and never copies an ahead snapshot" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const copy_path = try ws.beside("copy");

    const writer = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
    defer writer.deinit(io);
    for (1..4) |seq| _ = try writer.append(io, .fromRaw(@intCast(seq)), created(@intCast(seq), "n"), .{});

    var read_options = small(4, 1024);
    read_options.access = .read;
    const reader = try Journal.open(testing.allocator, io, ws.path, read_options);
    defer reader.deinit(io);

    for (4..11) |seq| _ = try writer.append(io, .fromRaw(@intCast(seq)), created(@intCast(seq), "n"), .{});
    try writer.snapshot(io, "state through ten");

    try expect.equal(Seq.fromRaw(10), try reader.backup(io, copy_path));
    const copied = try Journal.open(testing.allocator, io, copy_path, small(4, 1024));
    defer copied.deinit(io);
    try expect.equal(Seq.fromRaw(10), try copied.lastSeq(io));
    // A reader cannot freeze a concurrent snapshot and segment view together,
    // so it leaves the optional snapshot out rather than copy one ahead.
    try testing.expect((try copied.loadSnapshot(testing.allocator, io)) == null);
}

//========================================================================
// More than one process.
//========================================================================

test "a second writer is refused while the first holds the lock" {
    const io = testing.io;
    const helper = try lockHelper();
    defer testing.allocator.free(helper);

    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "mine"), .{});
    }

    var child = try std.process.spawn(io, .{
        .argv = &.{ helper, ws.path },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    defer child.kill(io);

    // The helper says when the lock is its.
    var buffer: [64]u8 = undefined;
    var out = child.stdout.?.readerStreaming(io, &buffer);
    const line = try out.interface.takeDelimiterExclusive('\n');
    try testing.expectEqualStrings("locked", line);

    // A second writer is told so, rather than interleaving half-records.
    try expect.failure(error.Locked, Journal.open(testing.allocator, io, ws.path, .{}));

    // A reader is not: it takes no lock and writes nothing.
    const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read });
    defer reader.deinit(io);
    try expect.equal(Seq.fromRaw(1), try reader.lastSeq(io));
    try expect.failure(error.ReadOnly, reader.append(io, .fromRaw(2), created(2, "not mine"), .{}));
    try expect.failure(error.ReadOnly, reader.compact(io, Seq.fromRaw(0)));
    try expect.failure(error.ReadOnly, reader.snapshot(io, "state"));

    // And the lock comes back when the process holding it goes.
    child.stdin.?.close(io);
    child.stdin = null;
    _ = try child.wait(io);
    const second = try Journal.open(testing.allocator, io, ws.path, .{});
    defer second.deinit(io);
    try expect.equal(Seq.fromRaw(2), (try second.append(io, .fromRaw(2), created(2, "mine again"), .{})).seq);
}

test "a reader tails a writer by refreshing past its cursor" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const writer = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer writer.deinit(io);
    for (1..4) |i| _ = try writer.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});

    const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read, .tail_records = Records.fromRaw(1024) });
    defer reader.deinit(io);
    try expect.equal(Seq.fromRaw(3), try reader.lastSeq(io));

    // The writer rotates past the reader; refreshing is what picks that up.
    for (4..10) |i| _ = try writer.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    try reader.refresh(io);
    try expect.equal(Seq.fromRaw(9), try reader.lastSeq(io));

    const walk = try reader.replay(io, Seq.fromRaw(3));
    defer walk.deinit(io);
    var seen: u64 = 3;
    while (try walk.next(io)) |record| {
        seen += 1;
        try expect.equal(Seq.fromRaw(seen), record.seq);
    }
    try expect.equal(@as(u64, 9), seen);
}

test "a reader beside a writer mid-record sees the records, not the fragment" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // What a reader finds if it looks between a writer's `write` and its
    // newline: a complete log and a fragment. The fragment is not damage and
    // the reader must not shorten the file to be rid of it.
    var midway: Handwritten = try .init(1, 5);
    defer midway.deinit();
    try midway.record(1, 1, 1,
        \\{"removed":{"id":1}}
    );
    try midway.raw("{\"seq\":2,\"at\":2,\"v\":1,\"p\":9,\"ev\":{\"remo");
    try ws.write(try ws.segment(1), midway.written());
    const before = try ws.read(try ws.segment(1));

    const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read });
    defer reader.deinit(io);
    try expect.equal(Seq.fromRaw(1), try reader.lastSeq(io));
    try expect.equal(Bytes.fromRaw(0), (try reader.status(io)).dropped_bytes);
    try testing.expectEqualStrings(before, try ws.read(try ws.segment(1)));
    try testing.expect(!ws.exists(try ws.sub(chronicle.lock_name)));
}

//========================================================================
// Checksums.
//========================================================================

test "a flipped byte is caught by the checksum, and a parse would not have been" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
        _ = try journal.append(io, .fromRaw(2), created(2, "two"), .{});
    }

    // A byte inside the payload, not the envelope. The line still parses as
    // the object this format requires, its `ev` still parses as an `Event`,
    // and the sequence still runs without a gap: the checksum is the only
    // thing left that can say the bytes are not the ones that were written.
    const bytes = try ws.read(try ws.segment(1));
    bytes[std.mem.find(u8, bytes, "two").?] = 'x';
    try ws.write(try ws.segment(1), bytes);

    try expect.failure(
        error.ChecksumMismatch,
        Journal.open(testing.allocator, io, ws.path, .{}),
    );
}

test "a flipped byte in a sealed segment is what the full open is for" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 2));
        defer journal.deinit(io);
        for (1..10) |i| {
            const name: [2]u8 = .{ 'r', '0' + @as(u8, @intCast(i)) };
            _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), &name), .{});
        }
    }

    // The second record of the oldest segment: not its last line, so nothing
    // a quick open reads goes near it.
    const bytes = try ws.read(try ws.segment(1));
    bytes[std.mem.find(u8, bytes, "r2").? + 1] = 'x';
    try ws.write(try ws.segment(1), bytes);

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 2));
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(9), try journal.lastSeq(io));

        // Reading it is what finds it, and `verify` is reading all of it.
        try expect.failure(error.ChecksumMismatch, journal.verify(io));
    }

    var full = small(3, 2);
    full.verify = .full;
    try expect.failure(
        error.ChecksumMismatch,
        Journal.open(testing.allocator, io, ws.path, full),
    );
}

test "a checksum that is not the last member of its line is not a checksum" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // A `c` this package cannot have written: there is no prefix it could be
    // the checksum of, so the line is refused rather than read unverified.
    try ws.writeRaw(1, "{\"seq\":1,\"c\":0,\"at\":1,\"v\":1,\"p\":0,\"ev\":{\"removed\":{\"id\":1}}}\n");
    try expect.failure(
        error.CorruptRecord,
        Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail }),
    );
}

test "a checksum written with a zero in front of it is not a checksum" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // The number is the record's checksum, but `0` in front of digits is not
    // a JSON integer, and the line is handed out as a record's durable
    // bytes: a reader of those bytes would find no JSON in them.
    var written: Handwritten = try .init(1, 0);
    defer written.deinit();
    try written.record(1, 1, 1, "{\"removed\":{\"id\":1}}");
    const line = written.written();
    const at = std.mem.findLast(u8, line, ",\"c\":").? + ",\"c\":".len;
    const padded = try std.mem.concat(testing.allocator, u8, &.{ line[0..at], "0", line[at..] });
    defer testing.allocator.free(padded);
    try ws.write(try ws.segment(1), padded);
    try expect.failure(
        error.CorruptRecord,
        Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail }),
    );
}

test "a file whose name only parses as a segment's number is not a segment" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
        defer journal.deinit(io);
        for (1..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    // Twenty characters and the extension, read as a number by a parse that
    // takes a sign and digit separators. Neither is a name this package
    // writes, and a copy of the first segment under them is somebody's file.
    const first = try ws.read(try ws.segment(1));
    const strays = [_][]const u8{
        "+0000000000000000001" ++ chronicle.segment_extension,
        "0000000000000000_001" ++ chronicle.segment_extension,
        "+0000000000000000005" ++ chronicle.index_extension,
    };
    for (strays) |name| try ws.write(try ws.sub(name), first);

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(4, 1024));
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(5), try journal.lastSeq(io));
        try expect.equal(Records.fromRaw(5), try journal.verify(io));

        // A backup clears the names it manages in its destination, and only
        // those.
        const dest = try ws.beside("copy");
        try Io.Dir.cwd().createDirPath(io, dest);
        const dest_dir = try Io.Dir.cwd().openDir(io, dest, .{});
        defer dest_dir.close(io);
        for (strays) |name| try dest_dir.writeFile(io, .{ .sub_path = name, .data = "kept" });
        _ = try journal.backup(io, dest);
        for (strays) |name| {
            var buffer: [8]u8 = undefined;
            try testing.expectEqualStrings("kept", try dest_dir.readFile(io, name, &buffer));
        }
    }
    for (strays) |name| try testing.expectEqualStrings(first, try ws.read(try ws.sub(name)));
}

test "an empty segment in the middle of the log is damage, not a rotation to undo" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(1, 4));
        defer journal.deinit(io);
        for (1..5) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    // A rotation that crashed before its header leaves an empty file, and
    // only ever as the newest segment. One with segments after it is a
    // segment that lost even the line that says what it is: refused for
    // that, and left where it is.
    try ws.write(try ws.segment(2), "");
    for ([_]chronicle.OnTruncated{ .fail, .drop }) |mode| {
        try expect.failure(
            error.UnsupportedFormat,
            Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = mode, .sync = .never }),
        );
        try testing.expect(ws.exists(try ws.segment(2)));
    }
}

test "a new segment whose first line did not reach the disk is a rotation undone" {
    const io = testing.io;
    const zeros: [95]u8 = @splat(0);
    // The line cut short, its length without its bytes, and both at once.
    const begun = [_]struct { bytes: []const u8, written: u64 }{
        .{ .bytes = "", .written = 0 },
        .{ .bytes = "{\"chronicle\":1,\"ba", .written = 18 },
        .{ .bytes = zeros[0..60], .written = 0 },
        .{ .bytes = &zeros, .written = 0 },
        .{ .bytes = "{\"chronicle\":1,\"ba" ++ @as([20]u8, @splat(0)), .written = 18 },
    };
    for (begun) |case| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
            defer journal.deinit(io);
            for (1..5) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        }
        try ws.write(try ws.segment(5), case.bytes);

        // A reader reads what is before it, and leaves it.
        {
            var options = small(2, 1024);
            options.access = .read;
            const reader = try Journal.open(testing.allocator, io, ws.path, options);
            defer reader.deinit(io);
            try expect.equal(Seq.fromRaw(4), try reader.lastSeq(io));
            try expect.equal(Records.fromRaw(4), try reader.verify(io));
        }
        // A writer told to drop nothing refuses bytes that are there.
        if (case.bytes.len != 0) {
            var options = small(2, 1024);
            options.on_truncated = .fail;
            try expect.failure(error.TruncatedRecord, Journal.open(testing.allocator, io, ws.path, options));
        }
        try testing.expectEqualSlices(u8, case.bytes, try ws.read(try ws.segment(5)));

        // And one that may starts the segment again.
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
            defer journal.deinit(io);
            try expect.equal(Seq.fromRaw(4), try journal.lastSeq(io));
            try expect.equal(Bytes.fromRaw(case.written), (try journal.status(io)).dropped_bytes);
            try testing.expect(!ws.exists(try ws.segment(5)));
            try expect.equal(Seq.fromRaw(5), (try journal.append(io, .fromRaw(5), created(5, "n"), .{})).seq);
            try testing.expect(ws.exists(try ws.segment(5)));
        }
        const reopened = try Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail, .verify = .full });
        defer reopened.deinit(io);
        try expect.equal(Records.fromRaw(5), try reopened.verify(io));
    }
}

test "a newest segment too long to be a header line, with none in it, is refused" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
        defer journal.deinit(io);
        for (1..5) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }
    // Zeros are no different: the header line is synced before any space is
    // reserved after it, so a file of them has lost what was synced.
    for ([_]u8{ 'x', 0 }) |byte| {
        const stray: [8192]u8 = @splat(byte);
        for ([_]usize{ 96, stray.len }) |len| {
            try ws.write(try ws.segment(5), stray[0..len]);
            try expectRefusedWhole(&ws, &.{ 1, 3, 5 }, 1024, error.UnsupportedFormat);
        }
    }
    // Nor is a journal's only segment.
    var only = try Workspace.init("only");
    defer only.deinit();
    const zeros: [4096]u8 = @splat(0);
    try only.write(try only.segment(1), &zeros);
    try expectRefusedWhole(&only, &.{1}, 1024, error.UnsupportedFormat);
}

/// How many descriptors this process has open, for a test that holds an open
/// which fails to giving back what it took: the entries of `/dev/fd`, which
/// Linux and Darwin both have. The listing's own descriptor is counted every
/// time, so two counts compare.
fn openDescriptors() !usize {
    const io = testing.io;
    const dir = try Io.Dir.openDirAbsolute(io, "/dev/fd", .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(io)) |_| count += 1;
    return count;
}

test "an open that refuses the log closes every file it opened" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(1, 4));
        defer journal.deinit(io);
        for (1..5) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    // The oldest segment emptied: the open reads the indexes of the ones
    // after it before it finds the gap.
    try ws.write(try ws.segment(1), "");
    const before = try openDescriptors();
    for (0..3) |_| {
        try expect.failure(
            error.DiscontinuousSeq,
            Journal.open(testing.allocator, io, ws.path, .{ .sync = .never }),
        );
    }
    try expect.equal(before, try openDescriptors());
}

test "a segment in an older framing is refused by name, not read" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // What a journal written before this version looks like: records, and no
    // line in front of them saying what they are. Reading it as if the
    // framing were the current one would mean records with no back-link and
    // no way to tell one file's records from another's, so it is refused.
    try ws.write(try ws.segment(1), "{\"seq\":1,\"at\":1,\"v\":1,\"ev\":{\"created\":{\"id\":1,\"name\":\"old\"}}}\n");
    try expect.failure(
        error.UnsupportedFormat,
        Journal.open(testing.allocator, io, ws.path, .{}),
    );

    // And a framing version this one does not know is refused the same way,
    // rather than read as if the records behind it were these ones.
    try ws.write(try ws.segment(1), "{\"chronicle\":99,\"base\":1,\"root\":0}\n");
    try expect.failure(
        error.UnsupportedFormat,
        Journal.open(testing.allocator, io, ws.path, .{}),
    );
}

test "a segment header may span read-buffer chunks" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
    }
    try ws.root.deleteFile(io, try ws.index(1));

    const reopened = try Journal.open(testing.allocator, io, ws.path, .{
        .sync = .never,
        .read_buffer_size = Bytes.fromRaw(1),
    });
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(1), try reopened.lastSeq(io));
    try expect.equal(Records.fromRaw(1), try reopened.verify(io));
}

test "a record that does not link to the one before it is named" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // Two records that are each whole and each pass their own checksum, with
    // a third spliced in between them from somewhere else. The sequence runs
    // on, so only the chain says anything is wrong.
    var spliced: Handwritten = try .init(1, 11);
    defer spliced.deinit();
    try spliced.record(1, 1, 1,
        \\{"removed":{"id":1}}
    );
    spliced.link = 12345;
    try spliced.record(2, 2, 1,
        \\{"removed":{"id":2}}
    );
    try spliced.record(3, 3, 1,
        \\{"removed":{"id":3}}
    );
    try ws.write(try ws.segment(1), spliced.written());

    try expect.failure(
        error.BrokenChain,
        Journal.open(testing.allocator, io, ws.path, .{}),
    );
}

test "the first record must match its segment base and root" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    var first: Handwritten = try .init(1, 77);
    defer first.deinit();
    try first.record(2, 2, 1,
        \\{"removed":{"id":2}}
    );
    try first.record(3, 3, 1,
        \\{"removed":{"id":3}}
    );
    try ws.write(try ws.segment(1), first.written());

    var second: Handwritten = try .init(4, first.link);
    defer second.deinit();
    try second.record(4, 4, 1,
        \\{"removed":{"id":4}}
    );
    try ws.write(try ws.segment(4), second.written());

    try expect.failure(
        error.DiscontinuousSeq,
        Journal.open(testing.allocator, io, ws.path, .{ .verify = .full }),
    );
}

test "the checksum is the same number however it is computed" {
    // The instruction and the table have to agree byte for byte, at every
    // length a record can be and at every alignment a buffer can start on --
    // the value is on the disk, and a journal written on one machine is read
    // on another.
    var bytes: [4096 + 8]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(0x6d6f7274616c);
    prng.random().bytes(&bytes);

    for (0..8) |start| {
        for (0..4097) |length| {
            const slice = bytes[start..][0..length];
            try expect.equal(
                std.hash.crc.@"CRC-32/ISCSI".hash(slice),
                chronicle.checksum(slice),
            );
        }
    }

    // And the number a record on the disk carries has not moved.
    try expect.equal(
        @as(u32, 825182072),
        chronicle.checksum("{\"seq\":1,\"at\":1,\"v\":1,\"ev\":{\"created\":{\"id\":1,\"name\":\"x\"}}"),
    );
}

test "the two documents beside the log say which shape they are in" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
        try journal.snapshot(io, "hi");
        const reader = try journal.tailer(io, "reports");
        defer reader.deinit();
        try reader.commit(io, Seq.fromRaw(1));
    }

    // Byte for byte, both of them. The version is first so that a reader
    // that does not know the rest can still say so.
    try testing.expectEqualStrings(
        \\{"fmt":1,"seq":1,"state":"aGk="}
    , try ws.read(try ws.sub(chronicle.snapshot_name)));
    try testing.expectEqualStrings(
        \\{"fmt":1,"seq":1}
    , try ws.read(try ws.sub("reports.cursor")));

    // A version this package does not know is refused by name, not read as
    // if it were this one.
    try ws.write(try ws.sub(chronicle.snapshot_name),
        \\{"fmt":2,"seq":1,"state":"aGk="}
    );
    try expect.failure(
        error.UnsupportedFormat,
        Journal.open(testing.allocator, io, ws.path, .{ .sync = .never }),
    );

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never, .check_snapshot = false });
    defer journal.deinit(io);
    try ws.write(try ws.sub("reports.cursor"),
        \\{"fmt":2,"seq":1}
    );
    try expect.failure(error.UnsupportedFormat, journal.tailer(io, "reports"));
}

test "the record byte ceiling counts the line actually written" {
    const io = testing.io;
    var expected: Handwritten = try .init(1, 1);
    defer expected.deinit();
    const header_bytes = expected.written().len;
    // Under `.never` nothing says the segment's name is durable, so the record
    // carries `u`, which counts towards the bound as the rest of its line does.
    const covered = try testing.allocator.print(
        "{{\"seq\":1,\"at\":1,\"v\":1,\"p\":{d},\"ev\":{{\"created\":{{\"id\":1,\"name\":\"n\"}}}},\"u\":1",
        .{expected.link},
    );
    defer testing.allocator.free(covered);
    try expected.checked(covered);
    const cap = expected.written().len - header_bytes - 1;

    // Both the owned-record path and the reusable-line path have the same
    // bound. A trailing newline frames the record and is not part of it.
    for ([_]usize{ 0, 4 }) |tail_records| {
        for ([_]usize{ cap - 1, cap, cap + 1 }) |limit| {
            var ws = try Workspace.init("log");
            defer ws.deinit();
            try ws.write(try ws.segment(1), expected.written()[0..header_bytes]);
            {
                const journal = try Journal.open(testing.allocator, io, ws.path, .{
                    .sync = .never,
                    .tail_records = Records.fromRaw(tail_records),
                    .max_record_bytes = Bytes.fromRaw(limit),
                });
                defer journal.deinit(io);
                if (limit < cap) {
                    try expect.failure(error.RecordTooLarge, journal.append(io, .fromRaw(1), created(1, "n"), .{}));
                    try expect.equal(Seq.fromRaw(0), try journal.lastSeq(io));
                    try testing.expect(!(try journal.status(io)).persistence_failed);
                    try testing.expectEqualStrings(expected.written()[0..header_bytes], try ws.read(try ws.segment(1)));
                } else {
                    try expect.equal(Seq.fromRaw(1), (try journal.append(io, .fromRaw(1), created(1, "n"), .{})).seq);
                    try testing.expectEqualStrings(expected.written(), try ws.read(try ws.segment(1)));
                }
            }
            const reader = try Journal.open(testing.allocator, io, ws.path, .{
                .access = .read,
                .max_record_bytes = Bytes.fromRaw(limit),
            });
            defer reader.deinit(io);
            try expect.equal(Records.fromRaw(if (limit < cap) 0 else 1), try reader.verify(io));
        }
    }
}

test "a record longer than a record may be is refused, and so is a segment of one" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const cap = 512;
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{
            .sync = .never,
            .max_record_bytes = Bytes.fromRaw(cap),
        });
        defer journal.deinit(io);

        const name: [cap]u8 = @splat('n');
        try expect.failure(error.RecordTooLarge, journal.append(io, .fromRaw(1), created(1, &name), .{}));
        // Nothing reached the disk, so the log is still one a smaller record
        // goes into.
        try expect.equal(Seq.fromRaw(1), (try journal.append(io, .fromRaw(1), created(1, "n"), .{})).seq);
    }

    // And on the way back: a line longer than a record may be is not one,
    // whoever wrote it.
    {
        var other = try Workspace.init("long");
        defer other.deinit();
        var long: Handwritten = try .init(1, 1);
        defer long.deinit();
        try long.raw(&@as([cap + 64]u8, @splat('x')));
        try long.raw("\n");
        try other.write(try other.segment(1), long.written());
        try expect.failure(
            error.RecordTooLarge,
            Journal.open(testing.allocator, io, other.path, .{ .max_record_bytes = Bytes.fromRaw(cap) }),
        );
    }

    // Without the newline it is the tail a crash left, and the repair does
    // not take it into memory to find that out: it is counted and dropped.
    var torn = try Workspace.init("torn");
    defer torn.deinit();
    var unfinished: Handwritten = try .init(1, 1);
    defer unfinished.deinit();
    try unfinished.record(1, 1, 1,
        \\{"removed":{"id":1}}
    );
    try unfinished.raw(&@as([cap * 8]u8, @splat('x')));
    try torn.write(try torn.segment(1), unfinished.written());

    const journal = try Journal.open(testing.allocator, io, torn.path, .{ .max_record_bytes = Bytes.fromRaw(cap) });
    defer journal.deinit(io);
    try expect.equal(Bytes.fromRaw(cap * 8), (try journal.status(io)).dropped_bytes);
    try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));
}

//========================================================================
// The bytes an append writes.
//
// A record's line is written by strand. What is on this package's disk is
// a promise, so the records are held to the bytes `strand.json.write`
// writes for a `Line` — the envelope and the event, over every shape, at the
// edges of the envelope's integers — and a log written by an earlier
// chronicle is read, and its lines written again, byte for byte.
//========================================================================

const Hue = enum { red, @"gr\"een", blue };

const Inner = struct { a: ?u8, b: []const []const u8, d: Hue };

/// Every shape an event is made of that reads back as itself, a float, a
/// tuple and a `strand.json.Value` among them.
const Shape = union(enum) {
    empty,
    flag: bool,
    small: i8,
    wide: u64,
    signed: i64,
    huge: u128,
    negative: i128,
    text: []const u8,
    maybe: ?[]const u8,
    hue: Hue,
    list: []const u32,
    fixed: [3]u16,
    nested: Inner,
    pointer: *const Inner,
    many: []const ?Hue,
    real: f64,
    tuple: struct { u8, bool },
    value: strand.json.Value,
    @"odd \"tag\"": u8,
};

/// A string built to be awkward: runs longer than a vector of clean bytes
/// with the things JSON escapes at every position, and UTF-8 of every width.
/// Bytes that are not UTF-8 are not text strand writes; an event holding them
/// is refused, which a test of its own says.
fn awkward(random: std.Random, buffer: []u8) []const u8 {
    const pieces = [_][]const u8{
        "a", "z", " ", "\"", "\\", "\n", "\t", "\x00", "\x1f", "\x7f", "/",
        "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x98\x80", // whole UTF-8
        "abcdefghijklmnopqrstuvwxyz0123456789", // longer than a vector
    };
    var len: usize = 0;
    const parts = random.uintLessThan(usize, 12);
    for (0..parts) |_| {
        // mostly the clean bytes and the escapes, sometimes a long run
        const pick = if (random.uintLessThan(u8, 8) == 0)
            pieces[random.uintLessThan(usize, pieces.len)]
        else
            pieces[random.uintLessThan(usize, 14)];
        const repeat = 1 + random.uintLessThan(usize, 3);
        for (0..repeat) |_| {
            if (len + pick.len > buffer.len) return buffer[0..len];
            @memcpy(buffer[len..][0..pick.len], pick);
            len += pick.len;
        }
    }
    return buffer[0..len];
}

/// The envelope and event of a line as `strand.json.write` writes a `Line`
/// for them, less the closing brace, then the checksum: what every record a
/// journal holds must be, byte for byte. `p` is read off the record itself,
/// which is what the chain says it is and is checked by every read.
fn expectWrittenRecord(comptime E: type, record: chronicle.Journal(E).Record, version: u32, unsynced: bool) !void {
    const Line = struct { seq: u64, at: i64, v: u32, p: u32, ev: E };
    const p_at = std.mem.find(u8, record.bytes, ",\"p\":").? + ",\"p\":".len;
    const p_end = std.mem.findScalarPos(u8, record.bytes, p_at, ',').?;
    const back_link = try std.fmt.parseInt(u32, record.bytes[p_at..p_end], 10);
    var want: std.Io.Writer.Allocating = .init(testing.allocator);
    defer want.deinit();
    try strand.json.write(&want.writer, Line{
        .seq = record.seq.raw(),
        .at = record.at.raw(),
        .v = version,
        .p = back_link,
        .ev = record.event,
    }, .{});
    want.writer.end -= 1;
    if (unsynced) try want.writer.writeAll(",\"u\":1");
    const sum = chronicle.checksum(want.written());
    try want.writer.print(",\"c\":{d}}}", .{sum});
    try testing.expectEqualStrings(want.written(), record.bytes);
}

/// A journal as chronicle 991fab9 wrote it, before strand wrote the open
/// object and read the leading integers: three segments of the events below,
/// three records each, appended at 1_790_000_000_000 and a millisecond apart.
const written_before = struct {
    const Kept = union(enum) {
        note: struct { text: []const u8, by: ?[]const u8 },
        count: struct { n: i64, big: u64 },
        tags: []const []const u8,
        empty,
    };
    const events = [_]Kept{
        .{ .note = .{ .text = "opened", .by = "ada" } },
        .{ .count = .{ .n = -42, .big = std.math.maxInt(u64) } },
        .{ .note = .{ .text = "quote \" back\\slash\nnewline \u{e9} \u{1f600}", .by = null } },
        .{ .tags = &.{ "a", "", "c d" } },
        .empty,
        .{ .count = .{ .n = std.math.minInt(i64), .big = 0 } },
        .{ .note = .{ .text = "closed", .by = "\u{0}\u{1f}" } },
    };
    const first_at: i64 = 1_790_000_000_000;
    const segments = [_]struct { base: u64, bytes: []const u8 }{
        .{ .base = 1, .bytes =
        \\{"chronicle":1,"base":1,"root":1746389379}
        \\{"seq":1,"at":1790000000000,"v":1,"p":1746389379,"ev":{"note":{"text":"opened","by":"ada"}},"c":3608083353}
        \\{"seq":2,"at":1790000000001,"v":1,"p":3608083353,"ev":{"count":{"n":-42,"big":18446744073709551615}},"c":2405624118}
        \\{"seq":3,"at":1790000000002,"v":1,"p":2405624118,"ev":{"note":{"text":"quote \" back\\slash\nnewline é 😀","by":null}},"c":2284513303}
        ++ "\n" },
        .{ .base = 4, .bytes =
        \\{"chronicle":1,"base":4,"root":2284513303}
        \\{"seq":4,"at":1790000000003,"v":1,"p":2284513303,"ev":{"tags":["a","","c d"]},"c":755855603}
        \\{"seq":5,"at":1790000000004,"v":1,"p":755855603,"ev":{"empty":{}},"c":483705945}
        \\{"seq":6,"at":1790000000005,"v":1,"p":483705945,"ev":{"count":{"n":-9223372036854775808,"big":0}},"c":4152690782}
        ++ "\n" },
        .{ .base = 7, .bytes =
        \\{"chronicle":1,"base":7,"root":4152690782}
        \\{"seq":7,"at":1790000000006,"v":1,"p":4152690782,"ev":{"note":{"text":"closed","by":"\u0000\u001f"}},"c":4024117481}
        ++ "\n" },
    };
};

test "indexName names the index a segment is written with" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
    defer journal.deinit(io);
    for (1..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    try testing.expectEqualStrings("00000000000000000003.idx", &chronicle.indexName(Seq.fromRaw(3)));
    for ([_]u64{ 1, 3 }) |base| {
        try testing.expect(ws.exists(try ws.segment(base)));
        try testing.expect(ws.exists(try ws.sub(&chronicle.indexName(Seq.fromRaw(base)))));
    }
}

test "a journal written before reads as written, and its records are written again byte for byte" {
    const io = testing.io;
    const J = chronicle.Journal(written_before.Kept);
    var ws = try Workspace.init("log");
    defer ws.deinit();
    for (written_before.segments) |segment| try ws.write(try ws.segment(segment.base), segment.bytes);
    const options: J.Options = .{ .max_segment_records = Records.fromRaw(3), .verify = .full };

    {
        const journal = try J.open(testing.allocator, io, ws.path, options);
        errdefer journal.deinit(io);
        const read = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
        defer read.deinit();
        try expect.equal(written_before.events.len, read.records().len);
        for (read.records(), written_before.events, 0..) |record, event, i| {
            try expect.equal(Seq.fromRaw(i + 1), record.seq);
            try expect.equal(written_before.first_at + @as(i64, @intCast(i)), record.at.raw());
            try expect.equalDeep(event, record.event);
        }

        // Cut back to the second record and append the rest again: the
        // chain is the one already on the disk, so every byte after the cut
        // is the same byte as before, but that the header a rotation writes
        // says besides where the log began.
        try journal.truncateAfter(io, Seq.fromRaw(2));
        try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
        try testing.expect(!ws.exists(try ws.segment(4)));
        try testing.expect(!ws.exists(try ws.segment(7)));
        for (written_before.events[2..], 2..) |event, i| {
            _ = try journal.append(io, .fromRaw(written_before.first_at + @as(i64, @intCast(i))), event, .{});
        }
        try journal.finish(io);
        journal.deinit(io);
    }
    for (written_before.segments) |segment| {
        const root_at = std.mem.find(u8, segment.bytes, "\"root\":").?;
        const said = if (segment.base == 1) "" else "\"oldest\":1,";
        const expected = try std.mem.concat(testing.allocator, u8, &.{ segment.bytes[0..root_at], said, segment.bytes[root_at..] });
        defer testing.allocator.free(expected);
        try testing.expectEqualStrings(expected, try ws.read(try ws.segment(segment.base)));
    }
}

test "a record is the bytes strand writes for it, whatever its event's shape" {
    const io = testing.io;
    const ShapeJournal = chronicle.Journal(Shape);
    var prng: std.Random.DefaultPrng = .init(0x5eed_c4a0);
    const random = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var gpa = fixtureAllocator();
    defer expectNoLeak(&gpa);

    var ws = try Workspace.init("log");
    defer ws.deinit();
    // Every record kept in the tail, as it was written: `Record.bytes` is
    // the line on the disk.
    const journal = try ShapeJournal.open(gpa.allocator(), io, ws.path, .{
        .sync = .never,
        .tail_records = Records.fromRaw(64),
        .max_segment_bytes = Bytes.fromRaw(64 * 1024),
    });
    defer journal.deinit(io);

    for (0..1_000) |round| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const text = try a.dupe(u8, awkward(random, try a.alloc(u8, 96)));
        const inner: Inner = .{
            .a = if (random.boolean()) random.int(u8) else null,
            .b = &.{ text, awkward(random, try a.alloc(u8, 48)) },
            .d = random.enumValue(Hue),
        };
        const boxed = try a.create(Inner);
        boxed.* = inner;
        const shapes = [_]Shape{
            .empty,
            .{ .flag = random.boolean() },
            .{ .small = random.int(i8) },
            .{ .wide = random.int(u64) },
            .{ .signed = random.int(i64) },
            .{ .huge = random.int(u128) },
            .{ .negative = random.int(i128) },
            .{ .text = text },
            .{ .maybe = if (random.boolean()) text else null },
            .{ .hue = random.enumValue(Hue) },
            .{ .list = &.{ random.int(u32), 0, std.math.maxInt(u32) } },
            .{ .fixed = .{ random.int(u16), 0, 7 } },
            .{ .nested = inner },
            .{ .pointer = boxed },
            .{ .many = &.{ null, random.enumValue(Hue) } },
            // Any finite double once strand writes one of every exponent;
            // until then the ones it writes in under its 128-byte spelling.
            .{ .real = (random.float(f64) - 0.5) * 1e12 },
            .{ .tuple = .{ random.int(u8), random.boolean() } },
            .{ .value = .{ .string = text } },
            .{ .@"odd \"tag\"" = random.int(u8) },
        };
        for (shapes, 0..) |shape, i| {
            const stamp: i64 = if (i == 0) std.math.minInt(i64) + @as(i64, @intCast(round)) else random.int(i64);
            _ = try journal.append(io, .fromRaw(stamp), shape, .{});
            const window = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
            defer window.deinit();
            try expectWrittenRecord(Shape, window.records()[window.records().len - 1], 1, true);
        }
    }
}

test "an event holding bytes that are not UTF-8 is refused before anything is written" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const ShapeJournal = chronicle.Journal(Shape);
    const journal = try ShapeJournal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);
    for ([_][]const u8{ "\xff", "a\x80", "\xc3", "\xed\xa0\x80" }) |text| {
        try expect.failure(error.NotRoundTrippable, journal.append(io, .fromRaw(1), .{ .text = text }, .{}));
    }
    try expect.equal(chronicle.beginning, try journal.lastSeq(io));
}

test "a record's envelope is the digits strand writes, at their edges" {
    const io = testing.io;
    const edges_i64 = [_]i64{ std.math.minInt(i64), std.math.minInt(i64) + 1, -100, -99, -10, -9, -1, 0, 1, 9, 10, 99, 100, std.math.maxInt(i64) };
    const edges_u32 = [_]u32{ 1, 9, 10, 99, 100, 101, 999, 1000, std.math.maxInt(u32) };
    for (edges_u32) |version| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const journal = try Journal.open(testing.allocator, io, ws.path, .{
            .sync = .never,
            .schema_version = version,
            .tail_records = Records.fromRaw(edges_i64.len),
        });
        defer journal.deinit(io);
        for (edges_i64) |stamp| {
            _ = try journal.append(io, .fromRaw(stamp), created(@intCast(version % 1000), "x"), .{});
            const window = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
            defer window.deinit();
            try expectWrittenRecord(Event, window.records()[window.records().len - 1], version, true);
        }
    }
}

/// The benchmark's event, and the shape of most: a number and a string.
const Pair = struct { value: u64, padding: []const u8 };

/// A string with nothing in it JSON escapes: what most events carry.
fn clean(random: std.Random, buffer: []u8) []const u8 {
    const pieces = [_][]const u8{ "a", "Z", " ", "0", "/", "~", "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x98\x80", "a longer run of clean bytes" };
    var len: usize = 0;
    for (0..random.uintLessThan(usize, 12)) |_| {
        const pick = pieces[random.uintLessThan(usize, pieces.len)];
        if (len + pick.len > buffer.len) break;
        @memcpy(buffer[len..][0..pick.len], pick);
        len += pick.len;
    }
    return buffer[0..len];
}

test "a record holding a number written with a fraction or an exponent is read as the number, or is a corrupt record" {
    const io = testing.io;
    const Wide = union(enum) { huge: u128, big: i128, count: u64 };
    const WideJournal = chronicle.Journal(Wide);

    // In the written envelope, where the event is read from its bytes, and
    // in an envelope written by hand with a space in it, which is read as
    // its members' bytes first and the event from its own. Past the type
    // they are corrupt records on both, found by the open that reads the
    // tail or by the replay.
    const bad = [_][]const u8{
        \\{"big":1.7014118346046923173168730371588410573e38}
        ,
        \\{"huge":3.402823669209385e38}
        ,
        \\{"count":1.8446744073709552e19}
        ,
    };
    for (bad, 0..) |ev, i| {
        for ([_]bool{ false, true }) |by_hand| {
            var ws = try Workspace.init("log");
            defer ws.deinit();
            var written: Handwritten = try .init(1, 1);
            defer written.deinit();
            if (by_hand) {
                const covered = try testing.allocator.print("{{\"seq\": 1,\"at\":1,\"v\":1,\"p\":1,\"ev\":{s}", .{ev});
                defer testing.allocator.free(covered);
                try written.checked(covered);
            } else try written.record(1, 1, 1, ev);
            try ws.write(try ws.segment(1), written.written());
            const journal = WideJournal.open(testing.allocator, io, ws.path, .{}) catch |err| {
                try expect.equal(error.CorruptRecord, err);
                continue;
            };
            defer journal.deinit(io);
            const walk = try journal.replay(io, Seq.fromRaw(0));
            defer walk.deinit(io);
            expect.failure(error.CorruptRecord, walk.next(io)) catch |err| {
                std.debug.print("case {d}, by hand {}\n", .{ i, by_hand });
                return err;
            };
        }
    }

    // In range, a whole number written with an exponent is read as the
    // number it is, on both paths, from its digits and never through a
    // float: 1.8e38 into a `u128`, seven below the largest `i128`, and 1.5e3
    // into a `u64`.
    const good = [_]struct { ev: []const u8, want: Wide }{
        .{ .ev = "{\"huge\":1.8e38}", .want = .{ .huge = 180_000_000_000_000_000_000_000_000_000_000_000_000 } },
        .{ .ev = "{\"big\":1.7014118346046923173168730371588410572e38}", .want = .{ .big = 170141183460469231731687303715884105720 } },
        .{ .ev = "{\"count\":1.5e3}", .want = .{ .count = 1500 } },
    };
    for (good) |case| {
        for ([_]bool{ false, true }) |by_hand| {
            var ws = try Workspace.init("log");
            defer ws.deinit();
            var written: Handwritten = try .init(1, 1);
            defer written.deinit();
            if (by_hand) {
                const covered = try testing.allocator.print("{{\"seq\": 1,\"at\":1,\"v\":1,\"p\":1,\"ev\":{s}", .{case.ev});
                defer testing.allocator.free(covered);
                try written.checked(covered);
            } else try written.record(1, 1, 1, case.ev);
            try ws.write(try ws.segment(1), written.written());
            const journal = try WideJournal.open(testing.allocator, io, ws.path, .{});
            defer journal.deinit(io);
            const walk = try journal.replay(io, Seq.fromRaw(0));
            defer walk.deinit(io);
            try expect.equal(case.want, (try walk.next(io)).?.event);
            try expect.equal(null, try walk.next(io));
        }
    }
}

test "a journal of events gives them back as appended, through the tail and a replay" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const PairJournal = chronicle.Journal(Pair);

    var prng: std.Random.DefaultPrng = .init(0x9a1e_5eed);
    const random = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Clean strings and awkward ones; through the tail, which reads each
    // record back as it is appended, and through a replay after a reopen.
    var appended: std.ArrayList(Pair) = .empty;
    {
        const journal = try PairJournal.open(testing.allocator, io, ws.path, .{ .sync = .never, .max_segment_bytes = Bytes.fromRaw(16 * 1024) });
        defer journal.deinit(io);
        for (0..500) |i| {
            const padding = if (random.boolean())
                try a.dupe(u8, clean(random, try a.alloc(u8, 200)))
            else
                try a.dupe(u8, awkward(random, try a.alloc(u8, 96)));
            const pair: Pair = .{ .value = random.int(u64), .padding = padding };
            try appended.append(a, pair);
            _ = try journal.append(io, .fromRaw(@intCast(i)), pair, .{});
            const window = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
            defer window.deinit();
            try expect.equalDeep(pair, window.records()[window.records().len - 1].event);
        }
    }

    const journal = try PairJournal.open(testing.allocator, io, ws.path, .{ .access = .read });
    defer journal.deinit(io);
    const walk = try journal.replay(io, Seq.fromRaw(0));
    defer walk.deinit(io);
    var seen: usize = 0;
    while (try walk.next(io)) |record| : (seen += 1) {
        try expect.equalDeep(appended.items[seen], record.event);
    }
    try expect.equal(appended.items.len, seen);
}

test "an append that keeps no record allocates nothing" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    var counting: shakedown.alloc.Counting = .init(testing.allocator);
    const journal = try Journal.open(counting.allocator(), io, ws.path, .{
        .sync = .never,
        .tail_records = Records.fromRaw(0),
        .tail_bytes = Bytes.fromRaw(0),
    });
    defer journal.deinit(io);

    // The first of each call sizes what the journal reuses after it.
    _ = try journal.append(io, .fromRaw(1), created(1, "a name of some length"), .{});
    var batch: [10]Journal.Entry = undefined;
    for (&batch, 0..) |*entry, i| entry.* = .{ .at = .fromRaw(@intCast(i)), .event = created(@intCast(i), "a name of some length") };
    _ = try journal.appendAll(io, &batch, .{});
    const settled = grown(&counting);

    for (0..200) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "a name of some length"), .{});
    for (0..20) |_| _ = try journal.appendAll(io, &batch, .{});
    try expect.equal(settled, grown(&counting));

    // And what it wrote is what a reader reads.
    const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read });
    defer reader.deinit(io);
    try expect.equal(Records.fromRaw(1 + 10 + 200 + 20 * 10), try reader.verify(io));
}

//========================================================================
// Size.
//========================================================================

test "two hundred thousand records open and replay within bounded memory" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const count = 200_000;
    {
        // A fixture, not what is under test: batched, unsynced, no tail.
        var gpa = fixtureAllocator();
        defer expectNoLeak(&gpa);
        const journal = try Journal.open(gpa.allocator(), io, ws.path, .{ .sync = .never, .tail_records = Records.fromRaw(0) });
        defer journal.deinit(io);
        try fill(io, journal, 0, count - 1, "a name of some length");
        try testing.expect((try journal.segmentCount(io)) > 1);
    }

    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);

    try expect.equal(Seq.fromRaw(count), try journal.lastSeq(io));

    // Loose on purpose: record-sized working memory is the newest segment and
    // the tail. Fixed-size segment metadata is accounted separately.
    try testing.expect(scalar.atMost(Records.fromRaw(quiescent(journal).tail.entries.items.len), (try journal.openedWith(io)).tail_records));
    var held: usize = 0;
    for (quiescent(journal).tail.entries.items) |*owned| held += owned.arena.queryCapacity();
    try testing.expect(held < 4 * 1024 * 1024);

    // And a fold over the whole of it still holds one record at a time.
    var counted: Registry = .{};
    try journal.subscribe(io, &.{&counted.sink}, chronicle.beginning);
    try expect.equal(@as(u64, count), counted.totals.last);
    try expect.equal(@as(u32, count), counted.totals.events);
}

//========================================================================
// Fuzzing.
//
// A journal file is written by the program that owns it, so these are not
// about hostile input; they are about the crash cases, which produce file
// contents nobody chose. Each is a shakedown `check` property: under `zig
// build test` it runs the examples beside it and then seeded cases, and
// `zig build test --fuzz` explores further.
//========================================================================

/// The line that starts a segment file, in front of everything the fuzzer
/// generates: what is being fuzzed is the records, not whether a file with no
/// framing on it is read (it is not; there is an example for that below).
const a_header = "{\"chronicle\":1,\"base\":1,\"root\":0}\n";

/// One record as this version writes it: the first in its file, so its
/// back-link is the file's root, and its checksum is of everything in the
/// line before `,"c":`.
const a_record = "{\"seq\":1,\"at\":1,\"v\":1,\"p\":0,\"ev\":{\"created\":{\"id\":1,\"name\":\"x\"}},\"c\":4192667910}\n";
/// The one after it, linked to it.
const a_second_record = "{\"seq\":2,\"at\":2,\"v\":1,\"p\":4192667910,\"ev\":{\"created\":{\"id\":2,\"name\":\"x\"}},\"c\":2775085038}\n";

/// Inputs worth keeping as examples: the empty file, a whole record, a record cut
/// off mid-write, and the shapes that have to be refused by name.
const open_examples = [_][]const u8{
    "",
    "\n",
    "\n\n",
    // An empty line, then a reservation's zero: refused, and left as found.
    "\n\x00",
    "{",
    a_record,
    a_record ++ a_second_record,
    a_record ++ "{\"seq\":2,\"at\":2,\"v\":1,\"p\":4192667910,\"ev\":{\"crea",
    // The zeros a writer's reservation leaves, after a whole record and
    // after half of one.
    a_record ++ &@as([64]u8, @splat(0)),
    a_record ++ "{\"seq\":2,\"at\":2" ++ &@as([64]u8, @splat(0)),
    // A record whose checksum is not its own, and one that does not link to
    // the record before it.
    a_record ++ "{\"seq\":2,\"at\":2,\"v\":1,\"p\":4192667910,\"ev\":{\"created\":{\"id\":2,\"name\":\"x\"}},\"c\":0}\n",
    a_record ++ "{\"seq\":2,\"at\":2,\"v\":1,\"p\":7,\"ev\":{\"created\":{\"id\":2,\"name\":\"x\"}},\"c\":2105350390}\n",
    "{\"seq\":1,\"at\":1,\"v\":1,\"p\":0,\"ev\":null,\"c\":4294967296}\n",
    "{\"seq\":1,\"c\":0,\"at\":1,\"v\":1,\"p\":0,\"ev\":null}\n",
    "{\"seq\":0,\"at\":0,\"v\":1,\"p\":0,\"ev\":{\"removed\":{\"id\":1}}}\n",
    "{\"seq\":9223372036854775807,\"at\":0,\"v\":1,\"p\":0,\"ev\":{\"removed\":{\"id\":1}}}\n",
    "{\"seq\":1,\"at\":1,\"v\":4294967296,\"p\":0,\"ev\":null}\n",
    "{\"seq\":1,\"at\":1,\"v\":1,\"p\":0,\"ev\":{\"created\":{\"id\":-1,\"name\":null}}}\n",
    "[[[[[[[[[[[[[[[[[[[[\n",
    "\x00\xff\xfe\n",
};

/// Every record a walk from `position` hands on, by sequence number, each
/// checked to be the record `fill`-style appends made for it; and where the
/// walk ended.
fn resumeFrom(io: Io, journal: *Journal, position: chronicle.Position, seqs: *std.ArrayList(u64)) !chronicle.Position {
    const walk = try journal.replayAt(io, position);
    defer walk.deinit(io);
    while (try walk.next(io)) |record| {
        try expect.equal(try aegis.int.cast(u32, record.seq.raw()), record.event.created.id);
        try seqs.append(testing.allocator, record.seq.raw());
    }
    return walk.position();
}

/// `seqs` is `first` through `last`, in order, and then emptied.
fn expectRun(seqs: *std.ArrayList(u64), first: u64, last: u64) !void {
    defer seqs.clearRetainingCapacity();
    try expect.equal(@as(usize, @intCast(last + 1 - first)), seqs.items.len);
    for (seqs.items, first..) |seq, want| try expect.equal(want, seq);
}

test "a replay picks up where the last one stopped, across batches and rotations" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var journal = try Journal.open(testing.allocator, io, ws.path, small(7, 4));
    defer journal.deinit(io);
    var seqs: std.ArrayList(u64) = .empty;
    defer seqs.deinit(testing.allocator);

    // An empty log: a walk that read nothing hands back its cursor alone.
    var position = try resumeFrom(io, journal, .after(Seq.fromRaw(0)), &seqs);
    try expect.equal(chronicle.Position.after(Seq.fromRaw(0)), position);

    for (1..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "one"), .{});
    position = try resumeFrom(io, journal, position, &seqs);
    try expectRun(&seqs, 1, 10);
    try expect.equal(Seq.fromRaw(10), position.cursor);
    try expect.equal(Seq.fromRaw(8), position.last.?.segment);

    // Nothing new: nothing, and the same place.
    try expect.equal(position, try resumeFrom(io, journal, position, &seqs));
    try expectRun(&seqs, 1, 0);

    // One at a time, a batch that crosses three rotations, records whose
    // durability rides with the next flush: each pass is what came since.
    _ = try journal.append(io, .fromRaw(11), created(11, "one"), .{});
    position = try resumeFrom(io, journal, position, &seqs);
    try expectRun(&seqs, 11, 11);
    try fill(io, journal, 12, 40, "batch");
    position = try resumeFrom(io, journal, position, &seqs);
    try expectRun(&seqs, 12, 40);
    for (41..44) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "later"), .{ .durability = .deferred });
    position = try resumeFrom(io, journal, position, &seqs);
    try expectRun(&seqs, 41, 43);
    try expect.equal(Seq.fromRaw(43), position.cursor);

    // A walk stopped part of the way hands back where it stopped.
    {
        const walk = try journal.replay(io, Seq.fromRaw(5));
        defer walk.deinit(io);
        for (6..9) |_| _ = (try walk.next(io)).?;
        position = walk.position();
    }
    try expect.equal(Seq.fromRaw(8), position.cursor);
    try expect.equal(Seq.fromRaw(8), position.last.?.seq);
    _ = try resumeFrom(io, journal, position, &seqs);
    try expectRun(&seqs, 9, 43);

    // A replay from a cursor steps over the records at and before it, and
    // the last one it stepped over is where it stands.
    {
        const walk = try journal.replay(io, Seq.fromRaw(43));
        defer walk.deinit(io);
        try expect.equal(null, try walk.next(io));
        position = walk.position();
    }
    try expect.equal(Seq.fromRaw(43), position.last.?.seq);

    // The position is data: another journal on the directory takes it.
    journal.deinit(io);
    journal = try Journal.open(testing.allocator, io, ws.path, small(7, 4));
    _ = try journal.append(io, .fromRaw(44), created(44, "reopened"), .{});
    _ = try resumeFrom(io, journal, position, &seqs);
    try expectRun(&seqs, 44, 44);
}

test "a re-armed replay allocates nothing on follow-up passes" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const writer = try Journal.open(testing.allocator, io, ws.path, .{
        .sync = .never,
        .tail_records = Records.fromRaw(0),
        .tail_bytes = Bytes.fromRaw(0),
    });
    defer writer.deinit(io);
    _ = try writer.append(io, .fromRaw(1), created(1, "a follower record"), .{});

    var counting: shakedown.alloc.Counting = .init(testing.allocator);
    const reader = try Journal.open(counting.allocator(), io, ws.path, .{ .access = .read });
    defer reader.deinit(io);
    const walk = try reader.replayAt(io, .after(Seq.fromRaw(0)));
    defer walk.deinit(io);
    try expect.equal(Seq.fromRaw(1), (try walk.next(io)).?.seq);
    try expect.equal(null, try walk.next(io));

    // Warm the same path as every later wake, then count from here.
    _ = try writer.append(io, .fromRaw(2), created(2, "a follower record"), .{});
    try walk.rearmAt(io, walk.position());
    try expect.equal(Seq.fromRaw(2), (try walk.next(io)).?.seq);
    try expect.equal(null, try walk.next(io));
    const settled = grown(&counting);

    for (3..67) |i| {
        _ = try writer.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "a follower record"), .{});
        const at = walk.position();
        try walk.rearmAt(io, at);
        try expect.equal(Seq.fromRaw(@intCast(i)), (try walk.next(io)).?.seq);
        try expect.equal(null, try walk.next(io));
        try walk.rearmAt(io, walk.position());
        try expect.equal(null, try walk.next(io));
    }
    try expect.equal(settled, grown(&counting));
}

test "a replay that stopped at an unfinished record reads it once it is whole" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    var whole: Handwritten = try .init(1, 1);
    defer whole.deinit();
    for (1..5) |i| {
        var buffer: [64]u8 = undefined;
        const ev = try std.mem.print(&buffer, "{{\"created\":{{\"id\":{d},\"name\":\"n\"}}}}", .{i});
        try whole.record(i, 1, 1, ev);
    }
    const bytes = whole.written();
    // The fourth record half written, as a writer in another process leaves
    // it between two of its writes.
    const fourth = std.mem.findScalarLast(u8, bytes[0 .. bytes.len - 1], '\n').? + 1;
    const torn = bytes[0 .. fourth + (bytes.len - fourth) / 2];
    try ws.write(try ws.segment(1), torn);

    const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read });
    defer reader.deinit(io);
    var seqs: std.ArrayList(u64) = .empty;
    defer seqs.deinit(testing.allocator);
    var position = try resumeFrom(io, reader, .after(Seq.fromRaw(0)), &seqs);
    try expectRun(&seqs, 1, 3);
    try expect.equal(Bytes.fromRaw(fourth), position.last.?.end);

    // Still half: still nothing, and still in front of it.
    try expect.equal(position, try resumeFrom(io, reader, position, &seqs));
    try expectRun(&seqs, 1, 0);

    try ws.write(try ws.segment(1), bytes);
    position = try resumeFrom(io, reader, position, &seqs);
    try expectRun(&seqs, 4, 4);

    // A writer that crashed mid-record and was opened again drops the half
    // and writes the next record in its place: the position before it is
    // good, and the walk reads what was written there.
    {
        const writer = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer writer.deinit(io);
        _ = try writer.append(io, .fromRaw(5), created(5, "after"), .{});
        _ = try writer.append(io, .fromRaw(6), created(6, "after"), .{});
    }
    const segment = try ws.read(try ws.segment(1));
    const sixth = std.mem.findScalarLast(u8, segment[0 .. segment.len - 1], '\n').? + 1;
    try ws.write(try ws.segment(1), segment[0 .. sixth + 10]);
    {
        const writer = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer writer.deinit(io);
        _ = try writer.append(io, .fromRaw(6), created(6, "again"), .{});
    }
    _ = try resumeFrom(io, reader, position, &seqs);
    try expectRun(&seqs, 5, 6);
}

test "a position into bytes the log no longer holds is refused, never read" {
    const io = testing.io;
    var seqs: std.ArrayList(u64) = .empty;
    defer seqs.deinit(testing.allocator);

    // Records 1 to 60, ten to a segment; a reader that got to 35, in the
    // segment named 31.
    const Setup = struct {
        fn at35(sub_io: Io, journal: *Journal) !chronicle.Position {
            try fill(sub_io, journal, 1, 60, "n");
            const walk = try journal.replay(sub_io, Seq.fromRaw(0));
            defer walk.deinit(sub_io);
            for (0..35) |_| _ = (try walk.next(sub_io)).?;
            return walk.position();
        }
    };

    {
        // A compaction that dropped records the reader had not read.
        var ws = try Workspace.init("ahead");
        defer ws.deinit();
        const journal = try Journal.open(testing.allocator, io, ws.path, small(10, 4));
        defer journal.deinit(io);
        const position = try Setup.at35(io, journal);
        try expect.equal(Seq.fromRaw(31), position.last.?.segment);
        try journal.compact(io, Seq.fromRaw(45));
        try expect.failure(error.StalePosition, journal.replayAt(io, position));
        // What the reader missed, said by the numbers.
        try testing.expect(scalar.below(scalar.following(position.cursor), try journal.oldestSeq(io)));
    }
    {
        // A compaction that rewrote the reader's segment and dropped nothing
        // it had not read: refused all the same, and a replay from its
        // cursor is the way on.
        var ws = try Workspace.init("inside");
        defer ws.deinit();
        const journal = try Journal.open(testing.allocator, io, ws.path, small(10, 4));
        defer journal.deinit(io);
        const position = try Setup.at35(io, journal);
        try journal.compact(io, Seq.fromRaw(33));
        try expect.failure(error.StalePosition, journal.replayAt(io, position));
        _ = try resumeFrom(io, journal, .after(position.cursor), &seqs);
        try expectRun(&seqs, 36, 60);
    }
    {
        // A compaction behind the reader's segment leaves its bytes where
        // they were, and the walk goes on.
        var ws = try Workspace.init("behind");
        defer ws.deinit();
        const journal = try Journal.open(testing.allocator, io, ws.path, small(10, 4));
        defer journal.deinit(io);
        const position = try Setup.at35(io, journal);
        try journal.compact(io, Seq.fromRaw(25));
        _ = try resumeFrom(io, journal, position, &seqs);
        try expectRun(&seqs, 36, 60);
        _ = try journal.dropSegmentsBefore(io, Seq.fromRaw(40));
        try expect.failure(error.StalePosition, journal.replayAt(io, position));
    }
    {
        // The log cut behind the reader and written again: the same
        // records at the same places, byte for byte but one letter, which
        // only the checksum tells apart.
        var ws = try Workspace.init("cut");
        defer ws.deinit();
        const journal = try Journal.open(testing.allocator, io, ws.path, small(10, 4));
        defer journal.deinit(io);
        const position = try Setup.at35(io, journal);
        try journal.truncateAfter(io, Seq.fromRaw(32));
        try fill(io, journal, 33, 50, "m");
        try expect.failure(error.StalePosition, journal.replayAt(io, position));
        // Cut to shorter than the position and not written again.
        try journal.truncateAfter(io, Seq.fromRaw(32));
        try expect.failure(error.StalePosition, journal.replayAt(io, position));
    }
}

test "a replay can be re-armed across segment rotations" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 4));
    defer journal.deinit(io);
    const walk = try journal.replayAt(io, .after(Seq.fromRaw(0)));
    defer walk.deinit(io);

    for (1..12) |i| {
        _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "rotating"), .{});
        try walk.rearmAt(io, walk.position());
        try expect.equal(Seq.fromRaw(@intCast(i)), (try walk.next(io)).?.seq);
        try expect.equal(null, try walk.next(io));
    }
    try testing.expect((try journal.segmentCount(io)) > 2);

    const old = walk.position();
    try journal.truncateAfter(io, Seq.fromRaw(8));
    try expect.failure(error.StalePosition, walk.rearmAt(io, old));
    try walk.rearmAt(io, .after(Seq.fromRaw(8)));
    try expect.equal(null, try walk.next(io));
    _ = try journal.append(io, .fromRaw(9), created(9, "after truncation"), .{});
    try walk.rearmAt(io, walk.position());
    try expect.equal(Seq.fromRaw(9), (try walk.next(io)).?.seq);
}

test "open of arbitrary segment contents, and the repair it promises" {
    for (open_examples) |bytes| try checkOpen(testing.io, bytes);
    try shakedown.check(testing.allocator, {}, fuzzOpen, .{ .cases = 48 });
}

fn fuzzOpen(_: void, c: *shakedown.Case) anyerror!void {
    // Bounded so that a generated run of `[` cannot recurse the JSON parser
    // deeper than a stack holds. A journal record is not adversarial input.
    var buffer: [1024]u8 = undefined;
    try checkOpen(std.testing.io, gen.bytesInto(c.source, &buffer));
}

fn checkOpen(io: std.Io, bytes: []const u8) anyerror!void {
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const name = try ws.segment(1);
    const whole = try testing.allocator.alloc(u8, a_header.len + bytes.len);
    defer testing.allocator.free(whole);
    @memcpy(whole[0..a_header.len], a_header);
    @memcpy(whole[a_header.len..], bytes);
    try ws.write(name, whole);

    // `.fail` is the mode that refuses a record the writer did not finish
    // rather than dropping it: nothing it opens has anything dropped, and a
    // file it refuses is left exactly as it was found.
    if (Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail })) |opened| {
        var journal = opened;
        journal.deinit(io);
        // A close lets go of space that was reserved and never written into,
        // which is zeros at the end and nothing else.
        const after = try ws.read(name);
        try testing.expect(after.len <= whole.len);
        try testing.expectEqualStrings(whole[0..after.len], after);
        for (whole[after.len..]) |byte| try expect.equal(@as(u8, 0), byte);
    } else |_| {
        try testing.expectEqualStrings(whole, try ws.read(name));
    }

    // `.drop` promises a log the next append can extend. Whatever it made of
    // these bytes, appending to it and opening again has to agree.
    var held: u64 = 0;
    {
        const journal = Journal.open(testing.allocator, io, ws.path, .{}) catch |err| {
            try testing.expect(err != error.TruncatedRecord);
            return;
        };
        defer journal.deinit(io);
        _ = journal.append(io, .fromRaw(2), created(2, "after the repair"), .{}) catch |err| {
            // The one refusal a well-formed journal can still give: the last
            // sequence number a JSON integer can hold is already taken.
            try expect.equal(error.SequenceExhausted, err);
            return;
        };
        held = (try journal.lastSeq(io)).raw();
    }

    const reopened = try Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail });
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(held), try reopened.lastSeq(io));
    try expect.equal(Bytes.fromRaw(0), (try reopened.status(io)).dropped_bytes);
}

/// Arbitrary bytes where the line that says what the file is should be.
const framing_examples = [_][]const u8{
    "",
    "\n",
    "{\"chronicle\":1,\"base\":1,\"root\":0}\n",
    "{\"chronicle\":2,\"base\":1,\"root\":0}\n",
    "{\"chronicle\":3,\"base\":1,\"root\":0}\n",
    "{\"chronicle\":4,\"base\":1,\"root\":0}\n",
    "{\"chronicle\":1,\"base\":9,\"root\":0}\n",
    "{\"chronicle\":1,\"base\":9,\"oldest\":1,\"root\":0}\n",
    "{\"chronicle\":1,\"base\":1,\"oldest\":1,\"root\":0}\n",
    "{\"chronicle\":1,\"base\":1}\n",
    "{\"seq\":1,\"at\":1,\"v\":1,\"ev\":{}}\n",
    "chronicle\n",
};

test "a segment whose first line is arbitrary" {
    for (framing_examples) |bytes| try checkFraming(testing.io, bytes);
    try shakedown.check(testing.allocator, {}, fuzzFraming, .{ .cases = 48 });
}

fn fuzzFraming(_: void, c: *shakedown.Case) anyerror!void {
    var buffer: [256]u8 = undefined;
    try checkFraming(std.testing.io, gen.bytesInto(c.source, &buffer));
}

fn checkFraming(io: std.Io, head: []const u8) anyerror!void {
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const name = try ws.segment(1);
    const whole = try testing.allocator.alloc(u8, head.len + a_record.len);
    defer testing.allocator.free(whole);
    @memcpy(whole[0..head.len], head);
    @memcpy(whole[head.len..], a_record);
    try ws.write(name, whole);

    // A file whose first line does not say what it is must be refused by
    // name -- never read as if its records were this version's.
    const journal = Journal.open(testing.allocator, io, ws.path, .{}) catch |err| {
        switch (err) {
            error.UnsupportedFormat, error.CorruptRecord, error.DiscontinuousSeq, error.BrokenChain, error.ChecksumMismatch => return,
            else => return err,
        }
    };
    defer journal.deinit(io);
    // If it opened, the first line was a header of a format this version
    // reads (1, 2 for a segment holding removed records' stubs, or 3 for one
    // the log may begin at), and the records behind it are the ones the log
    // holds.
    try testing.expect(std.mem.startsWith(u8, whole, "{\"chronicle\":1,\"base\":1,") or
        std.mem.startsWith(u8, whole, "{\"chronicle\":2,\"base\":1,") or
        std.mem.startsWith(u8, whole, "{\"chronicle\":3,\"base\":1,"));
    _ = try journal.verify(io);
}

const index_examples = [_][]const u8{
    "",
    "chridx\x02\n",
    "chridx\x03\n",
    "chridx\x04\n",
    "chridx\x04\n" ++ &@as([88]u8, @splat(0)),
    "chridx\x04\n" ++ &@as([88]u8, @splat(0xff)),
    "chridx\x03\n" ++ &@as([88]u8, @splat(0)),
    "chridx\x03\n" ++ &@as([88]u8, @splat(0)) ++ &@as([24]u8, @splat(0)),
    "chridx\x03\n" ++ &@as([88]u8, @splat(0xff)),
    "not an index at all",
    "chridx\x03\n" ++ "\x3f\x00\x00\x00\x00\x00\x00\x00" ++ &@as([80]u8, @splat(0)),
};

test "an arbitrary index file is a cache, never an answer" {
    for (index_examples) |bytes| try checkIndex(testing.io, bytes);
    try shakedown.check(testing.allocator, {}, fuzzIndex, .{ .cases = 48 });
}

fn fuzzIndex(_: void, c: *shakedown.Case) anyerror!void {
    var buffer: [512]u8 = undefined;
    try checkIndex(std.testing.io, gen.bytesInto(c.source, &buffer));
}

fn checkIndex(io: std.Io, bytes: []const u8) anyerror!void {
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
        defer journal.deinit(io);
        for (1..10) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }
    try ws.write(try ws.index(1), bytes);
    try ws.write(try ws.index(4), bytes);

    // Whatever the sidecar says, the records are what the segments hold.
    const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1));
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(9), try journal.lastSeq(io));
    for ([_]u64{ 0, 1, 4, 5, 8 }) |cursor| {
        const walk = try journal.replay(io, Seq.fromRaw(cursor));
        defer walk.deinit(io);
        var seen = cursor;
        while (try walk.next(io)) |record| {
            seen += 1;
            try expect.equal(Seq.fromRaw(seen), record.seq);
        }
        try expect.equal(@as(u64, 9), seen);
    }
}

// A sequence of calls, and a crash somewhere in the middle of what they
// wrote. The targets above fuzz the contents of a file; this one fuzzes the
// order of the operations that produce one, which is where the crash cases
// this package exists for actually come from.
//
// The invariant after the crash is the one every promise rests on: the log
// opens, every surviving record passes its checksum and links to the one
// before it, and the next append continues its sequence.
test "a sequence of calls, cut off part-way through" {
    try shakedown.check(testing.allocator, {}, fuzzCrash, .{ .cases = 64 });
}

fn fuzzCrash(_: void, c: *shakedown.Case) anyerror!void {
    const io = std.testing.io;
    const helper = try lockHelper();
    defer testing.allocator.free(helper);

    var ws = try Workspace.init("log");
    defer ws.deinit();
    errdefer dumpJournalFiles(&ws);

    // The writer's own seed, and with it the instruction it is killed at.
    const seed = gen.int(c.source, u64);
    var seed_buffer: [32]u8 = undefined;
    const seed_text = try std.mem.print(&seed_buffer, "{d}", .{seed});

    // The helper loops over append, batch, compaction, truncation, retention,
    // backup and snapshot in its own process. Once mutation has begun, the
    // fuzzed delay chooses a real instruction at which the operating system
    // kills it; no defer or error cleanup in the writer gets to run.
    var child = try std.process.spawn(io, .{
        .argv = &.{ helper, ws.path, "crash", seed_text },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    defer child.kill(io);
    var output_buffer: [64]u8 = undefined;
    var output = child.stdout.?.readerStreaming(io, &output_buffer);
    try testing.expectEqualStrings("locked", try helperLine(&output.interface));
    try testing.expectEqualStrings("mutating", try helperLine(&output.interface));
    const delay_ns = 100_000 + seed % 10_000_000;
    try (Io.Clock.Duration{
        .clock = .awake,
        .raw = .fromNanoseconds(@intCast(delay_ns)),
    }).sleep(io);
    child.kill(io);

    const options: PingJournal.Options = .{
        .sync = .never,
        .max_segment_records = Records.fromRaw(4),
        .max_segment_bytes = Bytes.fromRaw(1 << 20),
        .tail_records = Records.fromRaw(3),
        .preallocate_bytes = Bytes.fromRaw(512),
    };

    var held: u64 = 0;
    {
        const journal = try PingJournal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);

        // Every record that survived the killed operation is continuous,
        // checksummed and linked, and the journal can continue from it.
        held = (try journal.lastSeq(io)).raw();
        const counted = try journal.verify(io);
        const numbers = try journal.stats(io);
        try expect.equal(counted, numbers.records);
        if (counted != Records.fromRaw(0)) {
            try expect.equal(Seq.fromRaw(held), numbers.newest_seq);
            try expect.equal(counted, scalar.span(numbers.oldest_seq, Seq.fromRaw(held)).?);
        }

        // And it is a log that goes on: the next record takes the next
        // number.
        try expect.equal(Seq.fromRaw(held + 1), (try journal.append(io, .fromRaw(1), .{ .ping = 1 }, .{})).seq);
    }

    // Reopening finds it, with nothing left to repair.
    const reopened = try PingJournal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail });
    defer reopened.deinit(io);
    try expect.equal(Seq.fromRaw(held + 1), try reopened.lastSeq(io));
    try expect.equal(Bytes.fromRaw(0), (try reopened.status(io)).dropped_bytes);
    try expect.equal(scalar.span(try reopened.oldestSeq(io), Seq.fromRaw(held + 1)).?, try reopened.verify(io));
}

/// What a killed writer left behind, printed when the log it left cannot be
/// opened or continued: the name, size and bytes of every file in the
/// journal. A kill lands where the machine's timing puts it, so a failure
/// seen once is reproduced from these bytes and not from the seed.
fn dumpJournalFiles(ws: *Workspace) void {
    const io = testing.io;
    const dir = ws.root.openDir(io, ws.name, .{ .iterate = true }) catch |err| {
        std.debug.print("journal directory: {s}\n", .{@errorName(err)});
        return;
    };
    defer dir.close(io);
    var files = dir.iterate();
    while (files.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const bytes = dir.readFileAlloc(io, entry.name, ws.arena.allocator(), .limited(16 * 1024)) catch |err| {
            std.debug.print("{s}: {s}\n", .{ entry.name, @errorName(err) });
            continue;
        };
        std.debug.print("{s} ({d} bytes): {x}\n", .{ entry.name, bytes.len, bytes });
    }
}

/// A named reader's cursor is the one file a journal opened for reading
/// writes, and the only one whose contents come from outside the log.
const cursor_examples = [_][]const u8{
    "",
    "{}",
    "{\"fmt\":1,\"seq\":0}",
    "{\"fmt\":1,\"seq\":4}",
    "{\"fmt\":1,\"seq\":-1}",
    "{\"fmt\":1,\"seq\":18446744073709551615}",
    "{\"fmt\":1,\"seq\":\"four\"}",
    "{\"fmt\":2,\"seq\":4}",
    "{\"seq\":4}",
    "not json",
    "[4]",
};

test "an arbitrary cursor file names a place in the log or an error" {
    for (cursor_examples) |bytes| try checkCursor(testing.io, bytes);
    try shakedown.check(testing.allocator, {}, fuzzCursor, .{ .cases = 48 });
}

fn fuzzCursor(_: void, c: *shakedown.Case) anyerror!void {
    var buffer: [512]u8 = undefined;
    try checkCursor(std.testing.io, gen.bytesInto(c.source, &buffer));
}

fn checkCursor(io: std.Io, bytes: []const u8) anyerror!void {
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        for (1..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }
    try ws.write(try ws.sub("reports.cursor"), bytes);

    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);

    // Whatever the file says, the answer is a cursor or a named error --
    // never a walk that reads past the end of the log or before its start.
    const reader = journal.tailer(io, "reports") catch |err| switch (err) {
        error.CorruptCursor, error.UnsupportedFormat => return,
        else => return err,
    };
    defer reader.deinit();

    const walk = try reader.replay(io);
    defer walk.deinit(io);
    var seen: u64 = 0;
    while (try walk.next(io)) |record| {
        try testing.expect(scalar.below(try reader.cursor(io), record.seq));
        seen += 1;
    }
    try expect.equal(scalar.span(scalar.following(try reader.cursor(io)), Seq.fromRaw(5)) orelse Records.fromRaw(0), Records.fromRaw(seen));

    // And committing over it leaves a file the next open reads back.
    try reader.commit(io, Seq.fromRaw(3));
    const again = try journal.tailer(io, "reports");
    defer again.deinit();
    try expect.equal(Seq.fromRaw(3), (try again.cursor(io)));
}

const snapshot_examples = [_][]const u8{
    "",
    "{}",
    "{\"seq\":1,\"state\":\"\"}",
    "{\"seq\":1,\"state\":\"aGk=\"}",
    "{\"seq\":1,\"state\":\"not base64!\"}",
    "{\"seq\":-1,\"state\":\"aGk=\"}",
    "{\"state\":\"aGk=\"}",
    "[1,2,3]",
};

test "an open over an arbitrary snapshot file" {
    for (snapshot_examples) |bytes| try checkSnapshot(testing.io, bytes);
    try shakedown.check(testing.allocator, {}, fuzzSnapshot, .{ .cases = 48 });
}

fn fuzzSnapshot(_: void, c: *shakedown.Case) anyerror!void {
    var buffer: [1024]u8 = undefined;
    try checkSnapshot(std.testing.io, gen.bytesInto(c.source, &buffer));
}

fn checkSnapshot(io: std.Io, bytes: []const u8) anyerror!void {
    var ws = try Workspace.init("log");
    defer ws.deinit();
    try ws.write(try ws.segment(1), a_header ++ a_record);
    try ws.write(try ws.sub(chronicle.snapshot_name), bytes);

    // A bad snapshot must be an error the caller can name -- never a journal
    // that opens with a wrong starting point.
    const journal = Journal.open(testing.allocator, io, ws.path, .{}) catch |err| {
        try expect.equal(error.CorruptSnapshot, err);
        return;
    };
    defer journal.deinit(io);
    const copied_tail_37 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer copied_tail_37.deinit();
    try expect.equal(@as(usize, 1), copied_tail_37.records().len);
    if (try journal.loadSnapshot(testing.allocator, io)) |snapshot| {
        defer snapshot.deinit();
        // Whatever sequence number the file claimed, a cursor is clamped to
        // what the journal holds rather than indexing past it.
        const copied_tail_38 = try journal.copySince(testing.allocator, io, snapshot.seq);
        defer copied_tail_38.deinit();
        const copied_tail_39 = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
        defer copied_tail_39.deinit();
        try testing.expect(copied_tail_38.records().len <= copied_tail_39.records().len);
    }
}

//========================================================================
// Round trips, damage, records and stray files over generated input.
//========================================================================

/// A name for an event: bytes that need escaping, bytes that are not UTF-8,
/// and ordinary letters, so a round trip is asked of every kind of string.
fn generateName(s: *shakedown.Source, buf: []u8) []u8 {
    const pieces = [_][]const u8{ "a", "\"", "\\", "\n", "\x00", "\x1f", "\u{e9}", "\u{1f600}", "/", " " };
    var end: usize = 0;
    while (s.more(3)) {
        const piece = pieces[gen.intRange(s, usize, 0, pieces.len - 1)];
        if (end + piece.len > buf.len) break;
        @memcpy(buf[end..][0..piece.len], piece);
        end += piece.len;
    }
    return buf[0..end];
}

/// A fold any sequence of records can be put through: every field of every
/// record, in order. Two folds agree exactly when they saw the same records.
const Digest = struct {
    hash: std.hash.Wyhash = .init(0),
    records: u64 = 0,
    sink: Journal.Sink = .{ .applyFn = applySink },

    fn applySink(sink: *Journal.Sink, _: Io, record: Journal.Record) Journal.SinkError!void {
        const self: *Digest = @fieldParentPtr("sink", sink);
        self.apply(record.seq.raw(), record.at.raw(), record.event);
    }

    fn apply(self: *Digest, seq: u64, at: i64, event: Event) void {
        self.records += 1;
        self.hash.update(std.mem.asBytes(&seq));
        self.hash.update(std.mem.asBytes(&at));
        self.hash.update(@tagName(event));
        switch (event) {
            inline .created, .renamed => |e| {
                self.hash.update(std.mem.asBytes(&e.id));
                self.hash.update(std.mem.asBytes(&e.name.len));
                self.hash.update(e.name);
            },
            .removed => |e| self.hash.update(std.mem.asBytes(&e.id)),
            .unknown => {},
        }
    }

    fn final(self: *Digest) u64 {
        return self.hash.final() ^ self.records;
    }
};

fn expectSameEvent(expected: Event, actual: Event) !void {
    try expect.equal(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .created => |e| {
            try expect.equal(e.id, actual.created.id);
            try testing.expectEqualStrings(e.name, actual.created.name);
        },
        .renamed => |e| {
            try expect.equal(e.id, actual.renamed.id);
            try testing.expectEqualStrings(e.name, actual.renamed.name);
        },
        .removed => |e| try expect.equal(e.id, actual.removed.id),
        .unknown => return error.TestUnexpectedUnknown,
    }
}

/// Every record after `cursor`, checked against what was appended and the
/// bytes it was first read back as, and folded.
fn expectReplayed(journal: *Journal, cursor: u64, appended: []const Journal.Entry, lines: []const []const u8) !u64 {
    const io = testing.io;
    var fold: Digest = .{};
    const walk = try journal.replay(io, Seq.fromRaw(cursor));
    defer walk.deinit(io);
    var seq = @min(cursor, appended.len);
    while (try walk.next(io)) |record| {
        seq += 1;
        try expect.equal(Seq.fromRaw(seq), record.seq);
        try expect.equal(appended[seq - 1].at, record.at);
        try expect.equal(@as(u32, 1), record.version);
        try expectSameEvent(appended[seq - 1].event, record.event);
        if (lines.len != 0) try testing.expectEqualStrings(lines[seq - 1], record.bytes);
        fold.apply(record.seq.raw(), record.at.raw(), record.event);
    }
    try expect.equal(@as(u64, appended.len), seq);
    return fold.final();
}

test "what is appended is what is read back, and folds the same" {
    try shakedown.check(testing.allocator, {}, fuzzRoundTrip, .{ .cases = 48 });
}

fn fuzzRoundTrip(_: void, c: *shakedown.Case) anyerror!void {
    const s = c.source;
    const io = std.testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const options = small(gen.intRange(s, u8, 1, 6), gen.intRange(s, u8, 1, 6));
    var appended: std.ArrayList(Journal.Entry) = .empty;
    var lines: std.ArrayList([]const u8) = .empty;
    var expected: Digest = .{};
    var live: Digest = .{};
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        try journal.subscribe(io, &.{&live.sink}, chronicle.beginning);

        var batch: [4]Journal.Entry = undefined;
        while (appended.items.len < 24 and s.more(7)) {
            const n: usize = gen.intRange(s, u8, 1, batch.len);
            for (batch[0..n]) |*entry| {
                var buf: [24]u8 = undefined;
                const name = try a.dupe(u8, generateName(s, &buf));
                const id = gen.int(s, u32);
                entry.* = .{ .at = .fromRaw(gen.int(s, i64)), .event = switch (gen.intRange(s, u8, 0, 2)) {
                    0 => .{ .created = .{ .id = id, .name = name } },
                    1 => .{ .renamed = .{ .id = id, .name = name } },
                    else => .{ .removed = .{ .id = id } },
                } };
            }
            const before = try journal.lastSeq(io);
            // Every name is text, with what JSON escapes in it: every one of
            // these is a record.
            const last = if (n == 1)
                try journal.append(io, batch[0].at, batch[0].event, .{})
            else
                try journal.appendAll(io, batch[0..n], .{});
            try expect.equal(try before.advance(.fromRaw(n)), last.seq);
            for (batch[0..n], (try before.successor()).raw()..) |entry, seq| {
                try appended.append(a, entry);
                expected.apply(seq, entry.at.raw(), entry.event);
            }
        }

        // The records as the journal that wrote them reads them back, and
        // the bytes they were written as.
        const walk = try journal.replay(io, Seq.fromRaw(0));
        defer walk.deinit(io);
        while (try walk.next(io)) |record| try lines.append(a, try a.dupe(u8, record.bytes));
        try expect.equal(expected.final(), try expectReplayed(journal, 0, appended.items, lines.items));
        try expect.equal(Records.fromRaw(appended.items.len), try journal.verify(io));
    }
    // The fold that watched the appends is the fold of what was appended.
    try expect.equal(expected.final(), live.final());

    // And another process's open reads the same records from the disk, from
    // anywhere in the log.
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail, .sync = .never });
    defer journal.deinit(io);
    try expect.equal(expected.final(), try expectReplayed(journal, 0, appended.items, lines.items));
    const cursor = gen.intRange(s, usize, 0, (appended.items.len + 1) - 1);
    _ = try expectReplayed(journal, cursor, appended.items, lines.items);
    var reopened: Digest = .{};
    try journal.subscribe(io, &.{&reopened.sink}, Seq.fromRaw(0));
    try expect.equal(expected.final(), reopened.final());
}

/// What `open` and a walk over the log may answer for bytes that are not the
/// ones written. Anything else is a bug.
fn expectNamedDamage(err: anyerror) !void {
    switch (err) {
        error.TruncatedRecord,
        error.ChecksumMismatch,
        error.CorruptRecord,
        error.DiscontinuousSeq,
        error.BrokenChain,
        error.UnsupportedFormat,
        // A changed digit in the line that says where the log begins.
        error.HistoryMissing,
        => {},
        else => {
            std.debug.print("damage answered with {t}\n", .{err});
            return error.TestUnexpectedError;
        },
    }
}

/// The bytes of every file in the journal's directory but its lock, by name.
fn journalFiles(ws: *Workspace, a: std.mem.Allocator) !std.array_hash_map.String([]const u8) {
    const io = testing.io;
    var files: std.array_hash_map.String([]const u8) = .empty;
    const dir = try ws.root.openDir(io, ws.name, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or std.mem.eql(u8, entry.name, chronicle.lock_name)) continue;
        try files.put(a, try a.dupe(u8, entry.name), try dir.readFileAlloc(io, entry.name, a, .unlimited));
    }
    files.sort(struct {
        const Self = @This();
        keys: []const []const u8,
        pub fn lessThan(ctx: Self, x: usize, y: usize) bool {
            return std.mem.lessThan(u8, ctx.keys[x], ctx.keys[y]);
        }
    }{ .keys = files.keys() });
    return files;
}

test "a log damaged anywhere reads back what was written or says why" {
    try shakedown.check(testing.allocator, {}, fuzzDamage, .{ .cases = 48 });
}

const Damage = struct { base: u64, name: []const u8, original: []const u8, offset: usize };

/// Choose and mutate one segment; verification stays in the damage property.
fn damageSegment(a: std.mem.Allocator, ws: *Workspace, s: *shakedown.Source, count: u64, per_segment: u64) !Damage {
    const io = testing.io;
    var segments: std.ArrayList(u64) = .empty;
    var base: u64 = 1;
    while (base <= count) : (base += per_segment) try segments.append(a, base);
    const which = gen.intRange(s, usize, 0, segments.items.len - 1);
    const damaged_base = segments.items[which];
    const name = try ws.segment(damaged_base);
    const original = try ws.read(name);
    const offset = gen.intRange(s, usize, 0, (original.len + 1) - 1);
    const damaged: []const u8 = switch (gen.intRange(s, u8, 0, 2)) {
        0 => original[0..offset],
        1 => changed: {
            if (offset == original.len) break :changed original;
            const copy = try a.dupe(u8, original);
            copy[offset] = gen.int(s, u8);
            break :changed copy;
        },
        else => added: {
            var extra: [32]u8 = undefined;
            break :added try std.mem.concat(a, u8, &.{ original, gen.bytesInto(s, &extra) });
        },
    };
    try ws.write(name, damaged);
    if (gen.boolean(s)) ws.root.deleteFile(io, try ws.index(damaged_base)) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    return .{ .base = damaged_base, .name = name, .original = original, .offset = offset };
}

fn fuzzDamage(_: void, c: *shakedown.Case) anyerror!void {
    const s = c.source;
    const io = std.testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A log of a few segments, written by the journal, with a clean close
    // or without one.
    const per_segment: u64 = gen.intRange(s, u8, 1, 4);
    const count: u64 = gen.intRange(s, u8, 1, 10);
    var lines: std.ArrayList([]const u8) = .empty;
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(per_segment, 2));
        defer journal.deinit(io);
        for (1..count + 1) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        const walk = try journal.replay(io, Seq.fromRaw(0));
        defer walk.deinit(io);
        while (try walk.next(io)) |record| try lines.append(a, try a.dupe(u8, record.bytes));
    }

    const damage = try damageSegment(a, &ws, s, count, per_segment);
    const damaged_base = damage.base;
    const name = damage.name;
    const original = damage.original;
    const offset = damage.offset;

    // `.fail` repairs nothing: a refusal leaves the segments as they were.
    const before = try ws.read(name);
    if (Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail, .sync = .never })) |journal| {
        journal.deinit(io);
    } else |err| {
        try expectNamedDamage(err);
        try testing.expectEqualStrings(before, try ws.read(name));
    }

    // `.drop` repairs a torn tail. Whatever it opens, every record it reads
    // back is one that was written, under its own number, in order.
    const journal = Journal.open(testing.allocator, io, ws.path, .{ .sync = .never }) catch |err| {
        try expectNamedDamage(err);
        return;
    };
    var read: u64 = 0;
    var read_whole = true;
    {
        defer journal.deinit(io);
        const oldest = try journal.oldestSeq(io);
        // Nothing was compacted or dropped, so the log still begins at its
        // first record, whatever the damage made the files look like and
        // whether or not the rest of it reads.
        try expect.equal(Seq.fromRaw(1), oldest);
        const walk = try journal.replay(io, Seq.fromRaw(0));
        defer walk.deinit(io);
        var seq: u64 = if (scalar.predecessor(oldest)) |prior| prior.raw() else 0;
        while (true) {
            const record = (walk.next(io) catch |err| {
                try expectNamedDamage(err);
                read_whole = false;
                break;
            }) orelse break;
            seq += 1;
            try expect.equal(Seq.fromRaw(seq), record.seq);
            try testing.expect(scalar.atMost(record.seq, Seq.fromRaw(count)));
            try testing.expectEqualStrings(lines.items[seq - 1], record.bytes);
            read += 1;
        }
        if (read_whole) {
            try expect.equal(Seq.fromRaw(seq), try journal.lastSeq(io));
            // A cut or a change at `offset` leaves every record that ends
            // before it as it was, and a log that reads cleanly reads them.
            var intact: u64 = damaged_base - 1;
            var end = std.mem.findScalar(u8, original, '\n').? + 1;
            while (intact < count and intact - (damaged_base - 1) < per_segment) {
                end += lines.items[intact].len + 1;
                if (end > offset) break;
                intact += 1;
            }
            try testing.expect(seq >= intact);
        }
    }
    if (!read_whole) return;

    // The repair is done once: a second open finds nothing to drop and
    // changes no file, and the log goes on from where it now ends.
    const repaired = try journalFiles(&ws, a);
    {
        const again = try Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail, .sync = .never });
        defer again.deinit(io);
        try expect.equal(Bytes.fromRaw(0), (try again.status(io)).dropped_bytes);
    }
    const reopened = try journalFiles(&ws, a);
    try expect.equal(repaired.count(), reopened.count());
    for (repaired.keys(), reopened.keys()) |x, y| try testing.expectEqualStrings(x, y);
    for (repaired.values(), reopened.values()) |x, y| try testing.expectEqualStrings(x, y);

    const last = blk: {
        const again = try Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail, .sync = .never });
        defer again.deinit(io);
        const last = try again.lastSeq(io);
        try expect.equal(scalar.following(last), (try again.append(io, .fromRaw(0), created(0, "after"), .{})).seq);
        break :blk last;
    };
    const again = try Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = .fail, .sync = .never });
    defer again.deinit(io);
    try expect.equal(scalar.following(last), try again.lastSeq(io));
}

/// Whether `bytes` are one JSON value, as strand reads one.
fn isJson(bytes: []const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = strand.json.parseLeaky(strand.json.Value, arena.allocator(), bytes, .{}) catch return false;
    return true;
}

/// Events as JSON, with what a journal of `Event` reads each one as at the
/// current version: the event, or null for one it must refuse.
const event_shapes = [_]struct { json: []const u8, event: ?Event }{
    .{ .json = "{\"created\":{\"id\":1,\"name\":\"x\"}}", .event = created(1, "x") },
    .{ .json = "{\"renamed\":{\"id\":4294967295,\"name\":\"\\u0041\"}}", .event = .{ .renamed = .{ .id = 4294967295, .name = "A" } } },
    .{ .json = "{\"removed\":{\"id\":0}}", .event = .{ .removed = .{ .id = 0 } } },
    .{ .json = "{ \"removed\" : { \"id\" : 7 } }", .event = .{ .removed = .{ .id = 7 } } },
    .{ .json = "{\"created\":{\"id\":-1,\"name\":\"x\"}}", .event = null },
    .{ .json = "{\"created\":{\"id\":1}}", .event = null },
    .{ .json = "{\"removed\":{\"id\":1,\"extra\":2}}", .event = null },
    .{ .json = "{\"removed\":{\"id\":1},\"created\":{\"id\":1,\"name\":\"x\"}}", .event = null },
    .{ .json = "[]", .event = null },
    .{ .json = "\"removed\"", .event = null },
    .{ .json = "{\"removed\":{\"id\":1.5}}", .event = null },
    .{ .json = "{\"removed\":{\"id\":1}", .event = null },
};

test "records checksummed and linked, but otherwise anything" {
    try shakedown.check(testing.allocator, {}, fuzzRecords, .{ .cases = 48 });
}

fn fuzzRecords(_: void, c: *shakedown.Case) anyerror!void {
    const s = c.source;
    const io = std.testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    // Records as a writer would have written them -- one segment, each line
    // checksummed and linked to the one before -- but with sequence numbers,
    // versions, links and events drawn from what a damaged or foreign file
    // could hold.
    const Planned = struct { seq: u64, at: i64, v: u32, shape: usize };
    var planned: [12]Planned = undefined;
    var n: usize = 0;
    const base: u64 = gen.intRange(s, u8, 1, 3);
    var written: Handwritten = try .init(base, gen.intRange(s, u32, 0, 1));
    defer written.deinit();
    var well_formed = true;
    var refused = false;
    var next = base;
    while (n < planned.len and s.more(5)) : (n += 1) {
        const seq = switch (gen.intRange(s, u8, 0, 9)) {
            0 => next -| 1,
            1 => next +% 1,
            2 => gen.int(s, u64),
            else => next,
        };
        const v: u32 = switch (gen.intRange(s, u8, 0, 9)) {
            0 => 0,
            1 => 2,
            else => 1,
        };
        const shape = gen.intRange(s, usize, 0, event_shapes.len - 1);
        if (s.chance(62_500)) written.link +%= 1;
        // Above `maxInt(i64)` a sequence number is not one this format
        // reads; the line is still a line.
        const at = gen.int(s, i64);
        const covered = try testing.allocator.print("{{\"seq\":{d},\"at\":{d},\"v\":{d},\"p\":{d},\"ev\":{s}", .{
            seq, at, v, written.link, event_shapes[shape].json,
        });
        defer testing.allocator.free(covered);
        try written.checked(covered);
        planned[n] = .{ .seq = seq, .at = at, .v = v, .shape = shape };
        if (seq != next) well_formed = false;
        if (v == 2 or (v == 1 and event_shapes[shape].event == null)) refused = true;
        if (v == 0 and !isJson(event_shapes[shape].json)) refused = true;
        next = seq +% 1;
    }
    // The links were broken where `link` was bumped: re-derive from the bytes.
    {
        var link = try rootOf(written.written());
        var lines = std.mem.splitScalar(u8, written.written(), '\n');
        _ = lines.next();
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (try backLinkOf(line) != link) well_formed = false;
            link = chronicle.checksum(line[0..std.mem.findLast(u8, line, ",\"c\":").?]);
        }
    }
    try ws.write(try ws.segment(base), written.written());

    // What is read back is exactly what is there, or the reason it is not:
    // never a record the file does not hold, and never a gap or a broken
    // link folded over.
    var seen: usize = 0;
    const outcome: anyerror!void = read: {
        const journal = Journal.open(testing.allocator, io, ws.path, .{ .sync = .never, .on_truncated = .fail }) catch |err| break :read err;
        defer journal.deinit(io);
        const walk = journal.replay(io, Seq.fromRaw(0)) catch |err| break :read err;
        defer walk.deinit(io);
        while (walk.next(io) catch |err| break :read err) |record| {
            const plan = planned[seen];
            seen += 1;
            try expect.equal(Seq.fromRaw(plan.seq), record.seq);
            try expect.equal(plan.at, record.at.raw());
            try expect.equal(plan.v, record.version);
            switch (plan.v) {
                // An older record lands in the `unknown` arm, as JSON.
                0 => try testing.expect(record.event == .unknown),
                1 => try expectSameEvent(event_shapes[plan.shape].event orelse return error.TestExpectedRefusal, record.event),
                else => return error.TestExpectedRefusal,
            }
        }
        break :read {};
    };
    if (outcome) |_| {
        try expect.equal(n, seen);
        try testing.expect(well_formed or n == 0);
        try testing.expect(!refused);
    } else |err| {
        switch (err) {
            error.NewerSchema, error.CorruptRecord => try testing.expect(refused or !well_formed),
            error.DiscontinuousSeq, error.BrokenChain => try testing.expect(!well_formed),
            else => {
                std.debug.print("records answered with {t}\n", .{err});
                return error.TestUnexpectedError;
            },
        }
        // A log that is well formed, at this version, of events this type
        // reads, is read: refusing one is as wrong as accepting a bad one.
        try testing.expect(!well_formed or refused);
    }
}

test "a file in the journal's directory under any other name is left alone" {
    try shakedown.check(testing.allocator, {}, fuzzStrayName, .{ .cases = 48 });
}

/// Whether `name` is one this package writes for a segment or its index.
fn isLogName(name: []const u8) bool {
    for ([_][]const u8{ chronicle.segment_extension, chronicle.index_extension }) |extension| {
        if (name.len != 20 + extension.len or !std.mem.endsWith(u8, name, extension)) continue;
        for (name[0..20]) |byte| {
            if (!std.ascii.isDigit(byte)) break;
        } else if (!std.mem.eql(u8, name[0..20], &@as([20]u8, @splat('0')))) return true;
    }
    return false;
}

fn fuzzStrayName(_: void, c: *shakedown.Case) anyerror!void {
    const s = c.source;
    const io = std.testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 4));
        defer journal.deinit(io);
        for (1..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    }

    // A name close to the ones the log uses: digits, a sign, separators, an
    // extension or the start of one.
    var buf: [32]u8 = undefined;
    var len: usize = 0;
    const alphabet = "0000000000123456789+-_. ";
    while (len < 20 and s.more(20)) : (len += 1) buf[len] = alphabet[gen.intRange(s, usize, 0, alphabet.len - 1)];
    const extensions = [_][]const u8{ chronicle.segment_extension, chronicle.index_extension, ".se", ".SEG", "", ".seg.seg" };
    const extension = extensions[gen.intRange(s, usize, 0, extensions.len - 1)];
    @memcpy(buf[len..][0..extension.len], extension);
    len += extension.len;
    const name = buf[0..len];
    if (name.len == 0 or isLogName(name) or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
        std.mem.eql(u8, name, chronicle.lock_name) or
        std.mem.eql(u8, name, chronicle.snapshot_name)) return;
    if (std.mem.findScalar(u8, name, '/') != null) return;
    if (builtin.target.os.tag == .windows and (std.mem.endsWith(u8, name, ".") or std.mem.endsWith(u8, name, " "))) return;

    // Its contents are a copy of one of the log's own segments, the shape
    // most likely to be mistaken for one.
    const copied = try ws.read(try ws.segment(@as(u64, gen.intRange(s, u8, 0, 2)) * 2 + 1));
    try ws.write(try ws.sub(name), copied);

    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 4));
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(1), try journal.oldestSeq(io));
        try expect.equal(Seq.fromRaw(5), try journal.lastSeq(io));
        try expect.equal(Records.fromRaw(5), try journal.verify(io));
        try journal.compact(io, Seq.fromRaw(2));
        _ = try journal.dropSegmentsBefore(io, Seq.fromRaw(3));
        try expect.equal(Seq.fromRaw(6), (try journal.append(io, .fromRaw(6), created(6, "n"), .{})).seq);
    }
    try testing.expectEqualStrings(copied, try ws.read(try ws.sub(name)));
}

//========================================================================
// Work counted by the implementation, independent of the runner's speed.
//========================================================================

test "sealed and active seeks both read an index and skip the segment prefix" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const per_segment = 20_000;
    var gpa = fixtureAllocator();
    defer expectNoLeak(&gpa);
    const journal = try Journal.open(gpa.allocator(), io, ws.path, .{
        .sync = .never,
        .tail_records = Records.fromRaw(4),
        .max_segment_records = Records.fromRaw(per_segment),
        .max_segment_bytes = Bytes.fromRaw(1 << 30),
    });
    defer journal.deinit(io);
    try fill(io, journal, 1, 2 * per_segment - 1, "a name");
    try expect.equal(@as(usize, 2), try journal.segmentCount(io));
    for ([_]u64{ per_segment - 2, 2 * per_segment - 3 }, 0..) |cursor, segment| {
        const reads = quiescent(journal).log.index_reads;
        const walk = try journal.replay(io, Seq.fromRaw(cursor));
        defer walk.deinit(io);
        // The cursor is past every entry, so each read halves what is left and
        // goes on in the upper half: as many as the entries' number has bits.
        try quiescent(journal).log.active.?.writer.interface.flush();
        const entries = indexEntries(try ws.read(try ws.segment(1 + segment * per_segment)), 4096);
        try expect.equal(reads + std.math.log2_int(u64, entries) + 1, quiescent(journal).log.index_reads);
        const bytes = quiescent(journal).log.segments.items[segment].bytes.raw();
        try testing.expect(scalar.below(Bytes.fromRaw(bytes - bytes / 100), replayState(Event, walk).scan.position));
        try expect.equal(Seq.fromRaw(cursor + 1), (try walk.next(io)).?.seq);
    }
}

test "a reader's refresh opens no sealed segment it has read, however many there are" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var opens: [2]u64 = undefined;
    for ([_]u64{ 8, 32 }, &opens) |sealed, *opened| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const options: Journal.Options = .{ .sync = .never, .tail_records = Records.fromRaw(1), .max_segment_records = Records.fromRaw(2) };
        const writer = try Journal.open(testing.allocator, io, ws.path, options);
        defer writer.deinit(io);
        try fill(io, writer, 1, 2 * sealed, "n");
        // Past the tick of a filesystem's clock that the last seal was made in.
        try io.sleep(.fromMilliseconds(50), .awake);
        try fill(io, writer, 2 * sealed + 1, 2 * sealed + 1, "n");
        var reading = options;
        reading.access = .read;
        const reader = try Journal.open(testing.allocator, io, ws.path, reading);
        defer reader.deinit(io);
        try expect.equal(sealed + 1, try reader.segmentCount(io));
        const before = fio.count(.dirOpenFile);
        try reader.refresh(io);
        opened.* = fio.count(.dirOpenFile) - before;
        // What was kept is what is there: every record is still read.
        try expect.equal(Records.fromRaw(2 * sealed + 1), try reader.verify(io));
    }
    try expect.equal(opens[0], opens[1]);
}

test "a reader's refresh reads a sealed segment again when its file was changed and kept its length" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const options: Journal.Options = .{ .sync = .never, .tail_records = Records.fromRaw(1), .max_segment_records = Records.fromRaw(2) };
    const writer = try Journal.open(testing.allocator, io, ws.path, options);
    defer writer.deinit(io);
    try fill(io, writer, 1, 4, "name");
    try io.sleep(.fromMilliseconds(50), .awake);
    try fill(io, writer, 5, 5, "name");
    var reading = options;
    reading.access = .read;
    const reader = try Journal.open(testing.allocator, io, ws.path, reading);
    defer reader.deinit(io);
    try reader.refresh(io);

    const bytes = try ws.read(try ws.segment(1));
    bytes[std.mem.findLast(u8, bytes, "name").?] = 'N';
    try ws.write(try ws.segment(1), bytes);
    // With its index gone, what is read of it is its last record.
    try ws.root.deleteFile(io, try ws.index(1));
    // Past that tick too, so that the changed file is not the newest there is.
    try io.sleep(.fromMilliseconds(50), .awake);
    try fill(io, writer, 6, 6, "name");
    try expect.failure(error.ChecksumMismatch, reader.refresh(io));
}

test "opening a log that was synced and closed reads its newest records alone, however long its segment is" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    const options: Journal.Options = .{
        .sync = .on_segment,
        .tail_records = Records.fromRaw(8),
        .read_buffer_size = Bytes.fromRaw(4096),
        .max_segment_bytes = Bytes.fromRaw(1 << 30),
    };
    var reads: [2]u64 = undefined;
    for ([_]u64{ 1_000, 8_000 }, &reads) |count, *read| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            for (1..count + 1) |id| _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "a name"), .{ .durability = .deferred });
            try expect.equal(@as(usize, 1), try journal.segmentCount(io));
        }
        const before = fio.count(.fileReadPositional);
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        read.* = fio.count(.fileReadPositional) - before;
        try expect.equal(Seq.fromRaw(count), try journal.lastSeq(io));
    }
    // The seven thousand records more are over a hundred and fifty buffers.
    // The index of them is a few thousand bytes longer, and is read.
    try testing.expect(reads[1] <= reads[0] + 16);
}

test "a damaged record in the middle of the newest segment is refused by the read that meets it, not by the open" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    // An entry for each record, or the tail of one would read the others.
    const options: Journal.Options = .{ .tail_records = Records.fromRaw(1), .index_interval_bytes = Bytes.fromRaw(16) };
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        for (1..7) |id| _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "name"), .{});
    }
    const bytes = try ws.read(try ws.segment(1));
    const changed = std.mem.find(u8, bytes, "{\"seq\":2,").?;
    bytes[changed + std.mem.find(u8, bytes[changed..], "name").?] = 'N';
    try ws.write(try ws.segment(1), bytes);
    // Closed as it was, and with no index to say so.
    for ([_]bool{ true, false }) |closed| {
        if (!closed) try ws.root.deleteFile(io, try ws.index(1));
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            try expect.equal(Seq.fromRaw(6), try journal.lastSeq(io));
            try expect.failure(error.ChecksumMismatch, journal.verify(io));
            const walk = try journal.replay(io, chronicle.beginning);
            defer walk.deinit(io);
            try expect.equal(Seq.fromRaw(1), (try walk.next(io)).?.seq);
            try expect.failure(error.ChecksumMismatch, walk.next(io));
        }
        var full = options;
        full.verify = .full;
        try expect.failure(error.ChecksumMismatch, Journal.open(testing.allocator, io, ws.path, full));
        try testing.expectEqualStrings(bytes, try ws.read(try ws.segment(1)));
    }
}

test "opening a log that was synced and closed costs no scan of it, and one closed under .never costs one" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();

    const count = 2_000;
    var options: Journal.Options = .{
        .sync = .on_segment,
        .tail_records = Records.fromRaw(8),
        .max_segment_bytes = Bytes.fromRaw(1 << 30),
    };
    {
        var gpa = fixtureAllocator();
        defer expectNoLeak(&gpa);
        const journal = try Journal.open(gpa.allocator(), io, ws.path, options);
        defer journal.deinit(io);
        try fill(io, journal, 1, count, "a name");
        try expect.equal(@as(usize, 1), (try journal.segmentCount(io)));
    }

    // Counted, not timed: a runner under load made a ratio of two timings
    // fail once. A clean open reads the index and scans nothing.
    try expect.equal(@as(u64, 0), try openScans(&ws, options));

    // With the index gone, the open is the scan the index spares it --
    // one, of the one segment -- and it builds the index again, so the
    // open after it scans nothing either.
    try ws.root.deleteFile(io, try ws.index(1));
    try expect.equal(@as(u64, 1), try openScans(&ws, options));
    try expect.equal(@as(u64, 0), try openScans(&ws, options));

    // `.never` takes that index too, and leaves one that does not say the
    // segment was synced once it has appended: a power cut may have taken a
    // part of it, and the next open looks, whatever its policy.
    options.sync = .never;
    try expect.equal(@as(u64, 0), try openScans(&ws, options));
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(count + 1), created(count + 1, "a name"), .{});
    }
    try expect.equal(@as(u64, 1), try openScans(&ws, options));
    options.sync = .on_segment;
    try expect.equal(@as(u64, 1), try openScans(&ws, options));
    try expect.equal(@as(u64, 0), try openScans(&ws, options));
}

test "a refused batch leaves the newest segment's index as it was, for the next open to take" {
    const io = testing.io;
    const long: [4096]u8 = @splat('n');
    // The batch is refused at its first record, and with two of them staged;
    // the index holds an entry for each record, or for the first alone.
    for ([_]u64{ 1, 3 }) |refused_at| for ([_]u64{ 0, 4096 }) |interval| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const options: Journal.Options = .{ .max_record_bytes = .fromRaw(1024), .index_interval_bytes = .fromRaw(interval) };
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            for (1..4) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
            var entries: [3]Journal.Entry = undefined;
            for (&entries, 1..) |*entry, n| entry.* = .{ .at = .fromRaw(9), .event = created(9, if (n == refused_at) &long else "n") };
            try expect.failure(error.RecordTooLarge, journal.appendAll(io, &entries, .{}));
            _ = try journal.append(io, .fromRaw(4), created(4, "n"), .{});
            // Looked up through the index while it is written, too.
            const walk = try journal.replay(io, Seq.fromRaw(3));
            defer walk.deinit(io);
            try expect.equal(Seq.fromRaw(4), (try walk.next(io)).?.seq);
        }
        try expect.equal(@as(u64, 0), try openScans(&ws, options));
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        try expectHolds(io, journal, 1, 4);
    };
}

/// How many segments one open of the log scanned.
fn openScans(ws: *Workspace, options: Journal.Options) !u64 {
    const io = testing.io;
    const journal = try Journal.open(testing.allocator, io, ws.path, options);
    defer journal.deinit(io);
    try testing.expect(try journal.lastSeq(io) != chronicle.beginning);
    return quiescent(journal).log.segment_scans;
}

pub const CountedEvent = struct {
    id: u32,
    name: []const u8,
    var parses: usize = 0;
    var writes: usize = 0;
    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!CountedEvent {
        parses += 1;
        const value = try access.read(struct { id: u32, name: []const u8 });
        return .{ .id = value.id, .name = value.name };
    }
    pub fn strandSerialize(value: CountedEvent, access: anytype) @TypeOf(access.*).Error!void {
        writes += 1;
        try access.write(.{ .id = value.id, .name = value.name });
    }
    const J = chronicle.Journal(CountedEvent);
    const Fold = struct {
        seen: u64 = 0,
        sink: J.Sink = .{ .applyFn = accept },
        fn accept(sink: *J.Sink, _: Io, record: J.Record) J.SinkError!void {
            const fold: *Fold = @fieldParentPtr("sink", sink);
            aegis.assert.invariant(record.seq == Seq.fromRaw(fold.seen + 1), "records arrive in seq order");
            fold.seen = record.seq.raw();
        }
    };
};

test "five folds over one pass parse each event once" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const count = 20_000;
    const J = CountedEvent.J;
    const journal = try J.open(testing.allocator, io, ws.path, .{ .sync = .never, .tail_records = Records.fromRaw(0) });
    defer journal.deinit(io);
    const entries: [100]J.Entry = @splat(.{ .at = .fromRaw(1), .event = .{ .id = 1, .name = "a name" } });
    for (0..count / entries.len) |_| _ = try journal.appendAll(io, &entries, .{});
    var one: CountedEvent.Fold = .{};
    const before = CountedEvent.parses;
    try journal.subscribe(io, &.{&one.sink}, chronicle.beginning);
    try expect.equal(before + count, CountedEvent.parses);
    try expect.equal(@as(u64, count), one.seen);
    var five: [5]CountedEvent.Fold = @splat(.{});
    var sinks: [5]*J.Sink = undefined;
    for (&five, &sinks) |*fold, *sink| sink.* = &fold.sink;
    const parsed = CountedEvent.parses;
    try journal.subscribe(io, &sinks, chronicle.beginning);
    try expect.equal(parsed + count, CountedEvent.parses);
    for (five) |fold| try expect.equal(@as(u64, count), fold.seen);
}

test "an append nobody keeps encodes once and a replay parses once" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const count = 50_000;
    var journal = try CountedEvent.J.open(testing.allocator, io, ws.path, .{
        .sync = .never,
        .tail_records = Records.fromRaw(0),
        .verify_round_trip = false,
    });
    defer journal.deinit(io);
    const parses = CountedEvent.parses;
    const writes = CountedEvent.writes;
    for (1..count + 1) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), .{ .id = @intCast(i), .name = "a name" }, .{});
    try expect.equal(parses, CountedEvent.parses);
    try expect.equal(writes + count, CountedEvent.writes);
    var counted: CountedEvent.Fold = .{};
    try journal.subscribe(io, &.{&counted.sink}, chronicle.beginning);
    try expect.equal(parses + count, CountedEvent.parses);
    try expect.equal(@as(u64, count), counted.seen);
}

test "a batch shares one durable record sync" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{
        .sync = .always,
        .tail_records = Records.fromRaw(4),
    });
    defer journal.deinit(io);
    const count = 300;
    const before = quiescent(journal).log.record_syncs;
    for (1..count + 1) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "a name"), .{});
    try expect.equal(before + count, quiescent(journal).log.record_syncs);
    var batch: [100]Journal.Entry = undefined;
    for (&batch, 0..) |*entry, i| entry.* = .{ .at = .fromRaw(@intCast(i)), .event = created(@intCast(i), "a name") };
    const singly = quiescent(journal).log.record_syncs;
    for (0..count / batch.len) |_| _ = try journal.appendAll(io, &batch, .{});
    try expect.equal(singly + count / batch.len, quiescent(journal).log.record_syncs);
    try expect.equal(Records.fromRaw(2 * count), try journal.verify(io));
}

test "waiting and reading keep no storage owned by the journal" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never, .tail_records = Records.fromRaw(1) });
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), created(1, "first"), .{});
    try expect.equal(Seq.fromRaw(1), try journal.waitPast(io, Seq.fromRaw(0), .none));
    const batch = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer batch.deinit();
    const writer = struct {
        fn f(inner: Io, j: *Journal) !void {
            _ = try j.append(inner, .fromRaw(2), created(2, "second"), .{});
        }
    }.f;
    var future = try io.concurrent(writer, .{ io, journal });
    try future.await(io);
    // A writer has trimmed the tail; the batch still has its own first record.
    try expect.equal(Seq.fromRaw(1), batch.records()[0].seq);
    try testing.expectEqualStrings("first", batch.records()[0].event.created.name);
}

test "waitPast reports the newest sequence even with no tail" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never, .tail_records = Records.fromRaw(0) });
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), created(1, "on disk"), .{});
    const arrived = try journal.waitPast(io, Seq.fromRaw(0), .none);
    try expect.equal(Seq.fromRaw(1), arrived);
}

test "copySince owns nested events and bytes after the journal closes" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const E = struct {
        label: [:0]const u8,
        nested: []const *const struct { text: []const u8, numbers: []const ?u32 },
        value: strand.json.Value,
        raw: chronicle.Raw,
    };
    const J = chronicle.Journal(E);
    var batch: *J.Batch = undefined;
    {
        const journal = try J.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(12), .{
            .label = "escaped\nlabel",
            .nested = &.{&.{ .text = "inside", .numbers = &.{ 7, null, 9 } }},
            .value = .{ .array = &.{.{ .string = "value" }} },
            .raw = .{ .bytes = "{ \"raw\": [1, 2] }" },
        }, .{});
        // The input value is independent too; the append parsed its own copy.
        batch = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    }
    defer batch.deinit();
    try testing.expect(batch.complete());
    const record = batch.records()[0];
    try expect.equal(Seq.fromRaw(1), record.seq);
    try expect.equal(@as(i64, 12), record.at.raw());
    try testing.expectEqualStrings("escaped\nlabel", record.event.label);
    try expect.equal(@as(u8, 0), record.event.label[record.event.label.len]);
    try testing.expectEqualStrings("inside", record.event.nested[0].text);
    try expect.equalSlices(?u32, &.{ 7, null, 9 }, record.event.nested[0].numbers);
    try testing.expectEqualStrings("value", record.event.value.array[0].string);
    try testing.expectEqualStrings("{ \"raw\": [1, 2] }", record.event.raw.bytes);
    try testing.expect(std.mem.find(u8, record.bytes, "inside") != null);
}

test "copySince preserves migrated events without calling the hook again" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev =
        \\{"created":{"id":7,"title":"old"}}
    }});
    const Migration = struct {
        var calls: usize = 0;
        fn f(arena: std.mem.Allocator, _: u32, _: chronicle.Raw) Journal.MigrateError!Event {
            calls += 1;
            return created(7, try arena.print("migration {d}", .{calls}));
        }
    };
    Migration.calls = 0;
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .schema_version = 2, .migrate = Migration.f });
    defer journal.deinit(io);
    const batch = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer batch.deinit();
    try expect.equal(@as(usize, 1), Migration.calls);
    try expect.equal(@as(u32, 1), batch.records()[0].version);
    try testing.expectEqualStrings("migration 1", batch.records()[0].event.created.name);
    try testing.expect(std.mem.find(u8, batch.records()[0].bytes, "title") != null);
    try journal.compact(io, Seq.fromRaw(1));
    try testing.expectEqualStrings("migration 1", batch.records()[0].event.created.name);
}

test "copySince releases partial copies on every allocation failure" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);
    var name: [2048]u8 = @splat('n');
    name[1] = '\n';
    _ = try journal.append(io, .fromRaw(1), created(1, &name), .{});
    _ = try journal.append(io, .fromRaw(2), created(2, &name), .{});
    const Copy = struct {
        fn f(a: std.mem.Allocator, inner: Io, j: *Journal) !void {
            const batch = try j.copySince(a, inner, Seq.fromRaw(0));
            defer batch.deinit();
            try expect.equal(@as(usize, 2), batch.records().len);
            try expect.equal(Seq.fromRaw(2), batch.records()[1].seq);
        }
    };
    var no_resize: shakedown.alloc.NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), Copy.f, .{ io, journal });
    try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(3), created(3, "after"), .{})).seq);
}

test "a refresh that runs out of memory leaves every tail record owned and counted" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const writer = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer writer.deinit(io);
    _ = try writer.append(io, .fromRaw(1), created(1, "initial"), .{});
    var reached_end = false;
    for (0..100) |offset| {
        try writer.truncateAfter(io, Seq.fromRaw(1));
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        const reader = try Journal.open(failing.allocator(), io, ws.path, .{ .access = .read });
        defer reader.deinit(io);
        var fold: Sequenced = .{};
        try reader.subscribe(io, &.{&fold.sink}, chronicle.beginning);
        try fill(io, writer, 1, 20, "external");
        failing.fail_index = failing.alloc_index + offset;
        reader.refresh(io) catch |err| {
            if (err != error.OutOfMemory) return err;
            // Record metadata itself is in the tail array: count it without
            // dereferencing its event or bytes, which must still be owned.
            var held: usize = 0;
            for (quiescent(reader).tail.entries.items) |owned| held += owned.record.bytes.len;
            try expect.equal(quiescent(reader).tail.bytes, held);
            const partial = try reader.copySince(testing.allocator, io, Seq.fromRaw(0));
            defer partial.deinit();
            for (partial.records()) |record| {
                try testing.expectEqualStrings(if (record.seq == Seq.fromRaw(1)) "initial" else "external", record.event.created.name);
            }
            failing.fail_index = std.math.maxInt(usize);
            try reader.refresh(io);
            const recovered = try reader.copySince(testing.allocator, io, Seq.fromRaw(0));
            defer recovered.deinit();
            try testing.expect(recovered.complete());
            try expect.equal(@as(usize, 21), recovered.records().len);
            // What the failed refresh found reached the sink with the next.
            try testing.expect(fold.ok);
            try expect.equal(@as(u64, 21), fold.seen);
            continue;
        };
        reached_end = true;
        break;
    }
    try testing.expect(reached_end);
}

test "a failed refresh never calls a partial tail complete" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const writer = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer writer.deinit(io);
    _ = try writer.append(io, .fromRaw(1), created(1, "initial"), .{});
    var reached_end = false;
    for (0..100) |offset| {
        try writer.truncateAfter(io, Seq.fromRaw(1));
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        const reader = try Journal.open(failing.allocator(), io, ws.path, .{ .access = .read });
        defer reader.deinit(io);
        try fill(io, writer, 1, 20, "external");
        failing.fail_index = failing.alloc_index + offset;
        reader.refresh(io) catch |err| {
            if (err != error.OutOfMemory) return err;
            const partial = try reader.copySince(testing.allocator, io, Seq.fromRaw(0));
            defer partial.deinit();
            if (partial.complete()) {
                try expect.equal(try reader.lastSeq(io), partial.records()[partial.records().len - 1].seq);
            }
            continue;
        };
        reached_end = true;
        break;
    }
    try testing.expect(reached_end);
}

test "a tail too small for one record still reopens and refreshes" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const writer = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer writer.deinit(io);
        _ = try writer.append(io, .fromRaw(1), created(1, "on disk"), .{});
    }
    for ([_]usize{ 0, 1 }) |limit| {
        const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read, .tail_bytes = Bytes.fromRaw(limit) });
        defer reader.deinit(io);
        try expect.equal(Seq.fromRaw(1), try reader.waitPast(io, Seq.fromRaw(0), .none));
        const batch = try reader.copySince(testing.allocator, io, Seq.fromRaw(0));
        defer batch.deinit();
        try expect.equal(@as(usize, 0), batch.records().len);
        try testing.expect(!batch.complete());
        const walk = try reader.replay(io, Seq.fromRaw(0));
        defer walk.deinit(io);
        try testing.expectEqualStrings("on disk", (try walk.next(io)).?.event.created.name);
        try expect.equal(@as(?Journal.Record, null), try walk.next(io));
        try reader.refresh(io);
    }
}

test "starting a replay waits for the writer and can be canceled there" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);
    var held = journalState(journal).state.acquireUncancelable(io);
    defer held.deinit(io);
    var started: aegis.Atomic(Flag) = .init(.down);
    const Reader = struct {
        fn f(inner: Io, j: *Journal, ready: *aegis.Atomic(Flag)) !void {
            ready.store(.up, .release);
            // An empty journal needs no file operation to choose its scan:
            // cancellation must reach the lock protecting that choice.
            const walk = try j.replay(inner, Seq.fromRaw(0));
            defer walk.deinit(inner);
        }
    };
    var future = try io.concurrent(Reader.f, .{ io, journal, &started });
    while (started.load(.acquire) != .up) std.atomic.spinLoopHint();
    try expect.failure(error.Canceled, future.cancel(io));
}

test "independent replays read committed records beside a rotating writer" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var options = small(4, 0);
    options.index_interval_bytes = Bytes.fromRaw(0);
    const journal = try Journal.open(testing.allocator, io, ws.path, options);
    defer journal.deinit(io);
    try fill(io, journal, 1, 20, "committed");
    const Worker = struct {
        fn write(inner: Io, j: *Journal) !void {
            try fill(inner, j, 21, 200, "committed");
        }
        fn read(inner: Io, j: *Journal) !void {
            for (0..30) |_| {
                const walk = try j.replay(inner, Seq.fromRaw(5));
                defer walk.deinit(inner);
                var expected: u64 = 6;
                while (try walk.next(inner)) |record| : (expected += 1) {
                    try expect.equal(Seq.fromRaw(expected), record.seq);
                    try expect.equal(@as(u32, @intCast(expected)), record.event.created.id);
                    try testing.expectEqualStrings("committed", record.event.created.name);
                }
                try testing.expect(expected > 20);
            }
        }
    };
    var writer = try io.concurrent(Worker.write, .{ io, journal });
    defer writer.cancel(io) catch |err| {
        // Cancellation joins the task; its error is expected during cleanup or was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    var first = try io.concurrent(Worker.read, .{ io, journal });
    defer first.cancel(io) catch |err| {
        // Cancellation joins the task; its error is expected during cleanup or was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    var second = try io.concurrent(Worker.read, .{ io, journal });
    defer second.cancel(io) catch |err| {
        // Cancellation joins the task; its error is expected during cleanup or was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    try first.await(io);
    try second.await(io);
    try writer.await(io);
}

test "replacing a backup releases its inventory on every allocation failure" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const dest = try ws.beside("backup");
    try ws.root.createDirPath(io, "backup");
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "source"), .{});
    }
    const Copy = struct {
        fn f(a: std.mem.Allocator, inner: Io, root: Io.Dir, source: []const u8, target: []const u8) !void {
            // Every attempt inventories old managed files, even when an
            // earlier attempt got as far as deleting or replacing them.
            try root.writeFile(inner, .{ .sub_path = "backup/00000000000000000001.log", .data = "old" });
            try root.writeFile(inner, .{ .sub_path = "backup/00000000000000000002.log", .data = "old" });
            try root.writeFile(inner, .{ .sub_path = "backup/00000000000000000002.idx", .data = "old" });
            const journal = try Journal.open(a, inner, source, .{ .sync = .never, .tail_records = Records.fromRaw(0) });
            defer journal.deinit(inner);
            try expect.equal(Seq.fromRaw(1), try journal.backup(inner, target));
        }
    };
    var no_resize: shakedown.alloc.NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), Copy.f, .{ io, ws.root, ws.path, dest });
}

test "a larger batch nobody keeps needs no larger working memory" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var counting: shakedown.alloc.Counting = .init(testing.allocator);
    const journal = try Journal.open(counting.allocator(), io, ws.path, .{ .sync = .never, .tail_records = Records.fromRaw(0) });
    defer journal.deinit(io);
    var entries: [1024]Journal.Entry = @splat(.{ .at = .fromRaw(0), .event = created(1, "one line") });
    _ = try journal.appendAll(io, entries[0..1], .{});
    const settled = grown(&counting);
    try expect.equal(Seq.fromRaw(1025), (try journal.appendAll(io, &entries, .{})).seq);
    try expect.equal(settled, grown(&counting));
}

test "checking a batch nobody keeps holds only one parsed record at a time" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var counting: shakedown.alloc.Counting = .init(testing.allocator);
    const journal = try Journal.open(counting.allocator(), io, ws.path, .{
        .sync = .never,
        .tail_records = Records.fromRaw(0),
        .verify_round_trip = true,
    });
    defer journal.deinit(io);
    // A fixed allowance for one record, independent of the batch's length.
    counting.resetPeak();
    const before = counting.live_bytes;
    const name: [2048]u8 = @splat('n');
    const entries: [128]Journal.Entry = @splat(.{ .at = .fromRaw(0), .event = created(1, &name) });
    try expect.equal(Seq.fromRaw(128), (try journal.appendAll(io, &entries, .{})).seq);
    try testing.expect(counting.peak_bytes - before <= 64 * 1024);
    // Replaying has its own read buffer; the allowance above is for writes.
    try expect.equal(Records.fromRaw(128), try journal.verify(io));
}

fn canceledInventoryObservation(comptime observation: enum { oldest, segments }) !void {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);
    var held = journalState(journal).state.acquireUncancelable(io);
    defer held.deinit(io);
    var started: aegis.Atomic(Flag) = .init(.down);
    const Reader = struct {
        fn read(inner: Io, j: *Journal, ready: *aegis.Atomic(Flag)) !void {
            ready.store(.up, .release);
            switch (observation) {
                .oldest => _ = try j.oldestSeq(inner),
                .segments => _ = try j.segmentCount(inner),
            }
        }
    };
    var future = try io.concurrent(Reader.read, .{ io, journal, &started });
    while (started.load(.acquire) != .up) std.atomic.spinLoopHint();
    try expect.failure(error.Canceled, future.cancel(io));
}

test "observing the oldest sequence waits for the inventory lock" {
    try canceledInventoryObservation(.oldest);
}

test "observing the segment count waits for the inventory lock" {
    try canceledInventoryObservation(.segments);
}

test "observing persistence status waits for the journal lock" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);
    var held = journalState(journal).state.acquireUncancelable(io);
    defer held.deinit(io);
    var started: aegis.Atomic(Flag) = .init(.down);
    const Reader = struct {
        fn read(inner: Io, j: *Journal, ready: *aegis.Atomic(Flag)) !void {
            ready.store(.up, .release);
            _ = try j.status(inner);
        }
    };
    var future = try io.concurrent(Reader.read, .{ io, journal, &started });
    while (started.load(.acquire) != .up) std.atomic.spinLoopHint();
    try expect.failure(error.Canceled, future.cancel(io));
}

/// Whether a journal's lock was free at the calls a plan runs it at: test
/// code a `FaultIo` runs before each call it is planned for.
const LockProbe = struct {
    journal: *Journal,
    calls: usize = 0,
    unlocked: bool = false,
    hook: shakedown.Hook = .{ .run = check },

    fn check(hook: *shakedown.Hook, io: Io) void {
        const probe: *LockProbe = @fieldParentPtr("hook", hook);
        probe.calls += 1;
        if (journalState(probe.journal).state.tryAcquire()) |free| {
            var guard = free;
            guard.deinit(io);
            probe.unlocked = true;
        }
    }

    /// The plan entry that runs `check` before every `call`.
    fn at(probe: *LockProbe, call: shakedown.IoCall) shakedown.IoPlan.Entry {
        return probe.from(call, 1);
    }

    /// The plan entry that runs `check` before the `n`th `call` and every
    /// one after it.
    fn from(probe: *LockProbe, call: shakedown.IoCall, n: u32) shakedown.IoPlan.Entry {
        return .{ .at = .{ .nth = .{ .call = call, .n = n } }, .fault = .{ .call = .{ .hook = &probe.hook } }, .times = 0 };
    }
};

test "starting a positioned replay observes its journal only under the lock" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const fio = try shakedown.FaultIo.init(testing.allocator, io, .{});
    defer fio.deinit();
    const journal = try Journal.open(try fio.allocator(testing.allocator), io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
    var probe: LockProbe = .{ .journal = journal };
    // The walk's own place comes first, the caller's memory, taken before
    // the lock; what chooses the walk comes after it.
    try fio.setPlan(&.{probe.from(.alloc, 2)});
    const started = journal.replayAt(io, .after(Seq.fromRaw(0)));
    try fio.setPlan(&.{});
    const walk = try started;
    defer walk.deinit(io);
    // Even an idle scan reads the journal's allocator and read limits.
    try testing.expect(probe.calls > 0);
    try testing.expect(!probe.unlocked);
    try testing.expectEqualStrings("one", (try walk.next(io)).?.event.created.name);
}

fn finalizingUnderLock(comptime best_effort: bool) !void {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never, .preallocate_bytes = Bytes.fromRaw(4096) });
    _ = journal.append(io, .fromRaw(1), created(1, "one"), .{}) catch |err| {
        journal.deinit(io);
        return err;
    };
    var probe: LockProbe = .{ .journal = journal };
    fio.setPlan(&.{probe.at(.fileSetLength)}) catch |err| {
        journal.deinit(io);
        return err;
    };
    if (!best_effort) journal.finish(io) catch |err| {
        journal.deinit(io);
        return err;
    };
    journal.deinit(io);
    try testing.expect(probe.calls > 0);
    try testing.expect(!probe.unlocked);
}

test "finishing a journal finalizes its owned state under the lock" {
    try finalizingUnderLock(false);
}

test "deinitializing a journal finalizes its owned state under the lock" {
    try finalizingUnderLock(true);
}

test "replay creation releases its scan and stable arena on every allocation failure" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
    }
    const Reader = struct {
        fn read(gpa: std.mem.Allocator, inner: Io, path: []const u8) !void {
            const journal = try Journal.open(gpa, inner, path, .{ .access = .read });
            defer journal.deinit(inner);
            const walk = try journal.replay(inner, Seq.fromRaw(0));
            defer walk.deinit(inner);
            _ = try walk.next(inner);
            const positioned = try journal.replayAt(inner, walk.position());
            defer positioned.deinit(inner);
            try expect.equal(@as(?Journal.Record, null), try positioned.next(inner));
        }
    };
    var no_resize: shakedown.alloc.NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), Reader.read, .{ io, ws.path });
}

test "observing configuration waits for the journal lock" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never, .tail_records = Records.fromRaw(7) });
    defer journal.deinit(io);
    const observed = try journal.openedWith(io);
    try expect.equal(Records.fromRaw(7), observed.tail_records);
    var held = journalState(journal).state.acquireUncancelable(io);
    defer held.deinit(io);
    var started: aegis.Atomic(Flag) = .init(.down);
    const Reader = struct {
        fn read(inner: Io, j: *Journal, ready: *aegis.Atomic(Flag)) !void {
            ready.store(.up, .release);
            const config = try j.openedWith(inner);
            try expect.equal(Records.fromRaw(7), config.tail_records);
        }
    };
    var future = try io.concurrent(Reader.read, .{ io, journal, &started });
    while (started.load(.acquire) != .up) std.atomic.spinLoopHint();
    try expect.failure(error.Canceled, future.cancel(io));
}

test "observing a tailer cursor waits for the journal lock" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);
    const tailer = try journal.tailer(io, "reports");
    defer tailer.deinit();
    try tailer.commit(io, Seq.fromRaw(7));
    const observed = try tailer.cursor(io);
    try expect.equal(Seq.fromRaw(7), observed);
    var held = journalState(journal).state.acquireUncancelable(io);
    defer held.deinit(io);
    var started: aegis.Atomic(Flag) = .init(.down);
    const Reader = struct {
        fn read(inner: Io, tail: *Journal.Tailer, ready: *aegis.Atomic(Flag)) !void {
            ready.store(.up, .release);
            const seq = try tail.cursor(inner);
            try expect.equal(Seq.fromRaw(7), seq);
        }
    };
    var future = try io.concurrent(Reader.read, .{ io, tailer, &started });
    while (started.load(.acquire) != .up) std.atomic.spinLoopHint();
    try expect.failure(error.Canceled, future.cancel(io));
}

test "copySince copies hook values without parsing or stringifying again" {
    const Hook = struct {
        pub const Self = @This();
        text: []const u8,
        var parses: usize = 0;
        var writes: usize = 0;
        pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Self {
            parses += 1;
            const value = try access.read(struct { text: []const u8 });
            return .{ .text = value.text };
        }
        pub fn strandSerialize(value: Self, access: anytype) @TypeOf(access.*).Error!void {
            writes += 1;
            try access.write(.{ .text = value.text });
        }
    };
    const J = chronicle.Journal(Hook);
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var batch: *J.Batch = undefined;
    {
        const journal = try J.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), .{ .text = "hook value" }, .{});
        const parses = Hook.parses;
        const writes = Hook.writes;
        batch = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
        errdefer batch.deinit();
        try expect.equal(parses, Hook.parses);
        try expect.equal(writes, Hook.writes);
    }
    defer batch.deinit();
    try testing.expectEqualStrings("hook value", batch.records()[0].event.text);
}

test "copySince copies bytes a codec or a migrate hook made that are not text" {
    // Two bytes, written as numbers and held as bytes.
    const Blob = struct {
        pub const Self = @This();
        bytes: []const u8,
        const Written = struct { first: u8, second: u8 };
        pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!Self {
            const written = try access.read(Written);
            const bytes = try access.alloc(u8, 2);
            bytes[0] = written.first;
            bytes[1] = written.second;
            return .{ .bytes = bytes };
        }
        pub fn strandSerialize(value: Self, access: anytype) @TypeOf(access.*).Error!void {
            try access.write(Written{ .first = value.bytes[0], .second = value.bytes[1] });
        }
        // Longer than the line it came from, too.
        fn migrate(a: std.mem.Allocator, _: u32, _: chronicle.Raw) error{ OutOfMemory, Unmigratable }!Self {
            const bytes = try a.alloc(u8, 4096);
            @memset(bytes, 0xfe);
            return .{ .bytes = bytes };
        }
    };
    const J = chronicle.Journal(Blob);
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try J.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), .{ .bytes = &.{ 0xff, 0x00 } }, .{});
        const batch = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
        defer batch.deinit();
        try expect.equalSlices(u8, &.{ 0xff, 0x00 }, batch.records()[0].event.bytes);
    }
    const journal = try J.open(testing.allocator, io, ws.path, .{ .schema_version = 2, .migrate = Blob.migrate });
    defer journal.deinit(io);
    const batch = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    defer batch.deinit();
    try expect.equalSlices(u8, &@as([4096]u8, @splat(0xfe)), batch.records()[0].event.bytes);
}

test "copySince preserves exact migrated Raw bytes" {
    const J = chronicle.Journal(chronicle.Raw);
    const Migration = struct {
        const bytes = "{\n  \"raw\": [1, 2]\n}";
        fn migrate(a: std.mem.Allocator, _: u32, _: chronicle.Raw) J.MigrateError!chronicle.Raw {
            return .{ .bytes = try a.dupe(u8, bytes) };
        }
    };
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev = "{}" }});
    var batch: *J.Batch = undefined;
    {
        const journal = try J.open(testing.allocator, io, ws.path, .{ .schema_version = 2, .migrate = Migration.migrate });
        defer journal.deinit(io);
        batch = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    }
    defer batch.deinit();
    try testing.expectEqualStrings(Migration.bytes, batch.records()[0].event.bytes);
    try expect.equal(@as(u32, 1), batch.records()[0].version);
    try testing.expect(std.mem.find(u8, batch.records()[0].bytes, "\"ev\":{}") != null);
}

/// Events that carry JSON they do not read, alone and beside what they do.
const Carrying = union(enum) {
    took: struct { id: u32, body: chronicle.Raw, note: ?chronicle.Raw = null },
    many: []const chronicle.Raw,
    unknown: chronicle.Raw,

    /// A type of its own, whose digits are held to strand's limit.
    const Weighed = union(enum) { took: struct { weight: f64, body: chronicle.Raw } };
    /// The same members beside the name of the arm, which may come after them.
    const Named = union(enum) {
        took: struct { id: u32, body: chronicle.Raw, note: ?chronicle.Raw = null },
        gone: struct {},

        pub const strand = .{ .tag = "kind" };
    };
};

/// How deep `anyJson`'s deep value goes, in objects and arrays: past strand's
/// limit for a value of a type, and past what is held of it without memory.
const deep_levels = 3000;

/// JSON that no value read into a type may be, each for one reason: a member
/// given twice, spelled alike and not; nesting past 128; numbers past a kilobyte.
fn anyJson(a: std.mem.Allocator) ![3][]const u8 {
    var deep: std.Io.Writer.Allocating = .init(a);
    try deep.writer.splatBytesAll("[{\"k\":", deep_levels / 2);
    try deep.writer.writeAll("[]");
    try deep.writer.splatBytesAll("}]", deep_levels / 2);
    var long: std.Io.Writer.Allocating = .init(a);
    try long.writer.writeAll("{\"whole\":-1");
    try long.writer.splatByteAll('7', 4000);
    try long.writer.writeAll(",\"part\":0.");
    try long.writer.splatByteAll('3', 4000);
    try long.writer.writeAll("e-12}");
    return .{ "{\"a\":1,\"a\":{\"b\":2,\"b\":[3]},\"\\u0061\":null}", deep.written(), long.written() };
}

test "events holding any JSON, in a segment written by hand, are opened and read as they are" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const J = chronicle.Journal(Carrying);
    for (try anyJson(a)) |body| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        // The last record holds one too: an open reads it before any other.
        try ws.writeRecords(1, 1, &.{
            .{ .seq = 1, .at = 1, .ev = try a.print("{{\"took\":{{\"id\":1,\"body\":{s}}}}}", .{body}) },
            .{ .seq = 2, .at = 2, .ev = try a.print("{{\"many\":[1,{s},\"x\"]}}", .{body}) },
            .{ .seq = 3, .at = 3, .ev = try a.print("{{\"took\":{{\"note\":{s},\"body\":{s},\"id\":3}}}}", .{ body, body }) },
        });
        const journal = try J.open(testing.allocator, io, ws.path, .{ .verify = .full });
        defer journal.deinit(io);
        try expect.equal(Records.fromRaw(3), try journal.verify(io));
        try expect.equal(@as(?Seq, Seq.fromRaw(2)), try journal.seqAtOrAfter(io, .fromRaw(2)));

        const walk = try journal.replay(io, chronicle.beginning);
        defer walk.deinit(io);
        try testing.expectEqualStrings(body, (try walk.next(io)).?.event.took.body.bytes);
        const many = (try walk.next(io)).?.event.many;
        try expect.equal(@as(usize, 3), many.len);
        try testing.expectEqualStrings(body, many[1].bytes);
        const third = (try walk.next(io)).?.event.took;
        try testing.expectEqualStrings(body, third.body.bytes);
        try testing.expectEqualStrings(body, third.note.?.bytes);
        try testing.expect(try walk.next(io) == null);

        const back = try journal.replayBack(io, null);
        defer back.deinit(io);
        try testing.expectEqualStrings(body, (try back.next(io)).?.event.took.note.?.bytes);

        // The tail an open reads, and the records a caller copies.
        const batch = try journal.copySince(testing.allocator, io, chronicle.beginning);
        defer batch.deinit();
        try testing.expectEqualStrings(body, batch.records()[0].event.took.body.bytes);
    }
}

test "a record of an older journal that gives a member twice reads back" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    // The bytes an older version leaves, the checksums worked out apart from
    // this package.
    try ws.write(try ws.segment(1),
        \\{"chronicle":1,"base":1,"root":3116291790}
        \\{"seq":1,"at":1,"v":1,"p":3116291790,"ev":{"took":{"id":1,"body":{"a":1,"a":2,"\u0061":[3]}}},"c":1280071838}
        \\{"seq":2,"at":2,"v":1,"p":1280071838,"ev":{"took":{"id":2,"body":null}},"c":525161787}
        \\
    );
    const journal = try chronicle.Journal(Carrying).open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    try expect.equal(Records.fromRaw(2), try journal.verify(io));
    const walk = try journal.replay(io, chronicle.beginning);
    defer walk.deinit(io);
    try testing.expectEqualStrings("{\"a\":1,\"a\":2,\"\\u0061\":[3]}", (try walk.next(io)).?.event.took.body.bytes);
    try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(3), .{ .took = .{ .id = 3, .body = .null } }, .{})).seq);
}

test "an event holding any JSON is appended byte for byte, read back at once or not" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const J = chronicle.Journal(Carrying);
    const stream = try chronicle.Stream.of("a");
    for (try anyJson(a)) |body| for ([_]Records{ .fromRaw(0), .fromRaw(1024) }) |tail| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const event: Carrying = .{ .took = .{ .id = 1, .body = .{ .bytes = body } } };
        {
            const journal = try J.open(testing.allocator, io, ws.path, .{ .tail_records = tail });
            defer journal.deinit(io);
            _ = try journal.append(io, .fromRaw(1), event, .{});
            _ = try journal.append(io, .fromRaw(2), event, .{ .stream = .{ .id = stream } });
            _ = try journal.appendAll(io, &.{
                .{ .at = .fromRaw(3), .event = .{ .many = &.{ .{ .bytes = body }, .null } } },
                .{ .at = .fromRaw(4), .event = event },
            }, .{ .commit = .atomic, .stream = .{ .id = stream } });
        }
        // On the disk as it was given.
        const segment = try ws.read(try ws.segment(1));
        try expect.equal(@as(usize, 3), std.mem.count(u8, segment, try a.print(",\"body\":{s},\"note\":null}}}}", .{body})));
        try expect.equal(@as(usize, 1), std.mem.count(u8, segment, try a.print(",\"ev\":{{\"many\":[{s},null]}}", .{body})));

        const journal = try J.open(testing.allocator, io, ws.path, .{ .tail_records = tail });
        defer journal.deinit(io);
        try expect.equal(Records.fromRaw(4), try journal.verify(io));
        const read = try journal.readStream(io, stream, .fromRaw(1));
        defer read.deinit();
        try testing.expectEqualStrings(body, (try read.next(io)).?.event.took.body.bytes);
        // Compaction copies the lines it keeps, and a truncated stream's go.
        try journal.truncateStreamBefore(io, stream, .fromRaw(3));
        try journal.compact(io, Seq.fromRaw(1));
        const left = try journal.replay(io, Seq.fromRaw(1));
        defer left.deinit(io);
        const last = (try left.next(io)).?;
        try expect.equal(Seq.fromRaw(4), last.seq);
        try testing.expectEqualStrings(body, last.event.took.body.bytes);
        try testing.expect(try left.next(io) == null);
    };
}

test "a journal is compacted, opened and refreshed with a newest segment that holds no record, whatever its tail keeps" {
    const io = testing.io;
    const person = try chronicle.Stream.of("person");
    for ([_]Records{ .fromRaw(0), .fromRaw(1), .fromRaw(1024) }) |tail| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, .{ .tail_records = tail });
            defer journal.deinit(io);
            for (1..3) |seq| _ = try journal.append(io, .fromRaw(@intCast(seq)), created(@intCast(seq), "n"), .{ .stream = .{ .id = person } });
            try journal.truncateStreamBefore(io, person, .fromRaw(2));
            // Record 1 becomes a stub, in a segment sealed for it: the one
            // after it is empty until the next append.
            try journal.compact(io, chronicle.beginning);
            try expect.equal(@as(usize, 2), try journal.segmentCount(io));
            try testing.expect(std.mem.find(u8, try ws.read(try ws.segment(1)), "\"sc\":") != null);
            // Nothing is left to do, and that is no error either.
            try journal.compact(io, chronicle.beginning);
            try journal.refresh(io);
            try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
        }
        {
            const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read, .tail_records = tail });
            defer reader.deinit(io);
            try reader.refresh(io);
            try expect.equal(Seq.fromRaw(2), try reader.lastSeq(io));
        }
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .tail_records = tail });
        defer journal.deinit(io);
        const next = try journal.append(io, .fromRaw(3), created(3, "n"), .{ .stream = .{ .id = person } });
        try expect.equal(Seq.fromRaw(3), next.seq);
        try expect.equal(chronicle.StreamVersion.fromRaw(3), next.version.?);
        try expect.equal(@as(usize, 2), try journal.segmentCount(io));
        // Records 2 and 3: the stub is no event.
        try expect.equal(Records.fromRaw(2), try journal.verify(io));
    }
}

test "a rotation that stopped before its record leaves a journal that opens, whatever its tail keeps" {
    const io = testing.io;
    const J = chronicle.Journal(Carrying);
    for ([_]Records{ .fromRaw(0), .fromRaw(1), .fromRaw(1024) }) |tail| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        try ws.write(try ws.segment(1),
            \\{"chronicle":1,"base":1,"root":3116291790}
            \\{"seq":1,"at":1,"v":1,"p":3116291790,"ev":{"took":{"id":1,"body":{"a":1,"a":2,"\u0061":[3]}}},"c":1280071838}
            \\{"seq":2,"at":2,"v":1,"p":1280071838,"ev":{"took":{"id":2,"body":null}},"c":525161787}
            \\
        );
        // Its first line says what is before it, and no record follows.
        try ws.write(try ws.segment(3),
            \\{"chronicle":1,"base":3,"root":525161787}
            \\
        );
        {
            const reader = try J.open(testing.allocator, io, ws.path, .{ .access = .read, .tail_records = tail });
            defer reader.deinit(io);
            try reader.refresh(io);
            try expect.equal(Seq.fromRaw(2), try reader.lastSeq(io));
        }
        const journal = try J.open(testing.allocator, io, ws.path, .{ .tail_records = tail });
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(3), .{ .took = .{ .id = 3, .body = .null } }, .{})).seq);
        try expect.equal(@as(usize, 2), try journal.segmentCount(io));
        try expect.equal(Records.fromRaw(3), try journal.verify(io));
    }
}

test "an event that is any JSON itself, or holds it beside its tag, is written and read" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (try anyJson(a)) |body| {
        {
            var ws = try Workspace.init("log");
            defer ws.deinit();
            const journal = try chronicle.Journal(chronicle.Raw).open(testing.allocator, io, ws.path, .{});
            defer journal.deinit(io);
            _ = try journal.append(io, .fromRaw(1), .{ .bytes = body }, .{});
            const walk = try journal.replay(io, chronicle.beginning);
            defer walk.deinit(io);
            try testing.expectEqualStrings(body, (try walk.next(io)).?.event.bytes);
        }
        var ws = try Workspace.init("log");
        defer ws.deinit();
        // The arm's name first, as it is written, and after what it names.
        try ws.writeRecords(1, 1, &.{
            .{ .seq = 1, .ev = try a.print("{{\"kind\":\"took\",\"id\":1,\"body\":{s},\"note\":{s}}}", .{ body, body }) },
            .{ .seq = 2, .ev = try a.print("{{\"id\":1,\"body\":{s},\"note\":{s},\"kind\":\"took\"}}", .{ body, body }) },
        });
        const journal = try chronicle.Journal(Carrying.Named).open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        const walk = try journal.replay(io, chronicle.beginning);
        defer walk.deinit(io);
        for (0..2) |_| {
            const took = (try walk.next(io)).?.event.took;
            try testing.expectEqualStrings(body, took.body.bytes);
            try testing.expectEqualStrings(body, took.note.?.bytes);
        }
    }
}

test "an older event of any JSON reaches the migrate hook, and the unknown arm, as its bytes" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const J = chronicle.Journal(Carrying);
    const migrate = struct {
        fn f(_: std.mem.Allocator, _: u32, event: chronicle.Raw) J.MigrateError!Carrying {
            return .{ .took = .{ .id = 9, .body = event } };
        }
    }.f;
    for (try anyJson(a)) |body| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev = body }});
        {
            const journal = try J.open(testing.allocator, io, ws.path, .{ .schema_version = 2, .migrate = migrate });
            defer journal.deinit(io);
            const walk = try journal.replay(io, chronicle.beginning);
            defer walk.deinit(io);
            try testing.expectEqualStrings(body, (try walk.next(io)).?.event.took.body.bytes);
        }
        const journal = try J.open(testing.allocator, io, ws.path, .{ .schema_version = 2 });
        defer journal.deinit(io);
        const walk = try journal.replay(io, chronicle.beginning);
        defer walk.deinit(io);
        try testing.expectEqualStrings(body, (try walk.next(io)).?.event.unknown.bytes);
    }
}

test "what a record holds in a type stays strict beside JSON that is kept" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const twice = (try anyJson(a))[0];
    const digits: []const u8 = &@as([2000]u8, @splat('3'));

    inline for (.{ Carrying, Carrying, Carrying.Named, Carrying.Weighed, strand.json.Value }, [_][]const u8{
        // A field given twice, before what is kept and after it.
        try a.print("{{\"took\":{{\"id\":1,\"id\":1,\"body\":{s}}}}}", .{twice}),
        try a.print("{{\"took\":{{\"id\":1,\"body\":{s},\"body\":1}}}}", .{twice}),
        try a.print("{{\"id\":1,\"body\":{s},\"id\":1,\"kind\":\"took\"}}", .{twice}),
        // A number too long for the limit a type is read under.
        try a.print("{{\"took\":{{\"weight\":0.{s},\"body\":{s}}}}}", .{ digits, twice }),
        // Any JSON, read into a value.
        twice,
    }) |Event_, ev| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev = ev }});
        try expect.failure(error.CorruptRecord, chronicle.Journal(Event_).open(testing.allocator, io, ws.path, .{}));
    }

    // The envelope's own members, too.
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var written: Handwritten = try .init(1, 1);
    defer written.deinit();
    try written.checked(try a.print("{{\"seq\":1,\"at\":1,\"at\":1,\"v\":1,\"p\":1,\"ev\":{{\"took\":{{\"id\":1,\"body\":{s}}}}}", .{twice}));
    try ws.write(try ws.segment(1), written.written());
    try expect.failure(error.CorruptRecord, chronicle.Journal(Carrying).open(testing.allocator, io, ws.path, .{}));

    // And what is written: a value that gives a name twice, and one whose
    // number is past the limit a value is read under.
    var values_at = try Workspace.init("log");
    defer values_at.deinit();
    const journal = try chronicle.Journal(strand.json.Value).open(testing.allocator, io, values_at.path, .{ .tail_records = .fromRaw(0) });
    defer journal.deinit(io);
    const one: strand.json.Value = .{ .number = "1" };
    try expect.failure(error.NotRoundTrippable, journal.append(io, .fromRaw(1), .{ .object = &.{ .{ .key = "a", .value = one }, .{ .key = "a", .value = one } } }, .{}));
    try expect.failure(error.RecordTooLarge, journal.append(io, .fromRaw(1), .{ .number = digits }, .{}));
    try expect.equal(chronicle.beginning, try journal.lastSeq(io));
}

test "what is not JSON is refused where any JSON is kept, on writing and on reading" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const J = chronicle.Journal(Carrying);
    const deep = (try anyJson(a))[1];
    const wrong_close = try a.dupe(u8, deep);
    wrong_close[wrong_close.len - 1] = '}';
    for ([_][]const u8{
        "",
        "{\"a\":1",
        "[1,]",
        "[,1]",
        "{\"a\":1,}",
        "{\"a\" 1}",
        "{1:1}",
        "[1 2]",
        "[1}",
        "{\"a\":1]",
        "01",
        "1.",
        "\"\x01\"",
        "\"\xff\"",
        "nul",
        "1 2",
        "[1]]",
        deep[0 .. deep.len - 1],
        wrong_close,
    }) |bad| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            const journal = try J.open(testing.allocator, io, ws.path, .{ .tail_records = .fromRaw(0) });
            defer journal.deinit(io);
            try expect.failure(error.NotRoundTrippable, journal.append(io, .fromRaw(1), .{ .took = .{ .id = 1, .body = .{ .bytes = bad } } }, .{}));
            try expect.equal(chronicle.beginning, try journal.lastSeq(io));
            try expect.equal(Records.fromRaw(0), try journal.verify(io));
        }
        var by_hand = try Workspace.init("log");
        defer by_hand.deinit();
        try by_hand.writeRecords(1, 1, &.{.{ .seq = 1, .ev = try a.print("{{\"took\":{{\"id\":1,\"body\":{s}}}}}", .{bad}) }});
        try expect.failure(error.CorruptRecord, J.open(testing.allocator, io, by_hand.path, .{}));
    }
}

test "a record as deep as its size allows is kept, and one past it is too large" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const J = chronicle.Journal(chronicle.Raw);
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const max = 256 * 1024;
    const journal = try J.open(testing.allocator, io, ws.path, .{ .max_record_bytes = .fromRaw(max) });
    defer journal.deinit(io);
    // Two bytes a level, but for the envelope's hundred or so.
    const levels = (max - 128) / 2;
    var text: std.Io.Writer.Allocating = .init(a);
    try text.writer.splatByteAll('[', levels);
    try text.writer.splatByteAll(']', levels);
    _ = try journal.append(io, .fromRaw(1), .{ .bytes = text.written() }, .{});
    const walk = try journal.replay(io, chronicle.beginning);
    defer walk.deinit(io);
    try testing.expectEqualStrings(text.written(), (try walk.next(io)).?.event.bytes);

    text.clearRetainingCapacity();
    try text.writer.splatByteAll('[', max / 2);
    try text.writer.splatByteAll(']', max / 2);
    try expect.failure(error.RecordTooLarge, journal.append(io, .fromRaw(2), .{ .bytes = text.written() }, .{}));
    try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));
}

test "a deep record that memory runs out for is not taken for damage" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const J = chronicle.Journal(Carrying);
    var ws = try Workspace.init("log");
    defer ws.deinit();
    try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev = try a.print("{{\"took\":{{\"id\":1,\"body\":{s}}}}}", .{(try anyJson(a))[1]}) }});
    const before = try ws.read(try ws.segment(1));
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index });
        const journal = J.open(failing.allocator(), io, ws.path, .{}) catch |err| {
            if (err != error.OutOfMemory) return err;
            try testing.expectEqualStrings(before, try ws.read(try ws.segment(1)));
            continue;
        };
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));
        if (!failing.has_induced_failure) break;
    }
}

test "an event of any width is appended and read back as it was given" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    // Two hundred names in one object, more than strand writes without an allocator.
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    for (0..200) |i| try text.writer.print("{c}\"k{d}\":{d}", .{ @as(u8, if (i == 0) '{' else ','), i, i });
    try text.writer.writeByte('}');

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const value = try strand.json.parseLeaky(strand.json.Value, arena.allocator(), text.written(), .{});
    const raw = try strand.json.parseLeaky(strand.json.Raw, arena.allocator(), text.written(), .{});

    inline for (.{ value, raw }, .{ "value", "raw" }) |event, name| {
        const J = chronicle.Journal(@TypeOf(event));
        const journal = try J.open(testing.allocator, io, try ws.beside(name), .{});
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), event, .{});
        const batch = try journal.copySince(testing.allocator, io, chronicle.beginning);
        defer batch.deinit();
        try expect.equalDeep(event, batch.records()[0].event);
        try testing.expect(std.mem.find(u8, batch.records()[0].bytes, text.written()) != null);
    }
}

test "copySince owns dynamic Value keys strings containers and number spelling" {
    const J = chronicle.Journal(strand.json.Value);
    const Migration = struct {
        fn migrate(a: std.mem.Allocator, _: u32, _: chronicle.Raw) J.MigrateError!strand.json.Value {
            return strand.json.parseLeaky(strand.json.Value, a, "{\"key\":[\"text\",1e2]}", .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Unmigratable,
            };
        }
    };
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    try ws.writeRecords(1, 1, &.{.{ .seq = 1, .ev = "{}" }});
    var batch: *J.Batch = undefined;
    {
        const journal = try J.open(testing.allocator, io, ws.path, .{ .schema_version = 2, .migrate = Migration.migrate });
        defer journal.deinit(io);
        batch = try journal.copySince(testing.allocator, io, Seq.fromRaw(0));
    }
    defer batch.deinit();
    const member = batch.records()[0].event.object[0];
    try testing.expectEqualStrings("key", member.key);
    try testing.expectEqualStrings("text", member.value.array[0].string);
    try testing.expectEqualStrings("1e2", member.value.array[1].number);
}

test "an oversized stored snapshot is reported by its read bound" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
        try journal.snapshot(io, &@as([100]u8, @splat('s')));
    }
    try expect.failure(error.SnapshotTooLarge, Journal.open(testing.allocator, io, ws.path, .{ .max_snapshot_bytes = Bytes.fromRaw(64) }));
}

test "the shared document bound leaves an oversized cursor a corrupt cursor" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);
    try ws.write(try ws.sub("reports.cursor"), &@as([4097]u8, @splat(' ')));
    try expect.failure(error.CorruptCursor, journal.tailer(io, "reports"));
}

test "a failed restart releases each file only once after a torn header" {
    var ws = try Workspace.init("log");
    defer ws.deinit();
    try ws.write(try ws.segment(1), "{\"chronicle\":");
    // Every file the journal opens and every close of one, over a `FaultIo`
    // that fails each write: a close of a handle not open is counted and
    // not made, since the number may be someone else's by then.
    const Handles = struct {
        live: std.ArrayList(Io.File.Handle) = .empty,
        duplicate: usize = 0,

        const Layer = shakedown.Layer(@This(), .{ .dirCreateFile = create, .dirOpenFile = open, .fileClose = close });

        fn opened(u: ?*anyopaque, file: Io.File) Io.File.OpenError!Io.File {
            const layer = Layer.of(u);
            layer.state.live.append(testing.allocator, file.handle) catch {
                layer.base.vtable.fileClose(layer.base.userdata, &.{file});
                return error.SystemResources;
            };
            return file;
        }
        fn create(u: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
            const base = Layer.of(u).base;
            return opened(u, try base.vtable.dirCreateFile(base.userdata, dir, path, opts));
        }
        fn open(u: ?*anyopaque, dir: Io.Dir, path: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            const base = Layer.of(u).base;
            return opened(u, try base.vtable.dirOpenFile(base.userdata, dir, path, opts));
        }
        fn close(u: ?*anyopaque, files: []const Io.File) void {
            const layer = Layer.of(u);
            for (files) |file| {
                const slot = std.mem.findScalar(Io.File.Handle, layer.state.live.items, file.handle) orelse {
                    layer.state.duplicate += 1;
                    continue;
                };
                _ = layer.state.live.swapRemove(slot);
                layer.base.vtable.fileClose(layer.base.userdata, &.{file});
            }
        }
    };
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{writes_fail} });
    defer fio.deinit();
    var handles: Handles.Layer = .init(fio.io(), .{});
    defer handles.state.live.deinit(testing.allocator);
    try expect.failure(error.WriteFailed, Journal.open(testing.allocator, handles.io(), ws.path, .{ .sync = .never }));
    try expect.equal(@as(usize, 0), handles.state.live.items.len);
    try expect.equal(@as(usize, 0), handles.state.duplicate);
}

test "reading escaped metadata propagates every allocation failure" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var written = try Handwritten.init(1, 1);
    defer written.deinit();
    written.bytes.clearRetainingCapacity();
    try written.raw("{\"chronicle\":1,\"ba\\u0073e\":1,\"root\":1}\n");
    try written.checked("{\"s\\u0065q\":1,\"at\":1,\"v\":1,\"p\":1,\"ev\":{\"created\":{\"id\":1,\"name\":\"one\"}}");
    try ws.write(try ws.segment(1), written.written());
    const Reader = struct {
        fn read(a: std.mem.Allocator, inner: Io, path: []const u8) !void {
            const journal = try Journal.open(a, inner, path, .{ .access = .read, .tail_records = Records.fromRaw(0) });
            defer journal.deinit(inner);
            try expect.equal(Seq.fromRaw(1), try journal.lastSeq(inner));
            try expect.equal(@as(?Seq, Seq.fromRaw(1)), try journal.seqAtOrAfter(inner, .fromRaw(1)));
            const walk = try journal.replay(inner, Seq.fromRaw(0));
            defer walk.deinit(inner);
            try testing.expectEqualStrings("one", (try walk.next(inner)).?.event.created.name);
        }
    };
    var no_resize: shakedown.alloc.NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), Reader.read, .{ io, ws.path });
}

test "a rotation reserves its inventory before publishing a new active file" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const journal = try Journal.open(failing.allocator(), io, ws.path, .{
        .sync = .never,
        .tail_records = Records.fromRaw(0),
        .verify_round_trip = false,
        .max_segment_records = Records.fromRaw(1),
    });
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), created(1, "n"), .{});
    while (quiescent(journal).log.segments.items.len < quiescent(journal).log.segments.capacity) {
        _ = try journal.append(io, .fromRaw(1), created(1, "n"), .{});
    }
    const previous = try journal.lastSeq(io);
    const base = quiescent(journal).log.segments.items[quiescent(journal).log.segments.items.len - 1].base_seq;
    failing.fail_index = failing.alloc_index;
    try expect.failure(error.OutOfMemory, journal.append(io, .fromRaw(1), created(1, "n"), .{}));
    failing.fail_index = std.math.maxInt(usize);
    // Even a failed write leaves each live file paired with its inventory.
    try expect.equal(base, quiescent(journal).log.active.?.builder.base_seq);
    try expect.equal(previous, try journal.lastSeq(io));
    _ = try journal.reconcile(io);
    try expect.equal(scalar.following(previous), (try journal.append(io, .fromRaw(1), created(1, "n"), .{})).seq);
}

pub const RefusingEvent = struct {
    text: []const u8,
    refuse: bool = false,
    partial: bool = false,
    pub fn strandSerialize(value: RefusingEvent, access: anytype) @TypeOf(access.*).Error!void {
        if (value.refuse and !value.partial) return access.reject(1);
        try access.write(.{ .text = value.text });
        if (value.refuse) return access.reject(2);
    }
    pub fn strandDeserialize(access: anytype) @TypeOf(access.*).Error!RefusingEvent {
        const value = try access.read(struct { text: []const u8 });
        return .{ .text = value.text };
    }
};

test "a codec's refusal to write an event is distinct from an encoding allocation failure" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const J = chronicle.Journal(RefusingEvent);
    for ([_]usize{ 0, 2 }) |tail_records| {
        const journal = try J.open(testing.allocator, io, ws.path, .{ .sync = .never, .tail_records = Records.fromRaw(tail_records), .verify_round_trip = tail_records != 0 });
        defer journal.deinit(io);
        const previous = try journal.lastSeq(io);
        for ([_]bool{ false, true }) |partial| {
            try expect.failure(error.NotRoundTrippable, journal.append(io, .fromRaw(1), .{
                .text = &@as([4096]u8, @splat('x')),
                .refuse = true,
                .partial = partial,
            }, .{}));
            try expect.equal(previous, try journal.lastSeq(io));
            try testing.expect(!(try journal.status(io)).persistence_failed);
        }
        try expect.equal(scalar.following(previous), (try journal.append(io, .fromRaw(1), .{ .text = "next" }, .{})).seq);
    }
}

test "encoding owns the cause of every allocation failure with and without a tail" {
    const Case = struct {
        fn append(a: std.mem.Allocator, io: Io, tail_records: usize) !void {
            var ws = try Workspace.init("log");
            defer ws.deinit();
            const J = chronicle.Journal(RefusingEvent);
            const journal = try J.open(a, io, ws.path, .{
                .sync = .never,
                .tail_records = Records.fromRaw(tail_records),
                .verify_round_trip = tail_records != 0,
            });
            defer journal.deinit(io);
            _ = try journal.append(io, .fromRaw(1), .{ .text = &@as([4096]u8, @splat('x')) }, .{});
            try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));
        }
    };
    for ([_]usize{ 0, 2 }) |tail_records| {
        var no_resize: shakedown.alloc.NoResize = .init(testing.allocator);
        try testing.checkAllAllocationFailures(no_resize.allocator(), Case.append, .{ testing.io, tail_records });
    }
}

/// Whether `Owner` is a handle that holds its state and nothing else, in
/// its one private field: what the public API hands out by pointer.
fn ownsOnlyItsState(comptime Owner: type) bool {
    const names = @typeInfo(Owner).@"struct".field_names;
    return names.len == 1 and std.mem.eql(u8, names[0], "state");
}

test "managed journal exposes no writable state or live value storage" {
    try testing.expect(ownsOnlyItsState(Journal));
    try testing.expect(@typeInfo(@typeInfo(@TypeOf(Journal.open)).@"fn".return_type.?).error_union.payload == *Journal);
}

test "managed replay exposes no writable state or live value storage" {
    try testing.expect(ownsOnlyItsState(Journal.Replay));
    inline for (.{ Journal.replay, Journal.replayAt, Journal.Tailer.replay }) |make| {
        try testing.expect(@typeInfo(@typeInfo(@TypeOf(make)).@"fn".return_type.?).error_union.payload == *Journal.Replay);
    }
}

test "managed follower exposes no writable state or live value storage" {
    try testing.expect(ownsOnlyItsState(Journal.Follower));
    try testing.expect(@typeInfo(@typeInfo(@TypeOf(Journal.follow)).@"fn".return_type.?).error_union.payload == *Journal.Follower);
}

test "managed tailer exposes no writable state or live value storage" {
    try testing.expect(ownsOnlyItsState(Journal.Tailer));
    try testing.expect(@typeInfo(@typeInfo(@TypeOf(Journal.tailer)).@"fn".return_type.?).error_union.payload == *Journal.Tailer);
}

test "managed result batch exposes no writable state or live value storage" {
    try testing.expect(ownsOnlyItsState(Journal.Batch));
    try testing.expect(@typeInfo(@typeInfo(@TypeOf(Journal.copySince)).@"fn".return_type.?).error_union.payload == *Journal.Batch);
    try testing.expect(@TypeOf(Journal.Batch.records) == fn (*const Journal.Batch) []const Journal.Record);
    try testing.expect(@TypeOf(Journal.Batch.complete) == fn (*const Journal.Batch) bool);
}

test "managed result readers expose no writable state or live value storage" {
    try testing.expect(ownsOnlyItsState(Journal.Readers));
    try testing.expect(@typeInfo(@typeInfo(@TypeOf(Journal.readers)).@"fn".return_type.?).error_union.payload == *Journal.Readers);
    try testing.expect(@TypeOf(Journal.Readers.items) == fn (*const Journal.Readers) []const Journal.Reader);
}

test "managed result readers own their observations after the journal closes" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var list: *Journal.Readers = undefined;
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        const tail = try journal.tailer(io, "reports");
        defer tail.deinit();
        try tail.commit(io, Seq.fromRaw(7));
        list = try journal.readers(testing.allocator, io);
        errdefer list.deinit();
        try tail.commit(io, Seq.fromRaw(9));
        try tail.forget(io);
    }
    defer list.deinit();
    const observation: *const Journal.Readers = list;
    try expect.equal(@as(usize, 1), observation.items().len);
    try testing.expectEqualStrings("reports", observation.items()[0].name);
    try expect.equal(Seq.fromRaw(7), observation.items()[0].cursor);
}

test "managed result readers release every construction allocation" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const Construct = struct {
        fn run(gpa: std.mem.Allocator, inner: Io, path: []const u8, expected: usize) !void {
            const journal = try Journal.open(gpa, inner, path, .{ .access = .read });
            defer journal.deinit(inner);
            const list = try journal.readers(gpa, inner);
            defer list.deinit();
            try expect.equal(expected, list.items().len);
            for (list.items()) |reader| try expect.equal(Seq.fromRaw(3), reader.cursor);
        }
    };
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
    }
    var no_resize: shakedown.alloc.NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), Construct.run, .{ io, ws.path, @as(usize, 0) });
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        // More than one ArrayList growth, with independently owned names.
        for (0..40) |i| {
            var buffer: [32]u8 = undefined;
            const name = try std.mem.print(&buffer, "reader-{d}", .{i});
            const tail = try journal.tailer(io, name);
            defer tail.deinit();
            try tail.commit(io, Seq.fromRaw(3));
        }
    }
    try testing.checkAllAllocationFailures(no_resize.allocator(), Construct.run, .{ io, ws.path, @as(usize, 40) });
}

test "managed owners release every construction allocation" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
        try journal.snapshot(io, "fold");
        const tail = try journal.tailer(io, "reports");
        defer tail.deinit();
        try tail.commit(io, Seq.fromRaw(1));
    }
    const Construct = struct {
        fn run(gpa: std.mem.Allocator, inner: Io, path: []const u8) !void {
            const journal = try Journal.open(gpa, inner, path, .{ .access = .read, .verify = .full });
            defer journal.deinit(inner);
            if (try journal.loadSnapshot(gpa, inner)) |snapshot| snapshot.deinit();
            const tail = try journal.tailer(inner, "reports");
            defer tail.deinit();
            try testing.expectEqualStrings("reports", tail.name());
            try expect.equal(Seq.fromRaw(1), try tail.cursor(inner));
            const walk = try tail.replay(inner);
            defer walk.deinit(inner);
            try expect.equal(null, try walk.next(inner));
            try walk.rearmAt(inner, .after(Seq.fromRaw(0)));
            try expect.equal(Seq.fromRaw(1), (try walk.next(inner)).?.seq);
            const at = try journal.replayAt(inner, walk.position());
            defer at.deinit(inner);
            try expect.equal(null, try at.next(inner));
        }
    };
    var no_resize: shakedown.alloc.NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), Construct.run, .{ io, ws.path });
}

test "a zero read buffer still opens replays and backs up whole records" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var copy = try Workspace.init("copy");
    defer copy.deinit();
    const options: Journal.Options = .{
        .sync = .never,
        .read_buffer_size = Bytes.fromRaw(0),
        .write_buffer_size = Bytes.fromRaw(0),
        .max_segment_records = Records.fromRaw(2),
    };
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        try fill(io, journal, 1, 5, "one");
        try expect.equal(Records.fromRaw(5), try journal.verify(io));
        try expect.equal(Seq.fromRaw(5), try journal.backup(io, copy.path));
    }
    const reopened = try Journal.open(testing.allocator, io, copy.path, options);
    defer reopened.deinit(io);
    const walk = try reopened.replay(io, Seq.fromRaw(0));
    defer walk.deinit(io);
    for (1..6) |seq| {
        const record = (try walk.next(io)).?;
        try expect.equal(Seq.fromRaw(seq), record.seq);
        try testing.expectEqualStrings("one", record.event.created.name);
    }
    try expect.equal(null, try walk.next(io));
}

//========================================================================
// Conditional appends: expected last sequence number.
//========================================================================

test "an append that expects the newest record appends only while it is still the newest" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);

    // An empty journal is one whose newest record is 0.
    try expect.equal(Seq.fromRaw(1), (try journal.append(io, .fromRaw(1), created(1, "one"), .{ .expect = Seq.fromRaw(0) })).seq);
    var found: Journal.AppendDiagnostics = .{ .newest = Seq.fromRaw(99) };
    try expect.failure(error.WrongExpectedSeq, journal.append(io, .fromRaw(2), created(2, "late"), .{ .expect = Seq.fromRaw(0), .diagnostics = &found }));
    try expect.equal(Seq.fromRaw(1), found.newest);
    try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));
    try expect.equal(Seq.fromRaw(2), (try journal.append(io, .fromRaw(2), created(2, "two"), .{ .expect = Seq.fromRaw(1) })).seq);

    // A batch: all of it or none of it goes on the expectation, an empty
    // one included.
    const batch = [_]Journal.Entry{
        .{ .at = .fromRaw(3), .event = created(3, "three") },
        .{ .at = .fromRaw(4), .event = created(4, "four") },
    };
    try expect.failure(error.WrongExpectedSeq, journal.appendAll(io, &batch, .{ .expect = Seq.fromRaw(1), .diagnostics = &found }));
    try expect.equal(Seq.fromRaw(2), found.newest);
    try expect.failure(error.WrongExpectedSeq, journal.appendAll(io, &.{}, .{ .expect = Seq.fromRaw(1), .commit = .atomic }));
    try expect.equal(Seq.fromRaw(2), (try journal.appendAll(io, &.{}, .{ .expect = Seq.fromRaw(2), .commit = .atomic })).seq);
    try expect.equal(Seq.fromRaw(4), (try journal.appendAll(io, &batch, .{ .expect = Seq.fromRaw(2), .commit = .atomic })).seq);
    try expect.equal(Records.fromRaw(4), try journal.verify(io));
}

test "an expectation is not looked at by a journal that refuses every append" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
    }
    const reader = try Journal.open(testing.allocator, io, ws.path, .{ .access = .read });
    defer reader.deinit(io);
    try expect.failure(error.ReadOnly, reader.append(io, .fromRaw(2), created(2, "no"), .{ .expect = Seq.fromRaw(7) }));
}

/// One of several writers that fold the journal and append what they
/// decided, each expecting the record it folded to: every success is the
/// one record after what it expected.
const Racer = struct {
    journal: *Journal,
    id: u32,
    rounds: u64,
    won: std.ArrayList(u64) = .empty,
    lost: u64 = 0,

    fn run(racer: *Racer, io: Io) anyerror!void {
        var last = try racer.journal.lastSeq(io);
        while (scalar.below(last, Seq.fromRaw(racer.rounds))) {
            var found: Journal.AppendDiagnostics = .{};
            const next = scalar.following(last);
            if (racer.journal.append(io, .fromRaw(try aegis.int.cast(i64, next.raw())), created(racer.id, "racing"), .{ .expect = last, .diagnostics = &found })) |appended| {
                if (appended.seq != next) return error.TestNotTheNextRecord;
                try racer.won.append(testing.allocator, appended.seq.raw());
                last = appended.seq;
            } else |err| switch (err) {
                error.WrongExpectedSeq => {
                    if (scalar.atMost(found.newest, last)) return error.TestFoundNotAhead;
                    racer.lost += 1;
                    last = found.newest;
                },
                else => |e| return e,
            }
        }
    }
};

test "of several writers expecting the same record, exactly one appends after it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
    defer journal.deinit(io);

    const rounds = 600;
    var racers: [6]Racer = undefined;
    for (&racers, 0..) |*racer, i| racer.* = .{ .journal = journal, .id = @intCast(i), .rounds = rounds };
    defer for (&racers) |*racer| racer.won.deinit(testing.allocator);

    var tasks: [racers.len]Io.Future(anyerror!void) = undefined;
    var started: usize = 0;
    defer for (tasks[0..started]) |*task| task.cancel(io) catch |err| {
        // Cancellation joins the task; its error is expected during cleanup or was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    for (&racers, &tasks) |*racer, *task| {
        task.* = io.concurrent(Racer.run, .{ racer, io }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return error.SkipZigTest,
        };
        started += 1;
    }
    for (tasks[0..started]) |*task| try task.await(io);
    started = 0;

    // Every sequence number has exactly one winner, and the log is exactly
    // the records the winners appended, in order.
    var winners: [rounds + 1]u8 = @splat(0);
    for (&racers) |*racer| for (racer.won.items) |seq| {
        winners[seq] += 1;
    };
    for (winners[1..]) |count| try expect.equal(@as(u8, 1), count);
    try expect.equal(Seq.fromRaw(rounds), try journal.lastSeq(io));
    try expect.equal(Records.fromRaw(rounds), try journal.verify(io));
    const walk = try journal.replay(io, Seq.fromRaw(0));
    defer walk.deinit(io);
    while (try walk.next(io)) |record| {
        const id = record.event.created.id;
        try testing.expect(std.mem.findScalar(u64, racers[id].won.items, record.seq.raw()) != null);
    }
}

//========================================================================
// Atomic batches: all of a batch, or none of it.
//========================================================================

fn atomicEntries() [3]Journal.Entry {
    return .{
        .{ .at = .fromRaw(3), .event = created(3, "three") },
        .{ .at = .fromRaw(4), .event = created(4, "four") },
        .{ .at = .fromRaw(5), .event = created(5, "five") },
    };
}

test "every record of an atomic batch names the batch, and one written alone does not" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
        _ = try journal.appendAll(io, &.{.{ .at = .fromRaw(2), .event = created(2, "alone") }}, .{ .commit = .atomic });
        const batch = atomicEntries();
        try expect.equal(Seq.fromRaw(5), (try journal.appendAll(io, &batch, .{ .commit = .atomic })).seq);
        try expect.equal(Records.fromRaw(5), try journal.verify(io));
    }
    const bytes = try ws.read(try ws.segment(1));
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    _ = lines.next();
    for ([_]?[]const u8{ null, null, ",\"bf\":3,\"bl\":5,\"ev\":", ",\"bf\":3,\"bl\":5,\"ev\":", ",\"bf\":3,\"bl\":5,\"ev\":" }) |marker| {
        const line = lines.next().?;
        if (marker) |m| try testing.expect(std.mem.find(u8, line, m) != null) else try testing.expect(std.mem.find(u8, line, "\"bf\"") == null);
    }
    // Reopened, the same five records, the batch read whole.
    const reopened = try Journal.open(testing.allocator, io, ws.path, .{});
    defer reopened.deinit(io);
    try expect.equal(Records.fromRaw(5), try reopened.verify(io));
}

/// A journal of records 1 and 2, then an atomic or a group batch of 3 to 5,
/// in `ws`: its segment file's bytes, and where the batch begins in them.
fn batchedLog(ws: *Workspace, commit: Journal.Commit) !struct { bytes: []u8, from: usize } {
    const io = testing.io;
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
        _ = try journal.append(io, .fromRaw(2), created(2, "two"), .{});
        const batch = atomicEntries();
        _ = try journal.appendAll(io, &batch, .{ .commit = commit });
    }
    const bytes = try ws.read(try ws.segment(1));
    const from = std.mem.find(u8, bytes, "{\"seq\":3,").?;
    return .{ .bytes = bytes, .from = from };
}

test "a log cut anywhere inside an atomic batch opens without any of it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const log = try batchedLog(&ws, .atomic);

    // Every cut from the batch's first byte to the byte before its last
    // newline: a crash at any point of the batch's write.
    for (log.from + 1..log.bytes.len) |cut| {
        var each = try Workspace.init("cut");
        defer each.deinit();
        try each.write(try each.segment(1), log.bytes[0..cut]);

        // A reader beside the writer never shortens the file, and reads
        // none of the batch.
        {
            const reader = try Journal.open(testing.allocator, io, each.path, .{ .access = .read });
            defer reader.deinit(io);
            try expect.equal(Seq.fromRaw(2), try reader.lastSeq(io));
            try expect.equal(Records.fromRaw(2), try reader.verify(io));
        }
        // A writer may not drop it when told not to.
        try expect.failure(error.TruncatedRecord, Journal.open(testing.allocator, io, each.path, .{ .on_truncated = .fail }));
        // And drops it whole when it may, then carries on after record 2.
        {
            const journal = try Journal.open(testing.allocator, io, each.path, .{});
            defer journal.deinit(io);
            try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
            try expect.equal(Bytes.fromRaw(cut - log.from), (try journal.status(io)).dropped_bytes);
            try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(9), created(9, "after"), .{})).seq);
            try expect.equal(Records.fromRaw(3), try journal.verify(io));
        }
        const reopened = try Journal.open(testing.allocator, io, each.path, .{});
        defer reopened.deinit(io);
        try expect.equal(Records.fromRaw(3), try reopened.verify(io));
    }

    // Uncut, the batch is there.
    const whole = try Journal.open(testing.allocator, io, ws.path, .{});
    defer whole.deinit(io);
    try expect.equal(Seq.fromRaw(5), try whole.lastSeq(io));
}

/// A journal of two records and an atomic batch of twelve long ones, record
/// 15 after it when `followed`, and where in its one segment the batch lies.
fn longBatchedLog(ws: *Workspace, followed: bool) !struct { bytes: []u8, from: usize, to: usize } {
    const io = testing.io;
    const long: [200]u8 = @splat('n');
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
        _ = try journal.append(io, .fromRaw(2), created(2, "two"), .{});
        var batch: [12]Journal.Entry = undefined;
        for (&batch, 3..) |*entry, i| entry.* = .{ .at = .fromRaw(@intCast(i)), .event = created(@intCast(i), &long) };
        _ = try journal.appendAll(io, &batch, .{ .commit = .atomic });
        if (followed) _ = try journal.append(io, .fromRaw(15), created(15, "after"), .{});
    }
    const bytes = try ws.read(try ws.segment(1));
    const from = std.mem.find(u8, bytes, "{\"seq\":3,").?;
    const to = std.mem.find(u8, bytes, "{\"seq\":15,") orelse bytes.len;
    return .{ .bytes = bytes, .from = from, .to = to };
}

test "an atomic batch with any of its sectors missing opens without any of it" {
    const io = testing.io;
    const sector = 512;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const log = try longBatchedLog(&ws, false);

    // A power cut before the batch's sync keeps what it keeps: here all of it
    // but one sector, whole records on both sides of the hole.
    var at = log.from - log.from % sector;
    while (at < log.to) : (at += sector) {
        var each = try Workspace.init("hole");
        defer each.deinit();
        const holed = try each.arena.allocator().dupe(u8, log.bytes);
        const end = @min(at + sector, log.to);
        @memset(holed[@max(at, log.from)..end], 0);
        try each.write(try each.segment(1), holed);

        // Told to drop nothing, a writer names what it met and leaves it.
        try expect.failure(
            if (end == log.to) error.TruncatedRecord else error.CorruptRecord,
            Journal.open(testing.allocator, io, each.path, .{ .on_truncated = .fail }),
        );
        try testing.expectEqualSlices(u8, holed, try each.read(try each.segment(1)));
        {
            const journal = try Journal.open(testing.allocator, io, each.path, .{});
            defer journal.deinit(io);
            try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
            // The zeros of a hole at the end were never written.
            if (end != log.to) try expect.equal(Bytes.fromRaw(log.to - log.from), (try journal.status(io)).dropped_bytes);
            try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(9), created(9, "after"), .{})).seq);
        }
        const reopened = try Journal.open(testing.allocator, io, each.path, .{ .on_truncated = .fail, .verify = .full });
        defer reopened.deinit(io);
        try expect.equal(Records.fromRaw(3), try reopened.verify(io));
    }
}

test "an atomic batch with a hole in it and a record after it is refused, not dropped" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const log = try longBatchedLog(&ws, true);
    // The record after the batch says the batch was there: this is damage.
    const middle = log.from + (log.to - log.from) / 2;
    @memset(log.bytes[middle..][0..512], 0);
    try ws.write(try ws.segment(1), log.bytes);
    for ([_]chronicle.OnTruncated{ .fail, .drop }) |on_truncated| {
        try ws.root.deleteFile(io, try ws.index(1));
        try expect.failure(error.CorruptRecord, Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = on_truncated }));
        try testing.expectEqualSlices(u8, log.bytes, try ws.read(try ws.segment(1)));
        try ws.write(try ws.index(1), "");
    }
}

/// Whether each record of the segment `bytes` says that a record before its
/// commit was not durable: one letter each, `u` for one that does.
fn unsyncedMarks(bytes: []const u8, out: []u8) ![]u8 {
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    _ = lines.next();
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) out[n] = if (std.mem.find(u8, line, ",\"u\":1,\"c\":") != null) 'u' else '.';
    return out[0..n];
}

test "a record says when a record before its commit was not durable yet" {
    const io = testing.io;
    var marks: [32]u8 = undefined;
    const batch = atomicEntries();
    {
        var ws = try Workspace.init("always");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .always });
            defer journal.deinit(io);
            // Synced one by one, and by the batch.
            _ = try journal.append(io, .fromRaw(1), created(1, "n"), .{});
            _ = try journal.append(io, .fromRaw(2), created(2, "n"), .{});
            _ = try journal.appendAll(io, &batch, .{ .commit = .atomic });
            // A group's records after its first, whose sync they share.
            _ = try journal.appendAll(io, &batch, .{});
            // Two records deferred: the second and the batch after them.
            _ = try journal.append(io, .fromRaw(9), created(9, "n"), .{ .durability = .deferred });
            _ = try journal.append(io, .fromRaw(10), created(10, "n"), .{ .durability = .deferred });
            _ = try journal.appendAll(io, &batch, .{ .commit = .atomic });
            _ = try journal.append(io, .fromRaw(14), created(14, "n"), .{});
        }
        try testing.expectEqualStrings("......uu.uuuu.", try unsyncedMarks(try ws.read(try ws.segment(1)), &marks));
    }
    {
        // Synced by a rotation alone.
        var ws = try Workspace.init("segments");
        defer ws.deinit();
        var options = small(3, 1024);
        options.sync = .on_segment;
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        for (1..6) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
        try testing.expectEqualStrings(".uu", try unsyncedMarks(try ws.read(try ws.segment(1)), &marks));
        // The first of a segment comes after the rotation that syncs what is
        // before it.
        try testing.expectEqualStrings(".u", try unsyncedMarks(try ws.read(try ws.segment(4)), &marks));
    }
    {
        // What another process left may be in the file and nowhere else,
        // unless its close says that it was synced. A record that is to be
        // durable waits for a sync of it, and one deferred says so.
        for ([_]bool{ true, false }, [_][]const u8{ ".........", "...u..u.." }) |closed, want| {
            var ws = try Workspace.init("reopened");
            defer ws.deinit();
            for (0..3) |i| {
                if (i != 0 and !closed) try ws.root.deleteFile(io, try ws.index(1));
                const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .always });
                defer journal.deinit(io);
                _ = try journal.append(io, .fromRaw(1), created(1, "n"), .{ .durability = .deferred });
                // The deferred record is synced by this, and says nothing yet.
                try journal.finish(io);
                _ = try journal.append(io, .fromRaw(2), created(2, "n"), .{});
                _ = try journal.append(io, .fromRaw(3), created(3, "n"), .{});
            }
            try testing.expectEqualStrings(want, try unsyncedMarks(try ws.read(try ws.segment(1)), &marks));
        }
        // With no `finish` between, the first durable one still says nothing.
        var ws = try Workspace.init("killed");
        defer ws.deinit();
        for (0..3) |i| {
            if (i != 0) try ws.root.deleteFile(io, try ws.index(1));
            const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .always });
            defer journal.deinit(io);
            for (0..i) |_| _ = try journal.append(io, .fromRaw(1), created(1, "n"), .{ .durability = .deferred });
            _ = try journal.append(io, .fromRaw(2), created(2, "n"), .{});
        }
        try testing.expectEqualStrings(".u.uu.", try unsyncedMarks(try ws.read(try ws.segment(1)), &marks));
    }
}

/// How records 3 to 8 of `unsyncedLog` were written, after two that were
/// synced: under one sync that had not come when the power went.
const Unsynced = enum { group, deferred, on_segment };

fn unsyncedLog(ws: *Workspace, how: Unsynced, followed: bool) !struct { bytes: []u8, from: usize, to: usize } {
    const io = testing.io;
    const long: [200]u8 = @splat('n');
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = if (how == .on_segment) .on_segment else .always });
        defer journal.deinit(io);
        for (1..3) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), &long), .{});
        var batch: [6]Journal.Entry = undefined;
        for (&batch, 3..) |*entry, i| entry.* = .{ .at = .fromRaw(@intCast(i)), .event = created(@intCast(i), &long) };
        switch (how) {
            .group => _ = try journal.appendAll(io, &batch, .{}),
            .deferred => for (batch) |entry| {
                _ = try journal.append(io, entry.at, entry.event, .{ .durability = .deferred });
            },
            .on_segment => for (batch) |entry| {
                _ = try journal.append(io, entry.at, entry.event, .{});
            },
        }
        if (followed) {
            // The first makes everything before it durable; the second says so.
            for (9..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "after"), .{});
        }
    }
    const bytes = try ws.read(try ws.segment(1));
    const from = std.mem.find(u8, bytes, "{\"seq\":3,").?;
    const to = std.mem.find(u8, bytes, "{\"seq\":9,") orelse bytes.len;
    return .{ .bytes = bytes, .from = from, .to = to };
}

test "records under one sync, with any of their sectors missing, open as the prefix before the hole" {
    const io = testing.io;
    const sector = 512;
    for ([_]Unsynced{ .group, .deferred, .on_segment }) |how| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const log = try unsyncedLog(&ws, how, false);
        var at = log.from - log.from % sector;
        while (at < log.to) : (at += sector) for ([_]usize{ 1, 2 }) |sectors| {
            var each = try Workspace.init("hole");
            defer each.deinit();
            const hole = @max(at, log.from);
            const holed = try each.arena.allocator().dupe(u8, log.bytes);
            @memset(holed[hole..@min(at + sectors * sector, log.to)], 0);
            try each.write(try each.segment(1), holed);
            // The records that end before the hole, the header line aside.
            const kept = std.mem.count(u8, log.bytes[0..hole], "\n") - 1;

            // A line that lost its newline is longer than a record may be.
            for ([_]u64{ 300, 1 << 20 }) |max_record_bytes| {
                try each.write(try each.segment(1), holed);
                each.root.deleteFile(io, try each.index(1)) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
                const options: Journal.Options = .{ .max_record_bytes = Bytes.fromRaw(max_record_bytes) };
                {
                    var keep = options;
                    keep.on_truncated = .fail;
                    if (Journal.open(testing.allocator, io, each.path, keep)) |journal| {
                        journal.deinit(io);
                        return error.TestExpectedError;
                    } else |err| try testing.expect(err == error.CorruptRecord or err == error.TruncatedRecord);
                    try testing.expectEqualSlices(u8, holed, try each.read(try each.segment(1)));
                }
                {
                    const journal = try Journal.open(testing.allocator, io, each.path, options);
                    defer journal.deinit(io);
                    try expect.equal(Seq.fromRaw(kept), try journal.lastSeq(io));
                    try testing.expect((try journal.status(io)).dropped_bytes != Bytes.fromRaw(0) or @min(at + sectors * sector, log.to) == log.to);
                    _ = try journal.append(io, .fromRaw(9), created(9, "after"), .{});
                }
                const reopened = try Journal.open(testing.allocator, io, each.path, .{ .on_truncated = .fail, .verify = .full });
                defer reopened.deinit(io);
                try expect.equal(Records.fromRaw(kept + 1), try reopened.verify(io));
            }
        };
    }
}

test "a hole a later record proves was synced is refused, and the file left" {
    const io = testing.io;
    for ([_]Unsynced{ .group, .deferred }) |how| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const log = try unsyncedLog(&ws, how, true);
        const middle = log.from + (log.to - log.from) / 2;
        @memset(log.bytes[middle..][0..512], 0);
        try ws.write(try ws.segment(1), log.bytes);
        try ws.root.deleteFile(io, try ws.index(1));
        try expectRefusedWhole(&ws, &.{1}, 0, error.CorruptRecord);
    }
}

test "a changed record before what a power cut left is refused, and the file left" {
    const io = testing.io;
    // An entry for each record, or the tail of one would read the others.
    const interval = Bytes.fromRaw(16);
    for ([_]enum { hole, batch, fragment }{ .hole, .batch, .fragment }) |left| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .on_segment, .index_interval_bytes = interval });
            defer journal.deinit(io);
            for (1..5) |id| _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "name"), .{});
            if (left == .batch) {
                const entries = atomicEntries();
                _ = try journal.appendAll(io, &entries, .{ .commit = .atomic });
            } else for (5..7) |id| _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "name"), .{});
        }
        try ws.root.deleteFile(io, try ws.index(1));
        var bytes = try ws.read(try ws.segment(1));
        const changed = std.mem.find(u8, bytes, "{\"seq\":1,").?;
        bytes[changed + std.mem.find(u8, bytes[changed..], "name").?] = 'N';
        switch (left) {
            .hole => @memset(bytes[std.mem.find(u8, bytes, "{\"seq\":5,").?..][0..20], 0),
            .batch => bytes = bytes[0..std.mem.find(u8, bytes, "{\"seq\":7,").?],
            .fragment => bytes = bytes[0 .. bytes.len - 10],
        }
        try ws.write(try ws.segment(1), bytes);
        // Whether the tail reaches back to the changed record or not: one of
        // a single record starts two or three past it.
        for ([_]u64{ 1, 1024 }) |tail_records| {
            try expect.failure(error.ChecksumMismatch, Journal.open(testing.allocator, io, ws.path, .{ .tail_records = Records.fromRaw(tail_records), .index_interval_bytes = interval }));
            try testing.expectEqualStrings(bytes, try ws.read(try ws.segment(1)));
        }
    }
}

test "an open refused after it found what a power cut left cuts nothing, and an accepted one cuts it" {
    const io = testing.io;
    for ([_]enum { hole, fragment }{ .hole, .fragment }) |left| for ([_]enum { schema, snapshot, verify }{ .schema, .snapshot, .verify }) |refusal| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            var options = small(4, 1024);
            options.sync = .on_segment;
            options.schema_version = if (refusal == .schema) 2 else 1;
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            for (1..9) |id| _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "name"), .{});
        }
        try ws.root.deleteFile(io, try ws.index(5));
        var bytes = try ws.read(try ws.segment(5));
        switch (left) {
            .hole => @memset(bytes[std.mem.find(u8, bytes, "{\"seq\":7,").?..][0..20], 0),
            .fragment => bytes = bytes[0 .. bytes.len - 10],
        }
        try ws.write(try ws.segment(5), bytes);

        const older = try ws.read(try ws.segment(1));
        var options: Journal.Options = .{ .tail_records = Records.fromRaw(1) };
        switch (refusal) {
            .schema => {
                try expect.failure(error.NewerSchema, Journal.open(testing.allocator, io, ws.path, options));
                options.schema_version = 2;
            },
            .snapshot => {
                const snapshot = try std.mem.concat(testing.allocator, u8, &.{ ws.name, "/snapshot" });
                defer testing.allocator.free(snapshot);
                try ws.write(snapshot, "not a snapshot");
                if (Journal.open(testing.allocator, io, ws.path, options)) |opened| {
                    opened.deinit(io);
                    return error.TestExpectedError;
                } else |_| {}
                try testing.expectEqualStrings(bytes, try ws.read(try ws.segment(5)));
                try ws.root.deleteFile(io, snapshot);
            },
            .verify => {
                const changed = try testing.allocator.dupe(u8, older);
                defer testing.allocator.free(changed);
                changed[std.mem.find(u8, changed, "name").?] = 'N';
                try ws.write(try ws.segment(1), changed);
                options.verify = .full;
                try expect.failure(error.ChecksumMismatch, Journal.open(testing.allocator, io, ws.path, options));
                try ws.write(try ws.segment(1), older);
            },
        }
        try testing.expectEqualStrings(bytes, try ws.read(try ws.segment(5)));

        const kept: u64 = if (left == .hole) 6 else 7;
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            try expect.equal(Seq.fromRaw(kept), try journal.lastSeq(io));
            try testing.expect((try journal.status(io)).dropped_bytes != Bytes.fromRaw(0));
            const cut = try ws.read(try ws.segment(5));
            const next = if (left == .hole) std.mem.findScalar(u8, bytes, 0).? else std.mem.findScalarLast(u8, bytes, '\n').? + 1;
            try testing.expectEqualStrings(bytes[0..next], cut);
            _ = try journal.append(io, .fromRaw(9), created(9, "after"), .{});
        }
        options.on_truncated = .fail;
        const again = try Journal.open(testing.allocator, io, ws.path, options);
        defer again.deinit(io);
        try expect.equal(Records.fromRaw(kept + 1), try again.verify(io));
    };
}

test "one changed record at the end is dropped, and two are refused" {
    const io = testing.io;
    for ([_][]const []const u8{ &.{"five"}, &.{ "four", "five" } }) |changed| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const log = try batchedLog(&ws, .group);
        for (changed) |name| log.bytes[std.mem.find(u8, log.bytes, name).?] = 'F';
        try ws.write(try ws.segment(1), log.bytes);
        try ws.root.deleteFile(io, try ws.index(1));
        if (changed.len == 2) {
            try expectRefusedWhole(&ws, &.{1}, 0, error.ChecksumMismatch);
            continue;
        }
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(4), try journal.lastSeq(io));
    }
}

test "a record changed inside the batch the log ends with is refused, not dropped with the batch" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const log = try batchedLog(&ws, .atomic);
    // The batch is all there. No power cut changes a letter.
    log.bytes[std.mem.find(u8, log.bytes, "four").?] = 'F';
    try ws.write(try ws.segment(1), log.bytes);
    try ws.root.deleteFile(io, try ws.index(1));
    for ([_]chronicle.OnTruncated{ .fail, .drop }) |on_truncated| {
        try expect.failure(error.ChecksumMismatch, Journal.open(testing.allocator, io, ws.path, .{ .on_truncated = on_truncated, .verify = .full }));
        try testing.expectEqualSlices(u8, log.bytes, try ws.read(try ws.segment(1)));
    }
}

test "an atomic batch that ends in a line not whole goes with that line" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const log = try batchedLog(&ws, .atomic);
    // Record 4 reads as a record and is not the one written, and record 5 is
    // not there at all.
    const cut = std.mem.find(u8, log.bytes, "{\"seq\":5,").?;
    log.bytes[std.mem.find(u8, log.bytes, "four").?] = 'F';
    try ws.write(try ws.segment(1), log.bytes[0..cut]);
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
    try expect.equal(Bytes.fromRaw(cut - log.from), (try journal.status(io)).dropped_bytes);
    try expect.equal(Seq.fromRaw(3), (try journal.append(io, .fromRaw(9), created(9, "after"), .{})).seq);
    try expect.equal(Records.fromRaw(3), try journal.verify(io));
}

test "a group batch cut inside keeps the prefix that reached the file" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const log = try batchedLog(&ws, .group);
    const fourth = std.mem.find(u8, log.bytes, "{\"seq\":5,").?;
    try ws.write(try ws.segment(1), log.bytes[0 .. fourth + 3]);
    try ws.root.deleteFile(testing.io, try ws.index(1));
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(4), try journal.lastSeq(io));
}

test "a reader beside the writer reads a batch once its last record is there" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const log = try batchedLog(&ws, .atomic);
    const last = std.mem.find(u8, log.bytes, "{\"seq\":5,").?;

    var each = try Workspace.init("live");
    defer each.deinit();
    try each.write(try each.segment(1), log.bytes[0..last]);
    const reader = try Journal.open(testing.allocator, io, each.path, .{ .access = .read });
    defer reader.deinit(io);
    const walk = try reader.replay(io, Seq.fromRaw(0));
    defer walk.deinit(io);
    try expect.equal(Seq.fromRaw(1), (try walk.next(io)).?.seq);
    try expect.equal(Seq.fromRaw(2), (try walk.next(io)).?.seq);
    // Records 3 and 4 are in the file, and their batch is not finished.
    try expect.equal(@as(?Journal.Record, null), try walk.next(io));
    try expect.equal(@as(?Journal.Record, null), try walk.next(io));

    // The writer finishes the batch; the same walk goes on through it.
    try each.write(try each.segment(1), log.bytes);
    for ([_]u64{ 3, 4, 5 }) |seq| try expect.equal(Seq.fromRaw(seq), (try walk.next(io)).?.seq);
    try expect.equal(@as(?Journal.Record, null), try walk.next(io));
}

test "a truncation inside an atomic batch is refused with every record and the snapshot kept, and one at either end of it is made" {
    const io = testing.io;
    for ([_]chronicle.OnTruncated{ .drop, .fail }) |on_truncated| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const options: Journal.Options = .{ .on_truncated = on_truncated };
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            for (1..3) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
            const batch = atomicEntries();
            _ = try journal.appendAll(io, &batch, .{ .commit = .atomic });
            try journal.snapshot(io, "state through five");
            _ = try journal.append(io, .fromRaw(6), created(6, "after"), .{});

            const was = try ws.read(try ws.segment(1));
            for ([_]u64{ 3, 4 }) |inside| {
                try expect.failure(error.SeqInsideBatch, journal.truncateAfter(io, Seq.fromRaw(inside)));
                try testing.expectEqualStrings(was, try ws.read(try ws.segment(1)));
                try testing.expect(ws.exists(try ws.sub(chronicle.snapshot_name)));
                try testing.expect(!(try journal.status(io)).persistence_failed);
                try expect.equal(Seq.fromRaw(6), try journal.lastSeq(io));
            }
            // After the batch's last record, and the journal goes on.
            try journal.truncateAfter(io, Seq.fromRaw(5));
            try expect.equal(Seq.fromRaw(5), try journal.lastSeq(io));
            try testing.expect(ws.exists(try ws.sub(chronicle.snapshot_name)));
            try expect.equal(Seq.fromRaw(6), (try journal.append(io, .fromRaw(6), created(6, "again"), .{})).seq);
        }
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        try expect.equal(Records.fromRaw(6), try journal.verify(io));
        // Before its first.
        try journal.truncateAfter(io, Seq.fromRaw(2));
        try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
        try expect.equal(Records.fromRaw(2), try journal.verify(io));
        try testing.expect(!ws.exists(try ws.sub(chronicle.snapshot_name)));
    }
}

test "a truncation inside what a compaction kept of an atomic batch is refused, and one before all of it is made" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    for (1..3) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    const batch = atomicEntries();
    _ = try journal.appendAll(io, &batch, .{ .commit = .atomic });
    try journal.compact(io, Seq.fromRaw(3));
    try expect.failure(error.SeqInsideBatch, journal.truncateAfter(io, Seq.fromRaw(4)));
    try expect.equal(Seq.fromRaw(5), try journal.lastSeq(io));
    try journal.truncateAfter(io, Seq.fromRaw(3));
    try expect.equal(Seq.fromRaw(3), try journal.lastSeq(io));
    try expect.equal(Records.fromRaw(0), try journal.verify(io));
    try expect.equal(Seq.fromRaw(4), (try journal.append(io, .fromRaw(4), created(4, "after"), .{})).seq);
}

test "a truncation refused as below the oldest record keeps the snapshot" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, small(3, 1024));
    defer journal.deinit(io);
    for (1..10) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
    try journal.snapshot(io, "state through nine");
    _ = try journal.dropSegmentsBefore(io, Seq.fromRaw(6));
    try expect.failure(error.SeqTooOld, journal.truncateAfter(io, Seq.fromRaw(1)));
    const snapshot = (try journal.loadSnapshot(testing.allocator, io)) orelse return error.TestExpectedSnapshot;
    defer snapshot.deinit();
    try expect.equal(Seq.fromRaw(9), snapshot.seq);
}

test "a truncation that cannot read the snapshot changes nothing, and is made once a snapshot replaces it" {
    const io = testing.io;
    const Unread = struct { document: ?[]const u8, says: Journal.TruncateError };
    for ([_]Unread{
        // The snapshot of record 9 itself, past the limit it is read with.
        .{ .document = null, .says = error.SnapshotTooLarge },
        .{ .document = "not a snapshot", .says = error.CorruptSnapshot },
        .{ .document = "{\"fmt\":2,\"seq\":9}", .says = error.UnsupportedFormat },
    }) |unread| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        var options = small(3, 1024);
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            for (1..10) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i), "n"), .{});
            try journal.snapshot(io, "the state through record nine, longer than the limit");
        }
        if (unread.document) |document| try ws.write(try ws.sub(chronicle.snapshot_name), document);

        options.max_snapshot_bytes = .fromRaw(48);
        options.check_snapshot = false;
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        try expect.failure(unread.says, journal.truncateAfter(io, Seq.fromRaw(5)));
        try expectHolds(io, journal, 1, 9);
        try testing.expect(!(try journal.status(io)).persistence_failed);

        try journal.snapshot(io, "nine");
        try journal.truncateAfter(io, Seq.fromRaw(5));
        try expectHolds(io, journal, 1, 5);
        for (6..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), created(@intCast(i + 100), "n"), .{});
        try testing.expect((try journal.loadSnapshot(testing.allocator, io)) == null);
    }
}

test "an atomic batch stays in one segment past the segment's limits" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 4));
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), created(1, "one"), .{});
    _ = try journal.append(io, .fromRaw(2), created(2, "two"), .{});
    var batch: [5]Journal.Entry = undefined;
    for (&batch, 0..) |*entry, i| entry.* = .{ .at = .fromRaw(@intCast(i + 3)), .event = created(@intCast(i + 3), "batched") };
    try expect.equal(Seq.fromRaw(7), (try journal.appendAll(io, &batch, .{ .commit = .atomic })).seq);
    // The full segment was left for the batch's first record, and the batch
    // kept to the one it began, five records in a segment of two.
    try expect.equal(@as(usize, 2), try journal.segmentCount(io));
    try testing.expect(ws.exists(try ws.segment(3)));
    try expect.equal(Seq.fromRaw(8), (try journal.append(io, .fromRaw(8), created(8, "next"), .{})).seq);
    try expect.equal(@as(usize, 3), try journal.segmentCount(io));
    try testing.expect(ws.exists(try ws.segment(8)));
    try expect.equal(Records.fromRaw(8), try journal.verify(io));
}

test "a batch that does not run from its first record to its last is refused by a walk" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    var written: Handwritten = try .init(1, 7);
    defer written.deinit();
    try written.record(1, 1, 1, "{\"removed\":{\"id\":1}}");
    var covered: [128]u8 = undefined;
    // Record 2 names a batch of 2 to 3, and record 3 names none.
    try written.checked(try std.mem.print(&covered, "{{\"seq\":2,\"at\":1,\"v\":1,\"p\":{d},\"bf\":2,\"bl\":3,\"ev\":{{\"removed\":{{\"id\":2}}}}", .{written.link}));
    try written.record(3, 1, 1, "{\"removed\":{\"id\":3}}");
    try ws.write(try ws.segment(1), written.written());
    // The tail an open reads back is walked like any other stretch of the
    // log, by a writer and by a reader.
    try expect.failure(error.BrokenBatch, Journal.open(testing.allocator, io, ws.path, .{}));
    try expect.failure(error.BrokenBatch, Journal.open(testing.allocator, io, ws.path, .{ .access = .read }));
}

test "a backup taken beside an unfinished batch ends before it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const log = try batchedLog(&ws, .atomic);
    const last = std.mem.find(u8, log.bytes, "{\"seq\":5,").?;
    var each = try Workspace.init("live");
    defer each.deinit();
    try each.write(try each.segment(1), log.bytes[0 .. last + 7]);
    const reader = try Journal.open(testing.allocator, io, each.path, .{ .access = .read });
    defer reader.deinit(io);
    const dest = try each.beside("copy");
    try expect.equal(Seq.fromRaw(2), try reader.backup(io, dest));
    // What was copied is whole: it opens with nothing to drop.
    const copy = try Journal.open(testing.allocator, io, dest, .{ .on_truncated = .fail });
    defer copy.deinit(io);
    try expect.equal(Seq.fromRaw(2), try copy.lastSeq(io));
}

test "a compaction that keeps part of a batch keeps a log that reads" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    _ = try batchedLog(&ws, .atomic);
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        try journal.compact(io, Seq.fromRaw(3));
        try expect.equal(Records.fromRaw(2), try journal.verify(io));
        try expect.equal(Seq.fromRaw(6), (try journal.append(io, .fromRaw(6), created(6, "after"), .{})).seq);
    }
    const reopened = try Journal.open(testing.allocator, io, ws.path, .{});
    defer reopened.deinit(io);
    try expect.equal(Records.fromRaw(3), try reopened.verify(io));
    try expect.equal(Seq.fromRaw(4), try reopened.oldestSeq(io));
}

test "the index of a segment a compaction began inside a batch is taken" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    _ = try batchedLog(&ws, .atomic);
    const options: Journal.Options = .{ .sync = .on_segment };
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        try journal.compact(io, Seq.fromRaw(3));
    }
    // Records 4 and 5 of a batch that began at 3.
    try expect.equal(@as(u64, 4), std.mem.readInt(u64, (try ws.read(try ws.index(4)))[56..64], .little));
    try expect.equal(@as(u64, 0), try openScans(&ws, options));
}

/// What an open under `.always` takes for durable.
fn durableAt(io: Io, ws: *Workspace) !Seq {
    var options = small(2, 1024);
    options.sync = .always;
    const journal = try Journal.open(testing.allocator, io, ws.path, options);
    defer journal.deinit(io);
    return quiescent(journal).log.durable;
}

/// `durableAt` with the indexes the journal was closed with, which may say
/// that all of it was synced, and with none, from the records alone.
fn expectDurable(ws: *Workspace, bases: []const u64, closed: u64, records: u64) !void {
    const io = testing.io;
    try expect.equal(Seq.fromRaw(closed), try durableAt(io, ws));
    for (bases) |base| try ws.root.deleteFile(io, try ws.index(base));
    try expect.equal(Seq.fromRaw(records), try durableAt(io, ws));
}

test "an open takes for durable what is before the newest commit without u, wherever it is" {
    const io = testing.io;
    {
        // The newest segment has one past its first record.
        var ws = try Workspace.init("always");
        defer ws.deinit();
        {
            var options = small(2, 1024);
            options.sync = .always;
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            for (1..5) |seq| _ = try journal.append(io, .fromRaw(@intCast(seq)), created(@intCast(seq), "n"), .{});
        }
        try expectDurable(&ws, &.{ 1, 3 }, 4, 3);
    }
    {
        // An atomic batch proves what is before its first record.
        var ws = try Workspace.init("atomic");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, .{});
            defer journal.deinit(io);
            _ = try journal.append(io, .fromRaw(1), created(1, "n"), .{});
            const entries = [_]Journal.Entry{ .{ .at = .fromRaw(2), .event = created(2, "n") }, .{ .at = .fromRaw(3), .event = created(3, "n") }, .{ .at = .fromRaw(4), .event = created(4, "n") } };
            _ = try journal.appendAll(io, &entries, .{ .commit = .atomic });
        }
        try expectDurable(&ws, &.{1}, 4, 1);
    }
    {
        // Three segments under `.never`: there is none.
        var ws = try Workspace.init("never");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
            defer journal.deinit(io);
            for (1..6) |seq| _ = try journal.append(io, .fromRaw(@intCast(seq)), created(@intCast(seq), "n"), .{});
        }
        try expectDurable(&ws, &.{ 1, 3, 5 }, 0, 0);
    }
    {
        // Synced for a cursor half-way, in a segment that has been left since.
        var ws = try Workspace.init("cursor");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
            defer journal.deinit(io);
            for (1..4) |seq| _ = try journal.append(io, .fromRaw(@intCast(seq)), created(@intCast(seq), "n"), .{});
            const reader = try journal.tailer(io, "reports");
            defer reader.deinit();
            try reader.commit(io, .fromRaw(3));
            for (4..8) |seq| _ = try journal.append(io, .fromRaw(@intCast(seq)), created(@intCast(seq), "n"), .{});
        }
        try expectDurable(&ws, &.{ 1, 3, 5, 7 }, 3, 3);
    }
}

test "a stub proves nothing of what is before it" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const person = try chronicle.Stream.of("person");
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
        defer journal.deinit(io);
        for (1..6) |seq| _ = try journal.append(io, .fromRaw(@intCast(seq)), created(@intCast(seq), "n"), .{ .stream = .{ .id = person } });
        try journal.truncateStreamBefore(io, person, .fromRaw(5));
        try journal.compact(io, Seq.fromRaw(0));
    }
    try testing.expect(std.mem.find(u8, try ws.read(try ws.segment(3)), "\"sc\":") != null);
    try expectDurable(&ws, &.{ 1, 3, 5 }, 0, 0);
}

test "an index of other records as many and as long is not believed" {
    const io = testing.io;
    for ([_]u64{ 2, 3 }) |records| {
        // Two records under `.always`: the second is a proof there, and here
        // carries `u`.
        var other = try Workspace.init("other");
        defer other.deinit();
        {
            var options = small(2, 1024);
            options.sync = .always;
            const journal = try Journal.open(testing.allocator, io, other.path, options);
            defer journal.deinit(io);
            _ = try journal.append(io, .fromRaw(1), created(1, "n"), .{});
            _ = try journal.append(io, .fromRaw(2), created(2, "n"), .{});
        }
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, small(2, 1024));
            defer journal.deinit(io);
            for (1..records + 1) |seq| _ = try journal.append(io, .fromRaw(@intCast(seq)), created(@intCast(seq), "n"), .{});
        }
        // Made as long as this segment, which `u` and the digits of the
        // checksums set apart.
        const index = try testing.allocator.dupe(u8, try other.read(try other.index(1)));
        defer testing.allocator.free(index);
        std.mem.writeInt(u64, index[8..16], (try ws.read(try ws.segment(1))).len, .little);
        sealIndexBytes(index);
        try expect.equal(@as(u64, 2), std.mem.readInt(u64, index[56..64], .little));
        try ws.write(try ws.index(1), index);

        try expect.equal(Seq.fromRaw(0), try durableAt(io, &ws));
        try expect.equal(@as(u64, 0), std.mem.readInt(u64, (try ws.read(try ws.index(1)))[56..64], .little));
    }
}

/// One record appended in an open of its own under `.always`: how many syncs
/// it took, and how many of them were of the directory.
fn appendAlone(hooked: *Seam, ws: *Workspace, id: u32) ![2]u32 {
    const io = hooked.io();
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    const before = [2]u32{ hooked.syncs(), hooked.count(.sync_dir) };
    _ = try journal.append(io, .fromRaw(id), created(id, "n"), .{});
    return .{ hooked.syncs() - before[0], hooked.count(.sync_dir) - before[1] };
}

test "one append in each open costs one sync, and one more where nothing says that what is before it was synced" {
    const Before = enum { nothing, never, header };
    for ([_]Before{ .nothing, .never, .header }) |before| for ([_]bool{ true, false }) |closed| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        const hooked = try Seam.create(testing.allocator, testing.io, .{});
        defer hooked.destroy();
        const io = hooked.io();
        if (before != .nothing) {
            const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = if (before == .never) .never else .always });
            defer journal.deinit(io);
            for (1..3) |id| _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "n"), .{});
            if (before == .header) try journal.compact(io, Seq.fromRaw(2));
        }
        const base: u64 = if (before == .header) 3 else 1;
        for (3..8) |id| {
            // What a process that was killed leaves: no index that says what
            // is in the segment.
            const first = id == 3;
            if (!closed and !(first and before == .nothing)) try ws.root.deleteFile(io, try ws.index(base));
            const new = first and before == .nothing;
            const told = new or (closed and !(first and before == .never));
            // The name too, where no record in the segment says it is durable.
            const named = told or !(first and before != .nothing);
            const cost = try appendAlone(hooked, &ws, @intCast(id));
            try expect.equal(@as(u32, 1) + @intFromBool(!told) + @intFromBool(!named), cost[0]);
            try expect.equal(@as(u32, @intFromBool(!named)), cost[1]);
        }
        // Each open's record proves what the one before it left.
        var marks: [8]u8 = undefined;
        const written = try unsyncedMarks(try ws.read(try ws.segment(base)), &marks);
        try testing.expectEqualStrings(".....", written[written.len - 5 ..]);
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        _ = try journal.verify(io);
    };
}

test "damage to a record a process that has ended had synced is refused, one append in each open" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    // Each process killed once its append had returned.
    for (1..7) |id| {
        if (id != 1) try ws.root.deleteFile(io, try ws.index(1));
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "name"), .{});
    }
    try ws.root.deleteFile(io, try ws.index(1));
    const bytes = try ws.read(try ws.segment(1));
    const at = std.mem.find(u8, bytes, "{\"seq\":3,").?;
    @memset(bytes[at..][0..40], 0);
    try ws.write(try ws.segment(1), bytes);
    try expectRefusedWhole(&ws, &.{1}, 0, error.CorruptRecord);
}

test "a hole in a segment closed under .never is found by the next open, wherever it is" {
    const io = testing.io;
    const count = 400;
    for ([_]enum { middle, last }{ .middle, .last }) |where| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        {
            const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
            defer journal.deinit(io);
            for (1..count + 1) |id| _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "name"), .{});
        }
        // The power goes: the file keeps its length and its index, and not
        // one of its sectors.
        const bytes = try ws.read(try ws.segment(1));
        const at = if (where == .middle) bytes.len / 2 else bytes.len - 512;
        @memset(bytes[at..][0..512], 0);
        try ws.write(try ws.segment(1), bytes);
        const kept = std.mem.count(u8, bytes[0..at], "\n") - 1;

        const options: Journal.Options = .{ .tail_records = Records.fromRaw(8) };
        for (1..3) |added| {
            const journal = try Journal.open(testing.allocator, io, ws.path, options);
            defer journal.deinit(io);
            try expect.equal(Seq.fromRaw(kept + added - 1), try journal.lastSeq(io));
            try expect.equal(added == 1, (try journal.status(io)).dropped_bytes != Bytes.fromRaw(0));
            _ = try journal.append(io, .fromRaw(1), created(1, "after"), .{});
        }
        // As a kill leaves it: there is no hole before the proof.
        try ws.root.deleteFile(io, try ws.index(1));
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        try expect.equal(Records.fromRaw(kept + 2), try journal.verify(io));
    }
}

test "a last record that was synced and does not read back is refused, never dropped" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        for (1..4) |id| _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "name"), .{});
    }
    const bytes = try ws.read(try ws.segment(1));
    bytes[std.mem.findLast(u8, bytes, "name").?] = 'N';
    try ws.write(try ws.segment(1), bytes);
    // Refused, it is refused again: the index that says it was synced stays.
    for (0..2) |_| {
        try expect.failure(error.ChecksumMismatch, Journal.open(testing.allocator, io, ws.path, .{}));
        try testing.expectEqualStrings(bytes, try ws.read(try ws.segment(1)));
    }
}

test "a last record that was synced is not dropped by an open with another index interval" {
    const io = testing.io;
    const other: Journal.Options = .{ .index_interval_bytes = Bytes.fromRaw(64) };
    var ws = try Workspace.init("log");
    defer ws.deinit();
    for ([_]Journal.Options{ .{}, other }) |options| {
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        // Whole, it is known to be durable though its index is built again.
        try expect.equal(try journal.lastSeq(io), quiescent(journal).log.durable);
        const next = (try journal.lastSeq(io)).raw() + 1;
        for (next..next + 3) |id| _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "name"), .{});
    }
    const bytes = try ws.read(try ws.segment(1));
    bytes[std.mem.findLast(u8, bytes, "name").?] = 'N';
    try ws.write(try ws.segment(1), bytes);
    // The index was written with the interval of `other`, and says so still.
    for (0..2) |_| {
        try expect.failure(error.ChecksumMismatch, Journal.open(testing.allocator, io, ws.path, .{}));
        try testing.expectEqualStrings(bytes, try ws.read(try ws.segment(1)));
    }
    // With no index the scan decides, and the record is the price of it.
    try ws.root.deleteFile(io, try ws.index(1));
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(5), try journal.lastSeq(io));
}

test "a hole in what was synced is not cut by an open with another index interval" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        // No record says that the ones before it were synced: the index alone does.
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .on_segment, .index_interval_bytes = Bytes.fromRaw(64) });
        defer journal.deinit(io);
        for (1..7) |id| _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "name"), .{});
    }
    try testing.expect(try sealedSynced(&ws, 1));
    const bytes = try ws.read(try ws.segment(1));
    @memset(bytes[std.mem.find(u8, bytes, "{\"seq\":3,").?..][0..20], 0);
    try ws.write(try ws.segment(1), bytes);
    // The last record is whole, and is the one the index names.
    for (0..2) |_| {
        try expect.failure(error.CorruptRecord, Journal.open(testing.allocator, io, ws.path, .{}));
        try testing.expectEqualStrings(bytes, try ws.read(try ws.segment(1)));
    }
    // With no index the scan decides, and it is what a power cut can leave.
    try ws.root.deleteFile(io, try ws.index(1));
    const journal = try Journal.open(testing.allocator, io, ws.path, .{});
    defer journal.deinit(io);
    try expect.equal(Seq.fromRaw(2), try journal.lastSeq(io));
}

test "an index does not say that a segment whose first line no sync covered was synced" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{ .sync = .never });
        defer journal.deinit(io);
        const reader = try journal.tailer(io, "reports");
        defer reader.deinit();
        try reader.commit(io, .fromRaw(0));
        // The directory's sync, and the segment's name with it.
        try reader.forget(io);
        try testing.expect(!quiescent(journal).log.name_unsynced);
    }
    try testing.expect(!try sealedSynced(&ws, 1));
}

test "no record follows a first line that may not be durable, a deferred one either" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    {
        const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, .{});
        defer journal.deinit(hooked.io());
    }
    // As a process killed before the line's sync leaves it.
    try ws.root.deleteFile(io, try ws.index(1));
    const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, .{});
    defer journal.deinit(hooked.io());
    var before = hooked.syncs();
    _ = try journal.append(hooked.io(), .fromRaw(1), created(1, "n"), .{ .durability = .deferred });
    try testing.expect(hooked.syncs() > before);
    before = hooked.syncs();
    _ = try journal.append(hooked.io(), .fromRaw(2), created(2, "n"), .{ .durability = .deferred });
    try expect.equal(before, hooked.syncs());
    var marks: [4]u8 = undefined;
    try testing.expectEqualStrings(".u", try unsyncedMarks(try ws.read(try ws.segment(1)), &marks));
}

test "an index that says more than its segment holds is gone from the disk before there is another" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, ws.path, .{});
        defer journal.deinit(io);
        for (1..4) |id| _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "n"), .{});
    }
    // As a process killed when it had begun a segment of the same name.
    const bytes = try ws.read(try ws.segment(1));
    try ws.write(try ws.segment(1), bytes[0 .. std.mem.findScalar(u8, bytes, '\n').? + 1]);

    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    const failed = [_]seam.Plan.Entry{seam.fail(.sync_dir, 1, seam.io_error)};
    // Stopped at the sync, an open has made no other, and the next one, which
    // finds none, cannot know that the old one's going is durable.
    for (0..2) |_| {
        hooked.setPlan(&failed);
        try expect.failure(error.InputOutput, Journal.open(testing.allocator, hooked.io(), ws.path, .{}));
        try testing.expect(!ws.exists(try ws.index(1)));
    }
    hooked.setPlan(&.{});
    {
        const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, .{});
        defer journal.deinit(hooked.io());
        try expect.equal(Seq.fromRaw(1), (try journal.append(hooked.io(), .fromRaw(1), created(1, "n"), .{})).seq);
    }
    // One that a process killed as it appended leaves costs no sync of its
    // own: only the stream index does that the close before that process left,
    // which goes durably, and the open after finds none.
    for ([_]u64{ 1, 0 }) |syncs| {
        try ws.write(try ws.index(1), "");
        const before = hooked.count(.sync_dir);
        const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, .{});
        defer journal.deinit(hooked.io());
        try expect.equal(before + syncs, hooked.count(.sync_dir));
    }
}

/// Whether the index of the segment `base` says the segment was synced.
fn sealedSynced(ws: *Workspace, base: u64) !bool {
    return std.mem.readInt(u32, (try ws.read(try ws.index(base)))[52..56], .little) & 2 != 0;
}

test "an index says its segment was synced after a sync that came back clean, and only then" {
    const io = testing.io;
    const failed = [_]seam.Plan.Entry{ seam.fail(.sync_full, 1, seam.io_error), seam.fail(.sync_data, 1, seam.io_error), seam.fail(.sync_plain, 1, seam.io_error) };
    for ([_]enum { closed, finished, never, later, cursor, lost }{ .closed, .finished, .never, .later, .cursor, .lost }) |how| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        // The segment, its name and its first record synced; the next is not.
        if (how == .later) {
            const earlier = try Journal.open(testing.allocator, io, ws.path, .{});
            defer earlier.deinit(io);
            _ = try earlier.append(io, .fromRaw(0), created(0, "n"), .{});
        }
        const hooked = try Seam.create(testing.allocator, io, .{});
        defer hooked.destroy();
        const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, .{ .sync = switch (how) {
            .closed, .finished => .on_segment,
            .never, .later, .cursor => .never,
            .lost => .always,
        } });
        {
            defer journal.deinit(hooked.io());
            _ = try journal.append(hooked.io(), .fromRaw(1), created(1, "n"), .{ .durability = .deferred });
            switch (how) {
                .closed, .never, .later => {},
                .finished => {
                    try journal.finish(hooked.io());
                    try testing.expect(try sealedSynced(&ws, 1));
                },
                .cursor => {
                    const reader = try journal.tailer(hooked.io(), "reports");
                    defer reader.deinit();
                    try reader.commit(hooked.io(), .fromRaw(1));
                },
                // Closed with no `reconcile`: the close's own sync says nothing.
                .lost => {
                    hooked.setPlan(&failed);
                    try expect.failure(error.InputOutput, journal.finish(hooked.io()));
                    hooked.setPlan(&.{});
                },
            }
        }
        const synced = how != .never and how != .later and how != .lost;
        try expect.equal(synced, try sealedSynced(&ws, 1));
        // An open that appends nothing takes nothing back.
        const before = try ws.read(try ws.index(1));
        const again = try Journal.open(testing.allocator, io, ws.path, .{});
        defer again.deinit(io);
        if (synced) try testing.expectEqualSlices(u8, before, try ws.read(try ws.index(1)));
    }
}

test "the first record of a segment says whether the segment's name is durable" {
    const io = testing.io;
    var marks: [8]u8 = undefined;
    for ([_]chronicle.Sync{ .never, .always }, [_][]const u8{ "u", "." }) |sync, first| {
        var ws = try Workspace.init("log");
        defer ws.deinit();
        var options = small(2, 1024);
        options.sync = sync;
        const journal = try Journal.open(testing.allocator, io, ws.path, options);
        defer journal.deinit(io);
        for (1..3) |id| _ = try journal.append(io, .fromRaw(@intCast(id)), created(@intCast(id), "n"), .{});
        const reader = try journal.tailer(io, "reports");
        defer reader.deinit();
        // Every record is durable, and the name of the segment they are in.
        try reader.commit(io, .fromRaw(2));
        _ = try journal.append(io, .fromRaw(3), created(3, "n"), .{});
        try testing.expectEqualStrings(first, try unsyncedMarks(try ws.read(try ws.segment(3)), &marks));
    }
}

test "a new journal's directory is synced into the one it is in, under .never too" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    const path, const names = try relativePath(&ws);
    const journal = try Journal.open(testing.allocator, hooked.io(), path, .{ .sync = .never });
    journal.deinit(hooked.io());
    // Each name of its path, and the first segment's in it.
    try expect.equal(names + 1, hooked.count(.sync_dir));
    const before = hooked.count(.sync_dir);
    const again = try Journal.open(testing.allocator, hooked.io(), path, .{ .sync = .never });
    again.deinit(hooked.io());
    try expect.equal(before, hooked.count(.sync_dir));
}

/// The journal's path from the current directory, so every directory on it is
/// this test's to sync, and how many names it has.
fn relativePath(ws: *Workspace) !struct { []const u8, u32 } {
    const path = try std.Io.Dir.path.join(ws.arena.allocator(), &.{ ws.root_path, ws.name });
    var names: u32 = 0;
    var each = std.Io.Dir.path.componentIterator(path);
    while (each.next()) |_| names += 1;
    return .{ path, names };
}

test "a directory a writer made and died before syncing is made durable by the next one" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const path, const names = try relativePath(&ws);
    try ws.root.createDirPath(io, "log");
    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    const journal = try Journal.open(testing.allocator, hooked.io(), path, .{});
    defer journal.deinit(hooked.io());
    // Each name of its path, then the first segment's as it is made and again
    // with its header.
    try expect.equal(names + 2, hooked.count(.sync_dir));

    // A sync that fails makes no lock file, so the open after it syncs again.
    try ws.root.createDirPath(io, "other");
    const other = try std.Io.Dir.path.join(ws.arena.allocator(), &.{ ws.root_path, "other" });
    const failed = [_]seam.Plan.Entry{seam.fail(.sync_dir, 1, seam.io_error)};
    const failing = try Seam.create(testing.allocator, io, .{ .plan = &failed });
    defer failing.destroy();
    try expect.failure(error.InputOutput, Journal.open(testing.allocator, failing.io(), other, .{}));
    try testing.expect(!ws.exists("other/lock"));
}

test "a copy makes the name of its destination durable, one that was there too" {
    const io = testing.io;
    var ws = try Workspace.init("log");
    defer ws.deinit();
    const hooked = try Seam.create(testing.allocator, io, .{});
    defer hooked.destroy();
    const journal = try Journal.open(testing.allocator, hooked.io(), ws.path, .{});
    defer journal.deinit(hooked.io());
    _ = try journal.append(hooked.io(), .fromRaw(1), created(1, "n"), .{});
    const copy = try std.Io.Dir.path.join(ws.arena.allocator(), &.{ ws.root_path, "copy" });
    var counts: [2]u32 = undefined;
    for (&counts) |*count| {
        const before = hooked.count(.sync_dir);
        try expect.equal(Seq.fromRaw(1), try journal.backup(hooked.io(), copy));
        count.* = hooked.count(.sync_dir) - before;
    }
    try expect.equal(counts[0], counts[1]);
}
