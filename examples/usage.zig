//! The whole cycle on a journal in a temporary directory: append events, fold
//! them into state through a sink, write a snapshot, drop what it covers, and
//! reopen from the snapshot plus the records after it.
//!
//! `zig build examples` builds AND runs this; `zig build docs -- usage` extracts
//! the region between the usage markers into README.md, so the snippet a
//! reader copies is code CI executes.

const std = @import("std");
const chronicle = @import("chronicle");

/// One arm per thing that can happen. Anything `std.json` can write and read
/// back works; a tagged union gives each record a name on disk.
const Event = union(enum) {
    account_opened: struct { id: u32, owner: []const u8 },
    deposited: struct { id: u32, cents: i64 },
    withdrawn: struct { id: u32, cents: i64 },
};

const Ledger = chronicle.Journal(Event);

/// What the log adds up to, and what a snapshot of it holds: apart from the
/// sink, whose addresses mean nothing in another process.
const Totals = struct {
    accounts: u32 = 0,
    cents: i64 = 0,
};

/// The fold. It is built the same way from the disk and from live appends,
/// because the journal calls the sink for both.
const Balances = struct {
    totals: Totals = .{},
    sink: Ledger.Sink = .{ .applyFn = apply },

    fn apply(sink: *Ledger.Sink, _: std.Io, record: Ledger.Record) Ledger.SinkError!void {
        const self: *Balances = @fieldParentPtr("sink", sink);
        switch (record.event) {
            .account_opened => self.totals.accounts += 1,
            .deposited => |e| self.totals.cents += e.cents,
            .withdrawn => |e| self.totals.cents -= e.cents,
        }
    }
};

/// What a program that keeps its journal short calls now and then.
fn trim(ledger: *Ledger, io: std.Io, a_month_ago: chronicle.Time) !u64 {
    // --- README:retention ---
    // A month or a gigabyte, whichever is less, and in either case whatever a
    // named reader has yet to read.
    const dropped = try ledger.retain(io, .{
        .before = a_month_ago,
        .max_bytes = .fromRaw(1 << 30),
        .keep_after = try ledger.minCursor(io),
    });
    // --- README:retention ---
    return dropped;
}

/// What a program that keeps a stream an account shows of them all.
fn accounts(gpa: std.mem.Allocator, ledger: *Ledger, io: std.Io, output: *std.Io.Writer) !void {
    // --- README:streams ---
    const held = try ledger.streams(gpa, io);
    defer held.deinit();
    for (held.items()) |span| {
        try output.print("{s}: {} to {}\n", .{ span.stream.bytes, span.first.raw(), span.newest.raw() });
    }
    // --- README:streams ---
}

/// A journal whose appends do not each wait for the disk.
fn hurry(gpa: std.mem.Allocator, io: std.Io, path: []const u8, now: chronicle.Time) !void {
    // --- README:every ---
    // A sync for a hundred records, or once the oldest has waited 50 ms.
    const ledger = try Ledger.open(gpa, io, path, .{
        .sync = .{ .every = .{ .records = .fromRaw(100), .after = .fromRaw(50) } },
    });
    defer ledger.deinit(io);
    var syncing = try io.concurrent(Ledger.keepSynced, .{ ledger, io });
    // --- README:every ---
    defer syncing.cancel(io) catch |err| if (err != error.Canceled) std.log.err("the journal is not synced: {t}", .{err});

    const deposited = try ledger.append(io, now, .{ .deposited = .{ .id = 1, .cents = 100 } }, .{});
    if (try ledger.sync(io) != deposited.seq) return error.UnexpectedSequence;
}

/// What a program shows of its journal first: the newest records.
fn newest(ledger: *Ledger, io: std.Io, output: *std.Io.Writer) !void {
    // --- README:back ---
    // The ten newest records, newest first, with nothing before them read.
    const back = try ledger.replayBack(io, null);
    defer back.deinit(io);
    for (0..10) |_| {
        const record = try back.next(io) orelse break;
        try output.print("{}: {t}\n", .{ record.seq.raw(), record.event });
    }
    // --- README:back ---
}

pub fn main() !void {
    var safe_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = safe_allocator.deinit();
    const gpa = safe_allocator.allocator();

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var display_buffer: [4096]u8 = undefined;
    var display = std.Io.File.stdout().writerStreaming(io, &display_buffer);
    const output = &display.interface;

    var dir = std.Io.Dir.cwd();
    defer dir.deleteTree(io, "chronicle-example") catch |err| {
        // Temporary-directory cleanup runs after the journal closes and cannot return an error.
        std.log.debug("example cleanup: {t}", .{err});
    };
    const path = "chronicle-example/ledger";

    // --- README:usage ---

    var balances: Balances = .{};
    var last: chronicle.Seq = chronicle.beginning;
    {
        const ledger = try Ledger.open(gpa, io, path, .{ .schema_version = 1 });
        defer ledger.deinit(io);

        try ledger.subscribe(io, &.{&balances.sink}, chronicle.beginning);

        const now = try chronicle.Time.fromTimestamp(std.Io.Clock.real.now(io), .down);
        _ = try ledger.append(io, now, .{ .account_opened = .{ .id = 1, .owner = "ada" } }, .{});

        const follower = try ledger.follow(io, chronicle.beginning);
        defer follower.deinit(io);
        _ = (try follower.next(io)).?;

        last = (try ledger.appendAll(io, &.{
            .{ .at = now, .event = .{ .deposited = .{ .id = 1, .cents = 5_000 } } },
            .{ .at = now, .event = .{ .withdrawn = .{ .id = 1, .cents = 1_250 } } },
        }, .{})).seq;
        var followed: usize = 0;
        while (try follower.next(io)) |_| followed += 1;
        if (followed != 2) return error.ReplayMismatch;

        try ledger.snapshot(io, std.mem.asBytes(&balances.totals));
        try ledger.compact(io, last);

        _ = try ledger.append(io, now, .{ .deposited = .{ .id = 1, .cents = 700 } }, .{});
    }

    const reopened = try Ledger.open(gpa, io, path, .{ .schema_version = 1 });
    defer reopened.deinit(io);

    var restored: Balances = .{};
    var from: chronicle.Seq = chronicle.beginning;
    if (try reopened.loadSnapshot(gpa, io)) |snapshot| {
        defer snapshot.deinit();
        restored.totals = std.mem.bytesToValue(Totals, snapshot.state[0..@sizeOf(Totals)]);
        from = snapshot.seq;
    }
    try reopened.subscribe(io, &.{&restored.sink}, from);
    // --- README:usage ---

    try output.print("snapshot: seq {}, {} cents\n", .{ from.raw(), balances.totals.cents });
    try output.print("restored: {} accounts, {} cents, seq {}\n", .{ restored.totals.accounts, restored.totals.cents, (try reopened.lastSeq(io)).raw() });
    const batch = try reopened.copySince(gpa, io, from);
    defer batch.deinit();
    if (!batch.complete()) return error.IncompleteTail;
    try output.print("replayed: {} record(s) after the snapshot\n", .{batch.records().len});
    const readers = try reopened.readers(gpa, io);
    defer readers.deinit();
    if (readers.items().len != 0) return error.UnexpectedReader;
    if (restored.totals.cents != balances.totals.cents) return error.FoldMismatch;
    if (last != chronicle.Seq.fromRaw(3)) return error.UnexpectedSequence;
    try newest(reopened, io, output);
    try accounts(gpa, reopened, io, output);
    try hurry(gpa, io, "chronicle-example/hurried", .fromRaw(0));
    // One segment, which is the newest, so nothing goes.
    if (try trim(reopened, io, .fromRaw(0)) != 0) return error.UnexpectedDrop;
    try output.flush();
}
