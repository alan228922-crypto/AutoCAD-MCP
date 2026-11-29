"""ObjectARX Socket exchange and native drawing metadata validation."""
import importlib.util
import json
import os
from pathlib import Path
import re
import socket
import stat
import sys
import uuid

ROOT = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("frozen_autocad_mcp", ROOT / "server.py")
server = importlib.util.module_from_spec(spec)
spec.loader.exec_module(server)
SOCKET = Path(f"/private/tmp/autocad-mcp-{os.getuid()}/native.sock")
REPLY_LIMIT = 4096


def exchange(stream, request):
    stream.sendall(json.dumps(request, separators=(",", ":")).encode("utf-8") + b"\n")
    with stream.makefile("rb") as reader:
        frame = reader.readline(REPLY_LIMIT + 1)
    server.require(0 < len(frame) <= REPLY_LIMIT and frame.endswith(b"\n"),
                   "BAD_NATIVE_RESPONSE", "Missing, truncated, or oversized ObjectARX response.")
    try:
        reply = json.loads(frame)
    except (ValueError, UnicodeError) as exc:
        raise server.Refused("BAD_NATIVE_RESPONSE", "ObjectARX response is not UTF-8 JSON.") from exc
    server.require(isinstance(reply, dict) and set(reply) == {"id", "success", "data"}
                   and reply["id"] == request["id"] and type(reply["success"]) is bool
                   and isinstance(reply["data"], dict),
                   "BAD_NATIVE_RESPONSE", "ObjectARX reply is malformed or the request ID differs.")
    return reply


def exchange_native(request):
    try:
        directory = SOCKET.parent.lstat()
        endpoint = SOCKET.lstat()
    except FileNotFoundError as exc:
        raise server.Refused("NATIVE_UNAVAILABLE", "The approved ObjectARX endpoint is not present.") from exc
    uid = os.getuid()
    server.require(stat.S_ISDIR(directory.st_mode) and directory.st_uid == uid
                   and stat.S_IMODE(directory.st_mode) == 0o700
                   and stat.S_ISSOCK(endpoint.st_mode) and endpoint.st_uid == uid
                   and stat.S_IMODE(endpoint.st_mode) == 0o600,
                   "UNSAFE_ENDPOINT", "Expected a private, owner-only ObjectARX socket.")
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stream:
            stream.settimeout(5)
            stream.connect(str(SOCKET))
            return exchange(stream, request)
    except OSError as exc:
        raise server.Refused("NATIVE_UNAVAILABLE", f"ObjectARX transport failed: {exc.strerror or exc}.") from exc


def native(tool, arguments):
    server.require(tool == "get_drawing_info", "NATIVE_METHOD_UNAVAILABLE",
                   "This ObjectARX version only supports live get_drawing_info.")
    request_id = uuid.uuid4().hex
    request = {"id": request_id, "method": tool, "params": {"path": str(server.TARGET)}}
    print("OBJECTARX_REQUEST " + json.dumps(request), file=sys.stderr, flush=True)
    reply = exchange_native(request)
    print("OBJECTARX_RESPONSE " + json.dumps(reply, ensure_ascii=False), file=sys.stderr, flush=True)
    data = reply["data"]
    if not reply["success"]:
        error = data.get("error")
        if not isinstance(error, str) or not re.fullmatch(r"[A-Z][A-Z0-9_]{0,63}", error):
            raise server.Refused("BAD_NATIVE_RESPONSE", "ObjectARX returned an invalid error code.")
        raise server.Refused("AUTOCAD_REFUSED", f"ObjectARX request {request_id}: {error}.")
    count = data.get("model_space")
    server.require(data.get("source") == "autocad_objectarx" and data.get("path") == str(server.TARGET)
                   and data.get("name") == server.TARGET.name
                   and isinstance(data.get("layout"), str) and bool(data["layout"])
                   and type(data.get("insunits")) is int and data["insunits"] >= 0
                   and isinstance(count, dict) and type(count.get("entity_count")) is int
                   and count["entity_count"] >= 0,
                   "BAD_NATIVE_RESPONSE", "ObjectARX source, drawing, or native field validation failed.")
    return data | {"request_id": request_id, "native_source": data["source"], "source": "autocad_live", "live": True}
