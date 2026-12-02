"""P2-B tests use private synthetic envelopes and never contact AutoCAD."""
import hashlib
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from test_v1_baseline import client, server, transport


class RegistryTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.drawings = self.root / "drawings"
        self.drawings.mkdir(mode=0o700)
        self.registry_path = self.root / "approved-drawings.json"
        self.enterContext(patch.object(server, "native", client.native))
        self.enterContext(patch.object(transport, "RUNTIME", self.root))
        self.native = self.enterContext(patch.object(transport, "read_request"))
        self.first = self.make_copy("first")
        self.second = self.make_copy("second")
        self.set_registry(self.entry(self.first), self.entry(self.second))

    def make_copy(self, name):
        p = self.drawings / (name + ".dwg")
        p.write_bytes(b"AC1032synthetic fixture")
        p.chmod(0o600)
        return p

    def entry(self, f):
        st = f.stat()
        return {"drawing_id": f.stem, "writes_allowed": False,
                "sha256": hashlib.sha256(f.read_bytes()).hexdigest(),
                "device": str(st.st_dev), "inode": str(st.st_ino)}

    def set_registry(self, *entries):
        self.registry_path.write_text(json.dumps({"version": 1, "drawings": entries},
                                                sort_keys=True, separators=(",", ":")) + "\n")
        self.registry_path.chmod(0o600)

    def call(self, tool, fields):
        return server.execute(tool, fields, live=True, write=False)

    def test_catalogue_and_independent_copies(self):
        registry = transport.registry.snapshot(self.root)
        a = transport.registry.verify(self.root, registry, "first")
        b = transport.registry.verify(self.root, registry, "second")
        self.assertNotEqual(a.identity, b.identity)
        self.assertEqual(a.sha256, b.sha256)
        self.assertEqual(a.path, self.first)
        info = {"drawing_id": "first", "path": str(self.first), "name": self.first.name,
                "source": "autocad_objectarx", "document_token": "b"*32, "revision": 0,
                "model_owner_handle": "17", "active_layout":"Model", "layout":"Model",
                "insunits":4, "writable":False, "dbmod":0, "registry_generation":registry.generation}
        self.native.side_effect = [
            ("id", {"protocol":2,"max_frame_bytes":4096,"methods":["v2.capabilities","v2.select_drawing"]}),
            ("request", info),
        ]
        result = self.call("select_drawing", {"drawing_id":"first"})
        self.assertEqual(result["document_token"], "b"*32)
        self.assertEqual(self.native.call_args.args, ("v2.select_drawing", {"drawing_id":"first"}))

    def test_replacement_headers_permissions_links_and_revocation(self):
        registry = transport.registry.snapshot(self.root)
        self.first.chmod(0o644)
        with self.assertRaises(transport.registry.RegistryError):
            transport.registry.verify(self.root, registry, "first")
        self.first.chmod(0o600)
        link = self.drawings / "extra.dwg"
        os.link(self.first, link)
        with self.assertRaises(transport.registry.RegistryError):
            transport.registry.verify(self.root, registry, "first")
        link.unlink()
        self.first.write_bytes(b"AC1032changed contents")
        with self.assertRaises(transport.registry.RegistryError):
            transport.registry.verify(self.root, registry, "first")
        self.first.write_bytes(b"BAD1032")
        self.set_registry(self.entry(self.first), self.entry(self.second))
        with self.assertRaises(transport.registry.RegistryError):
            transport.registry.verify(self.root, transport.registry.snapshot(self.root), "first")
        self.first.unlink()
        self.first.symlink_to(self.second)
        with self.assertRaises(transport.registry.RegistryError):
            transport.registry.verify(self.root, registry, "first")
        self.set_registry(self.entry(self.second))
        with self.assertRaises(transport.registry.RegistryError):
            transport.registry.verify(self.root, transport.registry.snapshot(self.root), "first")

    def test_write_permission_is_explicit_per_enrolled_copy(self):
        self.set_registry(self.entry(self.first) | {"writes_allowed": True}, self.entry(self.second))
        catalogue = transport.registry.snapshot(self.root)
        self.assertIs(catalogue.entries["first"]["writes_allowed"], True)
        self.assertIs(catalogue.entries["second"]["writes_allowed"], False)

    def test_path_and_write_fields_rejected(self):
        for data in ({"drawing_id": "../file"}, {"drawing_id":"first","path":"/tmp/file.dwg"}):
            with self.assertRaises(server.Refused):
                self.call("select_drawing", data)
        self.set_registry(self.entry(self.first) | {"writes_allowed":1})
        with self.assertRaises(transport.registry.RegistryError):
            transport.registry.snapshot(self.root)
        self.native.assert_not_called()

    def test_catalogue_paging_checks_generation_and_exposes_only_ids(self):
        generation = transport.registry.snapshot(self.root).generation
        cursor = f"{'a' * 32}.{generation}.0.1234.34.1.1.{'c' * 64}"
        methods = {"protocol": 2, "max_frame_bytes": 4096,
                   "methods": ["v2.capabilities", "v2.list_approved_drawings"]}
        first, second = [{"drawing_id": name, "name": name + ".dwg",
                          "status": "registered", "writes_allowed": False}
                         for name in ("first", "second")]
        self.native.side_effect = [
            ("caps", methods),
            ("first", {"drawings": [first], "registry_generation": generation, "next_cursor": cursor}),
            ("caps", methods),
            ("second", {"drawings": [second], "registry_generation": generation, "next_cursor": None}),
        ]
        page = self.call("list_approved_drawings", {"limit": 1})
        self.assertEqual(page["drawings"], [first])
        self.assertEqual(self.call("list_approved_drawings", {"cursor": page["next_cursor"]})["drawings"], [second])

    def test_old_bundle_and_unknown_id_cannot_open_a_drawing(self):
        caps = {"protocol": 2, "max_frame_bytes": 4096, "methods": ["v2.capabilities", "v2.list_entities"]}
        self.native.return_value = ("caps", caps)
        with self.assertRaises(server.Refused) as error:
            self.call("list_entities", {"drawing_id": "first"})
        self.assertEqual(error.exception.code, "NATIVE_METHOD_UNAVAILABLE")
        self.native.return_value = ("caps", caps | {"methods": caps["methods"] + ["v2.select_drawing"]})
        with self.assertRaises(server.Refused) as error:
            self.call("select_drawing", {"drawing_id": "unknown"})
        self.assertEqual(error.exception.code, "DRAWING_NOT_APPROVED")
        self.assertTrue(all(call.args == ("v2.capabilities", {}) for call in self.native.call_args_list))

    def test_post_request_rejects_same_sha_atomically_replaced_file(self):
        generation = transport.registry.snapshot(self.root).generation
        def replace_during_query(method, fields):
            if method == "v2.capabilities":
                return "caps", {"protocol": 2, "max_frame_bytes": 4096,
                                "methods": ["v2.capabilities", "v2.select_drawing"]}
            os.replace(self.second, self.first)
            return "id", {"registry_generation": generation}
        self.native.side_effect = replace_during_query
        with self.assertRaises(server.Refused) as error:
            self.call("select_drawing", {"drawing_id": "first"})
        self.assertEqual(error.exception.code, "DRAWING_IDENTITY_CHANGED")

    def test_wrong_document_token_and_response_path_are_refused(self):
        generation = transport.registry.snapshot(self.root).generation
        page = {"source": "autocad_objectarx", "path": str(self.second), "drawing_id": "first",
                "document_token": "b" * 32, "registry_generation": generation, "revision": 1,
                "space": "Model", "model_owner_handle": "17", "entities": [], "next_cursor": None}
        caps = {"protocol": 2, "max_frame_bytes": 4096,
                "methods": ["v2.capabilities", "v2.select_drawing", "v2.list_entities"]}
        self.native.side_effect = [("caps", caps), ("request", page),
                                   ("caps", caps), ("request", page | {"path": str(self.first)})]
        for fields in ({}, {"document_token": "c" * 32}):
            with self.assertRaises(server.Refused) as error:
                self.call("list_entities", {"drawing_id": "first"} | fields)
            self.assertEqual(error.exception.code, "BAD_NATIVE_RESPONSE")
