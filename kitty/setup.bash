#!/bin/bash
set -e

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

DOTFILES_RAW="https://raw.githubusercontent.com/sidhantunnithan/dotfiles/main"
KITTY_CONFIG_DIR=~/.config/kitty

header "kitty setup" "installs kitty, its fonts and config"

if [[ "$(uname)" == "Darwin" ]]; then
  STEPS=4
  if step "installing kitty"; then
    if brew list --cask kitty &> /dev/null; then
      quiet brew upgrade --cask kitty || true
      ok "up to date (homebrew)"
    elif command -v kitty &> /dev/null; then
      ok_warn "$(hl "$(kitty --version | awk '{print $2}')") installed outside homebrew, not upgrading"
    else
      quiet brew install --cask kitty
      ok "installed via homebrew"
    fi
  fi
else
  STEPS=7
  # apt's kitty lags years behind (0.21 on Ubuntu 22.04), so use the official
  # installer, which always fetches the latest release into ~/.local/kitty.app.
  KITTY_APP=~/.local/kitty.app
  if step "installing kitty"; then
    INSTALLED="$("$KITTY_APP/bin/kitty" --version 2> /dev/null | awk '{print $2}' || true)"
    LATEST="$("${CURL[@]}" -fsSL https://api.github.com/repos/kovidgoyal/kitty/releases/latest 2> /dev/null \
      | grep -m1 '"tag_name"' | sed -E 's/.*"v?([^"]+)".*/\1/' || true)"

    if [[ -n "$INSTALLED" && ( -z "$LATEST" || "$INSTALLED" == "$LATEST" ) ]]; then
      if [[ -z "$LATEST" ]]; then warn "could not look up the latest release, keeping $(clean "$INSTALLED")"; fi
      skip "$(hl "$INSTALLED") already installed"
    else
      "${CURL[@]}" -fsSL https://sw.kovidgoyal.net/kitty/installer.sh 2>> "$LOG" | sh /dev/stdin launch=n >> "$LOG" 2>&1
      ok "${INSTALLED:+$(hl "$INSTALLED") → }$(hl "$("$KITTY_APP/bin/kitty" --version | awk '{print $2}')")"
    fi
  fi

  if step "linking kitty and desktop launcher"; then
    mkdir -p ~/.local/bin ~/.local/share/applications
    ln -sf "$KITTY_APP/bin/kitty" "$KITTY_APP/bin/kitten" ~/.local/bin/
    # Desktop entries in ~/.local/share/applications override the system ones,
    # so the launcher starts this kitty even if an apt kitty is still around.
    quiet cp "$KITTY_APP"/share/applications/kitty*.desktop ~/.local/share/applications/
    sed -i "s|Icon=kitty|Icon=$KITTY_APP/share/icons/hicolor/256x256/apps/kitty.png|g; \
            s|Exec=kitty|Exec=$KITTY_APP/bin/kitty|g" \
        ~/.local/share/applications/kitty*.desktop
    ok "$(fn "~/.local/bin")"
  fi

  # An apt kitty in /usr/bin wins whenever ~/.local/bin is missing from PATH.
  # kitty-terminfo is marked manual so a later autoremove keeps it: hosts and
  # tmux still need the xterm-kitty entry it provides.
  if step "removing apt kitty"; then
    if dpkg -s kitty &> /dev/null; then
      APT_KITTY="$(dpkg-query -W -f='${Version}' kitty)"
      sudo_ready
      dpkg -s kitty-terminfo &> /dev/null && quiet sudo apt-mark manual kitty-terminfo
      apt_noninteractive remove kitty kitty-doc
      ok "$(hl "$APT_KITTY") removed, kitty-terminfo kept"
    else
      skip "not installed"
    fi
  fi

  if step "putting ~/.local/bin first in PATH"; then
    PATH_MARKER="# dotfiles: ~/.local/bin first in PATH"
    DETAIL=""
    for rc in ~/.bashrc ~/.zshrc; do
      [[ -f "$rc" ]] || continue
      if ! grep -q "$PATH_MARKER" "$rc"; then
        cat >> "$rc" <<'EOF'

# dotfiles: ~/.local/bin first in PATH
case ":$PATH:" in
  ":$HOME/.local/bin:"*) ;;
  *) export PATH="$HOME/.local/bin:$PATH" ;;
esac
EOF
        DETAIL+="${DETAIL:+, }added to $(fn "$rc")"
      else
        DETAIL+="${DETAIL:+, }already in $(fn "$rc")"
      fi
    done
    ok "${DETAIL:-no shell rc found}"
  fi
fi

if step "installing fonts"; then
  # The font scripts print their own steps.
  step_open
  spin_stop
  "${CURL[@]}" -fsSL "$DOTFILES_RAW/fonts/nerd-font.bash" | bash
  "${CURL[@]}" -fsSL "$DOTFILES_RAW/fonts/stix-math.bash" | bash
  ok
fi

if step "fetching kitty.conf"; then
  mkdir -p "$KITTY_CONFIG_DIR"

  # The download replaces kitty.conf wholesale; keep a backup when it differs, so
  # a change made only on this machine isn't lost without notice.
  KITTY_CONF_TMP=$(mktemp)
  quiet "${CURL[@]}" -fsSL "$DOTFILES_RAW/kitty/kitty.conf" -o "$KITTY_CONF_TMP"
  if [[ -f "$KITTY_CONFIG_DIR/kitty.conf" ]] && ! cmp -s "$KITTY_CONF_TMP" "$KITTY_CONFIG_DIR/kitty.conf"; then
    BACKUP="$KITTY_CONFIG_DIR/kitty.conf.bak.$(date +%Y%m%d%H%M%S)"
    cp "$KITTY_CONFIG_DIR/kitty.conf" "$BACKUP"
    warn "local kitty.conf differs from the repo, backed up to $BACKUP"
  fi
  mv "$KITTY_CONF_TMP" "$KITTY_CONFIG_DIR/kitty.conf"
  ok
fi

if step "fetching catppuccin theme"; then
  quiet "${CURL[@]}" -fsSL "$DOTFILES_RAW/kitty/catppuccin-mocha.conf" -o "$KITTY_CONFIG_DIR/catppuccin-mocha.conf"
  ok
fi

finish "saved" "$(path "$KITTY_CONFIG_DIR/kitty.conf")" "$(path "$KITTY_CONFIG_DIR/catppuccin-mocha.conf")"
note "restart kitty or reload its config to apply changes"
