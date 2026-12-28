"""ObjectARX Socket exchange and native drawing metadata validation."""
import importlib.util
import json
import math
import os
from pathlib import Path
import re
import socket
import stat
import struct
import sys
from threading import Lock
import time
import uuid

ROOT = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("frozen_autocad_mcp", ROOT / "server.py")
server = importlib.util.module_from_spec(spec)
spec.loader.exec_module(server)
spec = importlib.util.spec_from_file_location("autocad_drawing_registry", ROOT / "drawing_registry.py")
registry = importlib.util.module_from_spec(spec)
spec.loader.exec_module(registry)
RUNTIME = server.RUNTIME
META_METHODS = {"get_drawing_info": "v2.get_drawing_info", "select_drawing": "v2.select_drawing"}
REGISTRY_METHOD = "v2.list_approved_drawings"
PREVIEW_METHOD = "v2.preview_operation"
APPLY_METHOD = "v2.apply_operation"
REGISTRY_MASK = 34
SOCKET = Path(f"/private/tmp/autocad-mcp-{os.getuid()}/native.sock")
FRAME_LIMIT = 4096
LIST_METHOD = "v2.list_entities"
DETAIL_METHODS = {"get_entity": "v2.get_entity", "list_layers": "v2.list_layers"}
LAYER_MASK, VERTEX_MASK = 32, 33
BAD_REPLY = "BAD_NATIVE_RESPONSE"
IDENTITY_FIELDS = {"source", "path", "drawing_id", "document_token", "revision"}
HANDLE = r"[1-9A-F][0-9A-F]{0,15}"
TOKEN = r"[0-9a-f]{32}"
TICKET_FIELDS = {"preview_id", "drawing_id", "document_token", "revision", "dwg_sha256",
                 "operation", "arguments", "expires_at_unix"}
PREVIEW_FIELDS = TICKET_FIELDS | {"source", "registry_generation", "model_owner_handle",
                                 "before", "after", "required_write_permission", "valid"}
APPLY_FIELDS = {"source", "drawing_id", "document_token", "revision", "operation",
                "handle", "type", "layer", "saved"}
MAX_PREVIEWS = 32
PREVIEW_TTL = 300
PREVIEWS = {}
PREVIEW_LOCK = Lock()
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
    try:
        return dispatch(tool, arguments)
    except registry.RegistryError as exc:
        raise server.Refused(exc.code, str(exc)) from exc


def dispatch(tool, arguments):
    if tool == "preview_operation":
        return preview_operation(arguments)
    if tool == "apply_operation":
        return apply_operation(arguments)
    if tool == "list_approved_drawings":
        return list_approved(arguments)
    if tool in META_METHODS and "drawing_id" in arguments:
        return read_metadata(tool, arguments)
    if tool == "list_entities":
        return list_entities(arguments)
    if tool in DETAIL_METHODS:
        return read_details(tool, arguments)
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


def read_request(method, params, request_id=None):
    request_id = request_id or uuid.uuid4().hex
    reply = exchange_native({"id": request_id, "method": method, "params": params})
    data = reply["data"]
    if not reply["success"]:
        code = data.get("error")
        server.require(set(data) == {"error"} and isinstance(code, str)
                       and re.fullmatch(r"[A-Z][A-Z0-9_]{0,63}", code),
                       "BAD_NATIVE_RESPONSE", "ObjectARX returned an invalid error.")
        if code == "METHOD_NOT_ALLOWED":
            code = "NATIVE_METHOD_UNAVAILABLE"
        raise server.Refused(code, f"ObjectARX request {request_id}: {code}.", request_id)
    return request_id, data


def parse_cursor(value, code, masks=range(32)):
    parsed = CURSOR.fullmatch(value) if isinstance(value, str) and len(value) <= 256 else None
    server.require(parsed and int(parsed["mask"]) in masks and
                   int(parsed["revision"]) < 2**64 and int(parsed["expires"]) < 2**64,
                   code, "Invalid live cursor.")
    return parsed


def require_capability(method, drawing_id="legacy"):
    _, capabilities = read_request("v2.capabilities", {})
    methods = capabilities.get("methods")
    server.require(set(capabilities) == {"protocol", "max_frame_bytes", "methods"}
                   and type(capabilities["protocol"]) is int and type(capabilities["max_frame_bytes"]) is int
                   and isinstance(methods, list) and all(isinstance(m, str) for m in methods)
                   and len(methods) == len(set(methods)),
                   "BAD_NATIVE_RESPONSE", "ObjectARX capability response is malformed.")
    server.require(capabilities["protocol"] == 2 and capabilities["max_frame_bytes"] == FRAME_LIMIT
                   and method in methods and "v2.capabilities" in methods
                   and (drawing_id == "legacy" or META_METHODS["select_drawing"] in methods),
                   "NATIVE_METHOD_UNAVAILABLE", f"ObjectARX does not support {method}.")


def drawing_path(drawing_id):
    return server.TARGET if drawing_id == "legacy" else RUNTIME / registry.DRAWINGS_NAME / (drawing_id + ".dwg")


def scoped_request(method, fields):
    drawing_id = fields["drawing_id"]
    registered = drawing_id != "legacy"
    if registered:
        current = registry.snapshot(RUNTIME)
        before = registry.verify(RUNTIME, current, drawing_id)
    request_id, data = read_request(method, fields)
    if registered:
        after = registry.snapshot(RUNTIME)
        server.require(current == after and before == registry.verify(RUNTIME, after, drawing_id),
                       "DRAWING_IDENTITY_CHANGED", "The drawing or its approval changed during the request.")
        server.require(data.get("registry_generation") == current.generation, BAD_REPLY,
                       "Native approval generation differs.")
    if "document_token" in fields:
        server.require(data.get("document_token") == fields["document_token"], BAD_REPLY,
                       "Native document token differs.")
    return request_id, data


def read_metadata(tool, fields):
    drawing_id = fields["drawing_id"]
    server.require(tool != "select_drawing" or drawing_id != "legacy", "DRAWING_NOT_APPROVED",
                   "Select an operator-registered drawing ID.")
    method = META_METHODS[tool]
    require_capability(method)
    request_id, data = scoped_request(method, fields)
    extra = {"registry_generation"} if drawing_id != "legacy" else set()
    path = drawing_path(drawing_id)
    server.require(set(data) == IDENTITY_FIELDS | extra | {"name", "layout", "active_layout", "model_owner_handle",
                                                          "insunits", "writable", "dbmod"}
                   and data["drawing_id"] == drawing_id and data["path"] == str(path) and data["name"] == path.name
                   and data["source"] == "autocad_objectarx" and matches(TOKEN, data["document_token"])
                   and matches(HANDLE, data["model_owner_handle"])
                   and text_field(data["active_layout"]) and data["layout"] == data["active_layout"]
                   and type(data["revision"]) is int and 0 <= data["revision"] < 2**64
                   and all(type(data[key]) is int and data[key] >= 0 for key in ("insunits", "dbmod"))
                   and type(data["writable"]) is bool, BAD_REPLY, "Native drawing metadata is malformed.")
    return live_result(data, request_id)


def list_approved(fields):
    previous = parse_cursor(fields["cursor"], "INVALID_CURSOR", (REGISTRY_MASK,)) if "cursor" in fields else None
    require_capability(REGISTRY_METHOD)
    current = registry.snapshot(RUNTIME)
    request_id, data = read_request(REGISTRY_METHOD, fields)
    server.require(current == registry.snapshot(RUNTIME), "CURSOR_STALE", "Approval catalogue changed.")
    server.require(set(data) == {"drawings", "registry_generation", "next_cursor"}
                   and data["registry_generation"] == current.generation and isinstance(data["drawings"], list),
                   BAD_REPLY, "Native approval catalogue is malformed.")
    start = int(previous["position"], 16) if previous else 0
    keys = sorted(current.entries)
    rows = data["drawings"]
    end = start + len(rows)
    server.require(start <= len(keys) and end <= len(keys) and len(rows) <= fields["limit"]
                   and (end == len(keys) or rows)
                   and rows == [{"drawing_id": k, "name": k + ".dwg", "writes_allowed": current.entries[k]["writes_allowed"],
                                 "status": "registered"} for k in keys[start:end]]
                   and all(type(row["writes_allowed"]) is bool for row in rows),
                   BAD_REPLY, "Native approval catalogue rows differ.")
    if end < len(keys):
        following = parse_cursor(data["next_cursor"], BAD_REPLY, (REGISTRY_MASK,))
        server.require(following["document"] == current.generation and following["revision"] == "0"
                       and following["owner"] == "1" and int(following["position"], 16) == end
                       and (not previous or previous["session"] == following["session"]),
                       BAD_REPLY, "Native catalogue continuation is malformed.")
    else:
        server.require(data["next_cursor"] is None, BAD_REPLY, "Unexpected catalogue continuation.")
    return data | {"request_id": request_id}


def list_entities(arguments):
    previous = parse_cursor(arguments["cursor"], "INVALID_CURSOR") if "cursor" in arguments else None
    require_capability(LIST_METHOD, arguments["drawing_id"])
    request_id, data = scoped_request(LIST_METHOD, arguments)
    validate_page(data, arguments, previous)
    return live_result(data, request_id)


def matches(pattern, value):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def validate_page(data, arguments, previous):
    fields = {"source", "path", "drawing_id", "document_token", "revision", "space",
              "model_owner_handle", "entities", "next_cursor"}
    error = "BAD_NATIVE_RESPONSE"
    if arguments["drawing_id"] != "legacy":
        fields.add("registry_generation")
    server.require(set(data) == fields and data["source"] == "autocad_objectarx"
                   and data["path"] == str(drawing_path(arguments["drawing_id"])) and data["drawing_id"] == arguments["drawing_id"]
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


def live_result(data, request_id):
    return data | {"request_id": request_id, "native_source": data["source"], "source": "autocad_live", "live": True}


def read_details(tool, arguments):
    is_entity = tool == "get_entity"
    mask = VERTEX_MASK if is_entity else LAYER_MASK
    previous = parse_cursor(arguments["cursor"], "INVALID_CURSOR", (mask,)) if "cursor" in arguments else None
    if previous and is_entity:
        server.require(previous["owner"] == arguments["handle"], "INVALID_CURSOR",
                       "The vertex cursor belongs to another entity.")
    method = DETAIL_METHODS[tool]
    require_capability(method, arguments["drawing_id"])
    request_id, data = scoped_request(method, arguments)
    fields = {"entity", "model_owner_handle", "space"} if is_entity else {"layer_table_handle", "layers", "next_cursor"}
    if arguments["drawing_id"] != "legacy":
        fields.add("registry_generation")
    server.require(set(data) == IDENTITY_FIELDS | fields and data["source"] == "autocad_objectarx"
                   and data["path"] == str(drawing_path(arguments["drawing_id"])) and data["drawing_id"] == arguments["drawing_id"]
                   and matches(TOKEN, data["document_token"])
                   and type(data["revision"]) is int and 0 <= data["revision"] < 2**64,
                   BAD_REPLY, "Native drawing identity is malformed.")
    owner = arguments["handle"] if is_entity else data["layer_table_handle"]
    server.require(matches(HANDLE, owner), BAD_REPLY, "Native cursor owner is malformed.")
    if previous:
        check_cursor_scope(previous, data, owner)
    if is_entity:
        validate_entity(data, arguments, previous)
    else:
        validate_layers(data, arguments, previous)
    return live_result(data, request_id)


def check_cursor_scope(cursor, data, owner):
    server.require(cursor["document"] == data["document_token"] and cursor["revision"] == str(data["revision"])
                   and cursor["owner"] == owner, BAD_REPLY, "Native continuation has a different identity.")


def check_next(value, data, owner, mask, position, previous):
    following = parse_cursor(value, BAD_REPLY, (mask,))
    check_cursor_scope(following, data, owner)
    server.require(int(following["position"], 16) == position
                   and (not previous or previous["session"] == following["session"]),
                   BAD_REPLY, "Native continuation has an invalid position or session.")


def finite(value):
    return type(value) in (int, float) and abs(value) <= sys.float_info.max and math.isfinite(value)


def vector(value, n):
    return isinstance(value, list) and len(value) == n and all(finite(x) for x in value)


def geometry_fields(geometry, vectors, numbers, extra=()):
    return (set(geometry) == vectors.keys() | set(numbers) | set(extra)
            and all(vector(geometry[key], size) for key, size in vectors.items())
            and all(finite(geometry[key]) for key in numbers)
            and math.isclose(math.hypot(*geometry["normal_wcs"]), 1, rel_tol=1e-8))


def text_field(value):
    return (isinstance(value, str) and 0 < len(value) <= 255
            and not any(ord(c) < 32 or ord(c) == 127 or 0xD800 <= ord(c) <= 0xDFFF for c in value))


def validate_entity(data, args, previous):
    entity = data["entity"]
    owner = data["model_owner_handle"]
    server.require(isinstance(entity, dict) and set(entity) == {
        "handle", "owner_handle", "type", "layer", "geometry", "geometry_error"
    } and data["space"] == "Model" and matches(HANDLE, owner) and entity["owner_handle"] == owner
        and entity["handle"] == args["handle"] and matches(r"[A-Z][A-Z0-9_]{0,254}", entity["type"])
        and text_field(entity["layer"]), BAD_REPLY, "Native entity identity is invalid.")
    g, kind, error = entity["geometry"], entity["type"], entity["geometry_error"]
    if g is None:
        server.require(error == "UNSUPPORTED_ENTITY_TYPE" and not previous and "vertex_limit" not in args,
                       BAD_REPLY, "Invalid unsupported entity response.")
        return
    server.require(error is None and isinstance(g, dict) and kind in server.LIVE_TYPES
                   and (kind == "LWPOLYLINE" or (not previous and "vertex_limit" not in args)),
                   BAD_REPLY, "Native entity geometry is malformed.")
    if kind == "LWPOLYLINE":
        validate_vertices(g, data, args, previous)
        return
    if kind == "LINE":
        valid = geometry_fields(g, {"start_wcs":3, "end_wcs":3, "normal_wcs":3}, ("length", "thickness"))
        valid = valid and math.isclose(g["length"], math.dist(g["start_wcs"], g["end_wcs"]), rel_tol=1e-9)
    elif kind in {"CIRCLE", "ARC"}:
        angles = ("start_rad_ocs", "end_rad_ocs", "sweep_rad") if kind == "ARC" else ()
        valid = geometry_fields(g, {"center_wcs":3, "normal_wcs":3}, ("radius", "thickness", *angles))
        valid = valid and g["radius"] > 0 and (not angles or 0 < g["sweep_rad"] <= math.tau + 1e-10)
    else:
        valid = geometry_fields(g, {"insertion_wcs":3, "normal_wcs":3, "scale_xyz":3}, ("rotation_rad_ocs",),
                                ("block_name", "is_xref", "is_dynamic", "block_to_wcs"))
        valid = (valid and text_field(g["block_name"]) and type(g["is_xref"]) is bool
                 and type(g["is_dynamic"]) is bool and isinstance(g["block_to_wcs"], list)
                 and len(g["block_to_wcs"]) == 4 and all(vector(row, 4) for row in g["block_to_wcs"]))
    server.require(valid, BAD_REPLY, "Invalid native geometry.")


def validate_vertices(g, data, args, previous):
    offset = int(previous["position"], 16) if previous else 0
    server.require(geometry_fields(g, {"normal_wcs":3}, ("elevation", "thickness"),
                                  ("closed", "constant_width", "vertex_count", "vertex_offset", "vertices", "next_cursor"))
                   and type(g["closed"]) is bool
                   and (g["constant_width"] is None or (finite(g["constant_width"]) and g["constant_width"] >= 0))
                   and type(g["vertex_count"]) is int and 0 <= g["vertex_count"] < 2**32
                   and type(g["vertex_offset"]) is int and g["vertex_offset"] == offset
                   and isinstance(g["vertices"], list) and len(g["vertices"]) <= args.get("vertex_limit", 20),
                   BAD_REPLY, "Malformed polyline page header.")
    end = offset + len(g["vertices"])
    server.require(end <= g["vertex_count"] and (not previous or offset < end)
                   and (end == g["vertex_count"] or end > offset)
                   and (g["next_cursor"] is None) == (end == g["vertex_count"]),
                   BAD_REPLY, "Invalid polyline page bounds.")
    for vertex in g["vertices"]:
        server.require(isinstance(vertex, dict) and set(vertex) == {"xy_ocs", "point_wcs", "bulge", "start_width", "end_width"}
                       and vector(vertex["xy_ocs"], 2) and vector(vertex["point_wcs"], 3)
                       and finite(vertex["bulge"]) and all(finite(vertex[k]) and vertex[k] >= 0
                                                           for k in ("start_width", "end_width")),
                       BAD_REPLY, "Invalid native polyline vertex.")
    if g["next_cursor"] is not None:
        check_next(g["next_cursor"], data, args["handle"], VERTEX_MASK, end, previous)


def validate_layers(data, args, previous):
    rows = data["layers"]
    server.require(isinstance(rows, list) and len(rows) <= args["limit"] and (not previous or bool(rows)),
                   BAD_REPLY, "Malformed layer page.")
    flags = {"is_off", "is_frozen", "is_locked", "is_dependent"}
    last = int(previous["position"], 16) if previous else 0
    for row in rows:
        server.require(isinstance(row, dict) and set(row) == flags | {
            "handle", "name", "linetype", "color_aci", "true_color", "usable_for_write"
        } and matches(HANDLE, row["handle"]) and int(row["handle"], 16) > last
            and text_field(row["name"]) and text_field(row["linetype"])
            and ((row["true_color"] is None and type(row["color_aci"]) is int and 0 <= row["color_aci"] <= 257)
                 or (row["color_aci"] is None and isinstance(row["true_color"], list)
                     and len(row["true_color"]) == 3 and all(type(x) is int and 0 <= x <= 255 for x in row["true_color"])))
            and all(type(row[k]) is bool for k in flags | {"usable_for_write"})
            and row["usable_for_write"] == (not any(row[k] for k in flags)),
            BAD_REPLY, "Invalid, unordered, or duplicate layer record.")
        last = int(row["handle"], 16)
    if data["next_cursor"] is not None:
        server.require(bool(rows), BAD_REPLY, "Layer cursor did not advance.")
        check_next(data["next_cursor"], data, data["layer_table_handle"], LAYER_MASK, last, previous)


def write_context(drawing_id):
    catalogue = registry.snapshot(RUNTIME)
    drawing = registry.verify(RUNTIME, catalogue, drawing_id)
    server.require(registry.snapshot(RUNTIME) == catalogue, "DRAWING_IDENTITY_CHANGED",
                   "The drawing approval changed during verification.")
    server.require(catalogue.entries[drawing_id]["writes_allowed"] is True, "WRITE_DISABLED",
                   "The drawing registry entry does not permit writes.")
    return catalogue.generation, drawing


def expire_previews(now, steady):
    for key, (_, expected, _, deadline) in list(PREVIEWS.items()):
        if now >= expected["expires_at_unix"] or steady >= deadline:
            del PREVIEWS[key]


def validate_edit_preview(data, requested, args):
    before, after = data["before"], data["after"]
    keys = {"type", "handle", "owner_handle", "layer", "layer_handle", "points_wcs"}
    server.require(isinstance(before, dict) and set(before) == keys | {"properties"}
                   and isinstance(after, dict) and set(after) == keys
                   and before["type"] in ("LINE", "LWPOLYLINE", "CIRCLE", "ARC")
                   and after["type"] == before["type"]
                   and after["owner_handle"] == before["owner_handle"] == data["model_owner_handle"]
                   and after["handle"] == before["handle"] == args["handle"] == requested["handle"]
                   and all(text_field(x["layer"]) and matches(HANDLE, x["layer_handle"]) for x in (before, after)),
                   BAD_REPLY, "Edit identity differs from the requested Model Space entity.")
    moving = data["operation"] == "move_entity"
    if moving:
        valid = (args == requested and before["layer"] == after["layer"]
                 and before["layer_handle"] == after["layer_handle"])
    else:
        valid = (after["layer"] == args["layer"] and args["layer"].casefold() == requested["layer"].casefold()
                 and before["layer"].casefold() != after["layer"].casefold()
                 and before["layer_handle"] != after["layer_handle"])
    server.require(valid, BAD_REPLY, "Unexpected edit layer or translation.")
    delta = args.get("delta_wcs", [0, 0, 0])
    points, moved = before["points_wcs"], after["points_wcs"]
    server.require(all(isinstance(rows, list) and 1 <= len(rows) <= 24
                       and all(vector(p, 3) and max(map(abs, p)) <= 1e9 and p[2] == 0 for p in rows)
                       for rows in (points, moved))
                   and moved == [[v + d for v, d in zip(p, delta)] for p in points]
                   and (not moving or all(p != q for p, q in zip(points, moved))),
                   BAD_REPLY, "Edit coordinates do not match the requested WCS change.")
    props, kind = before["properties"], before["type"]
    base = {"normal_wcs", "thickness"}
    server.require(isinstance(props, dict) and base <= props.keys() and vector(props["normal_wcs"], 3)
                   and props["normal_wcs"] == [0, 0, 1] and finite(props["thickness"]) and props["thickness"] == 0,
                   BAD_REPLY, "Expected a planar entity.")
    if kind == "LINE":
        valid = set(props) == base and len(points) == 2 and all(math.dist(*row) >= 1e-8 for row in (points, moved))
    elif kind == "LWPOLYLINE":
        valid = (set(props) == base | {"closed", "segments", "elevation"}
                 and type(props["closed"]) is bool and len(points) >= (3 if props["closed"] else 2)
                 and finite(props["elevation"]) and props["elevation"] == 0
                 and isinstance(props["segments"], list) and len(props["segments"]) == len(points)
                 and all(vector(s, 3) and min(s[1:]) >= 0 for s in props["segments"])
                 and all(math.dist(p, q) >= 1e-8 for row in (points, moved)
                         for p, q in zip(row, row[1:] + (row[:1] if props["closed"] else []))))
    else:
        angles = {"start_rad_ocs", "end_rad_ocs", "sweep_rad"} if kind == "ARC" else set()
        valid = (len(points) == 1 and set(props) == base | {"radius"} | angles
                 and finite(props["radius"]) and 1e-8 <= props["radius"] <= 1e9
                 and all(finite(props[k]) for k in angles)
                 and (0 < props["sweep_rad"] <= math.tau if angles else
                      all(props["radius"] <= 1e9 - abs(v) and abs(v) <= 1e9 - props["radius"]
                          for row in (points, moved) for v in row[0][:2])))
    server.require(valid, BAD_REPLY, "Invalid edit geometry or invariant properties.")


def preview_operation(fields):
    drawing_id = fields["drawing_id"]
    server.require(registry.valid_id(drawing_id), "DRAWING_NOT_APPROVED", "Use an approved drawing ID.")
    require_capability(PREVIEW_METHOD, drawing_id)
    generation, drawing = write_context(drawing_id)
    request_id, data = read_request(PREVIEW_METHOD, fields)
    server.require(write_context(drawing_id) == (generation, drawing), "DRAWING_IDENTITY_CHANGED",
                   "The drawing or its approval changed during preview.")
    now = int(time.time())
    server.require(set(data) == PREVIEW_FIELDS and data["source"] == "autocad_objectarx"
                   and data["drawing_id"] == drawing_id and matches(TOKEN, data["document_token"])
                   and type(data["revision"]) is int and 0 <= data["revision"] < 2**64
                   and data["dwg_sha256"] == drawing.sha256 and data["registry_generation"] == generation
                   and matches(HANDLE, data["model_owner_handle"]) and matches(TOKEN, data["preview_id"])
                   and type(data["expires_at_unix"]) is int and now < data["expires_at_unix"] <= now + PREVIEW_TTL
                   and data["operation"] == fields["operation"]
                   and data["required_write_permission"] is True and data["valid"] is True,
                   BAD_REPLY, "Native preview identity or policy is malformed.")
    operation = fields["operation"]
    geometry = server.normalized_geometry(operation, data["arguments"], BAD_REPLY)
    requested = fields["arguments"]
    after = data["after"]
    if operation not in server.CREATE_TYPES:
        validate_edit_preview(data, requested, geometry)
    else:
        server.require(data["before"] is None, BAD_REPLY, "Unexpected creation pre-state.")
        extra = {"type", "length"} if operation == "create_line" else {"type"}
        server.require(geometry["layer"].casefold() == requested["layer"].casefold()
                       and geometry == (requested | {"layer": geometry["layer"]})
                       and isinstance(after, dict) and set(after) == set(geometry) | extra
                       and after["type"] == server.CREATE_TYPES[operation]
                       and server.normalized_geometry(operation, {k: after[k] for k in geometry}, BAD_REPLY) == geometry,
                       BAD_REPLY, "Native preview differs from the requested geometry.")
        if operation == "create_line":
            server.require(finite(after["length"]) and math.isclose(after["length"],
                           math.dist(geometry["start_wcs"], geometry["end_wcs"]), rel_tol=1e-12),
                           BAD_REPLY, "Incorrect LINE length.")
    expected = {k: data[k] for k in TICKET_FIELDS} | {"arguments": geometry}
    expected.update(result_type=after["type"], result_layer=after["layer"])
    with PREVIEW_LOCK:
        steady = time.monotonic()
        expire_previews(now, steady)
        key = data["preview_id"]
        server.require(key not in PREVIEWS, BAD_REPLY, "Native preview ID was reused.")
        server.require(len(PREVIEWS) < MAX_PREVIEWS, "PREVIEW_LIMIT_EXCEEDED", "The live preview cache is full.")
        PREVIEWS[key] = (generation, expected, drawing, steady + data["expires_at_unix"] - now)
    return live_result(data, request_id)


def marker_present(directory, name):
    try:
        os.stat(name, dir_fd=directory, follow_symlinks=False)
    except FileNotFoundError:
        return False
    return True


def create_marker(directory, name, request_id):
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
    fd = os.open(name, flags, 0o600, dir_fd=directory)
    with os.fdopen(fd, "wb") as stream:
        if not registry.private(os.fstat(stream.fileno()), 0o600):
            raise OSError("Could not create a private approval marker")
        marker = (request_id + "\n").encode("ascii")
        if stream.write(marker) != len(marker):
            raise OSError("Incomplete approval marker")
        stream.flush()
        os.fsync(stream.fileno())
    os.fsync(directory)


def consume_write_approval(directory, expected, request_id):
    preview_id = expected["preview_id"]
    drawing_id = expected["drawing_id"]
    consumed = preview_id + ".consumed"
    pending = drawing_id + ".pending"
    server.require(not marker_present(directory, consumed) and not marker_present(directory, preview_id + ".native-attempt"),
                   "APPROVAL_CONSUMED", "This preview has already been attempted.")
    server.require(not marker_present(directory, pending) and not marker_present(directory, drawing_id + ".native-pending"),
                   "WRITE_CYCLE_PENDING", "The drawing has a pending write cycle.")
    try:
        raw, identity = registry.read_at(directory, preview_id + ".json", 8192, "APPROVAL_MISMATCH")
    except FileNotFoundError as exc:
        raise server.Refused("APPROVAL_REQUIRED", "The operator has not installed this preview's approval.") from exc
    except OSError as exc:
        raise server.Refused("APPROVAL_MISMATCH", "The private approval file could not be read.") from exc
    try:
        ticket = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object, parse_constant=invalid_constant)
    except (ValueError, RecursionError) as exc:
        raise server.Refused("APPROVAL_MISMATCH", "The approval is not valid UTF-8 JSON.") from exc
    code = "APPROVAL_MISMATCH"
    server.require(isinstance(ticket, dict) and set(ticket) == TICKET_FIELDS
                   and type(ticket["revision"]) is int and type(ticket["expires_at_unix"]) is int
                   and time.time() < ticket["expires_at_unix"] <= expected["expires_at_unix"]
                   and all(ticket[k] == expected[k] for k in TICKET_FIELDS - {"arguments", "expires_at_unix"})
                   and server.normalized_geometry(expected["operation"], ticket["arguments"], code) == expected["arguments"],
                   code, "The approval does not bind the exact unexpired preview.")
    try:
        create_marker(directory, pending, request_id)
    except FileExistsError as exc:
        raise server.Refused("WRITE_CYCLE_PENDING", "The drawing has a pending write cycle.") from exc
    create_marker(directory, consumed, request_id)
    present = os.stat(preview_id + ".json", dir_fd=directory, follow_symlinks=False)
    if registry.file_identity(present) != identity:
        raise OSError("The approval changed while its markers were created")


def claim_write_approval(expected, request_id):
    try:
        with registry.private_root(RUNTIME) as root:
            flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
            try:
                directory = os.open("approvals", flags, dir_fd=root)
            except FileNotFoundError as exc:
                raise server.Refused("APPROVAL_REQUIRED", "The operator has not installed an approvals directory.") from exc
            except OSError as exc:
                raise server.Refused("APPROVAL_MISMATCH", "The private approvals directory could not be opened.") from exc
            try:
                opened = os.fstat(directory)
                server.require(registry.private(opened, 0o700) and registry.local_filesystem(directory),
                               "APPROVAL_MISMATCH", "A local owner-only approvals directory is required.")
                consume_write_approval(directory, expected, request_id)
                present = os.stat("approvals", dir_fd=root, follow_symlinks=False)
                if not stat.S_ISDIR(present.st_mode) or not registry.private(present, 0o700) or (
                        present.st_dev, present.st_ino) != (opened.st_dev, opened.st_ino):
                    raise OSError("The approvals directory changed while its markers were created")
            finally:
                os.close(directory)
    except (server.Refused, registry.RegistryError):
        raise
    except Exception as exc:
        # An error may have followed marker creation, including a partial claim.
        raise unconfirmed(request_id) from exc


def apply_operation(fields):
    drawing_id, preview_id = fields["drawing_id"], fields["preview_id"]
    server.require(registry.valid_id(drawing_id), "DRAWING_NOT_APPROVED", "Use an approved drawing ID.")
    with PREVIEW_LOCK:
        expire_previews(int(time.time()), time.monotonic())
        lease = PREVIEWS.get(preview_id)
    server.require(lease is not None and lease[1]["drawing_id"] == drawing_id,
                   "PREVIEW_STALE", "No matching unexpired preview exists in this MCP process.")
    generation, expected, drawing, deadline = lease
    require_capability(APPLY_METHOD, drawing_id)
    server.require(write_context(drawing_id) == (generation, drawing), "PREVIEW_STALE",
                   "The drawing or its approval differs from the preview.")
    request_id = uuid.uuid4().hex
    with PREVIEW_LOCK:
        server.require(time.time() < expected["expires_at_unix"] and time.monotonic() < deadline,
                       "PREVIEW_STALE", "The preview lease expired before approval could be consumed.")
        claim_write_approval(expected, request_id)
    try:
        _, data = read_request(APPLY_METHOD, fields, request_id)
    except server.Refused as exc:
        if exc.code in APPLY_REFUSALS:
            raise
        raise unconfirmed(request_id) from exc
    except Exception as exc:
        raise unconfirmed(request_id) from exc
    try:
        server.require(set(data) == APPLY_FIELDS and data["source"] == "autocad_objectarx"
                       and data["drawing_id"] == drawing_id and data["document_token"] == expected["document_token"]
                       and type(data["revision"]) is int and expected["revision"] < data["revision"] < 2**64
                       and data["operation"] == expected["operation"] and matches(HANDLE, data["handle"])
                       and data["type"] == expected["result_type"] and data["layer"] == expected["result_layer"]
                       and ("handle" not in expected["arguments"] or data["handle"] == expected["arguments"]["handle"])
                       and data["saved"] is False and write_context(drawing_id) == (generation, drawing),
                       BAD_REPLY, "Native commit proof or the unsaved drawing baseline differs.")
    except Exception as exc:
        raise unconfirmed(request_id) from exc
    return live_result(data, request_id)


# Refusals whose native contract establishes that no mutation occurred.
APPLY_REFUSALS = {
    "ACTIVE_DRAWING_MISMATCH", "APPROVAL_CONSUMED", "APPROVAL_MISMATCH", "APPROVAL_REQUIRED",
    "CURSOR_STALE", "DOCUMENT_STALE", "DRAWING_BUSY", "DRAWING_IDENTITY_CHANGED",
    "DRAWING_NOT_APPROVED", "DRAWING_NOT_WRITABLE", "DRAWING_OPEN_NOT_VERIFIED", "DRAWING_STATE_UNAVAILABLE",
    "ENTITY_NOT_EDITABLE", "ENTITY_NOT_FOUND", "ENTITY_OUTSIDE_MODEL", "INVALID_GEOMETRY",
    "INVALID_REGISTRY", "LAYER_NOT_USABLE", "MAIN_THREAD_REQUIRED", "MODEL_SPACE_UNAVAILABLE",
    "NO_ACTIVE_DRAWING", "PREVIEW_STALE", "REGISTRY_UNAVAILABLE", "TRANSACTION_FAILED",
    "UNSAFE_DRAWING_FILE", "UNSAFE_DRAWING_STATE", "WRITE_CYCLE_PENDING",
}


def unconfirmed(request_id):
    return server.Refused("WRITE_RESULT_UNCONFIRMED",
                          f"ObjectARX request {request_id} could not be confirmed. Do not retry.", request_id)
