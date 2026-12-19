# Functions for running coding agents in their own Podman containers.
#
# Installed by setup-agents.sh to ~/.config/agents/agent.zsh and sourced from
# ~/.zshrc. This copy is replaced whenever setup-agents.sh runs, so change the
# repo instead. Settings come from ~/.config/agents/config, read on every call.
#
#   agent <name> <command...>   run <command> in agent <name>'s container
#   agent-update <name>         rebuild localhost/<name>-dev with the latest packages
#   agent-wiki <git args>       git for the wiki (never run plain git in it)
#   agent-cache <podman args>   manage the shared read-only image cache

typeset -g _AGENT_HOME="${AGENTS_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/agents}"

_agent_load_config() {
  if [[ ! -r $_AGENT_HOME/config ]]; then
    print -u2 "No settings at $_AGENT_HOME/config. Run setup-agents.sh first."
    return 1
  fi
  source "$_AGENT_HOME/config"
}

# Which folder is "the project"? Called with the projects folder as $1 and
# the current folder as $2, both with symlinks resolved, when $2 is already
# known to be a project folder (not shared/, wiki/ or agents/). Print the
# absolute path to mount at /work/<project>: $2 or one of its parents, below
# the projects folder. The agent starts in $2.
#
# The choice decides what the agent can see and which container and storage
# volume it gets: two folders that map to the same project share them, and
# can't have an agent open at the same time.
_agent_project_dir() {
  local code=$1 here=$2
  # TODO: choose how a subfolder maps to its project. For now every folder is
  # its own project, as in the original function: starting in
  # ~/workspace/test-api/src mounts only src, without the repo's .git.
  print -r -- "$here"
}

# _agent_under PATH BASE: PATH is BASE or inside it. Compared in lowercase,
# because APFS ignores case: ~/workspace/SHARED is the shared folder too.
_agent_under() { [[ ${(L)1}/ == "${(L)2}"/* ]] }

agent() {
  emulate -L zsh
  if (( $# < 2 )); then
    print -u2 "Usage: agent <name> <command...>"
    print -u2 "  e.g. agent claude claude --add-dir /shared /wiki"
    return 2
  fi
  _agent_load_config || return 1

  local name=$1; shift
  # Real paths, so a symlink can't lead past the checks below.
  local code=${AGENTS_WORKSPACE:A} here=${PWD:A} dir proj rel p
  if ! _agent_under "$here" "$code" || [[ ${(L)here} == ${(L)code} ]]; then
    print -u2 "Start this from a project folder in $code."
    return 1
  fi
  for p in shared wiki agents; do
    if _agent_under "$here" "$code/$p"; then
      print -u2 "Start this from a project folder in $code, not shared, wiki or agents."
      return 1
    fi
  done

  dir=$(_agent_project_dir "$code" "$here") || return 1
  dir=${${dir%/}:A}
  if ! _agent_under "$here" "$dir"; then
    print -u2 "Project folder $dir doesn't contain $here."
    return 1
  fi
  if ! _agent_under "$dir" "$code" || [[ ${(L)dir} == ${(L)code} ]]; then
    print -u2 "Project folder $dir isn't inside $code."
    return 1
  fi
  rel=${here:${#dir}}
  # Lowercase, and only a-z 0-9 -: valid in container names and in the
  # proxy's hostnames (agent-<name>-<project>--<port>.localhost).
  proj=${dir:$(( ${#code} + 1 ))}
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

  local rc
  "${run[@]}" "localhost/$name-dev" "$@"
  rc=$?
  _agent_wiki_commit "agent-$name-$proj"
  return rc
}

# When a session ends, commit whatever changed in the wiki, authored as the
# agent's container, so 'agent-wiki log' shows which agent and project
# changed what. It's "changes since the last commit": if two sessions
# overlap, the first to end is credited with both, and edits you made on the
# Mac go to the next agent that ends. Not signed (they aren't your commits),
# and your global git hooks don't run on what agents wrote.
_agent_wiki_commit() {
  local label=$1 gd=$_AGENT_HOME/wiki.git wt=${AGENTS_WORKSPACE:A}/wiki
  [[ -d $gd ]] && (( $+commands[git] )) || return 0
  if [[ -e $wt/.git ]]; then
    print -u2 "agent: the wiki now contains a .git, which an agent can use to run commands"
    print -u2 "       on this Mac through plain git. Delete $wt/.git; use agent-wiki."
  fi
  local -a g=(git --git-dir="$gd" --work-tree="$wt"
    -c core.hooksPath=/dev/null -c commit.gpgsign=false
    -c user.name="$label" -c user.email="$label@agents.localhost")
  # --ignore-errors: one unaddable path (say, a nested git repo) mustn't stop
  # the rest from being recorded.
  local skipped
  skipped=$("${g[@]}" add -A --ignore-errors 2>&1 >/dev/null |
    sed -n "s/^error: unable to index file '\(.*\)'\$/\1/p")
  "${g[@]}" diff --cached --quiet && return 0
  local msg="Wiki changes after $label"
  [[ -n $skipped ]] && msg+=$'\n\nNot recorded (git could not add them):\n'$skipped
  "${g[@]}" commit -q --no-verify -m "$msg" >/dev/null 2>&1 ||
    print -u2 "agent: couldn't commit wiki changes; 'agent-wiki status' shows them."
  [[ -n $skipped ]] && print -u2 "agent: wiki changes recorded, except: ${(j:, :)${(f)skipped}}"
  return 0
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

# git for the wiki. Agents can write to the wiki, so it has no .git of its
# own: git on the Mac runs hooks and commands named in a repo's .git, and an
# agent could plant them there. The repository lives here, out of their reach.
# Don't run plain git inside the wiki folder.
agent-wiki() {
  emulate -L zsh
  _agent_load_config || return 1
  git --git-dir="$_AGENT_HOME/wiki.git" --work-tree="${AGENTS_WORKSPACE:A}/wiki" "$@"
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
