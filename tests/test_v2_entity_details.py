"""Offline contract tests. No AutoCAD application or runtime DWG is used."""
import json
import math
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import ezdxf
from ezdxf.math import OCS, Vec3

from test_v1_baseline import FRAME_BYTES, REQUEST_ID, ROOT, TARGET, client, exchange, frame, server, transport

DOC = "b" * 32
SESSION = "a" * 32
CAPS = {"protocol": 2, "max_frame_bytes": 4096,
        "methods": ["v2.capabilities", "v2.list_entities", "v2.get_entity", "v2.list_layers"]}
COMMON = {"drawing_id": "legacy", "path": TARGET, "source": "autocad_objectarx",
          "document_token": DOC, "revision": 4}
NORMAL = [0, 0.6, 0.8]


def cursor(mask, owner, position):
    return f"{SESSION}.{DOC}.4.1234.{mask}.{owner}.{position}." + "c" * 64


def entity(kind, geometry, error=None):
    return COMMON | {"space": "Model", "model_owner_handle": "1", "entity": {
        "handle": "A", "owner_handle": "1", "type": kind, "layer": "中文",
        "geometry": geometry, "geometry_error": error}}


def layer(handle, mode=None):
    statuses = {f"is_{flag}": flag == mode for flag in ("off", "locked", "frozen", "dependent")}
    return {"handle": handle, "name": f"中文-{handle}", "linetype": "Continuous",
            "color_aci": 2, "true_color": None, "usable_for_write": mode is None, **statuses}


class V2Details(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.object(server, "native", client.native))
        self.wire = self.enterContext(patch.object(transport, "exchange_native"))
        self.snapshot = self.enterContext(patch.object(server, "snapshot",
                                        side_effect=AssertionError("Snapshot fallback")))

    def send(self, data, capabilities=CAPS):
        def response(request):
            result = capabilities if request["method"] == "v2.capabilities" else data
            packet = {"id": request["id"], "success": "error" not in result, "data": result}
            received, reply = exchange(request, frame(packet))
            self.assertEqual(request, received)
            return reply
        self.wire.side_effect = response

    def call(self, tool="get_entity", **args):
        arguments = {"drawing_id": "legacy"}
        if tool == "get_entity":
            arguments["handle"] = "000a"
        return server.execute(tool, arguments | args, live=True, write=False)

    def refused(self, code, tool="get_entity", **args):
        with self.assertRaises(server.Refused) as error:
            self.call(tool, **args)
        self.assertEqual(error.exception.code, code)

    def test_handle_and_line(self):
        data = entity("LINE", {"start_wcs":[0,0,0],"end_wcs":[3,4,12],"length":13,
                               "normal_wcs":NORMAL,"thickness":0})
        self.send(data)
        result = self.call()
        self.assertEqual(result["entity"], data["entity"])
        self.assertEqual(result["source"],"autocad_live")
        self.assertEqual(self.wire.call_args.args[0]["method"],"v2.get_entity")
        self.assertEqual(self.wire.call_args.args[0]["params"]["handle"],"A")
        for handle in ("0","zz","-1","0123456789abcdef0","A\n"):
            with self.subTest(handle=handle):
                self.refused("INVALID_ARGUMENT",handle=handle)
        self.refused("INVALID_ARGUMENT", drawing_id="../other")

    def test_missing_erased_wrong_owner_and_unsupported(self):
        cases = {"missing": "ENTITY_NOT_FOUND", "erased": "ENTITY_NOT_FOUND",
                 "paper_space": "ENTITY_OUTSIDE_MODEL", "nested_block": "ENTITY_OUTSIDE_MODEL",
                 "different_drawing": "ACTIVE_DRAWING_MISMATCH"}
        for scenario, code in cases.items():
            with self.subTest(scenario=scenario):
                self.send({"error":code})
                self.refused(code)
        self.send(entity("TEXT",None,"UNSUPPORTED_ENTITY_TYPE"))
        self.assertIsNone(self.call()["entity"]["geometry"])
        invalid = entity("TEXT",None,"UNSUPPORTED_ENTITY_TYPE")
        invalid["entity"]["owner_handle"] = "2"
        self.send(invalid)
        self.refused("BAD_NATIVE_RESPONSE")

    def test_circle_arc_and_insert_semantics(self):
        common={"center_wcs":[1,2,3],"radius":4,"normal_wcs":NORMAL,"thickness":0}
        samples={"CIRCLE":common, "ARC":common|{"start_rad_ocs":5.5,"end_rad_ocs":.5,"sweep_rad":1.2831853071795862},
                 "INSERT":{"block_name":"*U1","insertion_wcs":[1,2,3],"normal_wcs":NORMAL,"scale_xyz":[-2,3,4],
                           "rotation_rad_ocs":.5,"is_xref":False,"is_dynamic":True,
                           "block_to_wcs":[[1,0,0,1],[0,1,0,2],[0,0,1,3],[0,0,0,1]]}}
        for kind, geometry in samples.items():
            with self.subTest(kind=kind):
                self.send(entity(kind,geometry))
                self.assertEqual(self.call()["entity"]["geometry"],geometry)
        self.send(entity("CIRCLE",common|{"radius":0}))
        self.refused("BAD_NATIVE_RESPONSE")

    def test_dxf_arc_and_block_reference_offline_geometry_oracle(self):
        doc = ezdxf.new()
        block = doc.blocks.new("P2_TEST", base_point=(1, 2, 0))
        block.add_line((1, 2), (4, 5))
        model = doc.modelspace()
        arc = model.add_arc((2, 3, 4), 5, 315, 30, dxfattribs={"extrusion": NORMAL})
        ocs = arc.ocs()
        start, end = map(math.radians, (arc.dxf.start_angle, arc.dxf.end_angle))
        geometry = {"center_wcs": list(ocs.to_wcs(arc.dxf.center)), "radius": 5,
                    "normal_wcs": NORMAL, "thickness": 0, "start_rad_ocs": start,
                    "end_rad_ocs": end, "sweep_rad": (end-start) % math.tau}
        self.assertAlmostEqual(geometry["sweep_rad"], math.radians(75))
        self.send(entity("ARC", geometry))
        self.assertEqual(self.call()["entity"]["geometry"], geometry)

        ref = model.add_blockref("P2_TEST", (4, 7, 2), dxfattribs={
            "extrusion": NORMAL, "xscale": -2, "yscale": 3, "zscale": 4, "rotation": 30})
        matrix = ref.matrix44()
        columns = [matrix.get_row(i) for i in range(4)]
        transform = [list(row) for row in zip(*columns)]
        insertion = list(ref.ocs().to_wcs(ref.dxf.insert))
        for actual, expected in zip(matrix.transform(Vec3((1, 2, 0))), insertion):
            self.assertAlmostEqual(actual, expected)
        geometry = {"block_name": block.name, "insertion_wcs": insertion, "normal_wcs": NORMAL,
                    "scale_xyz": [-2, 3, 4], "rotation_rad_ocs": math.radians(30),
                    "is_xref": False, "is_dynamic": False, "block_to_wcs": transform}
        self.send(entity("INSERT", geometry))
        self.assertEqual(self.call()["entity"]["geometry"], geometry)

    def test_polyline_pages_tilt_and_bulge(self):
        wcs = list(OCS(NORMAL).to_wcs((1, 2, 3)))
        for actual, expected in zip(wcs, (-1, .2, 3.6)):
            self.assertAlmostEqual(actual, expected)
        vertex={"xy_ocs":[1,2],"point_wcs":wcs,"bulge":.5,"start_width":1,"end_width":2}
        geometry={"closed":True,"elevation":3,"normal_wcs":NORMAL,"thickness":0,
                  "constant_width":None,"vertex_count":3,"vertex_offset":0,
                  "vertices":[vertex,vertex],"next_cursor":cursor(33,"A","2")}
        self.send(entity("LWPOLYLINE",geometry))
        self.assertEqual(self.call(vertex_limit=2)["entity"]["geometry"],geometry)
        second=entity("LWPOLYLINE",geometry|{"vertex_offset":2,"vertices":[vertex],"next_cursor":None})
        self.send(second)
        self.assertEqual(self.call(cursor=geometry["next_cursor"])["entity"]["geometry"]["vertex_offset"],2)
        self.send(second | {"revision": 5})
        self.refused("BAD_NATIVE_RESPONSE",cursor=geometry["next_cursor"])
        self.send(second | {"document_token": "d" * 32})
        self.refused("BAD_NATIVE_RESPONSE",cursor=geometry["next_cursor"])
        self.send(entity("LWPOLYLINE", geometry | {
            "vertex_offset":2, "vertices":[], "vertex_count":2, "next_cursor":None}))
        self.refused("BAD_NATIVE_RESPONSE",cursor=geometry["next_cursor"])
        self.refused("INVALID_CURSOR",cursor=cursor(33,"B","2"))

    def test_layers_status_order_and_pagination(self):
        rgb = layer("2", "frozen") | {"color_aci": None, "true_color": [0, 128, 255]}
        rows=[layer("1","off"),rgb,layer("3","locked"),layer("A","dependent")]
        c=cursor(32,"C","A")
        self.send(COMMON|{"layer_table_handle":"C","layers":rows,"next_cursor":c})
        self.assertEqual(self.call("list_layers",limit=4)["layers"],rows)
        self.send(COMMON|{"layer_table_handle":"C","layers":[layer("10")],"next_cursor":None})
        self.assertEqual(self.call("list_layers",cursor=c)["layers"],[layer("10")])
        self.send(COMMON|{"layer_table_handle":"C","layers":[layer("1")],"next_cursor":None})
        self.refused("BAD_NATIVE_RESPONSE","list_layers",cursor=c)
        self.send(COMMON|{"layer_table_handle":"C","layers":[layer("10","locked")|{"usable_for_write":True}],"next_cursor":None})
        self.refused("BAD_NATIVE_RESPONSE","list_layers",cursor=c)
        self.send(COMMON|{"layer_table_handle":"C","layers":[],"next_cursor":None})
        self.refused("BAD_NATIVE_RESPONSE","list_layers",cursor=c)

    def test_old_bundle_and_invalid_page_do_not_fallback(self):
        self.send({},CAPS | {"methods":["v2.capabilities","v2.list_entities"]})
        self.refused("NATIVE_METHOD_UNAVAILABLE")
        self.refused("NATIVE_METHOD_UNAVAILABLE","list_layers")
        self.snapshot.assert_not_called()


NATIVE_DRIVER = r"""
#include "wire.h"
#include <cassert>
#include <iostream>
#include <iterator>
using namespace write_bridge;

NSDictionary* detail(NSString*, NSDictionary* args) {
    NSString* handle = args[@"handle"];
    if ([handle isEqual:@"FFE"] || [handle isEqual:@"FFF"]) {
        constexpr NSUInteger emptyEnvelopeWithLf = 75; // {"id":…,"success":true,"data":{"pad":""}} plus LF
        NSUInteger length = kMaxFrame - emptyEnvelopeWithLf + [handle isEqual:@"FFF"];
        return @{@"pad":[@"" stringByPaddingToLength:length withString:@"x" startingAtIndex:0]};
    }
    return @{@"handle":args[@"handle"]};
}

NSDictionary* layers(NSString*, NSDictionary* args) {
    return @{@"limit":args[@"limit"]};
}

void checkPages() {
    NSString* request = @"0123456789abcdef0123456789abcdef";
    LiveScope scope{newLiveToken(), 9, @"A", kVertexCursor};
    LiveCursor session;
    NSString* token = session.make(scope, @"2", 100);
    NSString* position = nil;
    assert(!session.resume(token, scope, 101, &position) && [position isEqual:@"2"]);
    LiveScope wrongEntity{scope.document, 9, @"B", kVertexCursor};
    assert([session.resume(token, wrongEntity, 101, &position) isEqual:@"INVALID_CURSOR"]);
    LiveScope wrongRevision{scope.document, 10, @"A", kVertexCursor};
    assert([session.resume(token, wrongRevision, 101, &position) isEqual:@"CURSOR_STALE"]);
    LiveScope wrongDocument{newLiveToken(), 9, @"A", kVertexCursor};
    assert([session.resume(token, wrongDocument, 101, &position) isEqual:@"CURSOR_STALE"]);
    LiveScope wrongTool{scope.document, 9, @"A", kLayerCursor};
    assert([session.resume(token, wrongTool, 101, &position) isEqual:@"INVALID_CURSOR"]);
    NSString* label = [@"中文" stringByPaddingToLength:240 withString:@"測" startingAtIndex:0];
    for (unsigned mask : {kLayerCursor, kVertexCursor}) {
        scope.filter = mask;
        NSUInteger offset = 0, previous = 0;
        unsigned pages = 0;
        while (offset < 25) {
            ++pages;
            NSMutableDictionary* payload = liveIdentity(scope);
            auto* answer = detailPage(request, payload, payload, @"rows", offset, 25, 100,
                [&](NSUInteger i) -> NSDictionary* { return @{@"index":@(i), @"layer":label}; },
                [&](NSUInteger i, NSDictionary*) {
                    return session.make(scope, [NSString stringWithFormat:@"%lX", (unsigned long)i+1], 100);
                });
            assert(!answer[@"error"]);
            NSData* packed = [NSJSONSerialization dataWithJSONObject:@{@"id":request, @"success":@YES, @"data":answer} options:0 error:nil];
            assert(packed.length + 1 <= kMaxFrame);
            auto* rows = (NSArray*)answer[@"rows"];
            for (NSDictionary* row in rows) assert([row[@"index"] unsignedIntegerValue] == offset++);
            assert(offset > previous);
            previous = offset;
            if (offset == 25) assert(answer[@"next_cursor"] == NSNull.null);
            else {
                assert(!session.resume(answer[@"next_cursor"], scope, 101, &position));
                assert(std::strtoul(position.UTF8String, nullptr, 16) == offset);
            }
        }
        assert(pages > 3);
    }
    auto* payload = liveIdentity(scope);
    auto* oversize = detailPage(request, payload, payload, @"rows", 0, 2, 2,
        [&](NSUInteger) -> NSDictionary* {
            return @{@"name":[label stringByPaddingToLength:5000 withString:@"測" startingAtIndex:0]};
        }, [](NSUInteger, NSDictionary*) -> NSString* { return @"cursor"; });
    assert([oversize[@"error"] isEqual:@"ITEM_TOO_LARGE"]);
}

int main(int argc, const char** argv) {
    @autoreleasepool {
        if (argc == 3) {
            ApprovedDrawing approved;
            NSString* error = verifyApproved(@(argv[1]), @(argv[2]), approved);
            std::cout << (error ?: approved.generation).UTF8String;
            return 0;
        }
        if (argc > 1) { checkPages(); return 0; }
        std::string buffer((std::istreambuf_iterator<char>(std::cin)), std::istreambuf_iterator<char>());
        std::cout << reply(buffer, nullptr, nullptr, nullptr, detail, layers);
    }
}
"""


class P2NativeWire(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = Path(cls.enterClassContext(tempfile.TemporaryDirectory()))
        driver = directory / "driver.mm"
        driver.write_text(NATIVE_DRIVER, encoding="utf-8")
        cls.driver = directory / "native-wire"
        native = ROOT / "src/objectarx"
        subprocess.run(["xcrun", "clang++", "-std=c++17", "-fobjc-arc", "-framework", "Foundation",
                        "-I", str(native), str(native / "wire.mm"), str(driver), "-o", str(cls.driver)],
                       capture_output=True, check=True, timeout=60)

    def invoke(self, body):
        result = subprocess.run([self.driver], input=body, check=True, capture_output=True, timeout=5)
        return json.loads(result.stdout)

    def test_native_new_methods_scope_and_frame_boundaries(self):
        request = {"id": REQUEST_ID, "method": "v2.get_entity", "params": {"drawing_id": "legacy", "handle": "A"}}
        body = frame(request)
        for size in (FRAME_BYTES, FRAME_BYTES+1):
            payload = body[:-1] + b" " * (size - len(body)) + b"\n"
            response = self.invoke(payload)
            self.assertEqual(response["id"], REQUEST_ID)
            self.assertEqual(response["data"], {"handle":"A"} if size == FRAME_BYTES else {"error":"FRAME_TOO_LARGE"})
        for args in ({"handle":"0"}, {"handle":"G"}, {"handle":"a"}, {"vertex_limit":True},
                     {"path":TARGET}, {"drawing_id":"../other"}):
            self.assertEqual(self.invoke(frame(request | {"params": request["params"] | args}))["data"],
                             {"error":"INVALID_ARGUMENT"})
        self.assertEqual(self.invoke(frame(request | {"method":"v2.capabilities","params":{}}))["data"],CAPS)
        layers = {"id": REQUEST_ID, "method":"v2.list_layers","params":{"drawing_id":"legacy","limit":20}}
        self.assertEqual(self.invoke(frame(layers))["data"],{"limit":20})
        self.assertEqual(self.invoke(frame(layers | {"params": {"drawing_id":"legacy","limit":101}}))["data"],
                         {"error":"INVALID_ARGUMENT"})

    def test_native_registry_matches_python_and_rejects_unsafe_copy(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            (root / "drawings").mkdir(mode=0o700)
            copy = root / "drawings" / "first.dwg"
            copy.write_bytes(b"AC1032fixture")
            copy.chmod(0o600)
            stamp = transport.registry.inspect_copy(root, "first")
            second = root / "drawings" / "x-2.dwg"
            second.write_bytes(copy.read_bytes())
            second.chmod(0o600)
            catalogue = root / "approved-drawings.json"
            catalogue.write_bytes(transport.registry.canonical([
                {"drawing_id": path.stem, "device": str(path.stat().st_dev), "inode": str(path.stat().st_ino),
                 "sha256": stamp.sha256, "writes_allowed": False} for path in (copy, second)
            ]))
            catalogue.chmod(0o600)
            def check(drawing_id):
                return subprocess.check_output([self.driver, root, drawing_id], text=True, timeout=5)
            self.assertEqual(check("first"), transport.registry.snapshot(root).generation)
            self.assertEqual(check("unknown"), "DRAWING_NOT_APPROVED")
            copy.chmod(0o644)
            self.assertEqual(check("first"), "UNSAFE_DRAWING_FILE")
            copy.chmod(0o600)
            copy.write_bytes(b"AC1032new drawing")
            self.assertEqual(check("first"), "DRAWING_IDENTITY_CHANGED")
            copy.unlink()
            copy.symlink_to(second)
            self.assertEqual(check("first"), "UNSAFE_DRAWING_FILE")

    def test_native_long_pages_unicode_budget_and_signed_identity(self):
        subprocess.run([self.driver, "pages"], check=True, timeout=5)

    def test_native_detail_response_boundary(self):
        request = {"id": REQUEST_ID, "method": "v2.get_entity", "params": {"drawing_id": "legacy", "handle": "FFE"}}
        result = subprocess.run([self.driver], input=frame(request), check=True, capture_output=True, timeout=5)
        self.assertEqual(len(result.stdout), FRAME_BYTES)
        self.assertTrue(json.loads(result.stdout)["success"])
        request["params"]["handle"] = "FFF"
        self.assertEqual(self.invoke(frame(request))["data"], {"error": "RESPONSE_TOO_LARGE"})
