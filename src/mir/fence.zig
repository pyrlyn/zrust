//! Arm vnode notifications before reading project evidence. A verified set
//! can stay armed across requests for the same pinned graph.
//! Pin each object, then resolve its path again before accepting the result.
//! Missing paths (Cargo discovery and ambiguous modules) need explicit checks.
const std = @import("std");
const c = std.c;
const Bytes = []const u8;

pub const Fence = struct {
    const Missing = struct { path: [:0]const u8, reason: c.E };
    const Entry = struct {
        path: [:0]const u8,
        fd: c.fd_t,
        before: c.Stat,
    };

    arena: std.mem.Allocator,
    queue: c.fd_t,
    capacity: usize = 0,
    files: std.ArrayList(Entry) = .empty,
    absent: std.ArrayList(Missing) = .empty,

    pub fn init(arena: std.mem.Allocator) Fence {
        // Reserve descriptors for the walk itself, reads and publication.
        // Waiting for open(EVTONLY) to fail can starve an ordinary read first.
        const limit = std.posix.getrlimit(.NOFILE) catch return .{ .arena = arena, .queue = -1 };
        return .{ .arena = arena, .queue = c.kqueue(), .capacity = @min(4096, limit.cur -| 64) };
    }

    pub fn close(self: *Fence) void {
        if (self.queue >= 0) _ = c.close(self.queue);
        self.queue = -1;
        for (self.files.items) |entry| _ = c.close(entry.fd);
        self.files.clearRetainingCapacity();
    }

    // Failure to watch a path only disables the optimization. The caller
    // then has to repeat the original graph check after compiler completion.
    pub fn watch(maybe: ?*Fence, path: Bytes) void {
        const self = maybe orelse return;
        if (self.queue < 0) return;
        self.add(path) catch self.close();
    }

    pub fn missing(maybe: ?*Fence, path: Bytes, reason: c.E) void {
        const self = maybe orelse return;
        if (self.queue < 0) return;
        const name = self.arena.dupeSentinel(u8, path, 0) catch return self.close();
        self.absent.append(self.arena, .{ .path = name, .reason = reason }) catch self.close();
    }

    fn add(self: *Fence, path: Bytes) !void {
        if (self.files.items.len >= self.capacity) return error.TooManyInputs;
        const name = try self.arena.dupeSentinel(u8, path, 0);
        const fd = try std.posix.openat(std.Io.Dir.cwd().handle, path, .{
            .EVTONLY = true,
            .CLOEXEC = true,
            .NONBLOCK = true,
        }, 0);
        errdefer _ = c.close(fd);
        const note = c.NOTE;
        const changes = [_]c.Kevent{.{
            .ident = @intCast(fd),
            .filter = c.EVFILT.VNODE,
            .flags = c.EV.ADD | c.EV.CLEAR,
            // Reading freshly built metadata can update atime (NOTE_ATTRIB).
            // Check mode, ctime and mtime explicitly, ignoring only atime.
            .fflags = note.WRITE | note.EXTEND | note.LINK | note.RENAME | note.DELETE | note.REVOKE,
            .data = 0,
            .udata = 0,
        }};
        if (c.kevent(self.queue, &changes, 1, &.{}, 0, null) != 0) return error.WatchFailed;
        var st: c.Stat = undefined;
        if (c.fstat(fd, &st) != 0) return error.WatchFailed;
        try self.files.append(self.arena, .{ .path = name, .fd = fd, .before = st });
    }

    pub fn confirmed(self: *const Fence) !bool {
        try self.verifyPaths();
        return self.poll();
    }

    pub fn verifyPaths(self: *const Fence) !void {
        if (self.queue < 0) return;
        var st: c.Stat = undefined;
        for (self.absent.items) |item| {
            if (c.errno(c.stat(item.path, &st)) != item.reason) return error.ChangedInputs;
        }
        for (self.files.items) |entry| {
            const old = entry.before;
            if (c.stat(entry.path, &st) != 0 or old.dev != st.dev or old.ino != st.ino or
                old.mode != st.mode or old.size != st.size or !std.meta.eql(old.ctime(), st.ctime()) or
                !std.meta.eql(old.mtime(), st.mtime())) return error.ChangedInputs;
        }
    }

    pub fn poll(self: *const Fence) !bool {
        if (self.queue < 0) return false;
        var event: [1]c.Kevent = undefined;
        const n = c.kevent(self.queue, &.{}, 0, &event, 1, &.{ .sec = 0, .nsec = 0 });
        if (n > 0) return error.ChangedInputs;
        return n == 0;
    }
};

test "final verification rejects writes, directory changes and new negative inputs" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "input", .data = "first" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const input = try std.fs.path.join(alloc, &.{ root, "input" });
    const added = try std.fs.path.join(alloc, &.{ root, "added" });

    var file = Fence.init(alloc);
    defer file.close();
    Fence.watch(&file, input);
    try t.expect(try file.confirmed());
    try tmp.dir.writeFile(io, .{ .sub_path = "input", .data = "other" });
    try tmp.dir.writeFile(io, .{ .sub_path = "input", .data = "first" });
    try t.expectError(error.ChangedInputs, file.confirmed());

    var directory = Fence.init(alloc);
    defer directory.close();
    var negative = Fence.init(alloc);
    defer negative.close();
    Fence.watch(&directory, root);
    Fence.missing(&negative, added, .NOENT);
    try t.expect(try directory.confirmed());
    try t.expect(try negative.confirmed());
    try tmp.dir.writeFile(io, .{ .sub_path = "added", .data = "" });
    try t.expectError(error.ChangedInputs, directory.confirmed());
    try t.expectError(error.ChangedInputs, negative.confirmed());

    var limited = Fence.init(alloc);
    defer limited.close();
    limited.capacity = 1;
    Fence.watch(&limited, input);
    Fence.watch(&limited, root);
    try t.expect(!try limited.confirmed());

    var partial = Fence.init(alloc);
    defer partial.close();
    Fence.watch(&partial, root);
    Fence.watch(&partial, try std.fs.path.join(alloc, &.{ root, "absent" }));
    try t.expect(!try partial.confirmed());
}
