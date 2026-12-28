"""Exercise write dispatch and approval files without loading AutoCAD."""
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

from test_v1_baseline import FRAME_BYTES, REQUEST_ID, ROOT, frame


DRAWING = "line-test"
PREVIEW = "a" * 32
ARGS = {"layer": "測試", "start_wcs": [0, 1, 0], "end_wcs": [10.5, 20, 0]}
DRIVER = r"""
#include "wire.h"
#include <iostream>
#include <iterator>
using namespace write_bridge;

static NSDictionary* preview(NSString*, NSDictionary* fields) { return fields; }
static NSDictionary* apply(NSString*, NSDictionary* fields) { return fields; }

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        std::string raw((std::istreambuf_iterator<char>(std::cin)), std::istreambuf_iterator<char>());
        if (argc > 1) {
            NSString* runtime = [NSString stringWithUTF8String:argv[1]];
            if (argc == 3 && std::string(argv[2]) == "cycle") {
                auto* error = checkNativeWriteCycle(runtime, @"line-test");
                std::cout << (error ? error.UTF8String : "OK");
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "registry") {
                ApprovedDrawing drawing;
                auto* error = verifyApproved(runtime, @"line-test", drawing);
                if (error) std::cout << error.UTF8String;
                else std::cout << (drawing.writesAllowed ? '1' : '0') << drawing.sha256.UTF8String;
                return 0;
            }
            NSData* bytes = [NSData dataWithBytes:raw.data() length:raw.size()];
            NSDictionary* data = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
            auto* error = checkWriteApproval(runtime, data, @"0123456789abcdef0123456789abcdef", argc == 3);
            std::cout << (error ? error.UTF8String : "OK");
        } else {
            std::cout << reply(raw, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, preview, apply);
        }
    }
}
"""


class NativeWriteWire(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = Path(cls.enterClassContext(tempfile.TemporaryDirectory()))
        source = directory / "driver.mm"
        source.write_text(DRIVER, encoding="utf-8")
        cls.driver = directory / "driver"
        native = ROOT / "src/objectarx"
        result = subprocess.run(
            ["xcrun", "clang++", "-std=c++17", "-fobjc-arc", "-framework", "Foundation",
             "-I", str(native), str(native / "wire.mm"), str(source), "-o", str(cls.driver)],
            capture_output=True, text=True, timeout=60,
        )
        if result.returncode:
            raise AssertionError(result.stderr)

    def invoke(self, payload, *args):
        return subprocess.check_output([self.driver, *args], input=payload, timeout=5)

    def request(self, method, fields):
        return {"id": REQUEST_ID, "method": "v2." + method, "params": fields}

    def test_write_methods_validate_closed_arguments_before_dispatch(self):
        params = {"drawing_id": DRAWING, "operation": "create_line", "arguments": ARGS}
        request = self.request("preview_operation", params)
        self.assertEqual(json.loads(self.invoke(frame(request)))["data"], params)
        for altered in ({"layer": True}, {"start_wcs": [False, 1, 0]}, {"end_wcs": [1e10, 0, 0]},
                        {"end_wcs": [1, 1, 1]}, {"end_wcs": [0, 1, 0]}, {"end_wcs": [1e-9, 1, 0]},
                        {"space": "Model"}):
            with self.subTest(altered=altered):
                body = frame(request | {"params": params | {"arguments": ARGS | altered}})
                self.assertEqual(json.loads(self.invoke(body))["data"], {"error": "INVALID_ARGUMENT"})
        duplicate = frame(request).replace(b'"operation":', b'"operation":"delete","operation":')
        self.assertFalse(json.loads(self.invoke(duplicate))["success"])
        trailing_comma = frame(request).replace(b']}', b'],}')
        self.assertFalse(json.loads(self.invoke(trailing_comma))["success"])
        apply = self.request("apply_operation", {"drawing_id": DRAWING, "preview_id": PREVIEW})
        body = frame(apply)
        self.assertEqual(json.loads(self.invoke(body))["data"], apply["params"])
        for size in (FRAME_BYTES, FRAME_BYTES + 1):
            with self.subTest(size=size):
                response = json.loads(self.invoke(body[:-1] + b" " * (size - len(body)) + b"\n"))
                self.assertEqual(response["id"], REQUEST_ID)
                self.assertEqual(response["success"], size == FRAME_BYTES)
        caps = json.loads(self.invoke(frame(self.request("capabilities", {}))))
        self.assertIn("v2.preview_operation", caps["data"]["methods"])
        self.assertIn("v2.apply_operation", caps["data"]["methods"])

    @staticmethod
    def private_file(path, data):
        path.touch(mode=0o600)
        path.write_bytes(data)

    def test_native_planar_geometry_edits_and_ticket_binding(self):
        circle = {"layer": "圓", "center_wcs": [1, 0, 0], "radius": 2.5}
        poly = {"layer": "線", "vertices_wcs": [[i, i%2, 0] for i in range(24)], "closed": True}
        for op, args, changed, invalid in (
            ("move_entity", {"handle": "AF", "delta_wcs": [1,2,0]}, {"delta_wcs": [1,3,0]},
             [{"delta_wcs": v} for v in ([0,0,0], [1,1,1], [1e-9,0,0], [True,0,0], [1e10,0,0])] +
             [{"handle": "0"}, {"handle": "ZZ"}, {"layer": "0"}]),
            ("set_entity_layer", {"handle":"B9", "layer":"測試"}, {"layer":"0"},
             [{"layer": ""}, {"layer": True}, {"handle": "01"}, {"handle": "B9", "space":"Paper"}]),
            ("create_circle", circle, {"radius": 2}, [{"radius": n} for n in (0, True, 1e-9, 1e9)] +
             [{"center_wcs": [0, 0, 1]}, {"normal": [0, 0, 1]}]),
            ("create_lwpolyline", poly, {"closed": False}, [
                {"closed": 1}, {"vertices_wcs": poly["vertices_wcs"][:2]},
                {"vertices_wcs": poly["vertices_wcs"] + [[25, 0, 0]]},
                {"vertices_wcs": [[0,0,0], [1,0,0], [0,0,0]]},
                {"vertices_wcs": [[0,0,0], [1e-9,0,0], [2,0,0]]},
                {"vertices_wcs": [[0,0,0], [1,0,1], [2,0,0]]}])):
            params = {"operation": op, "drawing_id": DRAWING, "arguments": args}
            for update in [{}, changed] + invalid:
                fields = params | {"arguments": args | update}
                response = json.loads(self.invoke(frame(self.request("preview_operation", fields))))
                self.assertEqual(response["data"], {"error": "INVALID_ARGUMENT"} if update in invalid else fields)
            with tempfile.TemporaryDirectory() as directory:
                runtime = Path(directory).resolve()
                approvals = runtime / "approvals"
                approvals.mkdir(mode=0o700)
                for name in (PREVIEW + ".consumed", DRAWING + ".pending"):
                    self.private_file(approvals / name, (REQUEST_ID + "\n").encode())
                ticket = approvals / (PREVIEW + ".json")
                match = params | {"preview_id": PREVIEW, "document_token": "b"*32, "revision": 7,
                                  "dwg_sha256": "c"*64, "expires_at_unix": int(time.time())+120}
                payload = json.dumps(match).encode()
                self.private_file(ticket, json.dumps(match | {"arguments": args | changed}).encode())
                self.assertEqual(self.invoke(payload, runtime, "claim"), b"APPROVAL_MISMATCH")
                self.private_file(ticket, payload)
                self.assertEqual(self.invoke(payload, runtime, "claim"), b"OK")
                self.assertEqual(self.invoke(payload, runtime, "claim"), b"APPROVAL_CONSUMED")

    def test_native_claim_requires_ticket_and_both_markers_and_refuses_replay(self):
        with tempfile.TemporaryDirectory() as directory:
            runtime = Path(directory).resolve()
            approvals = runtime / "approvals"
            approvals.mkdir(mode=0o700)
            ticket = approvals / (PREVIEW + ".json")
            match = {"drawing_id": DRAWING, "preview_id": PREVIEW, "document_token": "b" * 32,
                     "dwg_sha256": "c" * 64, "revision": 7, "operation": "create_line", "arguments": ARGS,
                     "expires_at_unix": int(time.time()) + 120}
            payload = json.dumps(match).encode()
            self.assertEqual(self.invoke(payload, runtime), b"APPROVAL_REQUIRED")
            self.private_file(ticket, payload)
            self.assertEqual(self.invoke(payload, runtime), b"APPROVAL_MISMATCH")
            marker = (REQUEST_ID + "\n").encode()
            self.private_file(approvals / (PREVIEW + ".consumed"), marker)
            self.private_file(approvals / (DRAWING + ".pending"), marker)
            cases = (
                payload.replace(b'"revision": 7', b'"revision": 6'),
                payload.replace(b'"revision": 7', br'"revision": 6, "revi\u0073ion": 7'),
                payload.replace(b'"revision": 7', b'"revision": 7.0'),
                payload[:-1] + b",}",
                json.dumps(match | {"expires_at_unix": int(time.time()) - 1}).encode(),
                json.dumps(match | {"arguments": ARGS | {"layer": "0"}}).encode(),
            )
            for invalid in cases:
                with self.subTest(invalid=invalid):
                    self.private_file(ticket, invalid)
                    self.assertEqual(self.invoke(payload, runtime, "claim"), b"APPROVAL_MISMATCH")
            self.private_file(ticket, payload)
            self.assertEqual(self.invoke(payload, runtime, "claim"), b"OK")
            for file in (approvals / (PREVIEW + ".native-attempt"), approvals / (DRAWING + ".native-pending")):
                self.assertEqual(file.stat().st_mode & 0o7777, 0o600)
                self.assertEqual(file.read_bytes(), marker)
            self.assertEqual(self.invoke(payload, runtime, "claim"), b"APPROVAL_CONSUMED")

    def test_cycle_detection_is_conservative_and_survives_process_restart(self):
        with tempfile.TemporaryDirectory() as directory:
            runtime = Path(directory).resolve()
            self.assertEqual(self.invoke(b"", runtime, "cycle"), b"OK")
            approvals = runtime / "approvals"
            approvals.mkdir(mode=0o700)
            for suffix in (".pending", ".native-pending"):
                marker = approvals / (DRAWING + suffix)
                marker.symlink_to("missing")
                self.assertEqual(self.invoke(b"", runtime, "cycle"), b"WRITE_CYCLE_PENDING")
                marker.unlink()

    def test_registry_permits_only_boolean_write_authorization(self):
        with tempfile.TemporaryDirectory() as directory:
            runtime = Path(directory).resolve()
            copies = runtime / "drawings"
            copies.mkdir(mode=0o700)
            dwg = copies / (DRAWING + ".dwg")
            self.private_file(dwg, b"AC1032drawing")
            sha = hashlib.sha256(dwg.read_bytes()).hexdigest()
            row = {"drawing_id": DRAWING, "sha256": sha, "device": str(dwg.stat().st_dev),
                   "inode": str(dwg.stat().st_ino)}
            for flag, expected in ((True, b"1" + sha.encode()), (False, b"0" + sha.encode()),
                                   (1, b"INVALID_REGISTRY"), ("true", b"INVALID_REGISTRY")):
                with self.subTest(flag=flag):
                    registry = {"version": 1, "drawings": [row | {"writes_allowed": flag}]}
                    content = json.dumps(registry, sort_keys=True, separators=(",", ":")) + "\n"
                    self.private_file(runtime / "approved-drawings.json", content.encode())
                    self.assertEqual(self.invoke(b"", runtime, "registry"), expected)
