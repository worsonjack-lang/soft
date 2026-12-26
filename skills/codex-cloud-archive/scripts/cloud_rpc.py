import collections
from dataclasses import dataclass, field
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile


SERVICE = "https://codex-cloud-backend.chatgpt.com/oaiproto.codex_app_server_backend.ThreadService/"
UUID = re.compile(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\Z")


class QueryError(Exception):
    pass


class RPCStatusError(QueryError):
    def __init__(self, method, http, grpc, curl):
        self.http = http
        self.grpc = grpc
        self.curl = curl
        super().__init__(f"{method}: HTTP {http}, gRPC {grpc}, curl {curl}")


@dataclass(frozen=True)
class CloudAuth:
    access_token: str = field(repr=False)
    account_id: str = field(repr=False)

    @property
    def account_fingerprint(self):
        return hashlib.sha256(self.account_id.encode()).hexdigest()


def load_auth():
    home = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex").expanduser()
    try:
        tokens = json.loads((home / "auth.json").read_text(encoding="utf-8"))["tokens"]
        token = tokens["access_token"]
        account_id = tokens["account_id"]
    except (OSError, ValueError, KeyError, TypeError):
        raise QueryError("Codex file-based ChatGPT sign-in is unavailable") from None
    if not isinstance(token, str) or not re.fullmatch(r"[A-Za-z0-9._~+/=-]+", token):
        raise QueryError("Codex ChatGPT access token is missing or unusable")
    if not isinstance(account_id, str) or not UUID.fullmatch(account_id):
        raise QueryError("Codex ChatGPT account ID is missing or unusable")
    return CloudAuth(token, account_id)


def encode_int(value):
    data = bytearray()
    while value >= 128:
        data.append((value & 127) | 128)
        value >>= 7
    data.append(value)
    return bytes(data)


def int_field(number, value):
    return encode_int(number << 3) + encode_int(value)


def bytes_field(number, data):
    return encode_int((number << 3) | 2) + encode_int(len(data)) + data


def decode_int(data, offset):
    value = 0
    for shift in range(0, 70, 7):
        if offset >= len(data):
            break
        byte = data[offset]
        offset += 1
        value |= (byte & 127) << shift
        if byte < 128:
            return value, offset
    raise QueryError("invalid protobuf varint")


def fields(data):
    if not isinstance(data, bytes):
        raise QueryError("unexpected protobuf message encoding")
    result = collections.defaultdict(list)
    offset = 0
    while offset < len(data):
        key, offset = decode_int(data, offset)
        wire = key & 7
        if wire == 0:
            value, offset = decode_int(data, offset)
        elif wire in (1, 2, 5):
            if wire == 2:
                size, offset = decode_int(data, offset)
            else:
                size = 8 if wire == 1 else 4
            if offset + size > len(data):
                raise QueryError("truncated protobuf field")
            value = data[offset:offset + size]
            offset += size
        else:
            raise QueryError("unknown protobuf wire type")
        result[key >> 3].append(value)
    return result


def first(message, tag, default=None):
    return next(iter(message.get(tag, ())), default)


def label(message, tag):
    data = first(message, tag, b"")
    if not isinstance(data, bytes):
        raise QueryError("unexpected title or metadata encoding")
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        raise QueryError("invalid text encoding in cloud metadata") from None


def decode_thread(data):
    message = fields(data)
    thread_id = label(message, 14)
    if not UUID.fullmatch(thread_id):
        raise QueryError("unexpected UUID in cloud response")
    return {
        "id": thread_id,
        "title": label(message, 17),
        "thread_source": label(message, 30),
        "parent_thread_id": label(message, 19),
        "forked_from_id": label(message, 11),
        "created_at": first(message, 5),
    }


def rpc(auth, method, query, *, allow_delete=False):
    if method not in ("ListThreads", "ReadThread") and not (allow_delete and method == "DeleteThread"):
        raise QueryError("read-only RPC method required")
    headers = (
        "content-type: application/grpc\n"
        "te: trailers\n"
        f"authorization: Bearer {auth.access_token}\n"
        f"chatgpt-account-id: {auth.account_id}\n"
    )
    with tempfile.TemporaryDirectory(prefix="codex-cloud-rpc-") as temporary:
        folder = Path(temporary)
        request_body = folder / "request"
        response_headers = folder / "headers"
        request_body.write_bytes(struct.pack(">BI", 0, len(query)) + query)
        try:
            reply = subprocess.run(
                ["curl", "--disable", "--silent", "--show-error", "--http2",
                 "--proto", "=https", "--connect-timeout", "8", "--max-time", "22",
                 "--max-filesize", "4000000", "--header", "@-", "--dump-header", str(response_headers),
                 "--data-binary", "@" + str(request_body), SERVICE + method],
                input=headers.encode(), capture_output=True, timeout=25, check=False,
            )
        except FileNotFoundError:
            raise QueryError("curl with HTTP/2 support is unavailable") from None
        except subprocess.TimeoutExpired:
            raise QueryError(f"{method}: request timed out") from None
        response = response_headers.read_text(errors="replace") if response_headers.exists() else ""
    http = re.findall(r"^HTTP/\S+\s+(\d+)", response, re.M)
    grpc = re.findall(r"^grpc-status:\s*(\d+)", response, re.M | re.I)
    if reply.returncode or not http or http[-1] != "200" or not grpc or grpc[-1] != "0":
        raise RPCStatusError(method, http[-1] if http else "unavailable",
                             grpc[-1] if grpc else "unavailable", reply.returncode)
    body = reply.stdout
    if method == "DeleteThread" and not body:
        return {}
    if len(body) < 5 or body[0] != 0 or int.from_bytes(body[1:5], "big") != len(body) - 5:
        raise QueryError(f"{method}: invalid gRPC response framing")
    return fields(body[5:])


def read_rpc(auth, method, query):
    try:
        return rpc(auth, method, query)
    except RPCStatusError as error:
        if error.curl not in (28, 56) and error.http not in ("502", "503", "504"):
            raise
    return rpc(auth, method, query)


def list_cloud_threads(auth, *, archived):
    threads = []
    cursor = b""
    seen_cursors = set()
    for _ in range(10):
        query = (bytes_field(1, cursor) if cursor else b"")
        query += int_field(2, 20) + int_field(3, 2) + int_field(4, 2)
        query += int_field(5, int(archived)) + bytes_field(6, b"")
        response = read_rpc(auth, "ListThreads", query)
        if 1 not in response:
            raise QueryError("ListThreads: missing thread list")
        batch = fields(first(response, 1)).get(1, [])
        threads.extend(decode_thread(data) for data in batch)
        cursor = first(response, 2, b"")
        if not cursor:
            return threads
        if cursor in seen_cursors:
            raise QueryError("ListThreads: repeated page cursor")
        seen_cursors.add(cursor)
    raise QueryError("ListThreads: the list needed more than ten pages")


def read_metadata(auth, thread_id):
    if not UUID.fullmatch(thread_id):
        raise QueryError("thread ID is not a UUID")
    response = read_rpc(auth, "ReadThread", bytes_field(1, thread_id.encode()))
    thread = decode_thread(first(response, 1, b""))
    if thread["id"] != thread_id:
        raise QueryError("ReadThread: returned a different ID")
    thread["archived"] = {0: False, 1: True}.get(first(response, 3))
    return thread


def delete_thread(auth, thread_id):
    if not UUID.fullmatch(thread_id):
        raise QueryError("thread ID is not a UUID")
    rpc(auth, "DeleteThread", bytes_field(1, thread_id.encode()), allow_delete=True)
