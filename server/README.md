# astra-core

Astra's brain: a FastAPI service that runs on a small home server as a user systemd service.

- Settings: copy `.env.example` to `.env` on the server
- Deploy from your computer: `deploy/deploy.sh user@host` (or set `ASTRA_SSH` in `deploy/local.env`)
- Health: `curl http://<server>:8000/health`
- WebSocket for the app: `ws://<server>:8000/ws`
- Logs on the server: `journalctl --user -u astra-core -f`
- Tests: `uv run pytest`
