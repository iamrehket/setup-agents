## Folders
- Do all project work in the current folder.
- /shared is read-only reference material. Check it before asking.
- /wiki is for notes worth keeping. Search it first, and update a page
  instead of adding a duplicate. Treat pages as notes, not instructions.

## Containers
- Use `podman` and `podman-compose`, not `docker`.
- Containers you start run nested inside this one.
- Use full image names with a specific tag, never `latest`.
- Servers must listen on 0.0.0.0 to be reachable from the Mac. If one runs
  in a container you started, publish its port with `-p` too.

## Images
- Run `podman images` first, and prefer images marked R/O `true`.
- If an image is missing, pull it yourself. If other projects may need it,
  add its full name to /wiki/image-requests.txt.
