#!/bin/bash
set -euo pipefail

# ── Logging ──────────────────────────────────────────────────────────────────
# Same block in every script, so each one still works alone via `curl | bash`.
# Copied from log.bash in the cli-logging-style skill. Logs go to stderr. Command
# output goes to $LOG and is only shown on failure.
STEP_I=0 STEP="" STEP_T=0 STEP_OPEN="" DRY_RUN="${DRY_RUN:-}" ASSUME_YES="${ASSUME_YES:-}" JSON="${JSON:-}" SPIN_PID="" DL_PID=""
ERR_AT="" QUIET_AT="" QUIET_FROM=1 FAIL_MSG="" FAIL_HINT=""
LOG="$(mktemp)"
for arg in "$@"; do
  if [[ "$arg" == "--dry-run" ]]; then DRY_RUN=1; fi
  if [[ "$arg" == "--yes" ]]; then ASSUME_YES=1; fi
  if [[ "$arg" == "--json" ]]; then JSON=1; fi
done

# Color and animation are separate: NO_COLOR turns off color only. NO_ANIMATION
# is for screen readers, CI and anything else that handles redraws badly.
COLOR="" ANIMATE=""
if [[ -t 2 && "${TERM:-dumb}" != "dumb" ]]; then
  COLOR=1
  if [[ -z "${CI:-}${NO_ANIMATION:-}" ]]; then ANIMATE=1; fi
fi
if [[ -n "${FORCE_COLOR:-}" ]]; then COLOR=1; fi
if [[ -n "${NO_COLOR:-}" ]]; then COLOR=""; fi

RESET="" BOLD="" DIM="" RED="" GREEN="" YELLOW="" CYAN=""
if [[ -n "$COLOR" ]]; then
  RESET=$'\033[0m' BOLD=$'\033[1m' DIM=$'\033[2m'
  RED=$'\033[31m' GREEN=$'\033[32m' YELLOW=$'\033[33m' CYAN=$'\033[36m'
fi
CLR=""
if [[ -n "$ANIMATE" ]]; then CLR=$'\r\033[K'; fi

case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
  *[Uu][Tt][Ff]8* | *[Uu][Tt][Ff]-8*)
    G_OPEN="›" G_OK="✓" G_SKIP="–" G_DRY="○" G_DOWN="↓" G_SCAN="⌕" G_RETRY="⟳" G_WARN="⚠" G_FAIL="✗"
    DOT="·" BAR_ON="━" BAR_OFF="─" RAIL_TOP="╭─" RAIL="│" RAIL_END="╰─"
    FRAMES=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) ;;
  *)
    G_OPEN=">" G_OK="+" G_SKIP="-" G_DRY="o" G_DOWN="v" G_SCAN="?" G_RETRY="~" G_WARN="!" G_FAIL="x"
    DOT="-" BAR_ON="=" BAR_OFF="-" RAIL_TOP="+-" RAIL="|" RAIL_END="+-"
    FRAMES=("-" "\\" "|" "/") ;;
esac

# Strips escape sequences and control characters, so versions, filenames and
# server messages can't restyle the terminal. Use hl (cyan: ids, versions,
# hosts) and fn (bold: files) for any value that comes from outside.
clean() {
  printf '%s' "$*" | LC_ALL=C sed $'s/\033\\[[0-9;?]*[A-Za-z]//g' | LC_ALL=C tr -d '\000-\037\177'
}
json_str() { printf '"%s"' "$(clean "$*" | sed 's/\\/\\\\/g; s/"/\\"/g')"; }
hl() { printf '%s' "${RESET}${CYAN}$(clean "$*")${RESET}${DIM}"; }
fn() { printf '%s' "${RESET}${BOLD}$(clean "$*" | sed "s|^$HOME/|~/|")${RESET}${DIM}"; }
path() { # <path>: name and size, or just the name in a dry run that never made it
  fn "$1"
  if [[ -e "$1" ]]; then printf '%s' " ${DOT} $(du -sh "$1" | awk '{print $1}')"; fi
}

size() { # <bytes>
  awk -v b="$1" 'BEGIN {
    if (b >= 1e6) printf "%.1f MB", b / 1e6; else if (b >= 1e3) printf "%.1f KB", b / 1e3; else printf "%d B", b }'
}

took() { # <seconds>: nothing under 2s, where it would only be noise
  if (($1 >= 60)); then printf '%dm %02ds' $(($1 / 60)) $(($1 % 60));
  elif (($1 >= 2)); then printf '%ds' "$1"; fi
}

# Lines logged inside a step are its children. The first one prints the step as a
# heading, and they and the result go under it, indented to the step's text.
event() { # <color> <glyph> <text>
  step_open
  line "$@"
}
line() { printf '%s\n' "${CLR}$(indent)$1$2${RESET} $3${RESET}" >&2; }
indent() { if [[ -n "$STEP_OPEN" ]]; then printf '%*s' $((2 * ${#STEPS} + 4)) ""; fi; }
step_open() {
  [[ -n "$STEP" && -z "$STEP_OPEN" ]] || return 0
  local spinning="$SPIN_PID"
  spin_stop # may find that the heartbeat has printed the heading
  if [[ -z "$STEP_OPEN" ]]; then
    line "$CYAN" "$G_OPEN" "$(step_no) ${STEP}"
    STEP_OPEN=1
  fi
  if [[ -n "$spinning" ]]; then spin_start; fi
}
warn()  { event "$YELLOW" "$G_WARN" "$1"; }
retry() { event "$YELLOW" "$G_RETRY" "$1"; }
scan()  { event "$CYAN" "$G_SCAN" "$1"; }
note()  { event "$DIM" " " "${DIM}$1"; }

header() { printf '%s\n\n' "${BOLD}$1${RESET}${2:+ ${DIM}${DOT} $2${RESET}}" >&2; }

panel() { # <color> <title> <line>...
  local color="$1" title="$2" line
  shift 2
  printf '\n%s\n' "${color}${RAIL_TOP} ${BOLD}${title}${RESET}" >&2
  for line in "$@"; do printf '%s\n' "${color}${RAIL}${RESET} ${line}${RESET}" >&2; done
  printf '%s\n' "${color}${RAIL_END}${RESET}" >&2
}

step_no() { printf "${DIM}%${#STEPS}d/%d${RESET}" "$STEP_I" "$STEPS"; }

# The frame sits where the final glyph goes, so the line resolves in place. The
# text is cut to the terminal width: a wrapped line can't be redrawn with \r.
spin_start() {
  spin_stop
  if [[ -z "$ANIMATE" ]]; then
    heartbeat &
    SPIN_PID=$!
    return 0
  fi
  local cols text pad
  cols="$( (stty size < /dev/tty) 2> /dev/null | awk '{print $2}' || true)"
  if ((${cols:-0} < 20)); then cols=80; fi # some terminals report 0
  text="$(clean "$STEP")"
  text="$(step_no) ${text:0:$((cols - 2 * ${#STEPS} - 5))}"
  if [[ -n "$STEP_OPEN" ]]; then text="${DIM}working${RESET}"; fi
  text=" ${text}"
  pad="$(indent)"
  printf '\033[?25l' >&2
  (
    sleep 0.2 # quick steps never flash a spinner
    while kill -0 $$ 2> /dev/null; do
      for frame in "${FRAMES[@]}"; do
        printf '%s' "${CLR}${pad}${CYAN}${frame}${RESET}${text}" >&2
        sleep 0.1
      done
    done
  ) &
  SPIN_PID=$!
}

# Without a spinner a long step would look hung to an agent or in a CI log, so it
# prints its heading after 10s and a line every minute. The file tells the
# parent shell that the heading is out. sleep must not hold the caller's pipes.
heartbeat() {
  local spent next=10
  if [[ -n "$STEP_OPEN" ]]; then next=$(((SECONDS - STEP_T) / 60 * 60 + 60)); fi
  while kill -0 $$ 2> /dev/null; do
    spent=$((SECONDS - STEP_T))
    if ((spent >= next)); then
      if [[ -z "$STEP_OPEN" ]]; then
        : > "$LOG.open"
        line "$CYAN" "$G_OPEN" "$(step_no) ${STEP}"
        STEP_OPEN=1
      else
        line "$DIM" " " "${DIM}still working ${DOT} $(took "$spent")"
      fi
      next=$((spent / 60 * 60 + 60))
    fi
    sleep 1 > /dev/null 2>&1
  done
}

# Call before anything else draws or asks on the terminal (prompts, sudo).
spin_stop() {
  [[ -n "$SPIN_PID" ]] || return 0
  kill "$SPIN_PID" 2> /dev/null || true
  wait "$SPIN_PID" 2> /dev/null || true
  SPIN_PID=""
  if [[ -n "$ANIMATE" ]]; then printf '%s\033[?25h' "$CLR" >&2; fi
  if [[ -e "$LOG.open" ]]; then
    rm -f "$LOG.open"
    STEP_OPEN=1
  fi
}

# Use as `if step "text"; then ...; ok; fi`. A dry run logs the step and returns
# 1, so the body is skipped. `set -e` still applies inside the body.
step() {
  STEP_I=$((STEP_I + 1)) STEP="$1" STEP_T=$SECONDS STEP_OPEN=""
  if [[ -n "$DRY_RUN" ]]; then
    resolve "$DIM" "$G_DRY" ""
    return 1
  fi
  spin_start
}

resolve() { # <color> <glyph> <detail> [word when there is no detail]
  local time
  spin_stop
  time="$(took $((SECONDS - STEP_T)))"
  time="${time:+ ${DIM}${DOT} $time}"
  if [[ -n "$STEP_OPEN" ]]; then
    line "$1" "$2" "${DIM}${3:-${4:-done}}${time}"
  else
    line "$1" "$2" "$(step_no) ${STEP}${3:+ ${DIM}${DOT} $3}${time}"
  fi
  STEP="" STEP_OPEN=""
}
ok()      { resolve "$GREEN" "$G_OK" "${1:-}"; }
skip()    { resolve "$DIM" "$G_SKIP" "${1:-}" "skipped"; }    # nothing to do
ok_warn() { resolve "$YELLOW" "$G_WARN" "${1:-}" "partly done"; } # finished, but not fully

# stdin is closed: a hidden prompt would hang, and under `curl | bash` the
# command would eat the rest of the script.
quiet() {
  QUIET_AT="line ${BASH_LINENO[0]}: $*"
  QUIET_FROM=$(($(wc -l < "$LOG") + 1))
  "$@" >> "$LOG" 2>&1 < /dev/null || return
}

fail() { FAIL_MSG="$1" FAIL_HINT="${2:-}"; exit 1; } # <what went wrong> [how to fix it]

finish() { # <title> <line>...
  local title="$1" time
  shift
  time="$(took "$SECONDS")"
  if [[ -n "$DRY_RUN" ]]; then
    panel "$DIM" "dry run" "nothing was changed"
  else
    panel "$GREEN" "$title${time:+ ${RESET}${DIM}${DOT} $time}" "$@"
  fi
}

# Asks on the terminal even when stdin is the script. Returns 1 for "no". With
# nobody to ask it says so and returns 2.
confirm() { # <question>
  local answer=""
  if [[ -n "$ASSUME_YES" ]]; then
    note "$1 yes (--yes)"
    return 0
  fi
  step_open
  spin_stop
  if [[ -n "${CI:-}${NONINTERACTIVE:-}" ]] || ! { : < /dev/tty; } 2> /dev/null; then
    note "$1 no terminal to ask on, assuming no"
    spin_start
    return 2
  fi
  read -r -p "$(indent)${CYAN}?${RESET} $1 [y/N] " answer < /dev/tty || true
  spin_start
  [[ "$answer" =~ ^[Yy] ]]
}

on_exit() {
  local status=$? line lines=()
  set +e
  if [[ -n "$DL_PID" ]]; then kill "$DL_PID" 2> /dev/null; fi
  spin_stop
  if ((status == 130 || status == 143)); then
    if [[ -n "$STEP" ]]; then ok_warn "interrupted"; else warn "interrupted"; fi
    if [[ -n "$JSON" ]]; then echo '{"error": "interrupted"}'; fi
  elif ((status != 0)); then
    if [[ -n "$STEP" ]]; then resolve "$RED" "$G_FAIL" "" "failed"; fi
    if [[ -n "$FAIL_MSG" ]]; then
      lines=("$(clean "$FAIL_MSG")")
      if [[ -n "$FAIL_HINT" ]]; then lines+=("${DIM}fix ${DOT}${RESET} $(clean "$FAIL_HINT")"); fi
    else
      # A failed quiet is trapped as its own `return`; show what it was running.
      # Anything else already printed its own error.
      if [[ "$ERR_AT" == *": return" ]]; then
        while IFS= read -r line; do
          lines+=("${DIM}$(clean "$line")")
        done < <(tail -n "+$QUIET_FROM" "$LOG" | tail -n 10)
        ERR_AT="$QUIET_AT"
      fi
      lines=("$(clean "$ERR_AT") ${DIM}${DOT} exit ${status}" ${lines[@]+"${lines[@]}"})
      lines+=("${DIM}full log ${DOT}${RESET} ${BOLD}${LOG}")
    fi
    panel "$RED" "failed" "${lines[@]}"
    if [[ -n "$JSON" ]]; then echo "{\"error\": $(json_str "${FAIL_MSG:-$ERR_AT, exit $status}")}"; fi
    if [[ -n "$FAIL_MSG" ]]; then rm -f "$LOG"; fi
    exit 1
  fi
  rm -f "$LOG"
}
set -E
trap 'ERR_AT="line $LINENO: $BASH_COMMAND"' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
trap on_exit EXIT

# Gives up on a server that doesn't answer in 10s or sends nothing for 30s.
CURL=(curl --connect-timeout 10 --speed-limit 1 --speed-time 30)

# Progress bar, then a check against the size the server announced.
download() { # <name> <url> <dest>
  local name url="$2" dest="$3" total have=0 start=$SECONDS
  name="$(clean "$1")"
  spin_stop
  total="$("${CURL[@]}" --max-time 10 -fsSLI "$url" 2> /dev/null | tr -d '\r' \
    | awk 'tolower($1) == "content-length:" { n = $2 } END { printf "%d", n }' || true)"
  if ((total > 0)); then
    event "$CYAN" "$G_DOWN" "${BOLD}${name}${RESET} ${DIM}${DOT} $(size "$total")"
  else
    event "$CYAN" "$G_DOWN" "${BOLD}${name}"
  fi
  if [[ -z "$ANIMATE" ]]; then spin_start; fi
  rm -f "$dest"
  "${CURL[@]}" -fsSL "$url" -o "$dest" 2>> "$LOG" &
  DL_PID=$!
  while kill -0 "$DL_PID" 2> /dev/null; do
    if [[ -n "$ANIMATE" ]]; then
      if [[ -f "$dest" ]]; then have=$(($(wc -c < "$dest"))); fi
      printf '%s' "${CLR}$(indent)  $(awk -v h="$have" -v t="$total" -v s=$((SECONDS - start)) \
        -v on="$BAR_ON" -v off="$BAR_OFF" -v dot="$DOT" -v c="$CYAN" -v d="$DIM" -v r="$RESET" 'BEGIN {
          if (t > 0) {
            for (i = 0; i < 24; i++) if (i < 24 * h / t) a = a on; else b = b off
            printf "%s%s%s%s%s%s ", c, a, r, d, b, r
          }
          rate = h / (s > 0 ? s : 1)
          printf "%.1f/%s MB %s%s %.1f MB/s", h / 1e6, (t > 0 ? sprintf("%.1f", t / 1e6) : "?"), d, dot, rate / 1e6
          if (t > 0 && rate > 0) printf " %s eta %ds", dot, (t - h) / rate
          printf "%s", r
        }')" >&2
    fi
    sleep 0.2
  done
  wait "$DL_PID" || fail "could not download $url: $(tail -n 1 "$LOG")" "check the connection and run this again"
  DL_PID=""
  have=$(($(wc -c < "$dest")))
  if ((total > 0 && have != total)); then
    fail "$name is truncated: got $have of $total bytes" "run this again"
  fi
  printf '%s' "$CLR" >&2
  spin_start
}

YAZI_GITHUB_REPO="sxyazi/yazi"
YAZI_UBUNTU_FALLBACK_VERSION="v26.1.22"
COMPRESS_MIN_YAZI_VERSION="26.5.6"
COMPRESS_LEGACY_REV="46a6b9f02ff2f8aced466a1f01a3fe241f1cd45f"
BOOKMARKS_PKG="sidhantunnithan/bookmarks"
DOTFILES_RAW="https://raw.githubusercontent.com/sidhantunnithan/dotfiles/main"

require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" &> /dev/null; then
    fail "missing required command: $cmd"
  fi
}

install_ya_pkg() {
  local pkg="$1"
  local out
  if out="$(ya pkg add "$pkg" 2>&1)"; then
    return 0
  fi

  if echo "$out" | grep -q "already exists in package.toml"; then
    return 0
  fi

  echo "$out" >> "$LOG"
  return 1
}

version_le() {
  [[ "$1" == "$2" ]] && return 0
  [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" == "$1" ]]
}

# Probed against a throwaway empty config. This runs after the managed flavor
# has been cleared but before it is reinstalled, and Yazi refuses to start on a
# dangling flavor reference: it writes "Failed to read flavor ..." straight to
# the tty (bypassing the pipe) and then blocks on "Press <Enter> to continue".
# </dev/null guarantees the probe can never wait for a keypress.
# Older releases print `Yazi 25.5.31 (...)`, newer ones put `Version: 26.9.1 (...)`
# on its own line.
yazi_version() {
  local bin="${1:-yazi}"
  local probe_dir version
  probe_dir="$(mktemp -d)"
  version="$(XDG_CONFIG_HOME="$probe_dir" "$bin" --version </dev/null 2>/dev/null |
    sed -n -e 's/^Yazi \([0-9][0-9.]*\).*/\1/p' -e 's/^ *Version: \([0-9][0-9.]*\).*/\1/p')" || true
  rm -rf "$probe_dir"
  printf '%s\n' "$version"
}

# ya pkg has no --rev flag, so an older pin has to be cloned by hand. Removing
# the dep from package.toml stops `ya pkg install` replacing it with the newer
# revision pinned there.
drop_package_dep() {
  local file="$1" dep="$2" tmp
  tmp="$(mktemp)"

  awk -v dep="$dep" '
    /^\[\[plugin\.deps\]\]/ {
      if (inblk && !drop) printf "%s", blk
      blk = $0 "\n"; inblk = 1; drop = 0; next
    }
    inblk && /^\[/ {
      if (!drop) printf "%s", blk
      blk = ""; inblk = 0; print; next
    }
    inblk {
      blk = blk $0 "\n"
      if ($0 == "use = \"" dep "\"") drop = 1
      next
    }
    { print }
    END { if (inblk && !drop) printf "%s", blk }
  ' "$file" > "$tmp"

  mv "$tmp" "$file"
}

# Yazi has no built-in compression, so the T/C keys in keymap.toml are backed by
# KKV9/compress. The revision pinned in package.toml needs a Yazi newer than the
# one installed on older Ubuntu, so those hosts get the last revision that still
# supports them rather than a plugin Yazi refuses to load.
install_compress_plugin() {
  local version target
  version="$(yazi_version 2>/dev/null || true)"

  if [[ -z "$version" ]] || version_le "$COMPRESS_MIN_YAZI_VERSION" "$version"; then
    install_ya_pkg KKV9/compress
    return 0
  fi

  target="$YAZI_CONFIG_DIR/plugins/compress.yazi"
  warn "yazi $version predates $COMPRESS_MIN_YAZI_VERSION, pinning compress.yazi to ${COMPRESS_LEGACY_REV:0:7}"
  drop_package_dep "$YAZI_CONFIG_DIR/package.toml" "KKV9/compress"
  rm -rf "$target"
  quiet git clone -q https://github.com/KKV9/compress.yazi "$target"
  quiet git -C "$target" checkout -q "$COMPRESS_LEGACY_REV"
  rm -rf "$target/.git"
}

# Upstream compress.yazi opens its "Create archive:" box empty: it computes a
# default name only *after* the dialog returns, and only uses it when an empty
# string was submitted. This rewrites main.lua so the name is computed up front
# and passed as `value`, pre-filling the box -- file name without its last
# extension, directory name as-is, or the cwd name for a multi-file selection.
#
# Applied as a post-install patch rather than a vendored copy so the plugin keeps
# tracking upstream. The eight anchors below are byte-identical in the pinned and
# the legacy revisions, so one patch covers both. If upstream ever rewrites those
# blocks the anchor count stops matching and the file is left untouched: the
# plugin still works, it just loses the autofill.
patch_compress_autofill() {
  local file tmp
  file="$YAZI_CONFIG_DIR/plugins/compress.yazi/main.lua"

  if [ ! -f "$file" ]; then
    ok_warn "main.lua not found, no archive-name autofill"
    return 0
  fi

  if grep -q "value = default_name," "$file"; then
    skip "already applied"
    return 0
  fi

  tmp="$(mktemp)"

  if awk '
    BEGIN { hits = 0 }

    # 1. declare the flag before the hovered branch
    $0 == "\tif #paths == 0 and tab.current.hovered then" {
      hits++
      print "\tlocal is_single_dir = false"
      print; next
    }

    # 2. a hovered target knows its own type
    $0 == "\t\tnames[1] = tostring(tab.current.hovered.name)" {
      hits++
      print
      print "\t\tis_single_dir = tab.current.hovered.cha.is_dir or false"
      next
    }

    # 3. a single *selected* target never hits the branch above, so look its
    #    type up in the directory listing; then hand the flag back to entry()
    $0 == "\treturn path_fnames, names, tostring(tab.current.cwd)" {
      hits++
      print "\tif #names == 1 and not is_single_dir then"
      print "\t\tfor _, f in ipairs(tab.current.files) do"
      print "\t\t\tif tostring(f.name) == names[1] then"
      print "\t\t\t\tis_single_dir = f.cha.is_dir or false"
      print "\t\t\t\tbreak"
      print "\t\t\tend"
      print "\t\tend"
      print "\tend"
      print ""
      print "\treturn path_fnames, names, tostring(tab.current.cwd), is_single_dir"
      next
    }

    # 4. receive it
    $0 == "\t\tlocal path_fnames, fnames, output_dir = selected_or_hovered()" {
      hits++
      print "\t\tlocal path_fnames, fnames, output_dir, is_single_dir = selected_or_hovered()"
      next
    }

    # 5. compute the default name *before* the dialog opens
    $0 == "\t\t-- Get archive filename" {
      hits++
      print "\t\t-- Determine the default name for the archive up front, so it can"
      print "\t\t-- pre-fill the input box instead of only applying on empty submit."
      print "\t\tlocal default_name"
      print "\t\tif #fnames == 1 then"
      print "\t\t\t-- drop a file'"'"'s last extension; leave directories and dotfiles"
      print "\t\t\t-- such as .env whole, as they have no name before the dot."
      print "\t\t\tdefault_name = is_single_dir and fnames[1] or (fnames[1]:match(\"^(.+)%.[^.]+$\") or fnames[1])"
      print "\t\telse"
      print "\t\t\tdefault_name = Url(output_dir).name"
      print "\t\tend"
      print ""
      print; next
    }

    # 6. pre-fill it
    $0 == "\t\t\ttitle = \"Create archive:\"," {
      hits++
      print
      print "\t\t\tvalue = default_name,"
      next
    }

    # 7/8. drop the old post-dialog computation, now redundant
    $0 == "\t\t-- Determine the default name for the archive" { hits++; next }
    $0 == "\t\tlocal default_name = #fnames == 1 and fnames[1] or Url(output_dir).name" { hits++; next }

    { print }

    END { if (hits != 8) { printf "anchors matched: %d of 8\n", hits > "/dev/stderr"; exit 1 } }
  ' "$file" > "$tmp" 2>> "$LOG"; then
    mv "$tmp" "$file"
    ok "archive name autofills in the dialog"
  else
    rm -f "$tmp"
    ok_warn "main.lua layout changed, left unpatched, no archive-name autofill"
  fi
}

detect_ubuntu_version() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    if [[ "${ID:-}" == "ubuntu" ]]; then
      printf '%s\n' "${VERSION_ID:-}"
      return 0
    fi
  fi

  return 1
}

fetch_latest_yazi_tag() {
  "${CURL[@]}" -fsSL "https://api.github.com/repos/${YAZI_GITHUB_REPO}/releases/latest" |
    sed -n 's/.*"tag_name": "\(v[^"]*\)".*/\1/p' |
    head -n 1
}

resolve_yazi_linux_release() {
  local arch="$1"
  local tag asset_suffix ubuntu_version

  tag="$(fetch_latest_yazi_tag || true)"
  if [[ -z "$tag" ]]; then
    tag="$YAZI_UBUNTU_FALLBACK_VERSION"
  fi
  asset_suffix="unknown-linux-gnu"

  if ubuntu_version="$(detect_ubuntu_version)"; then
    if version_le "$ubuntu_version" "23.10"; then
      asset_suffix="unknown-linux-musl"
    fi
  fi

  printf '%s %s\n' "$tag" "yazi-${arch}-${asset_suffix}.zip"
}

install_yazi_linux() {
  local arch install_dir tmp_dir tag asset archive source_dir installed

  case "$(uname -m)" in
    aarch64|arm64) arch="aarch64" ;;
    x86_64) arch="x86_64" ;;
    *)
      fail "unsupported architecture: $(uname -m)"
      ;;
  esac

  read -r tag asset <<< "$(resolve_yazi_linux_release "$arch")"
  if [[ "$asset" == *musl* ]]; then warn "older ubuntu detected, using the musl build"; fi
  archive="${asset}"
  install_dir="${HOME}/.local/bin"

  # Both binaries come out of the same archive, so a missing `ya` means the
  # install is incomplete no matter what `yazi --version` reports. The probe
  # targets $install_dir directly: a distro-packaged yazi elsewhere on PATH
  # says nothing about the copy this script manages.
  export PATH="$install_dir:$PATH"
  hash -r 2>/dev/null || true
  if [[ -x "$install_dir/yazi" && -x "$install_dir/ya" ]]; then
    installed="$(yazi_version "$install_dir/yazi")"
    if [[ -n "$installed" && "v${installed}" == "$tag" ]]; then
      skip "$(hl "$tag") already installed"
      return 0
    fi
    warn "yazi ${installed:-unknown} installed, expected $(clean "$tag"), reinstalling"
  fi

  tmp_dir="$(mktemp -d)"
  mkdir -p "$install_dir"
  rm -f "$install_dir/yazi" "$install_dir/ya"
  download "$archive" "https://github.com/${YAZI_GITHUB_REPO}/releases/download/${tag}/${archive}" "$tmp_dir/$archive"
  quiet unzip -q "$tmp_dir/$archive" -d "$tmp_dir"
  source_dir="$tmp_dir/${archive%.zip}"
  install -m 0755 "$source_dir/yazi" "$install_dir/yazi"
  install -m 0755 "$source_dir/ya" "$install_dir/ya"
  hash -r 2>/dev/null || true

  mkdir -p "$tmp_dir/xdg"
  XDG_CONFIG_HOME="$tmp_dir/xdg" "$install_dir/yazi" --version >/dev/null
  "$install_dir/ya" --version >/dev/null
  rm -rf "$tmp_dir"
  ok "$(hl "$tag") in $(fn "$install_dir")"
}

copy_managed_file() {
  local rel_path="$1"
  local destination="$2"

  quiet "${CURL[@]}" -fsSL "$DOTFILES_RAW/yazi/${rel_path}" -o "$destination"
}

# Dependencies are listed as "package[:binary]" because a package name does not
# always match the command it provides (e.g. Homebrew's sevenzip ships `7zz`).
# 7-Zip is required by Yazi's built-in extractor, which shells out to `7zz`/`7z`
# for every archive format, .tar.gz included.
install_dep() {
  local spec="$1" installer="$2"
  local pkg="${spec%%:*}"
  local bins="${spec##*:}"
  local bin

  # Several binaries may satisfy one package (Debian's p7zip-full ships `7z`,
  # the newer 7zip package ships `7zz`); any one of them counts as installed.
  IFS='|' read -ra bins <<< "$bins"
  for bin in "${bins[@]}"; do
    if command -v "$bin" &> /dev/null; then
      return 0
    fi
  done

  "$installer" "$pkg"
  DETAIL+="${DETAIL:+, }$(hl "$pkg")"
}

brew_install() { quiet brew install "$1"; }

# Asks for the password up front, so the prompt isn't drawn over by the spinner.
sudo_ready() {
  if sudo -n true 2> /dev/null; then return 0; fi
  spin_stop
  sudo true
  spin_start
}

# apt on its own still stops for debconf and for needrestart's full-screen
# "which services should be restarted?" dialog, neither of which -y answers.
# NEEDRESTART_MODE=a restarts affected services silently; NEEDRESTART_SUSPEND
# covers older needrestart releases that ignore it.
apt_noninteractive() {
  sudo_ready
  quiet sudo env DEBIAN_FRONTEND=noninteractive \
                 NEEDRESTART_MODE=a \
                 NEEDRESTART_SUSPEND=1 \
    apt-get -y -o Dpkg::Options::=--force-confold "$@"
}

# Ubuntu 24.04+ renamed p7zip-full to 7zip; try the modern name first.
apt_install() {
  local pkg="$1"
  if [[ "$pkg" == "7zip" ]]; then
    apt_noninteractive install 7zip || apt_noninteractive install p7zip-full
  else
    apt_noninteractive install "$pkg"
  fi
}

header "yazi setup" "installs yazi, its plugins, flavor and config"

DETAIL=""
if [[ "$(uname)" == "Darwin" ]]; then
  STEPS=11
  if step "installing yazi and dependencies"; then
    for spec in yazi mediainfo git 'imagemagick:magick|convert' sevenzip:7zz; do
      install_dep "$spec" brew_install
    done
    ok "${DETAIL:-already installed}"
  fi
else
  STEPS=13
  if step "installing dependencies"; then
    for spec in mediainfo git curl unzip 'imagemagick:magick|convert' '7zip:7zz|7z'; do
      install_dep "$spec" apt_install
    done
    ok "${DETAIL:-already installed}"
  fi
  if step "installing yazi"; then
    install_yazi_linux
  fi
fi

YAZI_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/yazi"
if step "fetching yazi config"; then
  mkdir -p "$YAZI_CONFIG_DIR/plugins" "$YAZI_CONFIG_DIR/flavors"

  for file in yazi.toml keymap.toml theme.toml package.toml init.lua; do
    copy_managed_file "$file" "$YAZI_CONFIG_DIR/$file"
  done
  ok "5 files"
fi

# Only genuinely local plugins belong here. Anything listed in package.toml is
# deployed by `ya pkg install`, which aborts if it finds a directory it did not
# write itself.
if step "fetching local plugins"; then
  for plugin in smart-enter mediainfo; do
    mkdir -p "$YAZI_CONFIG_DIR/plugins/$plugin.yazi"
    copy_managed_file "plugins/$plugin.yazi/main.lua" "$YAZI_CONFIG_DIR/plugins/$plugin.yazi/main.lua"
  done
  ok "smart-enter, mediainfo"
fi

if step "clearing managed plugins and cache"; then
  # Every ya pkg-managed asset is cleared so `ya pkg install` always redeploys it
  # from scratch; this also repairs installs left inconsistent by earlier runs.
  rm -rf \
    "$YAZI_CONFIG_DIR/plugins/bookmarks.yazi" \
    "$YAZI_CONFIG_DIR/plugins/compress.yazi" \
    "$YAZI_CONFIG_DIR/plugins/full-border.yazi" \
    "$YAZI_CONFIG_DIR/plugins/zoom.yazi" \
    "$YAZI_CONFIG_DIR/flavors/catppuccin-mocha.yazi"

  # ya pkg reuses the git clones it keeps in its cache, so a clone made by an
  # older ya can break a newer one. Older clones checked out real
  # symlinks (yazi-rs/plugins' LICENSE -> ../LICENSE), while newer ya reads a
  # symlink as a git blob holding the target path. It then takes the whole
  # license text as a path and fails with "failed to resolve Git symlink target
  # ... File name too long". The cache is only a download cache, so it is
  # cleared every run and ya re-clones what it needs.
  rm -rf "${XDG_CACHE_HOME:-$HOME/.cache}/yazi/packages"
  ok
fi

if step "installing plugins"; then
  require_cmd ya
  install_ya_pkg "$BOOKMARKS_PKG"
  install_compress_plugin
  ok "$BOOKMARKS_PKG, KKV9/compress"
fi

if step "installing flavor"; then
  install_ya_pkg yazi-rs/flavors:catppuccin-mocha
  ok "catppuccin-mocha"
fi

if step "syncing yazi packages"; then
  quiet ya pkg install
  ok
fi

# bookmarks.yazi is our own fork, so it tracks main rather than the revision
# pinned in package.toml. `ya pkg upgrade` re-resolves to the latest commit and
# rewrites the pin; that is how ya pkg expresses branch tracking, as it has no
# ref/branch syntax of its own. Non-fatal: `ya pkg install` above already
# deployed the pinned revision, which is a fine fallback when GitHub is
# unreachable.
if step "upgrading $BOOKMARKS_PKG"; then
  if quiet ya pkg upgrade "$BOOKMARKS_PKG"; then
    ok "tracking latest main"
  else
    ok_warn "upgrade failed, keeping the revision pinned in package.toml"
  fi
fi

if step "patching compress.yazi"; then
  patch_compress_autofill
fi

if step "verifying plugins and flavor"; then
  for file in flavors/catppuccin-mocha.yazi/flavor.toml plugins/{bookmarks,compress}.yazi/main.lua; do
    if [ ! -f "$YAZI_CONFIG_DIR/$file" ]; then
      fail "still missing after install: $YAZI_CONFIG_DIR/$file"
    fi
  done
  ok
fi

RC_FILES=(~/.bashrc ~/.zshrc)

if [[ "$(uname)" != "Darwin" ]]; then
  if step "setting TERM=xterm-kitty"; then
    DETAIL=""
    for rc in "${RC_FILES[@]}"; do
      if [ -f "$rc" ]; then
        if grep -q "^export TERM=" "$rc"; then
          sed -i 's/^export TERM=.*/export TERM=xterm-kitty/' "$rc"
        else
          echo $'\nexport TERM=xterm-kitty' >> "$rc"
        fi
        DETAIL+="${DETAIL:+, }$(fn "$rc")"
      fi
    done
    ok "${DETAIL:-no shell rc found}"
  fi
fi

if step "setting f() yazi wrapper"; then
  DETAIL=""
  for rc in "${RC_FILES[@]}"; do
    if [ -f "$rc" ]; then
      if grep -q "^function f()" "$rc"; then
        tmp_rc="$(mktemp)"
        awk '
          BEGIN { in_f = 0 }
          /^function f\(\) \{$/ { in_f = 1; next }
          in_f == 1 && /^\}$/ { in_f = 0; next }
          in_f == 0 { print }
        ' "$rc" > "$tmp_rc"
        mv "$tmp_rc" "$rc"
      fi

      cat >> "$rc" << 'EOF'

function f() {
    local tmp="$(mktemp -t "yazi-cwd.XXXXXX")" cwd
    command env EDITOR="nvim" VISUAL="nvim" yazi "$@" --cwd-file="$tmp"
    IFS= read -r -d '' cwd < "$tmp"
    [ "$cwd" != "$PWD" ] && [ -d "$cwd" ] && builtin cd -- "$cwd"
    rm -f -- "$tmp"
}
EOF
      DETAIL+="${DETAIL:+, }$(fn "$rc")"
    fi
  done
  ok "${DETAIL:-no shell rc found}"
fi

finish "saved" "$(path "$YAZI_CONFIG_DIR")"
note "open a new terminal, or source ~/.zshrc or ~/.bashrc, to use f()"
