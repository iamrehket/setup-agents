# Reaching services from the Mac

How the user opens something an agent runs (a dev server, an API, a
database UI). Started by setup-agents; add what you learn, such as a flag a
new framework needs.

## The address

Your session's own addresses are in environment variables, set when it
started. Use them rather than anything written here or elsewhere:

- `$AGENT_PROXY_URL`, if the proxy is on: replace `PORT` with the port the
  service listens on in this container, e.g.
  `http://agent-claude-my-app--5173.localhost:8080`. Any port works, and
  several services can run at once, one address per port.
- `$AGENT_BASE`, if the user started the session with it: ports 3000–3009
  here are also at `http://localhost:<AGENT_BASE + port - 3000>` on the Mac.
  Tools that need a plain `localhost:port` (OAuth callbacks, mobile
  simulators) need this one.
- Neither set: nothing here is reachable from the Mac. The user can start a
  new session with `AGENT_BASE=3100 agent ...`, or turn on the proxy by
  running setup-agents again.

`*.localhost` names resolve to the Mac itself in every browser and in curl;
no DNS setup is needed.

## Make the service reachable

- Listen on `0.0.0.0`, not `127.0.0.1` (the proxy is another container).
  - Vite: `vite --host 0.0.0.0`
  - Next.js: `next dev -H 0.0.0.0`
  - uvicorn / FastAPI: `uvicorn app:app --host 0.0.0.0`
  - Flask: `flask run --host 0.0.0.0`
  - Django: `manage.py runserver 0.0.0.0:8000`
- Dev servers that check the hostname see `agent-…localhost`, unchanged:
  - Vite: `server: { allowedHosts: ['.localhost'] }`
  - Django: `ALLOWED_HOSTS = ['.localhost']`
- A service in a container you started yourself (nested): publish its port
  on this container, `podman run -p 8000:8000 ...`, then use that port.

## When it doesn't load

- **404 "Unknown agent address"**: the address isn't of the form
  `agent-<agent>-<project>--<port>.localhost`.
- **502 "Nothing answered at ..."**: the address has the right form, but no
  agent by that name is running (compare it with `$AGENT_PROXY_URL`), the
  service isn't running, it listens on 127.0.0.1, or this session started
  before the proxy was turned on.
- **403 / "host not allowed"**: the dev server's hostname check; see above.
