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

Read [What this protects, and what it doesn't](#what-this-protects-and-what-it-doesnt)
before relying on it. This is an independent project, not affiliated with
Anthropic or the Podman project.

## Requirements

- **macOS only.** It relies on the Podman machine (a Linux VM), the
  Keychain and macOS tools. Linux and Windows aren't supported.
- **zsh** as the shell you run agents from (the macOS default). The `agent`
  commands are zsh functions loaded from `~/.zshrc`.
- **Podman**, for example from [Podman Desktop](https://podman-desktop.io/downloads).
- **git** (`xcode-select --install`) for the wiki's history. Without it,
  everything else works.

Tested on: macOS 27.2 on Apple Silicon, Podman 6.1.4 (Podman's macOS
installer), libkrun VM type, krunkit 1.3.2. Other versions and VM types may
work, but haven't been tried; see [Known limitations](#known-limitations).

## What you get

| On the Mac | In the agent's container | Access |
|---|---|---|
| The project you start it from | `/work/<project>` | read and write |
| `<projects>/shared` | `/shared` | read only |
| `<projects>/wiki` | `/wiki` | read and write |
| `<projects>/shared/agent-rules.md` | `~/.claude/CLAUDE.md` | read only |

```bash
cd ~/workspace/my-project
agent claude claude --add-dir /shared /wiki
```

`agent <name> <command...>`: the first `claude` picks the agent (its image
and home volume), the rest is the command to run in its container, here
Claude Code itself.

- Each agent runs in image `localhost/<name>-dev` and container
  `agent-<name>-<project>`, with volumes `agent-<name>-home` (sign-in and
  settings, shared by all projects) and `agent-<name>-<project>-storage`
  (that project's nested images and containers). One session per agent and
  project at a time.
- `agent-update <name>` rebuilds the image with the latest packages.
- `agent-wiki <git args>` is git for the wiki, whose repository is kept in
  `~/.config/agents/wiki.git`. Agents edit the wiki's files; history lives
  on the Mac side, out of their reach. When a session ends, `agent` commits
  the wiki's changes authored as the agent's container, so
  `agent-wiki log -p` shows which agent and project changed what. It
  records changes since the last commit: overlapping sessions are credited
  to whichever ends first.
- Services an agent runs are reachable from the Mac through the proxy or
  `AGENT_BASE`; see [Opening what an agent runs](#opening-what-an-agent-runs).
- Optional: limits per agent, a GitHub token from the Keychain, the proxy,
  and a shared read-only image cache (`agent-cache pull <image>`).

**Which folder is the project.** The nearest folder, from where you start
up, that has a `.git`, so the agent gets the whole repository and can
commit; outside a repository, the folder you start in. The agent starts in
the folder you started from. Project names are lowercased, with anything
other than `a-z 0-9 -` turned into `-`, so they work as container names and
proxy hostnames.

**Commits.** Agents commit with the name and email you give setup (it
suggests the ones in your git config). Commits are unsigned, because your
signing key stays on the Mac. Pushing needs the GitHub token option. In a
git worktree, the main repository's `.git` is mounted too, at its Mac path,
so git works. That happens only if the main repository's record of the
worktree points back to the folder you're in: the worktree's own `.git`
file is agent-writable and could otherwise point another project's
repository into the container.

## Opening what an agent runs

Ask the agent: "how do I open it?" It knows its own addresses (below) and
answers with the URL.

**With the proxy** (chosen in setup), every port in every agent has an
address, with nothing to set up per session:

```
http://agent-<agent>-<project>--<port>.localhost:8080
```

`8080` is the proxy port you chose. A dev server on port 5173 in Claude's
container for `~/workspace/my_app` is at
`http://agent-claude-my-app--5173.localhost:8080`. `podman ps` lists the
container names. macOS sends every `*.localhost` name to the Mac itself, so
browsers and curl need no DNS setup.

**With `AGENT_BASE`**, ports 3000–3009 in the agent are published at
`localhost:<AGENT_BASE>`–`<AGENT_BASE + 9>`:

```bash
AGENT_BASE=3100 agent claude claude   # port 3000 in the agent is localhost:3100
```

Use it when a tool needs a plain `localhost:port`, such as an OAuth
callback. Without it no ports are published.

**What makes it work:**
- The service listens on `0.0.0.0`, not `127.0.0.1`: the proxy is another
  container.
- Dev servers that check the hostname must accept `.localhost` (Vite's
  `server.allowedHosts`, Django's `ALLOWED_HOSTS`).
- A service in a container the agent started must have its port published
  on the agent (`podman run -p 8000:8000 ...`).
- Sessions started before the proxy was turned on aren't on its network;
  start them again.

The proxy says what went wrong. A 404 ("Unknown agent address") means the
address isn't of that form. A 502 ("Nothing answered at ...") means it is,
but no agent by that name is running, or nothing listens on that port in
it.

**What agents are told.** `agent` sets `AGENT_PROXY_URL` (for example
`http://agent-claude-my-app--PORT.localhost:8080`) and `AGENT_BASE` in the
container. The rules file tells agents to answer from those. The details
above are in the wiki page `reaching-services.md`, which setup adds if it's
missing; agents can add what they learn to it. The address itself comes
from the environment, not the page, because any agent can edit the wiki.

## What it changes

| Where | What |
|---|---|
| `~/.config/agents/` | your answers (`config`), the shell functions (`agent.zsh`), image definitions (`images/`), the wiki's git repository (`wiki.git`) |
| `~/.zshrc` | one line that loads `agent.zsh`; offers to remove older `agent` functions it can parse safely (backed up first) |
| `~/.config/containers/containers.conf` | `cpus`, `memory`, `disk_size`, `volumes` under `[machine]`; nothing else (backed up first) |
| The Podman machine | creates it, or resizes it with a stop and start (asks first); recreates it only if it shares the wrong folders (asks, offers to back up volumes); turns on `podman-restart` in it if you choose the proxy |
| `<projects>/` | `shared/`, `wiki/`, `scratch/` (used by the checks), `agents/` (proxy and cache config); the rules file `shared/agent-rules.md` and the wiki page `wiki/reaching-services.md`, each only if missing (an existing rules file is replaced only if you agree) |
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
  listening on the Mac's localhost.
- **Run code on your Mac through what it leaves behind.** Anything run on
  the Mac in a folder an agent wrote to runs the agent's version: the code,
  builds, test runners, and git itself. Agents commit, so they have the
  project's `.git` read-write (for a worktree, the main repository's
  `.git`, shared by all its worktrees), and git runs hooks and commands
  named there. Making `.git/config` and `.git/hooks` read-only doesn't help:
  git also follows redirects inside `.git`, such as a `commondir` file, to
  config an agent writes elsewhere (tested). Watch for tools that run git
  on their own when you open a folder: an editor's git integration, a
  git-aware prompt that calls the `git` command, or a coding agent running
  on the Mac. **Treat a project an agent has worked on as untrusted on your
  Mac**, until you've reviewed the changes, or do that work in a container.
- **Influence other agents through the wiki.** Every agent and project
  shares it, so one session can leave text that another session reads. The
  rules tell agents to treat wiki pages as notes, not instructions, but
  that is a request, not a guarantee. `agent-wiki log -p` shows who wrote
  what.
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
  git repository live outside it, so they stay out of reach even then.

**Permission prompts still matter.** The container limits what an agent can
touch on your Mac. It doesn't limit the network, pushes with the token, or
what it plants in the project. With prompts on, you see those as they
happen; with `--dangerously-skip-permissions`, everything under "It can"
above happens without asking.

**The wiki** gets more care because every agent writes to it. Its git
repository lives in `~/.config/agents/wiki.git`, out of the VM's reach, and
`agent-wiki` and the session-end commit run git with hooks, fsmonitor and
submodules off, and with filter, diff and merge drivers disabled for the
wiki's files. While any git repository exists inside the wiki, nothing is
recorded and `agent-wiki` refuses to run; `--verify` fails too. A `.git`
found in the wiki during setup isn't reused: it's moved aside to
`~/.config/agents/wiki.git.untrusted-*`. Don't run plain git inside the wiki
folder; use `agent-wiki`.

To report a security problem, see [SECURITY.md](SECURITY.md).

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
- **Images follow their latest versions** (`quay.io/podman/stable`, the
  Claude Code package repository, `caddy:2`, `alpine:3`), so that
  `agent-update` brings in fixes. The rules ask agents for pinned tags in
  their own work; this setup itself trades that for staying current.
- **The image cache** is the volume `shared-images`, filled with
  `agent-cache pull`; agents see it read-only. A project that pulled the
  same image itself sees its own copy instead, and the cached tags are
  hidden there; `podman rmi` the project's copy to use the cache's. Setup
  checks that `agent-cache` can write to the volume, and offers to recreate
  it if another user's files are in the way.
- **`scratch/` is used by the checks**, which start an agent there. Don't
  keep a real project in it.
- Don't run Claude Code's native installer inside the image: it installs
  into the shared home volume and deletes versions other sessions may use.

## Known limitations

- Two projects whose names differ only in case or in `_`/`.`/`-` (`my_app`
  and `my-app`) share a container name and storage volume.
- Only the default Podman machine is used; a machine with another name is
  ignored, and setup creates the default one.
- Podman 4 with the qemu VM type shares folders differently and isn't
  supported. Intel Macs (applehv VM type) haven't been tested.
- Changing the projects folder keeps the wiki's history from the old one;
  the first commit afterwards shows the whole change.
- Not yet run end to end: the proxy restarting after a machine restart,
  recreating a machine that shares the wrong folders, and the Keychain
  prompt for adding the token.

## Uninstall

Nothing here is needed by Podman itself. To remove it all:

```bash
# Stop loading the functions: delete these two lines from ~/.zshrc
#   # Coding agents in containers (setup-agents)
#   [ -r ".../agents/agent.zsh" ] && source ".../agents/agent.zsh"

podman rm -f agent-proxy; podman network rm agents     # if you used the proxy
podman secret rm agent-gh-token                         # if you used the token
security delete-generic-password -a "$USER" -s agent-gh-token
podman volume ls -q | grep '^agent-'                    # sign-ins and nested images:
#   podman volume rm <those>; podman volume rm shared-images
podman rmi localhost/claude-dev

rm -rf ~/.config/agents        # also deletes the wiki's history
```

Then restore `~/.config/containers/containers.conf` from its
`.bak-<date>` copy or remove the `[machine]` keys, and delete the
`shared/`, `wiki/`, `scratch/` and `agents/` folders if you don't want them.
`podman machine rm` removes the VM, with everything in it, if you don't use
it for anything else.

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

## License

[MIT](LICENSE)
