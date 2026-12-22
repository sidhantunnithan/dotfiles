#!/bin/bash
set -e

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

panel "$CYAN" "kitty setup" "installs kitty, its fonts and config"

if [[ "$(uname)" == "Darwin" ]]; then
  STEP_N=4
  if step "installing kitty"; then
    if brew list --cask kitty &> /dev/null; then
      quiet brew upgrade --cask kitty || true
      ok "up to date (homebrew)"
    elif command -v kitty &> /dev/null; then
      skip "$(hl "$(kitty --version | awk '{print $2}')") installed outside homebrew, not upgrading"
    else
      quiet brew install --cask kitty
      ok "installed via homebrew"
    fi
  fi
else
  STEP_N=7
  # apt's kitty lags years behind (0.21 on Ubuntu 22.04), so use the official
  # installer, which always fetches the latest release into ~/.local/kitty.app.
  KITTY_APP=~/.local/kitty.app
  if step "installing kitty"; then
    INSTALLED="$("$KITTY_APP/bin/kitty" --version 2> /dev/null | awk '{print $2}' || true)"
    LATEST="$("${CURL[@]}" -fsSL https://api.github.com/repos/kovidgoyal/kitty/releases/latest 2> /dev/null \
      | grep -m1 '"tag_name"' | sed -E 's/.*"v?([^"]+)".*/\1/' || true)"

    if [[ -n "$INSTALLED" && ( -z "$LATEST" || "$INSTALLED" == "$LATEST" ) ]]; then
      if [[ -z "$LATEST" ]]; then warn "could not look up the latest release, keeping $(clean "$INSTALLED")"; fi
      ok "$(hl "$INSTALLED") already installed"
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
      ok "not installed"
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

saved "$KITTY_CONFIG_DIR/kitty.conf" "$KITTY_CONFIG_DIR/catppuccin-mocha.conf"
note "restart kitty or reload its config to apply changes"
