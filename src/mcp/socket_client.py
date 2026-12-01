"""Single approved write transport using the unchanged Python MCP server and socket exchange."""
import argparse
import asyncio
import importlib.util
import json
from pathlib import Path
import re
import sys
import uuid

ROOT = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("existing_socket_transport", ROOT / "socket_transport.py")
transport = importlib.util.module_from_spec(spec)
spec.loader.exec_module(transport)
server = transport.server
TARGET = server.TARGET


def approved_arguments():
    return {"target_dwg": str(TARGET), "space": "Model", "layer": "0",
            "start_wcs": [0, 0, 0], "end_wcs": [100, 0, 0]}


def native(tool, arguments):
    if tool in {"get_drawing_info", "list_entities", "get_entity", "list_layers"}:
        return transport.native(tool, arguments)
    server.require(tool == "draw_line", "NATIVE_METHOD_UNAVAILABLE", "Only the fixed LINE is supported.")
    server.require(arguments.get("target_dwg") == str(TARGET), "TARGET_NOT_ALLOWED", "Wrong write target.")
    server.require(arguments == approved_arguments(), "GEOMETRY_NOT_ALLOWED", "Only the approved LINE is supported.")
    request_id = uuid.uuid4().hex
    server.consume_approval(arguments, request_id)
    params = {key: value for key, value in arguments.items() if key != "target_dwg"}
    request = {"id": request_id, "method": tool, "params": {"path": str(TARGET), **params}}
    print("OBJECTARX_REQUEST " + json.dumps(request), file=sys.stderr, flush=True)
    try:
        reply = transport.exchange_native(request)
    except server.Refused as exc:
        raise server.Refused("WRITE_RESULT_UNCONFIRMED", f"Request {request_id}: {exc} Do not retry.") from exc
    print("OBJECTARX_RESPONSE " + json.dumps(reply, ensure_ascii=False), file=sys.stderr, flush=True)
    data = reply["data"]
    if not reply["success"]:
        raise server.Refused("AUTOCAD_REFUSED", f"Request {request_id}: {data.get('error', 'native failure')}. Do not retry.")
    expected = {key: value for key, value in approved_arguments().items() if key != "target_dwg"}
    server.require(data.get("path") == str(TARGET) and all(data.get(k) == v for k,v in expected.items())
                   and data.get("saved") is False and data.get("source") == "autocad_objectarx"
                   and isinstance(data.get("handle"), str) and re.fullmatch(r"[1-9A-F][0-9A-F]{0,15}", data["handle"]),
                   "WRITE_RESULT_UNCONFIRMED", f"Request {request_id}: native LINE proof is invalid. Do not retry.")
    return data | {"request_id": request_id, "source": "autocad_live", "native_source": data["source"], "live": True}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", required=True)
    parser.add_argument("--enable-write", action="store_true")
    args = parser.parse_args()
    server.native = native
    asyncio.run(server.serve(live=True, write=args.enable_write))
