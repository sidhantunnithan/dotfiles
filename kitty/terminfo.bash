#!/bin/bash
set -euo pipefail

# ── Logging ──────────────────────────────────────────────────────────────────
# Same block in every script, so each one still works alone via `curl | bash`.
# Logs go to stderr. Command output goes to $LOG and is only shown on failure.
STEP_I=0 STEP="" DRY_RUN="" SPIN_PID="" DL_PID="" ERR_AT="" QUIET_AT="" QUIET_FROM=1 FAIL_LINES=()
LOG="$(mktemp)"
if [[ "${1:-}" == "--dry-run" ]]; then DRY_RUN=1; fi

if [[ -t 2 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then
  FANCY=1 CLR=$'\r\033[K' RESET=$'\033[0m' BOLD=$'\033[1m' DIM=$'\033[2m'
  RED=$'\033[31m' GREEN=$'\033[32m' YELLOW=$'\033[33m' CYAN=$'\033[36m'
else
  FANCY="" CLR="" RESET="" BOLD="" DIM="" RED="" GREEN="" YELLOW="" CYAN=""
fi

# Strips control characters, so versions, paths and command output can't restyle
# the terminal. hl (cyan) and fn (bold) are for values inside a dimmed detail.
clean() { printf '%s' "$*" | LC_ALL=C tr -d '\000-\037\177'; }
hl()    { printf '%s' "${RESET}${CYAN}$(clean "$*")${RESET}${DIM}"; }
fn()    { printf '%s' "${RESET}${BOLD}$(clean "$*")${RESET}${DIM}"; }

event() { printf '%s\n' "${CLR}$1$2${RESET} $3${RESET}" >&2; }
warn()  { event "$YELLOW" "⚠" "$1"; }
note()  { event "$DIM" " " "${DIM}$1"; }

panel() { # <color> <title> <line>...
  local color="$1" title="$2" line
  shift 2
  if [[ -z "$FANCY" ]]; then
    printf '%s\n' "$title" >&2
    for line in "$@"; do printf '  %s\n' "$line" >&2; done
    return 0
  fi
  printf '%s\n' "${CLR}${color}╭─ ${BOLD}${title}${RESET}" >&2
  for line in "$@"; do printf '%s\n' "${color}│${RESET} ${line}${RESET}" >&2; done
  printf '%s\n' "${color}╰─${RESET}" >&2
}

spin_start() {
  [[ -n "$FANCY" ]] || return 0
  (
    while kill -0 $$ 2> /dev/null; do
      for frame in ⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏; do
        printf '%s' "${CLR}${BOLD}${CYAN}›${RESET} ${DIM}${STEP_I}/${STEP_N}${RESET} ${STEP} ${CYAN}${frame}${RESET}" >&2
        sleep 0.1
      done
    done
  ) &
  SPIN_PID=$!
}

spin_stop() {
  [[ -n "$SPIN_PID" ]] || return 0
  kill "$SPIN_PID" 2> /dev/null || true
  wait "$SPIN_PID" 2> /dev/null || true
  SPIN_PID=""
  printf '%s' "$CLR" >&2
}

# Usage: if step "text"; then ...; ok "detail"; fi
# In a dry run it logs the step and returns 1, so the body is skipped.
step() {
  STEP_I=$((STEP_I + 1)) STEP="$1"
  if [[ -n "$DRY_RUN" ]]; then
    ok "dry run"
    return 1
  fi
  spin_start
}

resolve() { # <color> <glyph> [detail]
  spin_stop
  event "$1" "$2" "${DIM}${STEP_I}/${STEP_N}${RESET} ${STEP}${3:+ ${DIM}· $3}"
}
ok()   { resolve "$GREEN" "✓" "${1:-}"; }
skip() { resolve "$YELLOW" "⚠" "${1:-}"; }

quiet() {
  QUIET_AT="line ${BASH_LINENO[0]}: $*"
  QUIET_FROM=$(($(wc -l < "$LOG") + 1))
  "$@" >> "$LOG" 2>&1 < /dev/null || return
}
fail()  { FAIL_LINES=("$@"); exit 1; }

saved() { # <path>...
  local path lines=()
  if [[ -n "$DRY_RUN" ]]; then
    panel "$GREEN" "dry run" "nothing was changed"
    return 0
  fi
  for path in "$@"; do
    [[ -e "$path" ]] || continue
    lines+=("${BOLD}$(clean "$path")${RESET} ${DIM}· $(du -sh "$path" | awk '{print $1}')")
  done
  panel "$GREEN" "saved" "${lines[@]}"
}

on_exit() {
  local status=$? line lines=()
  set +e
  if [[ -n "$DL_PID" ]]; then kill "$DL_PID" 2> /dev/null; fi
  spin_stop
  if ((status == 130)); then
    warn "interrupted"
  elif ((status != 0)); then
    if [[ -n "$STEP" ]]; then resolve "$RED" "✗"; fi
    if ((${#FAIL_LINES[@]})); then
      for line in "${FAIL_LINES[@]}"; do lines+=("$(clean "$line")"); done
    else
      # A failed quiet is trapped as its own `return`; show what it was running.
      if [[ "$ERR_AT" == *": return" ]]; then ERR_AT="$QUIET_AT"; fi
      lines=("$(clean "$ERR_AT") ${DIM}· exit ${status}")
      while IFS= read -r line; do
        lines+=("${DIM}$(clean "$line")")
      done < <(tail -n "+$QUIET_FROM" "$LOG" | tail -n 10)
      lines+=("full log · ${BOLD}${LOG}")
    fi
    panel "$RED" "failed" "${lines[@]}"
    if ((${#FAIL_LINES[@]})); then rm -f "$LOG"; fi
    exit 1
  fi
  rm -f "$LOG"
}
set -E
trap 'ERR_AT="line $LINENO: $BASH_COMMAND"' ERR
trap 'exit 130' INT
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
    fail "tic not found, install ncurses (apt: ncurses-bin) and re-run"
  fi

  tmp_dir="$(mktemp -d)"

  if ! quiet "${CURL[@]}" -fsSL "$TERMINFO_SRC_URL" -o "$tmp_dir/kitty.terminfo"; then
    rm -rf "$tmp_dir"
    fail "could not download $TERMINFO_SRC_URL" "$(tail -n 1 "$LOG")"
  fi

  mkdir -p "$USER_TERMINFO_DIR"
  # tic warns about the description field on older ncurses; only surface its
  # output when the compile actually fails.
  if ! quiet tic -x -o "$USER_TERMINFO_DIR" "$tmp_dir/kitty.terminfo"; then
    rm -rf "$tmp_dir"
    fail "tic failed to compile the terminfo description" "$(tail -n 1 "$LOG")"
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

STEP_N=3
panel "$CYAN" "kitty terminfo setup" "installs the $TERM_NAME terminfo entry"

if step "checking for $TERM_NAME"; then
  if has_terminfo; then
    ok "already present, nothing to do"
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
      "as a last resort, run this from the kitty client machine:" \
      "  infocmp -a $TERM_NAME | ssh <host> 'tic -x -o ~/.terminfo /dev/stdin'"
  fi
  colors="$(TERM=$TERM_NAME tput colors 2>/dev/null || true)"
  if [[ "$colors" == "256" ]]; then
    ok "256 colors"
  else
    skip "resolves, but tput colors gives $(hl "${colors:-no output}"), expected 256"
  fi
fi

if [[ -n "$DRY_RUN" || -d "$USER_TERMINFO_DIR" ]]; then saved "$USER_TERMINFO_DIR"; fi
note "takes effect immediately, no re-login needed"
