# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.7.0] - 2026-12-24

### Fixed
- `\b`, `\A`, `\1`, `\p{..}`, `\u....`, octal escapes and `[[:alpha:]]` were silently read as plain characters, so a pattern such as `\bSSN\b` compiled and never matched. They are now rejected with the new `CompileError` `UnsupportedSyntax` (WASM error code 16).
- A quantifier after a non-ASCII character repeated only its last byte. The whole UTF-8 character is now repeated; such characters inside `[...]`, which matched single bytes of them, are rejected.
- `equiv`, `subset`, `disjoint` and `diff` ignore `^` and `$` without saying so, and called `^admin` and `admin` equivalent. They now print a note when the anchors differ and have `--search` to compare search behaviour (`CompileOptions.search` in the library).
- `subset` and `disjoint` left out the promised witness when it was longer than 512 bytes.
- The README said that compile errors carry a byte offset; now they do (`Dfa.compileDiagnosed`, `Diagnostic`), and the CLI prints it.
- `CompiledLexer` took quadratic time on input such as a long run of unclosed quotes (120 KB: 6.75 s, now 0.015 s). Short tokens are scanned about a third slower in exchange.
- JSON output turned every non-ASCII character into its Latin-1 bytes (`é` became `Ã©`).
- Surplus arguments were ignored.

### Changed
- Exit codes: 0 yes, 1 no, 2 error. `match`, `find`, `equiv`, `subset` and `disjoint` exited with 0 whatever the answer, and errors with 1.
- `diff` prefers printable witnesses, as the other commands do.

### Added
- `--file <path>` (`-` for standard input) for `match`, `find` and `lex`; `--` to end the options; `-i` and `-s` for `diff`.
- Property tests for search DFAs and for the lexer against rescanning, and an allocation failure test for `diff`.

## [0.6.0] - 2026-12-22

### Changed
- `Dfa.scanCount` and `Dfa.findAll` (and so `find --all` and the WASM `scanCount` export) are O(n x states) in total instead of one `find` per match. Per-match iteration re-read everything a search had read past its match end, which is quadratic when every match needs a long look-ahead (`a|a*b` over a run of `a`). They now restart per offset only while the whole scan costs about four transitions per input byte, then finish in a single pass that runs the following searches as deeper levels next to the current one (one thread per DFA state across all levels, no allocation). `a|a*b` over 16 KB of `a`: 59-69 ms -> 0.27-0.31 ms (ReleaseFast, M-series); typical scanners unchanged. Spans are identical to 0.5.0.
- `find --all` collects spans with `scanCount` + `findAll` instead of `matchIterator`. `matchIterator` itself is unchanged (each `next()` is one bounded `find`).
- README cost section describes match iteration cost.

### Added
- Property test: `scanCount`, `findAll` (full and short buffers) and the one-pass scan from offset 0 and from later match ends against per-match iteration, 30 patterns, random inputs up to 600 bytes; linear-time regression test for `a|a*b` over 64 KB.

## [0.5.0] - 2026-12-22

### Changed
- `Dfa.findAt` (and `find`, `findAll`, `scanCount`, the CLI `find` and the WASM find exports) no longer goes quadratic when many offsets start long runs that never match. It restarts per offset while that costs at most about four transitions per input byte, then finishes with a single pass that keeps one live start per DFA state, so a search is O(n x states) at worst and still allocates nothing. `[A-Za-z0-9+/]+={1,2}` over a 16 KB unpadded base64 blob: 61.6 ms -> 0.15 ms (ReleaseFast, M-series). Typical log scanners are unchanged. Spans are identical to 0.4.0.
- README no longer says matching is strict O(n) for every operation; it states the cost of `matches`, `find` and match iteration.

### Added
- Property tests comparing the new search, and the single pass on its own, with the 0.4.0 search over 20 patterns (anchors, empty matches, alternation) and random inputs up to 600 bytes, plus a 64 KB `a*b` regression test.

## [0.4.0] - 2026-12-20

### Added
- `alexandrite diff [--json] <policy-pattern> <binder-pattern>`: compares the pattern a policy check uses with the one a later step uses, and prints a shortest string they disagree on and which side accepts it. `equiv` already compared languages; `diff` adds the two roles and escapes the string.
- Library: `parser_diff.findDivergence`, which fails with `error.StateLimit` when its search limit is reached, and `parser_diff.classifyIdentifierDrift`, which names how two spellings of an identifier differ (cut short, letter case, surrounding spaces).

## [0.3.0] - 2026-11-27

### Added
- Exact regular-language inclusion (`Dfa.isSubsetOf`, `Dfa.findSubsetCounterexample`) and disjointness (`Dfa.isDisjointFrom`, `Dfa.findCommonWitness`) decision procedures plus shortest-accepted witness search (`Dfa.shortestAccepted`), all zero-allocation via product-DFA BFS.
- New CLI commands: `alexandrite subset [--json] [-i] [-s] <p1> <p2>`, `alexandrite disjoint [--json] [-i] [-s] <p1> <p2>`, and `alexandrite --version`.

## [0.2.0] - 2026-11-20

### Added
- Regex syntax: capture-free groups, nested alternation, bounded quantifiers `{m}`, `{m,}`, `{m,n}`, negated and escaped character classes, `^`/`$` anchors, and inline flags `(?i)` and `(?s)`.
- Hopcroft DFA minimization with alphabet equivalence-class compression.
- Language equivalence checking (Hopcroft-Karp union-find) that returns the shortest distinguishing string as a counterexample.
- Empty-language and finite-language decision procedures.
- Structured `CompileError` diagnostics with byte offsets and resource limits on states and pattern depth.
- `CompiledLexer`: comptime single-pass maximal-munch lexer with rule priority, line and column tracking, and rejection of empty-matching rules.
- CLI subcommands `find --all`, `dump --dot|--json`, `equiv`, `lex` and `bench`, all with `--json` output and `-i` / `-s` flags.
- WASM exports for flags-aware compile, multi-match iteration (`find_from`, `scan_count`, `last_match_end`), equivalence class introspection, language emptiness and finiteness, and last-error reporting. All 0.1.0 exports keep their signatures.
- Reusable `alexandrite` Zig module via `src/root.zig`.
- Property tests: minimization preserves the language, and NFA-derived DFAs agree with a brute-force reference over every binary string up to a fixed length.

## [0.1.0] - 2026-11-08

### Added
- Initial release of Alexandrite: Compile-Time & Runtime DFA Regular Expression and Lexer Engine in Zig.
- Compile-time minimal DFA transition matrix construction embedding tables into .rodata.
- Runtime DFA construction for dynamic patterns without heap allocations during matching.
- Lexer engine supporting token rule registration and stream tokenization.
- Freestanding WebAssembly compilation target (wasm32-freestanding) with direct buffer exports.
- Benchmark and validation test suite with sub-100 MB/s scanning throughput.
