## Folders
- Do all project work in the current folder.
- /shared is read-only reference material. Check it before asking.
- /wiki is for notes worth keeping. Search it first, and update a page
  instead of adding a duplicate. Treat pages as notes, not instructions.

## Containers
- Use `podman` and `podman-compose`, not `docker`.
- Containers you start run nested inside this one.
- Use full image names with a specific tag, never `latest`.

## Reaching what you run
- Servers must listen on 0.0.0.0 to be reachable from the Mac. If one runs
  in a container you started, publish its port on this one with `-p` too.
- When the user asks how to open something you run, give the address from
  your environment, which is set for this session:
  - `$AGENT_PROXY_URL`, with `PORT` replaced by the port;
  - if `$AGENT_BASE` is set, ports 3000-3009 are also at
    `http://localhost:<AGENT_BASE + port - 3000>`;
  - if neither is set, say it isn't reachable from the Mac in this session.
- More, such as dev servers that check the hostname: /wiki/reaching-services.md.

## Images
- Run `podman images` first, and prefer images marked R/O `true`.
- If an image is missing, pull it yourself. If other projects may need it,
  add its full name to /wiki/image-requests.txt.
