# Alexandrite

컴파일 타임 DFA 정규식 컴파일러 및 어휘 분석기 (Comptime DFA Regex Compiler & Lexer)

순수 Zig로 작성된 컴파일 타임 및 런타임 결정론적 유한 오토마톤(Deterministic Finite Automaton, DFA) 정규 표현식 컴파일러이자 어휘 분석기(Lexer) 엔진입니다.

[English Documentation](README.md)

## 개요

지수 함수적 최악 시간 복잡도(정규식 서비스 거부 공격 / ReDoS)를 유발하는 기존 백트래킹 정규식 엔진과 달리, Alexandrite는 정규식 패턴을 최소화된 DFA 상태 전이 테이블로 컴파일합니다. 런타임 매칭은 메모리를 할당하지 않습니다. `matches`는 O(n) 단일 패스이고, `find`는 최악의 경우에도 O(n × 상태 수)로 가장 왼쪽-최장 매치를 찾습니다(0.5.0). 모든 매치를 순회하는 `scanCount`, `findAll`, `find --all`은 매치 수와 관계없이 전체 O(n × 상태 수)입니다(0.6.0). `matchIterator`는 여전히 매치마다 `find`를 호출하므로 `next()` 한 번은 `find`처럼 제한되지만 전체 순회는 입력을 다시 읽을 수 있습니다.

Zig의 `comptime`을 통해 컴파일 타임에 평가될 경우, 전체 상태 전이 행렬이 바이너리의 읽기 전용 데이터 섹션(`.rodata`)에 직접 임베딩됩니다.

## 아키텍처

- **컴파일 타임 로우어링 (Comptime Lowering)**: 패턴 정의를 해석하고 상태 전이를 계산하여 정적 `[MAX_STATES][256]u16` 행렬로 상태 그래프를 로우어링합니다.
- **제로 힙 매칭 (Zero Heap Matching)**: 런타임 검색 시 스택 재귀, 동적 버퍼, 백트래킹이 전혀 발생하지 않습니다. 상태 전이는 단순 단일 배열 인덱스 조회(`state = table[state][byte]`)로 완결됩니다.
- **자립형 WebAssembly**: 브라우저 인터랙티브 실행을 위한 메모리 버퍼 인터페이스와 함께 `wasm32-freestanding` (< 70 KB)으로 즉시 컴파일됩니다.
- **어휘 분석 파이프라인 (Lexer Pipeline)**: 라인 및 컬럼 위치 추적을 기본 지원하는 멀티 룰 토큰화 엔진을 내장하고 있습니다.

## 빌드 및 테스트

```bash
# 단위 테스트 스위트 실행
zig build test

# 네이티브 CLI 실행 파일 및 독립형 WASM 바이너리 빌드
zig build -Doptimize=ReleaseFast
```

## 코드 예제

```zig
const dfa_mod = @import("alexandrite");
const ssn_scanner = comptime dfa_mod.Dfa.compile("\\d\\d\\d-\\d\\d-\\d\\d\\d\\d");

pub fn scanAuditLog(line: []const u8) bool {
    return ssn_scanner.find(line) != null;
}
```

## 보안 및 검증

- CI에서 `repo_guard.py`로 비밀 정보와 고정되지 않은 의존성을 검사합니다.
- 유계 실행(bounded execution) 보장: 구조적으로 파국적 백트래킹이 원천 불가능합니다.

## 종료 코드와 비교 방식

- 종료 코드: 0은 예, 1은 아니오(매치 없음, 동치 아님 등), 2는 오류(잘못된 인수나 패턴, 읽을 수 없는 파일)입니다.
- `match`, `find`, `lex`는 `--file <경로>`로 파일을 읽습니다(`-`는 표준 입력).
- `equiv`, `subset`, `disjoint`, `diff`는 전체 매치를 비교하므로 `^`와 `$`가 결과를 바꾸지 않습니다. 검색에 쓰는 패턴이라면 `--search`를 붙이십시오.
- `\b`, `\A`, `\1`, `\p{..}`, `[[:alpha:]]`처럼 이 엔진이 지원하지 않는 문법은 일반 문자로 읽지 않고 `UnsupportedSyntax` 오류로 거부합니다.

## 0.5.0 변경 사항

- `find`가 오프셋마다 DFA를 다시 시작하던 방식(긴 실패 구간에서 O(n²))을 보완했습니다. 재시작 비용이 입력 바이트당 약 4회 전이를 넘으면 살아 있는 모든 시작점을 한 번에 추적하는 단일 패스로 전환합니다. 결과는 0.4.0과 동일합니다.
- 0.6.0: 매치 순회도 선형이 되었습니다. 가장 긴 매치인지 판단하려고 매치 끝 너머를 길게 읽어야 하는 경우(`a|a*b`를 `aaaa...`에 적용) 매치마다 다시 읽던 것을, 다음 검색들을 현재 검색과 함께 한 번의 패스로 진행해 해결했습니다. 16 KB에서 59-69 ms -> 0.27-0.31 ms, 일반 스캐너는 동일하며 결과는 0.5.0과 같습니다.
- 16 KB base64 블롭에서 `[A-Za-z0-9+/]+={1,2}` 검색: 61.6 ms → 0.15 ms. 일반 로그 스캐너 속도는 그대로입니다.

## 0.4.0 변경 사항

- `alexandrite diff <정책 패턴> <바인더 패턴>`: 두 패턴의 판정이 갈리는 가장 짧은 문자열과 어느 쪽이 받아들이는지 출력합니다.

## 0.2.0 변경 사항

- 그룹, 중첩 선택, 범위 반복자 `{m,n}`, 부정 문자 클래스, `^`/`$` 앵커, 인라인 플래그 `(?i)`, `(?s)` 지원
- Hopcroft 최소화와 알파벳 동치 클래스 압축
- 두 정규식의 언어 동치 판정과 최단 반례 문자열 출력 (`alexandrite equiv`)
- 컴파일 타임 최장 일치 렉서(`CompiledLexer`), 위치가 포함된 `CompileError` 진단
- CLI: `find --all`, `dump --dot|--json`, `equiv`, `lex`, `bench` (모두 `--json` 지원)
- WASM: 기존 0.1.0 내보내기를 유지하면서 플래그 컴파일, 다중 매치, 언어 공집합/유한성 판정 추가

## 라이선스

MIT License. Copyright (c) 2026 Jeong Hoon Kim.
