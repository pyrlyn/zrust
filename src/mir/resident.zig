//! One compiler per immutable library command. Pipes and incremental data
//! belong to this runner only. No socket, reconnect or shared query cache.
const std = @import("std");
const Fence = @import("fence.zig").Fence;
const Memo = @import("digests.zig").Memo;
const cache = @import("../frontend_cache.zig");
const recheck = @import("recheck.zig");
const Bytes = []const u8;

pub const Worker = struct {
    // One undo slot. Its command, environment, project and dependency
    // keys are pinned by the same receipt for the lifetime of this child.
    const Export = struct { inputs: cache.Fingerprint, payload: Bytes };
    prior: ?Export = null,
    watches: ?Fence = null,
    watch_storage: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    memo: Memo,
    tools: Memo,
    checked_leaf: bool = false,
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
        if (self.prior) |old| std.heap.page_allocator.free(old.payload);
        if (self.watches) |*f| f.close();
        self.watch_storage.deinit();
        recheck.cleanup(io, self.dir);
    }

    // A notification between requests invalidates the registrations. A
    // notification during a guarded walk must instead reject that request.
    // Always perform the full graph walk and compare it to the pinned hash.
    pub fn beginGraph(self: *Worker) ?*Fence {
        if (self.watches) |*f| {
            if (f.confirmed() catch false) return null;
            f.close();
            _ = self.watch_storage.reset(.free_all);
        }
        self.watches = Fence.init(self.watch_storage.allocator());
        return &self.watches.?;
    }

    pub fn remember(self: *Worker, manifest: Bytes, payload: Bytes) void {
        if (self.prior) |old| std.heap.page_allocator.free(old.payload);
        self.prior = null;
        self.prior = .{
            .inputs = cache.contentsHash(manifest),
            .payload = std.heap.page_allocator.dupe(u8, payload) catch return,
        };
    }

    pub fn recalled(self: Worker, expected: Bytes) ?Bytes {
        const old = self.prior orelse return null;
        if (!std.mem.eql(u8, &old.inputs, &cache.contentsHash(expected))) return null;
        return old.payload;
    }

    // Pin the exact warm receipt we published, including the command,
    // installation, Cargo graph and the digest of the last verified MIR.
    pub fn check(self: Worker, bytes: Bytes) !void {
        if (self.generation) |expected| {
            if (!std.mem.eql(u8, &expected, &cache.contentsHash(bytes))) return error.ChangedGeneration;
        }
    }

    pub fn start(self: *Worker, init: std.process.Init, env: *const std.process.Environ.Map, args: []const Bytes, cwd: Bytes, reuse_export: bool) !void {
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
        try self.child.?.stdin.?.writeStreamingAll(init.io, if (reuse_export) "\x02" else "\x01");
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
                // Only an ASCII dump can be followed by the worker's
                // checked-leaf marker. Never carry it into the MIR store.
                self.checked_leaf = std.mem.endsWith(u8, bytes.items, "\x02");
                if (self.checked_leaf) {
                    if (self.analyses == 0 or !std.mem.endsWith(u8, bytes.items, "\n\x02")) return error.InvalidMirResponse;
                    bytes.items.len -= 1;
                }
                self.analyses += 1;
                return bytes.items;
            }
            try bytes.appendSlice(arena, chunk);
        }
    }
};
