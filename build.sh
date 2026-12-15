#!/usr/bin/env bash
# build.sh — self-contained build / release / release-prep tooling.
#
# All logic lives here as focused functions behind a guarded main.
# Requires Bash 5.0 or later; the check below stops an older Bash with an
# install hint.
#
# Dispatch:
#   ./build.sh [target ...] [-v|--verbose]      build + validate
#   ./build.sh prep [flags] vX.Y.Z "message"    stage a release
#   ./build.sh vX.Y.Z "message" [--yes|-y]      run the release
if [ "${BASH_VERSINFO[0]}" -lt 5 ]; then
  printf 'build.sh: needs Bash 5.0 or later; this is Bash %s (%s). Install a newer Bash, such as with brew install bash, put it first on PATH, and rerun ./build.sh.\n' "$BASH_VERSION" "$BASH" >&2
  exit 1
fi
set -euo pipefail

_rel_assume_yes=0
_rel_prepared_tree='' # the tree prep printed; release refuses any other
_rel_push_branch_args=(push origin)
_staticcheck_path=''
_staticcheck_pin='honnef.co/go/tools/cmd/staticcheck@v0.8.2'
_prep_warning=''
_prep_bump_err=''
_prep_vtargets=''
_prep_ctargets=''
_build_owned_dir=''
_build_install_temps=()
_build_probe_dir=''

# A color sequence is emitted only when color is both enabled (NO_COLOR unset, TERM != dumb, stdout a TTY) and 256-color capable (COLORTERM
# truecolor/24bit, or TERM containing 256color). Computed once. The TTY signal
# is injectable via GAVEL_FORCE_TTY (1/0) for tests, since no PTY is used.
_color_init() {
  _color_on=1
  [ -n "${NO_COLOR:-}" ] && _color_on=0
  [ "${TERM:-}" = "dumb" ] && _color_on=0
  if [ -n "${GAVEL_FORCE_TTY:-}" ]; then
    [ "${GAVEL_FORCE_TTY}" = "1" ] || _color_on=0
  elif [ ! -t 1 ]; then
    _color_on=0
  fi
  _color256=0
  case "${COLORTERM:-}" in truecolor | 24bit) _color256=1 ;; esac
  case "${TERM:-}" in *256color*) _color256=1 ;; esac
  return 0
}

_wrap() { # $1=sgr-code $2=text
  if [ "$_color_on" = 1 ] && [ "$_color256" = 1 ]; then
    printf '\033[%sm%s\033[0m' "$1" "$2"
  else
    printf '%s' "$2"
  fi
}

yel7() { _wrap '38;5;227' "$1"; }
grn3() { _wrap '38;5;34' "$1"; }
cya4() { _wrap '38;5;44' "$1"; }
red3() { _wrap '38;5;124' "$1"; }
whi5() { _wrap '38;5;231' "$1"; }

# bold rewrites every inner reset so the attribute survives nested color, then
# wraps. Quoted pattern => literal match (no glob).
bold() {
  if [ "$_color_on" = 1 ] && [ "$_color256" = 1 ]; then
    local reset bold1
    reset=$(printf '\033[0m')
    bold1=$(printf '\033[1m')
    local s=${1//"$reset"/"$reset$bold1"}
    printf '\033[1m%s\033[0m' "$s"
  else
    printf '%s' "$1"
  fi
}

# _emit_usage_line FLAG DESC — flag column padded to 38, else two spaces.
_emit_usage_line() {
  local flag="$1" desc="$2"
  local col=$((2 + ${#flag}))
  local pad
  if [ "$col" -lt 38 ]; then
    pad=$(printf '%*s' $((38 - col)) '')
  else
    pad='  '
  fi
  printf '  %s%s%s\n' "$flag" "$pad" "$desc"
}

# run_streaming COLORFN cmd args... — echo "    <colored cmd>" then run it live.
# On failure, print "<cmd...> failed: exit status N" to stderr and return 1.
run_streaming() {
  local colorfn="$1"
  shift
  printf '    %s\n' "$("$colorfn" "$*")"
  local cmd_str="$*" rc=0
  "$@" || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s failed: exit status %d\n' "$cmd_str" "$rc" >&2
    return 1
  fi
}

# write_indented — indent each line by four spaces; red-highlight FAIL lines.
write_indented() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    *FAIL*) printf '    %s\n' "$(red3 "$line")" ;;
    *) printf '    %s\n' "$line" ;;
    esac
  done
}

# _is_blank STR -> 0 when STR is empty or only whitespace.
_is_blank() { [ -z "$(printf '%s' "$1" | tr -d '[:space:]')" ]; }

# _trim STR -> STR with leading/trailing whitespace removed (≈ strings.TrimSpace).
_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# _byte_len STR -> number of bytes (Go len() counts bytes, not runes).
_byte_len() { LC_ALL=C printf '%s' "$1" | LC_ALL=C wc -c | tr -d ' '; }

_shell_quote() { # $1=single shell argument
  local value="$1"
  value=${value//\'/\'\\\'\'}
  printf "'%s'" "$value"
}

_validate_release_message() { # $1=prefix $2=message
  local prefix="$1" message="$2" mlen
  if [ -z "$message" ]; then
    printf '%s: message must be non-empty\n' "$prefix" >&2
    return 1
  fi
  mlen=$(_byte_len "$message")
  if [ "$mlen" -gt 80 ]; then
    printf '%s: message must be 80 bytes or fewer (got %d)\n' "$prefix" "$mlen" >&2
    return 1
  fi
  case "$message" in
  *'|'*)
    printf '%s: message must fit one Markdown table cell and cannot contain |\n' "$prefix" >&2
    return 1
    ;;
  *$'\n'* | *$'\r'*)
    printf '%s: message must be one line\n' "$prefix" >&2
    return 1
    ;;
  esac
}

# --- build pipeline ---

build_usage() {
  printf '%s %s\n' "$(bold "$(whi5 'Usage:')")" 'build [-v|--verbose] [-m|--markdown]'
  _emit_usage_line '-v, --verbose' 'run go test in verbose mode'
  _emit_usage_line '-m, --markdown' 'run only the Markdown checks for a Markdown-only change'
  _emit_usage_line '-h, -?, --help' 'show this help'
}

_failure() { printf '%s\n' "$1" >&2; }

_cleanup_build_owned() {
  local cleanup_failed=0 path
  for path in "${_build_install_temps[@]+"${_build_install_temps[@]}"}"; do
    [ -n "$path" ] || continue
    if { [ -e "$path" ] || [ -L "$path" ]; } && ! rm -f -- "$path"; then
      printf 'build: cleanup failed for owned path %s\n' "$path" >&2
      cleanup_failed=1
    fi
  done
  _build_install_temps=()
  if [ -n "${_build_probe_dir:-}" ] && [ -d "$_build_probe_dir" ] && ! rm -rf -- "$_build_probe_dir"; then
    printf 'build: cleanup failed for owned path %s\n' "$_build_probe_dir" >&2
    cleanup_failed=1
  fi
  _build_probe_dir=''
  if [ -n "${_build_owned_dir:-}" ] && [ -d "$_build_owned_dir" ] && ! rm -rf -- "$_build_owned_dir"; then
    printf 'build: cleanup failed for owned path %s\n' "$_build_owned_dir" >&2
    cleanup_failed=1
  fi
  _build_owned_dir=''
  return "$cleanup_failed"
}

_build_signal_exit() { # $1=conventional signal exit status
  local status="$1"
  trap - EXIT HUP INT TERM
  if ! _cleanup_build_owned; then :; fi
  exit "$status"
}

# _no_package succeeds when the repository has no Go code yet: no tracked or
# unignored .go file, with or without go.mod.
_no_package() {
  local sources
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
  sources=$(git ls-files -co --exclude-standard -- '*.go' 2>/dev/null) || return 1
  [ -z "$sources" ]
}

# _markdown_checks runs the checks that need no Go module: bare identifiers,
# plan.md, and test naming.
_markdown_checks() {
  _bare_id_check || return 1
  _plan_check || return 1

  local files=() path
  while IFS= read -r -d '' path; do
    files+=("$path")
  done < <(_list_files '*_test.go')
  [ "${#files[@]}" -eq 0 ] || _lint_test_naming "${files[@]}" || {
    printf 'test naming violations found (see above)\n' >&2
    return 1
  }
}

# build_run VERBOSE — builds the whole repository.
build_run() {
  local verbose="$1"
  _build_children build.sh || return 1

  if _no_package; then
    printf '\n%s\n\n' "$(yel7 '==> Skip Go steps: no .go files yet')"
    _markdown_checks || return 1
    return 0
  fi
  if [ ! -e go.mod ]; then
    printf 'build: go.mod is missing; run go mod init <module-path> and retry\n' >&2
    return 1
  fi

  local install_targets=() install_versions=()
  local d target candidate discovered_list
  for d in cmd/*/; do
    [ -f "${d}main.go" ] || continue
    install_targets+=("$(basename "$d")")
  done
  if [ "${#install_targets[@]}" -gt 0 ]; then
    discovered_list=$(printf '%s\n' "${install_targets[@]}" | LC_ALL=C sort)
    install_targets=()
    while IFS= read -r candidate || [ -n "$candidate" ]; do
      [ -n "$candidate" ] && install_targets+=("$candidate")
    done <<EOF
$discovered_list
EOF
  fi

  if [ "${#install_targets[@]}" -gt 0 ]; then
    printf '\n%s\n' "$(yel7 '==> Validate programVersion declarations')"
    local ver
    for target in "${install_targets[@]+"${install_targets[@]}"}"; do
      ver=$(_extract_program_version "cmd/$target/main.go" 'build: ') || return 1
      install_versions+=("$ver")
      printf '    %s: programVersion = %s\n' "$(cya4 "cmd/$target")" "$(grn3 "\"$ver\"")"
    done
  fi

  _build_install_temps=()
  _build_owned_dir=$(mktemp -d "$(_tmp_root)/gavel-go-build.XXXXXX") || {
    printf 'build: create owned temporary directory failed\n' >&2
    return 1
  }
  trap '_cleanup_build_owned' EXIT
  trap '_build_signal_exit 129' HUP
  trap '_build_signal_exit 130' INT
  trap '_build_signal_exit 143' TERM

  # Codex marks its macOS sandbox with CODEX_SANDBOX=seatbelt. A build there
  # installs into its own temporary folder and leaves the real bin folder alone.
  local sandboxed=0
  if [ "${CODEX_SANDBOX:-}" = seatbelt ]; then
    sandboxed=1
    _sandbox_build_setup || return 1
  fi

  local bin_dir ext install_dir
  bin_dir="$(go env GOPATH)/bin"
  ext="$(go env GOEXE)"
  install_dir="$bin_dir"
  if [ "$sandboxed" -eq 1 ]; then
    install_dir="$_build_owned_dir/installed"
    mkdir -p -- "$install_dir" || {
      printf 'build: create temporary install folder failed: %s\n' "$install_dir" >&2
      return 1
    }
  fi

  _markdown_checks || return 1

  printf '\n%s\n' "$(yel7 '==> Pin the Go toolchain from go.mod')"
  printf '    GOTOOLCHAIN=%s\n' "${GOTOOLCHAIN:-}"

  local tidy_child
  tidy_child=$(_go_workspace_child) || return 1
  if [ -n "$tidy_child" ]; then
    printf '\n%s\n' "$(yel7 "==> Skip go mod tidy while go.work names child $tidy_child; the release rebuild runs it")"
  else
    printf '\n%s\n' "$(yel7 '==> Update go.mod to reflect actual dependencies')"
    run_streaming grn3 go mod tidy
  fi

  printf '\n%s\n' "$(yel7 '==> Format Go code according to standard rules')"
  local fmt_out
  fmt_out=$(go fmt ./... 2>&1) || true
  if _is_blank "$fmt_out"; then
    printf '    %s\n' 'No formatting changes needed.'
  else
    printf '%s\n' "$fmt_out" | write_indented
    printf 'go fmt found files that need formatting\n' >&2
    return 1
  fi

  printf '\n%s\n' "$(yel7 '==> Automatically fix code for API/language changes')"
  # go fix rewrites silently, so list the files its -diff mode names first.
  # That preview exits 1 whenever it shows a change, so its status is ignored.
  local fix_diff fix_out fix_rc=0 fix_files='' fix_line fix_path
  fix_diff=$(go fix -diff ./... 2>/dev/null) || true
  while IFS= read -r fix_line; do
    case "$fix_line" in
    '--- '*' (old)')
      fix_path="${fix_line#--- }"
      fix_path="${fix_path% (old)}"
      fix_files+="${fix_path#"$PWD"/}"$'\n'
      ;;
    esac
  done < <(printf '%s\n' "$fix_diff")
  fix_out=$(go fix ./... 2>&1) || fix_rc=$?
  if ! _is_blank "$fix_out"; then
    printf '%s\n' "$fix_out" | write_indented
  fi
  if _is_blank "$fix_files"; then
    printf '    %s\n' 'No fixes applied.'
  else
    printf '    %s\n' 'Fixed files:'
    printf '%s' "$fix_files" | write_indented
  fi
  if [ "$fix_rc" -ne 0 ]; then
    printf 'go fix failed\n' >&2
    return 1
  fi

  printf '\n%s\n' "$(yel7 '==> Check code for potential issues')"
  local vet_out vet_rc=0
  vet_out=$(go vet ./... 2>&1) || vet_rc=$?
  if [ "$vet_rc" -ne 0 ]; then
    printf '%s\n' "$vet_out" | write_indented
    printf 'go vet found issues\n' >&2
    return 1
  elif ! _is_blank "$vet_out"; then
    printf '%s\n' "$vet_out" | write_indented
  else
    printf '    %s\n' 'No issues found by go vet.'
  fi

  local cover_path
  cover_path=$(mktemp "$_build_owned_dir/build-cover.XXXXXX") || {
    printf 'build: create coverage output failed\n' >&2
    return 1
  }

  printf '\n%s\n' "$(yel7 '==> Run tests for all packages in the repository')"
  local test_args=(test)
  [ "$verbose" = 1 ] && test_args+=(-v)
  test_args+=("-coverprofile=$cover_path" ./...)
  run_streaming grn3 go "${test_args[@]}"
  local cover_total
  cover_total=$(go tool cover "-func=$cover_path" | awk '/^total:/{print $NF}')
  [ -z "$cover_total" ] || printf '    total coverage: %s\n' "$cover_total"

  printf '\n%s\n' "$(yel7 '==> Ensure staticcheck is available')"
  _ensure_staticcheck "$bin_dir" "$ext" "$sandboxed" || return 1

  printf '\n%s\n' "$(yel7 '==> Analyze Go code for potential issues')"
  local sc_out sc_rc=0
  sc_out=$("$_staticcheck_path" ./... 2>&1) || sc_rc=$?
  if [ "$sc_rc" -ne 0 ]; then
    printf '%s\n' "$sc_out" | write_indented
    _staticcheck_failure_hint "$sc_out"
    return 1
  elif ! _is_blank "$sc_out"; then
    printf '%s\n' "$sc_out" | write_indented
  else
    printf '    %s\n' 'No issues found by staticcheck.'
  fi

  printf '\n%s\n' "$(yel7 '==> Building all utilities')"

  local output_path compiled_path index=0
  for target in "${install_targets[@]+"${install_targets[@]}"}"; do
    output_path="$install_dir/$target$ext"
    if [ -L "$output_path" ] || { [ -e "$output_path" ] && [ ! -f "$output_path" ]; }; then
      printf 'utility %s: installed destination must be absent or a regular file: %s\n' "$target" "$output_path" >&2
      return 1
    fi
  done

  for target in "${install_targets[@]+"${install_targets[@]}"}"; do
    compiled_path="$_build_owned_dir/$target$ext"
    printf '\n%s %s\n' "$(yel7 '==> Building')" "$(grn3 "$target")"
    run_streaming grn3 go build -o "$compiled_path" -ldflags '-s -w' "./cmd/$target"
  done

  if [ "${#install_targets[@]}" -gt 0 ]; then
    printf '\n%s\n' "$(yel7 '==> Validate compiled utility versions')"
  fi
  index=0
  for target in "${install_targets[@]+"${install_targets[@]}"}"; do
    compiled_path="$_build_owned_dir/$target$ext"
    _validate_utility_version_output "$compiled_path" "$target" "${install_versions[$index]}" || return 1
    _validate_utility_help_output "$compiled_path" "$target" "${install_versions[$index]}" || return 1
    index=$((index + 1))
  done

  if [ "${#install_targets[@]}" -gt 0 ]; then
    printf '\n%s\n' "$(yel7 '==> Install validated utilities')"
  fi
  for target in "${install_targets[@]+"${install_targets[@]}"}"; do
    compiled_path="$_build_owned_dir/$target$ext"
    output_path="$install_dir/$target$ext"
    _install_validated_utility "$compiled_path" "$output_path" "$target" || return 1
    if [ "$sandboxed" -eq 1 ]; then
      printf '    not updated: %s\n' "$(cya4 "$bin_dir/$target$ext")"
    else
      printf '    installed: %s\n' "$(cya4 "$output_path")"
    fi
  done
  if [ "$sandboxed" -eq 1 ] && [ "${#install_targets[@]}" -gt 0 ]; then
    printf '    %s\n' 'Codex sandbox: installed commands were not updated; run ./build.sh outside the sandbox to install.'
  fi
  if ! _cleanup_build_owned; then
    trap - EXIT HUP INT TERM
    return 1
  fi
  trap - EXIT HUP INT TERM
}

# Read the version constant without invoking Go during prep. Track its byte
# offset so replacement cannot touch examples or similarly named constants.
_extract_program_version() { # path [diagnostic prefix] [position]
  local info count offset version
  info=$(LC_ALL=C awk '
    function token(t, pos) {
      if (t == "const") { state = "const"; return }
      if (t == "(") {
        if (state == "const") group = 1
        parens++
      }
      if (t == ")") {
        if (group && parens == 1) { finish(); group = 0 }
        parens--
      }
      if (t == ";") { finish(); return }
      if ((state == "const" || (group && state == "" && parens == 1)) && t == "programVersion") {
        count++; state = "name"
      } else if (state == "name" && t == "string") state = "typed"
      else if ((state == "name" || state == "typed") && t == "=") state = "value"
      else if (state == "value" && t ~ /^"/) {
        state = "literal"
        if (count == 1) { offset = pos; value = substr(t, 2, length(t)-2) }
      } else state = "other"
    }
    function finish() {
      if (count == 1 && state == "literal") valid = 1
      state = ""
    }
    {
      line = $0
      bytes += length(line) + 1
      while (length(line)) {
        if (endmark != "") {
          i = index(line, endmark)
          if (!i) break
          line = substr(line, i + length(endmark)); endmark = ""
          continue
        }
        if (sub(/^[ \t\r]+/, "", line)) continue
        if (line ~ /^\/\//) break
        if (sub(/^\/\*/, "", line)) { endmark = "*/"; continue }
        if (sub(/^\140/, "", line)) { token("raw"); endmark = "\140"; continue }
        # Consume a whole identifier, quoted string, rune or punctuation mark.
        match(line, /^[[:alnum:]_\200-\377]+|^"([^"\\]|\\.)*"|^\047([^\047\\]|\\.)*\047|^./)
        token(substr(line, 1, RLENGTH), bytes - length(line))
        line = substr(line, RLENGTH+1)
      }
      finish()
    }
    END { print count+0 ":" offset+0 ":" (valid ? value : "") }
  ' "$1") || return 1
  count=${info%%:*}
  info=${info#*:}
  offset=${info%%:*}
  version=${info#*:}
  if [ "$count" -ne 1 ] || ! _is_strict_stable_semver "$version"; then
    printf '%s%s: declare one const programVersion as MAJOR.MINOR.PATCH with no leading zeroes, prerelease, or build metadata; found %d declaration(s), value %s\n' \
      "${2:-}" "$1" "$count" "$(_go_quote "$version")" >&2
    return 1
  fi
  if [ "${3:-}" = position ]; then printf '%s ' "$offset"; fi
  printf '%s' "$version"
}

_readme_usage_line() { # $1=README path -> first line of the first text fence after the first "### Usage" heading, or empty
  [ -f "$1" ] || { printf ''; return 0; }
  awk '/^### Usage$/{f=1;next} f==1&&/^```text$/{f=2;next} f==2&&/^```$/{exit} f==2{print; exit}' "$1"
}

_readme_usage_version() { # $1=README path $2=utility ID -> version from "<utility> v<version>" or empty
  local line
  line=$(_readme_usage_line "$1")
  case "$line" in
  "$2 v"*) printf '%s' "${line#"$2 v"}" ;;
  *) printf '' ;;
  esac
}

_is_strict_stable_semver() { # $1=version -> success when MAJOR.MINOR.PATCH
  local LC_ALL=C part='(0|[1-9][0-9]*)'
  [[ $1 =~ ^$part\.$part\.$part$ ]]
}

# --- version probe deadline ---
# The caller owns stdout, stderr and the adjacent status file in build scratch.
# Return the utility's own exit status separately from a probe failure.
_run_version_probe() { # status variable, utility, binary, stdout, stderr, working directory
  local -n utility_status=$1
  local name=$2 binary=$3 stdout=$4 stderr=$5 cwd=$6
  local result="$stdout.status" group='' interrupted='' sig handler saved='' monitor=0 outcome=''
  for sig in HUP INT TERM; do
    handler=$(trap -p "$sig")
    saved+="${handler:-trap - $sig}"$'\n'
    trap "interrupted=$sig;"' [[ -z $group ]] || kill -KILL -- "-$group" 2>/dev/null || :' "$sig"
  done

  # Job control gives just this asynchronous job a private process group.
  # Its leader owns the timed read, so losing the build cannot disarm the deadline.
  [[ $- != *m* ]] || monitor=1
  set -m
  (
    set +m
    local code
    if IFS= read -r -t 5 code < <(
      local rc=0
      (cd -- "$cwd" && exec "$binary" --version) </dev/null >"$stdout" 2>"$stderr" || rc=$?
      printf '%s\n' "$rc"
    ); then
      wait
      printf '%s\n' "$code"
    elif (( $? > 128 )); then
      printf 'timeout\n'
    fi
    # A finished utility can also leave children holding the output files.
    kill -KILL -- "-$BASHPID"
  ) >"$result" &
  group=$!
  (( monitor )) || set +m
  if [[ -n $interrupted ]]; then kill -KILL -- "-$group" 2>/dev/null || :; fi
  wait "$group" 2>/dev/null || :
  if [[ -n $interrupted ]]; then wait "$group" 2>/dev/null || :; fi
  group=''
  if [[ -z $interrupted ]]; then IFS= read -r outcome <"$result" || :; fi
  rm -f -- "$result"
  # Each signal goes directly from our handler to its original disposition.
  eval "$saved"
  if [[ -n $interrupted ]]; then
    kill -s "$interrupted" "$BASHPID"
    return 1
  fi

  case "$outcome" in
    timeout) _failure "utility $name: --version timed out after 5 seconds"; return 1 ;;
    ''|*[!0-9]*) _failure "utility $name: --version probe failed to report its status"; return 1 ;;
  esac
  utility_status=$outcome
}
# --- end version probe deadline ---

_validate_utility_version_output() { # $1=binary $2=utility ID $3=declared version
  local binary="$1" utility_id="$2" declared="$3" probe_root probe_dir rc actual
  probe_root="${_build_owned_dir:-$(_tmp_root)}"
  probe_dir=$(mktemp -d "$probe_root/gavel-version.XXXXXX") || {
    printf 'utility %s: create version probe workspace: check temporary-directory permissions and retry\n' "$utility_id" >&2
    return 1
  }
  printf '%s v%s\n' "$utility_id" "$declared" >"$probe_dir/expected"
  rc=0
  if ! _run_version_probe rc "$utility_id" "$binary" "$probe_dir/stdout" "$probe_dir/stderr" .; then
    rm -rf "$probe_dir"
    return 1
  fi
  if [ "$rc" -ne 0 ]; then
    printf 'utility %s: --version failed with exit status %d; implement --version to print %s\n' \
      "$utility_id" "$rc" "$utility_id v$declared" >&2
    rm -rf "$probe_dir"
    return 1
  fi
  if ! cmp -s "$probe_dir/expected" "$probe_dir/stdout"; then
    actual=$(LC_ALL=C tr '\n' ' ' <"$probe_dir/stdout")
    printf 'utility %s: --version output %s; expected exactly %s on stdout; print the v form and rebuild\n' \
      "$utility_id" "$(_go_quote "$actual")" "$(_go_quote "$utility_id v$declared")" >&2
    rm -rf "$probe_dir"
    return 1
  fi
  if [ -s "$probe_dir/stderr" ]; then
    printf 'utility %s: --version wrote diagnostics to stderr; write only %s to stdout\n' \
      "$utility_id" "$utility_id v$declared" >&2
    rm -rf "$probe_dir"
    return 1
  fi
  rm -rf "$probe_dir"
}

_pin_go_toolchain() { # exports GOTOOLCHAIN from go.mod's toolchain or go directive; otherwise leaves it untouched
  local line directive='' toolchain=''
  [ -f go.mod ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    toolchain\ * | toolchain"$(printf '\t')"*) [ -n "$toolchain" ] || toolchain=$(_trim "${line#toolchain}") ;;
    go\ * | go"$(printf '\t')"*) [ -n "$directive" ] || directive=$(_trim "${line#go}") ;;
    esac
  done <go.mod
  if [ -n "$toolchain" ]; then
    case "$toolchain" in
    go[0-9]*) export GOTOOLCHAIN="$toolchain" ;;
    esac
    return 0
  fi
  [ -n "$directive" ] || return 0
  if printf '%s' "$directive" | LC_ALL=C grep -Eq '^[0-9]+\.[0-9]+$'; then directive="$directive.0"; fi
  export GOTOOLCHAIN="go$directive"
}

# _go_module prints the module path that ROOT/go.mod declares, or nothing.
# With a second argument it drops a trailing /v<major> segment.
_go_module() { # $1=root [$2=strip]
  local path
  path=$(awk '$1 == "module" { print $2; exit }' "$1/go.mod" 2>/dev/null)
  [ -z "${2:-}" ] || case "$path" in */v[1-9] | */v[1-9][0-9] | */v[1-9][0-9][0-9]) path=${path%/*} ;; esac
  printf '%s' "$path"
}

_help_probe_fail() { # $1=utility ID $2=message $3=probe dir
  printf 'utility %s: %s\n' "$1" "$2" >&2
  rm -rf "$3"
}

_validate_utility_help_output() { # $1=binary $2=utility ID $3=declared version
  local binary="$1" utility_id="$2" declared="$3" probe_root probe_dir rc i flag line rank last custom seen_options readme module_path
  module_path=$(_go_module . strip)
  if [ -z "$module_path" ]; then
    printf 'utility %s: help probe needs the module line in go.mod\n' "$utility_id" >&2
    return 1
  fi
  probe_root="${_build_owned_dir:-$(_tmp_root)}"
  probe_dir=$(mktemp -d "$probe_root/gavel-help.XXXXXX") || {
    printf 'utility %s: create help probe workspace: check temporary-directory permissions and retry\n' "$utility_id" >&2
    return 1
  }
  i=0
  for flag in -h '-?' --help; do
    i=$((i + 1))
    rc=0
    "$binary" "$flag" >"$probe_dir/out$i" 2>"$probe_dir/err$i" </dev/null || rc=$?
    if [ "$rc" -ne 0 ] || [ -s "$probe_dir/err$i" ]; then
      _help_probe_fail "$utility_id" "$flag exited $rc or wrote to stderr; print the help on stdout and exit 0" "$probe_dir"
      return 1
    fi
  done
  if ! cmp -s "$probe_dir/out1" "$probe_dir/out2" || ! cmp -s "$probe_dir/out1" "$probe_dir/out3"; then
    _help_probe_fail "$utility_id" "-h, -?, and --help print different help" "$probe_dir"
    return 1
  fi
  if LC_ALL=C grep -q "$(printf '\033')" "$probe_dir/out1"; then
    _help_probe_fail "$utility_id" "help carries an escape sequence without a terminal" "$probe_dir"
    return 1
  fi
  if [ "$(sed -n '1p' "$probe_dir/out1")" != "$utility_id v$declared" ]; then
    _help_probe_fail "$utility_id" "help line 1 must be exactly '$utility_id v$declared'" "$probe_dir"
    return 1
  fi
  line=$(sed -n '2p' "$probe_dir/out1")
  case "$line" in
    '' | *.)
      _help_probe_fail "$utility_id" "help line 2 must be a one-line description with no trailing period" "$probe_dir"
      return 1
      ;;
  esac
  line=$(sed -n '3p' "$probe_dir/out1")
  case "$line" in
    "$module_path" | "$module_path"/*) ;;
    *)
      _help_probe_fail "$utility_id" "help line 3 must be the utility's URL without a scheme: $module_path or $module_path/<path>" "$probe_dir"
      return 1
      ;;
  esac
  case "$line" in
    *://* | *' '*)
      _help_probe_fail "$utility_id" "help line 3 must carry the URL alone with no scheme" "$probe_dir"
      return 1
      ;;
  esac
  if [ -n "$(sed -n '4p' "$probe_dir/out1")" ] || [ "$(sed -n '5p' "$probe_dir/out1")" != "Usage" ]; then
    _help_probe_fail "$utility_id" "help line 4 must be blank and line 5 must be Usage" "$probe_dir"
    return 1
  fi
  last=0
  custom=0
  seen_options=0
  while IFS= read -r line; do
    case "$line" in
      '' | ' '*) continue ;;
      Commands) rank=1 ;;
      Options) rank=2; seen_options=1 ;;
      Examples) rank=4 ;;
      Usage | Overview | Notes)
        _help_probe_fail "$utility_id" "heading $line: Usage appears once; Overview belongs in the README and Notes in arch.md Behavior" "$probe_dir"
        return 1
        ;;
      *)
        if printf '%s\n' "$line" | LC_ALL=C grep -Eq '^[A-Z][a-z]+$'; then
          rank=3
          custom=$((custom + 1))
          if [ "$custom" -gt 1 ]; then
            _help_probe_fail "$utility_id" "second utility-specific section $line; at most one is allowed" "$probe_dir"
            return 1
          fi
        else
          _help_probe_fail "$utility_id" "help text outside a section: $line" "$probe_dir"
          return 1
        fi
        ;;
    esac
    if [ "$rank" -le "$last" ]; then
      _help_probe_fail "$utility_id" "section $line is out of order; the order is Usage, Commands, Options, one other, Examples" "$probe_dir"
      return 1
    fi
    last=$rank
  done < <(sed -n '6,$p' "$probe_dir/out1")
  if [ "$seen_options" -ne 1 ]; then
    _help_probe_fail "$utility_id" "help has no Options section" "$probe_dir"
    return 1
  fi
  readme="cmd/$utility_id/README.md"
  if [ -f "$readme" ]; then
    awk '/^### Usage$/{f=1;next} f==1&&/^```text$/{f=2;next} f==2&&/^```$/{exit} f==2{print}' "$readme" >"$probe_dir/readme"
    if ! cmp -s "$probe_dir/readme" "$probe_dir/out1"; then
      _help_probe_fail "$utility_id" "$readme '### Usage' text block differs from the help; paste the plain help output there" "$probe_dir"
      return 1
    fi
  fi
  rm -rf "$probe_dir"
  return 0
}

_install_validated_utility() { # $1=compiled $2=destination $3=utility ID
  local compiled="$1" output="$2" utility_id="$3" install_tmp temp_index
  if [ -L "$output" ] || { [ -e "$output" ] && [ ! -f "$output" ]; }; then
    printf 'utility %s: installed destination must be absent or a regular file: %s\n' "$utility_id" "$output" >&2
    return 1
  fi
  install_tmp=$(mktemp "$(dirname "$output")/.gavel-install-$utility_id.XXXXXX") || {
    printf 'utility %s: create adjacent installation staging file failed: %s\n' "$utility_id" "$(dirname "$output")" >&2
    return 1
  }
  temp_index=${#_build_install_temps[@]}
  _build_install_temps[$temp_index]="$install_tmp"
  cp "$compiled" "$install_tmp" || { rm -f "$install_tmp"; return 1; }
  chmod 0755 "$install_tmp" || { rm -f "$install_tmp"; return 1; }
  mv -f "$install_tmp" "$output" || { rm -f "$install_tmp"; return 1; }
  _build_install_temps[$temp_index]=''
}

# _sandbox_cache_writable succeeds when DIR is an absolute path that the build
# can create and can write a subfolder and a file in. It prints nothing and
# removes its probe.
_sandbox_cache_writable() { # $1=dir
  local dir="$1" rc=0
  case "$dir" in /*) ;; *) return 1 ;; esac
  mkdir -p -- "$dir" 2>/dev/null || return 1
  _build_probe_dir=$(mktemp -d "$dir/.gavel-probe.XXXXXX" 2>/dev/null) || { _build_probe_dir=''; return 1; }
  { : >"$_build_probe_dir/probe"; } 2>/dev/null || rc=1
  rm -rf -- "$_build_probe_dir" 2>/dev/null || rc=1
  [ "$rc" -ne 0 ] || _build_probe_dir=''
  return "$rc"
}

# _sandbox_build_setup prepares a build inside the Codex macOS sandbox. It
# keeps each inherited cache that the build can write to and moves each other
# one into the build's own temporary folder, which a handled exit removes.
_sandbox_build_setup() {
  local owned="$_build_owned_dir" go_cache static_cache
  case "$owned" in /*) ;; *) owned="$PWD/$owned" ;; esac
  printf '%s\n' "$(yel7 "==> Codex sandbox: command installs use this build's temporary folder")"
  go_cache=$(go env GOCACHE 2>/dev/null) || go_cache=''
  if ! _sandbox_cache_writable "$go_cache"; then
    go_cache="$owned/go-cache"
    mkdir -p -- "$go_cache" || { printf 'build: create temporary Go build cache failed: %s\n' "$go_cache" >&2; return 1; }
    export GOCACHE="$go_cache"
  fi
  static_cache="${STATICCHECK_CACHE:-}"
  [ -n "$static_cache" ] || static_cache="${HOME:-}/Library/Caches/staticcheck"
  if ! _sandbox_cache_writable "$static_cache"; then
    static_cache="$owned/staticcheck-cache"
    mkdir -p -- "$static_cache" || { printf 'build: create temporary staticcheck cache failed: %s\n' "$static_cache" >&2; return 1; }
    export STATICCHECK_CACHE="$static_cache"
  fi
  printf '    Go build cache: %s\n' "$go_cache"
  printf '    staticcheck cache: %s\n\n' "$static_cache"
}

# _staticcheck_is_pinned succeeds when PATH is the pinned staticcheck: its
# build information names the pin's package and module version with no
# replacement, a patch version of the active Go minor version built it, and it
# starts. A release version reads go<major>.<minor> or go<major>.<minor>.<patch>;
# when either version is anything else, such as a release candidate, the two
# must be equal.
_staticcheck_is_pinned() { # $1=path
  local path="$1" package="${_staticcheck_pin%@*}" version="${_staticcheck_pin##*@}" info go_version
  [ -f "$path" ] && [ -x "$path" ] || return 1
  info=$(go version -m "$path" 2>/dev/null) || return 1
  go_version=$(go env GOVERSION 2>/dev/null) || return 1
  [ -n "$go_version" ] || return 1
  printf '%s\n' "$info" | LC_ALL=C awk -F '\t' -v package="$package" -v module="${package%/cmd/staticcheck}" \
    -v version="$version" -v go_version="$go_version" '
    # minor_line returns <major>.<minor> for a release version, or nothing.
    function minor_line(v,   part) {
      if (v !~ /^go[0-9]+\.[0-9]+(\.[0-9]+)?$/) return ""
      split(substr(v, 3), part, ".")
      return part[1] "." part[2]
    }
    NR == 1 {
      n = split($0, head, ": ")
      built = (head[n] == go_version || (minor_line(go_version) != "" && minor_line(head[n]) == minor_line(go_version)))
      next
    }
    $2 == "=>" { if (last == "mod") replaced = 1; next }
    { last = $2 }
    $2 == "path" { named = ($3 == package) }
    $2 == "mod" { pinned = ($3 == module && $4 == version) }
    END { exit !(built && named && pinned && !replaced) }
  ' || return 1
  "$path" -version >/dev/null 2>&1 || return 1
}

_ensure_staticcheck() { # $1=bin_dir $2=ext $3=sandboxed -> sets _staticcheck_path; stdout msgs
  # Run only the pinned version, never PATH's staticcheck or @latest. The
  # install needs the network, so it is skipped when the bin folder holds the
  # pin. The path comes back in a global, so no command substitution hides the
  # step's messages.
  local bin_dir="$1" ext="$2" sandboxed="${3:-0}" tools_dir
  _staticcheck_path="$bin_dir/staticcheck$ext"
  if _staticcheck_is_pinned "$_staticcheck_path"; then
    printf '    already installed: %s\n' "$(grn3 "$_staticcheck_pin")"
    return 0
  fi
  printf '    installing: %s\n' "$(grn3 "$_staticcheck_pin")"
  if [ "$sandboxed" -ne 1 ]; then
    run_streaming grn3 go install "$_staticcheck_pin" || return 1
    return 0
  fi
  # A sandboxed build never writes to the real bin folder.
  tools_dir="$_build_owned_dir/tools"
  case "$tools_dir" in /*) ;; *) tools_dir="$PWD/$tools_dir" ;; esac
  if ! mkdir -p -- "$tools_dir" || ! (export GOBIN="$tools_dir" && run_streaming grn3 go install "$_staticcheck_pin"); then
    printf 'Codex sandbox: run ./build.sh outside the sandbox once to install staticcheck.\n' >&2
    return 1
  fi
  _staticcheck_path="$tools_dir/staticcheck$ext"
}

_staticcheck_failure_hint() { # $1=staticcheck output -> stderr: export-data hint, or the plain failure line
  # A Go toolchain whose export data the pinned staticcheck cannot decode fails
  # every import with the same message. Name the pin, the active toolchain, and
  # both remedies instead of reporting it as ordinary findings.
  local version="${_staticcheck_pin##*@}"
  if printf '%s\n' "$1" | LC_ALL=C grep -Eq 'export data version [0-9]+ is greater than maximum supported version [0-9]+'; then
    printf 'staticcheck %s cannot decode export data from GOTOOLCHAIN=%s\n' "$version" "${GOTOOLCHAIN:-auto}" >&2
    printf 'fix: keep go.mod on a Go version this staticcheck release supports, or bump the staticcheck pin in build.sh after its release notes name this Go version\n' >&2
  else
    printf 'staticcheck found issues\n' >&2
  fi
}

# _lint_test_naming FILE... prints each line, outside comment lines and
# Historical: tails, with an _at<N> or _ac<N> identifier or a t.Run label that
# starts with an AT or AC number. Build such fixture strings from parts.
_lint_test_naming() {
  local found=0 file hits line
  local pattern='_[Aa][Tt][0-9]|_[Aa][Cc][0-9]|(^|[({;[:space:]])t[.]Run[(]["`]([Aa][Tt]|[Aa][Cc])[0-9]'
  for file in "$@"; do
    [ -f "$file" ] || continue
    hits=$(sed '
      s/^[[:space:]]*\/\/.*$//
      s/^[[:space:]]*\/[*].*$//
      s/^[[:space:]]*[*].*$//
      s/[[:space:]]*\/\/[[:space:]]*Historical:.*$//
      s/[[:space:]]*\/[*][[:space:]]*Historical:.*$//
    ' "$file" | grep -nE "$pattern" || true)
    [ -n "$hits" ] || continue
    printf '%s\n' "$hits" | while IFS= read -r line; do
      printf '%s:%s\n' "$file" "$line"
    done
    found=1
  done
  return "$found"
}

# --- release path ---

rel_usage() {
  printf '%s %s\n' "$(bold "$(whi5 'Usage:')")" 'rel vX.Y.Z "release message" --tree=TREE [--yes|-y]'
  _emit_usage_line '--tree=TREE' 'the tree that prep printed; release refuses any other'
  _emit_usage_line '-y, --yes' 'skip the approval prompt for an agent-run release'
  _emit_usage_line '-h, -?, --help' 'show this help'
  printf '\n%s\n' 'Release message must be 80 bytes or fewer.'
}

# rel_run TAG MESSAGE
# Release hooks for the shared release core.
_release_stack_validate() { # $1=tag $2=message
  _ensure_git_repo release
}

_release_stack_sequence() {
  if _release_has_utilities; then
    printf '%s\n' '- validate every utility declaration'
    printf '%s\n' '- compile each utility once from clean committed HEAD'
    printf '%s\n' '- validate version, help and provenance for every compiled utility'
    printf '%s\n' '- atomically install every validated utility'
  else
    printf '%s\n' '- release the library from its tag; compile and install no utility'
  fi
}

_release_stack_after_commit() { # $1=tag
  _release_compile_validate_install "$1" || {
    _failure 'release: utility compilation, validation, or installation failed; no tag or push was attempted'
    _failure 'recovery: fix the reported problem and rerun the same release command'
    return 1
  }
  _release_after_commit_done='release compilation and installation'
}

_release_stack_tag() { # $1=tag $2=message $3=completed steps
  _rel_step 'git tag' "$3" tag "$1"
}

rel_run() {
  local tag="$1" message="$2" rc=0 cleanup_rc=0 temp_root
  _build_install_temps=()
  temp_root=$(_release_temp_root release) || return 1
  _build_owned_dir=$(mktemp -d "$temp_root/gavel-go-release.XXXXXX") || {
    _failure 'release: create invocation-owned temporary directory failed'
    return 1
  }
  local TMPDIR="$temp_root"
  export TMPDIR
  trap '_cleanup_build_owned' EXIT
  trap '_release_signal_exit 129' HUP
  trap '_release_signal_exit 130' INT
  trap '_release_signal_exit 143' TERM
  _release_core_dir="$_build_owned_dir"
  _release_core_run "$tag" "$message" || rc=$?
  _cleanup_build_owned || cleanup_rc=$?
  trap - EXIT HUP INT TERM
  [ "$rc" -ne 0 ] && return "$rc"
  return "$cleanup_rc"
}

_release_signal_exit() { # $1=conventional signal exit status
  local status="$1"
  trap - EXIT HUP INT TERM
  if ! _cleanup_build_owned; then :; fi
  exit "$status"
}

# _rel_choose_branch_push — set _rel_push_branch_args to the branch push: the
# stack's push when the branch tracks an upstream, or a push that sets origin
# as the upstream when it has none.
_rel_choose_branch_push() {
  if git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
    _rel_push_branch_args=(push origin)
  else
    _rel_push_branch_args=(push -u origin HEAD)
  fi
}

_release_validate_prepared() { # $1=tag $2=message
  local tag="$1" message="$2" version="${1#v}" root="$PWD" path kind actual
  [ "$tag" = "v$version" ] && _is_strict_stable_semver "$version" || {
    _failure "release: tag must use strict stable SemVer: $(_go_quote "$tag")"
    return 1
  }
  _validate_release_message release "$message" || return 1
  _children_check_overrides release || return 1
  if git rev-parse -q --verify "refs/tags/$tag" >/dev/null 2>&1; then
    _failure "release: tag $tag already exists"
    return 1
  fi
  _prep_detect_version_targets "$root" release || return 1
  while IFS="$(printf '\t')" read -r path kind; do
    [ -n "$path" ] || continue
    case "$kind" in
    programVersion) actual=$(_extract_program_version "$path") || return 1 ;;
    readmeUsage) actual=$(_readme_usage_version "$path" "$(basename "$(dirname "$path")")") ;;
    *) actual='' ;;
    esac
    [ "$actual" = "$version" ] || {
      _failure "release: prepared $kind in $path is $(_go_quote "$actual"); require $(_go_quote "$version")"
      return 1
    }
  done <<EOF
$_prep_vtargets
EOF
  _validate_prepared_changelogs "$root" "$version" "$message" || return 1
}

_validate_binary_provenance() { # $1=binary $2=revision $3=label
  local binary="$1" revision="$2" label="$3" info
  info=$(go version -m "$binary" 2>/dev/null) || {
    _failure "release: read $label Go build information failed"
    return 1
  }
  printf '%s\n' "$info" | grep -Fq "vcs.revision=$revision" || {
    _failure "release: $label does not identify committed HEAD"
    return 1
  }
  printf '%s\n' "$info" | grep -Fq 'vcs.modified=false' || {
    _failure "release: $label build information is dirty"
    return 1
  }
}

_utility_count_label() { # $1=count -> "1 utility" or "<N> utilities"
  if [ "$1" -eq 1 ]; then
    printf '%s\n' '1 utility'
  else
    printf '%s utilities\n' "$1"
  fi
}

# _release_has_utilities succeeds when cmd/<target>/main.go exists.
_release_has_utilities() {
  local d
  for d in cmd/*/; do
    [ ! -f "${d}main.go" ] || return 0
  done
  return 1
}

_release_compile_validate_install() { # $1=tag
  local tag="$1" release_version="${1#v}" revision bin_dir ext d target version compiled output
  local targets=() versions=()
  for d in cmd/*/; do
    [ -f "${d}main.go" ] || continue
    targets+=("$(basename "$d")")
  done
  [ "${#targets[@]}" -gt 0 ] || {
    printf '\n%s\n' "$(yel7 '==> Release a library with no cmd/<target>/main.go from its tag alone')"
    return 0
  }
  local sorted
  sorted=$(printf '%s\n' "${targets[@]}" | LC_ALL=C sort)
  targets=()
  while IFS= read -r target || [ -n "$target" ]; do
    [ -n "$target" ] && targets+=("$target")
  done <<EOF
$sorted
EOF

  printf '\n%s\n' "$(yel7 '==> Validate release utility declarations')"
  _prep_detect_version_targets "$PWD" release || return 1
  for target in "${targets[@]}"; do
    version=$(_extract_program_version "cmd/$target/main.go" 'release: ') || return 1
    if printf '%s\n' "$_prep_vtargets" | cut -f1 | grep -Fxq "$PWD/cmd/$target/main.go" && [ "$version" != "$release_version" ]; then
      _failure "release: prep-changed utility $target version $version does not match $release_version"
      return 1
    fi
    versions+=("$version")
    printf '    %s: programVersion = %s\n' "$(cya4 "cmd/$target")" "$(grn3 "\"$version\"")"
  done

  revision=$(git rev-parse HEAD 2>/dev/null) || {
    _failure 'release: resolve committed HEAD failed'
    return 1
  }
  [ -z "$(git status --porcelain --untracked-files=all 2>/dev/null)" ] || {
    _failure 'release: require clean committed HEAD before compilation'
    return 1
  }
  bin_dir="$(go env GOPATH)/bin" || {
    _failure 'release: resolve GOPATH failed'
    return 1
  }
  ext=$(go env GOEXE) || {
    _failure 'release: resolve GOEXE failed'
    return 1
  }

  printf '\n%s\n' "$(yel7 '==> Compile release utilities')"
  local i=0
  for target in "${targets[@]}"; do
    compiled="$_build_owned_dir/$target$ext"
    run_streaming grn3 go build -mod=readonly -buildvcs=true -o "$compiled" -ldflags '-s -w' "./cmd/$target" || return 1
  done

  printf '\n%s\n' "$(yel7 '==> Validate compiled release utilities')"
  for target in "${targets[@]}"; do
    version="${versions[$i]}"
    compiled="$_build_owned_dir/$target$ext"
    _validate_utility_version_output "$compiled" "$target" "$version" || return 1
    _validate_utility_help_output "$compiled" "$target" "$version" || return 1
    _validate_binary_provenance "$compiled" "$revision" "compiled $target" || return 1
    i=$((i + 1))
  done
  printf '    verified: %s\n' "$(cya4 "$(_utility_count_label "${#targets[@]}")")"

  mkdir -p "$bin_dir" || {
    _failure "release: create install directory failed: $bin_dir"
    return 1
  }
  printf '\n%s\n' "$(yel7 '==> Install validated release utilities')"
  for target in "${targets[@]}"; do
    compiled="$_build_owned_dir/$target$ext"
    output="$bin_dir/$target$ext"
    _install_validated_utility "$compiled" "$output" "$target" || return 1
  done
  printf '    installed: %s to %s\n' "$(cya4 "$(_utility_count_label "${#targets[@]}")")" "$(cya4 "$bin_dir")"

}

_ensure_git_repo() { # $1=prefix
  [ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" = true ] && return 0
  _failure "$1: not inside a Git work tree; run it from the repository"
  return 1
}

# --- release-prep path ---

prep_usage() {
  cat <<'EOF'
prep vX.Y.Z "release message" [options]

Stages a release by bumping version constants, inserting a CHANGELOG row, and
deleting completed AC files, then prints the release command with the tree.

Flags:
  -h, -?, --help   show this help
  --dry-run, -n    print intended writes without modifying the working tree

Prints the canonical release command on success. Does not run the release
itself — present the printed command for the director to run.

Release message must be 80 bytes or fewer.
Release message must be one table-safe line.
EOF
}

# prep_run DRY VERSION MESSAGE.
prep_run() {
  _prep_check_changelog_link CHANGELOG.md || { _failure "prep: $_prep_cl_err"; return 1; }
  local dry="$1" version="$2" message="$3" rc=0 cleanup_rc=0 temp_root
  temp_root=$(_release_temp_root prep) || return 1
  _prep_owned_dir=$(mktemp -d "$temp_root/gavel-go-prep.XXXXXX") || {
    printf 'prep: create invocation-owned temporary directory failed\n' >&2
    return 1
  }
  local TMPDIR="$temp_root"
  export TMPDIR
  trap '_cleanup_prep_owned' EXIT
  trap '_prep_signal_exit 129' HUP
  trap '_prep_signal_exit 130' INT
  trap '_prep_signal_exit 143' TERM
  _prep_writing=0
  _prep_run_inner "$dry" "$version" "$message" || rc=$?
  if [ "$rc" -ne 0 ] && [ "$_prep_writing" -eq 1 ]; then
    local path
    printf 'prep: failed after it began writing; to restore the planned files as they were before prep, run this\nfrom the repository root before you edit them; it overwrites them:\n  git --literal-pathspecs restore --source=%s --worktree --' "$_prep_before_tree" >&2
    while IFS= read -r path; do [ -z "$path" ] || printf ' %s' "$(_shell_quote "$path")" >&2; done <<EOF
$_prep_required_paths
EOF
    printf '\n' >&2
  fi
  _cleanup_prep_owned || cleanup_rc=$?
  trap - EXIT HUP INT TERM
  [ "$rc" -ne 0 ] && return "$rc"
  return "$cleanup_rc"
}

_prep_run_inner() {
  local dry="$1" version="$2" message="$3"
  local root="$PWD"
  local vstripped="${version#v}"

  # Phase 1: validate inputs.
  if ! _is_strict_stable_semver "$vstripped" || [ "$version" != "v$vstripped" ]; then
    printf 'prep: version must match strict vMAJOR.MINOR.PATCH: %s\n' "$(_go_quote "$version")" >&2
    return 1
  fi
  _validate_release_message prep "$message" || return 1
  _children_check_overrides prep || return 1

  # Phase 2: validate git state and the Go module major version.
  local _prep_base
  _prep_validate_git_state "$root" "$version" || return 1
  _prep_validate_module_major "$root" "$version" || return 1

  # Phase 2b: scan Markdown for bare AC, AT, and IE identifiers, then check
  # plan.md, before any write.
  _bare_id_check || return 1
  _plan_check || return 1

  # Phase 3: detect version targets (+ warning). Called directly (not in a
  # command substitution) so the _prep_warning/_prep_vtargets globals propagate.
  _prep_detect_version_targets "$root" prep || return 1
  local vtargets="$_prep_vtargets"
  [ -n "$_prep_warning" ] && printf '%s\n' "$_prep_warning"
  _prep_validate_version_plan "$vtargets" "$vstripped" || return 1
  _prep_validate_readme_usage "$root" "$vtargets" "$vstripped" || return 1

  # Phase 4: detect CHANGELOG targets (+ idempotency guard). Direct call so
  # _prep_cl_err/_prep_ctargets propagate.
  _prep_detect_changelog_targets "$root" "$version" || {
    printf 'prep: detect CHANGELOG targets: %s\n' "$_prep_cl_err" >&2
    return 1
  }
  local ctargets="$_prep_ctargets"

  # Phase 5: parse AC refs and require one selected AC file per unique ref.
  local acnums acfiles
  acnums=$(_prep_parse_ac_refs "$message")
  acfiles=$(_prep_find_ac_files "$root" "$acnums")
  _prep_validate_ac_selection "$root" "$acnums" "$acfiles" || return 1

  if [ "$dry" -eq 1 ]; then
    _prep_print_dry_run "$vtargets" "$ctargets" "$vstripped" "$message" "$acfiles"
    _prep_emit_prep_command "$version" "$message"
    return 0
  fi

  # Phase 6: capture the pre-write tree and list the planned paths. The dry
  # run skips it, so a dry run writes no Git objects; prep still fails here
  # before it edits any file.
  _prep_plan_begin "$root" "$vtargets" "$ctargets" "$acfiles" || return 1
  _prep_writing=1

  # Phase 7a: apply version bumps.
  local path kind
  while IFS="$(printf '\t')" read -r path kind; do
    [ -n "$path" ] || continue
    _prep_apply_version_bump "$path" "$kind" "$vstripped" || {
      printf 'prep: bump %s: %s\n' "$path" "$_prep_bump_err" >&2
      return 1
    }
  done <<EOF
$vtargets
EOF

  # Phase 7b: insert CHANGELOG rows.
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    _prep_apply_changelog_insert "$path" "$vstripped" "$message" || {
      printf 'prep: insert CHANGELOG row in %s: %s\n' "$path" "$_prep_cl_err" >&2
      return 1
    }
  done <<EOF
$ctargets
EOF

  # Phase 7c: delete AC files.
  _prep_delete_ac_files "$acfiles" || return 1

  # Phase 8: reject a changed path outside the plan, a missing CHANGELOG row,
  # a remaining AC file, or a version target that does not hold the version.
  _prep_plan_verify "$ctargets" "$vstripped" "$message" "$acfiles" '' || return 1
  _prep_verify_version_targets "$vtargets" "$vstripped" || return 1
  while IFS="$(printf '\t')" read -r path kind; do
    [ "$kind" = readmeUsage ] && printf 'prep: verified README usage line in %s\n' "${path#"$root"/}"
  done <<EOF
$vtargets
EOF

  # Phase 9: emit the Package report.
  _prep_emit_package_report "$version" "$message"
}

# --- clean-tag prep (one fragment in every build script) ---
# Keep Git diagnostics out of the data. A warning may mean Git omitted a ref
# or a path even though the command succeeded.
_prep_tag_read() { # output variable, operation, git arguments...
  local -n result=$1
  local operation="$2"
  shift 2
  if ! result=$(git "$@" 2>"$tag_errors") || [[ -s $tag_errors ]]; then
    cat "$tag_errors" >&2
    _failure "prep: cannot read $operation; check the references and repository access"
    return 1
  fi
}

# mapfile can report success after a short read. Require the final marker.
_prep_tag_rows() {
  if ! mapfile -t rows <<<"$1"$'\n.' || (( ${#rows[@]} < 2 )) || [[ ${rows[-1]} != . ]]; then
    _failure "prep: cannot read $2; check temporary storage"
    return 1
  fi
  unset 'rows[-1]'
}

# Some Git versions silently skip inaccessible loose refs. Check the common
# tag directory as well as the Git listing. Older Git echoes unknown options.
_prep_check_tag_store() {
  local format root path other
  _prep_tag_read format 'reference format' rev-parse --show-ref-format || return 1
  case "$format" in
    reftable)
      # The ordinary iterator omits dangling symbolic tags. Git's connectivity
      # check sees them even though reftable has no loose files to inspect.
      local diagnostics
      if ! git fsck --connectivity-only --no-reflogs --no-dangling --no-progress >"$tag_errors" 2>&1 ||
        ! diagnostics=$(<"$tag_errors"); then
        cat "$tag_errors" >&2
        _failure 'prep: cannot read tag references; check the references and repository access'
        return 1
      fi
      # Another worktree may be unborn even when the current one has commits.
      if [[ -n $diagnostics ]]; then
        _prep_tag_rows "$diagnostics" 'tag references' || return 1
        for other in "${rows[@]}"; do
          case "$other" in
            'notice: worktrees/'?*'/HEAD points to an unborn branch ('*')'|\
            'notice: main-worktree/HEAD points to an unborn branch ('*')') continue ;;
            'notice: HEAD points to an unborn branch '*|'notice: No default references')
              [[ -z $head ]] && continue ;;
          esac
          _failure "prep: cannot read tag references: $other; check the references and repository access"
          return 1
        done
      fi
      return 0 ;;
    files|--show-ref-format) ;;
    *) _failure "prep: cannot read reference format: $format"; return 1 ;;
  esac
  _prep_tag_read root 'tag directory' rev-parse --git-path refs/tags || return 1
  [[ -n $root ]] || { _failure 'prep: cannot read tag directory'; return 1; }
  if [[ ! -e $root && ! -L $root && -x ${root%/*} ]]; then return 0; fi
  shopt -s nullglob globstar
  for path in "$root" "$root"/**/*; do
    if [[ -d $path ]]; then
      [[ -r $path && -x $path ]] && continue
    elif [[ $path != "$root" && -f $path && -r $path ]]; then
      [[ $path == *.lock || -n ${listed_tags[${path#"$root"/}]+yes} ]] && continue
      # macOS can expose a different Unicode spelling of the same tag.
      for other in "${tags[@]}"; do
        [[ $path -ef "$root/$other" ]] && continue 2
      done
    fi
    _failure "prep: cannot read tag path $path; check the reference and access permissions"
    return 1
  done
}

# Compare only with the already verified HEAD. Resolve all tag targets in one
# batch. ^{} peels nested annotations without requiring a commit target.
_prep_refuse_nothing() {
  (
    local head="$1" temp tag_errors name refs oid ref targets='' objects type status
    local -a tags=() rows=() ids=()
    local -A listed_tags=()
    local -x LC_ALL=C GIT_OPTIONAL_LOCKS=0 GIT_NO_LAZY_FETCH=1
    for name in "${!GIT_TRACE@}"; do unset "$name"; done
    # Override Trace2 targets configured outside the repository as well.
    export GIT_TRACE2=0 GIT_TRACE2_EVENT=0 GIT_TRACE2_PERF=0
    temp=$(_release_temp_root prep) || return 1
    tag_errors=$(mktemp "$temp/gavel-tag-check.XXXXXX") || {
      _failure 'prep: cannot create temporary file for Git diagnostics'
      return 1
    }
    trap 'rm -f -- "$tag_errors"' EXIT

    _prep_tag_read refs 'tags' for-each-ref --sort=refname --format='%(objectname) %(refname)' refs/tags/ || return 1
    if [[ -n $refs ]]; then
      _prep_tag_rows "$refs" 'tag listing' || return 1
      local row
      for row in "${rows[@]}"; do
        oid=${row%% *}
        ref=${row#* }
        if [[ ! $oid =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ || $ref != refs/tags/?* ]]; then
          _failure "prep: cannot read tag listing: $ref; check the references"
          return 1
        fi
        name=${ref#refs/tags/}
        tags+=("$name")
        ids+=("$oid")
        listed_tags["$name"]=1
        targets+="$oid^{}"$'\n'
      done
    fi
    if (( ! ${#tags[@]} )); then
      _prep_check_tag_store
      return $?
    fi

    local i=0 match=''
    if ! _prep_tag_read objects 'tag targets' cat-file --batch-check='%(objectname) %(objecttype)' <<<"${targets%$'\n'}"; then
      # A broken annotation can make Git report only an object ID.
      for i in "${!ids[@]}"; do
        if ! git cat-file -t "${ids[i]}^{}" >/dev/null 2>&1; then
          _failure "prep: cannot read tag target refs/tags/${tags[i]}; check the reference and its object"
          break
        fi
      done
      return 1
    fi
    _prep_tag_rows "$objects" 'tag targets' || return 1
    if (( ${#rows[@]} != ${#tags[@]} )); then
      _failure 'prep: cannot read tag targets; check the references and temporary storage'
      return 1
    fi
    for row in "${rows[@]}"; do
      oid=${row%% *}
      type=${row#* }
      if [[ ! $oid =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ || ! $type =~ ^(commit|tree|blob)$ ]]; then
        _failure "prep: cannot read tag target refs/tags/${tags[i]}; check the reference and its object"
        return 1
      fi
      if [[ $type == commit && $oid == "$head" && -z $match ]]; then match=${tags[i]}; fi
      (( i += 1 ))
    done
    _prep_check_tag_store || return 1
    [[ -n $match ]] || return 0
    _prep_tag_read status 'working tree status' status --porcelain --untracked-files=normal || return 1
    if [[ -n $status ]]; then
      local record='^(\?\?|[MTADRCU][ MTADRCU]| [MTADRCU]) .+'
      _prep_tag_rows "$status" 'working tree status' || return 1
      for row in "${rows[@]}"; do
        if [[ ! $row =~ $record ]]; then
          _failure 'prep: cannot read working tree status; check Git porcelain output'
          return 1
        fi
      done
      return 0
    fi
    _failure "prep: nothing to release: HEAD is at $match and working tree is clean"
    return 1
  )
}
# --- end clean-tag prep ---

_prep_validate_git_state() { # $1=root $2=version
  local prep_branch
  _ensure_git_repo prep && _checked_head prep prep_branch _prep_base allow-detached || return 1
  (
    cd "$1" || exit 1
    if git rev-parse -q --verify "refs/tags/$2" >/dev/null 2>&1; then
      printf 'prep: tag %s already exists\n' "$2" >&2
      exit 1
    fi
    _prep_refuse_nothing "$_prep_base"
  )
}


# _prep_validate_module_major ROOT VERSION — Go rejects a v2-or-later tag unless
# the module path ends in the matching /v<major> segment. A repository without
# a go.mod module line passes.
_prep_validate_module_major() { # $1=root $2=version (vMAJOR.MINOR.PATCH)
  local root="$1" version="$2" major modpath required
  major="${version#v}"
  major="${major%%.*}"
  [ "$major" -ge 2 ] || return 0
  modpath=$(_go_module "$root")
  [ -n "$modpath" ] || return 0
  case "$modpath" in
  */v"$major") return 0 ;;
  esac
  required="$(_go_module "$root" strip)/v$major"
  {
    printf 'prep: tag %s requires go.mod module path %s; go.mod declares %s\n' "$version" "$required" "$modpath"
    printf '  Go rejects a v%s tag unless the module path ends in /v%s\n' "$major" "$major"
    printf '  to release %s: set the go.mod module line to %s and update its imports\n' "$version" "$required"
    printf '  to keep %s: choose a v0 or v1 tag; go install %s/...@latest still resolves\n' "$modpath" "$modpath"
  } >&2
  return 1
}

# Validate every utility before selecting which versions prep may change.
# Set _prep_vtargets and _prep_warning for the caller.
_prep_detect_version_targets() {
  local root="$1"
  _prep_warning=''
  local base
  base=$(_go_module "$root" strip)
  base=${base##*/}

  local pv=() d name mainp
  for d in "$root"/cmd/*/; do
    [ -d "$d" ] || continue
    name=$(basename "$d")
    mainp="$root/cmd/$name/main.go"
    [ -f "$mainp" ] || continue
    _extract_program_version "$mainp" "$2: " >/dev/null || return 1
    pv+=("$mainp")
  done

  local primary='' secondaries=() p
  local primary_path="$root/cmd/$base/main.go"
  if [ -n "$base" ]; then
    for p in ${pv[@]+"${pv[@]}"}; do
      if [ "$p" = "$primary_path" ]; then primary="$p"; else secondaries+=("$p"); fi
    done
  fi

  local targets=()
  local tab
  tab=$(printf '\t')
  if [ -n "$primary" ]; then
    targets+=("$primary${tab}programVersion")
    if [ "${#secondaries[@]}" -gt 0 ]; then
      local joined
      joined=$(_join_comma_space "${secondaries[@]}")
      _prep_warning="primary cmd/$base/main.go bumped; ${#secondaries[@]} secondary programVersion target(s) skipped (independent versioning, each utility owns its own version per its own AC). Skipped: $joined"
    fi
  elif [ "${#pv[@]}" -eq 1 ]; then
    targets+=("${pv[0]}${tab}programVersion")
  elif [ "${#pv[@]}" -gt 1 ]; then
    local hint='no go.mod-derived primary cmd'
    [ -n "$base" ] && hint="no primary cmd/$base/main.go"
    local joined
    joined=$(_join_comma_space ${pv[@]+"${pv[@]}"})
    _prep_warning="multi-utility repo detected (${#pv[@]} programVersion targets, $hint): per-utility programVersion bumps skipped (each utility owns its own version per its own AC). Skipped: $joined"
  fi

  # README usage lines: for each bumped utility whose cmd/<name>/README.md opens
  # its first "### Usage" text fence with "<name> v<old>", plan a rewrite of that
  # line so the canon help probe keeps matching after the bump.
  local entry tpath tkind uname ureadme readme_targets=()
  for entry in ${targets[@]+"${targets[@]}"}; do
    tpath=${entry%%"$tab"*}
    tkind=${entry#*"$tab"}
    [ "$tkind" = programVersion ] || continue
    uname=$(basename "$(dirname "$tpath")")
    ureadme="$root/cmd/$uname/README.md"
    [ -f "$ureadme" ] || continue
    if [ "$(_readme_usage_line "$ureadme")" = "$uname v$(_extract_program_version "$tpath")" ]; then
      readme_targets+=("$ureadme${tab}readmeUsage")
    fi
  done
  targets+=(${readme_targets[@]+"${readme_targets[@]}"})

  if [ "${#targets[@]}" -gt 0 ]; then
    _prep_vtargets=$(printf '%s\n' "${targets[@]}" | LC_ALL=C sort)
  else
    _prep_vtargets=''
  fi
}

_prep_validate_readme_usage() { # $1=root $2=targets $3=requested version
  local root="$1" targets="$2" requested="$3" path kind uname readme current line tab
  tab=$(printf '\t')
  while IFS="$tab" read -r path kind; do
    [ -n "$path" ] || continue
    [ "$kind" = programVersion ] || continue
    uname=$(basename "$(dirname "$path")")
    readme="$root/cmd/$uname/README.md"
    [ -f "$readme" ] || continue
    current=$(_extract_program_version "$path")
    line=$(_readme_usage_line "$readme")
    case "$line" in
    "$uname v$current" | "$uname v$requested") ;;
    *)
      printf 'prep: cmd/%s/README.md %s text block must open with "%s v%s" (found "%s"); paste the plain help output there and retry\n' \
        "$uname" "'### Usage'" "$uname" "$current" "$line" >&2
      return 1
      ;;
    esac
  done <<EOF
$targets
EOF
}

_prep_validate_version_plan() { # $1=targets $2=requested version
  local targets="$1" requested="$2" path kind current tab
  tab=$(printf '\t')
  while IFS="$tab" read -r path kind; do
    [ -n "$path" ] || continue
    case "$kind" in
    programVersion)
      current=$(_extract_program_version "$path" 'prep: ') || return 1
      ;;
    readmeUsage) current=$(_readme_usage_version "$path" "$(basename "$(dirname "$path")")") ;;
    *)
      printf 'prep: unknown version target kind: %s\n' "$kind" >&2
      return 1
      ;;
    esac
    if ! _is_strict_stable_semver "$current"; then
      printf 'prep: %s has invalid %s %s; require strict stable SemVer\n' "$path" "$kind" "$(_go_quote "$current")" >&2
      return 1
    fi
    if [ "$current" = "$requested" ]; then
      printf 'prep: %s %s already equals requested version %s\n' "$path" "$kind" "$requested" >&2
      return 1
    fi
  done <<EOF
$targets
EOF
}

_join_comma_space() {
  local out='' a
  for a in "$@"; do
    if [ -z "$out" ]; then out="$a"; else out="$out, $a"; fi
  done
  printf '%s' "$out"
}

_prep_detect_changelog_targets() { # $1=root $2=version -> sets _prep_ctargets/_prep_cl_err
  local root="$1" vstripped="${2#v}"
  _prep_cl_err=''
  _prep_ctargets=''
  _changelog_prep_check "$root/CHANGELOG.md" "$vstripped" || return 1
  _prep_ctargets="$root/CHANGELOG.md"
}

_validate_prepared_changelogs() { # $1=root $2=version $3=message
  local path="$1/CHANGELOG.md"
  [ -f "$path" ] || {
    _failure 'release: no canonical CHANGELOG.md target was found'
    return 1
  }
  _validate_changelog_release_row "$path" "$2" "$3" || {
    printf 'release: %s\n' "$_prep_cl_err" >&2
    return 1
  }
}

# _prep_verify_version_targets checks that each resulting version target holds
# the release version.
_prep_verify_version_targets() { # vtargets version
  local vtargets="$1" version="$2"
  local path kind actual tab
  tab=$(printf '\t')
  while IFS="$tab" read -r path kind; do
    [ -n "$path" ] || continue
    case "$kind" in
    programVersion) actual=$(_extract_program_version "$path") || return 1 ;;
    readmeUsage) actual=$(_readme_usage_version "$path" "$(basename "$(dirname "$path")")") ;;
    *) actual='' ;;
    esac
    if [ "$actual" != "$version" ] || ! _is_strict_stable_semver "$actual"; then
      printf 'prep: resulting %s in %s does not equal strict version %s\n' "$kind" "$path" "$version" >&2
      return 1
    fi
  done <<EOF
$vtargets
EOF
}

_prep_apply_readme_usage() { # $1=README path $2=vstripped
  local path="$1" v="$2" uname line tmp
  uname=$(basename "$(dirname "$path")")
  line=$(_readme_usage_line "$path")
  case "$line" in
  "$uname v"*) ;;
  *)
    _prep_bump_err="no '### Usage' text fence opening with $uname v<version> in $path"
    return 1
    ;;
  esac
  tmp=$(mktemp "$(_tmp_root)/prep-readme.XXXXXX")
  if ! usage_line="$uname v$v" awk '
    BEGIN { line = ENVIRON["usage_line"] }
    state == 0 && /^### Usage$/ { state = 1 }
    state == 1 && /^```text$/ { state = 2; print; next }
    state == 2 { if ($0 !~ /^```$/) $0 = line; state = 3 }
    { print }
  ' "$path" >"$tmp"; then
    rm -f "$tmp"; _prep_bump_err="awk failed on $path"; return 1
  fi
  if ! cat "$tmp" 2>/dev/null >"$path"; then rm -f "$tmp"; _prep_bump_err="write failed: $path"; return 1; fi
  rm -f "$tmp"
}

_prep_apply_version_bump() { # $1=path $2=kind $3=vstripped
  local path="$1" kind="$2" v="$3"
  _prep_bump_err=''
  if [ "$kind" = readmeUsage ]; then
    _prep_apply_readme_usage "$path" "$v"
    return
  fi
  if [ "$kind" != programVersion ]; then
    _prep_bump_err="unknown version target kind: $kind"
    return 1
  fi
  local info offset old tmp
  info=$(_extract_program_version "$path" 'prep: ' position) || {
    _prep_bump_err="cannot locate the version literal"; return 1
  }
  offset=${info%% *}
  old=${info#* }
  tmp=$(mktemp "$(_tmp_root)/prep-bump.XXXXXX") || {
    _prep_bump_err="cannot create temporary file"; return 1
  }
  if ! { head -c "$offset" "$path" && printf '%s' "$v" &&
    tail -c "+$((offset + ${#old} + 1))" "$path"; } >"$tmp"; then
    rm -f "$tmp"; _prep_bump_err="version rewrite failed on $path"; return 1
  fi
  if ! cat "$tmp" 2>/dev/null >"$path"; then rm -f "$tmp"; _prep_bump_err="write failed: $path"; return 1; fi
  rm -f "$tmp"
}

# A dry run prepares no tree, so it prints the prep command, not the release one.
_prep_emit_prep_command() { # $1=version $2=message
  printf '\nprep command:\n  ./build.sh prep %s %s\n' "$1" "$(_shell_quote "$2")"
}

_prep_print_dry_run() { # vtargets ctargets vstripped message acfiles
  local vtargets="$1" ctargets="$2" vstripped="$3" message="$4" acfiles="$5"
  local path kind p tab
  tab=$(printf '\t')
  printf '\n--- dry run (no writes) ---\n'
  printf 'version bumps:\n'
  while IFS="$tab" read -r path kind; do
    [ -n "$path" ] && printf '  %s → %s (%s)\n' "$path" "$vstripped" "$kind"
  done <<EOF
$vtargets
EOF
  printf 'CHANGELOG inserts:\n'
  while IFS= read -r p; do
    [ -n "$p" ] && printf '  %s: | %s | %s |\n' "$p" "$vstripped" "$message"
  done <<EOF
$ctargets
EOF
  printf 'AC deletions:\n'
  while IFS= read -r p; do
    [ -n "$p" ] && printf '  delete %s\n' "$p"
  done <<EOF
$acfiles
EOF
  printf -- '--- end dry run ---\n'
}

# --- dispatch ---

# _go_workspace_file prints the go.work file that `go env GOWORK` would name:
# $GOWORK when set, nothing when it is off, else the nearest go.work upward.
_go_workspace_file() {
  local work="${GOWORK-}" dir
  case "$work" in
  off) return 0 ;;
  '' | auto)
    dir=$(pwd -P) || return 0
    while :; do
      if [ -f "$dir/go.work" ]; then
        printf '%s\n' "$dir/go.work"
        return 0
      fi
      [ "$dir" != / ] || return 0
      dir=$(dirname "$dir")
    done
    ;;
  *) [ ! -f "$work" ] || printf '%s\n' "$work" ;;
  esac
}

# _go_workspace_uses prints each directory that a go.work file uses.
_go_workspace_uses() { # $1=go.work path
  awk -v dir="$(dirname "$1")" '
    /^[[:space:]]*\/\// { next }
    /^[[:space:]]*use[[:space:]]*\(/ { block = 1; next }
    block && /^[[:space:]]*\)/ { block = 0; next }
    { path = "" }
    block { path = $1 }
    !block && $1 == "use" { path = $2 }
    path != "" {
      gsub(/"/, "", path)
      if (path !~ /^\//) path = dir "/" path
      print path
    }
  ' "$1"
}

# _go_workspace_child prints the first declared child that the go.work
# workspace uses, or nothing.
_go_workspace_child() {
  local children work path entry
  children=$(_children_dirs build) || return 1
  [ -n "$children" ] || return 0
  work=$(_go_workspace_file)
  [ -n "$work" ] || return 0
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    entry=$(_children_owner "$children" "$path")
    if [ -n "$entry" ]; then
      printf '%s\n' "$entry"
      return 0
    fi
  done <<EOF
$(_go_workspace_uses "$work")
EOF
}

# _child_override_candidates prints "<override><TAB><path>" for each Go local
# override: go.mod replace directives with a filesystem path, and go.work uses.
_child_override_candidates() {
  local work path
  if [ -f go.mod ]; then
    awk '
      /^[[:space:]]*\/\// { next }
      /^[[:space:]]*replace[[:space:]]*\(/ { block = 1; next }
      block && /^[[:space:]]*\)/ { block = 0; next }
      (block || $1 == "replace") && index($0, "=>") {
        target = substr($0, index($0, "=>") + 2)
        sub(/^[[:space:]]+/, "", target)
        split(target, parts, /[[:space:]]+/)
        path = parts[1]
        gsub(/"/, "", path)
        if (path ~ /^(\.\.?(\/|$)|\/)/) print "go.mod replace\t" path
      }
    ' go.mod
  fi
  work=$(_go_workspace_file)
  [ -n "$work" ] || return 0
  while IFS= read -r path; do
    [ -z "$path" ] || printf 'go.work use\t%s\n' "$path"
  done <<EOF
$(_go_workspace_uses "$work")
EOF
}

# _child_override_recovery names the Go pin update that replaces an override.
_child_override_recovery() { # $1=child entry
  local module
  module=$(_go_module "$1")
  [ -n "$module" ] || module='<module>'
  printf 'remove the override, then move the pin with go mod edit -dropreplace=%s when a replace exists and go get %s@<tag>' "$module" "$module"
}

# --- child repositories (identical in every CODE stack build script) ---

# _children_fail prints one child-build failure with its recovery action.
_children_fail() {
  printf 'build: %s\n' "$1" >&2
}

# _children_validate checks gavel/children.txt: the gavel-children-v1 header,
# a final newline, and unique, byte-sorted, slash-normalized relative paths.
_children_validate() { # $1=registry
  local registry="$1" first=1 previous='' entry rest part named
  if [ ! -s "$registry" ] || [ -n "$(tail -c 1 "$registry")" ]; then
    _children_fail "$registry: require the gavel-children-v1 header and a final newline"
    return 1
  fi
  while IFS= read -r entry; do
    if [ "$first" -eq 1 ]; then
      first=0
      [ "$entry" = gavel-children-v1 ] || {
        _children_fail "$registry: first line must be gavel-children-v1"
        return 1
      }
      continue
    fi
    case "$entry" in
    '' | /* | */ | *\\* | *[[:cntrl:]]*)
      _children_fail "$registry: entry '$entry' must be a nonempty relative path without a backslash, a control character, or a leading or trailing slash"
      return 1
      ;;
    esac
    named=0
    rest="$entry/"
    while [ -n "$rest" ]; do
      part="${rest%%/*}"
      rest="${rest#*/}"
      case "$part" in
      '' | .)
        _children_fail "$registry: entry '$entry' contains an empty or '.' component"
        return 1
        ;;
      ..)
        [ "$named" -eq 0 ] || {
          _children_fail "$registry: entry '$entry' contains '..' after a directory name"
          return 1
        }
        ;;
      *) named=1 ;;
      esac
    done
    [ "$named" -eq 1 ] || {
      _children_fail "$registry: entry '$entry' names no directory"
      return 1
    }
    if [ -n "$previous" ] && ! [ "$previous" \< "$entry" ]; then
      _children_fail "$registry: entries must be unique and byte-sorted"
      return 1
    fi
    previous="$entry"
  done <"$registry"
}

# _children_run_build runs one child repository's build.sh from its root.
_children_run_build() { # $1=child directory
  (cd "$1" && ./build.sh)
}

# _build_children runs each declared child repository's build.sh before the
# parent build. The arguments name the stack's build tooling, which must match
# the child's copy byte for byte.
_build_children() { # $@=tooling paths
  local registry='gavel/children.txt'
  [ -e "$registry" ] || return 0
  _children_validate "$registry" || return 1
  local parent child entry file first=1 entries=()
  parent=$(pwd -P) || return 1
  while IFS= read -r entry; do
    if [ "$first" -eq 1 ]; then
      first=0
      continue
    fi
    entries+=("$entry")
  done <"$registry"
  [ "${#entries[@]}" -gt 0 ] || return 0
  for entry in "${entries[@]}"; do
    if [ ! -e "$entry" ] && [ ! -L "$entry" ]; then
      _children_fail "child $entry is missing; clone the child repository at $entry, or remove its line from $registry"
      return 1
    fi
    child=$(cd "$entry" 2>/dev/null && pwd -P) || {
      _children_fail "child $entry is not a directory; restore the child repository or remove its line from $registry"
      return 1
    }
    case "$child/" in "$parent/"*)
      _children_fail "child $entry is inside this repository; keep a child repository outside its parent"
      return 1
      ;;
    esac
    case "$parent/" in "$child/"*)
      _children_fail "child $entry contains this repository; declare a separate repository beside the parent"
      return 1
      ;;
    esac
    for file in "$@"; do
      cmp -s "$file" "$child/$file" || {
        _children_fail "child $entry: $file differs from this repository's copy; copy this repository's $file into the child"
        return 1
      }
    done
    printf '%s\n' "$(yel7 "==> Build child repository $entry")"
    _children_run_build "$child" || {
      _children_fail "child $entry: build failed; fix the child repository and rerun ./build.sh"
      return 1
    }
    printf '\n'
  done
}

# _children_dirs prints "<entry><TAB><directory>" for each declared child,
# after validating gavel/children.txt. A missing child folder fails, since an
# override into it could not be matched.
_children_dirs() { # $1=build|prep|release
  local registry='gavel/children.txt' entry dir first=1
  [ -e "$registry" ] || return 0
  _children_validate "$registry" || return 1
  while IFS= read -r entry; do
    if [ "$first" -eq 1 ]; then
      first=0
      continue
    fi
    dir=$(cd "$entry" 2>/dev/null && pwd -P) || {
      printf '%s: child %s is missing; clone the child repository at %s, or remove its line from %s\n' "$1" "$entry" "$entry" "$registry" >&2
      return 1
    }
    printf '%s\t%s\n' "$entry" "$dir"
  done <"$registry"
}

# _children_owner prints the declared child entry whose directory holds path.
_children_owner() { # $1=_children_dirs output $2=path
  local resolved entry dir
  resolved=$(cd "$2" 2>/dev/null && pwd -P) || return 0
  while IFS="$(printf '\t')" read -r entry dir; do
    [ -n "$entry" ] || continue
    case "$resolved/" in "$dir/"*)
      printf '%s\n' "$entry"
      return 0
      ;;
    esac
  done <<EOF
$1
EOF
}

# _children_check_overrides stops prep or release when a local override from
# this stack's _child_override_candidates hook resolves to a declared child.
_children_check_overrides() { # $1=prep|release
  local label="$1" children candidates kind path entry found=0
  children=$(_children_dirs "$label") || return 1
  [ -n "$children" ] || return 0
  candidates=$(_child_override_candidates) || return 1
  while IFS="$(printf '\t')" read -r kind path; do
    [ -n "$kind" ] || continue
    entry=$(_children_owner "$children" "$path")
    [ -n "$entry" ] || continue
    printf '%s: %s %s builds against declared child %s; %s\n' "$label" "$kind" "$path" "$entry" "$(_child_override_recovery "$entry")" >&2
    found=1
  done <<EOF
$candidates
EOF
  [ "$found" -eq 0 ]
}

# --- end child repositories ---

# --- bare identifier scan ---
# Flags bare AC, AT, and IE identifiers in governed Markdown outside the places
# that the AGENTS.md bare-identifier rules allow. Governed Markdown is the root
# AGENTS.md, README.md, arch.md, plan.md, history.md, and CHANGELOG.md, plus
# every Markdown file under gavel/. A link counts by its own path. Every other
# Markdown file is outside the scan. A child repository gets no allowance, as
# its parent's AGENTS.md requires. Part numbers are not scanned because canon
# defines no written form for them.

# _bare_id_is_child succeeds when AGENTS.md is the gavel child pointer, whose
# sentence sits under the heading; a quote of it lower down does not count.
_bare_id_is_child() {
  [ -f AGENTS.md ] && head -n 3 AGENTS.md | LC_ALL=C grep '^This repository is a gavel child repository\.' >/dev/null
}

# _markdown_git streams paths untouched. Git can warn about an incomplete
# listing and still exit zero. Keep traces visible on their original channel.
_markdown_git() {
  (
    local paths line failed=0
    # Let Bash allocate a descriptor above the ones Git accepts for tracing.
    exec {paths}>&1 || return 1
    LC_ALL=C GIT_OPTIONAL_LOCKS=0 git "$@" 2>&1 >&"$paths" | {
      while IFS= read -r line || [ -n "$line" ]; do
        printf '%s\n' "$line" >&2
        case "$line" in warning:* | error:* | fatal:*) failed=1 ;; esac
      done
      [ "$failed" -eq 0 ]
    }
  )
}

# _list_files prints each tracked or unignored path that matches the glob,
# NUL-delimited. Outside a Git work tree it lists every match under the current
# directory except in .git, node_modules, and vendor.
_list_files() { # $1=glob
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if [ "$1" = '*.md' ]; then
      # Do not ask Git to open unrelated trees, including fixture directories.
      GIT_LITERAL_PATHSPECS=0 GIT_ICASE_PATHSPECS=0 _markdown_git \
        ls-files -z --cached --others --exclude-standard -- \
        AGENTS.md README.md arch.md plan.md history.md CHANGELOG.md ':(glob)gavel/**/*.md' \
        ':(exclude,glob)*.md/**' ':(exclude,glob)gavel/**/testdata' ':(exclude,glob)gavel/**/testdata/**'
    else
      git ls-files -z --cached --others --exclude-standard -- "$1"
    fi
  else
    find . \( -name .git -o -name node_modules -o -name vendor \) -prune -o \
      -name "$1" -type f -print0
  fi
}

# _bare_id_scan prints one "<path>:<line>: bare identifier <ID>; ..." line per
# finding in the current repository and fails if listing or reading files fails.
_bare_id_scan() {
  local child=0 rel ac_doc='^gavel/ac[0-9]+-[^/]+\.md$' files=()
  local parent failed=0
  if _bare_id_is_child; then child=1; fi
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    case "$rel" in tests/fixtures/* | testdata/* | */testdata/*) continue ;; esac
    case "$rel" in
      AGENTS.md | README.md | arch.md | plan.md | history.md | CHANGELOG.md | gavel/*) ;;
      *) continue ;;
    esac
    if [ "$child" -eq 0 ]; then
      [ "$rel" != CHANGELOG.md ] || continue
      if [[ "$rel" =~ $ac_doc ]]; then continue; fi
    fi
    if [ -f "$rel" ]; then
      files+=("./$rel")
      continue
    fi
    # A deleted file is fine. The index can also name a tracked file below
    # an ignored directory that Git never tried to open.
    parent="$rel"
    while [[ $parent == */* ]]; do
      parent="${parent%/*}"
      if [ -d "$parent" ] && [ ! -x "$parent" ]; then
        printf 'bare identifier scan: cannot access directory %s\n' "$parent" >&2
        failed=1
        break
      fi
    done
  done < <(_list_files '*.md')
  # A failed producer or an unterminated final path also looks like EOF.
  wait "$!" || failed=1
  if [ "$failed" -ne 0 ] || [ -n "$rel" ]; then
    printf 'bare identifier scan: listing Markdown files failed; check access and retry\n' >&2
    return 1
  fi
  [ "${#files[@]}" -gt 0 ] || return 0
  LC_ALL=C awk -v child="$child" '
    function strip_historical(s,   out, i, rest, j) {
      out = ""
      while ((i = index(s, "<!--")) > 0) {
        rest = substr(s, i + 4)
        j = index(rest, "-->")
        if (j > 0 && rest ~ /^[ \t]*Historical:/) {
          out = out substr(s, 1, i - 1) " "
          s = substr(rest, j + 3)
        } else {
          out = out substr(s, 1, i + 3)
          s = rest
        }
      }
      return out s
    }
    {
      path = FILENAME
      sub(/^\.\//, "", path)
      line = $0
      template = 0
      plan = 0
      if (!child) {
        line = strip_historical(line)
        template = (path == "gavel/ac-template.md")
        plan = (path == "plan.md")
      }
      rest = line
      last = ""
      while (match(rest, /(AC|AT|IE)[0-9]+/)) {
        before = (RSTART > 1) ? substr(rest, RSTART - 1, 1) : last
        after = substr(rest, RSTART + RLENGTH, 1)
        id = substr(rest, RSTART, RLENGTH)
        last = substr(id, length(id), 1)
        rest = substr(rest, RSTART + RLENGTH)
        if (before ~ /[A-Za-z0-9_]/ || after ~ /[A-Za-z0-9_]/) continue
        if (template && id !~ /^IE/) continue
        if (plan && id ~ /^IE/) continue
        printf "%s:%d: bare identifier %s; use plain words or a placeholder such as AC<N>\n", path, FNR, id
      }
    }' "${files[@]}" || {
    printf 'bare identifier scan: reading Markdown failed; make every listed Markdown file readable and retry\n' >&2
    return 1
  }
}

# _bare_id_check runs the scan as one build or prep step and fails on a finding.
_bare_id_check() {
  local findings count places='identifiers belong only in CHANGELOG.md and gavel/ac<N>-<slug>.md, AC and AT also in gavel/ac-template.md, IE also in plan.md'
  printf '%s\n' "$(yel7 '==> Check markdown for bare AC, AT, and IE identifiers')"
  findings=$(_bare_id_scan) || return 1
  if [ -n "$findings" ]; then
    printf '%s\n' "$findings" | sed 's/^/    /'
    count=$(printf '%s\n' "$findings" | LC_ALL=C wc -l | tr -d ' ')
    ! _bare_id_is_child || places='a child repository allows them nowhere'
    printf 'bare identifier scan found %s issue(s); %s\n' "$count" "$places" >&2
    return 1
  fi
  printf '    %s\n' 'No bare AC, AT, or IE identifiers found.'
}
# --- end bare identifier scan ---

# --- plan.md check (one fragment in every build script) ---
# Checks plan.md against the cycle document's `## Notes`: each line holds at
# most 110 characters unless it sits in a fenced code block or the text after
# its indentation, list marker, and IE label is one word or one AC pointer; no
# line ends with the pointer arrow; `## Ideas To Explore` holds `### Deferred`,
# then `### Open`, and every IE item sits under one of them.
# plan.md also has no `## Product Direction`, which arch.md holds.
# Characters are the bytes outside 0x80 to 0xBF, so stock awk counts UTF-8.
# `## Ideas To Explore` also holds one `Highest IE number used: <N>` line above
# `### Deferred`: no IE item has a number above it, no two items share a
# number, and adjacent items have exactly one blank line between them. Against
# the plan.md at HEAD, the line's number never drops, and a new item's number
# is above the line at HEAD. No line in fenced code is an IE item or the line.

# _plan_scan prints one "plan.md:<line>: <problem>; <recovery>" line per finding
# and fails only when plan.md cannot be read. It skips the comparison with HEAD
# when git cannot read plan.md there or that file holds no line.
_plan_scan() {
  [ -f plan.md ] || return 0
  local head_plan
  head_plan=$(GIT_NO_LAZY_FETCH=1 git show HEAD:./plan.md 2>/dev/null) || head_plan=''
  printf '%s\n' "$head_plan" | LC_ALL=C awk -v direction=1 '
    function problem(line, text) { printf "plan.md:%d: %s\n", line, text }
    # ienumber reads the number of an IE item line.
    function ienumber(line,   s) {
      s = line
      sub(/^- IE/, "", s)
      sub(/:.*$/, "", s)
      return s + 0
    }
    # fenceline reads a fence line: a run of 3 or more backticks or tildes.
    # Only a bare run of the same mark, as long or longer, closes the block.
    function fenceline(line,   s, n, rest) {
      s = line
      sub(/^[ \t]*/, "", s)
      fc = substr(s, 1, 1)
      if (fc != "`" && fc != "~") return 0
      n = 0
      while (substr(s, n + 1, 1) == fc) n++
      if (n < 3) return 0
      rest = substr(s, n + 1)
      sub(/[ \t]+$/, "", rest)
      if (fc == "`" && index(rest, "`")) return 0
      fn = n
      finfo = (rest != "")
      return 1
    }
    { sub(/\r$/, "") }
    # The first input is the plan.md at HEAD. Note its line and its item numbers.
    pass == "head" {
      if (fenceline($0)) {
        if (fchar == "") { fchar = fc; fcount = fn }
        else if (fc == fchar && fn >= fcount && !finfo) fchar = ""
        next
      }
      if (fchar != "") next
      if ($0 ~ /^## /) hideas = ($0 == "## Ideas To Explore")
      else if (hideas && ($0 == "### Deferred" || $0 == "### Open")) hbelow = 1
      else if ($0 ~ /^Highest IE number used: [0-9]+$/ && hideas && !hbelow && !hhave) { hhave = 1; hnum = substr($0, 25) + 0 }
      else if ($0 ~ /^- IE[0-9]+: /) hitem[ienumber($0)] = 1
      next
    }
    FNR == 1 { fchar = "" }
    fenceline($0) {
      if (fchar == "") { fchar = fc; fcount = fn }
      else if (fc == fchar && fn >= fcount && !finfo) fchar = ""
      after = 0
      initem = 0
      next
    }
    fchar != "" { next }
    {
      rest = $0
      chars = length($0) - gsub(/[\200-\277]/, "", rest)
      if (chars > 110) {
        rest = $0
        sub(/^[ \t]*/, "", rest)
        sub(/^[-*+] /, "", rest)
        sub(/^IE[0-9]+: /, "", rest)
        if (index(rest, " ") && rest !~ /^→ gavel\/ac[0-9]+-[^ ]+\.md$/)
          problem(FNR, "line has " chars " characters; wrap it at a space within 110 characters")
      }
      if ($0 ~ /→[ \t]*$/) problem(FNR, "line ends with →; keep → and its pointer path on one line")
    }
    # Spacing: an item is its first line plus the indented lines that continue
    # it, and two items are adjacent when only blank lines separate them.
    {
      if ($0 ~ /^- IE[0-9]+: /) {
        if (after && blanks != 1)
          problem(FNR, "IE item follows the item above with " blanks " blank lines; keep exactly one blank line between adjacent IE items")
        after = 1
        initem = 1
        blanks = 0
      } else if ($0 == "") {
        if (after) blanks++
        initem = 0
      } else if (!(initem && $0 ~ /^[ \t]/)) {
        after = 0
        initem = 0
      }
    }
    /^Highest IE number used: [0-9]+$/ {
      if (!ideas || deferred || open) {
        misplaced = 1
        problem(FNR, "Highest IE number used line sits in the wrong place; move it into ## Ideas To Explore, above ### Deferred")
      } else if (have)
        problem(FNR, "second Highest IE number used line; keep one line above ### Deferred")
      else {
        have = 1
        highest = substr($0, 25) + 0
        highline = FNR
      }
    }
    /^## / {
      ideas = ($0 == "## Ideas To Explore")
      sub_ = ""
      if (ideas) { seen = 1; ideasline = FNR }
      if (direction && $0 == "## Product Direction")
        problem(FNR, "## Product Direction belongs in arch.md; move the section body to that section, right before ## Conventions")
      next
    }
    /^### / && ideas {
      sub_ = ""
      if ($0 == "### Deferred") {
        if (open) problem(FNR, "### Deferred follows ### Open; put ### Deferred first")
        deferred = 1
        sub_ = "deferred"
      } else if ($0 == "### Open") {
        open = 1
        sub_ = "open"
      }
      next
    }
    # Under ### Deferred and ### Open, an unindented line starts an IE item.
    ideas && sub_ != "" && $0 !~ /^(- IE[0-9]+: |[ \t]|$|Highest IE number used: )/ {
      problem(FNR, "line under ### " (sub_ == "open" ? "Open" : "Deferred") " does not start an IE item; start it with \"- IE<N>: \" or indent it to continue the item above")
    }
    /^- IE[0-9]+: / {
      if (!ideas || sub_ == "") problem(FNR, "IE item sits outside ### Deferred and ### Open; move it under one of them")
      k = ienumber($0)
      if (k in used)
        problem(FNR, "IE" k " repeats the number of an earlier item; number it one above the Highest IE number used line and raise that line")
      used[k] = 1
      items++
      itemnum[items] = k
      itemline[items] = FNR
    }
    END {
      if (!seen) problem(1, "no ## Ideas To Explore section; add it with ### Deferred and ### Open")
      else {
        if (!deferred) problem(ideasline, "## Ideas To Explore lacks ### Deferred; add it before ### Open")
        if (!open) problem(ideasline, "## Ideas To Explore lacks ### Open; add it after ### Deferred")
        if (!have && !misplaced)
          problem(ideasline, "## Ideas To Explore lacks a Highest IE number used line; add \"Highest IE number used: <N>\" above ### Deferred, with the highest IE number ever used")
      }
      if (have) {
        for (i = 1; i <= items; i++)
          if (itemnum[i] > highest)
            problem(itemline[i], "IE" itemnum[i] " is above Highest IE number used: " highest "; raise that line to the highest IE number")
      }
      if (hhave) {
        if (have && highest < hnum)
          problem(highline, "Highest IE number used dropped from " hnum " to " highest "; restore " hnum " or a higher number")
        for (i = 1; i <= items; i++)
          if (!(itemnum[i] in hitem) && itemnum[i] <= hnum)
            problem(itemline[i], "IE" itemnum[i] " is a new item, but the committed Highest IE number used is " hnum "; number it one above the line and raise the line")
      }
    }
  ' pass=head - pass=cur plan.md
}

# _plan_check runs the plan.md check as one build or prep step and fails on a
# finding.
_plan_check() {
  local findings count
  printf '\n%s\n' "$(yel7 '==> Check plan.md line width and layout')"
  if [ ! -f plan.md ]; then
    printf '    %s\n' 'No plan.md; nothing to check.'
    return 0
  fi
  findings=$(_plan_scan) || {
    printf 'plan.md check: reading plan.md failed; make plan.md readable and retry\n' >&2
    return 1
  }
  if [ -n "$findings" ]; then
    printf '%s\n' "$findings" | sed 's/^/    /'
    count=$(printf '%s\n' "$findings" | LC_ALL=C wc -l | tr -d ' ')
    printf 'plan.md check found %s issue(s)\n' "$count" >&2
    return 1
  fi
  printf '    %s\n' 'plan.md lines fit and its IE items sit under ### Deferred or ### Open.'
}
# --- end plan.md check ---

# --- CHANGELOG checks (one fragment in every build script) ---
# Checks CHANGELOG.md for the canonical heading and two-column table, finds an
# existing release row by its first cell, inserts the release row right after
# `| Unreleased | |`, and checks that row at release. Each function sets
# _prep_cl_err when it fails; the caller prints it.

_prep_cl_err=''

_tmp_root() { # print ${TMPDIR:-/tmp} without trailing slashes; empty when TMPDIR=/
  local root="${TMPDIR:-/tmp}"
  while [ "${root%/}" != "$root" ]; do
    root="${root%/}"
  done
  printf '%s\n' "$root"
}

_validate_changelog_shape() { # $1=path
  local path="$1"
  LC_ALL=C awk '
    NR == 1 && $0 != "# Changelog" { bad=1 }
    NR == 2 && $0 != "" { bad=1 }
    NR == 3 && $0 != "| Version | Summary |" { bad=1 }
    NR == 4 && $0 != "|---------|---------|" { bad=1 }
    NR == 5 && $0 != "| Unreleased | |" { bad=1 }
    NR >= 5 && $0 !~ /^\| [^|]+ \|(\\\||[^|])*\|$/ { bad=1 }
    END { if (NR < 5 || bad) exit 1 }
  ' "$path" || {
    _prep_cl_err="$path does not use the canonical changelog heading and two-column table shape"
    return 1
  }
}

# _validate_changelog_release_row passes the row through the environment, so a
# backslash in the message compares literally, as the insert writes it.
_validate_changelog_release_row() { # $1=path $2=version $3=message
  local path="$1" row="| $2 | $3 |"
  _validate_changelog_shape "$path" || return 1
  row="$row" LC_ALL=C awk '
    BEGIN { row = ENVIRON["row"] }
    $0 == row { count++; if (NR == 6) immediate=1 }
    END { if (count != 1 || !immediate) exit 1 }
  ' "$path" || {
    _prep_cl_err="$path must contain one exact release row immediately after Unreleased"
    return 1
  }
}

# Check before prep creates any files, then again in case a build replaced the log.
_prep_check_changelog_link() {
  if [ -L "$1" ]; then
    _prep_cl_err="$1 is a symbolic link; use a regular file for CHANGELOG.md"
    return 1
  fi
}

# _changelog_prep_check fails before any prep write when path is missing,
# breaks the shape, or has a row whose first cell is the version.
_changelog_prep_check() { # $1=path $2=vstripped
  local path="$1" version="$2" count
  _prep_cl_err=''
  if [ ! -f "$path" ]; then
    _prep_cl_err='no canonical CHANGELOG.md target was found'
    return 1
  fi
  _validate_changelog_shape "$path" || return 1
  count=$(LC_ALL=C awk -F'|' -v version="$version" '
    { value=$2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", value); if (value == version) count++ }
    END { print count+0 }' "$path")
  if [ "$count" -ne 0 ]; then
    _prep_cl_err="$path already has a row for $version (prep is not idempotent on CHANGELOG)"
    return 1
  fi
}

_prep_apply_changelog_insert() { # $1=path $2=vstripped $3=message
  local path="$1" v="$2" msg="$3"
  _prep_check_changelog_link "$path" || return 1
  _validate_changelog_shape "$path" || return 1
  local tmp row
  tmp=$(mktemp "$(_tmp_root)/prep-cl.XXXXXX")
  row="| $v | $msg |"
  if ! row="$row" awk '
    BEGIN { row = ENVIRON["row"] }
    { print }
    !done && /^\| Unreleased \|/ { print row; done = 1 }
  ' "$path" >"$tmp"; then
    rm -f "$tmp"; _prep_cl_err="awk failed on $path"; return 1
  fi
  if ! cat "$tmp" 2>/dev/null >"$path"; then rm -f "$tmp"; _prep_cl_err="write failed: $path"; return 1; fi
  rm -f "$tmp"
}
# --- end CHANGELOG checks ---

# --- AC cleanup (one fragment in every build script) ---
# Parses AC references from the release message, selects one gavel/ac<N>-*.md
# file per reference, and deletes the selected files. A function that fails
# prints why and returns non-zero.

# An AC number glued to a letter, digit, or underscore is part of a word. sed
# doubles each other character, so two references can share a separator.
_prep_parse_ac_refs() { # $1=message -> sorted unique AC numbers, one per line
  printf '%s\n' "$1" | LC_ALL=C sed 's/[^A-Za-z0-9_]/&&/g' |
    LC_ALL=C grep -oE '(^|[^A-Za-z0-9_])AC[0-9]+([^A-Za-z0-9_]|$)' | LC_ALL=C tr -cd '0-9\n' | LC_ALL=C sort -n -u || true
}

_prep_find_ac_files() { # $1=root $2=acnums -> sorted gavel/ac<N>-*.md paths
  local root="$1" acnums="$2"
  [ -n "$acnums" ] || return 0
  local f name num
  for f in "$root"/gavel/ac*.md; do
    [ -f "$f" ] || continue
    name=$(basename "$f")
    [ "$name" = "ac-template.md" ] && continue
    case "$name" in
    ac[0-9]*-*.md) num=$(printf '%s' "$name" | sed -E 's/^ac([0-9]+)-.*/\1/') ;;
    *) continue ;;
    esac
    if grep -qx "$num" <<< "$acnums"; then
      printf '%s\n' "$f"
    fi
  done | LC_ALL=C sort
}

_prep_validate_ac_selection() { # $1=root $2=acnums $3=acfiles
  local root="$1" acnums="$2" acfiles="$3" number count path name
  while IFS= read -r number; do
    [ -n "$number" ] || continue
    count=0
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      name=$(basename "$path")
      case "$name" in ac"$number"-*.md) count=$((count + 1)) ;; esac
    done <<EOF
$acfiles
EOF
    if [ "$count" -ne 1 ]; then
      printf 'prep: AC%s must select exactly one gavel/ac%s-*.md file; found %d\n' "$number" "$number" "$count" >&2
      return 1
    fi
  done <<EOF
$acnums
EOF
}

_prep_delete_ac_files() { # $1=acfiles(newline-sep)
  local path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    rm -- "$path" || {
      printf 'prep: delete %s: failed\n' "$path" >&2
      return 1
    }
    printf 'prep: deleted %s\n' "$path"
  done <<EOF
$1
EOF
}
# --- end AC cleanup ---

# --- release core (one fragment in every build script) ---
# Go's release and prep safety checks, shared by every stack. Release records
# the candidate tree before approval, refuses a later change, verifies the
# staged and committed trees, reuses an approved commit on a rerun, and tags
# only verified HEAD. Prep compares the paths it changed with the ones it
# planned. Each stack defines _release_stack_validate,
# _release_stack_sequence, _release_stack_after_commit, _release_stack_tag,
# _release_validate_prepared, _rel_choose_branch_push and _failure.

_git_err=''
_rel_tag_for_recovery=''
_rel_tag_annotate="${_rel_tag_annotate:-0}" # DOC sets 1 for an annotated tag
_release_core_dir=''
_release_after_commit_done=''
_prep_owned_dir=''
_prep_before_tree=''
_prep_after_tree=''
_prep_required_paths=''

_go_quote() {
  printf '%s' "$1" | LC_ALL=C awk '
    BEGIN { for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i; printf "\"" }
    { if (NR > 1) printf "\\n"
      n = length($0)
      for (i = 1; i <= n; i++) {
        c = substr($0, i, 1); b = ord[c]
        if (c == "\\") printf "\\\\"
        else if (c == "\"") printf "\\\""
        else if (b == 7) printf "\\a"
        else if (b == 8) printf "\\b"
        else if (b == 9) printf "\\t"
        else if (b == 10) printf "\\n"
        else if (b == 11) printf "\\v"
        else if (b == 12) printf "\\f"
        else if (b == 13) printf "\\r"
        else if (b < 32 || b == 127) printf "\\x%02x", b
        else printf "%s", c
      }
    }
    END { printf "\"" }
  '
}

_run_git() {
  local name="$1"
  shift
  printf '%s %s\n' "$(yel7 'running:')" "$(grn3 "git $*")"
  local rc=0
  git "$@" || rc=$?
  if [ "$rc" -ne 0 ]; then
    _git_err="$name failed: exit status $rc"
    return 1
  fi
}

_rel_step() {
  local name="$1" completed="$2"
  shift 2
  if _run_git "$name" "$@"; then
    return 0
  fi
  _recovery_error "$name" "$_rel_tag_for_recovery" "$completed" "$_git_err" >&2
  return 1
}

_recovery_error() {
  local step="$1" tag="$2" completed="$3" giterr="$4"
  printf '%s failed: %s\n' "$step" "$giterr"
  [ -z "$completed" ] && return 0
  printf '\ncompleted before failure: %s\n' "$completed"
  case ",$completed," in
  *", git push tag,"*)
    printf '\nrecovery: tag %s was pushed but the branch push failed\n' "$tag"
    printf '  to retry: git %s\n' "${_rel_push_branch_args[*]}"
    ;;
  *", git tag,"*)
    printf '\nrecovery: tag %s exists locally but was not pushed\n' "$tag"
    printf '  to retry push: git push origin %s && git %s\n' "$tag" "${_rel_push_branch_args[*]}"
    printf '  to remove tag: git tag -d %s\n' "$tag"
    ;;
  *"git commit"*)
    printf '\nrecovery: the approved release commit exists without tag %s\n' "$tag"
    printf '  fix the reported problem, then rerun the same release command\n'
    ;;
  *"git add"*)
    printf '\nrecovery: the repository index may contain the approved candidate\n'
    printf '  inspect the index and working tree before retrying the release command\n'
    ;;
  esac
}

# Require an independent check for a missing ref. An empty directory listing
# alone can also mean that Git could not enumerate a branch directory.
_branch_ref_is_missing() {
  local rc=0 path
  git show-ref --exists "$1" 2>/dev/null || rc=$?
  case "$rc" in
    2) return 0 ;;
    129) ;; # Older Git does not recognize --exists.
    *) return 1 ;;
  esac

  # On older Git, check the named ref directly, including packed refs.
  # Do not treat a broken loose ref or an inaccessible path as absent.
  rc=0
  git show-ref --verify --quiet "$1" 2>/dev/null || rc=$?
  (( rc == 1 )) || return 1
  path=$(git rev-parse --git-path "$1") || return 1
  [[ -n $path && ! -e $path && ! -L $path ]] || return 1
  while [[ $path == */* ]]; do
    path=${path%/*}
    [[ -e $path || -L $path ]] || continue
    [[ -d $path && -x $path ]] || return 1
    break
  done
}

# Check branch policy and return both parts of HEAD. Go prep also accepts
# a detached commit. Release always requires an attached branch.
_checked_head() { # $1=prefix $2=branch variable $3=commit variable [$4=allow-detached]
  local -n branch_ref=$2 commit_id=$3
  local rc=0 branch want listed
  branch_ref=$(git symbolic-ref -q HEAD 2>/dev/null) || rc=$?
  if (( rc == 1 )); then
    if [ "${4:-}" != allow-detached ]; then
      _failure "$1: HEAD is detached; check out the release branch and rerun the $1 command"
      return 1
    fi
  elif (( rc != 0 )) || [[ $branch_ref != refs/heads/* ]]; then
    _failure "$1: cannot read the current branch"
    return 1
  else
    branch=${branch_ref#refs/heads/}
    want=$(git symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null) || rc=$?
    case "$rc" in
      0) want=${want#refs/remotes/origin/} ;;
      1) want=main ;;
      *) _failure "$1: cannot read the default branch for origin"; return 1 ;;
    esac
    if [ "$branch" != "$want" ]; then
      _failure "$1: branch $branch is not the release branch $want; check out $want and rerun"
      return 1
    fi
  fi

  # Resolve HEAD independently of the listing. Only a quiet missing revision,
  # an empty listing and a confirmed absent branch can mean a first commit.
  rc=0
  commit_id=$(git rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || rc=$?
  if [ -n "$branch_ref" ]; then
    if ! listed=$(git for-each-ref --format='%(objectname)' -- "$branch_ref"); then
      _failure "$1: cannot read HEAD"
      return 1
    fi
    if (( rc == 1 )) && [ -z "$commit_id$listed" ] && _branch_ref_is_missing "$branch_ref"; then
      return 0
    fi
    if [ "$listed" != "$commit_id" ]; then
      _failure "$1: cannot read HEAD consistently with $branch_ref"
      return 1
    fi
  fi
  if (( rc != 0 )) || [ -z "$commit_id" ]; then
    _failure "$1: cannot read HEAD"
    return 1
  fi
}

_empty_tree() {
  git hash-object -t tree /dev/null 2>/dev/null
}

_capture_worktree_tree() { # $1=index path $2=error prefix $3=checked commit, empty before the first commit
  local index="$1" prefix="$2" base="$3" tree
  rm -f -- "$index"
  if [ -n "$base" ]; then
    GIT_INDEX_FILE="$index" git read-tree "$base" >/dev/null 2>&1 || {
      _failure "$prefix: initialize temporary candidate index failed"
      return 1
    }
  fi
  GIT_INDEX_FILE="$index" git add -A -- . >/dev/null 2>&1 || {
    _failure "$prefix: capture candidate files in temporary index failed"
    return 1
  }
  tree=$(GIT_INDEX_FILE="$index" git write-tree 2>/dev/null) || {
    _failure "$prefix: write candidate tree failed"
    return 1
  }
  printf '%s' "$tree"
}

_verify_release_commit() { # $1=approved tree $2=message
  local approved_tree="$1" message="$2" committed_tree status
  committed_tree=$(git rev-parse 'HEAD^{tree}' 2>/dev/null) || {
    _failure 'release: resolve committed tree failed'
    return 1
  }
  [ "$committed_tree" = "$approved_tree" ] || {
    _failure 'release: new commit differs from the approved candidate tree'
    return 1
  }
  [ "$(git show -s --format=%B HEAD 2>/dev/null)" = "$message" ] || {
    _failure 'release: new commit message differs from the approved release message'
    return 1
  }
  status=$(git status --porcelain --untracked-files=all 2>/dev/null) || {
    _failure 'release: cannot read Git status after commit'
    return 1
  }
  [ -z "$status" ] || {
    _failure 'release: working tree is not clean after commit'
    return 1
  }
}

_release_core_run() { # $1=tag $2=message; needs _release_core_dir
  local tag="$1" message="$2" candidate_tree approved_head='' base_tree retry=0 status
  _rel_tag_for_recovery="$tag"

  _release_stack_validate "$tag" "$message" || return 1
  local approved_branch current_branch current_head
  _checked_head release approved_branch approved_head || return 1
  _rel_choose_branch_push
  _release_validate_prepared "$tag" "$message" || return 1
  candidate_tree=$(_capture_worktree_tree "$_release_core_dir/candidate.index" release "$approved_head") || return 1
  status=$(git status --porcelain --untracked-files=all 2>/dev/null) || {
    _failure 'release: inspect index and working tree failed'
    return 1
  }
  # A repository with no commits has no HEAD: the release creates the first
  # commit, so the candidate is compared with the empty tree and never retried.
  if [ -z "$approved_head" ]; then
    base_tree=$(_empty_tree) || {
      _failure 'release: resolve the empty tree failed; check the Git installation and retry'
      return 1
    }
  else
    base_tree=$(git rev-parse "$approved_head^{tree}" 2>/dev/null) || {
      _failure 'release: cannot read the tree at HEAD'
      return 1
    }
  fi
  if [ -n "$approved_head" ] && [ -z "$status" ]; then
    if [ "$(git show -s --format=%B HEAD 2>/dev/null)" != "$message" ]; then
      _failure 'release: clean tree is not a retry because the full HEAD commit message differs from the release message'
      return 1
    fi
    retry=1
  elif [ "$candidate_tree" = "$base_tree" ]; then
    _failure 'release: no candidate tree changes are available to commit'
    return 1
  fi
  # The release command names the tree prep left; a retry's commit holds it.
  if [ -n "$_rel_prepared_tree" ]; then
    local release_tree="$candidate_tree"
    [ "$retry" -eq 0 ] || release_tree="$base_tree"
    [ "$release_tree" = "$_rel_prepared_tree" ] || {
      _failure 'release: the files differ from the tree prep prepared; undo the changes made since prep and rerun the release command'
      return 1
    }
  fi

  printf '%s %s\n' "$(yel7 'release tag:')" "$(grn3 "$tag")"
  printf '%s %s\n' "$(yel7 'release message:')" "$(grn3 "$(_go_quote "$message")")"
  printf '%s %s\n' "$(yel7 'remote:')" "$(cya4 'origin')"
  if [ "$retry" -eq 1 ]; then
    printf '%s\n' "$(yel7 "$(printf '\nRetry commit files:')")"
    git diff-tree --no-commit-id --name-status -r HEAD || return 1
  elif [ -n "$approved_head" ]; then
    printf '%s\n' "$(yel7 "$(printf '\nCandidate tree files:')")"
    git diff --name-status HEAD "$candidate_tree" || return 1
  else
    printf '%s\n' "$(yel7 "$(printf '\nCandidate tree files:')")"
    git diff --name-status "$base_tree" "$candidate_tree" || return 1
  fi

  printf '%s\n' "$(yel7 "$(printf '\nrelease sequence:')")"
  if [ "$retry" -eq 1 ]; then
    printf '%s\n' '- reuse the displayed clean HEAD commit'
  else
    printf '%s\n' '- git add -A and verify the staged tree'
    printf -- '- git commit --cleanup=verbatim -m %s and verify the committed tree\n' "$(_go_quote "$message")"
  fi
  _release_stack_sequence
  if [ "$_rel_tag_annotate" -eq 1 ]; then
    printf -- '- git tag -a %s -m %s --cleanup=verbatim\n' "$tag" "$(_shell_quote "$message")"
  else
    printf '%s\n' "- git tag $tag"
  fi
  printf '%s\n' "- git push origin $tag"
  printf '%s\n' "- git ${_rel_push_branch_args[*]}"

  printf '%s' "$(yel7 'Review the file list and sequence above. Proceed with release? (y/N): ')"
  local answer=''
  if [ "$_rel_assume_yes" -eq 1 ]; then
    answer=y
    printf '%s\n' 'y (--yes)'
  else
    IFS= read -r answer || true
  fi
  case "$answer" in
  y | Y) ;;
  *)
    printf 'release aborted\n' >&2
    return 1
    ;;
  esac

  _checked_head release current_branch current_head || return 1
  if [ "$current_branch" != "$approved_branch" ]; then
    _failure 'release: branch changed after approval'
    return 1
  fi
  if [ "$current_head" != "$approved_head" ]; then
    _failure 'release: HEAD changed after approval'
    return 1
  fi

  local current_tree completed=''
  if [ "$retry" -eq 1 ]; then
    status=$(git status --porcelain --untracked-files=all 2>/dev/null) || {
      _failure 'release: cannot read Git status on retry'
      return 1
    }
    [ -z "$status" ] || {
      _failure 'release: retry tree changed after approval'
      return 1
    }
    [ "$(git show -s --format=%B HEAD 2>/dev/null)" = "$message" ] || {
      _failure 'release: retry commit message changed after approval'
      return 1
    }
    _release_validate_prepared "$tag" "$message" || return 1
    completed='git commit (retry)'
  else
    current_tree=$(_capture_worktree_tree "$_release_core_dir/recheck.index" release "$current_head") || return 1
    [ "$current_tree" = "$candidate_tree" ] || {
      _failure 'release: candidate tree changed after approval; nothing was staged'
      return 1
    }
    _rel_step 'git add' "$completed" add -A -- . || return 1
    completed='git add'
    [ "$(git write-tree 2>/dev/null)" = "$candidate_tree" ] || {
      _failure 'release: staged tree differs from the approved candidate; inspect the index before retrying'
      return 1
    }
    _rel_step 'git commit' "$completed" commit --cleanup=verbatim -m "$message" || return 1
    completed='git add, git commit'
    _verify_release_commit "$candidate_tree" "$message" || {
      local undo='git update-ref -d HEAD'
      [ -z "$approved_head" ] || undo="git reset --soft $approved_head"
      _failure "recovery: no tag or push was attempted; to undo the release commit and keep its files, run:"
      _failure "  $undo"
      return 1
    }
  fi

  _release_after_commit_done=''
  _release_stack_after_commit "$tag" || return 1
  [ -z "$_release_after_commit_done" ] || completed="$completed, $_release_after_commit_done"
  _release_stack_tag "$tag" "$message" "$completed" || return 1
  completed="$completed, git tag"
  [ "$(git rev-parse "$tag^{commit}" 2>/dev/null)" = "$(git rev-parse HEAD 2>/dev/null)" ] || {
    _failure 'release: created tag does not identify verified HEAD; push was not attempted'
    return 1
  }
  _rel_step 'git push tag' "$completed" push origin "$tag" || return 1
  completed="$completed, git push tag"
  _rel_step 'git push branch' "$completed" "${_rel_push_branch_args[@]}" || return 1
}

# _release_temp_root resolves a writable temporary root outside the worktree,
# including when TMPDIR is relative or points through a symbolic link.
_release_temp_root() { # $1=operation for failure context
  local operation="$1" worktree candidate resolved
  worktree=$(git rev-parse --show-toplevel 2>/dev/null) || worktree="$PWD"
  worktree=$(cd "$worktree" && pwd -P) || return 1
  for candidate in "${TMPDIR:-/tmp}" /tmp /var/tmp; do
    resolved=$(cd "$candidate" 2>/dev/null && pwd -P) || continue
    [ -w "$resolved" ] || continue
    case "$resolved/" in "$worktree/"*) continue ;; esac
    printf '%s\n' "$resolved"
    return 0
  done
  _failure "$operation: no writable temporary directory outside the worktree; set TMPDIR to an external writable directory and retry"
  return 1
}

_cleanup_prep_owned() {
  local path="$_prep_owned_dir"
  _prep_owned_dir=''
  [ -z "$path" ] || [ ! -d "$path" ] || rm -rf -- "$path"
}

_prep_signal_exit() { # $1=conventional signal exit status
  local status="$1"
  trap - EXIT HUP INT TERM
  if ! _cleanup_prep_owned; then :; fi
  exit "$status"
}

_prep_expected_paths() { # root vtargets ctargets acfiles
  local root="$1" vtargets="$2" ctargets="$3" acfiles="$4" path kind tab
  tab=$(printf '\t')
  {
    while IFS="$tab" read -r path kind; do
      [ -z "$path" ] || printf '%s\n' "${path#"$root"/}"
    done <<EOF
$vtargets
EOF
    while IFS= read -r path; do
      [ -z "$path" ] || printf '%s\n' "${path#"$root"/}"
    done <<EOF
$ctargets
EOF
    while IFS= read -r path; do
      [ -z "$path" ] || printf '%s\n' "${path#"$root"/}"
    done <<EOF
$acfiles
EOF
  } | LC_ALL=C sort -u
}

_prep_verify_shared_result() { # ctargets version message acfiles
  local ctargets="$1" version="$2" message="$3" acfiles="$4"
  local path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    _validate_changelog_release_row "$path" "$version" "$message" || {
      printf 'prep: %s\n' "$_prep_cl_err" >&2
      return 1
    }
  done <<EOF
$ctargets
EOF
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if [ -e "$path" ] || [ -L "$path" ]; then
      printf 'prep: planned AC deletion remains: %s\n' "$path" >&2
      return 1
    fi
  done <<EOF
$acfiles
EOF
}

# _prep_plan_begin captures the tree before prep's first write and lists the
# paths prep must change.
_prep_plan_begin() { # root vtargets ctargets acfiles
  _prep_before_tree=$(_capture_worktree_tree "$_prep_owned_dir/before.index" prep "$_prep_base") || return 1
  _prep_required_paths=$(_prep_expected_paths "$1" "$2" "$3" "$4")
}

# The planned lists use one path per line. Git can report any filename,
# including a newline. Never split a Git path or interpret it as a pattern.
_prep_has_path() {
  local wanted="$1" path
  shift
  for path in "$@"; do
    [ "$path" = "$wanted" ] && return 0
  done
  return 1
}

_prep_check_planned_paths() { # before after required optional (literal paths, one per line)
  local before="$1" after="$2" required="$3" optional="$4" path pattern allowed bad=0
  local names="$_prep_owned_dir/changed-paths"
  local -a actual=() planned=()
  # Keep the NUL separators and check the exit status even after partial output.
  git diff --no-renames --name-only -z "$before" "$after" >"$names" 2>/dev/null || {
    printf 'prep: compare planned and resulting trees failed\n' >&2
    return 1
  }
  mapfile -d '' -t actual <"$names" || return 1
  mapfile -t planned <<< "$required" || return 1
  for path in "${planned[@]}"; do
    [ -n "$path" ] || continue
    _prep_has_path "$path" "${actual[@]}" || bad=1
  done
  for path in "${actual[@]}"; do
    _prep_has_path "$path" "${planned[@]}" && continue
    allowed=0
    while IFS= read -r pattern; do
      [ -n "$pattern" ] || continue
      [ "$path" = "$pattern" ] && allowed=1
    done <<< "$optional"
    [ "$allowed" -eq 1 ] || bad=1
  done
  if [ "$bad" -ne 0 ]; then
    printf 'prep: resulting paths differ from the planned transformations\nplanned:\n%s\nresult:\n' "$required" >&2
    printf '%q\n' "${actual[@]}" >&2
    return 1
  fi
}

# _prep_plan_verify captures the tree after prep's last write and any
# post-change build, then checks the changed paths, the CHANGELOG rows, and
# the AC deletions.
_prep_plan_verify() { # ctargets version message acfiles optional
  _prep_after_tree=$(_capture_worktree_tree "$_prep_owned_dir/after.index" prep "$_prep_base") || return 1
  _prep_check_planned_paths "$_prep_before_tree" "$_prep_after_tree" "$_prep_required_paths" "$5" || return 1
  _prep_verify_shared_result "$1" "$2" "$3" "$4"
}

# _prep_release_class prints the release class of a version: dated release for
# a dated vYY.MM.DDa version; otherwise MAJOR, MINOR, or PATCH by the first
# part that differs from the tag git describe reports, or first release when
# that tag is missing or is not strict vX.Y.Z without leading zeros.
_prep_release_class() { # $1=version
  local latest old new part a b
  if printf '%s' "$1" | LC_ALL=C grep -Eq '^v[0-9]{2}\.(0[1-9]|1[0-2])\.(0[1-9]|[12][0-9]|3[01])[a-z]$'; then
    printf 'dated release'
    return 0
  fi
  latest=$(git describe --tags --abbrev=0 2>/dev/null) || latest=''
  local strict='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
  if ! printf '%s' "$latest" | LC_ALL=C grep -Eq "$strict" ||
    ! printf '%s' "$1" | LC_ALL=C grep -Eq "$strict"; then
    printf 'first release'
    return 0
  fi
  old="${latest#v}."
  new="${1#v}."
  for part in MAJOR MINOR PATCH; do
    # Compare digit strings, which strict SemVer keeps free of leading zeros,
    # so no part can overflow.
    a="${old%%.*}" b="${new%%.*}"
    if [ "$a" != "$b" ]; then
      printf '%s' "$part"
      return 0
    fi
    old="${old#*.}"
    new="${new#*.}"
  done
  printf 'PATCH'
}

# _prep_emit_package_report prints the lean Package report after a prep that
# wrote files. The agent replaces the literal <reason> with the version reason.
_prep_emit_package_report() { # $1=version $2=message
  printf '\nPackage complete: %s, %s because <reason>.\n\n' "$1" "$(_prep_release_class "$1")"
  printf 'Run below to release:\n./build.sh %s %s --tree=%s\n' "$1" "$(_shell_quote "$2")" "$_prep_after_tree"
}

# --- end release core ---

main() {
  _color_init
  _pin_go_toolchain

  if [ "${1:-}" = prep ]; then
    shift
    prep_main "$@"
    return $?
  fi

  if [[ ${1:-} == v*.*.* ]]; then
    rel_main "$@"
    return $?
  fi

  build_main "$@"
}

# _markdown_change_set lists every path that differs from HEAD, plus every
# untracked path, or every listed path when HEAD does not exist yet.
_markdown_change_set() {
  if git rev-parse -q --verify HEAD >/dev/null 2>&1; then
    # This read-only diff never writes converted content.
    _markdown_git -c core.quotePath=false -c core.safecrlf=false diff --name-only --no-renames HEAD -- || return 1
    _markdown_git -c core.quotePath=false ls-files -o --exclude-standard || return 1
  else
    _markdown_git -c core.quotePath=false ls-files -co --exclude-standard || return 1
  fi
}

# _markdown_only_check refuses --markdown unless every changed path is Markdown.
_markdown_only_check() {
  local changes path
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
    { printf 'build: --markdown needs a Git work tree; run ./build.sh\n' >&2; return 1; }
  changes=$(_markdown_change_set) ||
    { printf 'build: --markdown could not list the changed files; check Git diagnostics and file access, then retry\n' >&2; return 1; }
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case "$path" in
    *.md) ;;
    *)
      printf 'build: --markdown covers Markdown-only changes; %s changed; run ./build.sh\n' "$path" >&2
      return 1
      ;;
    esac
  done <<EOF_CHANGES
$changes
EOF_CHANGES
}

# markdown_run runs only the Markdown checks for a Markdown-only change set;
# it is never Package evidence.
markdown_run() {
  _markdown_only_check || return 1
  printf '\n%s\n\n' "$(yel7 '==> Markdown checks only; run ./build.sh before Package')"
  _markdown_checks || return 1
}

build_main() {
  # Skip optional index refreshes, so an ordinary build writes nothing to Git metadata.
  export GIT_OPTIONAL_LOCKS=0
  # Help only when it is the sole argument; mixed with other args it is an error.
  if [ "$#" -eq 1 ]; then
    case "$1" in -h | -\? | --help) build_usage; return 0 ;; esac
  fi
  local verbose=0 markdown=0
  local arg
  for arg in "$@"; do
    case "$arg" in
    -v | --verbose) verbose=1 ;;
    -m | --markdown) markdown=1 ;;
    -h | -\? | --help)
      printf 'help flags must be used by themselves\n' >&2
      return 2
      ;;
    -*)
      printf 'unsupported option %s; use -v, --verbose or -m, --markdown\n' "$(_go_quote "$arg")" >&2
      return 2
      ;;
    *)
      printf 'unsupported argument %s; run ./build.sh with no target names\n' "$(_go_quote "$arg")" >&2
      return 2
      ;;
    esac
  done
  if [ "$markdown" -eq 1 ]; then
    markdown_run || return $?
    return 0
  fi
  build_run "$verbose"
}

rel_main() {
  if [ "$#" -eq 0 ]; then rel_usage; return 0; fi
  if [ "$#" -eq 1 ]; then
    case "$1" in -h | -\? | --help) rel_usage; return 0 ;; esac
  fi
  local usage='usage: rel vX.Y.Z "release message" --tree=TREE [--yes|-y]' tag message arg
  if [ "$#" -lt 2 ]; then
    printf '%s\n' "$usage" >&2
    return 2
  fi
  tag="$1"
  message="$2"
  shift 2
  _rel_prepared_tree=''
  for arg in "$@"; do
    case "$arg" in
    -y | --yes) _rel_assume_yes=1 ;;
    --tree=?*)
      [ -z "$_rel_prepared_tree" ] || { printf '%s\n' "$usage" >&2; return 2; }
      _rel_prepared_tree="${arg#--tree=}"
      ;;
    *) printf '%s\n' "$usage" >&2; return 2 ;;
    esac
  done
  [ -n "$_rel_prepared_tree" ] || {
    printf 'release: --tree is missing; run the release command that prep printed\n' >&2
    return 2
  }
  case "$tag" in
  -*)
    printf 'unsupported option %s; use positional args or -h, -?, --help\n' "$(_go_quote "$tag")" >&2
    return 2
    ;;
  esac
  if [ "$tag" != "v${tag#v}" ] || ! _is_strict_stable_semver "${tag#v}"; then
    printf 'unsupported argument %s; release tag must match strict vMAJOR.MINOR.PATCH\n' "$(_go_quote "$tag")" >&2
    return 2
  fi
  _validate_release_message release "$message" || return 2

  rel_run "$tag" "$message" || return 1

}

prep_main() {
  # Help alone, then flags and two positionals.
  if [ "$#" -eq 0 ]; then prep_usage; return 0; fi
  if [ "$#" -eq 1 ]; then
    case "$1" in -h | -\? | --help) prep_usage; return 0 ;; esac
  fi
  local dry=0
  local positional=()
  local arg
  while [ "$#" -gt 0 ]; do
    arg="$1"
    shift
    case "$arg" in
    -h | -\? | --help)
      printf 'help flags must be used by themselves\n' >&2
      return 2
    ;;
    --dry-run | -n) dry=1 ;;
    -*)
      printf 'unsupported prep option %s\n' "$(_go_quote "$arg")" >&2
      return 2
      ;;
    *) positional+=("$arg") ;;
    esac
  done
  if [ "${#positional[@]}" -ne 2 ]; then
    printf 'usage: prep vX.Y.Z "release message" [--dry-run|-n]\n' >&2
    return 2
  fi
  local version message
  version="${positional[0]}"
  message="${positional[1]}"
  prep_run "$dry" "$version" "$message"
}

# Guarded entrypoint: run only when executed, not when sourced.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  main "$@"
fi
