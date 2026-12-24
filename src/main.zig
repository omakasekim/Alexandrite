const std = @import("std");
pub const compiler = @import("compiler.zig");
pub const dfa = @import("dfa.zig");
pub const lexer = @import("lexer.zig");
pub const parser_diff = @import("parser_diff.zig");
pub const wasm = @import("wasm.zig");

const Dfa = dfa.Dfa;
const Span = dfa.Span;
const CompileOptions = compiler.CompileOptions;
const VERSION = "0.7.0";

pub fn main(init: std.process.Init) !void {
    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    var stderr_buf: [2048]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writerStreaming(init.io, &stderr_buf);
    const stderr = &stderr_writer.interface;

    var args = init.minimal.args.iterate();
    _ = args.next(); // skip program name

    const cmd = args.next() orelse {
        try printUsage(stdout);
        try stdout.flush();
        return;
    };

    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "help")) {
        try printUsage(stdout);
        try stdout.flush();
        return;
    } else if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V") or std.mem.eql(u8, cmd, "version")) {
        try stdout.print("alexandrite {s}\n", .{VERSION});
        try stdout.flush();
        return;
    }

    const Command = enum { match, find, dump, equiv, subset, disjoint, diff, lex, bench };
    const command = std.meta.stringToEnum(Command, cmd) orelse {
        try stderr.print("Error: unknown subcommand '{s}'\n\n", .{cmd});
        try printUsage(stderr);
        try stderr.flush();
        std.process.exit(2);
    };
    const gpa = std.heap.page_allocator;
    const verdict: anyerror!bool = switch (command) {
        .match => cmdMatch(gpa, init.io, &args, stdout, stderr),
        .find => cmdFind(gpa, init.io, &args, stdout, stderr),
        .dump => cmdDump(&args, stdout, stderr),
        .equiv => cmdCompare(.equiv, &args, stdout, stderr),
        .subset => cmdCompare(.subset, &args, stdout, stderr),
        .disjoint => cmdCompare(.disjoint, &args, stdout, stderr),
        .diff => cmdDiff(gpa, &args, stdout, stderr),
        .lex => cmdLex(gpa, init.io, &args, stdout, stderr),
        .bench => cmdBench(&args, init.io, stdout, stderr),
    };
    // 0: yes, 1: no (no match, not equivalent, ...), 2: the question was not answered.
    const code: u8 = if (verdict) |yes| @intFromBool(!yes) else |err| blk: {
        if (err != error.Reported) try stderr.print("Error: {t}\n", .{err});
        break :blk 2;
    };
    stdout.flush() catch |err| {
        try stderr.print("Error: cannot write output: {t}\n", .{stdout_writer.err orelse err});
        try stderr.flush();
        std.process.exit(2);
    };
    try stderr.flush();
    if (code != 0) std.process.exit(code);
}

const Flag = enum { json, all, dot, no_minimize, ignore_case, dotall, search, file };

const Arguments = struct {
    json: bool = false,
    all: bool = false,
    dot: bool = false,
    file: ?[]const u8 = null,
    options: CompileOptions = .{},
    positional: [2][]const u8 = undefined,
    count: usize = 0,
};

/// Reads the options in `allowed` and at most `max` other arguments. Anything
/// that is not a known option is a positional argument, since patterns may
/// start with '-'; after `--` everything is. Fails with `error.Reported` once
/// the message is on stderr.
fn parseArguments(args: anytype, stderr: *std.Io.Writer, comptime usage: []const u8, allowed: []const Flag, max: usize) !Arguments {
    const names = [_]struct { []const u8, Flag }{
        .{ "--json", .json },     .{ "--all", .all },                 .{ "--dot", .dot }, .{ "--no-minimize", .no_minimize },
        .{ "-i", .ignore_case },  .{ "--ignore-case", .ignore_case }, .{ "-s", .dotall }, .{ "--dotall", .dotall },
        .{ "--search", .search }, .{ "--file", .file },
    };
    var out = Arguments{};
    var only_positional = false;
    next_arg: while (args.next()) |arg| {
        if (!only_positional) {
            if (std.mem.eql(u8, arg, "--")) {
                only_positional = true;
                continue;
            }
            for (names) |entry| {
                if (!std.mem.eql(u8, arg, entry[0]) or std.mem.indexOfScalar(Flag, allowed, entry[1]) == null) continue;
                switch (entry[1]) {
                    .json => out.json = true,
                    .all => out.all = true,
                    .dot => out.dot = true,
                    .no_minimize => out.options.minimize = false,
                    .ignore_case => out.options.case_insensitive = true,
                    .dotall => out.options.dot_matches_newline = true,
                    .search => out.options.search = true,
                    .file => out.file = args.next() orelse {
                        try stderr.writeAll("Error: --file needs a path ('-' for standard input)\n");
                        return error.Reported;
                    },
                }
                continue :next_arg;
            }
        }
        if (out.count == max) {
            try stderr.print("Error: unexpected argument '{s}'\nusage: alexandrite " ++ usage ++ "\n", .{arg});
            return error.Reported;
        }
        out.positional[out.count] = arg;
        out.count += 1;
    }
    const want = if (out.file != null) max - 1 else max;
    if (out.count != want) {
        try stderr.writeAll("Error: usage: alexandrite " ++ usage ++ "\n");
        return error.Reported;
    }
    return out;
}

fn compilePattern(stderr: *std.Io.Writer, label: []const u8, pattern: []const u8, options: CompileOptions) !Dfa {
    var diagnostic: compiler.Diagnostic = .{};
    return Dfa.compileDiagnosed(pattern, options, &diagnostic) catch |err| {
        try stderr.print("Compile error for {s} '{s}'", .{ label, pattern });
        if (diagnostic.offset) |at| try stderr.print(" at byte {d}", .{at});
        try stderr.print(": {t}\n", .{err});
        return error.Reported;
    };
}

/// The text to work on: the last positional argument, or the file of `--file`.
fn readText(gpa: std.mem.Allocator, io: std.Io, a: *const Arguments, index: usize, stderr: *std.Io.Writer) ![]const u8 {
    const path = a.file orelse return a.positional[index];
    const limit: std.Io.Limit = .limited(1 << 30);
    const result = if (std.mem.eql(u8, path, "-")) stdin: {
        var buf: [4096]u8 = undefined;
        var reader = std.Io.File.stdin().readerStreaming(io, &buf);
        break :stdin reader.interface.allocRemaining(gpa, limit);
    } else std.Io.Dir.cwd().readFileAlloc(io, path, gpa, limit);
    return result catch |err| {
        try stderr.print("Error: cannot read '{s}': {t}\n", .{ path, err });
        return error.Reported;
    };
}

fn cmdMatch(gpa: std.mem.Allocator, io: std.Io, args: anytype, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !bool {
    const a = try parseArguments(args, stderr, "match [--json] [-i] [-s] <pattern> (<text> | --file <path>)", &.{ .json, .ignore_case, .dotall, .file }, 2);
    const pattern = a.positional[0];
    const d = try compilePattern(stderr, "pattern", pattern, a.options);
    const text = try readText(gpa, io, &a, 1, stderr);

    const matched = d.matches(text);
    if (a.json) {
        try stdout.writeAll("{\"matched\":");
        try stdout.print("{},\"states\":{d},\"equiv_classes\":{d},\"pattern\":", .{
            matched,
            d.num_states,
            d.equivClassCount(),
        });
        try writeJsonString(stdout, pattern);
        try stdout.writeAll("}\n");
    } else if (matched) {
        try stdout.print("MATCH: text matches pattern '{s}' (states: {d})\n", .{ pattern, d.num_states });
    } else {
        try stdout.print("NO MATCH: text does not match pattern '{s}' (states: {d})\n", .{ pattern, d.num_states });
    }
    return matched;
}

fn cmdFind(gpa: std.mem.Allocator, io: std.Io, args: anytype, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !bool {
    const a = try parseArguments(args, stderr, "find [--all] [--json] [-i] [-s] <pattern> (<text> | --file <path>)", &.{ .json, .all, .ignore_case, .dotall, .file }, 2);
    const json_mode = a.json;
    const d = try compilePattern(stderr, "pattern", a.positional[0], a.options);
    const text = try readText(gpa, io, &a, 1, stderr);

    if (a.all) {
        // One linear pass to count, one to collect (matchIterator would
        // re-read the input after every match).
        const total = d.scanCount(text);
        const spans = try gpa.alloc(Span, total);
        defer gpa.free(spans);
        const written = d.findAll(text, spans);
        std.debug.assert(written == total);
        if (json_mode) {
            try stdout.print("{{\"count\":{d},\"matches\":[", .{total});
            for (spans, 0..) |span, i| {
                if (i > 0) try stdout.writeByte(',');
                try stdout.print("{{\"start\":{d},\"end\":{d},\"text\":", .{ span.start, span.end });
                try writeJsonString(stdout, text[span.start..span.end]);
                try stdout.writeByte('}');
            }
            try stdout.writeAll("]}\n");
        } else {
            for (spans, 1..) |span, count| {
                try stdout.print("MATCH #{d} at [{d}..{d}]: '{s}'\n", .{
                    count,
                    span.start,
                    span.end,
                    text[span.start..span.end],
                });
            }
            if (total == 0) {
                try stdout.writeAll("NOT FOUND\n");
            }
        }
        return total > 0;
    } else {
        const span_opt = d.find(text);
        if (json_mode) {
            if (span_opt) |span| {
                try stdout.print("{{\"found\":true,\"start\":{d},\"end\":{d},\"text\":", .{ span.start, span.end });
                try writeJsonString(stdout, text[span.start..span.end]);
                try stdout.writeAll("}\n");
            } else {
                try stdout.writeAll("{\"found\":false}\n");
            }
        } else if (span_opt) |span| {
            try stdout.print("FOUND at [{d}..{d}]: '{s}'\n", .{ span.start, span.end, text[span.start..span.end] });
        } else {
            try stdout.writeAll("NOT FOUND\n");
        }
        return span_opt != null;
    }
}

fn cmdDump(args: anytype, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !bool {
    const Mode = enum { text, dot, json };
    const a = try parseArguments(args, stderr, "dump [--dot|--json] [--no-minimize] [--search] [-i] [-s] <pattern>", &.{ .json, .dot, .no_minimize, .search, .ignore_case, .dotall }, 1);
    if (a.json and a.dot) {
        try stderr.writeAll("Error: --dot and --json exclude each other\n");
        return error.Reported;
    }
    const mode: Mode = if (a.dot) .dot else if (a.json) .json else .text;
    const pattern = a.positional[0];
    const opts = a.options;
    const d = try compilePattern(stderr, "pattern", pattern, opts);

    switch (mode) {
        .dot => try d.toDot(stdout),
        .json => try d.toJson(stdout),
        .text => {
            try stdout.print("DFA for pattern: '{s}'\n", .{pattern});
            try stdout.print("Total States: {d} (minimized: {})\n", .{ d.num_states, opts.minimize });
            try stdout.print("Byte Equivalence Classes: {d}\n", .{d.equivClassCount()});
            try stdout.print("Anchors: start={}, end={}\n", .{ d.anchored_start, d.anchored_end });
            try stdout.print("Language: empty={}, finite={}\n", .{ d.isEmptyLanguage(), d.isFiniteLanguage() });
            try stdout.writeAll("Accepting States: ");
            for (0..d.num_states) |s| {
                if (d.accepting[s]) {
                    try stdout.print("{d} ", .{s});
                }
            }
            try stdout.writeByte('\n');

            try stdout.writeAll("Transitions:\n");
            for (1..d.num_states) |s| {
                var seen: [dfa.MAX_STATES]bool = @splat(false);
                for (0..256) |b| {
                    const t = d.table[s][b];
                    if (t == dfa.DEAD_STATE or seen[t]) continue;
                    seen[t] = true;
                    try stdout.print("  s{d} -> s{d} on [", .{ s, t });
                    var first = true;
                    var ch: usize = 0;
                    while (ch < 256) {
                        if (d.table[s][ch] != t) {
                            ch += 1;
                            continue;
                        }
                        const lo = ch;
                        while (ch + 1 < 256 and d.table[s][ch + 1] == t) ch += 1;
                        const hi = ch;
                        if (!first) try stdout.writeAll(", ");
                        first = false;
                        try writeDisplayByte(stdout, @intCast(lo));
                        if (hi > lo) {
                            try stdout.writeByte('-');
                            try writeDisplayByte(stdout, @intCast(hi));
                        }
                        ch += 1;
                    }
                    try stdout.writeAll("]\n");
                }
            }
        },
    }
    return true;
}

const Comparison = enum { equiv, subset, disjoint };

/// Without --search, patterns are compared as full matches, where `^` and `$`
/// change nothing. Someone comparing patterns that are used for searching
/// would read the answer wrongly, so say it whenever it matters.
fn warnAboutAnchors(stderr: *std.Io.Writer, options: CompileOptions, a: *const Dfa, b: *const Dfa) !void {
    if (options.search or (a.anchored_start == b.anchored_start and a.anchored_end == b.anchored_end)) return;
    try stderr.writeAll("Note: only full matches are compared, so '^' and '$' make no difference; use --search to compare what each pattern finds inside a text\n");
}

fn cmdCompare(comptime kind: Comparison, args: anytype, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !bool {
    const a = try parseArguments(args, stderr, @tagName(kind) ++ " [--json] [--search] [-i] [-s] <pattern1> <pattern2>", &.{ .json, .search, .ignore_case, .dotall }, 2);
    const p1 = a.positional[0];
    const p2 = a.positional[1];
    const d1 = try compilePattern(stderr, "pattern 1", p1, a.options);
    const d2 = try compilePattern(stderr, "pattern 2", p2, a.options);
    try warnAboutAnchors(stderr, a.options, &d1, &d2);

    // A shortest witness visits every pair of states at most once.
    var witness_buf: [dfa.MAX_STATES * dfa.MAX_STATES]u8 = undefined;
    const witness = try switch (kind) {
        .equiv => d1.findCounterexample(&d2, &witness_buf),
        .subset => d1.findSubsetCounterexample(&d2, &witness_buf),
        .disjoint => d1.findCommonWitness(&d2, &witness_buf),
    };
    const holds = witness == null;

    if (a.json) {
        const key = switch (kind) {
            .equiv => "equivalent",
            .subset => "subset",
            .disjoint => "disjoint",
        };
        try stdout.print("{{\"{s}\":{},\"states_a\":{d},\"states_b\":{d}", .{ key, holds, d1.num_states, d2.num_states });
        if (witness) |w| {
            try writeJsonWitness(stdout, if (kind == .disjoint) "witness" else "counterexample", w);
            if (kind == .equiv) try stdout.print(",\"accepted_by_a\":{},\"accepted_by_b\":{}", .{ d1.matches(w), d2.matches(w) });
        }
        try stdout.writeAll("}\n");
        return holds;
    }
    if (holds) {
        switch (kind) {
            .equiv => try stdout.print("EQUIVALENT: L('{s}') == L('{s}') (minimal states: {d}, {d})\n", .{ p1, p2, d1.num_states, d2.num_states }),
            .subset => try stdout.print("SUBSET: L('{s}') <= L('{s}')\n", .{ p1, p2 }),
            .disjoint => try stdout.print("DISJOINT: L('{s}') & L('{s}') == empty\n", .{ p1, p2 }),
        }
        return true;
    }
    const w = witness.?;
    switch (kind) {
        .equiv => try stdout.print("NOT EQUIVALENT: L('{s}') != L('{s}')\nShortest counterexample: \"", .{ p1, p2 }),
        .subset => try stdout.print("NOT SUBSET: L('{s}') is not contained in L('{s}')\nShortest counterexample: \"", .{ p1, p2 }),
        .disjoint => try stdout.print("OVERLAPPING: L('{s}') & L('{s}') != empty\nShortest shared string: \"", .{ p1, p2 }),
    }
    for (w) |b| try writeDisplayByte(stdout, b);
    try stdout.print("\" (len={d}", .{w.len});
    if (kind == .equiv) try stdout.print("; pattern1={}, pattern2={}", .{ d1.matches(w), d2.matches(w) });
    try stdout.writeAll(")\n");
    return false;
}

fn cmdLex(gpa: std.mem.Allocator, io: std.Io, args: anytype, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !bool {
    const a = try parseArguments(args, stderr, "lex [--json] (<source> | --file <path>)", &.{ .json, .file }, 1);
    const json_mode = a.json;
    const input = try readText(gpa, io, &a, 0, stderr);

    const cl = &lexer.default_code_lexer;
    var it = cl.iterator(input);

    if (json_mode) {
        try stdout.print("{{\"lexer_states\":{d},\"tokens\":[", .{cl.num_states});
        var first = true;
        while (it.next()) |tok| {
            if (!first) try stdout.writeByte(',');
            first = false;
            try stdout.print("{{\"type\":\"{s}\",\"line\":{d},\"column\":{d},\"start\":{d},\"end\":{d},\"lexeme\":", .{
                @tagName(tok.token_type),
                tok.line,
                tok.column,
                tok.start,
                tok.end,
            });
            try writeJsonString(stdout, tok.lexeme(input));
            try stdout.writeByte('}');
        }
        try stdout.writeAll("]}\n");
    } else {
        try stdout.print("Compiled single-pass lexer DFA ({d} minimal states):\n", .{cl.num_states});
        while (it.next()) |tok| {
            try stdout.print("  {d}:{d}\t[{d}..{d}]\t{s}\t", .{
                tok.line,
                tok.column,
                tok.start,
                tok.end,
                @tagName(tok.token_type),
            });
            try writeJsonString(stdout, tok.lexeme(input));
            try stdout.writeByte('\n');
        }
    }
    return true;
}

const BenchResult = struct {
    name: []const u8,
    states: u16,
    units: usize,
    elapsed_ms: f64,
    mb_per_sec: f64,
};

fn runDfaBench(
    io: std.Io,
    name: []const u8,
    d: *const Dfa,
    sample: []const u8,
    iterations: usize,
) BenchResult {
    var matches: usize = 0;
    const ts_start = std.Io.Clock.Timestamp.now(io, .awake);
    for (0..iterations) |_| {
        if (d.find(sample)) |span| {
            matches +%= span.end - span.start;
        }
    }
    const ts_end = std.Io.Clock.Timestamp.now(io, .awake);
    const elapsed_ns = @max(@as(i96, 1), ts_start.durationTo(ts_end).raw.nanoseconds);
    const elapsed_sec = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;
    const total_bytes: f64 = @floatFromInt(sample.len * iterations);

    return .{
        .name = name,
        .states = d.num_states,
        .units = matches,
        .elapsed_ms = elapsed_sec * 1000.0,
        .mb_per_sec = (total_bytes / (1024.0 * 1024.0)) / elapsed_sec,
    };
}

fn runLexerBench(
    io: std.Io,
    name: []const u8,
    cl: *const lexer.CompiledLexer,
    sample: []const u8,
    iterations: usize,
) BenchResult {
    var tokens: usize = 0;
    const ts_start = std.Io.Clock.Timestamp.now(io, .awake);
    for (0..iterations) |_| {
        tokens +%= cl.countTokens(sample);
    }
    const ts_end = std.Io.Clock.Timestamp.now(io, .awake);
    const elapsed_ns = @max(@as(i96, 1), ts_start.durationTo(ts_end).raw.nanoseconds);
    const elapsed_sec = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;
    const total_bytes: f64 = @floatFromInt(sample.len * iterations);

    return .{
        .name = name,
        .states = cl.num_states,
        .units = tokens,
        .elapsed_ms = elapsed_sec * 1000.0,
        .mb_per_sec = (total_bytes / (1024.0 * 1024.0)) / elapsed_sec,
    };
}

fn cmdBench(args: anytype, io: std.Io, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !bool {
    const json_mode = (try parseArguments(args, stderr, "bench [--json]", &.{.json}, 0)).json;

    const ssn_dfa = comptime Dfa.compile("\\d{3}-\\d{2}-\\d{4}");
    const http_dfa = comptime Dfa.compile("(?:GET|POST|PUT|DELETE|PATCH) /api/v\\d+/[a-z0-9_-]+");
    const log_dfa = comptime Dfa.compile("(?i)(?:error|warn|fatal): [a-z0-9_]+");

    const ssn_sample = "2026-11-08 12:00:00 [AUDIT] user_id=9876 ssn=123-45-6789 event=login_success\n";
    const http_sample = "10.0.0.42 - - \"POST /api/v2/audit_records HTTP/1.1\" 201 512\n";
    const log_sample = "2026-11-08T12:01:22Z [worker-7] ERROR: connection_timeout retry=3\n";
    const lex_sample = "pub fn compute(x, y) -> 42.5 { const z = x + y; if z >= 10 return z; }\n";

    const iterations: usize = 100_000;
    const results = [_]BenchResult{
        runDfaBench(io, "ssn_pii_scanner", &ssn_dfa, ssn_sample, iterations),
        runDfaBench(io, "http_route_scanner", &http_dfa, http_sample, iterations),
        runDfaBench(io, "case_insensitive_log", &log_dfa, log_sample, iterations),
        runLexerBench(io, "single_pass_code_lexer", &lexer.default_code_lexer, lex_sample, iterations),
    };

    if (json_mode) {
        try stdout.print("{{\"iterations\":{d},\"benchmarks\":[", .{iterations});
        for (results, 0..) |r, i| {
            if (i > 0) try stdout.writeByte(',');
            try stdout.print("{{\"name\":\"{s}\",\"states\":{d},\"units\":{d},\"elapsed_ms\":{d:.2},\"mb_per_sec\":{d:.2}}}", .{
                r.name,
                r.states,
                r.units,
                r.elapsed_ms,
                r.mb_per_sec,
            });
        }
        try stdout.writeAll("]}\n");
    } else {
        try stdout.print("Benchmarking comptime-compiled zero-allocation DFAs ({d} iterations each):\n", .{iterations});
        for (results) |r| {
            try stdout.print("  {s:<24} states={d:<3} elapsed={d:>7.2} ms  throughput={d:>8.2} MB/s\n", .{
                r.name,
                r.states,
                r.elapsed_ms,
                r.mb_per_sec,
            });
        }
    }
    return true;
}

fn writeDisplayByte(writer: *std.Io.Writer, b: u8) !void {
    switch (b) {
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0x20...0x7e => try writer.writeByte(b),
        else => {
            const hex = "0123456789abcdef";
            try writer.writeAll("\\x");
            try writer.writeByte(hex[b >> 4]);
            try writer.writeByte(hex[b & 0x0f]);
        },
    }
}

/// Valid UTF-8 is written as it is. A byte that is not part of any becomes
/// \u00XX with its value.
fn writeJsonString(writer: *std.Io.Writer, bytes: []const u8) !void {
    try writer.writeByte('"');
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b >= 0x80) {
            const len = std.unicode.utf8ByteSequenceLength(b) catch 1;
            if (len > 1 and i + len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i..][0..len])) {
                try writer.writeAll(bytes[i..][0..len]);
                i += len;
                continue;
            }
        }
        switch (b) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x20...0x21, 0x23...0x5b, 0x5d...0x7e => try writer.writeByte(b),
            else => try writer.print("\\u{x:0>4}", .{b}),
        }
        i += 1;
    }
    try writer.writeByte('"');
}

/// `,"name":"..."`, and for bytes that JSON cannot carry also `,"name_hex":"..."`.
fn writeJsonWitness(writer: *std.Io.Writer, name: []const u8, w: []const u8) !void {
    try writer.print(",\"{s}\":", .{name});
    try writeJsonString(writer, w);
    if (!std.unicode.utf8ValidateSlice(w)) try writer.print(",\"{s}_hex\":\"{x}\"", .{ name, w });
}

test "JSON strings keep UTF-8 and mark other bytes" {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJsonString(&w, "\u{e9}\u{1f600}\xff\xc3\"\\\x01\n");
    try std.testing.expectEqualStrings("\"\u{e9}\u{1f600}\\u00ff\\u00c3\\\"\\\\\\u0001\\n\"", w.buffered());
    w = std.Io.Writer.fixed(&buf);
    try writeJsonWitness(&w, "w", "a\xff");
    try std.testing.expectEqualStrings(",\"w\":\"a\\u00ff\",\"w_hex\":\"61ff\"", w.buffered());
}

const TestArgs = struct {
    items: []const []const u8,
    fn next(self: *TestArgs) ?[]const u8 {
        if (self.items.len == 0) return null;
        defer self.items = self.items[1..];
        return self.items[0];
    }
};

fn testCompare(comptime kind: Comparison, items: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !bool {
    var args = TestArgs{ .items = items };
    return cmdCompare(kind, &args, out, err);
}

test "comparisons answer with their verdict, a witness and an anchor note" {
    var out_buf: [32768]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    var err = std.Io.Writer.fixed(&err_buf);
    try std.testing.expect(try testCompare(.equiv, &.{ "^admin", "admin" }, &out, &err));
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "--search") != null);
    err = std.Io.Writer.fixed(&err_buf);
    try std.testing.expect(!try testCompare(.equiv, &.{ "--search", "^admin", "admin" }, &out, &err));
    try std.testing.expectEqual(@as(usize, 0), err.buffered().len);
    // The shortest shared string has 61 * 59 bytes.
    out = std.Io.Writer.fixed(&out_buf);
    try std.testing.expect(!try testCompare(.disjoint, &.{ "(a{61})+", "(a{59})+" }, &out, &err));
    try std.testing.expect(std.mem.endsWith(u8, out.buffered(), "\" (len=3599)\n"));
    // Too many or too few arguments, and patterns that look like options.
    try std.testing.expectError(error.Reported, testCompare(.subset, &.{ "a", "b", "c" }, &out, &err));
    try std.testing.expectError(error.Reported, testCompare(.subset, &.{"a"}, &out, &err));
    try std.testing.expect(try testCompare(.subset, &.{ "--", "-i", "-[is]" }, &out, &err));
}

fn printUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Alexandrite: Compile-Time & Runtime DFA Regular Expression and Lexer Engine
        \\
        \\Usage:
        \\  alexandrite match [--json] [-i] [-s] <pattern> (<text> | --file <path>)
        \\  alexandrite find [--all] [--json] [-i] [-s] <pattern> (<text> | --file <path>)
        \\  alexandrite dump [--dot|--json] [--no-minimize] [--search] [-i] [-s] <pattern>
        \\  alexandrite equiv [--json] [--search] [-i] [-s] <pattern1> <pattern2>
        \\  alexandrite subset [--json] [--search] [-i] [-s] <pattern1> <pattern2>
        \\  alexandrite disjoint [--json] [--search] [-i] [-s] <pattern1> <pattern2>
        \\  alexandrite diff [--json] [--search] [-i] [-s] <policy-pattern> <binder-pattern>
        \\  alexandrite lex [--json] (<source> | --file <path>)
        \\  alexandrite bench [--json]
        \\  alexandrite --version
        \\  alexandrite --help
        \\
        \\Options:
        \\  --file <path>   Read the text from a file ('-' for standard input)
        \\  --search        Compare what the patterns find inside a text, not full matches
        \\  -i, -s          Ignore ASCII case; let '.' match a newline
        \\  --              End of options (for patterns such as -i)
        \\
        \\Exit codes: 0 yes, 1 no (no match, not equivalent, ...), 2 error.
        \\
    );
}

test {
    _ = @import("compiler.zig");
    _ = @import("dfa.zig");
    _ = @import("lexer.zig");
    _ = @import("parser_diff.zig");
    _ = @import("wasm.zig");
}

test "v0.3.0 language inclusion, disjointness, and shortest witness" {
    const digits = try Dfa.compileWithOptions("[0-9]+", .{});
    const alnum = try Dfa.compileWithOptions("[a-z0-9]+", .{});
    const letters = try Dfa.compileWithOptions("[a-z]+", .{});
    const ab_plus = try Dfa.compileWithOptions("a+b+", .{});

    try std.testing.expect(digits.isSubsetOf(&alnum));
    try std.testing.expect(!alnum.isSubsetOf(&digits));

    var buf: [64]u8 = undefined;
    const sub_w = (try alnum.findSubsetCounterexample(&digits, &buf)).?;
    try std.testing.expect(alnum.matches(sub_w));
    try std.testing.expect(!digits.matches(sub_w));

    try std.testing.expect(digits.isDisjointFrom(&letters));
    try std.testing.expect(!alnum.isDisjointFrom(&letters));
    const common = (try alnum.findCommonWitness(&letters, &buf)).?;
    try std.testing.expect(alnum.matches(common) and letters.matches(common));

    const shortest = (try ab_plus.shortestAccepted(&buf)).?;
    try std.testing.expectEqualStrings("ab", shortest);
}

fn cmdDiff(gpa: std.mem.Allocator, args: anytype, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !bool {
    const a = try parseArguments(args, stderr, "diff [--json] [--search] [-i] [-s] <policy-pattern> <binder-pattern>", &.{ .json, .search, .ignore_case, .dotall }, 2);
    const policy = try compilePattern(stderr, "policy pattern", a.positional[0], a.options);
    const binder = try compilePattern(stderr, "binder pattern", a.positional[1], a.options);
    try warnAboutAnchors(stderr, a.options, &policy, &binder);

    var res = parser_diff.findDivergence(gpa, &policy, &binder, 65536) catch |err| {
        try stderr.print("Error comparing patterns: {t}\n", .{err});
        return error.Reported;
    };
    defer res.deinit(gpa);

    if (a.json) {
        try stdout.print("{{\"equivalent\":{},\"policy_accepted\":{},\"binder_accepted\":{}", .{
            res.equivalent,
            res.policy_accepted,
            res.binder_accepted,
        });
        try writeJsonWitness(stdout, "witness", res.witness);
        try stdout.writeAll("}\n");
    } else if (res.equivalent) {
        try stdout.writeAll("EQUIVALENT\n");
    } else {
        try stdout.print("DIVERGENT policy={} binder={} witness=", .{ res.policy_accepted, res.binder_accepted });
        for (res.witness) |b| {
            if (b >= 0x20 and b < 0x7f and b != '\\') {
                try stdout.writeByte(b);
            } else {
                try stdout.print("\\x{x:0>2}", .{b});
            }
        }
        try stdout.writeByte('\n');
    }
    return res.equivalent;
}
