#!/usr/bin/env bash
# install.sh - POSIX installer for ai-cli-multimodel-cowork-portable.
#
# Counterpart of tools/install.ps1. Same layout, same release id format, same
# pointer semantics - so a home created by either one is readable by the other.
#
# PARITY IS NOT TESTED YET. This comment used to claim tests/contract-install.sh
# held the two together; no such file has ever existed. Parity is currently checked
# by hand - build a home with each and diff the trees - and that check is what caught
# this side writing only the POSIX launchers, leaving a Git Bash install unusable
# from PowerShell. The package has drifted before (detect.ps1 and detect.sh wrote
# their state to different paths for months), so treat parity as promised, not proven,
# until that test exists.
#
# PORTABILITY: written for bash on Linux, macOS and Git Bash. GNU-only tools are
# avoided or given fallbacks - macOS has no sha256sum, no `readlink -f`, and its
# `stat` takes different flags.
#
# LAYOUT
#   <home>/engines/      stable entry points (launchers); the global instruction file
#                        points here. This is the path the brief template already
#                        names, which is why there is no separate bin/ indirection.
#   <home>/PROTOCOL.md   the protocol document at a stable path. Read, not executed,
#                        so no launcher can stand in for it.
#   <home>/current       one line: active release id
#   <home>/releases/<id> immutable release with MANIFEST.json
#   <home>/user/         user-owned; never written by update/uninstall
#   <home>/.lock/        lock directory (mkdir is atomic on POSIX)
#   <home>/state.json    last durable step. A CLUE for another session, not a recipe -
#                        `recover` is the command that acts on it.
#
# COMMANDS
#   install|update|verify|rollback|status|uninstall|recover|configure|unconfigure
#
# Exit codes: 0 ok / 2 operation failed / 3 usage or environment error
set -uo pipefail

say()   { printf '[install] %s\n' "$*"; }
warn()  { printf '[install] %s\n' "$*" >&2; }
fail2() { printf '[install] FAIL: %s\n' "$*" >&2; exit 2; }
fail3() { printf '[install] %s\n' "$*" >&2; exit 3; }

# ---------------------------------------------------------------- helpers ---
# `readlink -f` is GNU-only; macOS lacks it. cd+pwd works everywhere.
abspath() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    *)  printf '%s/%s' "$(pwd)" "$1" ;;
  esac
}
abspath_dir() { ( cd "$1" 2>/dev/null && pwd ) || printf '%s' "$(abspath "$1")"; }

# sha256sum (GNU) -> shasum -a 256 (macOS) -> openssl. One of these is present.
SHA_CMD=""
pick_sha() {
  if   command -v sha256sum >/dev/null 2>&1; then SHA_CMD="sha256sum"
  elif command -v shasum    >/dev/null 2>&1; then SHA_CMD="shasum -a 256"
  elif command -v openssl   >/dev/null 2>&1; then SHA_CMD="openssl-dgst"
  else fail3 "no sha256 tool found (need sha256sum, shasum or openssl)"; fi
}
sha256() {
  case "$SHA_CMD" in
    openssl-dgst) openssl dgst -sha256 "$1" | awk '{print $NF}' ;;
    *)            $SHA_CMD "$1" | awk '{print $1}' ;;
  esac
}

now_utc()  { date -u +%Y-%m-%dT%H:%M:%SZ; }
new_relid() {
  # 8 hex chars of entropy would be nicer, but /dev/urandom + od is the only
  # thing guaranteed present on all three targets.
  rnd=$(od -An -N2 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  [ -n "$rnd" ] || rnd=$(printf '%04x' $$)
  printf '%s-%s' "$(date +%Y%m%d-%H%M%S)" "$rnd"
}

# Minimal JSON string escaping. Home paths can hold backslashes and quotes.
json_esc() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' | tr -d '\r\n'
}

write_atomic() {  # write_atomic <path> <<<content-on-stdin
  _p="$1"; _t="$_p.tmp.$$"
  cat > "$_t" || return 1
  mv -f -- "$_t" "$_p"
}

# ------------------------------------------------------------------ lock ---
# mkdir is atomic on POSIX filesystems: it either creates or fails. That makes it
# a better lock primitive here than "test then create", which has a race.
LOCK_DIR=""
acquire_lock() {
  local _hm _lock _pid
  _hm="$1"; _lock="$_hm/.lock"
  if mkdir -- "$_lock" 2>/dev/null; then
    printf 'pid=%s\nhost=%s\nuser=%s\nstarted=%s\ncommand=%s\n' \
      "$$" "$(hostname 2>/dev/null || echo '?')" "${USER:-${USERNAME:-?}}" "$(now_utc)" "$CMD" \
      > "$_lock/owner"
    LOCK_DIR="$_lock"
    return 0
  fi
  # A crashed run leaves the directory behind. If the recorded pid is gone the
  # lock is stale and reclaiming it beats blocking every future run forever.
  _pid=$(sed -n 's/^pid=//p' "$_lock/owner" 2>/dev/null | head -n1)
  if [ -n "${_pid:-}" ] && ! kill -0 "$_pid" 2>/dev/null; then
    warn "stale lock from dead pid $_pid - reclaiming"
    rm -rf -- "$_lock"
    mkdir -- "$_lock" 2>/dev/null || fail3 "cannot reclaim lock: $_lock"
    printf 'pid=%s\nreclaimed=%s\ncommand=%s\n' "$$" "$(now_utc)" "$CMD" > "$_lock/owner"
    LOCK_DIR="$_lock"
    return 0
  fi
  fail3 "another install/update holds the lock: $_lock
$(cat "$_lock/owner" 2>/dev/null)"
}
release_lock() { [ -n "$LOCK_DIR" ] && rm -rf -- "$LOCK_DIR"; LOCK_DIR=""; }
trap 'release_lock' EXIT INT TERM

# ----------------------------------------------------------------- state ---
set_state() {  # set_state <home> <phase> [k=v ...]
  local _hm _phase kv
  _hm="$1"; _phase="$2"; shift 2
  { printf '{\n  "schema": 1,\n  "phase": "%s",\n  "at": "%s",\n  "pid": %s,\n  "command": "%s"' \
      "$(json_esc "$_phase")" "$(now_utc)" "$$" "$(json_esc "$CMD")"
    for kv in "$@"; do
      printf ',\n  "%s": "%s"' "${kv%%=*}" "$(json_esc "${kv#*=}")"
    done
    printf '\n}\n'
  } | write_atomic "$_hm/state.json"
}

# --------------------------------------------------------------- pointer ---
# A release ID only, never a path: a path here would let a corrupted or
# hand-edited pointer aim anywhere on disk.
valid_relid() { case "$1" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]) return 0;; *) return 1;; esac; }
read_current() {
  local _p _id
  _p="$1/current"; [ -f "$_p" ] || return 1
  _id=$(tr -d ' \t\r\n' < "$_p")
  valid_relid "$_id" || return 1
  printf '%s' "$_id"
}
set_current() {  # set_current <home> <id>
  local _src _tmp
  # PROTOCOL.md is read, not executed, so no launcher can stand in for it; it is
  # copied to a stable path. Order matters: the document goes FIRST, the pointer
  # LAST. If the copy fails, `current` still names the old release and the install
  # stays internally consistent instead of half-switched. install.ps1 has done this
  # from the start; this side never copied the document at all, so a home built here
  # left the brief pointing at a file that was never installed.
  _src="$(release_dir "$1" "$2")/PROTOCOL.md"
  if [ -f "$_src" ]; then
    _tmp="$1/PROTOCOL.md.tmp.$$"          # a reader holding the old file must not
    cp -f -- "$_src" "$_tmp" && mv -f -- "$_tmp" "$1/PROTOCOL.md"   # block the write
  fi
  printf '%s\n' "$2" | write_atomic "$1/current"
}
release_dir() { printf '%s/releases/%s' "$1" "$2"; }
list_releases() {
  local _rd _n d
  _rd="$1/releases"; [ -d "$_rd" ] || return 0
  for d in "$_rd"/*; do
    [ -d "$d" ] || continue
    _n=$(basename -- "$d")
    valid_relid "$_n" && printf '%s\n' "$_n"
  done | sort
}

# -------------------------------------------------------------- manifest ---
# from:to:required. `req` marks what the installed home cannot work without. Skipping
# one of those with a warning produced a release that verified and activated while
# missing the very document the brief points at, so it is now a hard stop.
PAYLOAD="payload/PROTOCOL.md:PROTOCOL.md:req
payload/roles:roles:req
payload/global-brief.md:global-brief.md:req
engines:engines:req
docs:docs:opt
README.md:README.md:opt
INSTALL.md:INSTALL.md:opt"

# Everything the home needs at runtime, checked by verify_release on either platform.
# Both script sets are listed on purpose: a home built here must stay usable from
# Windows, and this package has already shipped a POSIX/Windows split once.
REQUIRED_IN_RELEASE="PROTOCOL.md
global-brief.md
engines/agy/agy_run.ps1
engines/codex/codex_run.ps1
engines/detect.ps1
engines/agy/agy_run.sh
engines/codex/codex_run.sh
engines/detect.sh"

build_release() {  # build_release <home> <source> <id>
  local _hm _src _id _rd _listing _first _rel _kind _n f from to
  _hm="$1"; _src="$2"; _id="$3"; _rd=$(release_dir "$_hm" "$_id")
  [ -e "$_rd" ] && fail3 "release already exists: $_rd"
  mkdir -p -- "$_rd" || fail2 "cannot create $_rd"

  # Fed by redirect, NOT by `printf | while`: a pipeline runs its right-hand side in a
  # subshell, and `fail3` there would exit only that subshell. The build would carry on
  # past a missing required file with nothing but a non-zero status nobody reads.
  while IFS=: read -r from to req; do
    [ -n "$from" ] || continue
    if   [ -f "$_src/$from" ]; then mkdir -p -- "$(dirname -- "$_rd/$to")"; cp -p -- "$_src/$from" "$_rd/$to"
    elif [ -d "$_src/$from" ]; then mkdir -p -- "$_rd/$to"; cp -R -- "$_src/$from/." "$_rd/$to/"
    elif [ "$req" = "req" ]; then
      rm -rf -- "$_rd"
      fail3 "source tree is incomplete: $from is missing under $_src. Nothing was written."
    else warn "optional source missing, skipped: $from"; fi
  done <<EOF
$PAYLOAD
EOF

  # The listing must be frozen BEFORE the manifest is written: write_atomic creates
  # MANIFEST.json.tmp.<pid> inside this same directory, and the right-hand side of
  # the pipe starts concurrently, so a `find` run inside the block would catch its
  # own temp file and record a path that disappears a moment later.
  _listing=$(find "$_rd" -type f ! -name '*.tmp.*' | sort)

  # manifest AFTER the copy, so it describes what is really on disk
  { printf '{\n  "schema": 1,\n  "release": "%s",\n  "created": "%s",\n  "files": [\n' "$_id" "$(now_utc)"
    _first=1
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      # The prefix is QUOTED. Unquoted, it is treated as a glob pattern, so a home
      # containing [ ] became a character class and stripped nothing: every manifest
      # entry recorded an absolute path, and verify then looked for
      # <release>/<absolute path> and reported every single file as missing.
      _rel="${f#"$_rd"/}"
      [ "$_rel" = "MANIFEST.json" ] && continue
      case "$_rel" in roles/*) _kind="user-editable";; *) _kind="vendor";; esac
      [ $_first -eq 1 ] || printf ',\n'
      _first=0
      printf '    {"path": "%s", "sha256": "%s", "kind": "%s"}' \
        "$(json_esc "$_rel")" "$(sha256 "$f")" "$_kind"
    done <<EOF
$_listing
EOF
    printf '\n  ]\n}\n'
  } | write_atomic "$_rd/MANIFEST.json"

  _n=$(printf '%s\n' "$_listing" | grep -c . || true)
  say "release built: $_id ($_n files)"
}

# ----------------------------------------------------------- launchers ---
# $2 = "only-missing", which is what update passes. A launcher's content depends on
# the LAYOUT, not on the release, so rewriting them on every update is pure risk: it
# can only fail, never produce anything different. Install writes them once.
write_launchers() {
  local _hm _root _only _name _rel _rest _up _n _ps_tpl _body pair
  # Launchers go where the brief template already points: <Home>/engines/...
  _hm="$1"; _root="$_hm"; _only="${2:-}"; _n=0
  # BOTH launcher sets are written, not just the POSIX ones. This side used to write
  # only *.sh, on the reasoning that install.ps1 owns the Windows launchers - but
  # install.ps1 writes both sets, so the two implementations produced different homes:
  # measured, a home installed from Git Bash had no engines\*.ps1 at all, and the
  # Windows lines of the brief pointed at files that were never created. Git Bash on
  # Windows is exactly the case where that bites.
  # name : target-inside-release : levels up to <Home>. The depth is known here, so
  # the launcher uses a fixed relative path instead of searching upward for `current`
  # and possibly latching onto a stray file of that name above the home.
  for pair in "engines/agy/agy_run.sh:engines/agy/agy_run.sh:../.." \
              "engines/codex/codex_run.sh:engines/codex/codex_run.sh:../.." \
              "engines/detect.sh:engines/detect.sh:.."; do
    _name="${pair%%:*}"; _rest="${pair#*:}"; _rel="${_rest%%:*}"; _up="${_rest#*:}"
    [ "$_only" = "only-missing" ] && [ -f "$_root/$_name" ] && continue
    mkdir -p -- "$(dirname -- "$_root/$_name")"
    cat > "$_root/$_name" <<LAUNCHER
#!/usr/bin/env bash
# Stable entry point. Resolves the active release ONCE, then delegates, so a call
# that starts before an update finishes keeps using the release it started with.
# Generated by install.sh - do not edit; edit the release instead.
set -u
here="\$(cd "\$(dirname "\$0")" && pwd)"
hm="\$(cd "\$here/$_up" && pwd)"
cur="\$hm/current"
[ -f "\$cur" ] || { echo "[launcher] no active release: \$cur" >&2; exit 3; }
id="\$(tr -d ' \t\r\n' < "\$cur")"
case "\$id" in
  [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
  *) echo "[launcher] malformed release id in \$cur" >&2; exit 3;;
esac
real="\$hm/releases/\$id/$_rel"
[ -f "\$real" ] || { echo "[launcher] release file missing: \$real" >&2; exit 3; }
exec bash "\$real" "\$@"
LAUNCHER
    chmod +x "$_root/$_name"
    _n=$((_n + 1))
  done

  # The PowerShell launchers. Held here as a template with placeholders because the
  # body must come out byte-for-byte the same as the one install.ps1 writes; only the
  # generator comment differs. Backslashes survive `${var//a/b}` untouched (measured),
  # so the Windows-style relative paths go in literally.
  _ps_tpl=$(cat <<'PSLAUNCHER'
# Stable entry point. Resolves the active release ONCE, then delegates.
# Generated by install.sh - do not edit; edit the release instead.
# No param block and no [CmdletBinding()] on purpose. Either one makes PowerShell
# add the common parameters to this launcher, and then a caller passing -Out is
# rejected as ambiguous against -OutVariable / -OutBuffer. The automatic $args
# forwards every argument through untouched.
$ErrorActionPreference = 'Stop'
# Fixed relative depth, not an upward search for `current`: this launcher's own
# position in the tree is known at generation time, and searching upward could latch
# onto an unrelated file of the same name somewhere above the home.
$home_ = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) '__UP__'))
$cur = Join-Path $home_ 'current'
if (-not (Test-Path -LiteralPath $cur)) { Write-Warning "[launcher] no active release: $cur"; exit 3 }
$id = (Get-Content -LiteralPath $cur -Raw).Trim()
if ($id -notmatch '^[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$') { Write-Warning "[launcher] malformed release id in $cur"; exit 3 }
$real = Join-Path $home_ ("releases\{0}\__REL__" -f $id)
if (-not (Test-Path -LiteralPath $real)) { Write-Warning "[launcher] release file missing: $real"; exit 3 }
# $LASTEXITCODE is only refreshed when the child actually calls `exit`. If it dies
# on a terminating error the previous value survives, and the launcher would report
# whatever ran before this - measured: exit 7 propagates, a throw leaves 99 in place.
$global:LASTEXITCODE = 0
try { & $real @args }
catch {
  Write-Warning "[launcher] $($_.Exception.Message)"
  exit 2
}
exit $LASTEXITCODE
PSLAUNCHER
)
  for pair in 'engines/agy/agy_run.ps1:engines\agy\agy_run.ps1:..\..' \
              'engines/codex/codex_run.ps1:engines\codex\codex_run.ps1:..\..' \
              'engines/detect.ps1:engines\detect.ps1:..'; do
    _name="${pair%%:*}"; _rest="${pair#*:}"; _rel="${_rest%%:*}"; _up="${_rest#*:}"
    [ "$_only" = "only-missing" ] && [ -f "$_root/$_name" ] && continue
    mkdir -p -- "$(dirname -- "$_root/$_name")"
    _body="${_ps_tpl//__REL__/$_rel}"
    printf '%s\n' "${_body//__UP__/$_up}" > "$_root/$_name"
    _n=$((_n + 1))
  done

  if [ "$_n" -gt 0 ]; then say "launchers written ($_n): $_root"
  elif [ "$_only" = "only-missing" ]; then say "launchers already in place: $_root"; fi
  return 0
}

# ---------------------------------------------------------------- verify ---
# Runs against the RELEASE being installed, never against whatever is active.
# Only the scripts this platform can actually execute are checked; the .ps1 files
# ship in the release but are Windows-only and are not parsed here.
verify_release() {
  local _hm _id _rd _bad _p _h _rc _seen line rel
  _hm="$1"; _id="$2"; _rd=$(release_dir "$_hm" "$_id")
  [ -d "$_rd" ] || { warn "release not found: $_rd"; return 1; }
  _bad=0; _seen=""

  if [ ! -f "$_rd/MANIFEST.json" ]; then warn "  - MANIFEST.json missing"; _bad=1; fi
  # hash check: re-read every recorded file
  while IFS= read -r line; do
    _p=$(printf '%s' "$line" | sed -n 's/.*"path": "\([^"]*\)".*/\1/p')
    _h=$(printf '%s' "$line" | sed -n 's/.*"sha256": "\([^"]*\)".*/\1/p')
    [ -n "$_p" ] || continue
    if [ ! -f "$_rd/$_p" ]; then warn "  - missing: $_p"; _bad=1; _seen="$_seen|$_p"; continue; fi
    if [ "$(sha256 "$_rd/$_p")" != "$_h" ]; then warn "  - hash mismatch: $_p"; _bad=1; fi
  done < "$_rd/MANIFEST.json"

  # Presence first, for EVERY file the home needs - including the Windows scripts this
  # platform cannot parse and PROTOCOL.md, which nothing executes. Checking only the
  # three bash engines let a release without PROTOCOL.md verify and activate, leaving
  # the brief pointing at a document that was never installed.
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    [ -f "$_rd/$rel" ] && continue
    _bad=1
    # A file on both the manifest and this list is caught by each check; reporting
    # "missing: PROTOCOL.md" twice reads like two separate faults.
    case "$_seen" in *"|$rel"*) continue;; esac
    warn "  - missing: $rel"
  done <<EOF
$REQUIRED_IN_RELEASE
EOF

  # Then syntax, but only for what this platform can actually parse.
  for rel in engines/agy/agy_run.sh engines/codex/codex_run.sh engines/detect.sh; do
    [ -f "$_rd/$rel" ] || continue     # already reported above
    bash -n "$_rd/$rel" 2>/dev/null || { warn "  - syntax error: $rel"; _bad=1; }
  done

  # The exit contract needs no engine and no quota: no args must be a usage error.
  if [ -f "$_rd/engines/agy/agy_run.sh" ]; then
    bash "$_rd/engines/agy/agy_run.sh" >/dev/null 2>&1
    _rc=$?
    [ "$_rc" -eq 3 ] || { warn "  - agy_run.sh with no args returned $_rc, expected 3"; _bad=1; }
  fi

  if [ "$_bad" -ne 0 ]; then warn "verification failed for release $_id"; return 1; fi
  say "verification passed: $_id"
  return 0
}

# ------------------------------------------------------------- retention ---
# Keep the active release and the last proven-good one. Pruning runs ONLY after a
# successful activation, so a failed update can never delete the rollback target.
prune_releases() {
  local _hm _keep_a _keep_b _removed r
  _hm="$1"; _keep_a="$2"; _keep_b="${3:-}"
  _removed=""
  for r in $(list_releases "$_hm"); do
    [ "$r" = "$_keep_a" ] && continue
    [ -n "$_keep_b" ] && [ "$r" = "$_keep_b" ] && continue
    rm -rf -- "$(release_dir "$_hm" "$r")" && _removed="$_removed $r"
  done
  [ -n "$_removed" ] && say "pruned old releases:$_removed"
  return 0
}

# ------------------------------------------------------ orphan cleanup ---
# A run killed between "release built" and "activated" leaves a directory that is
# neither active nor a rollback target. Without this they accumulate forever.
sweep_orphans() {
  local _hm _cur _prev r
  _hm="$1"
  _cur=$(read_current "$_hm" 2>/dev/null || true)
  _prev=$(sed -n 's/.*"previous": "\([^"]*\)".*/\1/p' "$_hm/state.json" 2>/dev/null | head -n1)
  for r in $(list_releases "$_hm"); do
    [ "$r" = "${_cur:-}" ] && continue
    [ "$r" = "${_prev:-}" ] && continue
    [ -f "$(release_dir "$_hm" "$r")/MANIFEST.json" ] && continue   # complete, keep
    warn "sweeping incomplete release: $r"
    rm -rf -- "$(release_dir "$_hm" "$r")"
  done
}

# -------------------------------------------------------------- commands ---
cmd_install() {
  local _hm _src _id
  _hm="$1"; _src="$2"
  # --dry-run answers a question; it must not leave a trace. It used to take the lock
  # and write state.json 'preparing' before returning, so a plain "what would this do?"
  # left the home looking like an abandoned install - and the next real run refused to
  # start, because the lock was still sitting there.
  if [ -n "${DRYRUN:-}" ]; then
    read_current "$_hm" >/dev/null 2>&1 && fail3 "already installed. Use: update"
    say "dry-run: would build a release in $_hm and activate it (no lock taken, nothing written)"
    return 0
  fi
  read_current "$_hm" >/dev/null 2>&1 && fail3 "already installed. Use: update"
  mkdir -p -- "$_hm"
  acquire_lock "$_hm"
  # Re-read under the lock. The check above is a courtesy; this one decides.
  read_current "$_hm" >/dev/null 2>&1 && fail3 "already installed. Use: update"
  sweep_orphans "$_hm"
  _id=$(new_relid)
  set_state "$_hm" preparing "release=$_id"
  build_release "$_hm" "$_src" "$_id"
  set_state "$_hm" validating "release=$_id"
  if ! verify_release "$_hm" "$_id"; then
    rm -rf -- "$(release_dir "$_hm" "$_id")"
    set_state "$_hm" failed "release=$_id" "reason=verification"
    fail2 "verification failed; release discarded, nothing activated"
  fi
  mkdir -p -- "$_hm/user"
  write_launchers "$_hm"
  set_current "$_hm" "$_id"
  set_state "$_hm" active "release=$_id"
  say "installed and active: $_id"
  say "point your global instruction file at: $_hm  (see: configure)"
}

cmd_update() {
  local _hm _src _id _prev
  _hm="$1"; _src="$2"
  if [ -n "${DRYRUN:-}" ]; then
    _prev=$(read_current "$_hm" 2>/dev/null) || fail3 "no active release. Use: install"
    say "dry-run: would build a new release and switch from $_prev (no lock taken, nothing written)"
    return 0
  fi
  acquire_lock "$_hm"
  # `previous` is read INSIDE the lock. Read before it, two overlapping updates both
  # see the same old id, and the second prunes on a stale pair - deleting the release
  # the first one just made the rollback target.
  _prev=$(read_current "$_hm" 2>/dev/null) || fail3 "no active release. Use: install"
  sweep_orphans "$_hm"
  _id=$(new_relid)
  set_state "$_hm" preparing "release=$_id" "previous=$_prev"
  build_release "$_hm" "$_src" "$_id"
  set_state "$_hm" validating "release=$_id" "previous=$_prev"
  if ! verify_release "$_hm" "$_id"; then
    rm -rf -- "$(release_dir "$_hm" "$_id")"
    set_state "$_hm" active "release=$_prev" "note=update aborted at verification"
    fail2 "verification failed; release discarded, $_prev still active"
  fi
  write_launchers "$_hm" only-missing     # fill gaps only; see write_launchers
  set_current "$_hm" "$_id"
  set_state "$_hm" active "release=$_id" "previous=$_prev" "last_good=$_prev"
  say "updated: $_prev -> $_id"
  say "rollback with: rollback --release $_prev"
  prune_releases "$_hm" "$_id" "$_prev"
}

cmd_rollback() {
  local _hm _target _cur
  _hm="$1"; _target="${2:-}"
  if [ -n "${DRYRUN:-}" ]; then
    _cur=$(read_current "$_hm" 2>/dev/null || true)
    if [ -z "$_target" ]; then
      _target=$(list_releases "$_hm" | grep -v "^${_cur:-__none__}\$" | tail -n1)
      [ -n "$_target" ] || fail3 "no other release to roll back to"
    fi
    say "dry-run: would switch ${_cur:-none} -> $_target (no lock taken, nothing written)"
    return 0
  fi
  acquire_lock "$_hm"
  # Same reason as update: resolve the target against state read under the lock.
  _cur=$(read_current "$_hm" 2>/dev/null || true)
  if [ -z "$_target" ]; then
    _target=$(list_releases "$_hm" | grep -v "^${_cur:-__none__}\$" | tail -n1)
    [ -n "$_target" ] || fail3 "no other release to roll back to"
  fi
  list_releases "$_hm" | grep -qx "$_target" || fail3 "unknown release: $_target"
  verify_release "$_hm" "$_target" || fail2 "target release does not verify: $_target"
  set_current "$_hm" "$_target"
  set_state "$_hm" active "release=$_target" "previous=${_cur:-}" "note=rollback"
  say "rolled back: ${_cur:-none} -> $_target"
}

cmd_status() {
  local _hm _cur _phase
  _hm="$1"
  [ -d "$_hm" ] || { say "not installed: $_hm"; return 0; }
  _cur=$(read_current "$_hm" 2>/dev/null || echo "<none>")
  say "home     : $_hm"
  say "active   : $_cur"
  say "releases : $(list_releases "$_hm" | tr '\n' ' ')"
  [ -f "$_hm/state.json" ] && say "state    : $(tr -d '\n ' < "$_hm/state.json")"
  if [ -d "$_hm/.lock" ]; then
    warn "LOCK HELD:"; cat "$_hm/.lock/owner" 2>/dev/null >&2
  fi
  _phase=$(sed -n 's/.*"phase": "\([^"]*\)".*/\1/p' "$_hm/state.json" 2>/dev/null | head -n1)
  if [ -n "${_phase:-}" ] && [ "$_phase" != "active" ]; then
    warn "last operation did not reach 'active'. Another session can clean up after it:"
    warn "  install.sh recover  --home \"$_hm\"     # sweep what never finished"
    warn "  install.sh rollback --home \"$_hm\"     # go back to a known release"
  fi
}

# --------------------------------------------------------------- recover ---
# state.json records where a run stopped, but reading it was left to a human (or to an
# agent improvising), which is the non-determinism this script exists to remove.
#
# There is nothing to "finish": activation is a single pointer write, so `current`
# names either the old release or the new one, never something in between. Recovery is
# therefore always the same - discard what never finished being built, then confirm
# what is active still verifies.
cmd_recover() {
  local _hm _cur _pid _phase
  _hm="$1"
  [ -d "$_hm" ] || fail3 "not installed: $_hm"
  _phase=$(sed -n 's/.*"phase": "\([^"]*\)".*/\1/p' "$_hm/state.json" 2>/dev/null | head -n1)

  # A lock held by a process that is gone blocks every future run.
  if [ -d "$_hm/.lock" ]; then
    _pid=$(sed -n 's/^pid=//p' "$_hm/.lock/owner" 2>/dev/null | head -n1)
    if [ -n "${_pid:-}" ] && kill -0 "$_pid" 2>/dev/null; then
      fail3 "a live process (pid $_pid) still holds $_hm/.lock. Wait for it, or stop it, then re-run recover."
    fi
    if [ -n "${DRYRUN:-}" ]; then say "dry-run: would reclaim the stale lock from pid ${_pid:-?}"
    else warn "stale lock from dead pid ${_pid:-?} - reclaiming"; rm -rf -- "$_hm/.lock"; fi
  fi

  if [ -n "${DRYRUN:-}" ]; then
    _cur=$(read_current "$_hm" 2>/dev/null || echo "<none>")
    say "dry-run: active=$_cur; would sweep releases with no MANIFEST.json"
    return 0
  fi

  acquire_lock "$_hm"
  sweep_orphans "$_hm"
  _cur=$(read_current "$_hm" 2>/dev/null) || {
    set_state "$_hm" failed "reason=no active release after recovery"
    fail2 "no active release. Nothing was ever activated here - run install, or rollback --release <id> if releases/ still holds one."
  }
  verify_release "$_hm" "$_cur" || {
    set_state "$_hm" failed "release=$_cur" "reason=active release does not verify"
    fail2 "the ACTIVE release $_cur does not verify. Roll back to a known-good one: rollback --release <id>"
  }
  write_launchers "$_hm" only-missing
  set_state "$_hm" active "release=$_cur" "note=recovered"
  say "recovered: $_cur is active and verifies (previous phase: ${_phase:-<no state>})"
}

cmd_uninstall() {
  local _hm _root
  _hm="$1"
  # Ownership gate. Without it a mistyped --home would recursively delete that
  # directory's engines/ and releases/ - both perfectly ordinary names elsewhere.
  [ -f "$_hm/current" ] && [ -d "$_hm/releases" ] ||     fail3 "$_hm does not look like an ai-cowork home (needs both current and releases/). Refusing to delete anything."
  [ "$(list_releases "$_hm" | grep -c .)" -gt 0 ] ||     fail3 "$_hm has no valid releases; refusing to delete."
  case "$_hm" in /|//|/*/..) fail3 "refusing to uninstall from $_hm";; esac
  [ -n "${CONFIRM_YES:-}" ] || [ -n "${DRYRUN:-}" ] ||     fail3 "uninstall removes $_hm/releases, $_hm/engines and $_hm/PROTOCOL.md. Re-run with --yes to confirm."
  if [ -n "${DRYRUN:-}" ]; then
    say "dry-run: would remove releases/, engines/, current, state.json, PROTOCOL.md (user/ kept; no lock taken)"
    return 0
  fi
  acquire_lock "$_hm"
  # `bin/` is only here to clean up homes made by the earlier layout; current installs
  # put the launchers under engines/.
  rm -rf -- "$_hm/releases" "$_hm/engines" "$_hm/bin"
  rm -f  -- "$_hm/current" "$_hm/state.json" "$_hm/PROTOCOL.md"
  say "removed managed files. user/ kept at $_hm/user"
  say "the global instruction file still holds the marker block. Remove it with:"
  say "  install.sh unconfigure --brief <your global instruction file>"
}

BEGIN_MARK='<!-- BEGIN ai-cowork -->'
END_MARK='<!-- END ai-cowork -->'

cmd_configure() {
  local _hm _target _cur _src _tpl _block _bf _b _e _cr _fwd _win _ph _bs
  _hm="$1"; _target="${2:-}"
  [ -n "$_target" ] || fail3 "provide --brief <global instruction file>"
  # This was blocked while the two layouts disagreed: the brief template names
  # {{AICOWORK_HOME}}/engines/agy/agy_run.sh, and the launchers used to be written flat
  # under bin/. Substituting would have written paths that do not exist into the user's
  # global instruction file. The launchers now live at <home>/engines/..., so the
  # substitution below produces real paths and the block is gone.
  _cur=$(read_current "$_hm" 2>/dev/null) || fail3 "nothing active to point at; install first"
  _src="$(release_dir "$_hm" "$_cur")/global-brief.md"
  [ -f "$_src" ] || fail2 "release has no global-brief.md"

  # The brief points at <home>, never at a release path. That is what keeps switching
  # versions to a single write instead of "pointer AND instruction file, atomically".
  #
  # Parameter expansion, not sed: in a sed replacement `&` means the whole match and
  # `|` would end the expression, so a home path containing either one silently
  # produced a different path. Here both sides are literal.
  _tpl=$(cat "$_src")
  # The template's POSIX lines continue with `/` and its Windows lines with `\`. On Git Bash
  # write a form each shell can open: PowerShell cannot resolve /c/dir, and an unquoted
  # C:\dir in a bash line loses its backslashes. Elsewhere both stay the plain path.
  _fwd=${_hm%/}; _win=$_fwd
  if command -v cygpath >/dev/null 2>&1; then _win=$(cygpath -w "$_fwd"); _fwd=$(cygpath -m "$_fwd"); fi
  _ph='{{AICOWORK_HOME}}'; _bs='\'
  _block=${_tpl//"$_ph$_bs"/"$_win$_bs"}
  _block=${_block//"$_ph"/"$_fwd"}
  # Match the target's line endings. The template may be checked out as CRLF while the
  # instruction file is LF (or the reverse); inserting it as-is leaves a mixed file.
  _cr=$(printf '\r')
  _block=$(printf '%s' "$_block" | tr -d '\r')
  if [ -f "$_target" ] && [ "$(tr -dc '\r' < "$_target" | wc -c)" -gt 0 ]; then
    _block=$(printf '%s\n' "$_block" | sed "s/\$/$_cr/")
  fi

  _b=0; _e=0
  if [ -f "$_target" ]; then
    _b=$(grep -cF "$BEGIN_MARK" "$_target" || true)
    _e=$(grep -cF "$END_MARK"   "$_target" || true)
  fi
  [ "$_b" -eq "$_e" ] || fail3 "marker pair unbalanced in $_target (begin=$_b end=$_e). Fix by hand."
  [ "$_b" -le 1 ]     || fail3 "marker block appears $_b times in $_target. Fix by hand."

  [ -n "${DRYRUN:-}" ] && { say "dry-run: would write the marker block into $_target"; return 0; }
  if [ -f "$_target" ]; then
    # The pid is in the name because configure immediately followed by unconfigure
  # lands in the same second, and the second copy then overwrote the first.
  cp -p -- "$_target" "$_target.bak.$(date +%Y%m%d-%H%M%S).$$"
    say "backed up: $_target.bak.*"
  fi
  if [ "$_b" -eq 1 ]; then
    # The block goes through a FILE, not `awk -v`. awk -v expands escape sequences in
    # the value, and the brief carries Windows examples like
    # {{AICOWORK_HOME}}\engines\codex\codex_run.ps1 - so `\e` and `\c` would have been
    # eaten on the way in, writing a mangled path into the user's instruction file.
    _bf="$_target.block.$$"
    printf '%s\n' "$_block" > "$_bf"
    awk -v b="$BEGIN_MARK" -v e="$END_MARK" -v bf="$_bf" '
      index($0,b){ while ((getline line < bf) > 0) print line; close(bf); skip=1; next }
      skip && index($0,e){ skip=0; next }
      !skip{ print }
    ' "$_target" | write_atomic "$_target"
    rm -f -- "$_bf"
  else
    { [ -f "$_target" ] && cat "$_target"; printf '\n%s\n' "$_block"; } | write_atomic "$_target"
  fi
  say "configured: $_target -> $_hm"
}

# The counterpart to configure. uninstall used to end by telling the user to remove the
# marker block "by hand" - an instruction with no command behind it, in a script written
# precisely so that no step depends on someone improvising it.
cmd_unconfigure() {
  local _target _b _e
  _target="${1:-}"
  [ -n "$_target" ] || fail3 "provide --brief <global instruction file>"
  [ -f "$_target" ] || fail3 "no such file: $_target"
  _b=$(grep -cF "$BEGIN_MARK" "$_target" || true)
  _e=$(grep -cF "$END_MARK"   "$_target" || true)
  if [ "$_b" -eq 0 ] && [ "$_e" -eq 0 ]; then
    say "no marker block in $_target - nothing to remove"; return 0
  fi
  [ "$_b" -eq "$_e" ] || fail3 "marker pair unbalanced in $_target (begin=$_b end=$_e). Fix by hand."
  [ "$_b" -le 1 ]     || fail3 "marker block appears $_b times in $_target. Fix by hand."
  [ -n "${DRYRUN:-}" ] && { say "dry-run: would remove the marker block from $_target"; return 0; }
  # The pid is in the name because configure immediately followed by unconfigure
  # lands in the same second, and the second copy then overwrote the first.
  cp -p -- "$_target" "$_target.bak.$(date +%Y%m%d-%H%M%S).$$"
  say "backed up: $_target.bak.*"
  awk -v b="$BEGIN_MARK" -v e="$END_MARK" '
    index($0,b){ skip=1; next }
    skip && index($0,e){ skip=0; next }
    !skip{ print }
  ' "$_target" \
    | awk 'NF==0 { if (!b) print ""; b=1; next } { b=0; print }' \
    | write_atomic "$_target"
  say "unconfigured: removed the ai-cowork block from $_target"
}

# ------------------------------------------------------------------ main ---
pick_sha
CMD="${1:-status}"; [ $# -gt 0 ] && shift
HOME_DIR=""; SOURCE=""; RELEASE=""; BRIEF=""; DRYRUN=""; CONFIRM_YES=""
while [ $# -gt 0 ]; do
  case "$1" in
    --home)    HOME_DIR="$2"; shift 2;;
    --source)  SOURCE="$2";   shift 2;;
    --release) RELEASE="$2";  shift 2;;
    --brief)   BRIEF="$2";    shift 2;;
    --dry-run) DRYRUN=1;      shift;;
    --yes)     CONFIRM_YES=1; shift;;
    *) fail3 "unknown arg: $1";;
  esac
done

[ -n "$HOME_DIR" ] || HOME_DIR="${AICOWORK_HOME:-$HOME/.ai-cowork}"
HOME_DIR=$(abspath "$HOME_DIR")
# This script lives in <repo>/tools, so the package root is one level up.
[ -n "$SOURCE" ] || SOURCE="$(dirname -- "$(abspath_dir "$(dirname -- "$0")")")"
SOURCE=$(abspath "$SOURCE")

case "$CMD" in
  install)   cmd_install   "$HOME_DIR" "$SOURCE" ;;
  update)    cmd_update    "$HOME_DIR" "$SOURCE" ;;
  verify)    _id="${RELEASE:-$(read_current "$HOME_DIR" 2>/dev/null)}"
             [ -n "${_id:-}" ] || fail3 "no release to verify"
             verify_release "$HOME_DIR" "$_id" || exit 2 ;;
  rollback)  cmd_rollback  "$HOME_DIR" "$RELEASE" ;;
  status)    cmd_status    "$HOME_DIR" ;;
  uninstall) cmd_uninstall "$HOME_DIR" ;;
  recover)   cmd_recover   "$HOME_DIR" ;;
  configure) cmd_configure "$HOME_DIR" "$BRIEF" ;;
  unconfigure) cmd_unconfigure "$BRIEF" ;;
  *) fail3 "unknown command: $CMD (install|update|verify|rollback|status|uninstall|recover|configure|unconfigure)";;
esac
exit 0
