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

STEP_N=9
panel "$CYAN" "zsh setup" "installs zsh and fzf, adds startup tweaks and helpers to ~/.zshrc"

if step "installing zsh"; then
  if ! command -v zsh &> /dev/null; then
    install_pkg zsh
    ok "installed"
  else
    ok "already installed"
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
    ok "already installed"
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
    ok "already present"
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
    ok "already present"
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
    ok "already present"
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

saved "$RC"
note "open a new terminal or run: source ~/.zshrc"
