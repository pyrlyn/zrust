//! The frontend cache's change tracking (docs/FRONTEND_CACHE.md, step 1): fingerprints of a node's inputs, and a
//! dependency graph whose keys say when two nodes have the same output and whose dirty sets say what a change reaches.
//!
//! Nothing here touches the disk or runs rustc; the inputs come from the caller (the rustc command line, dep-info,
//! file contents), so the rules can be tested on their own.

const std = @import("std");

const Blake3 = std.crypto.hash.Blake3;

/// The length of a fingerprint in bytes.
pub const fingerprint_len = 32;
pub const Fingerprint = [fingerprint_len]u8;

/// The version of the framing and of the key rules: part of every own key, so a change of the rules is a change of
/// every key (docs/FRONTEND_CACHE.md, "Invalidation").
pub const format_version: u32 = 1;

/// The kinds of input a node's own key is made of. Each field is framed with its kind and its length, so no two
/// different lists of inputs hash the same bytes.
pub const InputKind = enum(u8) {
    format = 0,
    source = 1,
    env = 2,
    flag = 3,
    toolchain = 4,
    codegen = 5,
    target = 6,
    external = 7,
    key = 8,
};

/// Hashes the inputs of one node into its own key, in the order they are given.
pub const Hasher = struct {
    inner: Blake3,

    pub fn init() Hasher {
        var h: Hasher = .{ .inner = Blake3.init(.{}) };
        var version: [4]u8 = undefined;
        std.mem.writeInt(u32, &version, format_version, .little);
        h.field(.format, &version);
        return h;
    }

    fn field(h: *Hasher, kind: InputKind, bytes: []const u8) void {
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, bytes.len, .little);
        h.inner.update(&.{@intFromEnum(kind)});
        h.inner.update(&len);
        h.inner.update(bytes);
    }

    /// A source file: its path relative to the package (so a moved checkout keeps its keys) and its contents' hash.
    pub fn source(h: *Hasher, relative_path: []const u8, contents: Fingerprint) void {
        h.field(.source, relative_path);
        h.field(.source, &contents);
    }

    /// An environment variable the crate reads, or `null` when it is unset (which is not the empty string).
    pub fn env(h: *Hasher, name: []const u8, value: ?[]const u8) void {
        h.field(.env, name);
        if (value) |v| {
            h.field(.env, &.{1});
            h.field(.env, v);
        } else h.field(.env, &.{0});
    }

    pub fn flag(h: *Hasher, arg: []const u8) void {
        h.field(.flag, arg);
    }

    pub fn toolchain(h: *Hasher, version: []const u8) void {
        h.field(.toolchain, version);
    }

    pub fn codegen(h: *Hasher, version: []const u8) void {
        h.field(.codegen, version);
    }

    pub fn target(h: *Hasher, part: []const u8) void {
        h.field(.target, part);
    }

    /// A dependency zrust did not build (a prebuilt rmeta): its contents' hash stands for its key.
    pub fn external(h: *Hasher, name: []const u8, contents: Fingerprint) void {
        h.field(.external, name);
        h.field(.external, &contents);
    }

    pub fn final(h: *Hasher) Fingerprint {
        var out: Fingerprint = undefined;
        h.inner.final(&out);
        return out;
    }
};

/// The fingerprint of a file's contents.
pub fn contentsHash(bytes: []const u8) Fingerprint {
    var out: Fingerprint = undefined;
    Blake3.hash(bytes, &out, .{});
    return out;
}

fn lessThan(_: void, a: Fingerprint, b: Fingerprint) bool {
    return std.mem.order(u8, &a, &b) == .lt;
}

/// Nodes (crate invocations, later modules) and what each reads. Node ids are indices in the order they were added.
pub const Graph = struct {
    gpa: std.mem.Allocator,
    own: std.ArrayList(Fingerprint) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    /// `deps.items[n]`: the nodes node `n` reads.
    deps: std.ArrayList(std.ArrayList(u32)) = .empty,

    pub const Node = u32;

    pub fn init(gpa: std.mem.Allocator) Graph {
        return .{ .gpa = gpa };
    }

    pub fn deinit(g: *Graph) void {
        for (g.deps.items) |*d| d.deinit(g.gpa);
        g.deps.deinit(g.gpa);
        g.own.deinit(g.gpa);
        g.names.deinit(g.gpa);
    }

    /// Adds a node with its own key. `name` is for messages only and must outlive the graph.
    pub fn add(g: *Graph, name: []const u8, own: Fingerprint) !Node {
        const id: Node = @intCast(g.own.items.len);
        try g.own.append(g.gpa, own);
        errdefer _ = g.own.pop();
        try g.names.append(g.gpa, name);
        errdefer _ = g.names.pop();
        try g.deps.append(g.gpa, .empty);
        return id;
    }

    /// `from` reads `to`'s output. A repeated edge counts once.
    pub fn depend(g: *Graph, from: Node, to: Node) !void {
        const list = &g.deps.items[from];
        for (list.items) |d| if (d == to) return;
        try list.append(g.gpa, to);
    }

    pub fn len(g: *const Graph) usize {
        return g.own.items.len;
    }

    /// The strongly connected components, in an order where a component comes after every component it reads
    /// (Tarjan's algorithm emits them so), and each node's component.
    pub const Components = struct {
        /// `of[n]`: the component of node `n`.
        of: []u32,
        /// The members of each component, in emission order.
        members: [][]Node,

        pub fn deinit(c: *Components, gpa: std.mem.Allocator) void {
            for (c.members) |m| gpa.free(m);
            gpa.free(c.members);
            gpa.free(c.of);
        }
    };

    /// No index yet in Tarjan's walk.
    const unvisited = std.math.maxInt(u32);

    pub fn components(g: *const Graph) !Components {
        const n = g.len();
        const gpa = g.gpa;
        const index = try gpa.alloc(u32, n);
        defer gpa.free(index);
        const low = try gpa.alloc(u32, n);
        defer gpa.free(low);
        const on_stack = try gpa.alloc(bool, n);
        defer gpa.free(on_stack);
        const of = try gpa.alloc(u32, n);
        errdefer gpa.free(of);
        @memset(index, unvisited);
        @memset(on_stack, false);

        var stack: std.ArrayList(Node) = .empty;
        defer stack.deinit(gpa);
        var members: std.ArrayList([]Node) = .empty;
        errdefer {
            for (members.items) |m| gpa.free(m);
            members.deinit(gpa);
        }
        // An explicit call stack: a crate graph is shallow, but a module graph need not be.
        const Frame = struct { node: Node, next: u32 };
        var calls: std.ArrayList(Frame) = .empty;
        defer calls.deinit(gpa);
        var counter: u32 = 0;

        for (0..n) |start_usize| {
            const start: Node = @intCast(start_usize);
            if (index[start] != unvisited) continue;
            try calls.append(gpa, .{ .node = start, .next = 0 });
            index[start] = counter;
            low[start] = counter;
            counter += 1;
            try stack.append(gpa, start);
            on_stack[start] = true;
            while (calls.items.len > 0) {
                const frame = &calls.items[calls.items.len - 1];
                const v = frame.node;
                const edges = g.deps.items[v].items;
                if (frame.next < edges.len) {
                    const w = edges[frame.next];
                    frame.next += 1;
                    if (index[w] == unvisited) {
                        index[w] = counter;
                        low[w] = counter;
                        counter += 1;
                        try stack.append(gpa, w);
                        on_stack[w] = true;
                        try calls.append(gpa, .{ .node = w, .next = 0 });
                    } else if (on_stack[w]) {
                        low[v] = @min(low[v], index[w]);
                    }
                    continue;
                }
                _ = calls.pop();
                if (calls.items.len > 0) {
                    const parent = calls.items[calls.items.len - 1].node;
                    low[parent] = @min(low[parent], low[v]);
                }
                if (low[v] == index[v]) {
                    var component: std.ArrayList(Node) = .empty;
                    errdefer component.deinit(gpa);
                    while (true) {
                        const w = stack.pop().?;
                        on_stack[w] = false;
                        of[w] = @intCast(members.items.len);
                        try component.append(gpa, w);
                        if (w == v) break;
                    }
                    const nodes = try component.toOwnedSlice(gpa);
                    errdefer gpa.free(nodes);
                    try members.append(gpa, nodes);
                }
            }
        }
        return .{ .of = of, .members = try members.toOwnedSlice(gpa) };
    }

    /// Every node's key: the hash of its component's own keys and of the keys of the components it reads, each list
    /// sorted, so the key does not depend on the order nodes or edges were added. Nodes of one cycle share a key.
    pub fn keys(g: *const Graph) ![]Fingerprint {
        const gpa = g.gpa;
        var comps = try g.components();
        defer comps.deinit(gpa);
        const component_keys = try gpa.alloc(Fingerprint, comps.members.len);
        defer gpa.free(component_keys);
        var scratch: std.ArrayList(Fingerprint) = .empty;
        defer scratch.deinit(gpa);

        // Tarjan emits a component after every component it reads, so their keys are known by then.
        for (comps.members, 0..) |members, c| {
            var h = Hasher.init();
            scratch.clearRetainingCapacity();
            for (members) |m| try scratch.append(gpa, g.own.items[m]);
            std.mem.sort(Fingerprint, scratch.items, {}, lessThan);
            for (scratch.items) |own| h.field(.key, &own);
            scratch.clearRetainingCapacity();
            for (members) |m| for (g.deps.items[m].items) |d| {
                const dc = comps.of[d];
                if (dc == c) continue;
                try scratch.append(gpa, component_keys[dc]);
            };
            std.mem.sort(Fingerprint, scratch.items, {}, lessThan);
            var previous: ?Fingerprint = null;
            for (scratch.items) |k| {
                // A component read through two edges counts once.
                if (previous) |p| if (std.mem.eql(u8, &p, &k)) continue;
                h.field(.key, &k);
                previous = k;
            }
            component_keys[c] = h.final();
        }
        const out = try gpa.alloc(Fingerprint, g.len());
        for (out, 0..) |*k, n| k.* = component_keys[comps.of[n]];
        return out;
    }

    /// The nodes a change of `changed` reaches: those nodes and every node that reads one of them, transitively.
    /// `dirty[n]` says whether node `n` must be rebuilt.
    pub fn dirty(g: *const Graph, changed: []const Node) ![]bool {
        const gpa = g.gpa;
        const n = g.len();
        // The edges reversed: who reads each node.
        const readers = try gpa.alloc(std.ArrayList(Node), n);
        defer {
            for (readers) |*r| r.deinit(gpa);
            gpa.free(readers);
        }
        for (readers) |*r| r.* = .empty;
        for (g.deps.items, 0..) |d, from| for (d.items) |to| try readers[to].append(gpa, @intCast(from));

        const out = try gpa.alloc(bool, n);
        errdefer gpa.free(out);
        @memset(out, false);
        var queue: std.ArrayList(Node) = .empty;
        defer queue.deinit(gpa);
        for (changed) |c| if (!out[c]) {
            out[c] = true;
            try queue.append(gpa, c);
        };
        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            for (readers[queue.items[head]].items) |r| if (!out[r]) {
                out[r] = true;
                try queue.append(gpa, r);
            };
        }
        return out;
    }
};

// ---- Tests ------------------------------------------------------------------------------------------------------

const testing = std.testing;

fn ownOf(text: []const u8) Fingerprint {
    var h = Hasher.init();
    h.flag(text);
    return h.final();
}

test "the framing tells apart inputs that concatenate to the same bytes" {
    var a = Hasher.init();
    a.flag("ab");
    a.flag("c");
    var b = Hasher.init();
    b.flag("a");
    b.flag("bc");
    try testing.expect(!std.mem.eql(u8, &a.final(), &b.final()));

    // The same bytes as another kind of input are another input.
    var f = Hasher.init();
    f.flag("x");
    var t = Hasher.init();
    t.target("x");
    try testing.expect(!std.mem.eql(u8, &f.final(), &t.final()));
}

test "an unset variable is not an empty one" {
    var unset = Hasher.init();
    unset.env("FOO", null);
    var empty = Hasher.init();
    empty.env("FOO", "");
    try testing.expect(!std.mem.eql(u8, &unset.final(), &empty.final()));
}

test "a source is its relative path and contents" {
    const contents = contentsHash("fn main() {}");
    var a = Hasher.init();
    a.source("src/main.rs", contents);
    var b = Hasher.init();
    b.source("src/main.rs", contentsHash("fn main() {}"));
    try testing.expectEqualSlices(u8, &a.final(), &b.final());
    var c = Hasher.init();
    c.source("src/main.rs", contentsHash("fn main() { }"));
    var d = Hasher.init();
    d.source("src/lib.rs", contents);
    const ka = a.final();
    try testing.expect(!std.mem.eql(u8, &ka, &c.final()));
    try testing.expect(!std.mem.eql(u8, &ka, &d.final()));
}

/// tokio-like: libc <- mio <- tokio <- {test_a, test_b}, and bytes <- tokio.
fn tokioLike(g: *Graph, mio_own: []const u8) ![6]Graph.Node {
    const libc = try g.add("libc", ownOf("libc"));
    const mio = try g.add("mio", ownOf(mio_own));
    const bytes = try g.add("bytes", ownOf("bytes"));
    const tokio = try g.add("tokio", ownOf("tokio"));
    const test_a = try g.add("test_a", ownOf("test_a"));
    const test_b = try g.add("test_b", ownOf("test_b"));
    try g.depend(mio, libc);
    try g.depend(tokio, mio);
    try g.depend(tokio, bytes);
    try g.depend(tokio, libc);
    try g.depend(test_a, tokio);
    try g.depend(test_b, tokio);
    return .{ libc, mio, bytes, tokio, test_a, test_b };
}

test "a change of one node changes its key and its readers' keys, and no other" {
    var before = Graph.init(testing.allocator);
    defer before.deinit();
    _ = try tokioLike(&before, "mio");
    var after = Graph.init(testing.allocator);
    defer after.deinit();
    const ids = try tokioLike(&after, "mio, edited");

    const kb = try before.keys();
    defer testing.allocator.free(kb);
    const ka = try after.keys();
    defer testing.allocator.free(ka);
    const changed = [_]bool{ false, true, false, true, true, true };
    for (changed, 0..) |c, n| try testing.expectEqual(c, !std.mem.eql(u8, &kb[n], &ka[n]));

    const d = try after.dirty(&.{ids[1]});
    defer testing.allocator.free(d);
    try testing.expectEqualSlices(bool, &changed, d);
}

test "keys do not depend on the order of nodes and edges" {
    var g1 = Graph.init(testing.allocator);
    defer g1.deinit();
    const a1 = try g1.add("a", ownOf("a"));
    const b1 = try g1.add("b", ownOf("b"));
    const c1 = try g1.add("c", ownOf("c"));
    try g1.depend(c1, a1);
    try g1.depend(c1, b1);

    var g2 = Graph.init(testing.allocator);
    defer g2.deinit();
    const c2 = try g2.add("c", ownOf("c"));
    const b2 = try g2.add("b", ownOf("b"));
    const a2 = try g2.add("a", ownOf("a"));
    try g2.depend(c2, b2);
    try g2.depend(c2, a2);
    try g2.depend(c2, a2);

    const k1 = try g1.keys();
    defer testing.allocator.free(k1);
    const k2 = try g2.keys();
    defer testing.allocator.free(k2);
    try testing.expectEqualSlices(u8, &k1[c1], &k2[c2]);
    try testing.expectEqualSlices(u8, &k1[a1], &k2[a2]);
}

test "a node's key covers its dependencies, not only its own inputs" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    const lone = try g.add("x", ownOf("x"));
    const dep = try g.add("d", ownOf("d"));
    const with_dep = try g.add("x", ownOf("x"));
    try g.depend(with_dep, dep);
    const k = try g.keys();
    defer testing.allocator.free(k);
    try testing.expect(!std.mem.eql(u8, &k[lone], &k[with_dep]));
}

test "the nodes of a cycle share a key, and a change in it reaches all of them" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    const a = try g.add("a", ownOf("a"));
    const b = try g.add("b", ownOf("b"));
    const c = try g.add("c", ownOf("c"));
    const outside = try g.add("outside", ownOf("outside"));
    try g.depend(a, b);
    try g.depend(b, c);
    try g.depend(c, a);
    try g.depend(outside, a);

    var comps = try g.components();
    defer comps.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), comps.members.len);
    try testing.expectEqual(comps.of[a], comps.of[c]);
    // The cycle is emitted before what reads it.
    try testing.expect(comps.of[a] < comps.of[outside]);

    const k = try g.keys();
    defer testing.allocator.free(k);
    try testing.expectEqualSlices(u8, &k[a], &k[b]);
    try testing.expect(!std.mem.eql(u8, &k[a], &k[outside]));

    const d = try g.dirty(&.{b});
    defer testing.allocator.free(d);
    try testing.expectEqualSlices(bool, &.{ true, true, true, true }, d);
    const leaf = try g.dirty(&.{outside});
    defer testing.allocator.free(leaf);
    try testing.expectEqualSlices(bool, &.{ false, false, false, true }, leaf);
}

test "a deep chain needs no deep recursion" {
    // Deeper than a recursive walk would like on a small stack.
    const depth = 100_000;
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    var previous = try g.add("0", ownOf("0"));
    for (1..depth) |_| {
        const next = try g.add("n", ownOf("n"));
        try g.depend(next, previous);
        previous = next;
    }
    const k = try g.keys();
    defer testing.allocator.free(k);
    try testing.expect(!std.mem.eql(u8, &k[0], &k[depth - 1]));
    const d = try g.dirty(&.{0});
    defer testing.allocator.free(d);
    for (d) |x| try testing.expect(x);
}

test "component construction releases every allocation on failure" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn build(gpa: std.mem.Allocator) !void {
            var g = Graph.init(gpa);
            defer g.deinit();
            _ = try tokioLike(&g, "mio");
            var comps = try g.components();
            defer comps.deinit(gpa);
        }
    }.build, .{});
}

test "a failed insertion leaves the graph unchanged" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn insert(gpa: std.mem.Allocator) !void {
            var g = Graph.init(gpa);
            defer g.deinit();
            _ = g.add("crate", ownOf("crate")) catch |err| {
                try testing.expectEqual(0, g.len());
                try testing.expectEqual(g.len(), g.names.items.len);
                try testing.expectEqual(g.len(), g.deps.items.len);
                return err;
            };
        }
    }.insert, .{});
}
