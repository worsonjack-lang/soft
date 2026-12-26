import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import HTTPRedirectHandler, Request, build_opener

from cloud_rpc import QueryError, RPCStatusError, UUID, delete_thread, list_cloud_threads, load_auth, read_metadata


LEGACY_URL = "https://chatgpt.com/backend-api/wham/tasks/list"
LEGACY_ID = re.compile(r"task_e_[A-Za-z0-9_-]+\Z")


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def legacy_archive(auth):
    opener = build_opener(NoRedirect())
    entries = []
    parameters = {"limit": 20, "task_filter": "archived"}
    seen_cursors = set()
    for _ in range(10):
        request = Request(f"{LEGACY_URL}?{urlencode(parameters)}", headers={
            "Authorization": f"Bearer {auth.access_token}",
            "ChatGPT-Account-Id": auth.account_id,
            "Accept": "application/json",
        })
        try:
            with opener.open(request, timeout=12) as response:
                page = json.loads(response.read(4_000_000))
        except HTTPError as error:
            return entries, f"legacy archive query returned HTTP {error.code}"
        except (URLError, TimeoutError, ValueError):
            return entries, "legacy archive query did not return a readable response"
        if not isinstance(page, dict) or not isinstance(page.get("items"), list):
            return entries, "unexpected legacy archive response"
        for row in page["items"]:
            if not isinstance(row, dict):
                return entries, "unexpected legacy task record"
            task = row.get("task")
            if not isinstance(task, dict):
                task = row
            task_id = task.get("id") or task.get("task_id") or row.get("task_id")
            if not isinstance(task_id, str) or not LEGACY_ID.fullmatch(task_id):
                return entries, "legacy archive returned an unrecognized task identifier"
            title = task.get("title") or row.get("title") or ""
            entries.append({"id": task_id, "title": title if isinstance(title, str) else ""})
        cursor = page.get("cursor") or page.get("next_cursor")
        if not cursor:
            return entries, None
        if not isinstance(cursor, str) or cursor in seen_cursors:
            return entries, "legacy archive returned an invalid or repeated page cursor"
        seen_cursors.add(cursor)
        parameters["cursor"] = cursor
    return entries, "legacy archive pagination exceeded ten pages"


def review_entry(auth, row):
    try:
        detail = read_metadata(auth, row["id"])
    except QueryError as error:
        return {"id": row["id"], "title": row["title"], "archived": None, "error": str(error)}
    return {"id": detail["id"], "title": detail["title"], "created_at": detail["created_at"],
            "archived": detail["archived"], "thread_source": detail["thread_source"]}


def list_for_review(auth, snapshot_path):
    with ThreadPoolExecutor(max_workers=2) as pool:
        native = pool.submit(list_cloud_threads, auth, archived=True)
        legacy = pool.submit(legacy_archive, auth)
        try:
            native_entries = native.result()
            native_error = None
        except QueryError as error:
            native_entries = []
            native_error = str(error)
        legacy_entries, legacy_error = legacy.result()
    with ThreadPoolExecutor(max_workers=4) as pool:
        entries = list(pool.map(lambda row: review_entry(auth, row), native_entries))
    confirmed_archive = [row for row in entries if row["archived"] is True]
    uncertain = [row for row in entries if row["archived"] is not True]
    snapshot = {"account": auth.account_fingerprint, "archive": confirmed_archive}
    with os.fdopen(os.open(snapshot_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="utf-8") as file:
        json.dump(snapshot, file, ensure_ascii=False)
    return {"archive": confirmed_archive, "unverified": uncertain, "native_error": native_error,
            "legacy_archive": legacy_entries, "legacy_error": legacy_error}


def load_selection(auth, snapshot_path, confirmed_ids):
    snapshot = json.loads(snapshot_path.read_text(encoding="utf-8"))
    if not isinstance(snapshot, dict) or snapshot.get("account") != auth.account_fingerprint:
        raise QueryError("the reviewed list belongs to a different account or workspace")
    if len(set(confirmed_ids)) != len(confirmed_ids) or any(not UUID.fullmatch(item) for item in confirmed_ids):
        raise QueryError("provide distinct, complete cloud UUIDs from the reviewed list")
    archive = snapshot.get("archive")
    if not isinstance(archive, list) or any(
        not isinstance(row, dict) or not isinstance(row.get("id"), str)
        or not isinstance(row.get("title"), str) or row.get("archived") is not True
        for row in archive
    ):
        raise QueryError("invalid reviewed archive snapshot")
    reviewed = {row["id"]: row for row in archive}
    if len(reviewed) != len(archive) or any(thread_id not in reviewed for thread_id in confirmed_ids):
        raise QueryError("a confirmed ID is missing from the reviewed archive snapshot")
    return {thread_id: reviewed[thread_id]["title"] for thread_id in confirmed_ids}


def inventory(auth):
    with ThreadPoolExecutor(max_workers=2) as pool:
        archived = pool.submit(list_cloud_threads, auth, archived=True)
        active = pool.submit(list_cloud_threads, auth, archived=False)
        return (
            {row["id"]: row for row in archived.result()},
            {row["id"]: row for row in active.result()},
        )


def lookup(auth, thread_id):
    try:
        return read_metadata(auth, thread_id)
    except RPCStatusError as error:
        if (error.http, error.grpc, error.curl) == ("200", "5", 0):
            return None
        raise


def delete_confirmed(auth, thread_id, title, listed, active, dependents):
    result = {"id": thread_id, "title": title}
    try:
        live = lookup(auth, thread_id)
        if live is None:
            return {**result, "status": "already_absent"}
        if not listed or active or live["archived"] is not True or live["title"] != title:
            raise QueryError("the title or archive status no longer matches the reviewed entry")
        if live["thread_source"] != "user":
            raise QueryError("this interface is verified only for user-created cloud conversations")
        if dependents:
            raise QueryError("an unconfirmed conversation is attached to or forked from this target")
    except QueryError as error:
        return {**result, "status": "skipped", "reason": str(error)}

    try:
        delete_thread(auth, thread_id)
        result["delete_accepted"] = True
    except QueryError as error:
        result.update(delete_accepted=False, delete_error=str(error))
    try:
        if lookup(auth, thread_id) is None:
            result["status"] = "deleted" if result["delete_accepted"] else "absent_after_request"
            result["read_back"] = "not_found"
        else:
            result.update(status="still_present", read_back="present")
    except QueryError as error:
        result.update(status="unverified", verification_error=str(error))
    return result


def delete_from_review(auth, targets):
    archive_before, active_before = inventory(auth)
    other_rows = [row for item, row in (archive_before | active_before).items() if item not in targets]
    results = []
    for thread_id, title in targets.items():
        related = any(thread_id in (row["parent_thread_id"], row["forked_from_id"]) for row in other_rows)
        listed = archive_before.get(thread_id)
        results.append(delete_confirmed(auth, thread_id, title, listed and listed["title"] == title,
                                        thread_id in active_before, related))

    try:
        archive_after, active_after = inventory(auth)
        verification_error = None
    except QueryError as error:
        archive_after, active_after = None, None
        verification_error = str(error)
    for result in results:
        absent = None
        if verification_error is None:
            absent = result["id"] not in archive_after and result["id"] not in active_after
        result["absent_from_lists"] = absent
        if result["status"] in ("deleted", "already_absent", "absent_after_request") and absent is not True:
            result.update(status="unverified", verification_error=verification_error or
                          "the thread still appears in a cloud list")
    if verification_error is not None:
        return {"results": results, "list_verification_error": verification_error}
    return {
        "results": results,
        "archive_count": len(archive_after),
        "other_archived_still_listed": (archive_before.keys() - targets.keys()).issubset(archive_after),
        "previous_active_still_listed": active_before.keys() <= active_after.keys(),
    }


def main():
    parser = argparse.ArgumentParser(description="Review and delete confirmed archived Codex Cloud conversations")
    commands = parser.add_subparsers(dest="command", required=True)
    list_parser = commands.add_parser("list", help="Read archived conversations and save a review snapshot")
    list_parser.add_argument("--snapshot", required=True, type=Path)
    delete_parser = commands.add_parser("delete", help="Delete only the explicitly confirmed archived UUIDs")
    delete_parser.add_argument("--snapshot", required=True, type=Path)
    delete_parser.add_argument("--confirmed-id", required=True, action="append")
    args = parser.parse_args()
    try:
        auth = load_auth()
        if args.command == "list":
            result = list_for_review(auth, args.snapshot)
        else:
            selection = load_selection(auth, args.snapshot, args.confirmed_id)
            result = delete_from_review(auth, selection)
        print(json.dumps(result, ensure_ascii=False, indent=2))
    except (QueryError, OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
