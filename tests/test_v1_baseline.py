"""Offline v1 MCP and Socket regression tests. No AutoCAD process is used."""

from collections import Counter
from contextlib import redirect_stderr
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import socket
import tempfile
import unittest
from unittest.mock import patch
from uuid import UUID


ROOT = Path(__file__).resolve().parents[1]
TARGET = str(ROOT / "runtime" / "Approved_Line.dwg")
SNAPSHOT_SHA = "d0ff990ded28f44cf0ebfdb27e3e7eb3f89deb5ff20c85cc9f2725a77439acd9"
REQUEST_ID = "0123456789abcdef0123456789abcdef"
PAPER_LAYOUT = "ISO A1 布局"
FRAME_BYTES = 4096
LINE_ARGUMENTS = {
    "target_dwg": TARGET, "space": "Model", "layer": "0",
    "start_wcs": [0, 0, 0], "end_wcs": [100, 0, 0],
}

spec = importlib.util.spec_from_file_location("v1_socket_client", ROOT / "src/mcp/socket_client.py")
client = importlib.util.module_from_spec(spec)
spec.loader.exec_module(client)
transport = client.transport
server = client.server


def frame(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8") + b"\n"


def exchange(request, response_frame):
    """Run the production exchange against an anonymous, bounded socket peer."""
    connection, peer = socket.socketpair()
    with connection, peer:
        connection.settimeout(1)
        peer.settimeout(1)
        peer.sendall(response_frame)
        peer.shutdown(socket.SHUT_WR)
        result = transport.exchange(connection, request)
        with peer.makefile("rb") as reader:
            sent = reader.readline()
        return json.loads(sent), result


class V1McpBaseline(unittest.TestCase):
    def setUp(self):
        self.native_dispatch = self.enterContext(patch.object(server, "native", wraps=client.native))
        self.native_io = self.enterContext(patch.object(
            transport, "exchange_native", side_effect=AssertionError("Native Socket access is forbidden")
        ))
        self.approval = self.enterContext(patch.object(
            server, "consume_approval", side_effect=AssertionError("Approval consumption is forbidden")
        ))
        self.enterContext(patch.object(
            server, "private_write", side_effect=AssertionError("Approval marker creation is forbidden")
        ))

    def assert_refused(self, code, tool, arguments, *, live=True, write=False):
        with self.assertRaises(server.Refused) as error:
            server.execute(tool, arguments, live=live, write=write)
        self.assertEqual(error.exception.code, code)

    def test_closed_tool_schemas(self):
        fields = {
            "get_drawing_info": {"source", "drawing_id", "document_token"},
            "list_entities": {"source", "layout", "offset", "limit", "drawing_id", "types", "cursor", "document_token"},
            "draw_line": {"target_dwg", "space", "start_wcs", "end_wcs", "layer"},
        }
        self.assertEqual(set(server.SCHEMAS), set(fields) | {"get_entity", "list_layers", "list_approved_drawings",
                                                           "select_drawing", "preview_operation", "apply_operation"})
        self.assertEqual(client.approved_arguments(), LINE_ARGUMENTS)
        for tool, names in fields.items():
            with self.subTest(tool=tool):
                schema = server.SCHEMAS[tool]
                self.assertEqual(schema["type"], "object")
                self.assertEqual(set(schema["properties"]), names)
                self.assertEqual(set(schema["required"]), names if tool == "draw_line" else set())
                self.assertIs(schema["additionalProperties"], False)
        self.assert_refused("UNKNOWN_TOOL", "save_drawing", {})

    def test_unknown_fields_and_invalid_parameters_are_rejected(self):
        line = LINE_ARGUMENTS
        cases = (
            ("get_drawing_info", {"unexpected": True}),
            ("list_entities", {"unexpected": True}),
            ("draw_line", line | {"unexpected": True}),
            ("get_drawing_info", {"source": "invalid"}),
            ("list_entities", {"offset": -1}),
            ("list_entities", {"offset": 100001}),
            ("list_entities", {"limit": 0}),
            ("list_entities", {"limit": 101}),
            ("list_entities", {"limit": True}),
            ("list_entities", {"layout": ""}),
            ("list_entities", {"layout": "A" * 129}),
            ("draw_line", {}),
            ("draw_line", line | {"space": "Paper"}),
            ("draw_line", line | {"layer": "other"}),
            ("draw_line", line | {"start_wcs": [0, 0]}),
            ("draw_line", line | {"start_wcs": [True, 0, 0]}),
            ("draw_line", line | {"end_wcs": [1000000001, 0, 0]}),
        )
        for tool, arguments in cases:
            with self.subTest(tool=tool, arguments=arguments):
                self.assert_refused("INVALID_ARGUMENT", tool, arguments)
        self.assert_refused("INVALID_GEOMETRY", "draw_line", line | {"end_wcs": [0, 0, 0]})
        self.native_dispatch.assert_not_called()
        self.approval.assert_not_called()
        self.native_io.assert_not_called()

    def test_snapshot_digest_model_space_and_provenance(self):
        path = ROOT / "examples" / "Baseline.dxf"
        self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(), SNAPSHOT_SHA)
        info = server.execute("get_drawing_info", {"source": "snapshot"}, live=True, write=False)
        self.assertEqual((info["path"], info["sha256"]), (str(path), SNAPSHOT_SHA))
        self.assertEqual((info["dxf_version"], info["insunits"]), ("AC1032", 4))
        self.assertEqual(info["model_space"], {"entity_count": 0, "counts_by_type": {}})
        listing = server.execute("list_entities", {"source": "snapshot"}, live=False, write=False)
        self.assertEqual((listing["layout"], listing["total"], listing["entities"]), ("Model", 0, []))
        for result in (info, listing):
            self.assertEqual(result["source"], "dxf_snapshot")
            self.assertIs(result["live"], False)
            self.assertNotIn("native_source", result)
        self.native_io.assert_not_called()

    def test_snapshot_paper_space_types_and_offset(self):
        arguments = {"source": "snapshot", "layout": PAPER_LAYOUT}
        full = server.execute("list_entities", arguments, live=False, write=False)
        page = server.execute("list_entities", arguments | {"offset": 1, "limit": 2}, live=False, write=False)
        self.assertEqual(full["total"], 9)
        self.assertEqual(Counter(row["type"] for row in full["entities"]),
                         {"LINE": 6, "INSERT": 1, "VIEWPORT": 2})
        self.assertTrue(all(row["layout"] == PAPER_LAYOUT for row in full["entities"]))
        self.assertEqual(page["entities"], full["entities"][1:3])
        self.assertEqual((page["total"], page["offset"], page["limit"]), (9, 1, 2))
        self.assertIs(page["live"], False)

    def test_mock_live_metadata_matches_request_and_reports_provenance(self):
        native_data = {
            "path": TARGET,
            "name": "Approved_Line.dwg",
            "source": "autocad_objectarx",
            "layout": "Model",
            "insunits": 4,
            "model_space": {"entity_count": 3, "single_line": None},
        }

        def mock_exchange(request):
            self.assertEqual(request, {
                "id": REQUEST_ID, "method": "get_drawing_info", "params": {"path": TARGET},
            })
            reply = {"id": request["id"], "success": True, "data": native_data}
            sent, received = exchange(request, frame(reply))
            self.assertEqual(sent, request)
            return received

        self.native_io.side_effect = mock_exchange
        with patch.object(transport.uuid, "uuid4", return_value=UUID(hex=REQUEST_ID)), redirect_stderr(io.StringIO()):
            info = server.execute("get_drawing_info", {"source": "live"}, live=True, write=False)
        self.native_io.assert_called_once()
        self.assertEqual(info["request_id"], REQUEST_ID)
        self.assertEqual(info["source"], "autocad_live")
        self.assertEqual(info["native_source"], "autocad_objectarx")
        self.assertIs(info["live"], True)
        self.assertEqual(info["path"], TARGET)
        self.assertEqual(info["model_space"]["entity_count"], 3)

    def test_old_native_bundle_refuses_live_list_without_snapshot_fallback(self):
        def old_bridge(request):
            self.assertEqual(request["method"], "v2.capabilities")
            return {"id": request["id"], "success": False, "data": {"error": "METHOD_NOT_ALLOWED"}}

        self.native_io.side_effect = old_bridge
        with patch.object(server, "snapshot", side_effect=AssertionError("Unexpected snapshot fallback")):
            self.assert_refused("NATIVE_METHOD_UNAVAILABLE", "list_entities", {"source": "live"})
        self.native_io.assert_called_once()

    def test_read_only_launch_rejects_draw_line_before_dispatch(self):
        self.assert_refused("WRITE_DISABLED", "draw_line", LINE_ARGUMENTS)
        self.assert_refused("WRITE_DISABLED", "draw_line", LINE_ARGUMENTS, live=False, write=True)
        self.native_dispatch.assert_not_called()
        self.approval.assert_not_called()
        self.native_io.assert_not_called()

    def test_unapproved_target_rejected_before_dispatch(self):
        with tempfile.TemporaryDirectory() as directory:
            runtime = Path(directory).resolve()
            with patch.object(server, "RUNTIME", runtime):
                self.assert_refused("TARGET_NOT_ALLOWED", "draw_line",
                                    LINE_ARGUMENTS | {"target_dwg": str(runtime / "outside.dwg")})
            self.assertEqual(list(runtime.iterdir()), [])
        self.native_dispatch.assert_not_called()
        self.approval.assert_not_called()
        self.native_io.assert_not_called()


class V1SocketResponses(unittest.TestCase):
    request = {"id": REQUEST_ID, "method": "get_drawing_info", "params": {"path": TARGET}}
    reply = {"id": REQUEST_ID, "success": True, "data": {"layout": PAPER_LAYOUT}}

    def assert_bad_response(self, response_frame):
        with self.assertRaises(server.Refused) as error:
            exchange(self.request, response_frame)
        self.assertEqual(error.exception.code, "BAD_NATIVE_RESPONSE")

    def test_valid_json_response_and_request_id(self):
        sent, result = exchange(self.request, frame(self.reply))
        self.assertEqual(sent, self.request)
        self.assertEqual(result, self.reply)

    def test_accepts_4096_byte_response_including_lf(self):
        encoded = frame(self.reply)
        padded = encoded[:-1] + b" " * (FRAME_BYTES - len(encoded)) + b"\n"
        self.assertEqual(len(padded), FRAME_BYTES)
        self.assertEqual(exchange(self.request, padded)[1], self.reply)

    def test_rejects_response_over_4096_bytes(self):
        encoded = frame(self.reply)
        oversized = encoded[:-1] + b" " * (FRAME_BYTES + 1 - len(encoded)) + b"\n"
        self.assertEqual(len(oversized), FRAME_BYTES + 1)
        self.assert_bad_response(oversized)

    def test_rejects_mismatched_request_id(self):
        self.assert_bad_response(frame(self.reply | {"id": "f" * 32}))

    def test_rejects_invalid_json_and_utf8(self):
        for invalid in (b"not json\n", b'{"id":"\xff"}\n'):
            with self.subTest(response=invalid):
                self.assert_bad_response(invalid)

    def test_rejects_missing_lf(self):
        self.assert_bad_response(frame(self.reply)[:-1])

    def test_rejects_empty_response(self):
        self.assert_bad_response(b"")

    def test_rejects_incomplete_response(self):
        self.assert_bad_response(b'{"id":"0123456789abcdef')
        self.assert_bad_response(b'{"id":"0123456789abcdef\n')

    def test_rejects_missing_extra_or_mistyped_response_fields(self):
        for missing in self.reply:
            with self.subTest(missing=missing):
                self.assert_bad_response(frame({key: value for key, value in self.reply.items() if key != missing}))
        for overrides in ({"id": 123}, {"success": 1}, {"data": []}, {"extra": True}):
            with self.subTest(overrides=overrides):
                self.assert_bad_response(frame(self.reply | overrides))
