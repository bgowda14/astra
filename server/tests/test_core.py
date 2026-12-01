from fastapi.testclient import TestClient

from astra_core.main import app

from .conftest import next_of


def test_health():
    with TestClient(app) as c:
        r = c.get("/health")
        assert r.status_code == 200
        assert r.json()["status"] == "ok"


def test_ws_hello_and_ping():
    with TestClient(app) as c, c.websocket_connect("/ws") as ws:
        ws.send_text('{"type":"hello","client":"test"}')
        next_of(ws, "welcome")
        ws.send_text('{"type":"ping","t":1}')
        assert next_of(ws, "pong") == {"type": "pong", "t": 1}
        ws.send_text("not json")
        next_of(ws, "error")
