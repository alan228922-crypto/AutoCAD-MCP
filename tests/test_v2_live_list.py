"""Offline regression tests for P1-A. Native wire tests do not load ObjectARX."""
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stderr
from unittest.mock import MagicMock, patch

from test_v1_baseline import FRAME_BYTES, REQUEST_ID, ROOT, TARGET, client, exchange, frame, server, transport


SESSION = "a" * 32
DOCUMENT = "b" * 32
METHOD = "v2.list_entities"
CAPABILITIES = {"protocol": 2, "max_frame_bytes": 4096, "methods": ["v2.capabilities", METHOD]}


def cursor(position="10", *, session=SESSION, document=DOCUMENT, revision=4, mask=0):
    return f"{session}.{document}.{revision}.1234.{mask}.1.{position}." + "c" * 64


def page(*handles, next_cursor=None):
    return {
        "source": "autocad_objectarx", "path": TARGET, "drawing_id": "legacy",
        "document_token": DOCUMENT, "revision": 4, "space": "Model", "model_owner_handle": "1",
        "entities": [{"handle": handle, "owner_handle": "1", "type": "LINE", "layer": "測試"}
                     for handle in handles],
        "next_cursor": next_cursor,
    }


class V2LiveList(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.object(server, "native", client.native))
        self.enterContext(patch.object(server, "snapshot", side_effect=AssertionError("Snapshot fallback")))
        self.wire = self.enterContext(patch.object(transport, "exchange_native"))
        self.enterContext(redirect_stderr(io.StringIO()))

    def mock_wire(self, *pages, capabilities=CAPABILITIES):
        pending = iter(pages)

        def respond(request):
            data = capabilities if request["method"] == "v2.capabilities" else next(pending)
            reply = {"id": request["id"], "success": "error" not in data, "data": data}
            sent, received = exchange(request, frame(reply))
            self.assertEqual(sent, request)
            self.assertRegex(request["id"], r"^[0-9a-f]{32}$")
            return received

        self.wire.side_effect = respond

    def live_list(self, **arguments):
        return server.execute("list_entities", {"source": "live", **arguments}, live=True, write=False)

    def assert_refused(self, code, **arguments):
        with self.assertRaises(server.Refused) as error:
            self.live_list(**arguments)
        self.assertEqual(error.exception.code, code)

    def test_routes_to_native_and_lists_multiple_pages(self):
        self.mock_wire(page("10", "11", next_cursor=cursor("11")), page("12"))
        first = self.live_list(offset=0, limit=2)
        second = self.live_list(cursor=first["next_cursor"], limit=2)
        self.assertEqual([row["handle"] for result in (first, second) for row in result["entities"]],
                         ["10", "11", "12"])
        self.assertEqual(first["source"], "autocad_live")
        self.assertEqual(first["native_source"], "autocad_objectarx")
        self.assertIs(first["live"], True)
        self.assertIsNone(second["next_cursor"])
        requests = [call.args[0] for call in self.wire.call_args_list]
        listings = [request for request in requests if request["method"] == METHOD]
        self.assertEqual(requests[0]["method"], "v2.capabilities")
        self.assertEqual(len(listings), 2)
        self.assertEqual(listings[0]["params"], {"drawing_id": "legacy", "limit": 2})
        self.assertEqual(listings[1]["params"], {"drawing_id": "legacy", "limit": 2, "cursor": cursor("11")})
        self.assertEqual(second["request_id"], listings[1]["id"])

    def test_empty_page_and_normalized_filter(self):
        self.mock_wire(page())
        response = self.live_list(types=["LINE", "CIRCLE"], drawing_id="legacy")
        self.assertEqual(response["entities"], [])
        self.assertIsNone(response["next_cursor"])
        self.assertEqual(self.wire.call_args.args[0]["params"]["types"], ["CIRCLE", "LINE"])

    def test_filtered_empty_page_may_advance(self):
        self.mock_wire(page(next_cursor=cursor("10", mask=1)))
        response = self.live_list(types=["LINE"])
        self.assertEqual(response["entities"], [])
        self.assertEqual(response["next_cursor"], cursor("10", mask=1))

    def test_old_or_unsupported_capability(self):
        for response in ({"error": "METHOD_NOT_ALLOWED"}, CAPABILITIES | {"protocol": 3},
                         CAPABILITIES | {"methods": ["v2.capabilities"]}):
            with self.subTest(response=response):
                self.mock_wire(capabilities=response)
                self.assert_refused("NATIVE_METHOD_UNAVAILABLE")

    def test_disconnected_live_has_no_snapshot_fallback(self):
        self.wire.side_effect = server.Refused("NATIVE_UNAVAILABLE", "Offline")
        self.assert_refused("NATIVE_UNAVAILABLE")
        self.wire.assert_called_once()

    def test_non_model_and_invalid_pagination_are_rejected_before_socket(self):
        self.assert_refused("UNSUPPORTED_LAYOUT", layout="ISO A1 布局")
        for arguments in ({"offset": 1}, {"offset": 0, "cursor": cursor()},
                          {"types": []}, {"types": ["LINE", "LINE"]}, {"drawing_id": "../other"}):
            with self.subTest(arguments=arguments):
                self.assert_refused("INVALID_ARGUMENT", **arguments)
        self.wire.assert_not_called()

    def test_cursor_error_does_not_fall_back(self):
        self.assert_refused("INVALID_CURSOR", cursor="bad cursor")
        self.mock_wire({"error": "CURSOR_STALE"})
        self.assert_refused("CURSOR_STALE", cursor=cursor())

    def test_malformed_native_pages_and_cursor_drift(self):
        valid = page("12", next_cursor=cursor("12"))
        bad = (
            valid | {"path": "/tmp/other.dwg"}, valid | {"source": "dxf_snapshot"},
            valid | {"drawing_id": "../other"}, valid | {"space": "Paper"},
            valid | {"revision": True}, valid | {"extra": True},
            valid | {"entities": page("12", "12")["entities"]},
            valid | {"entities": [valid["entities"][0] | {"owner_handle": "2"}]},
            valid | {"entities": [valid["entities"][0] | {"handle": "G"}]},
            valid | {"entities": [valid["entities"][0] | {"extra": 0}]},
            valid | {"entities": page("12", "13")["entities"]},
            valid | {"next_cursor": "bad"},
            valid | {"next_cursor": cursor("12").replace(".1234.", ".99999999999999999999.")},
            valid | {"next_cursor": cursor("12", session="d" * 32)},
            valid | {"next_cursor": cursor("10")},
            valid | {"document_token": "d" * 32, "next_cursor": None},
            valid | {"revision": 5, "next_cursor": None},
        )
        for response in bad:
            with self.subTest(response=response):
                self.mock_wire(response)
                self.assert_refused("BAD_NATIVE_RESPONSE", cursor=cursor(), limit=1)


class V2Frames(unittest.TestCase):
    request = {"id": REQUEST_ID, "method": "v2.capabilities", "params": {}}
    reply = {"id": REQUEST_ID, "success": True, "data": CAPABILITIES}

    def test_request_limit_counts_utf8_and_lf_before_send(self):
        request = self.request | {"params": {"probe": '測試"\\'}}
        for size in (4095, 4096, 4097):
            with self.subTest(size=size):
                payload = request | {"params": {"probe": request["params"]["probe"]
                                               + "x" * (size - len(frame(request)))}}
                if size <= FRAME_BYTES:
                    sent, received = exchange(payload, frame(self.reply))
                    self.assertEqual(sent, payload)
                    self.assertEqual(received, self.reply)
                else:
                    stream = MagicMock()
                    with self.assertRaises(server.Refused) as error:
                        transport.exchange(stream, payload)
                    self.assertEqual(error.exception.code, "FRAME_TOO_LARGE")
                    stream.sendall.assert_not_called()

    def test_trailing_and_duplicate_data_rejected(self):
        for data in (frame(self.reply) + b"{}\n",
                     frame(self.reply).replace(b'"data":', b'"data":{},"data":')):
            with self.subTest(data=data):
                with self.assertRaises(server.Refused) as error:
                    exchange(self.request, data)
                self.assertEqual(error.exception.code, "BAD_NATIVE_RESPONSE")

    def test_same_uid_peer_and_fragmented_response(self):
        connection, peer = socket.socketpair()
        with connection, peer:
            connection.settimeout(2)
            peer.settimeout(2)
            transport.require_peer(connection, os.getuid())
            with self.assertRaises(server.Refused) as error:
                transport.require_peer(connection, os.getuid() + 1)
            self.assertEqual(error.exception.code, "UNSAFE_ENDPOINT")

            def respond():
                with peer.makefile("rb") as reader:
                    self.assertEqual(json.loads(reader.readline()), self.request)
                    self.assertEqual(reader.read(1), b"")
                for byte in frame(self.reply):
                    peer.sendall(bytes([byte]))
                peer.shutdown(socket.SHUT_WR)

            with ThreadPoolExecutor(max_workers=1) as executor:
                pending = executor.submit(respond)
                self.assertEqual(transport.exchange(connection, self.request), self.reply)
                pending.result(timeout=3)


NATIVE_DRIVER = r"""
#include "wire.h"
#include <cassert>
#include <iostream>
#include <iterator>
using namespace write_bridge;

static NSString* const requestId = @"0123456789abcdef0123456789abcdef";
static uint64_t now = 100;

static NSDictionary* oldRead() { return @{@"legacy": @YES}; }
static NSDictionary* oldWrite(NSString*, NSDictionary*) { return @{@"legacy_write_stub": @YES}; }

static NSDictionary* listStub(NSString*, NSDictionary* fields) {
    return fields[@"cursor"] ? @{@"error": @"INVALID_CURSOR"} : @{@"dispatched": @YES};
}

static NSDictionary* listSample(NSString* identifier, NSDictionary* fields) {
    LiveScope scope{newLiveToken(), 7, @"A", liveFilter(fields[@"types"])};
    LiveCursor session;
    bool done = false;
    return livePage(identifier, scope, session, now, [fields[@"limit"] unsignedIntegerValue],
        std::chrono::steady_clock::time_point::max(), [&] { return done; },
        []() -> NSDictionary* { return @{@"handle":@"10", @"owner_handle":@"A", @"type":@"TEXT", @"layer":@"中文"}; },
        [&] { done = true; });
}

static void checkFraming() {
    std::string valid = R"({"id":"0123456789abcdef0123456789abcdef","method":"v2.capabilities","params":{}})";
    assert(!requestReady(valid, false));
    valid += "\n";
    assert(!requestReady(valid, false));
    assert(requestReady(valid, true));
    assert(requestReady(valid + "x", false));
    auto failure = reply(valid + "x", oldRead, oldWrite, listStub);
    assert(failure.find("INVALID_FRAME") != std::string::npos);
    std::string legacy = R"({"id":"0123456789abcdef0123456789abcdef","method":"get_drawing_info","params":{}})";
    assert(requestReady(legacy + "\n", false));
}

static void checkCursors() {
    LiveCursor session, restarted;
    LiveScope scope{newLiveToken(), 7, @"A", liveFilter(@[@"LINE", @"ARC"])};
    NSString* token = session.make(scope, @"21", now);
    NSString* position = nil;
    assert(!session.resume(token, scope, now + 599, &position) && [position isEqual:@"21"]);
    assert([session.resume(token, scope, now + 600, &position) isEqual:@"CURSOR_STALE"]);
    assert([restarted.resume(token, scope, now, &position) isEqual:@"CURSOR_STALE"]);
    assert([session.resume(@"invalid", scope, now, &position) isEqual:@"INVALID_CURSOR"]);
    auto other = scope;
    ++other.revision;
    assert([session.resume(token, other, now, &position) isEqual:@"CURSOR_STALE"]);
    other = scope;
    other.document = newLiveToken();
    assert([session.resume(token, other, now, &position) isEqual:@"CURSOR_STALE"]);
    other = scope;
    other.owner = @"B";
    assert([session.resume(token, other, now, &position) isEqual:@"CURSOR_STALE"]);
    other = scope;
    other.filter = 1;
    assert([session.resume(token, other, now, &position) isEqual:@"INVALID_CURSOR"]);
    NSString* tampered = [[token substringToIndex:token.length - 1]
                          stringByAppendingString:[token hasSuffix:@"0"] ? @"1" : @"0"];
    assert([session.resume(tampered, scope, now, &position) isEqual:@"INVALID_CURSOR"]);
}

static void checkPages() {
    LiveCursor session;
    LiveScope scope{newLiveToken(), 7, @"A", 0};
    NSMutableArray* source = [NSMutableArray array];
    NSString* layer = [@"測試😀\"\\" stringByPaddingToLength:240 withString:@"測" startingAtIndex:0];
    assert(validLayerName(layer));
    for (NSUInteger i = 16; i < 41; ++i) {
        NSString* handle = [NSString stringWithFormat:@"%lX", (unsigned long)i];
        [source addObject:@{@"handle":handle, @"owner_handle":@"A", @"layer":layer,
                            @"type":i == 18 ? @"TEXT" : @"LINE"}];
    }
    NSUInteger offset = 0;
    auto page = [&](NSUInteger limit) {
        return livePage(requestId, scope, session, now, limit, std::chrono::steady_clock::time_point::max(),
            [&] { return offset == source.count; }, [&]() -> NSDictionary* { return source[offset]; },
            [&] { ++offset; });
    };
    NSMutableArray* seen = [NSMutableArray array];
    NSUInteger pages = 0;
    for (;;) {
        NSDictionary* result = page(100);
        assert(!result[@"error"]);
        [seen addObjectsFromArray:result[@"entities"]];
        ++pages;
        assert(pages <= source.count);
        NSData* data = [NSJSONSerialization dataWithJSONObject:@{@"id": requestId,
            @"success": @YES, @"data": result} options:0 error:nil];
        assert(data.length + 1 <= kMaxFrame);
        if (result[@"next_cursor"] == NSNull.null) break;
        NSString* position = nil;
        assert(!session.resume(result[@"next_cursor"], scope, now, &position));
        offset = 0;
        while (offset < source.count && ![source[offset][@"handle"] isEqual:position]) ++offset;
        assert(offset < source.count);
        ++offset;
    }
    assert(pages >= 3 && [seen isEqualToArray:source]);

    [source removeAllObjects];
    offset = 0;
    NSDictionary* empty = page(100);
    assert([empty[@"entities"] count] == 0 && empty[@"next_cursor"] == NSNull.null);
    [source addObject:@{@"handle":@"10", @"owner_handle":@"A", @"type":@"LINE",
                        @"layer":[@"測" stringByPaddingToLength:4000 withString:@"測" startingAtIndex:0]}];
    assert([page(100)[@"error"] isEqual:@"ITEM_TOO_LARGE"]);

    [source removeAllObjects];
    for (NSUInteger i = 0; i < 260; ++i) {
        [source addObject:@{@"handle":[NSString stringWithFormat:@"%lX", (unsigned long)(i + 256)],
                            @"owner_handle":@"A", @"type":i < 259 ? @"TEXT" : @"LINE", @"layer":@"0"}];
    }
    offset = 0;
    scope.filter = liveFilter(@[@"LINE"]);
    NSDictionary* filtered = page(100);
    assert([filtered[@"entities"] count] == 0 && offset == 256);
    NSString* position = nil;
    assert(!session.resume(filtered[@"next_cursor"], scope, now, &position) && [position isEqual:@"1FF"]);
    NSDictionary* remainder = page(100);
    assert([remainder[@"entities"] count] == 1 && remainder[@"next_cursor"] == NSNull.null);

    scope.filter = 0;
    offset = 0;
    NSDictionary* failed = livePage(requestId, scope, session, now, 20,
        std::chrono::steady_clock::time_point::max(),
        [&] { return offset == source.count; },
        [&]() -> NSDictionary* { return offset == 1 ? nil : source[offset]; }, [&] { ++offset; });
    assert([failed[@"error"] isEqual:@"ENTITY_READ_FAILED"] && !failed[@"entities"]);
}

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        if (argc > 1 && std::string(argv[1]) == "framing") { checkFraming(); return 0; }
        if (argc > 1 && std::string(argv[1]) == "cursors") { checkCursors(); return 0; }
        if (argc > 1 && std::string(argv[1]) == "pages") { checkPages(); return 0; }
        std::string incoming((std::istreambuf_iterator<char>(std::cin)), std::istreambuf_iterator<char>());
        std::cout << reply(incoming, oldRead, oldWrite, argc > 1 ? listSample : listStub);
    }
}
"""


class NativeWire(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = Path(cls.enterClassContext(tempfile.TemporaryDirectory()))
        driver = directory / "driver.mm"
        driver.write_text(NATIVE_DRIVER, encoding="utf-8")
        cls.driver = directory / "native-wire"
        native = ROOT / "src/objectarx"
        result = subprocess.run(["xcrun", "clang++", "-std=c++17", "-fobjc-arc", "-framework", "Foundation",
                                 "-I", str(native), str(native / "wire.mm"), str(driver), "-o", str(cls.driver)],
                                capture_output=True, text=True, timeout=60)
        if result.returncode:
            raise AssertionError(result.stderr)

    def wire(self, payload):
        return json.loads(subprocess.run([self.driver], input=payload, check=True,
                                         capture_output=True, timeout=5).stdout)

    def test_native_frame_boundaries_and_validation(self):
        subprocess.run([self.driver, "framing"], check=True, timeout=5)
        request = V2Frames.request
        body = frame(request)
        for size in (4095, 4096, 4097):
            with self.subTest(size=size):
                payload = body[:-1] + b" " * (size - len(body)) + b"\n"
                actual = self.wire(payload)
                self.assertEqual(actual["id"], REQUEST_ID)
                if size <= FRAME_BYTES:
                    self.assertEqual(actual, V2Frames.reply)
                else:
                    self.assertEqual(actual["data"]["error"], "FRAME_TOO_LARGE")
        for payload, code in ((body[:-1], "INVALID_FRAME"), (body + body, "INVALID_FRAME"),
                              (b"\xff\n", "INVALID_REQUEST"), (b'{"id":\n', "INVALID_REQUEST"),
                              (frame(request | {"id": "q" * 32}), "INVALID_REQUEST")):
            with self.subTest(payload=payload):
                self.assertEqual(self.wire(payload)["data"]["error"], code)

    def test_native_allowlist_and_legacy_paths(self):
        request = V2Frames.request | {"method": METHOD, "params": {"drawing_id": "legacy", "limit": 20}}
        self.assertEqual(self.wire(frame(request))["data"], {"dispatched": True})
        for fields in ({"drawing_id": "../other"}, {"limit": True}, {"limit": 101},
                       {"types": ["LINE", "LINE"]}, {"types": ["TEXT"]}, {"offset": 0}):
            invalid = request | {"params": request["params"] | fields}
            self.assertEqual(self.wire(frame(invalid))["data"]["error"], "INVALID_ARGUMENT")
        legacy = V2Frames.request | {"method": "get_drawing_info", "params": {"path": TARGET}}
        self.assertEqual(self.wire(frame(legacy))["data"], {"legacy": True})
        self.assertEqual(self.wire(frame(legacy | {"method": "other"}))["data"]["error"], "METHOD_NOT_ALLOWED")
        line = legacy | {"method": "draw_line", "params": {
            "path": TARGET, "space": "Model", "layer": "0", "start_wcs": [0, 0, 0], "end_wcs": [100, 0, 0],
        }}
        self.assertEqual(self.wire(frame(line))["data"], {"legacy_write_stub": True})
        line["params"]["end_wcs"] = [101, 0, 0]
        self.assertEqual(self.wire(frame(line))["data"]["error"], "GEOMETRY_NOT_ALLOWED")

    def test_native_signed_cursor_scope_tampering_and_expiry(self):
        subprocess.run([self.driver, "cursors"], check=True, timeout=5)

    def test_native_byte_budget_unicode_and_page_progress(self):
        subprocess.run([self.driver, "pages"], check=True, timeout=5)

    def test_python_routes_through_real_native_wire_with_stubbed_entities(self):
        def native(request):
            output = subprocess.run([self.driver, "list"], input=frame(request), check=True,
                                    capture_output=True, timeout=5).stdout
            return exchange(request, output)[1]

        with patch.object(server, "native", client.native), patch.object(transport, "exchange_native", native):
            result = server.execute("list_entities", {"source": "live"}, live=True, write=False)
        self.assertEqual(result["entities"], [{"handle": "10", "owner_handle": "A", "type": "TEXT", "layer": "中文"}])
        self.assertEqual((result["source"], result["document_token"].isalnum(), result["next_cursor"]),
                         ("autocad_live", True, None))
