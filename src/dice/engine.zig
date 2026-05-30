//! DICE — the demand-driven incremental computation engine (§4).
//!
//! A general memoizing graph that every phase (loading, configuration, analysis)
//! runs on top of. Keys identify computations; computing a key *demands* other
//! keys, and those demands are recorded as edges automatically. Results are
//! memoized and validated against a global revision counter using the Salsa
//! "red-green" algorithm:
//!
//!   - A global `revision` advances each time an input changes.
//!   - Each node tracks `changed_at` (revision its value last changed) and
//!     `verified_at` (revision we last confirmed it up to date).
//!   - To bring a derived node up to date we recursively verify its recorded
//!     dependencies; only if some dependency's `changed_at` is newer than our
//!     `verified_at` do we recompute. Otherwise we just bump `verified_at` — no
//!     recompute (this is the incrementality win).
//!   - **Backdating / early cutoff:** when a recompute yields a value equal to
//!     the previous one (per the Spec's `eql`), `changed_at` is left untouched,
//!     so dependents see "unchanged" and skip their own recompute.
//!
//! Cycles are detected at runtime (a node demanded while it is being computed).
//!
//! Phase-0 scope: single-threaded; the graph grows monotonically (no eviction —
//! that GC story is a Phase-5 daemon concern). Keys must be auto-hashable value
//! types for now (slice-bearing keys like labels need a custom hash context,
//! added later).
//!
//! Input contract: every input key MUST be `setInput` before it is demanded
//! (directly or transitively). The engine distinguishes inputs from derived keys
//! solely by whether `setInput` has been called — so demanding a never-set key
//! runs `Spec.compute` on it. A `Spec` whose `compute` marks input keys
//! `unreachable` will therefore panic if an input is demanded unset.
//!
//! A `Spec` parameterizes the engine and must provide:
//!   - `pub const Key = ...;`   an auto-hashable key type
//!   - `pub const Value = ...;` the computed value type
//!   - `pub fn eql(a: Value, b: Value) bool` — the early-cutoff equality
//!   - `pub const ComputeError = error{...};` — errors `compute` may raise
//!     (use `error{}` if none); keeps the engine's error set explicit and breaks
//!     what would otherwise be an inferred-error-set cycle.
//!   - `pub fn compute(ctx: anytype, key: Key) !Value` — calls `ctx.demand(dep)`
//!     and may read `ctx.context` (see below)
//!   - optionally `pub const Context = ...;` — a value passed to `init` and
//!     exposed as `ctx.context` in `compute` (e.g. the CAS + executor)

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub fn Engine(comptime Spec: type) type {
    const Key = Spec.Key;
    const Value = Spec.Value;

    return struct {
        const Self = @This();

        /// Caller-supplied context made available to `compute` as `ctx.context`
        /// (e.g. the CAS + executor a build graph needs). `void` if the Spec
        /// declares no `Context`.
        pub const Context = if (@hasDecl(Spec, "Context")) Spec.Context else void;

        /// The error set of the query path. Explicit (not inferred) so the
        /// demand→compute→demand recursion type-checks.
        pub const Error = error{Cycle} || Allocator.Error || Spec.ComputeError;

        gpa: Allocator,
        context: Context,
        revision: u64 = 0,
        map: std.AutoHashMapUnmanaged(Key, *Node) = .empty,
        /// Stack of dependency lists for the nodes currently being computed.
        /// `demand` appends to the top frame, recording an edge.
        compute_stack: std.ArrayListUnmanaged(Frame) = .empty,
        stats: Stats = .{},

        pub const Stats = struct {
            /// Number of `Spec.compute` invocations (rises only on real recompute).
            computes: u64 = 0,
            /// Recomputes whose value was unchanged → propagation cut off.
            backdated: u64 = 0,
        };

        const Node = struct {
            value: Value = undefined,
            changed_at: u64 = 0,
            verified_at: u64 = 0,
            is_input: bool = false,
            has_value: bool = false,
            computing: bool = false,
            deps: std.ArrayListUnmanaged(Key) = .empty,
        };

        const Frame = struct { deps: *std.ArrayListUnmanaged(Key) };

        pub fn init(gpa: Allocator, context: Context) Self {
            return .{ .gpa = gpa, .context = context };
        }

        pub fn deinit(self: *Self) void {
            var it = self.map.valueIterator();
            while (it.next()) |np| {
                np.*.deps.deinit(self.gpa);
                self.gpa.destroy(np.*);
            }
            self.map.deinit(self.gpa);
            self.compute_stack.deinit(self.gpa);
            self.* = undefined;
        }

        fn getOrCreate(self: *Self, key: Key) !*Node {
            const gop = try self.map.getOrPut(self.gpa, key);
            if (!gop.found_existing) {
                // getOrPut inserts the slot before we have a Node; if the Node
                // allocation fails, drop the slot so it isn't left pointing at
                // uninitialized memory (a later lookup or deinit would deref it).
                errdefer self.map.removeByPtr(gop.key_ptr);
                const n = try self.gpa.create(Node);
                n.* = .{};
                gop.value_ptr.* = n;
            }
            return gop.value_ptr.*;
        }

        /// Set (or update) an input's value. Advances the global revision. If the
        /// value is unchanged (per `eql`), `changed_at` is left alone, so a no-op
        /// write triggers no downstream recompute.
        pub fn setInput(self: *Self, key: Key, value: Value) !void {
            self.revision += 1;
            const node = try self.getOrCreate(key);
            if (!node.has_value or !Spec.eql(node.value, value)) {
                node.value = value;
                node.changed_at = self.revision;
            }
            node.has_value = true;
            node.is_input = true;
            node.verified_at = self.revision;
        }

        /// Demand a key's value, bringing it up to date. When called from within
        /// a `compute`, records `key` as a dependency of the computing node.
        pub fn demand(self: *Self, key: Key) Error!Value {
            if (self.compute_stack.items.len > 0) {
                try self.compute_stack.items[self.compute_stack.items.len - 1].deps.append(self.gpa, key);
            }
            return self.bringUpToDate(key);
        }

        /// Ensure the node for `key` is valid at the current revision, recomputing
        /// if needed. Does NOT record an edge (used both at top level and for
        /// internal dependency verification).
        fn bringUpToDate(self: *Self, key: Key) Error!Value {
            const node = try self.getOrCreate(key);
            if (node.computing) return error.Cycle;
            if (node.has_value and node.verified_at == self.revision) return node.value;
            if (node.is_input) {
                assert(node.has_value); // is_input is only ever set together with a value
                node.verified_at = self.revision;
                return node.value;
            }
            if (!node.has_value) return self.recompute(node, key);

            // Verify recorded dependencies; recompute only if one actually changed
            // since we were last verified. Stop at the first changed dep — the
            // rest get brought up to date during the recompute that follows.
            var dirty = false;
            for (node.deps.items) |dep| {
                _ = try self.bringUpToDate(dep);
                if (self.map.get(dep).?.changed_at > node.verified_at) {
                    dirty = true;
                    break;
                }
            }
            if (!dirty) {
                node.verified_at = self.revision;
                return node.value;
            }
            return self.recompute(node, key);
        }

        fn recompute(self: *Self, node: *Node, key: Key) Error!Value {
            node.computing = true;
            errdefer node.computing = false;

            var new_deps: std.ArrayListUnmanaged(Key) = .empty;
            errdefer new_deps.deinit(self.gpa);

            try self.compute_stack.append(self.gpa, .{ .deps = &new_deps });
            const new_value = Spec.compute(self, key) catch |err| {
                _ = self.compute_stack.pop();
                return err;
            };
            _ = self.compute_stack.pop();

            node.computing = false;
            self.stats.computes += 1;

            // Swap in the freshly recorded dependency set.
            node.deps.deinit(self.gpa);
            node.deps = new_deps;

            if (node.has_value and Spec.eql(node.value, new_value)) {
                // Backdate: value unchanged → leave changed_at so dependents skip.
                self.stats.backdated += 1;
            } else {
                node.changed_at = self.revision;
            }
            node.value = new_value;
            node.has_value = true;
            node.verified_at = self.revision;
            return new_value;
        }
    };
}

// --- tests ---

const testing = std.testing;

/// A small computation graph used across the tests:
///   inputs:  a, b, gate
///   sum      = a + b
///   positive = (sum > 0) ? 1 : 0
///   report   = positive * 100
///   left     = sum + 1          ┐ diamond: both depend on sum
///   right    = sum + 2          ┘
///   combine  = left + right     (so combine ── {left,right} ── sum)
///   dup      = sum + sum        (demands the same key twice)
///   gated    = (gate != 0) ? a : b   (conditional / changing dep structure)
/// plus `selfref`/`cyc_x`/`cyc_y` for cycle detection and `boom` for errors.
const TestSpec = struct {
    pub const Key = enum {
        a,
        b,
        gate,
        sum,
        positive,
        report,
        left,
        right,
        combine,
        dup,
        gated,
        selfref,
        cyc_x,
        cyc_y,
        boom,
    };
    pub const Value = i64;
    pub const ComputeError = error{Boom};

    pub fn eql(x: Value, y: Value) bool {
        return x == y;
    }

    pub fn compute(ctx: anytype, key: Key) !Value {
        return switch (key) {
            .a, .b, .gate => unreachable, // inputs are set, never computed
            .sum => (try ctx.demand(.a)) + (try ctx.demand(.b)),
            .positive => if ((try ctx.demand(.sum)) > 0) @as(Value, 1) else 0,
            .report => (try ctx.demand(.positive)) * 100,
            .left => (try ctx.demand(.sum)) + 1,
            .right => (try ctx.demand(.sum)) + 2,
            .combine => (try ctx.demand(.left)) + (try ctx.demand(.right)),
            .dup => (try ctx.demand(.sum)) + (try ctx.demand(.sum)),
            .gated => if ((try ctx.demand(.gate)) != 0) try ctx.demand(.a) else try ctx.demand(.b),
            .selfref => try ctx.demand(.selfref),
            .cyc_x => try ctx.demand(.cyc_y),
            .cyc_y => try ctx.demand(.cyc_x),
            .boom => {
                _ = try ctx.demand(.a); // record a partial dependency, then fail
                return error.Boom;
            },
        };
    }
};

const TestEngine = Engine(TestSpec);

test "computes a value through the dependency graph" {
    var e = TestEngine.init(testing.allocator, {});
    defer e.deinit();
    try e.setInput(.a, 1);
    try e.setInput(.b, 2);

    try testing.expectEqual(@as(i64, 100), try e.demand(.report));
    // sum, positive, report computed; a, b are inputs (no compute).
    try testing.expectEqual(@as(u64, 3), e.stats.computes);
}

test "no-op rebuild does zero work" {
    var e = TestEngine.init(testing.allocator, {});
    defer e.deinit();
    try e.setInput(.a, 1);
    try e.setInput(.b, 2);
    _ = try e.demand(.report);
    const baseline = e.stats.computes;

    // Demanding again in the same revision: nothing recomputes.
    _ = try e.demand(.report);
    try testing.expectEqual(baseline, e.stats.computes);

    // Re-setting an input to the SAME value advances the revision but must not
    // cause any recompute downstream (early cutoff at the input).
    try e.setInput(.b, 2);
    _ = try e.demand(.report);
    try testing.expectEqual(baseline, e.stats.computes);
}

test "changing an input recomputes exactly the affected chain" {
    var e = TestEngine.init(testing.allocator, {});
    defer e.deinit();
    try e.setInput(.a, 1);
    try e.setInput(.b, 2);
    _ = try e.demand(.report);
    const baseline = e.stats.computes;

    try e.setInput(.a, 10); // sum: 3 -> 12
    try testing.expectEqual(@as(i64, 100), try e.demand(.report)); // still positive*100
    // sum and positive and report are on the chain. positive's value is
    // unchanged (still 1) so it backdates and report is NOT recomputed.
    try testing.expectEqual(baseline + 2, e.stats.computes); // sum + positive
    try testing.expectEqual(@as(u64, 1), e.stats.backdated); // positive backdated
}

test "backdating cuts off propagation past an unchanged value" {
    var e = TestEngine.init(testing.allocator, {});
    defer e.deinit();
    try e.setInput(.a, 1);
    try e.setInput(.b, 2);
    _ = try e.demand(.report);

    // Flip sum negative: positive 1 -> 0, so report MUST recompute this time.
    try e.setInput(.a, -100); // sum = -98 < 0
    const before = e.stats.computes;
    try testing.expectEqual(@as(i64, 0), try e.demand(.report));
    try testing.expectEqual(before + 3, e.stats.computes); // sum, positive, report all recompute
}

test "self-referential key is detected as a cycle" {
    var e = TestEngine.init(testing.allocator, {});
    defer e.deinit();
    try testing.expectError(error.Cycle, e.demand(.selfref));
}

test "diamond: a shared dependency is computed once per revision" {
    var e = TestEngine.init(testing.allocator, {});
    defer e.deinit();
    try e.setInput(.a, 1);
    try e.setInput(.b, 2); // sum = 3

    try testing.expectEqual(@as(i64, 9), try e.demand(.combine)); // (3+1)+(3+2)
    // sum, left, right, combine — sum computed exactly once despite two paths.
    try testing.expectEqual(@as(u64, 4), e.stats.computes);

    // Re-demand in the same revision: nothing recomputes.
    const baseline = e.stats.computes;
    _ = try e.demand(.combine);
    try testing.expectEqual(baseline, e.stats.computes);

    // Change sum: sum recomputes once, then left+right+combine.
    try e.setInput(.a, 11); // sum = 13
    try testing.expectEqual(@as(i64, 29), try e.demand(.combine)); // 14 + 15
    try testing.expectEqual(baseline + 4, e.stats.computes);
}

test "duplicate dependency does not double-compute" {
    var e = TestEngine.init(testing.allocator, {});
    defer e.deinit();
    try e.setInput(.a, 2);
    try e.setInput(.b, 3); // sum = 5
    try testing.expectEqual(@as(i64, 10), try e.demand(.dup)); // 5 + 5
    // sum (once) + dup.
    try testing.expectEqual(@as(u64, 2), e.stats.computes);
}

test "conditional deps: only the selected branch invalidates" {
    var e = TestEngine.init(testing.allocator, {});
    defer e.deinit();
    try e.setInput(.a, 10);
    try e.setInput(.b, 20);
    try e.setInput(.gate, 1); // gated follows a
    try testing.expectEqual(@as(i64, 10), try e.demand(.gated));
    const base = e.stats.computes;

    // Changing b (the UNselected branch) must not recompute gated.
    try e.setInput(.b, 999);
    try testing.expectEqual(@as(i64, 10), try e.demand(.gated));
    try testing.expectEqual(base, e.stats.computes);

    // Flip the gate: gated now follows b, and recomputes.
    try e.setInput(.gate, 0);
    try testing.expectEqual(@as(i64, 999), try e.demand(.gated));
    try testing.expectEqual(base + 1, e.stats.computes);

    // Now changing a (newly unselected) must not recompute gated.
    const base2 = e.stats.computes;
    try e.setInput(.a, -1);
    try testing.expectEqual(@as(i64, 999), try e.demand(.gated));
    try testing.expectEqual(base2, e.stats.computes);
}

test "mutual cycle is detected and leaves the engine usable" {
    var e = TestEngine.init(testing.allocator, {});
    defer e.deinit();
    try e.setInput(.a, 1);
    try e.setInput(.b, 2);

    try testing.expectError(error.Cycle, e.demand(.cyc_x));
    // The engine is not wedged: an unrelated query still works, and no stale
    // compute frame remains.
    try testing.expectEqual(@as(i64, 100), try e.demand(.report));
    try testing.expectEqual(@as(usize, 0), e.compute_stack.items.len);
}

test "a failed compute leaves clean state and re-runs on the next demand" {
    var e = TestEngine.init(testing.allocator, {});
    defer e.deinit();
    try e.setInput(.a, 1);
    try e.setInput(.b, 2);

    try testing.expectError(error.Boom, e.demand(.boom));
    // Unrelated work is unaffected…
    try testing.expectEqual(@as(i64, 100), try e.demand(.report));
    // …and re-demanding the failing key cleanly re-runs (errors again, no Cycle).
    try testing.expectError(error.Boom, e.demand(.boom));
    try testing.expectEqual(@as(usize, 0), e.compute_stack.items.len);
}

test "survives allocation failure at any point and deinits cleanly" {
    var fail_index: usize = 0;
    while (fail_index < 200) : (fail_index += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var e = TestEngine.init(fa.allocator(), {});
        defer e.deinit(); // must never crash or leak, even on a poisoned partial state

        const ok_a = if (e.setInput(.a, 1)) true else |_| false;
        const ok_b = if (e.setInput(.b, 2)) true else |_| false;
        // Only demand once inputs exist (an unset input would hit `unreachable`).
        if (ok_a and ok_b) _ = e.demand(.report) catch {};
    }
}
