#!/bin/bash
#
# setup-agents.sh: guided setup for running coding agents in their own
# rootless Podman containers on a Mac.
#
# It asks a few questions, shows what it will do, then checks each piece and
# changes only what doesn't match your answers. Your answers are saved and
# offered as the defaults next time, so running it again with the same
# answers changes nothing. It asks before anything that deletes or stops.
#
#   ./setup-agents.sh            guided setup
#   ./setup-agents.sh --verify   only run the checks

# Literal ~ is for display, and single-quoted $VARS expand inside containers.
# shellcheck disable=SC2088,SC2016

set -uo pipefail

REPO_DIR=$(cd "$(dirname "$0")" && pwd -P)
CONF_DIR="${AGENTS_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/agents}"
CONF="$CONF_DIR/config"
ZSHRC="${ZDOTDIR:-$HOME}/.zshrc"
CONTAINERS_CONF="${XDG_CONFIG_HOME:-$HOME/.config}/containers/containers.conf"
CADDY_IMAGE=docker.io/library/caddy:2
TEST_IMAGE=docker.io/library/alpine:3
CACHE_IMAGE=localhost/claude-dev
LIBKRUN_MAX_GB=60 # krunkit refuses more than 61440 MiB and only says "exit code 1"

if [ -d /opt/podman/bin ]; then
  case ":$PATH:" in *:/opt/podman/bin:*) ;; *) PATH="/opt/podman/bin:$PATH" ;; esac
fi

# ---------------------------------------------------------------- output ----

if [ -t 1 ]; then
  B=$'\033[1m' D=$'\033[2m' G=$'\033[32m' Y=$'\033[33m' R=$'\033[31m' N=$'\033[0m'
else
  B='' D='' G='' Y='' R='' N=''
fi
step() { printf '\n%s== %s ==%s\n' "$B" "$*" "$N"; }
info() { printf '   %s\n' "$*"; }
ok() { printf '   %s✓%s %s\n' "$G" "$N" "$*"; }
warn() { printf '   %s!%s %s\n' "$Y" "$N" "$*"; }
bad() { printf '   %s✗%s %s\n' "$R" "$N" "$*"; }
die() {
  bad "$*"
  exit 1
}
indent() { sed "s/^/       $D/; s/\$/$N/"; }
trap 'printf "\n"; bad "Stopped."; exit 130' INT

CHANGES=''
changed() { CHANGES="$CHANGES   - $*
"; }

# ---------------------------------------------------------------- prompts ---

read_answer() {
  IFS= read -r REPLY || die "No answer (end of input). Nothing more was changed."
}

# ask_int VAR "Question" default min max
ask_int() {
  local var=$1 q=$2 def=$3 min=$4 max=$5
  while :; do
    printf '   %s (%s to %s) [%s]: ' "$q" "$min" "$max" "$def"
    read_answer
    [ -n "$REPLY" ] || REPLY=$def
    case $REPLY in
      '' | *[!0-9]*) warn "Enter a whole number." ;;
      *)
        REPLY=$((10#$REPLY))
        if [ "$REPLY" -lt "$min" ] || [ "$REPLY" -gt "$max" ]; then
          warn "Enter a number from $min to $max."
        else
          printf -v "$var" '%s' "$REPLY"
          return
        fi
        ;;
    esac
  done
}

# ask_text VAR "Question" default: any text; Enter keeps the default.
ask_text() {
  local var=$1 q=$2 def=$3
  printf '   %s%s: ' "$q" "${def:+ [$def]}"
  read_answer
  printf -v "$var" '%s' "${REPLY:-$def}"
}

# ask_yn VAR "Question" yes|no
ask_yn() {
  local var=$1 q=$2 def=$3 hint='y/N'
  [ "$def" = yes ] && hint='Y/n'
  while :; do
    printf '   %s [%s]: ' "$q" "$hint"
    read_answer
    case $(printf %s "$REPLY" | tr '[:upper:]' '[:lower:]') in
      '') printf -v "$var" '%s' "$def"; return ;;
      y | yes) printf -v "$var" yes; return ;;
      n | no) printf -v "$var" no; return ;;
      *) warn "Answer y or n." ;;
    esac
  done
}

confirm() {
  local answer
  ask_yn answer "$1" "${2:-no}"
  [ "$answer" = yes ]
}

min() { if [ "$1" -lt "$2" ]; then echo "$1"; else echo "$2"; fi; }

# A default that may be out of range (an old answer, or a machine made by
# hand) is pulled back inside it.
clamp() {
  local v=$1 lo=$2 hi=$3
  [ "$v" -lt "$lo" ] && v=$lo
  [ "$v" -gt "$hi" ] && v=$hi
  echo "$v"
}

# ------------------------------------------------------------------ files ---

backup() {
  [ -e "$1" ] || return 0
  local b
  b="$1.bak-$(date +%Y%m%d-%H%M%S)"
  cp -p "$1" "$b" && info "Backed up $1 to $b"
  changed "backup: $b"
}

# install_file SRC DEST: copy if missing or different. Returns 0 if it changed.
install_file() {
  local src=$1 dest=$2
  if [ -f "$dest" ] && cmp -s "$src" "$dest"; then
    ok "$dest is up to date"
    return 1
  fi
  mkdir -p "$(dirname "$dest")"
  if [ -f "$dest" ]; then
    cp "$src" "$dest" && ok "Updated $dest"
  else
    cp "$src" "$dest" && ok "Installed $dest"
  fi
  changed "$dest"
  return 0
}

# real_path PATH: PATH with symlinks resolved, even if its last parts don't
# exist yet (the nearest existing parent is resolved).
real_path() {
  local p=$1 tail=''
  while [ ! -d "$p" ] && [ "$p" != / ]; do
    tail="/$(basename "$p")$tail"
    p=$(dirname "$p")
  done
  printf '%s%s' "$(cd "$p" && pwd -P)" "$tail"
}

# Show $HOME as ~ for reading.
tilde() { case $1 in "$HOME"/*) printf '~/%s' "${1#"$HOME"/}" ;; *) printf '%s' "$1" ;; esac; }

# ---------------------------------------------------------- machine facts ---

machine_facts() {
  M_EXISTS=no M_NAME='' M_STATE='' M_CPUS=0 M_MEM=0 M_DISK=0 M_ROOTFUL=false
  local out
  out=$(podman machine inspect --format \
    '{{.Name}}|{{.State}}|{{.Resources.CPUs}}|{{.Resources.Memory}}|{{.Resources.DiskSize}}|{{.Rootful}}' \
    2>/dev/null) || return 0
  [ -n "$out" ] || return 0
  IFS='|' read -r M_NAME M_STATE M_CPUS M_MEM M_DISK M_ROOTFUL <<EOF
$out
EOF
  M_EXISTS=yes
}

# Folders of the Mac the running machine can see, one per line.
# findmnt -r writes awkward characters as \xHH (a space is \x20); decode them.
machine_mounts() {
  local line
  podman machine ssh "$M_NAME" findmnt -rn -t virtiofs -o TARGET 2>/dev/null | tr -d '\r' |
    while IFS= read -r line; do printf '%b\n' "$line"; done | sort
}

port_in_use() { lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; }
proxy_port_now() {
  podman container inspect agent-proxy \
    --format '{{index .Config.Labels "setup-agents.proxy-port"}}' 2>/dev/null
}

# -------------------------------------------------------------- preflight ---

preflight() {
  step "Checking this Mac"
  [ "$(uname)" = Darwin ] || die "This is for macOS; uname says $(uname)."
  [ "$(id -u)" -ne 0 ] || die "Run this as yourself, without sudo."
  command -v podman >/dev/null 2>&1 ||
    die "Podman isn't installed. Install Podman Desktop from https://podman-desktop.io/downloads, then run this again."

  HOST_CPUS=$(sysctl -n hw.ncpu)
  HOST_MEM_GB=$(($(sysctl -n hw.memsize) / 1073741824))
  VM_TYPE=$(podman machine info --format '{{.Host.VMType}}' 2>/dev/null) || VM_TYPE=unknown
  ok "macOS $(sw_vers -productVersion): $HOST_CPUS cores, $HOST_MEM_GB GB memory"
  ok "$(podman --version), VM type $VM_TYPE"

  machine_facts
  if [ "$M_EXISTS" = yes ]; then
    ok "Machine $M_NAME: $M_CPUS cores, $((M_MEM / 1024)) GB memory, $M_DISK GB disk ($M_STATE)"
  else
    info "No Podman machine yet. This will create one."
  fi

  LOGIN_SHELL=$(dscl . -read "/Users/$USER" UserShell 2>/dev/null | awk '{print $2}')
  [ -n "$LOGIN_SHELL" ] || LOGIN_SHELL=${SHELL:-unknown}
  case $LOGIN_SHELL in
    */zsh) ok "Your shell is zsh" ;;
    *)
      warn "Your login shell is $LOGIN_SHELL. The agent commands are zsh functions, loaded"
      warn "from ~/.zshrc, so they work only in zsh. Run 'zsh' first, or switch with chsh -s /bin/zsh."
      ;;
  esac

  HAVE_GIT=no
  if command -v git >/dev/null 2>&1; then
    if [ "$(command -v git)" != /usr/bin/git ] || xcode-select -p >/dev/null 2>&1; then
      HAVE_GIT=yes
    fi
  fi
}

# ---------------------------------------------------------------- answers ---

load_config() {
  # shellcheck source=/dev/null
  [ -r "$CONF" ] && . "$CONF"
  : "${AGENTS_WORKSPACE:=}" "${MACHINE_CPUS:=}" "${MACHINE_MEMORY_GB:=}" "${MACHINE_DISK_GB:=}"
  : "${AGENT_LIMITS:=}" "${AGENT_CPUS:=}" "${AGENT_MEMORY_GB:=}"
  : "${AGENT_GH_TOKEN:=}" "${AGENT_PROXY:=}" "${AGENT_PROXY_PORT:=}" "${AGENT_CACHE:=}"
  : "${AGENT_GIT_NAME:=}" "${AGENT_GIT_EMAIL:=}"
}

ask_all() {
  step "Your choices"
  if [ -r "$CONF" ]; then
    info "Your last answers are in brackets. Press Enter to keep each one."
  else
    info "Suggestions are in brackets. Press Enter to accept each one."
  fi

  # Projects folder -----------------------------------------------------
  printf '\n'
  info "${B}Projects folder.${N} The Podman machine can see this folder and nothing"
  info "else on the Mac. Agents start from a project folder inside it."
  local ws
  while :; do
    printf '   Projects folder [%s]: ' "$(tilde "${AGENTS_WORKSPACE:-$HOME/workspace}")"
    read_answer
    ws=${REPLY:-${AGENTS_WORKSPACE:-$HOME/workspace}}
    case $ws in "~") ws=$HOME ;; "~/"*) ws="$HOME/${ws#"~/"}" ;; esac
    ws=${ws%/}
    case $ws in
      /*) ;;
      *) warn "Give a full path, like ~/workspace."; continue ;;
    esac
    if [ "$ws" = "$HOME" ] || [ -z "$ws" ] || [ "$ws" = /Users ]; then
      warn "Pick a folder inside your home folder, not the home folder itself."
      continue
    fi
    break
  done
  # Use the real path: the machine shares the folder by this exact path, and
  # agent resolves symlinks, so a symlinked folder must be stored resolved.
  local real
  real=$(real_path "$ws")
  if [ "$real" != "$ws" ]; then
    info "$(tilde "$ws") is really $(tilde "$real"); using that."
    ws=$real
  fi
  AGENTS_WORKSPACE=$ws

  # Machine ---------------------------------------------------------------
  printf '\n'
  info "${B}Podman machine.${N} The Linux VM every agent runs in."
  info "This Mac has $HOST_CPUS cores and $HOST_MEM_GB GB of memory."
  local mem_max=$((HOST_MEM_GB - 2)) disk_min=20 def
  if [ "$VM_TYPE" = libkrun ]; then
    mem_max=$(min "$mem_max" "$LIBKRUN_MAX_GB")
    info "The libkrun VM can't have more than $LIBKRUN_MAX_GB GB of memory."
  fi
  if [ "$M_EXISTS" = yes ]; then
    disk_min=$M_DISK
    info "Its disk can grow but not shrink, so the disk can't go below $M_DISK GB."
  fi

  def=${MACHINE_CPUS:-}
  [ -n "$def" ] || { [ "$M_EXISTS" = yes ] && def=$M_CPUS; }
  [ -n "$def" ] || def=$((HOST_CPUS > 2 ? HOST_CPUS - 2 : 1))
  ask_int MACHINE_CPUS "Cores" "$(clamp "$def" 1 "$HOST_CPUS")" 1 "$HOST_CPUS"

  def=${MACHINE_MEMORY_GB:-}
  [ -n "$def" ] || { [ "$M_EXISTS" = yes ] && def=$((M_MEM / 1024)); }
  [ -n "$def" ] || def=$(min $((HOST_MEM_GB / 2)) "$mem_max")
  ask_int MACHINE_MEMORY_GB "Memory in GB" "$(clamp "$def" 2 "$mem_max")" 2 "$mem_max"

  def=${MACHINE_DISK_GB:-}
  [ -n "$def" ] || { [ "$M_EXISTS" = yes ] && def=$M_DISK; }
  [ -n "$def" ] || def=300
  ask_int MACHINE_DISK_GB "Disk in GB" "$(clamp "$def" "$disk_min" 4000)" "$disk_min" 4000
  local free_gb
  free_gb=$(df -g "$HOME" | awk 'NR==2 {print $4}')
  if [ -n "$free_gb" ] && [ "$MACHINE_DISK_GB" -gt "$free_gb" ]; then
    warn "That's more than the $free_gb GB free now. The disk only uses space as it fills,"
    warn "so this works until the VM actually stores that much."
  fi

  # Commit identity ---------------------------------------------------------
  printf '\n'
  info "${B}Commits.${N} Agents commit in their project as this name and email."
  info "Commits are unsigned: your signing key stays on the Mac."
  local gn='' ge=''
  if [ "$HAVE_GIT" = yes ]; then
    gn=$(git -C / config --global --get user.name 2>/dev/null)
    ge=$(git -C / config --global --get user.email 2>/dev/null)
  fi
  ask_text AGENT_GIT_NAME "Name" "${AGENT_GIT_NAME:-$gn}"
  ask_text AGENT_GIT_EMAIL "Email" "${AGENT_GIT_EMAIL:-$ge}"
  if [ -z "$AGENT_GIT_NAME" ] || [ -z "$AGENT_GIT_EMAIL" ]; then
    warn "Without both, git in the agents can't commit until you set them there."
  fi

  # Per-agent limits ----------------------------------------------------
  printf '\n'
  info "${B}Limits.${N} Without them, one agent can use the whole machine and starve the others."
  ask_yn AGENT_LIMITS "Limit each agent?" "${AGENT_LIMITS:-yes}"
  if [ "$AGENT_LIMITS" = yes ]; then
    def=${AGENT_CPUS:-$(min 8 "$MACHINE_CPUS")}
    ask_int AGENT_CPUS "Cores per agent" "$(clamp "$def" 1 "$MACHINE_CPUS")" 1 "$MACHINE_CPUS"
    def=${AGENT_MEMORY_GB:-$(min 16 "$MACHINE_MEMORY_GB")}
    ask_int AGENT_MEMORY_GB "Memory per agent in GB" "$(clamp "$def" 1 "$MACHINE_MEMORY_GB")" 1 "$MACHINE_MEMORY_GB"
  fi

  # Token -----------------------------------------------------------------
  printf '\n'
  info "${B}GitHub token.${N} Agents get a token you keep in the Keychain as \$GH_TOKEN."
  info "Use a fine-grained token limited to the repositories agents need."
  ask_yn AGENT_GH_TOKEN "Give agents a GitHub token?" "${AGENT_GH_TOKEN:-no}"

  # Proxy -----------------------------------------------------------------
  printf '\n'
  info "${B}Proxy.${N} Opens any web port in an agent at"
  info "http://agent-<name>-<project>--<port>.localhost:<proxy port>."
  info "Agents on the proxy's network can also reach each other's services."
  ask_yn AGENT_PROXY "Set up the proxy?" "${AGENT_PROXY:-no}"
  if [ "$AGENT_PROXY" = yes ]; then
    local mine
    mine=$(proxy_port_now)
    while :; do
      ask_int AGENT_PROXY_PORT "Proxy port on this Mac" "${AGENT_PROXY_PORT:-8080}" 1024 65535
      if [ "$AGENT_PROXY_PORT" != "$mine" ] && port_in_use "$AGENT_PROXY_PORT"; then
        warn "Something on this Mac already listens on $AGENT_PROXY_PORT. Pick another port."
        continue
      fi
      break
    done
  fi

  # Cache -----------------------------------------------------------------
  printf '\n'
  info "${B}Shared image cache.${N} A read-only store of images every agent can use"
  info "without pulling its own copy. Experimental: agents work fine without it."
  ask_yn AGENT_CACHE "Set up the shared image cache?" "${AGENT_CACHE:-no}"

  # Summary ---------------------------------------------------------------
  step "Summary"
  printf '   %-20s %s\n' "Projects folder" "$(tilde "$AGENTS_WORKSPACE")"
  printf '   %-20s %s\n' "Podman machine" "$MACHINE_CPUS cores, $MACHINE_MEMORY_GB GB memory, $MACHINE_DISK_GB GB disk"
  if [ "$AGENT_LIMITS" = yes ]; then
    printf '   %-20s %s\n' "Each agent" "up to $AGENT_CPUS cores and $AGENT_MEMORY_GB GB memory"
  else
    printf '   %-20s %s\n' "Each agent" "no limit"
  fi
  printf '   %-20s %s\n' "Commits as" "${AGENT_GIT_NAME:-?} <${AGENT_GIT_EMAIL:-?}>"
  printf '   %-20s %s\n' "GitHub token" "$([ "$AGENT_GH_TOKEN" = yes ] && echo "from the Keychain" || echo off)"
  printf '   %-20s %s\n' "Proxy" "$([ "$AGENT_PROXY" = yes ] && echo "on port $AGENT_PROXY_PORT" || echo off)"
  printf '   %-20s %s\n' "Shared image cache" "$([ "$AGENT_CACHE" = yes ] && echo on || echo off)"
  printf '\n'
  info "Nothing has changed yet. Next, this checks each piece and changes only"
  info "what differs. It asks again before stopping or deleting anything."
  confirm "Go ahead?" yes || {
    info "Stopped. Nothing changed."
    exit 0
  }
}

save_config() {
  mkdir -p "$CONF_DIR"
  local tmp
  tmp=$(mktemp)
  {
    echo "# Written by setup-agents.sh. Run it again to change these."
    local v
    for v in AGENTS_WORKSPACE MACHINE_CPUS MACHINE_MEMORY_GB MACHINE_DISK_GB \
      AGENT_LIMITS AGENT_CPUS AGENT_MEMORY_GB AGENT_GH_TOKEN \
      AGENT_PROXY AGENT_PROXY_PORT AGENT_CACHE AGENT_GIT_NAME AGENT_GIT_EMAIL; do
      printf '%s=%q\n' "$v" "${!v}"
    done
  } >"$tmp"
  if [ -f "$CONF" ] && cmp -s "$tmp" "$CONF"; then
    rm -f "$tmp"
  else
    mv "$tmp" "$CONF"
    changed "$CONF"
  fi
}

# ---------------------------------------------------------------- folders ---

step_folders() {
  step "Folders"
  local d
  for d in "$AGENTS_WORKSPACE" "$AGENTS_WORKSPACE/shared" "$AGENTS_WORKSPACE/wiki" \
    "$AGENTS_WORKSPACE/scratch" "$AGENTS_WORKSPACE/agents"; do
    if [ -d "$d" ]; then
      ok "$(tilde "$d") exists"
    else
      mkdir -p "$d" && ok "Created $(tilde "$d")" && changed "created $d"
    fi
  done
  # Agents can write to the wiki, and git on the Mac runs hooks and commands
  # named in a repo's .git. So the wiki's repository lives outside the
  # projects folder, where the VM can't reach it, and you use agent-wiki.
  local wiki="$AGENTS_WORKSPACE/wiki" gd="$CONF_DIR/wiki.git"
  if [ -e "$wiki/.git" ]; then
    warn "$(tilde "$wiki/.git") exists. Agents can write to it, and git on this Mac runs"
    warn "hooks and commands named there, so an agent could run code on your Mac"
    warn "the next time you use git in the wiki. Don't run git there."
    local q
    q="$CONF_DIR/wiki.git.untrusted-$(date +%Y%m%d-%H%M%S)"
    info "It can't be trusted, so it won't be reused. This moves it to"
    info "$(tilde "$q") (out of the agents' reach, never run by this script)"
    info "and starts a fresh repository from the pages as they are now."
    if confirm "Move it aside?" yes; then
      mkdir -p "$CONF_DIR"
      mv "$wiki/.git" "$q" && ok "Moved it aside" && changed "moved $wiki/.git to $q"
      info "Its history is still in there. Look at its hooks/ and config before using"
      info "git on it, or just delete it."
    else
      warn "Left it. Don't run plain git in the wiki."
      return 0
    fi
  fi
  if [ -d "$gd" ]; then
    ok "The wiki's git repository is $(tilde "$gd"), out of the agents' reach"
  elif [ "$HAVE_GIT" = yes ]; then
    mkdir -p "$CONF_DIR"
    git --git-dir="$gd" init -q &&
      git --git-dir="$gd" config core.bare false &&
      git --git-dir="$gd" config core.worktree "$wiki" &&
      printf '%s\n' '* -filter diff merge' >"$gd/info/attributes" &&
      ok "Made a git repository for the wiki at $(tilde "$gd")" &&
      changed "git repository $gd for $wiki"
    # A first commit of what's there now, so the first agent isn't credited
    # with every existing page.
    if [ -n "$(ls -A "$wiki")" ]; then
      git --git-dir="$gd" --work-tree="$wiki" -c core.hooksPath=/dev/null \
        -c core.fsmonitor=false add -A --ignore-errors;
        git --git-dir="$gd" --work-tree="$wiki" -c core.hooksPath=/dev/null \
          -c core.fsmonitor=false \
          -c commit.gpgsign=false -c user.name=setup-agents \
          -c user.email=setup-agents@agents.localhost \
          commit -q --no-verify -m "Wiki before agents" &&
        ok "Committed the existing pages"
    fi
    info "Every agent can write to the wiki. When a session ends, its changes are"
    info "committed, authored as the agent; 'agent-wiki log -p' shows who changed what."
    info "Don't run plain git inside the wiki folder; use agent-wiki."
  else
    warn "git isn't installed, so the wiki isn't under version control."
    info "Install it with 'xcode-select --install', then run this again."
  fi
}

# -------------------------------------------------------- containers.conf ---

step_containers_conf() {
  step "Defaults for new machines (containers.conf)"
  local vol=$AGENTS_WORKSPACE
  case $vol in "$HOME"/*) vol="\$HOME/${vol#"$HOME"/}" ;; esac
  local block
  block=$(printf 'cpus = %s\nmemory = %s\ndisk_size = %s\nvolumes = ["%s:%s"]' \
    "$MACHINE_CPUS" "$((MACHINE_MEMORY_GB * 1024))" "$MACHINE_DISK_GB" "$vol" "$vol")

  local tmp
  tmp=$(mktemp)
  if [ -f "$CONTAINERS_CONF" ] && grep -qE '^[[:space:]]*\[machine\][[:space:]]*(#.*)?$' "$CONTAINERS_CONF"; then
    # Replace these four keys in [machine]; keep everything else.
    BLOCK=$block awk '
      /^[[:space:]]*\[/ {
        insec = ($0 ~ /^[[:space:]]*\[machine\][[:space:]]*(#.*)?$/)
        print
        if (insec) print ENVIRON["BLOCK"]
        next
      }
      skiparr { if ($0 ~ /\]/) skiparr = 0; next }
      insec && /^[[:space:]]*volumes[[:space:]]*=/ { if ($0 !~ /\]/) skiparr = 1; next }
      insec && /^[[:space:]]*(cpus|memory|disk_size)[[:space:]]*=/ { next }
      { print }
    ' "$CONTAINERS_CONF" >"$tmp"
  else
    {
      [ -f "$CONTAINERS_CONF" ] && cat "$CONTAINERS_CONF" && echo
      printf '[machine]\n%s\n' "$block"
    } >"$tmp"
  fi

  if [ -f "$CONTAINERS_CONF" ] && cmp -s "$tmp" "$CONTAINERS_CONF"; then
    ok "$(tilde "$CONTAINERS_CONF") already matches"
    rm -f "$tmp"
    return
  fi
  if [ -f "$CONTAINERS_CONF" ]; then
    diff -u "$CONTAINERS_CONF" "$tmp" | tail -n +3 | indent
    backup "$CONTAINERS_CONF"
  fi
  mkdir -p "$(dirname "$CONTAINERS_CONF")"
  mv "$tmp" "$CONTAINERS_CONF" && ok "Updated $(tilde "$CONTAINERS_CONF")"
  changed "$CONTAINERS_CONF"
}

# ---------------------------------------------------------------- machine ---

create_machine() {
  info "Creating a machine with $MACHINE_CPUS cores, $MACHINE_MEMORY_GB GB memory and a"
  info "$MACHINE_DISK_GB GB disk, that can see only $(tilde "$AGENTS_WORKSPACE")."
  podman machine init --cpus "$MACHINE_CPUS" --memory "$((MACHINE_MEMORY_GB * 1024))" \
    --disk-size "$MACHINE_DISK_GB" --volume "$AGENTS_WORKSPACE:$AGENTS_WORKSPACE" ||
    die "podman machine init failed."
  podman machine start || die "podman machine start failed. See the messages above."
  changed "created Podman machine"
  machine_facts
}

# The machine shares the wrong folders. That can't be changed in place.
recreate_machine() {
  local mounts=$1
  warn "Machine $M_NAME can see these folders of the Mac:"
  printf '%s\n' "${mounts:-(none)}" | indent
  info "It should see only $(tilde "$AGENTS_WORKSPACE"). Shared folders can't be changed on a"
  info "machine, so it has to be removed and created again. Removing it permanently"
  info "deletes its images, containers, volumes and secrets."

  local vols secrets
  vols=$(podman volume ls -q)
  secrets=$(podman secret ls --format '{{.Name}}')
  if [ -n "$vols" ]; then
    info "Volumes:"
    printf '%s\n' "$vols" | indent
  fi
  if [ -n "$secrets" ]; then
    info "Secrets (they can't be backed up; you'd enter them again):"
    printf '%s\n' "$secrets" | indent
  fi

  if [ -n "$vols" ]; then
    if printf '%s\n' "$mounts" | grep -qxF "$AGENTS_WORKSPACE"; then
      local dest="$AGENTS_WORKSPACE/podman-backup"
      if confirm "Back up these volumes to $(tilde "$dest") first?" yes; then
        mkdir -p "$dest"
        local v
        for v in $vols; do
          if podman run --rm -v "$v:/v:ro" -v "$dest:/b" "$TEST_IMAGE" \
            tar czf "/b/$v.tgz" -C /v .; then
            ok "Backed up volume $v to $(tilde "$dest/$v.tgz")"
          else
            die "Backing up volume $v failed. Nothing was removed."
          fi
        done
        changed "volume backups in $dest"
      fi
    else
      warn "This machine can't see $(tilde "$AGENTS_WORKSPACE"), so this script can't back up its"
      warn "volumes. To keep them, stop here and copy them out yourself."
    fi
  fi

  confirm "Remove machine $M_NAME and create a new one?" no ||
    die "Stopped. The machine wasn't changed."
  podman machine rm -f "$M_NAME" || die "podman machine rm failed."
  changed "removed Podman machine $M_NAME"
  create_machine
}

step_machine() {
  step "Podman machine"
  machine_facts
  if [ "$M_EXISTS" = no ]; then
    create_machine
  elif [ "$M_STATE" != running ]; then
    info "Starting $M_NAME so it can be checked."
    podman machine start || die "podman machine start failed. See the messages above."
    machine_facts
  fi

  local mounts
  mounts=$(machine_mounts)
  if [ "$mounts" != "$AGENTS_WORKSPACE" ]; then
    recreate_machine "$mounts"
    mounts=$(machine_mounts)
  fi
  ok "It can see only $(tilde "$AGENTS_WORKSPACE")"

  local want_mem=$((MACHINE_MEMORY_GB * 1024)) args=()
  [ "$M_CPUS" -ne "$MACHINE_CPUS" ] && args+=(--cpus "$MACHINE_CPUS")
  [ "$M_MEM" -ne "$want_mem" ] && args+=(--memory "$want_mem")
  [ "$M_DISK" -lt "$MACHINE_DISK_GB" ] && args+=(--disk-size "$MACHINE_DISK_GB")
  [ "$M_ROOTFUL" = true ] && args+=(--rootful=false)

  if [ ${#args[@]} -eq 0 ]; then
    ok "$M_CPUS cores, $((M_MEM / 1024)) GB memory, $M_DISK GB disk, rootless"
  else
    info "Now: $M_CPUS cores, $((M_MEM / 1024)) GB memory, $M_DISK GB disk, rootful=$M_ROOTFUL."
    info "Wanted: $MACHINE_CPUS cores, $MACHINE_MEMORY_GB GB memory, $MACHINE_DISK_GB GB disk, rootless."
    info "Changing it means stopping and starting the machine. Nothing is deleted."
    local running
    running=$(podman ps --format '{{.Names}}')
    local def=yes
    if [ -n "$running" ]; then
      warn "These containers are running and will stop:"
      printf '%s\n' "$running" | indent
      def=no
    fi
    if confirm "Stop, change and restart the machine now?" "$def"; then
      if ! { podman machine stop "$M_NAME" &&
        podman machine set "${args[@]}" "$M_NAME" &&
        podman machine start "$M_NAME"; }; then
        die "Changing the machine failed. See the messages above."
      fi
      changed "machine $M_NAME: ${args[*]}"
      machine_facts
      ok "$M_CPUS cores, $((M_MEM / 1024)) GB memory, $M_DISK GB disk"
    else
      warn "Left as it is. Run this again when you can restart it."
    fi
  fi

  if [ "$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" = true ]; then
    ok "Podman is rootless"
  else
    bad "Podman isn't rootless. Check 'podman machine inspect'."
  fi
}

# ----------------------------------------------------------------- images ---

tree_hash() {
  (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | cut -c1-16)
}

step_images() {
  step "Agent images"
  local src name dest hash have
  for src in "$REPO_DIR"/agents/*/; do
    [ -f "$src/Containerfile" ] || continue
    name=$(basename "$src")
    dest="$CONF_DIR/images/$name"
    if [ -d "$dest" ] && diff -rq "$src" "$dest" >/dev/null 2>&1; then
      :
    else
      rm -rf "$dest" && mkdir -p "$dest" && cp -R "$src". "$dest/" && changed "$dest"
    fi
    hash=$(tree_hash "$dest")
    have=$(podman image inspect "localhost/$name-dev" \
      --format '{{index .Labels "setup-agents.hash"}}' 2>/dev/null) || have=missing

    if [ "$have" = "$hash" ]; then
      ok "localhost/$name-dev is built from the current definition"
    else
      if [ "$have" = missing ]; then
        info "Building localhost/$name-dev. This takes a few minutes."
      else
        info "localhost/$name-dev exists, but wasn't built from the current definition"
        info "in this repo, $(tilde "$dest")."
        confirm "Rebuild it now?" yes || {
          warn "Kept the existing image."
          continue
        }
      fi
      podman build --pull=always --label "setup-agents.agent=$name" \
        --label "setup-agents.hash=$hash" -t "localhost/$name-dev" "$dest" ||
        die "Building localhost/$name-dev failed. See the messages above."
      podman image prune -f --filter "label=setup-agents.agent=$name" >/dev/null
      changed "built localhost/$name-dev"
    fi
    local version
    if version=$(podman run --rm "localhost/$name-dev" "$name" --version 2>&1); then
      ok "$name in the image: $version"
    else
      bad "'$name --version' failed in localhost/$name-dev:"
      printf '%s\n' "$version" | indent
    fi
  done

  local dangling
  dangling=$(podman images -q -f dangling=true | wc -l | tr -d ' ')
  if [ "$dangling" -gt 0 ]; then
    info "$dangling old untagged image(s) take up space. 'podman image prune' removes them."
  fi
}

# ------------------------------------------------------------------ shell ---

step_shell() {
  step "Shell functions"
  install_file "$REPO_DIR/lib/agent.zsh" "$CONF_DIR/agent.zsh" || true

  local old
  old=$(grep -nE '^[[:space:]]*(function[[:space:]]+)?(agent|agent-update|agent-cache)[[:space:]]*\(\)' "$ZSHRC" 2>/dev/null)
  if [ -n "$old" ]; then
    warn "$(tilde "$ZSHRC") defines these itself:"
    printf '%s\n' "$old" | indent
    info "The installed versions replace them anyway, since they load last."
    # Remove only blocks of a shape we can be sure of: a header line ending
    # in '{' and the first '}' alone at the start of a later line, with no
    # other function header between. Anything else is left for you.
    local tmp
    tmp=$(mktemp)
    if awk '
      BEGIN { bad = 0 }
      /^[[:space:]]*(function[[:space:]]+)?(agent|agent-update|agent-cache)[[:space:]]*\(\)/ {
        if (skip || $0 !~ /\{[[:space:]]*$/) { bad = 1 }
        skip = 1; next
      }
      skip && /^[[:space:]]*(function[[:space:]]+)?[A-Za-z_][A-Za-z0-9_-]*[[:space:]]*\(\)/ { bad = 1 }
      skip { if ($0 ~ /^}[[:space:]]*$/) skip = 0; next }
      { print }
      END { if (skip || bad) exit 1 }
    ' "$ZSHRC" >"$tmp" && zsh -n "$tmp" 2>/dev/null; then
      if confirm "Remove them from $(tilde "$ZSHRC")?" yes; then
        backup "$ZSHRC"
        cat "$tmp" >"$ZSHRC"
        ok "Removed them"
        changed "$ZSHRC: removed old agent functions"
      fi
    else
      warn "Their layout isn't one this script can remove safely. They do no harm,"
      warn "but you can delete them by hand at the lines above."
    fi
    rm -f "$tmp"
  fi

  if grep -qF '/agents/agent.zsh' "$ZSHRC" 2>/dev/null; then
    ok "$(tilde "$ZSHRC") loads the functions"
  else
    [ -f "$ZSHRC" ] && backup "$ZSHRC"
    # shellcheck disable=SC2016
    printf '\n# Coding agents in containers (setup-agents)\n%s\n' \
      '[ -r "${XDG_CONFIG_HOME:-$HOME/.config}/agents/agent.zsh" ] && source "${XDG_CONFIG_HOME:-$HOME/.config}/agents/agent.zsh"' \
      >>"$ZSHRC"
    ok "$(tilde "$ZSHRC") now loads the functions"
    changed "$ZSHRC: source line"
  fi
  if zsh -n "$ZSHRC" 2>/dev/null; then
    ok "$(tilde "$ZSHRC") syntax is OK"
  else
    bad "zsh reports a syntax error in $(tilde "$ZSHRC"). Restore the backup above."
  fi
}

# ------------------------------------------------------------------ rules ---

# seed_wiki_page NAME: add files/wiki/NAME to the wiki if it isn't there.
# Agents own wiki pages once they exist, so an existing page is left alone.
# Committed as setup-agents through agent-wiki (hooks off, refuses while a
# repository is planted in the wiki), so no agent is credited with it.
seed_wiki_page() {
  local page=$1 wiki="$AGENTS_WORKSPACE/wiki" dest tmp
  dest="$wiki/$page"
  # Agents write here. A symlink they planted (even a dangling one, which
  # -e misses) counts as the page being there: cp would follow it and
  # write outside the wiki. The page goes in by renaming a new file into
  # place: a rename never writes through a symlink at $dest. -h stops mv
  # from moving the file into the directory a link planted meanwhile points
  # to; -n leaves anything else there (macOS replaces only a dangling link,
  # in place). If the page didn't land as a plain file, $tmp is removed.
  if [ -L "$dest" ]; then
    warn "$page in the wiki is a symlink; left alone."
    return
  fi
  if [ -e "$dest" ]; then
    ok "The wiki has $page"
    return
  fi
  tmp=$(mktemp "$wiki/.setup-agents.XXXXXX") || { bad "Couldn't add $page to the wiki"; return; }
  if cat "$REPO_DIR/files/wiki/$page" >"$tmp" && chmod 644 "$tmp" &&
    mv -h -n "$tmp" "$dest" && [ ! -e "$tmp" ] && [ -f "$dest" ] && [ ! -L "$dest" ]; then
    ok "Added $page to the wiki, for agents"
    changed "$dest"
  else
    rm -f "$tmp"
    bad "Couldn't add $page to the wiki"
    return
  fi
  [ -d "$CONF_DIR/wiki.git" ] || return 0
  AGENTS_CONFIG_DIR=$CONF_DIR zsh -fc 'source "$1"
    w=(-c user.name=setup-agents -c user.email=setup-agents@agents.localhost -c commit.gpgsign=false)
    agent-wiki "${w[@]}" add -- "$2" &&
      agent-wiki "${w[@]}" commit -q --no-verify -m "Add $2 (setup-agents)" -- "$2"' _ \
    "$CONF_DIR/agent.zsh" "$page" >/dev/null || warn "Couldn't commit it; the next agent session will."
}

step_rules() {
  step "Rules for the agents"
  local src="$REPO_DIR/files/agent-rules.md" dest="$AGENTS_WORKSPACE/shared/agent-rules.md"
  if [ ! -f "$dest" ]; then
    cp "$src" "$dest" && ok "Installed $(tilde "$dest")" && changed "$dest"
  elif cmp -s "$src" "$dest"; then
    ok "$(tilde "$dest") is up to date"
  else
    info "$(tilde "$dest") differs from the repo's version:"
    diff -u "$dest" "$src" | tail -n +3 | indent
    if confirm "Replace yours with the repo's version?" no; then
      backup "$dest"
      cp "$src" "$dest" && ok "Replaced it" && changed "$dest"
    else
      ok "Kept yours"
    fi
  fi
  info "Agents see it read-only as their personal instructions (for Claude,"
  info "~/.claude/CLAUDE.md). Edit it on the Mac; new agent sessions pick it up."

  seed_wiki_page reaching-services.md

  if podman volume exists agent-claude-home 2>/dev/null &&
    podman run --rm --userns=keep-id:uid=1000,gid=1000 -v agent-claude-home:/h:ro \
      localhost/claude-dev test -s /h/.claude/CLAUDE.md 2>/dev/null; then
    warn "agent-claude-home has its own ~/.claude/CLAUDE.md. The rules file covers it while"
    warn "agents run. Move anything you want to keep from it into $(tilde "$dest")."
  fi
}

# ------------------------------------------------------------------ token ---

step_token() {
  step "GitHub token"
  if [ "$AGENT_GH_TOKEN" != yes ]; then
    if podman secret exists agent-gh-token 2>/dev/null; then
      podman secret rm agent-gh-token >/dev/null && ok "Removed Podman's copy of the token"
      changed "removed secret agent-gh-token"
    fi
    info "Off."
    return
  fi
  if security find-generic-password -a "$USER" -s agent-gh-token >/dev/null 2>&1; then
    ok "A token is in your Keychain as agent-gh-token"
    return
  fi
  info "There's no token in your Keychain yet. Create a fine-grained token at"
  info "https://github.com/settings/personal-access-tokens/new, limited to the"
  info "repositories agents need. The next prompt stores it in the Keychain; what you"
  info "paste isn't shown, and this script never reads it."
  if confirm "Add the token now?" yes; then
    if security add-generic-password -a "$USER" -s agent-gh-token -w; then
      ok "Saved to the Keychain"
      changed "Keychain item agent-gh-token"
    else
      bad "That didn't save. Agents will start without a token."
    fi
  else
    info "Later, run: security add-generic-password -a \"\$USER\" -s agent-gh-token -w"
    info "Until then, agents start without a token."
  fi
}

# ------------------------------------------------------------------ proxy ---

step_proxy() {
  step "Proxy"
  if [ "$AGENT_PROXY" != yes ]; then
    if podman container exists agent-proxy 2>/dev/null; then
      if confirm "The proxy is off in your answers, but agent-proxy exists. Remove it?" no; then
        podman rm -f agent-proxy >/dev/null && ok "Removed agent-proxy" && changed "removed agent-proxy"
      fi
    fi
    info "Off."
    return
  fi

  local cf="$AGENTS_WORKSPACE/agents/proxy/Caddyfile" cf_changed=no
  install_file "$REPO_DIR/files/Caddyfile" "$cf" && cf_changed=yes
  if podman run --rm -v "$cf:/etc/caddy/Caddyfile:ro" "$CADDY_IMAGE" \
    caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
    ok "Caddyfile is valid"
  else
    bad "Caddy rejected $(tilde "$cf"). Skipping the proxy."
    return
  fi

  if podman network exists agents; then
    ok "Network 'agents' exists"
  else
    podman network create agents >/dev/null && ok "Created network 'agents'" && changed "network agents"
  fi

  local have
  have=$(proxy_port_now)
  if podman container exists agent-proxy && [ "$have" != "$AGENT_PROXY_PORT" ]; then
    info "agent-proxy exists but listens on ${have:-another port}, not $AGENT_PROXY_PORT."
    if confirm "Replace it?" yes; then
      podman rm -f agent-proxy >/dev/null
    else
      warn "Kept the old proxy."
      return
    fi
  fi
  if ! podman container exists agent-proxy; then
    podman run -d --name agent-proxy --restart=always --network agents \
      -p "127.0.0.1:$AGENT_PROXY_PORT:8080" \
      --label "setup-agents.proxy-port=$AGENT_PROXY_PORT" \
      -v "$cf:/etc/caddy/Caddyfile:ro" "$CADDY_IMAGE" >/dev/null ||
      {
        bad "Starting agent-proxy failed."
        return
      }
    ok "Started agent-proxy on port $AGENT_PROXY_PORT"
    changed "container agent-proxy"
  elif [ "$cf_changed" = yes ]; then
    podman restart agent-proxy >/dev/null && ok "Restarted agent-proxy to load the new Caddyfile"
  else
    podman start agent-proxy >/dev/null 2>&1
    ok "agent-proxy is running on port $AGENT_PROXY_PORT"
  fi

  # Without this, nothing starts --restart=always containers when the VM boots.
  if [ "$(podman machine ssh "$M_NAME" systemctl --user is-enabled podman-restart.service 2>/dev/null | tr -d '\r')" = enabled ]; then
    ok "The proxy starts again by itself after the machine restarts"
  elif podman machine ssh "$M_NAME" systemctl --user enable podman-restart.service >/dev/null 2>&1; then
    ok "Turned on podman-restart in the machine, so the proxy starts again by itself"
    changed "enabled podman-restart.service in $M_NAME"
  else
    warn "Couldn't turn on podman-restart. After a machine restart, run: podman start agent-proxy"
  fi
}

# ------------------------------------------------------------------ cache ---

# 0: agent-cache's user (uid 1000) can write the cache and everything at
# its top level; 3: it can't, but the store holds no images, so nothing is
# lost by recreating it (the usual case: an empty, root-owned store copied
# up from the image's /var/lib/shared, before agents mounted it nocopy);
# 4: it can't, and there are images in it.
cache_access() {
  podman run --rm --userns=keep-id:uid=1000,gid=1000 --security-opt label=disable \
    -v shared-images:/cache:nocopy "$CACHE_IMAGE" sh -c '
      ok=1
      test -w /cache || ok=0
      for f in /cache/* /cache/.[!.]*; do
        [ -e "$f" ] && { test -w "$f" || ok=0; }
      done
      [ $ok = 1 ] && exit 0
      [ -s /cache/overlay-images/images.json ] && exit 4
      exit 3'
}

# Podman on the cache, as agent-cache runs it.
cache_podman() {
  podman run --rm --userns=keep-id:uid=1000,gid=1000 --security-opt label=disable \
    --device /dev/fuse --device /dev/net/tun -v shared-images:/cache:nocopy \
    "$CACHE_IMAGE" podman --root /cache --storage-driver overlay \
    --storage-opt overlay.mount_program=/usr/bin/fuse-overlayfs "$@"
}

step_cache() {
  step "Shared image cache"
  # Older versions mounted storage.conf into the home volume, which left an
  # empty root-owned file there that breaks Podman in agents once the cache
  # is off. Only an empty file is removed; one with content is yours.
  local hv
  for hv in $(podman volume ls -q 2>/dev/null | grep -E '^agent-[a-z0-9-]+-home$'); do
    if podman run --rm --user root --userns=keep-id:uid=1000,gid=1000 \
      -v "$hv:/h" "$CACHE_IMAGE" sh -c '
        f=/h/.config/containers/storage.conf
        [ -f "$f" ] && [ ! -s "$f" ] && [ "$(stat -c %u "$f")" = 0 ] && rm -f "$f"' 2>/dev/null; then
      ok "Removed an empty storage.conf placeholder from $hv"
      changed "$hv: removed empty .config/containers/storage.conf"
    fi
  done
  if [ "$AGENT_CACHE" != yes ]; then
    if podman volume exists shared-images 2>/dev/null; then
      info "Off. The shared-images volume is still there; 'podman volume rm shared-images'"
      info "deletes it and the images in it."
    else
      info "Off."
    fi
    return
  fi
  install_file "$REPO_DIR/files/storage.conf" "$AGENTS_WORKSPACE/agents/storage.conf" || true
  if podman volume exists shared-images; then
    ok "Volume shared-images exists"
  else
    podman volume create shared-images >/dev/null &&
      ok "Created volume shared-images" && changed "volume shared-images"
  fi
  # A volume made some other way (by hand, or by an earlier setup) may
  # belong to another user, and then agent-cache can't add images.
  local st=0
  cache_access || st=$?
  case $st in
    0) ok "agent-cache can write to it" ;;
    3|4)
      [ "$st" = 4 ] || info "The volume has an empty image store agent-cache can't write to; recreating it."
      if [ "$st" = 4 ]; then
        warn "The volume holds files agent-cache can't write to, made by another user"
        warn "(an earlier setup, perhaps). Changing owners inside an image store would"
        warn "break its images; recreating the volume deletes the cached images, and"
        warn "agent-cache pull fetches them again."
        confirm "Delete and recreate the volume shared-images?" no || {
          info "Left as is. agent-cache won't be able to add images."
          info "Add images with: agent-cache pull <full image name>"
          return
        }
      fi
      if podman volume rm shared-images >/dev/null &&
        podman volume create shared-images >/dev/null && cache_access; then
        ok "Recreated volume shared-images; agent-cache can write to it"
        changed "volume shared-images: recreated"
      else
        bad "Couldn't recreate it. Containers using it must stop first (podman ps)."
      fi
      ;;
    *) bad "Couldn't check the volume shared-images" ;;
  esac
  # Agents mount the cache read-only, and their Podman needs the store's
  # folders to exist there, even with no images in it yet.
  if [ "$st" -le 4 ] && ! cache_podman images >/dev/null 2>&1; then
    bad "Couldn't set up the image store in shared-images"
  fi
  info "Add images with: agent-cache pull <full image name>"
}

# ----------------------------------------------------------------- verify ---

PASS=0 FAIL=0

# run_agent DIR NAME COMMAND...: run the installed function, not ~/.zshrc.
run_agent() {
  local dir=$1
  shift
  zsh -fc 'source "$1"; cd "$2" || exit 99; shift 2; agent "$@"' _ \
    "$CONF_DIR/agent.zsh" "$dir" "$@"
}

# check DESCRIPTION TEXT COMMAND...: pass if the output contains TEXT.
check() {
  local desc=$1 want=$2 out
  shift 2
  out=$("$@" 2>&1 </dev/null)
  if printf '%s' "$out" | grep -qF -- "$want"; then
    ok "$desc"
    PASS=$((PASS + 1))
  else
    bad "$desc (expected '$want')"
    printf '%s\n' "$out" | grep -v 'not a TTY' | tail -5 | indent
    FAIL=$((FAIL + 1))
  fi
}

# http_probe PORT URL [HOST] [AGENT_BASE]: start a web server on PORT in the
# scratch agent, fetch URL (with a Host header if given), print the HTTP
# status, stop the server.
http_probe() {
  local inner=$1 url=$2 host=${3-} base=${4-} code=''
  (
    export AGENT_BASE="$base"
    run_agent "$AGENTS_WORKSPACE/scratch" claude \
      python3 -m http.server "$inner" --bind 0.0.0.0 </dev/null >/dev/null 2>&1 &
  )
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    sleep 1
    if [ -n "$host" ]; then
      code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $host" "$url")
    else
      code=$(curl -s -o /dev/null -w '%{http_code}' "$url")
    fi
    [ "$code" = 200 ] && break
  done
  podman stop -t 2 agent-claude-scratch >/dev/null 2>&1
  echo "HTTP $code"
}

no_wiki_git() {
  local found
  found=$(zsh -fc 'source "$1"; _agent_wiki_repos "$2"' _ "$CONF_DIR/agent.zsh" \
    "$AGENTS_WORKSPACE/wiki" | LC_ALL=C tr -d '\000-\011\013-\037\177')
  if [ -z "$found" ]; then echo no wiki git; else printf 'Found (delete them):\n%s\n' "$found"; fi
}

sees_only_workspace() {
  [ "$(machine_mounts)" = "$AGENTS_WORKSPACE" ] && echo only-workspace
}

cache_pull_and_list() {
  # shellcheck disable=SC2016
  zsh -fc 'source "$1"; agent-cache pull "$2" && agent-cache images --format "{{.Repository}}:{{.Tag}}"' _ \
    "$CONF_DIR/agent.zsh" "$TEST_IMAGE"
}

step_verify() {
  step "Checks"
  load_config
  [ -n "$AGENTS_WORKSPACE" ] || die "No saved answers at $CONF. Run without --verify first."
  [ -f "$CONF_DIR/agent.zsh" ] || die "$CONF_DIR/agent.zsh is missing. Run without --verify first."
  machine_facts
  podman info >/dev/null 2>&1 || die "Can't reach Podman. Is the machine running? Try: podman machine start"
  local s="$AGENTS_WORKSPACE/scratch" gib=1073741824
  mkdir -p "$s"
  if podman container exists agent-claude-scratch; then
    die "agent-claude-scratch is running (an agent open in $(tilde "$s")). Close it and run the checks again."
  fi

  check "The machine can see only $(tilde "$AGENTS_WORKSPACE")" "only-workspace" \
    sees_only_workspace
  check "Podman is rootless" "true" podman info --format '{{.Host.Security.Rootless}}'
  check "The project folder is writable" "writable" \
    run_agent "$s" claude sh -c 'touch .t && rm .t && echo writable'
  check "/shared is read-only" "Read-only file system" \
    run_agent "$s" claude touch /shared/.t
  check "/wiki is writable" "wiki ok" \
    run_agent "$s" claude sh -c 'touch /wiki/.t && rm /wiki/.t && echo wiki ok'
  check "Containers run inside the agent" "nested works" \
    run_agent "$s" claude podman run --rm "$TEST_IMAGE" echo nested works
  check "Refuses to start in the wiki" "Start this from a project folder" \
    run_agent "$AGENTS_WORKSPACE/wiki" claude true
  check "The wiki has no git repository an agent could plant commands in" "no wiki git" \
    no_wiki_git
  if [ -n "$AGENT_GIT_NAME" ] && [ -n "$AGENT_GIT_EMAIL" ]; then
    check "Agents can commit as $AGENT_GIT_NAME" "commit ok" \
      run_agent "$s" claude sh -c 'cd "$(mktemp -d)" && git init -q && git commit -q --allow-empty -m t && test -n "$(git log -1 --format=%ae)" && echo commit ok'
  else
    warn "Skipped the commit check: no name and email for agents' commits."
  fi
  check "Claude's settings folder is writable" "claude dir ok" \
    run_agent "$s" claude sh -c 'touch ~/.claude/.t && rm ~/.claude/.t && echo claude dir ok'
  if [ -f "$AGENTS_WORKSPACE/shared/agent-rules.md" ]; then
    check "The rules are Claude's read-only instructions" "rules ok" \
      run_agent "$s" claude sh -c 'cmp -s ~/.claude/CLAUDE.md /shared/agent-rules.md && ! touch ~/.claude/CLAUDE.md 2>/dev/null && echo rules ok'
  fi

  if [ "$AGENT_LIMITS" = yes ]; then
    check "Memory is limited to $AGENT_MEMORY_GB GB" "$((AGENT_MEMORY_GB * gib))" \
      run_agent "$s" claude cat /sys/fs/cgroup/memory.max
    check "CPU is limited to $AGENT_CPUS cores" "$((AGENT_CPUS * 100000)) 100000" \
      run_agent "$s" claude cat /sys/fs/cgroup/cpu.max
  fi

  if [ "$AGENT_GH_TOKEN" = yes ]; then
    if security find-generic-password -a "$USER" -s agent-gh-token >/dev/null 2>&1; then
      # Tests only that it's set; never prints it.
      check "The GitHub token reaches the agent" "token present" \
        run_agent "$s" claude sh -c 'test -n "$GH_TOKEN" && echo token present'
    else
      warn "Skipped the token check: no token in the Keychain yet."
    fi
  fi

  if port_in_use 3900; then
    warn "Skipped the port check: something already uses port 3900 on this Mac."
  else
    check "AGENT_BASE=3900 opens agent port 3000 at localhost:3900" "HTTP 200" \
      http_probe 3000 http://127.0.0.1:3900/ "" 3900
    check "Agents started with AGENT_BASE know it" "base=3900" \
      env AGENT_BASE=3900 zsh -fc 'source "$1"; cd "$2" && agent claude sh -c "echo base=\$AGENT_BASE"' _ \
      "$CONF_DIR/agent.zsh" "$s"
  fi

  if [ "$AGENT_PROXY" = yes ]; then
    check "The proxy reaches an agent by name" "HTTP 200" \
      http_probe 8000 "http://127.0.0.1:$AGENT_PROXY_PORT/" "agent-claude-scratch--8000.localhost"
    check "Agents know their proxy address" \
      "http://agent-claude-scratch--PORT.localhost:$AGENT_PROXY_PORT" \
      run_agent "$s" claude sh -c 'echo "$AGENT_PROXY_URL"'
    check "The proxy refuses unknown addresses" "404" \
      curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$AGENT_PROXY_PORT/"
  fi

  if [ "$AGENT_CACHE" = yes ]; then
    check "Images can be added to the cache" "$TEST_IMAGE" \
      cache_pull_and_list
    # The nested-containers check above pulled the same image into the
    # project's own storage. A project's own copy of an image hides the
    # cached one, tags included, so drop it and see only the cache.
    run_agent "$s" claude sh -c 'podman images -a --no-trunc --format "{{.ReadOnly}} {{.ID}}" |
      awk "\$1==\"true\"{ro[\$2]=1} \$1==\"false\"{rw[\$2]=1} END{for(i in rw) if(i in ro) print i}" |
      xargs -r podman rmi -f' >/dev/null 2>&1
    check "Agents see cached images as read-only" "$TEST_IMAGE true" \
      run_agent "$s" claude podman images --format '{{.Repository}}:{{.Tag}} {{.ReadOnly}}' "$TEST_IMAGE"
    check "Agents can run cached images without pulling" "cache works" \
      run_agent "$s" claude podman run --rm --pull=never "$TEST_IMAGE" echo cache works
  fi

  printf '\n'
  if [ "$FAIL" -eq 0 ]; then
    ok "All $PASS checks passed"
  else
    bad "$FAIL of $((PASS + FAIL)) checks failed"
  fi
}

# ----------------------------------------------------------------- finish ---

finish() {
  step "Done"
  if [ -n "$CHANGES" ]; then
    info "Changed:"
    printf '%s' "$CHANGES"
  else
    info "Nothing needed changing."
  fi

  printf '\n'
  info "${B}Left for you${N}"
  info "- Open a new terminal (or run: source $(tilde "$ZSHRC")) to get the functions."
  if ! podman run --rm --userns=keep-id:uid=1000,gid=1000 -v agent-claude-home:/h:ro \
    localhost/claude-dev test -e /h/.claude/.credentials.json 2>/dev/null; then
    info "- Sign in to Claude: the first 'agent claude claude' asks you to."
  fi
  if [ "$AGENT_GH_TOKEN" = yes ] &&
    ! security find-generic-password -a "$USER" -s agent-gh-token >/dev/null 2>&1; then
    info "- Add the GitHub token: security add-generic-password -a \"\$USER\" -s agent-gh-token -w"
  fi
  info "- Update Claude Code later with: agent-update claude"
  info "- Use agent-wiki, not git, for the wiki: 'agent-wiki log -p' shows each agent's changes"

  printf '\n'
  info "${B}What agents can still reach${N}: the internet, your local network, and every"
  info "service listening on this Mac's localhost. Nothing here restricts that, so keep"
  info "Claude's permission prompts on."

  printf '\n'
  info "Start Claude on a project:"
  info "  cd $(tilde "$AGENTS_WORKSPACE")/<project>"
  info "  agent claude claude --add-dir /shared /wiki"
  [ "$FAIL" -eq 0 ] || exit 1
}

usage() {
  sed -n '3,12p' "$0" | sed 's/^# \{0,1\}//'
}

main() {
  case "${1-}" in
    -h | --help) usage; exit 0 ;;
    --verify)
      preflight
      step_verify
      [ "$FAIL" -eq 0 ] || exit 1
      exit 0
      ;;
    '') ;;
    *) usage; exit 2 ;;
  esac
  preflight
  load_config
  ask_all
  save_config
  step_folders
  step_containers_conf
  step_machine
  step_images
  step_shell
  step_rules
  step_token
  step_proxy
  step_cache
  step_verify
  finish
}

[ "${BASH_SOURCE[0]}" = "$0" ] && main "$@"
