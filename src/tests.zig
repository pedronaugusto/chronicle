//! Test assembly stays above the public journal owner.
const std = @import("std");
const chronicle = @import("chronicle.zig");

test {
    std.testing.refAllDecls(chronicle);
    _ = @import("journal_test.zig");
    _ = @import("append_test.zig");
    _ = @import("group_test.zig");
    _ = @import("every_test.zig");
    _ = @import("list_test.zig");
    _ = @import("snapshot_test.zig");
    _ = @import("sinks_test.zig");
    _ = @import("follow_test.zig");
    _ = @import("streams_test.zig");
    _ = @import("retention_test.zig");
    _ = @import("back_test.zig");
    _ = @import("crc32c_test.zig");
    _ = @import("crash_test.zig");
    _ = @import("explore_test.zig");
    _ = @import("journal/Turns.zig");
    _ = @import("journal/copy.zig");
    _ = @import("journal/envelope.zig");
    _ = @import("journal/streams.zig");
    _ = @import("journal/subscriptions.zig");
    _ = @import("journal/index.zig");
    _ = @import("index_format_test.zig");
    _ = @import("indexes_test.zig");
    _ = @import("index_read_test.zig");
    _ = @import("index_crash_test.zig");
    _ = @import("index_explore_test.zig");
    _ = @import("envelope_test.zig");
    _ = @import("testing/runtime_test.zig");
}
