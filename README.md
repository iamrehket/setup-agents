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

## What this protects, and what it doesn't

This keeps an agent's mistakes and most of its mischief inside a container.
It is not a hardened sandbox, and it doesn't make it safe to run what an
agent wrote.

**An agent can't, from its container:**
- read your home folder, SSH keys, cloud credentials or Keychain;
- see projects other than the one it was started in (the projects folder
  as a whole isn't mounted; an agent in a git worktree also gets the main
  repository's `.git`);
- write to `/shared`, its rules file, or the shell functions you run;
- reach the Podman on your Mac: containers it starts run inside its own.

**It can:**
- **Reach the network:** the internet, your local network, and every service
  listening on the Mac's localhost. Keep Claude's permission prompts on.
- **Run code on your Mac through what it leaves behind.** Anything you run
  on the Mac in a folder an agent wrote to runs the agent's version: the
  code, builds, test runners, and plain `git` itself. Agents commit, so
  they have the project's `.git` read-write (for a worktree, the main
  repository's `.git`, shared by all its worktrees), and git runs hooks and
  commands named there. Making `.git/config` and `.git/hooks` read-only
  doesn't help: git also follows redirects inside `.git`, such as a
  `commondir` file, to config an agent writes elsewhere (tested). **Treat a
  project an agent has worked on as untrusted on your Mac**, git included,
  until you've reviewed the changes, or do that work in a container.
- **Affect its own sessions in other projects.** One agent's projects share
  a home volume, by choice (one Claude sign-in): settings, hooks, skills
  and conversation history in `~/.claude` are shared and writable, so one
  project's session can read another's history or change what later
  sessions do. The rules file is the exception: it's mounted read-only.
- **Read the GitHub token**, if you give it one: it's `$GH_TOKEN` in the
  agent (masked in `podman inspect`). Use a fine-grained token limited to
  the repositories agents need.
- **Reach everything in the projects folder, if it escapes its container.**
  The VM sees the whole projects folder. The shell functions and the wiki's
  git repository live outside it so a VM-level compromise can't rewrite
  them.

**The wiki** is shared by every agent and project, so it gets more care.
Its git repository lives in `~/.config/agents/wiki.git`, out of the VM's
reach, and `agent-wiki` and the session-end commit run git with hooks,
fsmonitor and submodules off, and with filter, diff and merge drivers
disabled for the wiki's files. While any git repository exists inside the
wiki, nothing is recorded and `agent-wiki` refuses to run; `--verify` fails
too. A `.git` found in the wiki during setup isn't reused: it's moved aside
to `~/.config/agents/wiki.git.untrusted-*`.

## Things to know

- **Memory tops out at 60 GB** with the libkrun VM type on the Mac this was
  built on (krunkit 1.3.2, 128 GB of memory); the script caps the question
  there. krunkit refuses more, and Podman reports only
  `krunkit exited unexpectedly with exit code 1`. If your limit differs,
  run krunkit by hand to see its message (`podman machine start
  --log-level debug` shows the command line).
- **Shared folders are fixed when the machine is created.** The machine sees
  only your projects folder. Changing that means recreating the machine,
  which deletes its images, volumes and secrets.
- **The token** is copied from the Keychain into a Podman secret each time
  an agent starts.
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
