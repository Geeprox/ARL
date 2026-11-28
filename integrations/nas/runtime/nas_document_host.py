"""Document parsing within the existing live NAS read session; no new authority."""
from contextlib import ExitStack
from dataclasses import dataclass
import json
from pathlib import Path
import tempfile

from homeplane.nas_connection.contracts import NASConnectionError, file_request
from integrations.nas.attachment_bridge import VerifiedDownloadFile, BridgeFault, basename
from integrations.nas.document_text import (
    DOCUMENT_FORMATS, MAX_DOCUMENT_BYTES, OFFICE_FORMATS, DocumentFault, OfficeDocument,
    extract_document_file, open_office_document,
)

FIELDS = {"operation","source_ref","config_generation","connection_epoch","object_ref","revision","size","name"}
MAX_RETAINED_OFFICE_BYTES = 128 * 1024 * 1024  # One unlinked spool per live pipe, with a cold fallback.


@dataclass(frozen=True)
class _OfficeContinuation:
    reference: dict
    name: str
    entry: dict
    document: OfficeDocument
    resources: ExitStack


def request(value):
    if (type(value) is not dict or not FIELDS.issubset(value) or set(value) - FIELDS - {"unit_offset","text_offset"} or value["operation"] != "read_document"
            or type(value["size"]) is not int or not 0 <= value["size"] <= MAX_DOCUMENT_BYTES):
        raise NASConnectionError("nas_invalid_request")
    if any(type(value.get(k, default)) is not int or value.get(k, default) < default for k, default in (("unit_offset",1),("text_offset",0))):
        raise NASConnectionError("nas_invalid_request")
    try:
        basename(value["name"])
    except (BridgeFault, KeyError):
        raise NASConnectionError("nas_invalid_request") from None
    raw = {k: value[k] for k in ("source_ref","config_generation","connection_epoch","object_ref","revision")}
    file_request(dict(raw, operation="read", offset=0, length=1))
    return dict(value)


def failure(code):
    return dict(schema_version=1, operation="read_document", state="failed",
                error={"code":code}, automatic_replay=False)


def fit_frame(value):
    # Text was already paged against UTF8 JSON before this identity envelope.
    if len(json.dumps(value, ensure_ascii=False).encode()) > 196608:
        raise NASConnectionError("nas_budget_exceeded")
    return value


async def execute(host, value, validate):
    value = request(value)
    reference = {k:value[k] for k in FIELDS - {"operation","name"}}
    name = value["name"]
    kind = Path(name).suffix.lower().lstrip(".")
    if kind not in DOCUMENT_FORMATS:
        return failure("unsupported_document_format")
    manager = host.connection.manager
    if Path(manager._path(reference["object_ref"])).name != name:
        return failure("nas_name_mismatch")
    helper = getattr(host, "document_pdf_helper",
                     Path(__file__).resolve().parent.parent / "Tools/NASPDFTextExtractor")
    cursor = dict(unit_offset=value.get("unit_offset", 1), text_offset=value.get("text_offset", 0))
    retained, host.office_continuation = host.office_continuation, None
    if retained is not None and (retained.reference != reference or retained.name != name):
        retained.resources.close()
        retained = None
    resources = retained.resources if retained is not None else ExitStack()
    with resources:
        document = retained.document if retained is not None else None
        if retained is None:
            file = resources.enter_context(tempfile.TemporaryFile(prefix="arl-nas-document-"))
            entry, sha256 = await manager.spool_file(reference, file)
            await validate()
            artifact = VerifiedDownloadFile(name, value["size"], sha256, file.fileno())
        try:
            if retained is None and kind in OFFICE_FORMATS and reference["size"] <= MAX_RETAINED_OFFICE_BYTES:
                document = resources.enter_context(open_office_document(artifact))
            if document is not None:
                result = document.page(**cursor)
            else:
                result = extract_document_file(artifact, pdf_helper=helper, **cursor)
        except (DocumentFault, BridgeFault) as error:
            result = failure(error.code)
        await validate()
        if retained is not None:
            # SMB stat reopens the file with FILE_READ_DATA, including its scoped
            # ancestors. Check freshness and access just before returning a page.
            live = await manager.stat(reference["source_ref"], reference["object_ref"], reference["revision"])
            entry = manager._file_entry(live)
            if entry != retained.entry:
                raise NASConnectionError("nas_revision_changed")
            await validate()
        if result["state"] == "failed":
            return result
        result.update(operation="read_document", source_ref=value["source_ref"],
                      config_generation=value["config_generation"], connection_epoch=value["connection_epoch"],
                      object_ref=value["object_ref"], revision=value["revision"], entry=entry,
                      snapshot_consistent=False,
                      location=manager._file_envelope("read_document",
                        (value["config_generation"],value["connection_epoch"]))["location"])
        fit_frame(result)
        if document is not None and document.reusable and not result["complete"]:
            host.office_continuation = _OfficeContinuation(reference, name, dict(entry), document, resources.pop_all())
        return result
