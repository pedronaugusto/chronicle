//! Events kept in a journal on disk, and read back from it.
// --- README:quickstart ---
const std = @import("std");
const chronicle = @import("chronicle");

const Event = union(enum) {
    deposited: struct { cents: i64 },
    withdrawn: struct { cents: i64 },
};
const Ledger = chronicle.Journal(Event);

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const ledger = try Ledger.open(init.gpa, io, "ledger", .{});
    defer ledger.deinit(io);

    const now = try chronicle.Time.fromTimestamp(std.Io.Clock.real.now(io), .down);
    _ = try ledger.append(io, now, .{ .deposited = .{ .cents = 5_000 } }, .{});
    _ = try ledger.append(io, now, .{ .withdrawn = .{ .cents = 1_250 } }, .{});

    // Every event the journal holds, those of earlier runs too.
    const events = try ledger.replay(io, chronicle.beginning);
    defer events.deinit(io);
    var cents: i64 = 0;
    while (try events.next(io)) |record| switch (record.event) {
        .deposited => |e| cents += e.cents,
        .withdrawn => |e| cents -= e.cents,
    };
    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("balance: {d} cents\n", .{cents});
    try stdout.interface.flush();
}
// --- README:quickstart ---
