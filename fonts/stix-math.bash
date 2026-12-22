#!/bin/bash
set -e

# Installs STIX Two Math on Linux as a fallback for symbols JetBrains Mono lacks,
# e.g. Claude Code's mode indicator ⏵ (U+23F5). macOS ships this exact file in
# /System/Library/Fonts/Supplemental and falls back to it, so installing it here
# makes both platforms draw those symbols the same way. Ubuntu's fonts-stix is
# still STIX 1.1, hence the download. Upstream hasn't released since 2.13
# (2021), so the version is pinned and checked by hash.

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

STIX_TAG="v2.13b171"
STIX_SHA256="3a5f3f26f40d5698b3c62dd085d48d6663696a3f80825aab8b553d5097518e8c"
FONT_DIR=~/.local/share/fonts
FONT_FILE="$FONT_DIR/STIXTwoMath-Regular.otf"

STEP_N=3
panel "$CYAN" "stix two math setup" "installs $STIX_TAG as a symbol fallback font"

if step "checking installed font"; then
  if [[ "$(uname)" == "Darwin" ]]; then
    ok "ships with macOS, nothing to do"
    exit 0
  fi
  if [[ -f "$FONT_FILE" ]] && echo "$STIX_SHA256  $FONT_FILE" | sha256sum -c --status; then
    ok "$(hl "$STIX_TAG") already installed"
    exit 0
  fi
  ok "not installed"
fi

if step "downloading stix two math"; then
  TMP_FILE=$(mktemp)
  download "STIXTwoMath-Regular.otf" "https://raw.githubusercontent.com/stipub/stixfonts/${STIX_TAG}/fonts/static_otf/STIXTwoMath-Regular.otf" "$TMP_FILE"
  if ! echo "$STIX_SHA256  $TMP_FILE" | sha256sum -c --status; then
    rm -f "$TMP_FILE"
    fail "downloaded STIX Two Math does not match the expected SHA-256"
  fi
  ok "sha-256 verified"
fi

if step "installing font"; then
  mkdir -p "$FONT_DIR"
  mv "$TMP_FILE" "$FONT_FILE"
  chmod 644 "$FONT_FILE"
  quiet fc-cache -f "$FONT_DIR"
  ok "$(hl "$STIX_TAG")"
fi

saved "$FONT_FILE"
