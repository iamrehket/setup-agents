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

# Which folder is "the project"? $1 is the projects folder and $2 the current
# folder, both with symlinks resolved, $2 already checked to be a project
# folder. Prints the folder to mount at /work/<project>: the nearest one, from
# $2 up, that has a .git (so the agent can commit), else $2 itself.
#
# This walks the folders instead of asking git: `git rev-parse` would read
# .git/config, which agents can write, and core.worktree there could point
# the next session at a wider folder.
_agent_project_dir() {
  local code=$1 here=$2 d=$2
  while _agent_under "$d" "$code" && [[ ${(L)d} != ${(L)code} ]]; do
    if [[ -e $d/.git ]]; then
      print -r -- "$d"
      return
    fi
    d=${d:h}
  done
  print -r -- "$here"
}

# A git worktree's .git is a file naming a folder inside the main
# repository's .git, outside this project. For git to work in the agent,
# that repository's .git is mounted at the same path as on the Mac. Prints
# it, or nothing if it isn't a worktree or the link can't be trusted.
#
# The .git file is agent-writable, so it alone proves nothing: an agent
# could point it at another project's repository. The proof is the main
# repository's own record of the worktree (worktrees/<id>/gitdir), which
# must point back to this folder. That record must sit outside this project
# (an agent can forge a whole chain inside its own folder, with commondir
# pointing at a parent like ~/workspace/forks), and the repository it names
# must be a .git folder, not a folder of projects.
_agent_worktree_common() {
  local dir=$1 code=$2 line gd back common p
  [[ -f $dir/.git ]] || return 0
  IFS= read -r line <"$dir/.git" || return 0
  [[ $line == 'gitdir: '* ]] || return 0
  gd=${line#gitdir: }
  [[ $gd == /* ]] || gd=$dir/$gd
  gd=${gd:A}
  if [[ ! -f $gd/gitdir || ! -f $gd/commondir ]]; then
    print -ru2 -- "agent: $dir/.git points to $gd, which isn't a worktree record; git won't work in the agent."
    return 0
  fi
  IFS= read -r back <"$gd/gitdir"
  [[ $back == /* ]] || back=$gd/$back
  if [[ ${(L)${back:A}} != ${(L)dir}/.git ]]; then
    print -ru2 -- "agent: $dir/.git names a worktree that belongs to another folder; git won't work in the agent."
    return 0
  fi
  if _agent_under "$gd" "$dir"; then
    print -ru2 -- "agent: $dir/.git points to a worktree record inside the project itself; git won't work in the agent."
    return 0
  fi
  IFS= read -r common <"$gd/commondir"
  [[ $common == /* ]] || common=$gd/$common
  common=${common:A}
  if [[ ${(L)common:t} != .git ]]; then
    print -ru2 -- "agent: this worktree's repository, $common, isn't a .git folder; git won't work in the agent."
    return 0
  fi
  if ! _agent_under "$gd" "$common" || ! _agent_under "$common" "$code" ||
     [[ ${(L)common} == ${(L)code} ]]; then
    print -ru2 -- "agent: this worktree's repository, $common, is outside $code; git won't work in the agent."
    return 0
  fi
  for p in shared wiki agents; do
    _agent_under "$common" "$code/$p" && return 0
  done
  print -r -- "$common"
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

  # Commits: the worktree's repository if this is one, and the name and
  # email you gave setup. Commits are unsigned: your signing key stays on
  # the Mac. (No git runs on the Mac here: on a Mac without the developer
  # tools, /usr/bin/git would pop an install dialog at every start.)
  local common
  common=$(_agent_worktree_common "$dir" "$code")
  [[ -n $common ]] && run+=(-v "$common:$common")
  if [[ -n ${AGENT_GIT_NAME-} ]]; then
    run+=(-e "GIT_AUTHOR_NAME=$AGENT_GIT_NAME" -e "GIT_COMMITTER_NAME=$AGENT_GIT_NAME")
  fi
  if [[ -n ${AGENT_GIT_EMAIL-} ]]; then
    run+=(-e "GIT_AUTHOR_EMAIL=$AGENT_GIT_EMAIL" -e "GIT_COMMITTER_EMAIL=$AGENT_GIT_EMAIL")
  fi

  if [[ $AGENT_LIMITS == yes ]]; then
    run+=(--memory "${AGENT_MEMORY_GB}g" --cpus "$AGENT_CPUS")
  fi
  if [[ $AGENT_GH_TOKEN == yes ]] && _agent_token_secret; then
    run+=(--secret agent-gh-token,type=env,target=GH_TOKEN)
  fi
  # How the user reaches what the agent runs; the rules tell agents to
  # answer from these.
  if [[ -n ${AGENT_BASE-} ]]; then
    run+=(-p "127.0.0.1:$AGENT_BASE-$((AGENT_BASE + 9)):3000-3009" -e "AGENT_BASE=$AGENT_BASE")
  fi
  if [[ $AGENT_PROXY == yes ]]; then
    run+=(--network agents
      -e "AGENT_PROXY_URL=http://agent-$name-$proj--PORT.localhost:$AGENT_PROXY_PORT")
  fi
  if [[ $AGENT_CACHE == yes ]]; then
    run+=(
      -v shared-images:/var/lib/shared:ro,nocopy
      # Outside the home volume: a file mounted into a volume leaves an
      # empty root-owned placeholder there, which would break Podman in
      # every later session once the cache is turned off.
      -v "$code/agents/storage.conf:/etc/containers/agent-storage.conf:ro"
      -e CONTAINERS_STORAGE_CONF=/etc/containers/agent-storage.conf
    )
  fi

  local rc
  "${run[@]}" "localhost/$name-dev" "$@"
  rc=$?
  _agent_wiki_commit "agent-$name-$proj"
  return rc
}

# Is a working git installed? /usr/bin/git without the developer tools is a
# stub that opens an install dialog instead of running.
_agent_have_git() {
  (( $+commands[git] )) || return 1
  [[ ${commands[git]} != /usr/bin/git ]] || xcode-select -p >/dev/null 2>&1
}

# When a session ends, commit whatever changed in the wiki, authored as the
# agent's container, so 'agent-wiki log' shows which agent and project
# changed what. It's "changes since the last commit": if two sessions
# overlap, the first to end is credited with both, and edits you made on the
# Mac go to the next agent that ends. Not signed (they aren't your commits),
# and your global git hooks don't run on what agents wrote.
_agent_wiki_commit() {
  local label=$1 wt=${AGENTS_WORKSPACE:A}/wiki
  [[ -d $_AGENT_HOME/wiki.git ]] && _agent_have_git || return 0

  # A repository inside the wiki would be recorded as a submodule, and git
  # can run its config. Record nothing until it's gone.
  _agent_wiki_clean "$wt" || return 0

  local -a g=(-c commit.gpgsign=false
    -c user.name="$label" -c user.email="$label@agents.localhost")
  # --ignore-errors: one unaddable path mustn't stop the rest being recorded.
  local -a skipped
  skipped=("${(@f)$(_agent_wiki_git "${g[@]}" add -A --ignore-errors 2>&1 >/dev/null |
    sed -n "s/^error: unable to index file '\(.*\)'\$/\1/p")}")
  skipped=(${skipped:#})
  skipped=("${(@)skipped//[[:cntrl:]]/?}")

  # The scan above can race other sessions still writing to the wiki, so
  # check what was actually staged: a repository shows up as a gitlink
  # (mode 160000). Unstage those and record nothing this time.
  local -a staged links
  local e
  staged=("${(@0)$(_agent_wiki_git ls-files -s -z 2>/dev/null)}")
  for e in "${staged[@]}"; do
    [[ $e == 160000\ * ]] && links+=("${e#*$'\t'}")
  done
  if (( $#links )); then
    _agent_wiki_git rm -q --cached -- "${links[@]}" >/dev/null 2>&1
    print -ru2 -- "agent: a git repository appeared in the wiki; nothing was recorded. Delete:"
    _agent_print_paths "${links[@]}"
    return 0
  fi
  _agent_wiki_git diff --cached --quiet && return 0
  local msg="Wiki changes after $label"
  (( $#skipped )) && msg+=$'\n\nNot recorded (git could not add them):\n'${(F)skipped}
  _agent_wiki_git "${g[@]}" commit -q --no-verify -m "$msg" >/dev/null 2>&1 ||
    print -ru2 -- "agent: couldn't commit wiki changes; 'agent-wiki status' shows them."
  if (( $#skipped )); then
    print -ru2 -- "agent: wiki changes recorded, except:"
    _agent_print_paths "${skipped[@]}"
  fi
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
# agent could plant them there. The repository lives in ~/.config/agents,
# out of their reach. Don't run plain git anywhere inside the wiki folder.
#
# Even so, the files are agent-written, so this git ignores all hooks (yours
# too: a global pre-commit hook would read config from the wiki) and
# fsmonitor, and the repo's info/attributes turns off filter, diff and merge
# drivers that a planted .gitattributes could otherwise pick from your
# global config (git-lfs, textconv and the like).
_agent_wiki_git() {
  local gd=$_AGENT_HOME/wiki.git
  if [[ ! -f $gd/info/attributes ]] || ! grep -qx '\* -filter diff merge' "$gd/info/attributes"; then
    mkdir -p "$gd/info" && print -r -- '* -filter diff merge' >>"$gd/info/attributes"
  fi
  git --git-dir="$gd" --work-tree="${AGENTS_WORKSPACE:A}/wiki" \
    -c core.hooksPath=/dev/null -c core.fsmonitor=false \
    -c submodule.recurse=false -c diff.ignoreSubmodules=all \
    -c status.submoduleSummary=false "$@"
}

# Print git repositories inside the wiki, one per line, control characters
# replaced: any .git (folder, file or link) and any bare repository (HEAD
# next to objects/ and refs/). Case-insensitive, because APFS is: to git on
# the Mac, .GIT is .git. Git run in or over one can use its agent-written
# config. NUL-separated, so a newline in a name can't hide one.
_agent_wiki_repos() {
  local wt=$1 f
  local -a hits
  hits=("${(@0)$(find "$wt" \( -iname .git -o \( -iname HEAD ! -type d \) \) -print0 2>/dev/null)}")
  for f in "${hits[@]}"; do
    [[ -n $f ]] || continue
    if [[ ${(L)f:t} == .git ]]; then
      print -r -- "${f//[[:cntrl:]]/?}"
    elif [[ ${(L)f:h:t} != .git && -d ${f:h}/objects && -d ${f:h}/refs ]]; then
      print -r -- "${${f:h}//[[:cntrl:]]/?}"
    fi
  done
}

# Refuse wiki git while the wiki holds a repository of its own. Prints why.
_agent_wiki_clean() {
  local -a found
  found=("${(@f)$(_agent_wiki_repos "$1")}")
  found=(${found:#})
  (( $#found )) || return 0
  print -ru2 -- "agent: the wiki contains git repositories, which can run commands on this Mac"
  print -ru2 -- "       through git. Wiki changes aren't recorded until you delete them:"
  _agent_print_paths "${found[@]}"
  return 1
}

agent-wiki() {
  emulate -L zsh
  _agent_load_config || return 1
  _agent_have_git || { print -u2 "agent-wiki: git isn't installed (xcode-select --install)."; return 1; }
  _agent_wiki_clean "${AGENTS_WORKSPACE:A}/wiki" || return 1
  _agent_wiki_git "$@"
}

# Print agent-chosen paths safely: control characters (terminal escapes)
# become '?', and each path goes on its own indented line.
_agent_print_paths() {
  local p
  for p in "$@"; do print -ru2 -- "       ${p//[[:cntrl:]]/?}"; done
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
    -v shared-images:/cache:nocopy \
    localhost/claude-dev podman --root /cache --storage-driver overlay \
    --storage-opt overlay.mount_program=/usr/bin/fuse-overlayfs "$@"
}
