"""ObjectARX Socket exchange and native drawing metadata validation."""
import importlib.util
import json
import os
from pathlib import Path
import re
import socket
import stat
import struct
import sys
import uuid

ROOT = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("frozen_autocad_mcp", ROOT / "server.py")
server = importlib.util.module_from_spec(spec)
spec.loader.exec_module(server)
SOCKET = Path(f"/private/tmp/autocad-mcp-{os.getuid()}/native.sock")
FRAME_LIMIT = 4096
LIST_METHOD = "v2.list_entities"
HANDLE = r"[1-9A-F][0-9A-F]{0,15}"
TOKEN = r"[0-9a-f]{32}"
CURSOR = re.compile(
    rf"(?P<session>{TOKEN})\.(?P<document>{TOKEN})\.(?P<revision>0|[1-9][0-9]{{0,19}})"
    rf"\.(?P<expires>[1-9][0-9]{{0,19}})\.(?P<mask>0|[1-9][0-9]?)\.(?P<owner>{HANDLE})"
    rf"\.(?P<position>{HANDLE})\.[0-9a-f]{{64}}"
)


def unique_object(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("Duplicate JSON field")
    return fields


def invalid_constant(value):
    raise ValueError(f"Nonfinite JSON value: {value}")


def exchange(stream, request):
    try:
        outgoing = json.dumps(request, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8") + b"\n"
    except (TypeError, ValueError) as exc:
        raise server.Refused("INVALID_ARGUMENT", "ObjectARX request is not valid UTF-8 JSON.") from exc
    server.require(len(outgoing) <= FRAME_LIMIT, "FRAME_TOO_LARGE", "ObjectARX request exceeds 4096 bytes.")
    stream.sendall(outgoing)
    stream.shutdown(socket.SHUT_WR)
    with stream.makefile("rb") as reader:
        frame = reader.readline(FRAME_LIMIT + 1)
        server.require(0 < len(frame) <= FRAME_LIMIT and frame.endswith(b"\n"),
                       "BAD_NATIVE_RESPONSE", "Missing, truncated, or oversized ObjectARX response.")
        server.require(not reader.read(1), "BAD_NATIVE_RESPONSE", "Unexpected bytes after ObjectARX response.")
    try:
        reply = json.loads(frame.decode("utf-8"), object_pairs_hook=unique_object, parse_constant=invalid_constant)
    except (ValueError, RecursionError) as exc:
        raise server.Refused("BAD_NATIVE_RESPONSE", "ObjectARX response is not UTF-8 JSON.") from exc
    server.require(isinstance(reply, dict) and set(reply) == {"id", "success", "data"}
                   and reply["id"] == request["id"] and type(reply["success"]) is bool
                   and isinstance(reply["data"], dict),
                   "BAD_NATIVE_RESPONSE", "ObjectARX reply is malformed or the request ID differs.")
    return reply


def require_peer(stream, uid):
    # Darwin LOCAL_PEERCRED returns xucred, starting with version and effective UID.
    credentials = stream.getsockopt(getattr(socket, "SOL_LOCAL", 0), getattr(socket, "LOCAL_PEERCRED", 1), 128)
    server.require(len(credentials) >= 8 and struct.unpack_from("=II", credentials) == (0, uid),
                   "UNSAFE_ENDPOINT", "ObjectARX peer credentials differ from the socket owner.")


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
            require_peer(stream, uid)
            return exchange(stream, request)
    except OSError as exc:
        raise server.Refused("NATIVE_UNAVAILABLE", f"ObjectARX transport failed: {exc.strerror or exc}.") from exc


def native(tool, arguments):
    if tool == "list_entities":
        return list_entities(arguments)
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


def read_request(method, params):
    request_id = uuid.uuid4().hex
    reply = exchange_native({"id": request_id, "method": method, "params": params})
    data = reply["data"]
    if not reply["success"]:
        code = data.get("error")
        server.require(set(data) == {"error"} and isinstance(code, str)
                       and re.fullmatch(r"[A-Z][A-Z0-9_]{0,63}", code),
                       "BAD_NATIVE_RESPONSE", "ObjectARX returned an invalid error.")
        if code == "METHOD_NOT_ALLOWED":
            code = "NATIVE_METHOD_UNAVAILABLE"
        raise server.Refused(code, f"ObjectARX request {request_id}: {code}.")
    return request_id, data


def parse_cursor(value, code):
    parsed = CURSOR.fullmatch(value) if isinstance(value, str) and len(value) <= 256 else None
    server.require(parsed and int(parsed["mask"]) <= 31 and
                   int(parsed["revision"]) < 2**64 and int(parsed["expires"]) < 2**64,
                   code, "Invalid live Model Space cursor.")
    return parsed


def list_entities(arguments):
    previous = parse_cursor(arguments["cursor"], "INVALID_CURSOR") if "cursor" in arguments else None
    _, capabilities = read_request("v2.capabilities", {})
    methods = capabilities.get("methods")
    server.require(set(capabilities) == {"protocol", "max_frame_bytes", "methods"}
                   and type(capabilities["protocol"]) is int and type(capabilities["max_frame_bytes"]) is int
                   and isinstance(methods, list) and all(isinstance(m, str) for m in methods)
                   and len(methods) == len(set(methods)),
                   "BAD_NATIVE_RESPONSE", "ObjectARX capability response is malformed.")
    server.require(capabilities["protocol"] == 2 and capabilities["max_frame_bytes"] == FRAME_LIMIT
                   and LIST_METHOD in methods and "v2.capabilities" in methods,
                   "NATIVE_METHOD_UNAVAILABLE", "ObjectARX does not support v2 live Model Space enumeration.")
    request_id, data = read_request(LIST_METHOD, arguments)
    validate_page(data, arguments, previous)
    return data | {"request_id": request_id, "native_source": data["source"], "source": "autocad_live", "live": True}


def matches(pattern, value):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def validate_page(data, arguments, previous):
    fields = {"source", "path", "drawing_id", "document_token", "revision", "space",
              "model_owner_handle", "entities", "next_cursor"}
    error = "BAD_NATIVE_RESPONSE"
    server.require(set(data) == fields and data["source"] == "autocad_objectarx"
                   and data["path"] == str(server.TARGET) and data["drawing_id"] == arguments["drawing_id"]
                   and data["space"] == "Model" and matches(TOKEN, data["document_token"])
                   and type(data["revision"]) is int and 0 <= data["revision"] < 2**64
                   and matches(HANDLE, data["model_owner_handle"]) and isinstance(data["entities"], list)
                   and len(data["entities"]) <= arguments["limit"],
                   error, "ObjectARX Model Space page header is invalid.")
    types = arguments.get("types")
    mask = sum(1 << server.LIVE_TYPES.index(kind) for kind in types) if types else 0
    owner = data["model_owner_handle"]
    identity = (data["document_token"], str(data["revision"]), str(mask), owner)
    seen = set()
    if previous is not None:
        server.require(tuple(previous[key] for key in ("document", "revision", "mask", "owner")) == identity,
                       error, "ObjectARX continuation belongs to another Model Space query.")
        seen.add(previous["position"])
    for entity in data["entities"]:
        server.require(isinstance(entity, dict) and set(entity) == {"handle", "owner_handle", "type", "layer"}
                       and matches(HANDLE, entity["handle"]) and entity["handle"] not in seen
                       and entity["owner_handle"] == owner and matches(r"[A-Z][A-Z0-9_]{0,254}", entity["type"])
                       and (not types or entity["type"] in types)
                       and isinstance(entity["layer"], str) and 0 < len(entity["layer"]) <= 255
                       and all(ord(char) >= 32 and ord(char) != 127 and not 0xD800 <= ord(char) <= 0xDFFF
                               for char in entity["layer"]),
                       error, "ObjectARX returned an invalid or duplicate Model Space entity.")
        seen.add(entity["handle"])
    if data["next_cursor"] is not None:
        following = parse_cursor(data["next_cursor"], error)
        position = following["position"]
        entities = data["entities"]
        server.require(tuple(following[key] for key in ("document", "revision", "mask", "owner")) == identity
                       and (previous is None or (following["session"] == previous["session"]
                                                 and position != previous["position"]))
                       and (position not in seen or (entities and position == entities[-1]["handle"]))
                       and (types or (entities and position == entities[-1]["handle"])),
                       error, "ObjectARX continuation does not advance this Model Space query.")
