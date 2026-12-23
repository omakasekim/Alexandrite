//! Differential DFA equivalence and identifier-normalizer checker for
//! detecting parser-induced privilege confusion.
//!
//! Compares two DFAs (e.g., upstream policy evaluator vs. downstream session
//! binder) by BFS over the product automaton. If any reachable state pair
//! disagrees on acceptance, returns the shortest concrete witness string.

const std = @import("std");
const dfa_mod = @import("dfa.zig");
const Dfa = dfa_mod.Dfa;
const START_STATE = dfa_mod.START_STATE;

pub const DiffResult = struct {
    equivalent: bool,
    /// True when `policy` accepted the witness and `binder` rejected it.
    policy_accepted: bool = false,
    /// True when `binder` accepted the witness and `policy` rejected it.
    binder_accepted: bool = false,
    /// Shortest witness input on which the two DFAs disagree (empty if equivalent).
    witness: []u8,

    pub fn deinit(self: *DiffResult, allocator: std.mem.Allocator) void {
        allocator.free(self.witness);
    }
};

const Node = struct {
    a: u16,
    b: u16,
    parent: ?usize,
    byte: u8,
};

fn packPair(a: u16, b: u16) u32 {
    return (@as(u32, a) << 16) | @as(u32, b);
}

/// Computes the symmetric difference of two DFAs using BFS over reachable
/// product states. Returns the shortest byte sequence on which `policy` and
/// `binder` disagree, or `equivalent = true` if they accept the exact same language.
/// Fails with `error.StateLimit` when the limit is reached before that is settled.
pub fn findDivergence(
    allocator: std.mem.Allocator,
    policy: *const Dfa,
    binder: *const Dfa,
    max_states_explored: usize,
) !DiffResult {
    var visited = std.AutoHashMap(u32, void).init(allocator);
    defer visited.deinit();

    var queue: std.ArrayList(Node) = .empty;
    defer queue.deinit(allocator);

    try visited.put(packPair(START_STATE, START_STATE), {});
    try queue.append(allocator, .{
        .a = START_STATE,
        .b = START_STATE,
        .parent = null,
        .byte = 0,
    });

    var head: usize = 0;
    while (head < queue.items.len and head < max_states_explored) : (head += 1) {
        const cur = queue.items[head];
        const acc_a = policy.accepting[cur.a];
        const acc_b = binder.accepting[cur.b];
        if (acc_a != acc_b) {
            var rev: std.ArrayList(u8) = .empty;
            defer rev.deinit(allocator);
            var idx: ?usize = head;
            while (idx) |i| {
                const n = queue.items[i];
                if (n.parent != null) {
                    try rev.append(allocator, n.byte);
                }
                idx = n.parent;
            }
            const witness = try allocator.alloc(u8, rev.items.len);
            for (rev.items, 0..) |ch, i| {
                witness[rev.items.len - 1 - i] = ch;
            }
            return .{
                .equivalent = false,
                .policy_accepted = acc_a,
                .binder_accepted = acc_b,
                .witness = witness,
            };
        }

        for (dfa_mod.preferred_byte_order) |b| {
            const next_a = policy.table[cur.a][b];
            const next_b = binder.table[cur.b][b];
            const key = packPair(next_a, next_b);
            if (!visited.contains(key)) {
                try visited.put(key, {});
                try queue.append(allocator, .{
                    .a = next_a,
                    .b = next_b,
                    .parent = head,
                    .byte = b,
                });
            }
        }
    }

    if (head < queue.items.len) return error.StateLimit;
    return .{
        .equivalent = true,
        .witness = &[_]u8{},
    };
}

pub const NormalizerMismatch = enum {
    none,
    silent_truncation,
    case_fold_collision,
    whitespace_mutation,
    exact_mismatch,
};

/// Classifies whether an identifier evaluated by policy differs from the
/// identifier bound to the session due to truncation, case folding, or trimming.
pub fn classifyIdentifierDrift(
    policy_ident: []const u8,
    binder_ident: []const u8,
    max_bound_len: usize,
) NormalizerMismatch {
    if (std.mem.eql(u8, policy_ident, binder_ident)) return .none;
    if (policy_ident.len > max_bound_len and
        std.mem.eql(u8, policy_ident[0..max_bound_len], binder_ident))
    {
        return .silent_truncation;
    }
    const trimmed_p = std.mem.trim(u8, policy_ident, " \t\r\n");
    const trimmed_b = std.mem.trim(u8, binder_ident, " \t\r\n");
    if (std.mem.eql(u8, trimmed_p, trimmed_b)) return .whitespace_mutation;
    if (std.ascii.eqlIgnoreCase(policy_ident, binder_ident)) return .case_fold_collision;
    return .exact_mismatch;
}

test "findDivergence reports equivalent DFAs" {
    const a = comptime Dfa.compile("^alice$");
    const b = comptime Dfa.compile("^alice$");
    var res = try findDivergence(std.testing.allocator, &a, &b, 1024);
    defer res.deinit(std.testing.allocator);
    try std.testing.expect(res.equivalent);
    try std.testing.expectEqual(@as(usize, 0), res.witness.len);
}

test "findDivergence finds shortest witness for policy vs binder mismatch" {
    // Policy allows lowercase "admin", binder also accepts "Admin".
    const policy = comptime Dfa.compile("^admin$");
    const binder = comptime Dfa.compile("^[aA]dmin$");
    var res = try findDivergence(std.testing.allocator, &policy, &binder, 4096);
    defer res.deinit(std.testing.allocator);
    try std.testing.expect(!res.equivalent);
    try std.testing.expect(!res.policy_accepted);
    try std.testing.expect(res.binder_accepted);
    try std.testing.expectEqualStrings("Admin", res.witness);
}

test "classifyIdentifierDrift detects truncation, case folding, and whitespace" {
    const long_user = "alice_readonly_account_with_extra_suffix";
    try std.testing.expectEqual(
        NormalizerMismatch.silent_truncation,
        classifyIdentifierDrift(long_user, long_user[0..16], 16),
    );
    try std.testing.expectEqual(
        NormalizerMismatch.case_fold_collision,
        classifyIdentifierDrift("Admin", "admin", 63),
    );
    try std.testing.expectEqual(
        NormalizerMismatch.whitespace_mutation,
        classifyIdentifierDrift("alice ", "alice", 63),
    );
    try std.testing.expectEqual(
        NormalizerMismatch.none,
        classifyIdentifierDrift("alice", "alice", 63),
    );
}

test "findDivergence reports an unfinished search instead of equivalence" {
    const a = comptime Dfa.compile("^admin$");
    const b = comptime Dfa.compile("^admix$");
    try std.testing.expectError(error.StateLimit, findDivergence(std.testing.allocator, &a, &b, 2));
    var res = try findDivergence(std.testing.allocator, &a, &b, 4096);
    defer res.deinit(std.testing.allocator);
    try std.testing.expect(!res.equivalent);
    try std.testing.expectEqual(@as(usize, 5), res.witness.len);
}

test "findDivergence prefers a printable witness and frees everything when memory runs out" {
    const policy = try Dfa.compileWithOptions("^admin", .{ .search = true });
    const binder = try Dfa.compileWithOptions("admin", .{ .search = true });
    var res = try findDivergence(std.testing.allocator, &policy, &binder, 65536);
    defer res.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("aadmin", res.witness);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, a: *const Dfa, b: *const Dfa) !void {
            var r = try findDivergence(gpa, a, b, 65536);
            r.deinit(gpa);
        }
    }.run, .{ &policy, &binder });
}
