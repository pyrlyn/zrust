//! One compiler per immutable library command. Pipes and incremental data
//! belong to this runner only. No socket, reconnect or shared query cache.
const std = @import("std");
const Memo = @import("digests.zig").Memo;
const cache = @import("../frontend_cache.zig");
const recheck = @import("recheck.zig");
const Bytes = []const u8;

pub const Worker = struct {
    memo: Memo,
    dir: Bytes,
    exe: Bytes,
    child: ?std.process.Child = null,
    generation: ?cache.Fingerprint = null,
    analyses: usize = 0,
    seeded: bool = false,
    seed_analyses: usize = 0,

    pub fn pinned(self: Worker) bool {
        return self.child != null or self.seeded;
    }

    pub fn close(self: *Worker, io: std.Io) void {
        if (self.child) |*child| child.kill(io);
        recheck.cleanup(io, self.dir);
    }

    // Pin the exact warm receipt we published, including the command,
    // installation, Cargo graph and the digest of the last verified MIR.
    pub fn check(self: Worker, bytes: Bytes) !void {
        if (self.generation) |expected| {
            if (!std.mem.eql(u8, &expected, &cache.contentsHash(bytes))) return error.ChangedGeneration;
        }
    }

    pub fn start(self: *Worker, init: std.process.Init, env: *const std.process.Environ.Map, args: []const Bytes, cwd: Bytes) !void {
        const arena = init.arena.allocator();
        if (self.child == null) {
            const bin = std.fs.path.dirname(args[0]) orelse return error.UntrackedCompiler;
            const sysroot = std.fs.path.dirname(bin) orelse return error.UntrackedCompiler;
            const argv = try std.mem.concat(arena, Bytes, &.{
                &.{self.exe}, args[1..],
                &.{
                    // The runner has its own work to do while rustc analyzes.
                    "-Zthreads=1",
                    try std.mem.concat(arena, u8, &.{ "--sysroot=", sysroot }),
                    try std.mem.concat(arena, u8, &.{ "-Cincremental=", self.dir, "/incremental" }),
                },
            });
            self.child = try std.process.spawn(init.io, .{
                .argv = argv,
                .cwd = .{ .path = cwd },
                .environ_map = env,
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .inherit,
            });
        }
        try self.child.?.stdin.?.writeStreamingAll(init.io, "\x01");
    }

    pub fn finish(self: *Worker, init: std.process.Init) !Bytes {
        const arena = init.arena.allocator();
        const child = &self.child.?;
        var bytes: std.ArrayList(u8) = .empty;
        var buffer: [8192]u8 = undefined;
        while (true) {
            const n = child.stdout.?.readStreaming(init.io, &.{&buffer}) catch return error.RecheckFailed;
            if (n == 0 or bytes.items.len + n > @import("adapter_store.zig").limit) return error.InvalidMirResponse;
            const chunk = buffer[0..n];
            if (std.mem.indexOfScalar(u8, chunk, 0)) |end| {
                if (end + 1 != n) return error.InvalidMirResponse;
                try bytes.appendSlice(arena, chunk[0..end]);
                self.analyses += 1;
                return bytes.items;
            }
            try bytes.appendSlice(arena, chunk);
        }
    }
};
