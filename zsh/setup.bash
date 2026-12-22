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

# Install a package via the platform's package manager.
# Runs `apt-get update` once on Linux so packages can be located on fresh hosts.
APT_UPDATED=0
install_pkg() {
  local pkg="$1"
  if [[ "$(uname)" == "Darwin" ]]; then
    quiet brew install "$pkg"
  elif command -v apt-get &> /dev/null; then
    if [ "$APT_UPDATED" -eq 0 ]; then
      apt_noninteractive update
      APT_UPDATED=1
    fi
    apt_noninteractive install "$pkg"
  else
    fail "no supported package manager found, install '${pkg}' manually"
  fi
}

# Portable in-place sed (BSD sed on macOS needs an explicit empty suffix).
sed_i() {
  if [[ "$(uname)" == "Darwin" ]]; then
    sed -i '' "$@"
  else
    sed -i "$@"
  fi
}

upsert_function() {
  local rc_file="$1"
  local fn_name="$2"
  local tmp_rc

  if grep -q "^function ${fn_name}()" "$rc_file"; then
    tmp_rc="$(mktemp)"
    # Remove the existing function block *and* any blank lines immediately
    # preceding it, so repeated runs don't accumulate whitespace.
    awk -v fn="$fn_name" '
      $0 ~ "^function " fn "\\(\\) \\{$" { in_fn = 1; nbuf = 0; next }
      in_fn == 1 && /^}$/ { in_fn = 0; next }
      in_fn == 1 { next }
      /^[[:space:]]*$/ { buf[nbuf++] = $0; next }
      { for (i = 0; i < nbuf; i++) print buf[i]; nbuf = 0; print }
      END { for (i = 0; i < nbuf; i++) print buf[i] }
    ' "$rc_file" > "$tmp_rc"
    mv "$tmp_rc" "$rc_file"
  fi
}

RC=~/.zshrc

STEPS=9
header "zsh setup" "installs zsh and fzf, adds startup tweaks and helpers to ~/.zshrc"

if step "installing zsh"; then
  if ! command -v zsh &> /dev/null; then
    install_pkg zsh
    ok "installed"
  else
    skip "already installed"
  fi
fi

if step "checking ~/.zshrc"; then
  if [ ! -f "$RC" ]; then
    touch "$RC"
    ok "created"
  else
    ok "found"
  fi
fi

if step "installing fzf"; then
  if ! command -v fzf &> /dev/null; then
    install_pkg fzf
    ok "installed"
  else
    skip "already installed"
  fi
fi

if step "setting fzf key bindings"; then
  FZF_MARKER="# dotfiles: fzf key bindings"
  if ! grep -q "$FZF_MARKER" "$RC"; then
    cat >> "$RC" <<'EOF'

# dotfiles: fzf key bindings
if command -v fzf &> /dev/null; then
  # Cache fzf's zsh integration to a file so we spawn fzf at most once a week
  # instead of twice on every shell startup (Ctrl-R, Ctrl-T, Alt-C).
  _fzf_cache="$HOME/.cache/fzf-init.zsh"
  [ -d "${_fzf_cache:h}" ] || mkdir -p "${_fzf_cache:h}"
  if [ ! -s "$_fzf_cache" ] || [ -n "$(find "$_fzf_cache" -mtime +7 2>/dev/null)" ]; then
    if fzf --zsh > "$_fzf_cache.tmp" 2>/dev/null && [ -s "$_fzf_cache.tmp" ]; then
      # fzf >= 0.48
      mv "$_fzf_cache.tmp" "$_fzf_cache"
    else
      rm -f "$_fzf_cache.tmp"
      # Older fzf without `--zsh`: cache the key-bindings script from disk.
      for _fzf_kb in \
        "$(brew --prefix 2>/dev/null)/opt/fzf/shell/key-bindings.zsh" \
        /usr/share/fzf/key-bindings.zsh \
        /usr/share/doc/fzf/examples/key-bindings.zsh; do
        [ -f "$_fzf_kb" ] && cp "$_fzf_kb" "$_fzf_cache" && break
      done
      unset _fzf_kb
    fi
  fi
  [ -s "$_fzf_cache" ] && source "$_fzf_cache"
  unset _fzf_cache
fi
EOF
    ok "added"
  else
    skip "already present"
  fi
fi

# Lazy-load nvm — sourcing nvm.sh eagerly costs ~80ms on every shell. Defer
# it until `nvm` is first run. node/npm/npx keep resolving to whatever is on
# PATH (e.g. Homebrew) at full speed.
if step "setting lazy nvm loader"; then
  NVM_LAZY_MARKER="# dotfiles: lazy nvm"
  if ! grep -q "$NVM_LAZY_MARKER" "$RC"; then
    # Strip the classic eager nvm lines the nvm installer appends, if present.
    if grep -qE '^\[ -s "\$NVM_DIR/nvm\.sh" \]|^export NVM_DIR=' "$RC"; then
      tmp_rc="$(mktemp)"
      grep -vE '^export NVM_DIR=|^\[ -s "\$NVM_DIR/nvm\.sh" \]|^\[ -s "\$NVM_DIR/bash_completion" \]' "$RC" > "$tmp_rc"
      mv "$tmp_rc" "$RC"
    fi
    cat >> "$RC" <<'EOF'

# dotfiles: lazy nvm
export NVM_DIR="$HOME/.nvm"
nvm() {
  unset -f nvm
  [ -s "$NVM_DIR/nvm.sh" ] && source "$NVM_DIR/nvm.sh"
  [ -s "$NVM_DIR/bash_completion" ] && source "$NVM_DIR/bash_completion"
  nvm "$@"
}
EOF
    ok "added"
  else
    skip "already present"
  fi
fi

# Oh My Zsh startup tweaks — only when OMZ is actually sourced in the rc.
if step "tuning oh my zsh startup"; then
  DETAIL="not used in ~/.zshrc"
  if grep -q 'source \$ZSH/oh-my-zsh.sh' "$RC"; then
    DETAIL=""
    # a) Stop the periodic update-check git fetch that can stall startup.
    if grep -qE "^zstyle ':omz:update' mode " "$RC"; then
      if grep -q "^zstyle ':omz:update' mode disabled" "$RC"; then
        DETAIL="update check already off, "
      else
        sed_i "s|^zstyle ':omz:update' mode .*|zstyle ':omz:update' mode disabled  # dotfiles: no update fetch on startup|" "$RC"
        DETAIL="update check disabled, "
      fi
    fi
    # b) Skip the compaudit security scan on every compinit (safe single-user).
    if grep -q '^ZSH_DISABLE_COMPFIX=' "$RC"; then
      DETAIL+="ZSH_DISABLE_COMPFIX already set"
    else
      tmp_rc="$(mktemp)"
      awk '
        /^source \$ZSH\/oh-my-zsh.sh/ && !done {
          print "ZSH_DISABLE_COMPFIX=\"true\"  # dotfiles: skip compaudit on startup"
          print ""
          done = 1
        }
        { print }
      ' "$RC" > "$tmp_rc"
      mv "$tmp_rc" "$RC"
      DETAIL+="ZSH_DISABLE_COMPFIX set"
    fi
  fi
  ok "$DETAIL"
fi

if step "setting EDITOR"; then
  EDITOR_MARKER="# dotfiles: EDITOR setup"
  if ! grep -q "$EDITOR_MARKER" "$RC"; then
    cat >> "$RC" <<EOF

$EDITOR_MARKER
if command -v nvim &> /dev/null; then
    export EDITOR=nvim
elif command -v vim &> /dev/null; then
    export EDITOR=vim
elif command -v vi &> /dev/null; then
    export EDITOR=vi
elif command -v nano &> /dev/null; then
    export EDITOR=nano
fi
EOF
    ok "added"
  else
    skip "already present"
  fi
fi

# NOTE: upsert-based sections (ss, p) re-append on every run, so they must come
# after all append-once marker sections above to keep the file order stable.
if step "setting ss() ssh host picker"; then
  upsert_function "$RC" "ss"
  cat >> "$RC" << 'EOF'

function ss() {
    host=$(cat /etc/hosts | awk '/# End Checkpoint/{exit} p && $0 != "" {print} /# Checkpoint/{p=1}' | sed "s/.*\ //" | fzf)
    [[ -n $TMUX && -n $host ]] && tmux rename-window "$host"
    ssh -v "$host"
}
EOF
  ok
fi

if step "setting p() project switcher"; then
  upsert_function "$RC" "p"
  cat >> "$RC" << 'EOF'

function p() {
    local project_dirs=(
        # Add your project directories here, e.g.:
        # ~/Projects
        # ~/Work
    )
    local selected
    selected=$(
        for d in "${project_dirs[@]}"; do
            ls -1 "$d" | sed "s|^|${d##*/}/|"
        done | fzf
    )
    if [ -n "$selected" ]; then
        local base="${selected%%/*}"
        for d in "${project_dirs[@]}"; do
            [[ "${d##*/}" == "$base" ]] && cd "$d/${selected#*/}" && return
        done
    fi
}
EOF
  ok
fi

finish "saved" "$(path "$RC")"
note "open a new terminal or run: source ~/.zshrc"
