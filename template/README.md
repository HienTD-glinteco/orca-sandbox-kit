# template/

Docker Sandboxes template images built by this repo.

| Directory                | What it is                                                          | Docs                          |
| ------------------------ | -------------------------------------------------------------------- | ------------------------------ |
| [`orca/`](orca/Dockerfile) | Orca baked into `docker/sandbox-templates:claude-code`. The main artifact of this repo -- see the root [README.md](../README.md) and [GUIDE.md](../GUIDE.md). | root `README.md` / `GUIDE.md` |
| [`pi/`](pi/Dockerfile)     | Standalone template with [`pi`](https://pi.dev) as the default agent, on top of `docker/sandbox-templates:shell`. Independent of Orca. | [`pi/README.md`](pi/README.md) |
