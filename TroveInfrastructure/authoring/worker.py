# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Single-request child processes behind a private Unix socket."""

import io
import json
import os
from pathlib import Path
import re
import resource
import socketserver
import stat
import subprocess
import sys
import tempfile
from http.server import BaseHTTPRequestHandler
from xml.etree import ElementTree
from zipfile import BadZipFile, ZIP_DEFLATED, ZIP_STORED, ZipFile

MAX_BYTES = 262144
SOCKET = Path("/run/trove-authoring/worker.sock")
WORD = Path(__file__).with_name("extract-word")
W = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
REL = "{http://schemas.openxmlformats.org/package/2006/relationships}"
CONTENT_TYPES = "{http://schemas.openxmlformats.org/package/2006/content-types}"
OFFICE_DOCUMENT = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument"
STRICT_OFFICE_DOCUMENT = "http://purl.oclc.org/ooxml/officeDocument/relationships/officeDocument"
MAIN_PART = "word/document.xml"
MAIN_CONTENT_TYPE = "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"
RELATIONSHIPS_PART = "_rels/.rels"
RELATIONSHIPS_CONTENT_TYPE = "application/vnd.openxmlformats-package.relationships+xml"
STYLE_PARTS = {"styles": "styles.xml", "stylesWithEffects": "stylesWithEffects.xml"}
WORD_PARTS = {**STYLE_PARTS, "numbering": "numbering.xml", "settings": "settings.xml"}
STYLE_TYPES = {W + "pStyle": "paragraph", W + "rStyle": "character", W + "tblStyle": "table"}
UNSUPPORTED_STYLE_TAGS = {W + name for name in ("vanish", "specVanish", "webHidden", "numPr")}


def extractor_identity():
    fingerprint = Path(__file__).with_name("extractor-sha256").read_text(encoding="ascii").strip()
    if not re.fullmatch(r"[0-9a-f]{64}", fingerprint):
        raise ValueError("invalid extractor fingerprint")
    return "sha256:" + fingerprint


def checked_output(command, *, data=None, limit=MAX_BYTES):
    with tempfile.TemporaryFile() as out:
        process = subprocess.run(command, input=data, stdout=out, stderr=subprocess.DEVNULL, timeout=8)
        if process.returncode or out.tell() > limit:
            raise ValueError("unsupported document")
        out.seek(0)
        return out.read(limit + 1)


def read_word_xml(archive, path):
    with archive.open(path) as member:
        data = member.read(1048577)
    if len(data) > 1048576 or b"\0" in data or b"<!" in data or b"<?xml-stylesheet" in data:
        raise ValueError("unsupported Word XML")
    data.decode("utf-8")
    try:
        return data, ElementTree.fromstring(data)
    except LookupError as error:
        raise ValueError("unsupported Word XML encoding") from error


def check_word_package(archive):
    _, relationships = read_word_xml(archive, RELATIONSHIPS_PART)
    if relationships.tag != REL + "Relationships" or any(
            relation.tag != REL + "Relationship" or len(relation) for relation in relationships):
        raise ValueError("invalid Word package relationships")
    main = [relation for relation in relationships
            if relation.get("Type") in (OFFICE_DOCUMENT, STRICT_OFFICE_DOCUMENT)]
    if len(main) != 1:
        raise ValueError("expected one Word package officeDocument relationship")
    relation = main[0]
    relation_id = relation.get("Id")
    if (not relation_id or sum(other.get("Id") == relation_id for other in relationships) != 1 or
            relation.get("Type") != OFFICE_DOCUMENT or relation.get("TargetMode", "Internal") != "Internal" or
            relation.get("Target") not in (MAIN_PART, "/" + MAIN_PART)):
        raise ValueError("unsupported Word package officeDocument relationship")

    _, types = read_word_xml(archive, "[Content_Types].xml")
    override, default = CONTENT_TYPES + "Override", CONTENT_TYPES + "Default"
    if types.tag != CONTENT_TYPES + "Types" or any(
            entry.tag not in (override, default) or len(entry) for entry in types):
        raise ValueError("invalid Word package content types")
    for part, media_type, error in (
        (MAIN_PART, MAIN_CONTENT_TYPE, "invalid Word main content type"),
        (RELATIONSHIPS_PART, RELATIONSHIPS_CONTENT_TYPE, "invalid Word package relationship content type"),
    ):
        extension = part.rsplit(".", 1)[1]
        overrides = [entry.get("ContentType") for entry in types
                     if entry.tag == override and entry.get("PartName", "").lower() == "/" + part]
        defaults = [entry.get("ContentType") for entry in types
                    if entry.tag == default and entry.get("Extension", "").lower() == extension]
        if len(overrides) > 1 or len(defaults) > 1 or (overrides or defaults) != [media_type]:
            raise ValueError(error)


def check_word_styles(archive, names, document):
    references = {(element.get(W + "val"), STYLE_TYPES[element.tag])
                  for element in document.iter() if element.tag in STYLE_TYPES}
    # Check conventional parts and refuse relationships to parts we cannot inspect.
    relationships = "word/_rels/document.xml.rels"
    if relationships in names:
        _, root = read_word_xml(archive, relationships)
        if root.tag != REL + "Relationships":
            raise ValueError("unsupported Word relationships")
        for relation in root.findall(REL + "Relationship"):
            part = WORD_PARTS.get(relation.get("Type", "").rsplit("/", 1)[-1])
            if part and (relation.get("TargetMode", "Internal") != "Internal" or
                         relation.get("Target") not in (part, "/word/" + part) or "word/" + part not in names):
                raise ValueError("unsupported Word style or numbering relationship")

    if "word/settings.xml" in names:
        _, settings = read_word_xml(archive, "word/settings.xml")
        if settings.tag != W + "settings":
            raise ValueError("invalid Word settings")
        defaults = settings.findall(W + "defaultTableStyle")
        if len(defaults) > 1 or len(defaults) != len(settings.findall(".//" + W + "defaultTableStyle")):
            raise ValueError("ambiguous Word default table style")
        if defaults and any(table.find(f"{W}tblPr/{W}tblStyle") is None for table in document.iter(W + "tbl")):
            references.add((defaults[0].get(W + "val"), "table"))

    numbered = set()
    if "word/numbering.xml" in names:
        _, numbering = read_word_xml(archive, "word/numbering.xml")
        if numbering.tag != W + "numbering":
            raise ValueError("invalid Word numbering")
        numbered = {element.get(W + "val") for element in numbering.iter(W + "pStyle")}
    parts = [f"word/{part}" for part in STYLE_PARTS.values() if f"word/{part}" in names]
    if references and not parts:
        raise ValueError("missing Word styles")
    for part in parts:
        _, styles = read_word_xml(archive, part)
        check_style_part(styles, references, numbered)


def check_style_part(styles, references, numbered):
    if styles.tag != W + "styles":
        raise ValueError("invalid Word styles")
    defaults = styles.findall(W + "docDefaults")
    definitions = styles.findall(W + "style")
    if (len(defaults) != len(styles.findall(".//" + W + "docDefaults")) or
            len(definitions) != len(styles.findall(".//" + W + "style"))):
        raise ValueError("unsupported nested Word styles")
    if len(defaults) > 1 or any(
            element.tag in UNSUPPORTED_STYLE_TAGS or element.tag in STYLE_TYPES
            for default in defaults for element in default.iter()):
        raise ValueError("unsupported Word defaults")

    by_id = {}
    default_styles = {}
    for style in definitions:
        style_id, kind = style.get(W + "styleId"), style.get(W + "type")
        if not style_id or style_id in by_id:
            raise ValueError("invalid Word style ID")
        by_id[style_id] = style
        is_default = style.get(W + "default", "0")
        if is_default in ("1", "true", "on") and kind and kind not in default_styles:
            default_styles[kind] = style_id
        elif is_default not in ("0", "false", "off"):
            raise ValueError("invalid Word default style")

    checked = set()
    for style_id, kind in references | {(style_id, kind) for kind, style_id in default_styles.items()}:
        chain = set()
        while True:
            style = by_id.get(style_id)
            if style is None or style.get(W + "type") != kind or style_id in chain:
                raise ValueError("unresolved Word style inheritance")
            if style_id in checked:
                break
            chain.add(style_id)
            if kind == "paragraph" and style_id in numbered:
                raise ValueError("unsupported numbered Word style")
            if any(element.tag in UNSUPPORTED_STYLE_TAGS or element.tag in STYLE_TYPES for element in style.iter()):
                raise ValueError("unsupported Word style")
            parents = style.findall(W + "basedOn")
            if len(parents) > 1 or len(parents) != len(style.findall(".//" + W + "basedOn")):
                raise ValueError("ambiguous Word style inheritance")
            if not parents:
                break
            style_id = parents[0].get(W + "val")
        checked.update(chain)


def extract(kind, data):
    if not 0 < len(data) <= MAX_BYTES:
        raise ValueError("invalid input size")
    if kind == "docx":
        with ZipFile(io.BytesIO(data)) as archive:
            entries = archive.infolist()
            names = [entry.filename for entry in entries]
            if (len(entries) > 256 or len({name.casefold() for name in names}) != len(names) or
                    sum(entry.file_size for entry in entries) > 4194304 or
                    any(entry.flag_bits & 1 or entry.compress_type not in (ZIP_DEFLATED, ZIP_STORED) for entry in entries) or
                    not {MAIN_PART, "[Content_Types].xml", RELATIONSHIPS_PART}.issubset(names)):
                raise ValueError("unsupported package")
            # No archive paths are written to the filesystem.
            check_word_package(archive)
            xml, document = read_word_xml(archive, MAIN_PART)
            check_word_styles(archive, names, document)
            return json.loads(checked_output([str(WORD)], data=xml))
    if kind == "text":
        text = data.decode("utf-8")
        if any(ord(c) < 32 and c not in "\r\n\t" for c in text):
            raise ValueError("unsupported text")
        return [{"location": f"line:{i}", "text": line}
                for i, line in enumerate(text.splitlines(), 1) if line.strip()]
    if kind != "pdf" or not data.startswith(b"%PDF-"):
        raise ValueError("unsupported format")
    # Feed both commands from memory so a killed child cannot leave the source on disk.
    info = checked_output(["pdfinfo", "-"], data=data, limit=32768)
    pages = re.search(rb"^Pages:\s+(\d+)\s*$", info, re.M)
    if not pages or not 1 <= int(pages[1]) <= 64:
        raise ValueError("unsupported page count")
    xml = checked_output(["pdftotext", "-enc", "UTF-8", "-bbox-layout", "-", "-"], data=data, limit=1048576)
    page_nodes = ElementTree.fromstring(xml).findall(".//{*}page")
    if len(page_nodes) != int(pages[1]):
        raise ValueError("incomplete extraction")
    result = []
    for i, page in enumerate(page_nodes, 1):
        if not page.findall(".//{*}word"):
            raise ValueError("page has no text layer")
        # One passage per Poppler text block, with its words joined by single spaces.
        for j, block in enumerate(page.findall(".//{*}block"), 1):
            text = " ".join(word.text or "" for word in block.findall(".//{*}word"))
            box = ",".join(block.attrib[key] for key in ("xMin", "yMin", "xMax", "yMax"))
            result.append({"location": f"page:{i}:block:{j}:bbox:{box}", "text": text})
    return result


def child(kind):
    resource.setrlimit(resource.RLIMIT_CPU, (8, 8))
    resource.setrlimit(resource.RLIMIT_FSIZE, (1048576, 1048576))
    resource.setrlimit(resource.RLIMIT_AS, (384 << 20, 384 << 20))
    try:
        passages = extract(kind, sys.stdin.buffer.read(MAX_BYTES + 1))
        if not 0 < len(passages) <= 2048 or any(not x["text"] for x in passages):
            raise ValueError("unsupported passage count")
        output = json.dumps(passages, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()
        if len(output) > MAX_BYTES:
            raise ValueError("output too large")
    except (ValueError, BadZipFile, ElementTree.ParseError, KeyError, NotImplementedError, RuntimeError, subprocess.TimeoutExpired):
        return 65
    sys.stdout.buffer.write(output)
    return 0


class Handler(BaseHTTPRequestHandler):
    timeout = 5

    def log_message(self, *args):
        pass

    def do_POST(self):
        kind = self.path.removeprefix("/")
        length = self.headers.get("Content-Length", "")
        if kind not in ("text", "pdf", "docx") or not 1 <= len(length) <= 6 or not length.isascii() or not length.isdecimal() or not 0 < int(length) <= MAX_BYTES:
            self.send_error(400)
            return
        data = self.rfile.read(int(length))
        if len(data) != int(length):
            self.send_error(400)
            return
        try:
            proc = subprocess.run([sys.executable, "-I", __file__, kind], input=data, capture_output=True,
                                  timeout=20, env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"})
        except subprocess.TimeoutExpired:
            self.send_error(503)
            return
        if proc.returncode or len(proc.stdout) > MAX_BYTES:
            self.send_error(422 if proc.returncode == 65 else 503)
            return
        try:
            identity = extractor_identity()
        except (ValueError, OSError):
            self.send_error(503)
            return
        self.send_response(200)
        self.send_header("Trove-Extractor-Identity", identity)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(proc.stdout)))
        self.end_headers()
        self.wfile.write(proc.stdout)


if __name__ == "__main__":
    if len(sys.argv) == 2:
        sys.exit(child(sys.argv[1]))
    extractor_identity()
    os.umask(0o077)
    if SOCKET.exists() and stat.S_ISSOCK(SOCKET.lstat().st_mode):
        SOCKET.unlink()
    with socketserver.UnixStreamServer(str(SOCKET), Handler) as server:
        server.serve_forever()
