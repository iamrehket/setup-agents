# setup-agents

A guided setup for running coding agents (Claude Code for now) on a Mac,
each in its own rootless Podman container, with its own Podman inside it.

```bash
git clone https://github.com/iamrehket/setup-agents
cd setup-agents
./setup-agents.sh
```

It asks a few questions in plain units (cores, GB), shows a summary, then
checks each piece and changes only what doesn't match your answers. It asks
before anything that stops or deletes. Your answers are saved and offered as
the defaults next time, so running it again with the same answers changes
nothing. Run it again with different answers to change the setup.

`./setup-agents.sh --verify` runs only the checks.

## What you get

| On the Mac | In the agent's container | Access |
|---|---|---|
| The project folder you start it from | `/work/<project>` | read and write |
| `<projects>/shared` | `/shared` | read only |
| `<projects>/wiki` | `/wiki` | read and write |
| `<projects>/shared/agent-rules.md` | `~/.claude/CLAUDE.md` | read only |

```bash
cd ~/workspace/my-project
agent claude claude --add-dir /shared /wiki
```

- `agent <name> <command...>` runs in image `localhost/<name>-dev`, container
  `agent-<name>-<project>`, with volumes `agent-<name>-home` (sign-in and
  settings, shared by all projects) and `agent-<name>-<project>-storage`
  (that project's nested images and containers).
- `agent-update <name>` rebuilds the image with the latest packages.
- `agent-wiki <git args>` is git for the wiki, whose repository is kept in
  `~/.config/agents/wiki.git`. Never run plain git inside the wiki folder.
  When a session ends, `agent` commits the wiki's changes authored as the
  agent's container, so `agent-wiki log -p` shows which agent and project
  changed what. It records changes since the last commit: overlapping
  sessions are credited to whichever ends first. Agents edit the wiki but
  can't run git on it.
- `AGENT_BASE=3100 agent ...` makes ports 3000–3009 in the agent reachable
  at `localhost:3100–3109` on the Mac. Without it no ports are opened.
- Optional: limits per agent, a GitHub token from the Keychain, a proxy at
  `http://agent-<name>-<project>--<port>.localhost:8080`, and a shared
  read-only image cache (`agent-cache pull <image>`).

The project is the nearest folder, from where you start up, that has a
`.git`, so the agent gets the whole repository and can commit; outside a
repository it's the folder you start in. The agent starts in the folder you
started from. Project names are lowercased, with anything other than
`a-z 0-9 -` turned into `-`, so they work as container names and proxy
hostnames.

**Commits.** Agents commit as you: your name and email come from the Mac's
git config at each start. Commits are unsigned, because your signing key
stays on the Mac. Pushing needs the GitHub token option. In a git worktree,
the main repository's `.git` is mounted too, at its Mac path, so git works;
that happens only if the main repository's record of the worktree points
back to the folder you're in. The worktree's own `.git` file is
agent-writable and could otherwise point another project's repository into
the container.

## What it changes

| Where | What |
|---|---|
| `~/.config/agents/` | your answers (`config`), the shell functions (`agent.zsh`), image definitions (`images/`), the wiki's git repository (`wiki.git`) |
| `~/.zshrc` | one line that loads `agent.zsh`; offers to remove older `agent` functions (backed up first) |
| `~/.config/containers/containers.conf` | `cpus`, `memory`, `disk_size`, `volumes` under `[machine]`; nothing else (backed up first) |
| The Podman machine | creates it, or resizes it with a stop and start (asks first); recreates it only if it shares the wrong folders (asks, offers to back up volumes) |
| `<projects>/` | `shared/`, `wiki/`, `scratch/` (used by the checks), `agents/` (proxy and cache config) |
| Keychain | `agent-gh-token`, only if you choose the token and enter it at the prompt |

The functions and image definitions live outside the projects folder on
purpose. The VM, and so any agent that escaped its container, can see the
projects folder; it can't see code your Mac shell runs. For the same reason
`agent` refuses to start in `shared/`, `wiki/` or `agents/`, checking the
real path (symlinks resolved, letter case ignored, as APFS ignores it).

## Things to know

- **Memory tops out at 60 GB** when the VM type is libkrun (the script
  checks). krunkit refuses more, and Podman reports only
  `krunkit exited unexpectedly with exit code 1`.
- **Shared folders are fixed when the machine is created.** The machine sees
  only your projects folder. Changing that means recreating the machine,
  which deletes its images, volumes and secrets.
- **The token** is copied from the Keychain into a Podman secret each time
  an agent starts, so it's `$GH_TOKEN` in the agent but masked in
  `podman inspect`. The agent itself can still read it; use a fine-grained
  token limited to the repositories agents need.
- **Agents share a home volume** across projects, by choice: one Claude
  sign-in for everything. The cost is that a session in one project can
  change settings or hooks that later sessions in other projects use. The
  rules file is mounted read-only, but the rest of `~/.claude` isn't.
- **Git runs what a repo's `.git` tells it to.** Hooks, and commands named
  in `.git/config` such as `core.fsmonitor`, run on the Mac when you use git
  there. Agents can write to every folder they have read-write, so the wiki
  keeps its repository outside (see `agent-wiki`). `agent-wiki` and the
  session-end commit also skip all git hooks and fsmonitor, and the
  repository's `info/attributes` turns off filter, diff and merge drivers a
  planted `.gitattributes` could pick from your global config. A `.git`
  already in the wiki isn't reused: setup moves it aside to
  `~/.config/agents/wiki.git.untrusted-*` and starts a fresh repository.
  `agent` warns, and `--verify` fails, if a `.git` turns up anywhere in the
  wiki. Project folders are
  different, by choice: agents commit, so they get the project's `.git`
  read-write (for a worktree, the main repository's `.git`, shared by all its
  worktrees). Running git, a build or the code itself on the Mac in a
  project an agent has worked on runs whatever it left there, hooks
  included. Review agent changes before running them outside a container.
- **What agents can reach:** the internet, your local network, and every
  service on the Mac's localhost. Keep Claude's permission prompts on.
- Don't run Claude Code's native installer inside the image: it installs
  into the shared home volume and deletes versions other sessions may use.

## Not yet tested end to end

These parts haven't been run through on a real Mac yet: the shared image
cache, the proxy end to end (its Host matching is tested), the proxy coming
back by itself after a machine restart, recreating
a machine that shares the wrong folders, and the Keychain prompt for adding
the token.

## Testing changes

`AGENTS_CONFIG_DIR` points the script and the functions at another settings
folder, so you can try a change without touching `~/.config/agents`. Don't
override `XDG_CONFIG_HOME` for this: Podman keeps its machine connections
there too, and stops finding the machine.

```bash
shellcheck setup-agents.sh && zsh -n lib/agent.zsh
mkdir -p /tmp/agents-test && cp lib/agent.zsh ~/.config/agents/config /tmp/agents-test/
AGENTS_CONFIG_DIR=/tmp/agents-test ./setup-agents.sh --verify
```
