# 계약 테스트

네 개의 래퍼(`agy_run.{ps1,sh}`, `codex_run.{ps1,sh}`)와 탐지 스크립트가 **같은 계약**을 지키는지 검사한다.

```
exit 0  성공 — 요청한 -Out/-o 경로에 비어있지 않은 파일이 실제로 생겼다
exit 2  실행 실패 — 엔진 비정상 종료, 타임아웃, 빈 응답, 검증 토큰 없음
exit 3  사용·환경 오류 — 잘못된 인자, 바이너리 없음, 출력 경로가 부적합
```

기대값은 여기서 새로 정한 것이 아니라 **패키지 자신의 문서에서 가져왔다** — `PROTOCOL.md`의 종료 코드 계약,
성공 판정 규칙(§6), "협업 엔진이 하나도 없음은 오류가 아니다"(§1·§3).

## 실행

```powershell
# Windows PowerShell 5.1
.\tests\contract.ps1              # 전체
.\tests\contract.ps1 -Filter AGY  # 일부만
```
```bash
# Git Bash / POSIX
bash tests/contract.sh
```

## 가짜 엔진

실제 CLI를 부르지 않는다. **쿼터를 쓰지 않고 결정적으로** 돌기 위해서다.

- `fake/FakeEngine.cs` → `fake/fake-engine.exe` (PowerShell 쪽). `fake/build.ps1`이 Windows에 이미 있는
  .NET Framework 컴파일러로 빌드한다. 외부 도구도 네트워크도 필요 없다.
  **왜 `.exe`인가**: 래퍼는 `UseShellExecute=false`로 바이너리를 직접 시작한다. `.cmd`나 `.ps1` 대역을 쓰면
  명령줄이 한 번 더 파싱되므로, 정작 검사하려는 **인자 전달 충실도**를 측정할 수 없다.
- `fake/fake-engine.sh` (bash 쪽).

동작은 환경변수로 고른다.

| 변수 | 값 |
|---|---|
| `FAKE_MODE` | `echo`(정상) · `tokenonly` · `empty` · `whitespace` · `fail` · `noout` · `slow` |
| `FAKE_DUMP` | 받은 argv와 stdin을 그대로 떨어뜨릴 디렉터리 |
| `FAKE_EXIT` | `FAKE_MODE=fail`일 때 반환할 종료 코드 |

래퍼에는 `AGY_BIN` / `CODEX_BIN`으로 가짜 엔진을 물린다.

## 무엇을 잡는가

검토(2026-07-28)에서 확정된 결함이 그대로 테스트가 됐다. 대표적인 것들:

- `-Out`이 **기존 디렉터리**일 때 성공으로 오보고 → 답변이 그 디렉터리 안에 묻혔다
- `res[1].md`처럼 **대괄호가 든 경로**에서 결과 파일이 아예 생기지 않는데 `OK (0 bytes)` + exit 0
- 엔진이 **토큰만 반환**하면 그 토큰 파일이 답변으로 커밋됐다
- `-t`와 `-p`를 **동시에** 줘도 조용히 하나만 쓰고 성공
- 입력과 출력이 **같은 파일**이면 원본 태스크가 응답으로 덮어써졌다
- `-Sandbox READ-ONLY`가 대소문자 검사를 통과해 CLI에 그대로 전달됐다
- 태스크 끝의 **빈 줄이 유실**됐다
- 엔진이 0개일 때 `detect`가 **exit 1** — 문서는 "오류가 아니다"라고 적고 있었다

## 한계

- 실제 엔진의 응답 품질·쿼터·인증은 다루지 않는다. 이건 **래퍼의 계약**만 검사한다.
- 대상 환경은 Windows 11 + PowerShell 5.1 + Git Bash로 고정돼 있다. macOS·Linux·PowerShell 7은 미검증이다.
- `INSTALL.md`의 설치 절차는 여기서 검사하지 않는다(실제 설치를 돌려야 해서 파괴적이다).
