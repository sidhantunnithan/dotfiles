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

TERM_NAME="xterm-kitty"
TERMINFO_SRC_URL="https://raw.githubusercontent.com/kovidgoyal/kitty/master/terminfo/kitty.terminfo"
USER_TERMINFO_DIR="$HOME/.terminfo"

has_terminfo() {
  command -v infocmp &> /dev/null && infocmp -x "$TERM_NAME" &> /dev/null
}

# Non-interactive sudo only: this script is meant to be run through `curl | bash`,
# where stdin is the script itself and a password prompt would hang.
sudo_prefix() {
  if [[ "$(id -u)" -eq 0 ]]; then
    printf '%s' ""
    return 0
  fi
  if command -v sudo &> /dev/null && sudo -n true 2>/dev/null; then
    printf '%s' "sudo"
    return 0
  fi
  return 1
}

# Works on any host with ncurses' tic and no sudo: compiles kitty's terminfo
# description into ~/.terminfo, which ncurses searches before the system database.
install_from_source() {
  local tmp_dir

  if ! command -v tic &> /dev/null; then
    fail "tic not found" "install ncurses (apt: ncurses-bin) and run this again"
  fi

  tmp_dir="$(mktemp -d)"

  if ! quiet "${CURL[@]}" -fsSL "$TERMINFO_SRC_URL" -o "$tmp_dir/kitty.terminfo"; then
    rm -rf "$tmp_dir"
    fail "could not download $TERMINFO_SRC_URL: $(tail -n 1 "$LOG")" "check the connection and run this again"
  fi

  mkdir -p "$USER_TERMINFO_DIR"
  # tic warns about the description field on older ncurses; only surface its
  # output when the compile actually fails.
  if ! quiet tic -x -o "$USER_TERMINFO_DIR" "$tmp_dir/kitty.terminfo"; then
    rm -rf "$tmp_dir"
    fail "tic failed to compile the terminfo description: $(tail -n 1 "$LOG")"
  fi

  rm -rf "$tmp_dir"
  ok "compiled into $(fn "$USER_TERMINFO_DIR")"
}

# The kitty.app bundle ships a pre-compiled terminfo tree, so a local install can
# be fixed without network access and stays in sync with the installed kitty.
# macOS keeps it under Contents/Resources; the Linux installer (~/.local/kitty.app)
# under share/.
install_from_kitty_app() {
  local candidate bin_dir bundle_terminfo=""

  for candidate in \
    /Applications/kitty.app/Contents/Resources/kitty/terminfo \
    "$HOME/Applications/kitty.app/Contents/Resources/kitty/terminfo" \
    "$HOME/.local/kitty.app/share/terminfo"; do
    if [[ -d "$candidate" ]]; then
      bundle_terminfo="$candidate"
      break
    fi
  done

  if [[ -z "$bundle_terminfo" ]] && command -v kitty &> /dev/null; then
    # kitty on PATH is usually a symlink (brew, ~/.local/bin), so resolve it to
    # the real binary first; cd/pwd alone don't follow it.
    #   .../Contents/MacOS/kitty → .../Contents/Resources/kitty/terminfo
    #   ~/.local/kitty.app/bin/kitty → ~/.local/kitty.app/share/terminfo
    bin_dir="$(dirname "$(readlink -f "$(command -v kitty)")")"
    for candidate in \
      "$(dirname "$bin_dir")/Resources/kitty/terminfo" \
      "$(dirname "$bin_dir")/share/terminfo"; do
      if [[ -d "$candidate" ]]; then
        bundle_terminfo="$candidate"
        break
      fi
    done
  fi

  [[ -n "$bundle_terminfo" ]] || return 1

  mkdir -p "$USER_TERMINFO_DIR"
  # Only the compiled hash directories (x/, 78/) belong in ~/.terminfo; the
  # bundle also carries the .terminfo/.termcap sources next to them.
  # The trailing slash is stripped because BSD cp copies a directory's contents,
  # not the directory itself, when the source path ends in one.
  for candidate in "$bundle_terminfo"/*/; do
    [[ -d "$candidate" ]] && cp -R "${candidate%/}" "$USER_TERMINFO_DIR/"
  done
  ok "copied from $(fn "$bundle_terminfo")"
}

install_macos() {
  if install_from_kitty_app; then
    return 0
  fi
  warn "kitty.app terminfo not found, using the upstream description"
  install_from_source
}

install_linux() {
  local sudo_cmd

  if install_from_kitty_app; then
    return 0
  fi

  if ! command -v apt-get &> /dev/null; then
    warn "apt-get not found, falling back to a user-local install"
    install_from_source
    return
  fi

  if ! sudo_cmd="$(sudo_prefix)"; then
    warn "no passwordless sudo, falling back to a user-local install"
    install_from_source
    return
  fi

  # NEEDRESTART_* suppress needrestart's full-screen "which services should be
  # restarted?" dialog, which -y does not answer.
  if quiet $sudo_cmd env DEBIAN_FRONTEND=noninteractive \
                         NEEDRESTART_MODE=a \
                         NEEDRESTART_SUSPEND=1 \
       apt-get install -y kitty-terminfo; then
    ok "kitty-terminfo installed system-wide via apt"
    return
  fi

  warn "apt install failed, falling back to a user-local install"
  install_from_source
}

STEPS=3
header "kitty terminfo setup" "installs the $TERM_NAME terminfo entry"

if step "checking for $TERM_NAME"; then
  if has_terminfo; then
    skip "already present, nothing to do"
    exit 0
  fi
  ok "not installed"
fi

if step "installing terminfo"; then
  if [[ "$(uname)" == "Darwin" ]]; then
    install_macos
  else
    install_linux
  fi
fi

if step "verifying terminfo"; then
  if ! has_terminfo; then
    fail "$TERM_NAME still does not resolve" \
      "run this from the kitty client machine: infocmp -a $TERM_NAME | ssh <host> 'tic -x -o ~/.terminfo /dev/stdin'"
  fi
  colors="$(TERM=$TERM_NAME tput colors 2>/dev/null || true)"
  if [[ "$colors" == "256" ]]; then
    ok "256 colors"
  else
    ok_warn "resolves, but tput colors gives $(hl "${colors:-no output}"), expected 256"
  fi
fi

if [[ -n "$DRY_RUN" || -d "$USER_TERMINFO_DIR" ]]; then finish "saved" "$(path "$USER_TERMINFO_DIR")"; fi
note "takes effect immediately, no re-login needed"
