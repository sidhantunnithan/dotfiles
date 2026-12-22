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

# Downloads with a progress bar, and fails if the size doesn't match what the
# server announced.
download() { # <name> <url> <dest>
  local name="$1" url="$2" dest="$3" total have=0 start=$SECONDS
  spin_stop
  total="$("${CURL[@]}" --max-time 10 -fsSLI "$url" 2> /dev/null | tr -d '\r' \
    | awk 'tolower($1) == "content-length:" { n = $2 } END { printf "%d", n }' || true)"
  event "$CYAN" "↓" "${BOLD}$(clean "$name")${RESET}$(awk -v t="$total" 'BEGIN { if (t > 0) printf " · %.1f MB", t / 1e6 }')"
  rm -f "$dest"
  "${CURL[@]}" -fsSL "$url" -o "$dest" 2>> "$LOG" &
  DL_PID=$!
  while kill -0 "$DL_PID" 2> /dev/null; do
    if [[ -n "$FANCY" ]]; then
      if [[ -f "$dest" ]]; then have=$(($(wc -c < "$dest"))); fi
      printf '%s' "${CLR}  $(clean "$name") $(awk -v h="$have" -v t="$total" -v s=$((SECONDS - start)) 'BEGIN {
        if (t > 0) for (i = 0; i < 24; i++) printf "%s", (i < 24 * h / t ? "━" : "─")
        rate = h / (s > 0 ? s : 1)
        printf " %.1f/%s MB · %.1f MB/s", h / 1e6, (t > 0 ? sprintf("%.1f", t / 1e6) : "?"), rate / 1e6
        if (t > 0 && rate > 0) printf " · eta %ds", (t - h) / rate
      }')" >&2
    fi
    sleep 0.2
  done
  wait "$DL_PID" || fail "could not download $url" "$(tail -n 1 "$LOG")"
  DL_PID=""
  have=$(($(wc -c < "$dest")))
  if ((total > 0 && have != total)); then
    fail "$name is truncated: got $have of $total bytes"
  fi
  spin_start
}

STEP_N=6
panel "$CYAN" "tmux setup" "installs tmux, its plugins and config"

# Pinned to brew's current stable release; Linux builds the same version from
# source. Bump this when brew moves on, or macOS will reinstall on every run.
TMUX_VERSION="3.8"
if step "installing tmux $TMUX_VERSION"; then
  if [[ "$(tmux -V 2> /dev/null)" == "tmux ${TMUX_VERSION}" ]]; then
    ok "already installed"
  else
    if command -v tmux &> /dev/null; then
      warn "replacing $(clean "$(tmux -V)")"
      if [[ "$(uname)" == "Darwin" ]]; then
        quiet brew uninstall tmux
      else
        apt_noninteractive remove tmux
      fi
    fi
    if [[ "$(uname)" == "Darwin" ]]; then
      quiet brew install tmux
    else
      apt_noninteractive install libevent-dev libncurses-dev build-essential bison pkg-config
      TMUX_TAR="tmux-${TMUX_VERSION}.tar.gz"
      download "$TMUX_TAR" "https://github.com/tmux/tmux/releases/download/${TMUX_VERSION}/${TMUX_TAR}" "/tmp/${TMUX_TAR}"
      quiet tar -xzf "/tmp/${TMUX_TAR}" -C /tmp
      (cd "/tmp/tmux-${TMUX_VERSION}" && quiet ./configure && quiet make)
      sudo_ready
      quiet sudo make -C "/tmp/tmux-${TMUX_VERSION}" install
      rm -rf "/tmp/${TMUX_TAR}" "/tmp/tmux-${TMUX_VERSION}"
    fi
    ok "installed"
  fi
fi

if step "cloning tmux plugin manager"; then
  rm -rf ~/.config/tmux/plugins/tpm
  quiet git clone https://github.com/tmux-plugins/tpm ~/.config/tmux/plugins/tpm
  ok
fi

if step "cloning catppuccin theme"; then
  rm -rf ~/.config/tmux/plugins/catppuccin
  mkdir -p ~/.config/tmux/plugins/catppuccin
  quiet git clone -b v2.1.2 https://github.com/catppuccin/tmux.git ~/.config/tmux/plugins/catppuccin/tmux
  ok "$(hl v2.1.2)"
fi

DOTFILES_RAW="https://raw.githubusercontent.com/sidhantunnithan/dotfiles/main"
if step "fetching tmux.conf"; then
  mkdir -p ~/.config/tmux
  quiet "${CURL[@]}" -fsSL "$DOTFILES_RAW/tmux/.tmux.conf" -o ~/.config/tmux/tmux.conf
  ok
fi

# tpm only fetches the @plugin entries when asked (prefix + I); do it here so
# resurrect/continuum are actually present. Reads the plugin list from the
# config above, so it must run after the download.
if step "installing tmux plugins"; then
  quiet ~/.config/tmux/plugins/tpm/bin/install_plugins
  ok
fi

if step "reloading tmux config"; then
  if tmux list-sessions &> /dev/null; then
    quiet tmux source-file ~/.config/tmux/tmux.conf
    ok
  else
    ok "tmux not running, applies on next session"
  fi
fi

saved ~/.config/tmux/tmux.conf ~/.config/tmux/plugins
