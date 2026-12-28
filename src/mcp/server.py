"""Shared MCP tools, snapshot reading, and one-use write authorization."""
import asyncio
import re
from collections import Counter
from contextlib import redirect_stdout
import hashlib
import io
import json
import math
import os
from pathlib import Path
import stat
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parent
PROJECT = ROOT.parents[1]
RUNTIME = PROJECT / "runtime"
TARGET = RUNTIME / "Approved_Line.dwg"
SNAPSHOT = PROJECT / "examples/Baseline.dxf"
SNAPSHOT_SHA = "d0ff990ded28f44cf0ebfdb27e3e7eb3f89deb5ff20c85cc9f2725a77439acd9"
PARSER_ROOT = ROOT
KINDS = ("LINE", "INSERT", "VIEWPORT")
POINT = {"type": "array", "minItems": 3, "maxItems": 3,
         "items": {"type": "number", "minimum": -1e9, "maximum": 1e9}}
SOURCE = {"enum": ["live", "snapshot"], "default": "live"}
LAYOUT = {"type": "string", "minLength": 1, "maxLength": 128, "default": "Model"}
LIVE_TYPES = ("LINE", "LWPOLYLINE", "CIRCLE", "ARC", "INSERT")


def schema(properties, required=()):
    return {"type": "object", "properties": properties, "required": list(required),
            "additionalProperties": False}


PAGE_LIMIT = {"type": "integer", "minimum": 1, "maximum": 100}
CURSOR_INPUT = {"type": "string", "minLength": 1, "maxLength": 256}

DRAWING_INPUT = {"type": "string", "pattern": r"^[a-z0-9][a-z0-9-]{0,47}$"}
TOKEN_INPUT = {"type":"string", "minLength":32, "maxLength":32, "pattern":r"^[0-9a-f]{32}$"}
LINE_INPUT = schema({"layer": {"type": "string", "minLength": 1, "maxLength": 255},
                     "start_wcs": POINT, "end_wcs": POINT}, ("layer", "start_wcs", "end_wcs"))

LAYER_INPUT = LINE_INPUT["properties"]["layer"]
CREATE_TYPES = {"create_line": "LINE", "create_circle": "CIRCLE", "create_lwpolyline": "LWPOLYLINE"}
EDIT_HANDLE = {"type": "string", "pattern": "^[1-9A-Fa-f][0-9A-Fa-f]{0,15}$"}
OPERATION_INPUTS = {
    "move_entity": schema({"handle": EDIT_HANDLE, "delta_wcs": POINT}, ("handle", "delta_wcs")),
    "set_entity_layer": schema({"handle": EDIT_HANDLE, "layer": LAYER_INPUT}, ("handle", "layer")),
    "create_line": LINE_INPUT,
    "create_circle": schema({"layer": LAYER_INPUT, "center_wcs": POINT,
                             "radius": {"type": "number", "minimum": 1e-8, "maximum": 1e9}},
                            ("layer", "center_wcs", "radius")),
    "create_lwpolyline": schema({"layer": LAYER_INPUT, "closed": {"type": "boolean"},
                                 "vertices_wcs": {"type": "array", "items": POINT, "minItems": 2, "maxItems": 24}},
                                ("layer", "vertices_wcs", "closed")),
}
PREVIEW_INPUT = schema({"drawing_id": DRAWING_INPUT, "operation": {"enum": list(OPERATION_INPUTS)},
                        "arguments": {"type": "object"}}, ("drawing_id", "operation", "arguments"))
PREVIEW_INPUT["oneOf"] = [{"properties": {"operation": {"const": op}, "arguments": spec}}
                          for op, spec in OPERATION_INPUTS.items()]

SCHEMAS = {
    "get_drawing_info": schema({"source": SOURCE, "drawing_id": DRAWING_INPUT, "document_token": TOKEN_INPUT}),
    "list_entities": schema({"source": SOURCE, "layout": LAYOUT,
                             "offset": {"type": "integer", "minimum": 0, "maximum": 100000},
                             "limit": {"type": "integer", "minimum": 1, "maximum": 100},
                             "drawing_id": DRAWING_INPUT, "document_token": TOKEN_INPUT,
                             "types": {"type": "array", "minItems": 1, "maxItems": 5,
                                       "uniqueItems": True, "items": {"enum": list(LIVE_TYPES)}},
                             "cursor": {"type": "string", "minLength": 1, "maxLength": 256}}),
    "get_entity": schema({"drawing_id": DRAWING_INPUT, "document_token": TOKEN_INPUT, "handle": {"type": "string"},
                          "vertex_limit": PAGE_LIMIT, "cursor": CURSOR_INPUT}, ("drawing_id", "handle")),
    "list_layers": schema({"drawing_id": DRAWING_INPUT, "document_token": TOKEN_INPUT, "limit": PAGE_LIMIT,
                           "cursor": CURSOR_INPUT}, ("drawing_id",)),
    "list_approved_drawings": schema({"limit": PAGE_LIMIT, "cursor": CURSOR_INPUT}),
    "select_drawing": schema({"drawing_id": DRAWING_INPUT}, ("drawing_id",)),
    "preview_operation": PREVIEW_INPUT,
    "apply_operation": schema({"drawing_id": DRAWING_INPUT, "preview_id": TOKEN_INPUT}, ("drawing_id", "preview_id")),
    "draw_line": schema({"target_dwg": {"type": "string"}, "space": {"const": "Model"},
                         "start_wcs": POINT, "end_wcs": POINT, "layer": {"const": "0"}},
                        ("target_dwg", "space", "start_wcs", "end_wcs", "layer")),
}

DESCRIPTIONS = {
    "get_drawing_info": "Read the current allowlisted AutoCAD drawing, or explicitly select the fixed DXF snapshot.",
    "list_entities": "Page through live Model Space summaries using next_cursor, or use layout and offset for the fixed DXF snapshot.",
    "get_entity": "Read geometry for one live Model Space handle. Use next_cursor for polyline vertices.",
    "list_layers": "List the live drawing's layers in ascending handle order.",
    "list_approved_drawings": "List operator-registered private DWG copies by ID.",
    "select_drawing": "Verify an already open approved DWG and return its live document identity.",
    "preview_operation": "Read the active approved drawing and preview one Model Space entity for operator review.",
    "apply_operation": "Apply the previewed Model Space change with a separate one-use operator approval.",
    "draw_line": "Add one unsaved WCS LINE to the isolated active DWG only with separately issued one-use approval.",
}


class Refused(Exception):
    def __init__(self, code, message, request_id=None):
        super().__init__(message)
        self.code = code
        self.request_id = request_id


def require(condition, code, message):
    if not condition:
        raise Refused(code, message)


def normalized_geometry(operation, arguments, code="INVALID_GEOMETRY"):
    require(operation in OPERATION_INPUTS and isinstance(arguments, dict)
            and set(arguments) == set(OPERATION_INPUTS[operation]["required"]), code, "Unexpected operation fields.")

    def xy(point):
        require(isinstance(point, list) and len(point) == 3 and
                all(type(v) in (int, float) and abs(v) <= 1e9 for v in point) and point[2] == 0,
                code, "Expected bounded finite WCS XY points.")
        return [float(v) if v else 0.0 for v in point]

    if operation not in CREATE_TYPES:
        handle = arguments["handle"]
        require(isinstance(handle, str) and re.fullmatch(EDIT_HANDLE["pattern"], handle), code, "Invalid Handle.")
        if operation == "move_entity":
            delta = xy(arguments["delta_wcs"])
            require(math.hypot(*delta) >= 1e-8, code, "A nonzero WCS translation is required.")
            return {"handle": handle.upper(), "delta_wcs": delta}

    layer = arguments["layer"]
    require(isinstance(layer, str) and 0 < len(layer) <= 255
            and all(ord(c) >= 32 and ord(c) != 127 and not 0xD800 <= ord(c) <= 0xDFFF for c in layer),
            code, "A valid layer name is required.")

    if operation == "set_entity_layer":
        return {"handle": handle.upper(), "layer": layer}
    if operation == "create_circle":
        center, radius = xy(arguments["center_wcs"]), arguments["radius"]
        require(type(radius) in (int, float) and 1e-8 <= radius <= 1e9
                and all(radius <= 1e9 - abs(v) and abs(v) <= 1e9 - radius for v in center[:2]),
                code, "Circle exceeds the permitted XY bounds.")
        return {"layer": layer, "center_wcs": center, "radius": float(radius)}
    if operation == "create_line":
        start, end = xy(arguments["start_wcs"]), xy(arguments["end_wcs"])
        require(math.dist(start, end) >= 1e-8, code, "LINE endpoints must be distinct.")
        return {"layer": layer, "start_wcs": start, "end_wcs": end}
    vertices, closed = arguments["vertices_wcs"], arguments["closed"]
    require(type(closed) is bool and isinstance(vertices, list) and (3 if closed else 2) <= len(vertices) <= 24,
            code, "Invalid vertex count or closure flag.")
    points = [xy(v) for v in vertices]
    require(all(math.dist(a, b) >= 1e-8 for a, b in zip(points, points[1:]))
            and points[0] != points[-1] and (not closed or math.dist(points[0], points[-1]) >= 1e-8),
            code, "Short segment or repeated closing point.")
    return {"layer": layer, "vertices_wcs": points, "closed": closed}


def read_regular(path, limit, private=False):
    require(all(not p.is_symlink() for p in (path, *path.parents)), "INVALID_FILE", "Symlink refused.")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_size <= limit, "INVALID_FILE", "Invalid file type or size.")
        if private:
            require(info.st_uid == os.getuid() and info.st_nlink == 1 and stat.S_IMODE(info.st_mode) == 0o600,
                    "INVALID_FILE", "Private, singly linked 0600 file required.")
        data = stream.read(limit + 1)
        current = path.lstat()
        require((info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
                == (current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns, current.st_ctime_ns)
                and len(data) == info.st_size, "INVALID_FILE", "File changed during read.")
    return data


def snapshot(tool, layout, offset, limit):
    if str(PARSER_ROOT) not in sys.path:
        sys.path.insert(0, str(PARSER_ROOT))
    import ezdxf
    from readonly_dxf.loader import decode_dxf
    from readonly_dxf.models import SourceInfo
    from readonly_dxf.parser import DrawingParser

    raw = read_regular(SNAPSHOT, 8 * 1024 * 1024)
    require(hashlib.sha256(raw).hexdigest() == SNAPSHOT_SHA, "SNAPSHOT_CHANGED", "Snapshot digest differs.")
    doc = ezdxf.read(io.StringIO(decode_dxf(raw), newline=None))
    origin = {"source": "dxf_snapshot", "live": False, "path": str(SNAPSHOT), "sha256": SNAPSHOT_SHA}
    if tool == "get_drawing_info":
        info = DrawingParser(doc, SourceInfo(str(SNAPSHOT), len(raw), SNAPSHOT.stat().st_mtime_ns,
                                             SNAPSHOT_SHA)).get_drawing_info()
        return origin | {"name": SNAPSHOT.name, "model_space": info["model_space"],
                         "dxf_version": info["dxf_version"], "insunits": info["units"]["insunits"]}
    require(layout in doc.layout_names(), "LAYOUT_NOT_FOUND", "Exact layout name not found.")
    supported = [entity for entity in doc.layout(layout) if entity.dxftype() in KINDS]
    rows = []
    for entity in supported[offset:offset + limit]:
        dxf = entity.dxf
        kind = entity.dxftype()
        row = {"type": kind, "handle": dxf.handle, "layer": dxf.layer, "layout": layout}
        if kind == "LINE":
            row.update(start_wcs=list(dxf.start), end_wcs=list(dxf.end))
        elif kind == "INSERT":
            row.update(name=dxf.name, insertion_ocs=list(dxf.insert),
                       scale=[dxf.xscale, dxf.yscale, dxf.zscale], rotation=dxf.rotation)
        else:
            row.update(center_wcs=list(dxf.center), width=dxf.width, height=dxf.height,
                       viewport_id=dxf.id, view_center_dcs=list(dxf.view_center_point), view_height=dxf.view_height)
        rows.append(row)
    return origin | {"layout": layout, "offset": offset, "limit": limit, "total": len(supported), "entities": rows}


def private_write(path, data):
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600), "w",
                   encoding="utf-8") as stream:
        stream.write(data)


def consume_approval(arguments, request_id):
    ticket = RUNTIME / "write-approval.json"
    try:
        approval = json.loads(read_regular(ticket, 8192, private=True))
    except FileNotFoundError as exc:
        raise Refused("APPROVAL_REQUIRED", "An operator-issued one-use approval is required.") from exc
    require(isinstance(approval, dict) and set(approval) == {"operation", "arguments", "expires_at_unix", "dwg_sha256"}
            and approval["operation"] == "draw_line" and approval["arguments"] == arguments
            and type(approval["expires_at_unix"]) is int and time.time() < approval["expires_at_unix"],
            "APPROVAL_MISMATCH", "Approval does not bind this request, or has expired.")
    raw = read_regular(TARGET, 32 * 1024 * 1024, private=True)
    require(raw.startswith(b"AC1032") and hashlib.sha256(raw).hexdigest() == approval["dwg_sha256"],
            "TARGET_CHANGED", "DWG signature or digest differs from the approval.")
    try:
        private_write(RUNTIME / "write-approval.consumed", request_id + "\n")
    except FileExistsError as exc:
        raise Refused("APPROVAL_CONSUMED", "The approval has already been consumed.") from exc


def native(tool, arguments):
    raise Refused("LIVE_DISABLED", "Start the ObjectARX Socket client to read the active DWG.")


def execute(tool, arguments, live, write):
    from jsonschema import ValidationError, validate

    require(tool in SCHEMAS, "UNKNOWN_TOOL", "Tool is outside the allowlist.")
    try:
        validate(arguments, SCHEMAS[tool])
    except ValidationError as exc:
        raise Refused("INVALID_ARGUMENT", "Arguments do not match the tool schema.") from exc
    if tool == "draw_line":
        require(arguments["target_dwg"] == str(TARGET), "TARGET_NOT_ALLOWED", "DWG is not the isolated approved target.")
        points = arguments["start_wcs"], arguments["end_wcs"]
        require(all(type(n) in (int, float) and math.isfinite(n) and abs(n) <= 1e9
                    for point in points for n in point)
                and math.dist(*points) >= 1e-8,
                "INVALID_GEOMETRY", "Finite, distinct WCS endpoints are required.")
        require(live and write, "WRITE_DISABLED", "DWG writing is disabled in this candidate launch.")
        return native(tool, arguments)
    if tool == "apply_operation":
        require(live and write, "WRITE_DISABLED", "DWG writing is disabled in this candidate launch.")
        return native(tool, arguments)
    if tool == "preview_operation":
        require(live, "LIVE_DISABLED", "Live AutoCAD requires the separately authorized launch.")
        return native(tool, arguments | {"arguments": normalized_geometry(arguments["operation"], arguments["arguments"])})
    if "drawing_id" in arguments:
        require(re.fullmatch(DRAWING_INPUT["pattern"], arguments["drawing_id"]),
                "INVALID_ARGUMENT", "Invalid drawing ID.")
    if tool in {"get_entity", "list_layers", "select_drawing", "list_approved_drawings"}:
        require(live, "LIVE_DISABLED", "Live AutoCAD requires the separately authorized launch.")
        fields = dict(arguments)
        if tool == "get_entity":
            handle = fields["handle"]
            require(re.fullmatch(r"[0-9A-Fa-f]{1,16}", handle) and int(handle, 16) != 0,
                    "INVALID_ARGUMENT", "Handle must be a nonzero hexadecimal value of at most 16 digits.")
            fields["handle"] = format(int(handle, 16), "X")
            if "vertex_limit" in fields:
                fields["vertex_limit"] = int(fields["vertex_limit"])
        elif tool in {"list_layers", "list_approved_drawings"}:
            fields["limit"] = int(fields.get("limit", 20))
        return native(tool, fields)
    layout = arguments.get("layout", "Model")
    offset, limit = int(arguments.get("offset", 0)), int(arguments.get("limit", 20))
    require(all(ord(char) >= 32 and ord(char) != 127 for char in layout), "INVALID_ARGUMENT", "Invalid layout name.")
    if arguments.get("source", "live") == "snapshot":
        require(not arguments.keys() & {"drawing_id", "types", "cursor", "document_token"}, "INVALID_ARGUMENT",
                "Drawing ID, type filters and cursors apply only to live Model Space.")
        return snapshot(tool, layout, offset, limit)
    require(live, "LIVE_DISABLED", "Live AutoCAD requires the separately authorized launch.")
    if tool == "list_entities":
        require(layout == "Model", "UNSUPPORTED_LAYOUT", "Live enumeration supports only Model Space.")
        require(offset == 0 and not {"offset", "cursor"} <= arguments.keys(), "INVALID_ARGUMENT",
                "Use offset 0 for the first live page or use a cursor with no offset.")
        fields = {"drawing_id": arguments.get("drawing_id", "legacy"), "limit": limit}
        if "types" in arguments:
            fields["types"] = sorted(arguments["types"])
        for key in ("cursor", "document_token"):
            if key in arguments:
                fields[key] = arguments[key]
        return native(tool, fields)
    if "drawing_id" in arguments:
        return native(tool, {k: arguments[k] for k in ("drawing_id", "document_token") if k in arguments})
    require("document_token" not in arguments, "INVALID_ARGUMENT", "A document token requires a drawing ID.")
    return native(tool, {"layout": layout, "offset": offset, "limit": limit})


async def serve(live, write):
    with redirect_stdout(sys.stderr):
        from mcp import types
        from mcp.server import Server
        from mcp.server.stdio import stdio_server

    async def list_tools(ctx, params):
        return types.ListToolsResult(tools=[
            types.Tool(name=name, description=DESCRIPTIONS[name], input_schema=definition,
                       annotations=types.ToolAnnotations(read_only_hint=name not in {"draw_line", "apply_operation"},
                                                         open_world_hint=False))
            for name, definition in SCHEMAS.items()
        ])

    async def call_tool(ctx, params):
        is_error = True
        try:
            value = await asyncio.to_thread(execute, params.name, params.arguments or {}, live, write)
            is_error = False
        except Refused as exc:
            value = {"code": exc.code, "message": str(exc)}
            if exc.request_id is not None:
                value["request_id"] = exc.request_id
        except (OSError, ValueError, TypeError, subprocess.TimeoutExpired) as exc:
            print(f"AutoCAD MCP tool error: {type(exc).__name__}: {exc}", file=sys.stderr)
            value = {"code": "OPERATION_ERROR", "message": "Operation could not be verified. Check server stderr."}
        return types.CallToolResult(content=[types.TextContent(type="text", text=json.dumps(value, ensure_ascii=False))],
                                    is_error=is_error)

    server = Server("autocad-mvp", version="0.1.0", on_list_tools=list_tools, on_call_tool=call_tool,
                    get_tool_input_schema=SCHEMAS.get)
    async with stdio_server() as (reader, writer):
        await server.run(reader, writer, server.create_initialization_options())
