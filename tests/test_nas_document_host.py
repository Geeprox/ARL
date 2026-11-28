"""Real private host/manager/parser chain; only SMB transport and authority fixtures are synthetic."""
import asyncio
import base64
import hashlib
import io
import json
from pathlib import Path
import time
import unittest
from unittest.mock import patch
import zipfile

from tests import test_nas_reader_host as fixture
from tests.fixtures import nas_documents as samples
from tests.test_nas_document_text import PDFKitChecks
from homeplane.nas_connection.contracts import NASConnectionError
from integrations.nas import document_text
from integrations.nas.attachment_bridge import VerifiedFile

ROOT = Path(__file__).resolve().parents[1]


def paged_docx():
    return samples.docx("".join(f"<w:p><w:r><w:t>正文 {index} 🙂</w:t></w:r></w:p>"
                                for index in range(1, 261)))


class DocumentHostTests(unittest.IsolatedAsyncioTestCase):
    @classmethod
    def setUpClass(cls):
        PDFKitChecks.setUpClass()
    @classmethod
    def tearDownClass(cls):
        PDFKitChecks.tearDownClass()

    args = fixture.HostReaderTests.args
    call = fixture.HostReaderTests.call

    async def asyncSetUp(self):
        await fixture.HostReaderTests.asyncSetUp(self)
        self.host.document_pdf_helper = PDFKitChecks.helper
        self.host.connection.credentials.cancel = lambda: None


    async def asyncTearDown(self):
        await self.host.stop()
        await fixture.HostReaderTests.asyncTearDown(self)

    async def prepare(self, raw, filename):
        self.raw = raw
        self.filename = filename
        found = await self.call(self.args(keyword=filename))
        entry = found["entries"][0]
        self.transport_calls.clear()
        return self.args("read_document", name=filename,
                         **{key:entry[key] for key in ("object_ref","revision","size")})

    async def check_format(self, kind):
        raw = samples.fixtures()["arl-document-fixture." + kind]
        args = await self.prepare(raw, "arl-document-fixture." + kind)
        result = await self.call(args)
        self.assertIn({"pdf":"ARL PDF fixture", "docx":"ARL DOCX fixture", "xlsx":"你好", "pptx":"ARL PPTX fixture"}[kind], result["text"])
        self.assertEqual(result["format"], kind)
        self.assertEqual(result["source_sha256"], hashlib.sha256(raw).hexdigest())
        self.assertEqual(result["source_size"], len(raw))
        self.assertEqual(result["entry"]["revision"], args["revision"])
        self.assertEqual(result["connection_epoch"], args["connection_epoch"])
        self.assertEqual(result["operation"], "read_document")
        self.assertTrue(result["complete"])
        self.assertFalse(result["downloadable_artifact"])
        self.assertEqual(self.transport_calls, ["spool"])
        self.assertEqual(self.manager._file_bytes, len(raw))
        return args, result

    async def test_actual_host_pdf(self): await self.check_format("pdf")
    async def test_actual_host_docx(self): await self.check_format("docx")
    async def test_actual_host_xlsx(self): await self.check_format("xlsx")
    async def test_actual_host_pptx(self): await self.check_format("pptx")

    async def test_office_pages_reuse_one_spool_and_skip_previous_paragraphs(self):
        raw = paged_docx()
        args = await self.prepare(raw, "fixture.docx")
        with patch.object(document_text.ET, "parse", wraps=document_text.ET.parse) as parse, \
             patch.object(document_text, "text_runs", wraps=document_text.text_runs) as runs:
            first = await self.call(args)
            self.assertEqual(first["next_unit_offset"], 129)
            owned = self.host.office_continuation.document.file
            runs.reset_mock()
            # The automatic Office read_text route uses the same verified spool.
            continued = {k: v for k, v in args.items() if k != "name"}
            continued.update(operation="read_text", unit_offset=first["next_unit_offset"])
            second = await self.call(continued)
            self.assertEqual(runs.call_count, 129)
            third = await self.call(dict(args, unit_offset=second["next_unit_offset"]))
            self.assertEqual(parse.call_count, 1)
        self.assertEqual([u["index"] for p in (first, second, third) for u in p["units"]], list(range(1, 261)))
        self.assertEqual(second["units"][0]["text"], "正文 129 🙂")
        self.assertTrue(third["complete"])
        self.assertEqual(self.transport_calls, ["spool", "stat", "stat"])
        self.assertEqual(self.manager._file_bytes, len(raw))
        self.assertTrue(owned.closed)
        self.assertIsNone(self.host.office_continuation)

    async def test_cached_workbook_preserves_utf8_continuation(self):
        with zipfile.ZipFile(io.BytesIO(samples.xlsx())) as workbook:
            parts = {name: workbook.read(name) for name in workbook.namelist()}
        parts["xl/worksheets/sheet2.xml"] = (
            f'<worksheet xmlns="{samples.S}"><sheetData><row r="1"><c r="A1" t="inlineStr">'
            f'<is><t>{"中🙂" * 11000}</t></is></c></row></sheetData></worksheet>')
        raw = samples.archive(parts)
        args = await self.prepare(raw, "fixture.xlsx")
        with patch.object(document_text.ET, "parse", wraps=document_text.ET.parse) as parse:
            original = await self.call(args)
            offset = dict(unit_offset=original["next_unit_offset"], text_offset=original["next_text_offset"])
            before = parse.call_count
            second = await self.call(dict(args, **offset))
            self.assertEqual(parse.call_count, before + 1)  # Only the previously unread worksheet.
        expected = document_text.extract_document(
            VerifiedFile("fixture.xlsx", raw, hashlib.sha256(raw).hexdigest()), **offset)
        self.assertGreater(offset["text_offset"], 0)
        self.assertEqual({k: second[k] for k in expected if k != "operation"},
                         {k: v for k, v in expected.items() if k != "operation"})
        self.assertEqual(self.transport_calls, ["spool", "stat"])

    async def test_cache_limits_fall_back_to_verified_reads(self):
        import nas_document_host
        raw = paged_docx()
        for module, cap in ((nas_document_host, "MAX_RETAINED_OFFICE_BYTES"),
                            (document_text, "MAX_CACHED_OFFICE_MEMBERS")):
            with self.subTest(cap=cap), patch.object(module, cap, 1):
                args = await self.prepare(raw, "fixture.docx")
                first = await self.call(args)
                second = await self.call(dict(args, unit_offset=first["next_unit_offset"]))
                self.assertEqual(second["units"][0]["index"], 129)
                self.assertEqual(self.transport_calls, ["spool", "spool"])
                self.assertIsNone(self.host.office_continuation)

    async def test_warm_page_with_a_replaced_remote_revision_is_withheld(self):
        args = await self.prepare(paged_docx(), "fixture.docx")
        first = await self.call(args)
        owned = self.host.office_continuation.document.file
        original = self.manager._transport.request

        async def replace(operation, payload):
            value = await original(operation, payload)
            return dict(value, revision="f" * 64) if operation == "stat" else value

        with patch.object(self.manager._transport, "request", side_effect=replace):
            with self.assertRaises(NASConnectionError) as caught:
                await self.call(dict(args, unit_offset=first["next_unit_offset"]))
        self.assertEqual(caught.exception.code, "nas_revision_changed")
        self.assertEqual(self.transport_calls, ["spool", "stat"])
        self.assertTrue(owned.closed)

    async def test_warm_page_requires_current_smb_read_access(self):
        args = await self.prepare(paged_docx(), "fixture.docx")
        first = await self.call(args)
        owned = self.host.office_continuation.document.file
        with patch.object(self.manager, "stat", side_effect=NASConnectionError("nas_access_denied")) as stat:
            with self.assertRaises(NASConnectionError) as caught:
                await self.call(dict(args, unit_offset=first["next_unit_offset"]))
        self.assertEqual(caught.exception.code, "nas_access_denied")
        stat.assert_awaited_once_with(args["source_ref"], args["object_ref"], args["revision"])
        self.assertTrue(owned.closed)

    async def test_stopping_scope_closes_the_retained_document(self):
        await self.call(await self.prepare(paged_docx(), "fixture.docx"))
        owned = self.host.office_continuation.document.file
        await self.host.stop()
        self.assertTrue(owned.closed)
        self.assertIsNone(self.host.office_continuation)

    async def test_revision_changed_never_parses_or_reads(self):
        args = await self.prepare(samples.docx(), "fixture.docx")
        args["revision"] = "f" * 64
        with self.assertRaises(NASConnectionError):
            await self.call(args)
        self.assertNotIn("read", self.transport_calls)

    async def test_scope_fence_changed_never_reads(self):
        args = await self.prepare(samples.docx(), "fixture.docx")
        args["connection_epoch"] = "f" * 32
        with self.assertRaises(NASConnectionError):
            await self.call(args)
        self.assertEqual(self.transport_calls, [])

    async def test_revocation_during_real_parser_withholds_text(self):
        args = await self.prepare(paged_docx(), "fixture.docx")
        first = await self.call(args)
        owned = self.host.office_continuation.document.file
        actual = document_text.office
        def revoke(*a, **kw):
            value = actual(*a, **kw)
            self.host.authority.revoked = True
            return value
        with patch.object(document_text, "office", side_effect=revoke):
            with self.assertRaises(NASConnectionError) as caught:
                await self.call(dict(args, unit_offset=first["next_unit_offset"]))
        self.assertEqual(caught.exception.code, "nas_source_changed")
        self.assertEqual(self.transport_calls, ["spool"])
        self.assertTrue(owned.closed)

    async def test_actual_parse_failure_preserves_error_and_live_session(self):
        args = await self.prepare(b"invalid PDF", "fixture.pdf")
        result = await self.call(args)
        self.assertEqual(result["state"], "failed")
        self.assertEqual(result["error"]["code"], "invalid_pdf")
        self.assertFalse(result["automatic_replay"])
        self.assertEqual(self.manager._state, "online")

    async def test_unsupported_extension_is_not_a_range_read(self):
        args = await self.prepare(b"legacy binary", "fixture.xls")
        result = await self.call(args)
        self.assertEqual(result["error"]["code"], "unsupported_document_format")
        self.assertEqual(self.transport_calls, [])

    async def test_large_office_file_spools_without_whole_file_budget(self):
        output = io.BytesIO()
        with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_STORED) as target:
            with zipfile.ZipFile(io.BytesIO(samples.docx())) as source:
                for name in source.namelist(): target.writestr(name, source.read(name))
            target.writestr("synthetic-unused.bin", bytes(range(256)) * (144 * 1024))
        raw = output.getvalue()
        result = await self.call(await self.prepare(raw, "fixture.docx"))
        self.assertEqual(result["state"], "extracted")
        self.assertEqual(self.manager._file_bytes, len(raw))
        self.assertGreater(len(raw), 32 * 1024 * 1024)
        self.assertEqual(self.transport_calls, ["spool"])

    async def test_existing_read_text_gateway_automatically_extracts_pdf(self):
        args = await self.prepare(samples.pdf(pages=2), "fixture.pdf")
        args.pop("name")
        args["operation"] = "read_text"
        args["unit_offset"] = 2
        result = await self.call(args)
        self.assertEqual(result["operation"], "read_document")
        self.assertIn("ARL PDF fixture page 2", result["text"])
        self.assertNotIn("ARL PDF fixture page 1", result["text"])
        self.assertEqual(self.transport_calls, ["spool"])

    async def test_private_frame_budget_remains_explicit(self):
        raw = samples.docx("<w:p><w:r><w:t>" + "中" * 30000 + "</w:t></w:r></w:p>")
        result = await self.call(await self.prepare(raw, "fixture.docx"))
        self.assertTrue(result["truncated"])
        self.assertIn("text_budget", result["stopped_reasons"])
        self.assertEqual(result["next_unit_offset"],1)
        self.assertGreater(result["next_text_offset"],0)
        self.assertLessEqual(len(json.dumps(result,ensure_ascii=False).encode()), 196608)
        self.assertTrue(("中" * 30000).startswith(result["text"]))

    async def test_original_authority_deadline_still_fences_parser(self):
        args = await self.prepare(samples.docx(), "fixture.docx")
        actual = document_text.office
        def expire(*a, **kw):
            result = actual(*a, **kw)
            self.host.authority.deadline = time.monotonic() - 1
            return result
        with patch.object(document_text, "office", side_effect=expire):
            with self.assertRaises(NASConnectionError):
                await self.call(args)


if __name__ == "__main__":
    unittest.main()
