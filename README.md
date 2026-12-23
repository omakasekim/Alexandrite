# Alexandrite

Alexandrite is a compile-time and runtime Deterministic Finite Automaton (DFA) regular expression compiler and lexical analyzer engine written in pure Zig.

## Overview

Unlike backtracking regular expression engines that suffer from exponential worst-case time complexity (Regular Expression Denial of Service / ReDoS), Alexandrite compiles regular expression patterns into minimal DFA transition tables. Runtime matching allocates no memory. `matches` is a single O(n) pass; `find` returns the leftmost-longest match in O(n × states) at worst (0.5.0). Iterating all matches with `scanCount`, `findAll` or `find --all` is O(n × states) in total however many matches there are (0.6.0); `matchIterator` still calls `find` once per match, so each `next()` is bounded like `find` but the whole iteration can re-read input.

When evaluated at compile time via Zig `comptime`, the entire transition matrix is embedded directly into the binary's read-only data section (`.rodata`).

## Architecture

- **Comptime Lowering**: Ingests pattern specifications, computes transitions, and lowers the state graph into a static `[MAX_STATES][256]u16` matrix.
- **Zero Heap Matching**: Runtime search requires no stack recursion, no dynamic buffers, and no backtracking. State progression is a single array index lookup (`state = table[state][byte]`).
- **Freestanding WebAssembly**: Compiles out-of-the-box to `wasm32-freestanding` (< 70 KB) with exported memory buffers for interactive browser execution.
- **Lexer Pipeline**: Built-in multi-rule tokenization engine supporting line and column position tracking.

## Building

```bash
# Run unit test suite
zig build test

# Build native CLI executable and freestanding WASM binary
zig build -Doptimize=ReleaseFast
```

Artifacts are placed in `zig-out/bin/`:
- `alexandrite`: Native command-line utility.
- `alexandrite.wasm`: Freestanding WebAssembly module.

## Usage

### Native CLI

```bash
# Test full string match
./zig-out/bin/alexandrite match "\\d\\d\\d-\\d\\d-\\d\\d\\d\\d" "123-45-6789"

# Find first matching span in text
./zig-out/bin/alexandrite find "\\d\\d\\d-\\d\\d-\\d\\d\\d\\d" "audit record ssn=987-65-4321 logged"

# Dump compiled DFA state transitions
./zig-out/bin/alexandrite dump "GET|POST|DELETE"

# Run internal scanner benchmark
./zig-out/bin/alexandrite bench
```

### 0.2.0 Commands

```bash
# Every non-overlapping match, as JSON
./zig-out/bin/alexandrite find --all --json 'a[0-9]+' 'xa12 a7 b'

# Case-insensitive, bounded repetition
./zig-out/bin/alexandrite match -i 'get|post{1,2}' 'POSTT'

# Graphviz export of the minimized DFA
./zig-out/bin/alexandrite dump --dot '(ab|cd)*e' > dfa.dot

# Language equivalence, inclusion, and disjointness with shortest witnesses
./zig-out/bin/alexandrite equiv '(a|b)*' '(a*b*)*'
./zig-out/bin/alexandrite subset --json '[0-9]+' '[a-z0-9]+'
./zig-out/bin/alexandrite disjoint --json '[0-9]+' '[a-z]+'

# Compare a policy pattern with the one used later; prints a string only one accepts
./zig-out/bin/alexandrite diff '^admin$' '^[aA]dmin$'

# Tokenize a source buffer with the built-in maximal-munch lexer
./zig-out/bin/alexandrite lex --json 'let x = 42;'
```

Supported syntax: literals, `.`, `[...]` and `[^...]` classes with escapes, `|`, `( )` groups, `*`, `+`, `?`, `{m}`, `{m,}`, `{m,n}`, `^`, `$`, and the inline flags `(?i)` (case-insensitive) and `(?s)` (dot matches newline). Invalid patterns and patterns that exceed the state or nesting limits fail with a `CompileError`; `Dfa.compileDiagnosed` also gives the byte offset at which parsing stopped, and the CLI prints it.

Patterns and texts are bytes. A UTF-8 character in a pattern is one unit, so `é+` repeats the whole character, but `.` and `[...]` match a single byte, and characters outside ASCII inside `[...]` are rejected. Syntax that has a meaning in other engines and none here (`\b`, `\A`, `\1`, `\p{..}`, `\u....`, octal escapes, `[[:alpha:]]`) is rejected with `UnsupportedSyntax` instead of being read as plain letters. Escape punctuation freely; write other bytes as `\xNN`.

### Exit Codes and Input

`0` means yes, `1` means no (no match, not found, not equivalent, not a subset, not disjoint, divergent), `2` means the question could not be answered (bad arguments, invalid pattern, unreadable file). `match`, `find` and `lex` take the text as an argument or from `--file <path>` (`-` for standard input, up to 1 GiB). `--` ends the options, for patterns such as `-i`.

### Full Matches and Searches

`equiv`, `subset`, `disjoint` and `diff` compare the strings a pattern matches completely, so `^admin` and `admin` count as equal; a note says so when the anchors differ. If the patterns are used for searching, add `--search` to compare the texts in which each pattern finds something:

```bash
./zig-out/bin/alexandrite diff '^admin' 'admin'            # EQUIVALENT, with a note
./zig-out/bin/alexandrite diff --search '^admin' 'admin'   # DIVERGENT policy=false binder=true witness=aadmin
```

In JSON output valid UTF-8 is kept as it is and any other byte appears as `\u00XX`; a witness with such bytes is also given in hexadecimal (`counterexample_hex`, `witness_hex`).

### Zig Library Integration

```zig
const std = @import("std");
const dfa_mod = @import("alexandrite").dfa;

// Compiled at compile time directly into read-only data section
const ssn_scanner = comptime dfa_mod.Dfa.compile("\\d\\d\\d-\\d\\d-\\d\\d\\d\\d");

pub fn scanAuditLog(line: []const u8) bool {
    return ssn_scanner.find(line) != null;
}
```

## Search Cost (0.5.0, 0.6.0)

Up to 0.4.0, `find` restarted the DFA at every offset, which is quadratic when many offsets start long runs that never match, for example `[A-Za-z0-9+/]+={1,2}` over unpadded base64. `find` still restarts per offset while that stays cheap, and switches to a single pass that tracks every live start (at most one per DFA state) once the restarts have spent about four transitions per input byte. Results are identical to 0.4.0; a property test checks both against the old search.

Match iteration had the same problem one level up. Deciding that a match is the longest can mean reading far past its end (`a|a*b` over `aaaa...` reads to the end of the input to learn that each match is just one `a`), and calling `find` again from the end of each match re-reads all of that, which is quadratic in the number of matches. Since 0.6.0 `scanCount` and `findAll` (and so `find --all` and the WASM `scanCount` export) call the per-offset restart search per match only while the whole scan has spent about four transitions per input byte, then finish in one forward pass that runs the next searches alongside the current one: the search that will start where the current best match ends is kept as a deeper level and is thrown away and restarted whenever that best match changes. A thread in a deeper level that lands in the same DFA state as a thread of a shallower level is dropped, because their futures are identical and the shallower level would discard the deeper one when it accepts, so at most `num_states` threads are alive across all levels and each byte costs O(states). Spans are identical to 0.5.0; a property test checks `scanCount`, `findAll` (including short output buffers) and the one-pass scan from offset 0 and from later match ends against per-match `matchIterator` iteration over 30 patterns and random inputs up to 600 bytes.

Measured on an Apple M-series laptop, ReleaseFast, `find` on 16 KB plus `scanCount` on 4 KB:

| Case | 0.4.0 | 0.5.0 |
| --- | --- | --- |
| `[A-Za-z0-9+/]+={1,2}` over a 16 KB base64 blob with no padding | 61.6 ms | 0.15 ms |
| SSN, HTTP route, log scanners on one log line | 98-153 ns | 91-155 ns (unchanged) |

`scanCount`, ReleaseFast, M-series (machine under load, best of several runs):

| Case | 0.5.0 | 0.6.0 |
| --- | --- | --- |
| `a\|a*b` over 16 KB of `a` (16,384 matches) | 59-69 ms | 0.27-0.31 ms |
| `[a-z]+@` over 16 KB of words (no match) | 61-63 us | 59-64 us |
| `[a-z]+` over 16 KB of words (1,821 matches) | 10.6-13.5 us | 11.1-12.6 us |
| digits, SSN, route scanners over a 3.4 KB log | 3.8-7.2 us | 3.6-6.0 us |

`CompiledLexer` (and the `lex` command) finds the longest token at each position. When a scan reads far past its token, the state it leaves behind is remembered, and later scans that reach the same state stop there, so input such as a long run of unclosed quotes takes time proportional to its length instead of its square (120 KB: 6.75 s before, 0.015 s now, including process start). The bookkeeping costs about a third of the throughput on short tokens. The older `Lexer`, which holds up to eight separate DFAs, still rescans.

## Security & Verification

- `repo_guard.py` checks the repository in CI for secrets and unpinned dependencies.
- No backtracking: search and tokenization cost at most a constant times input length and automaton size, as described above.
- Matching, first match position and longest match length agree with JavaScript's `RegExp` on 34 million random pattern and text pairs (570,000 patterns) through the WebAssembly build.

## License

MIT License. Copyright (c) 2026 Jeong Hoon Kim.
