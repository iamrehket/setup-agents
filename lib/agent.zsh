# Functions for running coding agents in their own Podman containers.
#
# Installed by setup-agents.sh to ~/.config/agents/agent.zsh and sourced from
# ~/.zshrc. This copy is replaced whenever setup-agents.sh runs, so change the
# repo instead. Settings come from ~/.config/agents/config, read on every call.
#
#   agent <name> <command...>   run <command> in agent <name>'s container
#   agent-update <name>         rebuild localhost/<name>-dev with the latest packages
#   agent-cache <podman args>   manage the shared read-only image cache

typeset -g _AGENT_HOME="${AGENTS_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/agents}"

_agent_load_config() {
  if [[ ! -r $_AGENT_HOME/config ]]; then
    print -u2 "No settings at $_AGENT_HOME/config. Run setup-agents.sh first."
    return 1
  fi
  source "$_AGENT_HOME/config"
}

# Which folder is "the project"? Called with the projects folder as $1, when
# $PWD is already known to be inside it (and not in shared/, wiki/ or agents/).
# Print the absolute path to mount at /work/<project>. It must be $PWD or one
# of its parents, below the projects folder. The agent starts in $PWD.
#
# The choice decides what the agent can see and which container and storage
# volume it gets: two folders that map to the same project share them, and
# can't have an agent open at the same time.
_agent_project_dir() {
  local code=$1
  # TODO: choose how a subfolder maps to its project. For now every folder is
  # its own project, as in the original function: starting in
  # ~/workspace/test-api/src mounts only src, without the repo's .git.
  print -r -- "$PWD"
}

agent() {
  emulate -L zsh
  if (( $# < 2 )); then
    print -u2 "Usage: agent <name> <command...>"
    print -u2 "  e.g. agent claude claude --add-dir /shared /wiki"
    return 2
  fi
  _agent_load_config || return 1

  local name=$1; shift
  local code=$AGENTS_WORKSPACE dir proj rel
  case "$PWD/" in
    "$code/shared/"*|"$code/wiki/"*|"$code/agents/"*)
      print -u2 "Start this from a project folder in $code, not shared, wiki or agents."
      return 1 ;;
    "$code/"?*) ;;
    *) print -u2 "Start this from a project folder in $code."; return 1 ;;
  esac

  dir=$(_agent_project_dir "$code") || return 1
  dir=${dir%/}
  case "$PWD/" in
    "$dir/"*) ;;
    *) print -u2 "Project folder $dir doesn't contain $PWD."; return 1 ;;
  esac
  case "$dir/" in
    "$code/"?*) ;;
    *) print -u2 "Project folder $dir isn't inside $code."; return 1 ;;
  esac
  rel=${PWD#"$dir"}
  # Lowercase, and only a-z 0-9 -: valid in container names and in the
  # proxy's hostnames (agent-<name>-<project>--<port>.localhost).
  proj=${dir#"$code"/}
  proj=${${proj:l}//[^a-z0-9-]/-}

  local -a run=(podman run --rm -i --name "agent-$name-$proj")
  [[ -t 0 && -t 1 ]] && run+=(-t)
  run+=(
    --userns=keep-id:uid=1000,gid=1000
    --security-opt label=disable
    --device /dev/fuse --device /dev/net/tun
    -v "$dir:/work/$proj" -w "/work/$proj$rel"
    -v "$code/shared:/shared:ro"
    -v "$code/wiki:/wiki"
    -v "agent-$name-home:/home/podman"
    -v "agent-$name-$proj-storage:/home/podman/.local/share/containers"
  )

  # Shared rules, read-only so an agent can't rewrite its own instructions.
  local rules=$code/shared/agent-rules.md
  if [[ -f $rules ]]; then
    case $name in
      claude) run+=(-v "$rules:/home/podman/.claude/CLAUDE.md:ro") ;;
    esac
  fi

  if [[ $AGENT_LIMITS == yes ]]; then
    run+=(--memory "${AGENT_MEMORY_GB}g" --cpus "$AGENT_CPUS")
  fi
  if [[ $AGENT_GH_TOKEN == yes ]] && _agent_token_secret; then
    run+=(--secret agent-gh-token,type=env,target=GH_TOKEN)
  fi
  if [[ -n ${AGENT_BASE-} ]]; then
    run+=(-p "127.0.0.1:$AGENT_BASE-$((AGENT_BASE + 9)):3000-3009")
  fi
  if [[ $AGENT_PROXY == yes ]]; then
    run+=(--network agents)
  fi
  if [[ $AGENT_CACHE == yes ]]; then
    run+=(
      -v shared-images:/var/lib/shared:ro
      -v "$code/agents/storage.conf:/home/podman/.config/containers/storage.conf:ro"
    )
  fi

  "${run[@]}" "localhost/$name-dev" "$@"
}

# Copy the token from the Keychain into a Podman secret, so it reaches the
# agent as $GH_TOKEN without showing in `podman inspect`. The Keychain stays
# the source of truth: no entry there means no secret here either.
_agent_token_secret() {
  local token
  if token=$(security find-generic-password -a "$USER" -s agent-gh-token -w 2>/dev/null) &&
     [[ -n $token ]]; then
    print -rn -- "$token" | podman secret create --replace agent-gh-token - >/dev/null && return 0
  fi
  podman secret rm agent-gh-token >/dev/null 2>&1
  return 1
}

agent-update() {
  emulate -L zsh
  if (( $# != 1 )); then
    print -u2 "Usage: agent-update <name>"
    return 2
  fi
  local name=$1 ctx=$_AGENT_HOME/images/$1
  if [[ ! -f $ctx/Containerfile ]]; then
    print -u2 "No image definition for $name in $ctx. Run setup-agents.sh."
    return 1
  fi
  local hash
  hash=$(podman image inspect "localhost/$name-dev" \
    --format '{{index .Labels "setup-agents.hash"}}' 2>/dev/null)
  podman build --pull=always --no-cache \
    --label "setup-agents.agent=$name" --label "setup-agents.hash=$hash" \
    -t "localhost/$name-dev" "$ctx" &&
    podman image prune -f --filter "label=setup-agents.agent=$name" >/dev/null &&
    podman run --rm "localhost/$name-dev" "$name" --version
}

agent-cache() {
  emulate -L zsh
  _agent_load_config || return 1
  if [[ $AGENT_CACHE != yes ]]; then
    print -u2 "The shared image cache is off. Run setup-agents.sh to turn it on."
    return 1
  fi
  if (( $# == 0 )); then
    print -u2 "Usage: agent-cache <podman arguments>   e.g. agent-cache pull docker.io/library/alpine:3"
    return 2
  fi
  podman run --rm -i \
    --userns=keep-id:uid=1000,gid=1000 \
    --security-opt label=disable \
    --device /dev/fuse --device /dev/net/tun \
    -v shared-images:/cache \
    localhost/claude-dev podman --root /cache --storage-driver overlay \
    --storage-opt overlay.mount_program=/usr/bin/fuse-overlayfs "$@"
}
