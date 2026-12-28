"""Offline MCP write lifecycle against private fixtures and the socket framing seam."""
from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import stat
import tempfile
import time
import unittest
from unittest.mock import patch

from test_v1_baseline import LINE_ARGUMENTS, client, exchange, frame, server, transport


DRAWING_ID = "p3-copy"
DOCUMENT = "d" * 32
PREVIEW = "c" * 32
LINE = {"layer": "0", "start_wcs": [3, 4, -0.0], "end_wcs": [6, 8, 0]}
INPUT = {"drawing_id": DRAWING_ID, "operation": "create_line", "arguments": LINE}
APPLY = {"drawing_id": DRAWING_ID, "preview_id": PREVIEW}
METHODS = ["v2.capabilities", "v2.select_drawing", "v2.preview_operation", "v2.apply_operation"]
TICKET_FIELDS = {"preview_id", "drawing_id", "document_token", "revision",
                 "dwg_sha256", "operation", "arguments", "expires_at_unix"}


class SafeWrite(unittest.TestCase):
    creation = INPUT

    def setUp(self):
        self.runtime = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.approvals = self.runtime / "approvals"
        self.approvals.mkdir(mode=0o700)
        drawings = self.runtime / "drawings"
        drawings.mkdir(mode=0o700)
        self.dwg = drawings / f"{DRAWING_ID}.dwg"
        self.payload = b"AC1032 private offline fixture"
        self.dwg.write_bytes(self.payload)
        self.dwg.chmod(0o600)
        identity = self.dwg.stat()
        self.entry = {"drawing_id": DRAWING_ID, "writes_allowed": True,
                      "sha256": hashlib.sha256(self.payload).hexdigest(),
                      "device": str(identity.st_dev), "inode": str(identity.st_ino)}
        self.write_registry()
        self.enterContext(patch.object(transport, "RUNTIME", self.runtime))
        self.enterContext(patch.object(transport, "PREVIEWS", {}))
        self.enterContext(patch.object(server, "native", client.native))
        self.calls = []
        self.capabilities = METHODS
        self.preview_error = None
        self.apply_error = None
        self.result_changes = {}
        self.apply_timeout = False
        self.apply_exception = None
        self.reply_id = None
        self.preview_id = PREVIEW
        self.enterContext(patch.object(transport, "exchange_native", side_effect=self.peer))

    def write_registry(self):
        path = self.runtime / "approved-drawings.json"
        path.write_bytes(transport.registry.canonical([self.entry]))
        path.chmod(0o600)

    def preview_data(self):
        return {"source": "autocad_objectarx", "drawing_id": DRAWING_ID, "document_token": DOCUMENT,
                "revision": 4, "dwg_sha256": self.entry["sha256"],
                "registry_generation": transport.registry.snapshot(self.runtime).generation,
                "model_owner_handle": "1", "preview_id": self.preview_id,
                "expires_at_unix": int(time.time()) + 240, "operation": "create_line",
                "arguments": LINE, "before": None,
                "after": {"type": "LINE", "length": 5, **LINE},
                "required_write_permission": True, "valid": True}

    def peer(self, request):
        method = request["method"]
        self.calls.append(request)
        if method == "v2.capabilities":
            data = {"protocol": 2, "max_frame_bytes": 4096, "methods": self.capabilities}
        elif method == "v2.preview_operation":
            self.assertEqual(request["params"], self.creation)
            data = {"error": self.preview_error} if self.preview_error else self.preview_data()
        elif method == "v2.apply_operation":
            self.assertEqual(request["params"], APPLY)
            for file in (f"{DRAWING_ID}.pending", f"{PREVIEW}.consumed"):
                marker = self.approvals / file
                self.assertEqual(marker.read_text(), request["id"] + "\n")
                self.assertEqual(stat.S_IMODE(marker.stat().st_mode), 0o600)
            if self.apply_timeout:
                raise TimeoutError("offline socket timeout")
            if self.apply_exception:
                raise self.apply_exception
            data = ({"error": self.apply_error} if self.apply_error else
                    ({"source": "autocad_objectarx", "drawing_id": DRAWING_ID,
                      "document_token": DOCUMENT, "revision": 8, "operation": "create_line",
                      "handle": "E3E", "type": "LINE", "layer": "0", "saved": False} | self.result_changes))
        else:
            self.fail(f"Unexpected method {method}")
        wire_id = self.reply_id if method == "v2.apply_operation" and self.reply_id else request["id"]
        outgoing, response = exchange(request, frame({"id": wire_id, "success": "error" not in data, "data": data}))
        self.assertEqual(outgoing, request)
        return response

    def execute(self, tool, args, write=True):
        return server.execute(tool, args, live=True, write=write)

    def refused(self, code, tool, args, write=True):
        with self.assertRaises(server.Refused) as found:
            self.execute(tool, args, write)
        self.assertEqual(found.exception.code, code)
        return found.exception

    def preview(self):
        return self.execute("preview_operation", INPUT, write=False)

    def apply(self):
        return self.execute("apply_operation", APPLY)

    def ticket(self, preview, updates=None):
        ticket = {k: deepcopy(preview[k]) for k in TICKET_FIELDS}
        ticket.update(updates or {})
        path = self.approvals / f"{PREVIEW}.json"
        path.write_text(json.dumps(ticket), encoding="utf-8")
        path.chmod(0o600)
        return path

    def assert_no_apply(self):
        self.assertFalse(any(req["method"] == "v2.apply_operation" for req in self.calls))
        self.assertFalse((self.approvals / f"{PREVIEW}.consumed").exists())

    def test_preview_in_read_only_launch_uses_native_without_mutating_files(self):
        result = self.preview()
        self.assertEqual((result["preview_id"], result["after"]["length"]), (PREVIEW, 5))
        self.assertEqual(result["dwg_sha256"], self.entry["sha256"])
        self.assertEqual(result["source"], "autocad_live")
        self.assertEqual(self.dwg.read_bytes(), self.payload)
        self.assertEqual(list(self.approvals.iterdir()), [])
        self.refused("WRITE_DISABLED", "apply_operation", APPLY, write=False)
        self.refused("WRITE_DISABLED", "draw_line", LINE_ARGUMENTS, write=False)
        self.assert_no_apply()

    def test_preview_rejects_geometry_and_open_schema(self):
        for fields in ({"space": "Paper"}, {"start_wcs": [True, 4, 0]}, {"end_wcs": [1e20, 4, 0]}):
            with self.subTest(fields=fields):
                self.refused("INVALID_ARGUMENT", "preview_operation", INPUT | {"arguments": LINE | fields})
        for fields in ({"end_wcs": [3, 4, 0]}, {"end_wcs": [3, 4, 1]}, {"end_wcs": [float("nan"), 4, 0]}):
            with self.subTest(fields=fields):
                self.refused("INVALID_GEOMETRY", "preview_operation", INPUT | {"arguments": LINE | fields})
        self.assertEqual(self.calls, [])

    def test_creation_geometry_boundaries(self):
        circle = {"center_wcs": [0, 0, 0], "layer": "測試", "radius": 1e9}
        poly = {"layer": "0", "closed": False, "vertices_wcs": [[0, 0, 0], [1e-8, 0, 0]]}
        normalize = server.normalized_geometry
        for radius in (1e-8, 1e9):
            self.assertEqual(normalize("create_circle", circle | {"radius": radius})["radius"], radius)
        self.assertEqual(normalize("create_lwpolyline", poly), poly)
        for radius in (True, 0, -1, 1e-9, 1e9+1, float("nan"), float("inf")):
            with self.assertRaises(server.Refused):
                normalize("create_circle", circle | {"radius": radius})
        for center in ([1, 0, 0], [0, -1, 0], [0, 0, 1], [True, 0, 0]):
            with self.assertRaises(server.Refused):
                normalize("create_circle", circle | {"center_wcs": center})
        for change in ({"closed": 1}, {"closed": True}, {"bulge": 1},
                       {"vertices_wcs": [[x, 0, 0] for x in range(25)]},
                       {"vertices_wcs": [[0, 0, 0], [1, 1, 1]]},
                       {"vertices_wcs": [[0, 0, 0], [1e-9, 0, 0]]},
                       {"closed": True, "vertices_wcs": [[0, 0, 0], [1, 1, 0], [1e-9, 0, 0]]}):
            with self.assertRaises(server.Refused):
                normalize("create_lwpolyline", poly | change)
        self.refused("INVALID_ARGUMENT", "preview_operation", INPUT | {"operation": "create_circle"})
        self.assertFalse(self.calls)

    def check_creation(self, op, kind, args, altered):
        self.creation = INPUT | {"operation": op, "arguments": args}
        data = self.preview_data() | {"operation": op, "arguments": args, "after": {"type": kind, **args}}
        with patch.object(self, "preview_data", return_value=data | {"after": data["after"] | altered}):
            self.refused("BAD_NATIVE_RESPONSE", "preview_operation", self.creation)
        with patch.object(self, "preview_data", return_value=data):
            preview = self.execute("preview_operation", self.creation, write=False)
        self.ticket(preview, {"arguments": args | altered})
        self.refused("APPROVAL_MISMATCH", "apply_operation", APPLY)
        self.assert_no_apply()
        self.ticket(preview)
        self.result_changes = {"operation": op, "type": kind, "layer": args["layer"]}
        self.assertEqual(self.apply()["type"], kind)
        self.refused("APPROVAL_CONSUMED", "apply_operation", APPLY)
        self.assertEqual(sum(r["method"] == "v2.apply_operation" for r in self.calls), 1)

    def test_circle_approval_and_apply(self):
        self.check_creation("create_circle", "CIRCLE", {"layer": "圓", "center_wcs": [1, 2, 0],
                                                       "radius": 2.5}, {"radius": 3})

    def test_polyline_approval_and_apply(self):
        self.check_creation("create_lwpolyline", "LWPOLYLINE",
                            {"layer": "0", "closed": True, "vertices_wcs": [[i, i%2, 0] for i in range(24)]},
                            {"closed": False})

    def edit_data(self, kind="LINE", op="move_entity"):
        args = {"handle": "AF"} | ({"delta_wcs": [10, -3, 0]} if op == "move_entity" else {"layer": "輪廓"})
        self.creation = {"operation": op, "drawing_id": DRAWING_ID, "arguments": args}
        props = {"normal_wcs": [0, 0, 1], "thickness": 0}
        points = [[1, 2, 0]]
        if kind in ("LINE", "LWPOLYLINE"):
            points.append([3, 4, 0])
            if kind == "LWPOLYLINE":
                props.update(closed=False, segments=[[0.5, 1, 2], [0, 0, 0]], elevation=0)
        else:
            props["radius"] = 5
            if kind == "ARC":
                props.update(start_rad_ocs=0, end_rad_ocs=1, sweep_rad=1)
        before = dict(type=kind, handle="AF", owner_handle="1", layer="0", layer_handle="10", points_wcs=points)
        after = deepcopy(before)
        if op == "move_entity":
            after["points_wcs"] = [[x+10, y-3, z] for x, y, z in points]
        else:
            after.update(layer="輪廓", layer_handle="20")
        return self.preview_data() | dict(operation=op, arguments=args, before=before | {"properties": props}, after=after)

    def edit_preview(self, data):
        with patch.object(self, "preview_data", return_value=data):
            return self.execute("preview_operation", self.creation, write=False)

    def test_edit_all_curves_and_reject_invalid_arguments(self):
        for op in ("move_entity", "set_entity_layer"):
            for kind in ("LINE", "CIRCLE", "ARC", "LWPOLYLINE"):
                with patch.object(transport, "PREVIEWS", {}):
                    data = self.edit_data(kind, op)
                    self.assertEqual(self.edit_preview(data)["after"], data["after"])
        for delta in ([0,0,0], [0,1,1], [1e-10,0,0], [True,1,0], [1e10,0,0], [float("nan"),0,0]):
            with self.assertRaises(server.Refused):
                server.normalized_geometry("move_entity", {"handle": "AF", "delta_wcs": delta})
        for handle in ("0", "001", "-1", "ABCX", "1"*17):
            self.refused("INVALID_ARGUMENT", "preview_operation", self.creation | {
                "arguments": {"handle": handle, "layer": "0"}})
        self.assertEqual(server.normalized_geometry("set_entity_layer", {"handle":"af", "layer":"0"})["handle"], "AF")

    def test_edit_rejects_wrong_identity_plane_and_unexpected_changes(self):
        for key, value in (("handle","B"), ("owner_handle","2"), ("type","INSERT"), ("layer","C"),
                           ("points_wcs",[[11,-1,0],[13,1,1]]), ("points_wcs",[[11,-1,0],[14,1,0]])):
            data = self.edit_data()
            data["after"][key] = value
            with patch.object(self, "preview_data", return_value=data):
                self.refused("BAD_NATIVE_RESPONSE", "preview_operation", self.creation)
        for kind, change in (("LINE", {"normal_wcs":[0,1,0]}), ("CIRCLE", {"radius":1e9}),
                             ("ARC", {"sweep_rad":0}), ("LWPOLYLINE", {"segments":[[0,0,0]]})):
            data = self.edit_data(kind)
            data["before"]["properties"].update(change)
            with patch.object(self, "preview_data", return_value=data):
                self.refused("BAD_NATIVE_RESPONSE", "preview_operation", self.creation)
        data = self.edit_data("ARC", "set_entity_layer")
        data["after"]["points_wcs"][0][0] += 1
        with patch.object(self, "preview_data", return_value=data):
            self.refused("BAD_NATIVE_RESPONSE", "preview_operation", self.creation)
        self.assert_no_apply()

    def test_edit_preview_rejects_out_of_bounds_and_same_layer(self):
        data = self.edit_data()
        data["before"]["points_wcs"][0][0] = 1e9
        data["after"]["points_wcs"][0][0] = 1e9 + 10
        with patch.object(self, "preview_data", return_value=data):
            self.refused("BAD_NATIVE_RESPONSE", "preview_operation", self.creation)
        data = self.edit_data("CIRCLE", "set_entity_layer")
        data["after"]["layer_handle"] = data["before"]["layer_handle"]
        with patch.object(self, "preview_data", return_value=data):
            self.refused("BAD_NATIVE_RESPONSE", "preview_operation", self.creation)
        self.assert_no_apply()

    def test_edit_stale_preview_and_cross_drawing_refused(self):
        self.ticket(self.edit_preview(self.edit_data("ARC", "set_entity_layer")))
        self.refused("PREVIEW_STALE", "apply_operation", APPLY | {"drawing_id": "other"})
        self.assert_no_apply()
        self.apply_error = "PREVIEW_STALE"
        self.refused("PREVIEW_STALE", "apply_operation", APPLY)
        self.refused("APPROVAL_CONSUMED", "apply_operation", APPLY)

    def test_edit_native_guard_refusals(self):
        for op in ("move_entity", "set_entity_layer"):
            self.edit_data(op=op)
            for code in ("ENTITY_OUTSIDE_MODEL", "ENTITY_NOT_EDITABLE", "ENTITY_NOT_FOUND", "LAYER_NOT_USABLE"):
                self.preview_error = code
                self.refused(code, "preview_operation", self.creation)
        self.assert_no_apply()

    def check_edit_commit(self, op, kind):
        data = self.edit_data(kind, op)
        preview = self.edit_preview(data)
        self.ticket(preview, {"arguments": data["arguments"] | {"handle":"B9"}})
        self.refused("APPROVAL_MISMATCH", "apply_operation", APPLY)
        self.assert_no_apply()
        self.ticket(preview)
        self.result_changes = dict(operation=op, type=kind, handle="AF", layer=data["after"]["layer"])
        self.assertEqual(self.apply()["handle"], "AF")
        self.refused("APPROVAL_CONSUMED", "apply_operation", APPLY)

    def test_move_commit(self):
        self.check_edit_commit("move_entity", "LWPOLYLINE")

    def test_layer_commit(self):
        self.check_edit_commit("set_entity_layer", "ARC")

    def test_edit_wrong_result_handle_unconfirmed(self):
        self.ticket(self.edit_preview(self.edit_data()))
        self.result_changes = dict(operation="move_entity", handle="A1")
        self.refused("WRITE_RESULT_UNCONFIRMED", "apply_operation", APPLY)
        self.refused("APPROVAL_CONSUMED", "apply_operation", APPLY)

    def test_move_transaction_abort(self):
        self.ticket(self.edit_preview(self.edit_data()))
        self.apply_error = "TRANSACTION_FAILED"
        self.refused("TRANSACTION_FAILED", "apply_operation", APPLY)
        self.refused("APPROVAL_CONSUMED", "apply_operation", APPLY)

    def test_layer_transaction_abort(self):
        self.ticket(self.edit_preview(self.edit_data("CIRCLE", "set_entity_layer")))
        self.apply_error = "TRANSACTION_FAILED"
        self.refused("TRANSACTION_FAILED", "apply_operation", APPLY)
        self.refused("APPROVAL_CONSUMED", "apply_operation", APPLY)

    def test_apply_requires_operator_approval(self):
        self.preview()
        self.refused("APPROVAL_REQUIRED", "apply_operation", APPLY)
        self.assert_no_apply()

    def test_symlink_ticket_cannot_authorize_write(self):
        ticket = self.ticket(self.preview())
        target = ticket.with_suffix(".bak")
        ticket.rename(target)
        ticket.symlink_to(target)
        self.refused("APPROVAL_MISMATCH", "apply_operation", APPLY)
        self.assert_no_apply()

    def test_failed_marker_sync_keeps_pending_and_prevents_dispatch(self):
        self.ticket(self.preview())
        with patch.object(transport.os, "fsync", side_effect=OSError("offline sync failure")):
            exc = self.refused("WRITE_RESULT_UNCONFIRMED", "apply_operation", APPLY)
        self.assert_no_apply()
        self.assertEqual((self.approvals / f"{DRAWING_ID}.pending").read_text(), exc.request_id + "\n")
        self.refused("WRITE_CYCLE_PENDING", "apply_operation", APPLY)

    def test_ticket_is_bound_to_preview_fields_and_deadline(self):
        preview = self.preview()
        for change in ({"drawing_id": "other"}, {"document_token": "e" * 32}, {"revision": 5},
                       {"dwg_sha256": "a" * 64}, {"operation": "create_circle"},
                       {"arguments": LINE | {"end_wcs": [7, 8, 0]}}, {"arguments": LINE | {"layer": "missing"}},
                       {"arguments": LINE | {"start_wcs": [True, 4, 0]}},
                       {"expires_at_unix": int(time.time()) - 1},
                       {"expires_at_unix": preview["expires_at_unix"] + 1}):
            with self.subTest(change=change):
                self.ticket(preview, change)
                self.refused("APPROVAL_MISMATCH", "apply_operation", APPLY)
        self.assert_no_apply()

    def test_registry_identity_changes_prevent_claim(self):
        self.ticket(self.preview())
        self.dwg.write_bytes(self.payload + b" changed")
        self.refused("DRAWING_IDENTITY_CHANGED", "apply_operation", APPLY)
        self.assert_no_apply()

    def test_registry_rejects_byte_identical_replacement_before_claim(self):
        self.ticket(self.preview())
        replacement = self.dwg.with_suffix(".tmp")
        replacement.write_bytes(self.payload)
        replacement.chmod(0o600)
        os.replace(replacement, self.dwg)
        self.refused("DRAWING_IDENTITY_CHANGED", "apply_operation", APPLY)
        self.assert_no_apply()

    def test_existing_drawing_marker_prevents_new_attempt(self):
        self.ticket(self.preview())
        (self.approvals / f"{DRAWING_ID}.pending").write_text("previous request\n")
        self.refused("WRITE_CYCLE_PENDING", "apply_operation", APPLY)
        self.assert_no_apply()

    def test_other_drawing_cannot_apply_a_valid_preview(self):
        self.ticket(self.preview())
        self.refused("PREVIEW_STALE", "apply_operation", APPLY | {"drawing_id": "another-copy"})
        self.assert_no_apply()

    def test_no_local_lease_after_restart(self):
        self.ticket(self.preview())
        with patch.object(transport, "PREVIEWS", {}):
            self.refused("PREVIEW_STALE", "apply_operation", APPLY)
        self.assert_no_apply()

    def test_preview_cache_refuses_the_thirty_third_active_preview(self):
        with patch.object(transport, "PREVIEWS", {}):
            for i in range(32):
                self.preview_id = f"{i:032x}"
                self.assertEqual(self.preview()["preview_id"], self.preview_id)
            self.preview_id = f"{32:032x}"
            self.refused("PREVIEW_LIMIT_EXCEEDED", "preview_operation", INPUT, write=False)
        self.assert_no_apply()

    def test_read_only_registry_entry_cannot_prepare_write(self):
        self.entry["writes_allowed"] = False
        self.write_registry()
        self.refused("WRITE_DISABLED", "preview_operation", INPUT, write=False)
        self.assert_no_apply()

    def test_bad_layer_or_wrong_active_context_cannot_preview(self):
        for code in ("LAYER_NOT_USABLE", "ACTIVE_DRAWING_MISMATCH"):
            with self.subTest(code=code):
                self.preview_error = code
                error = self.refused(code, "preview_operation", INPUT, write=False)
                self.assertEqual(error.request_id, self.calls[-1]["id"])
        self.assert_no_apply()

    def test_old_bundle_refuses_before_consumption(self):
        self.ticket(self.preview())
        self.capabilities = ["v2.capabilities", "v2.select_drawing", "v2.preview_operation"]
        self.refused("NATIVE_METHOD_UNAVAILABLE", "apply_operation", APPLY)
        self.assert_no_apply()

    def test_apply_returns_unsaved_handle_and_replay_cannot_dispatch(self):
        self.ticket(self.preview())
        result = self.apply()
        self.assertEqual((result["handle"], result["saved"]), ("E3E", False))
        self.assertEqual(result["request_id"], self.calls[-1]["id"])
        self.refused("APPROVAL_CONSUMED", "apply_operation", APPLY)
        self.assertEqual(sum(req["method"] == "v2.apply_operation" for req in self.calls), 1)

    def test_concurrent_calls_cannot_dispatch_same_preview_twice(self):
        self.ticket(self.preview())
        def attempt(_):
            try:
                return self.apply()["handle"]
            except server.Refused as exc:
                return exc.code
        with ThreadPoolExecutor(max_workers=2) as pool:
            self.assertCountEqual(pool.map(attempt, range(2)), ["E3E", "APPROVAL_CONSUMED"])
        self.assertEqual(sum(req["method"] == "v2.apply_operation" for req in self.calls), 1)

    def test_timeout_retains_markers_and_does_not_retry(self):
        self.ticket(self.preview())
        self.apply_timeout = True
        exc = self.refused("WRITE_RESULT_UNCONFIRMED", "apply_operation", APPLY)
        self.assertEqual(exc.request_id, self.calls[-1]["id"])
        self.refused("APPROVAL_CONSUMED", "apply_operation", APPLY)
        self.assertEqual(sum(req["method"] == "v2.apply_operation" for req in self.calls), 1)
        self.assertTrue((self.approvals / f"{DRAWING_ID}.pending").exists())

    def test_wrong_native_request_id_is_unconfirmed_after_dispatch(self):
        self.ticket(self.preview())
        self.reply_id = "a" * 32
        exc = self.refused("WRITE_RESULT_UNCONFIRMED", "apply_operation", APPLY)
        self.assertEqual(exc.request_id, self.calls[-1]["id"])
        self.assertTrue((self.approvals / f"{PREVIEW}.consumed").exists())

    def test_unexpected_dispatch_error_is_unconfirmed_after_consumption(self):
        self.ticket(self.preview())
        self.apply_exception = RuntimeError("offline unexpected transport failure")
        exc = self.refused("WRITE_RESULT_UNCONFIRMED", "apply_operation", APPLY)
        self.assertEqual(exc.request_id, self.calls[-1]["id"])
        self.assertTrue((self.approvals / f"{PREVIEW}.consumed").exists())

    def test_wrong_native_document_identity_cannot_report_success(self):
        self.ticket(self.preview())
        self.result_changes = {"document_token": "a" * 32}
        exc = self.refused("WRITE_RESULT_UNCONFIRMED", "apply_operation", APPLY)
        self.assertEqual(exc.request_id, self.calls[-1]["id"])
        self.assertTrue((self.approvals / f"{DRAWING_ID}.pending").exists())

    def test_unchanged_native_revision_cannot_report_success(self):
        self.ticket(self.preview())
        self.result_changes = {"revision": 4}
        exc = self.refused("WRITE_RESULT_UNCONFIRMED", "apply_operation", APPLY)
        self.assertEqual(exc.request_id, self.calls[-1]["id"])
        self.assertTrue((self.approvals / f"{DRAWING_ID}.pending").exists())

    def test_known_clean_transaction_failure_keeps_approval_consumed(self):
        self.ticket(self.preview())
        self.apply_error = "TRANSACTION_FAILED"
        exc = self.refused("TRANSACTION_FAILED", "apply_operation", APPLY)
        self.assertEqual(exc.request_id, self.calls[-1]["id"])
        self.refused("APPROVAL_CONSUMED", "apply_operation", APPLY)

    def test_native_rejects_document_generation_changed_after_preview(self):
        self.ticket(self.preview())
        self.apply_error = "DOCUMENT_STALE"
        exc = self.refused("DOCUMENT_STALE", "apply_operation", APPLY)
        self.assertEqual(exc.request_id, self.calls[-1]["id"])
        self.refused("APPROVAL_CONSUMED", "apply_operation", APPLY)

    def test_commit_or_unlock_failure_cannot_report_success(self):
        self.ticket(self.preview())
        self.apply_error = "WRITE_RESULT_UNCONFIRMED"
        exc = self.refused("WRITE_RESULT_UNCONFIRMED", "apply_operation", APPLY)
        self.assertEqual(exc.request_id, self.calls[-1]["id"])
        self.assertTrue((self.approvals / f"{DRAWING_ID}.pending").exists())
