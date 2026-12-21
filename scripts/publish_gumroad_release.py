#!/usr/bin/env python3
"""Publish ReaPrettyBrowser release zip to Gumroad cleanly and idempotently."""

from __future__ import annotations

import argparse
import copy
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import urllib.parse
import uuid

DEFAULT_PRODUCT_ID = "3snpW97n4SVIjCbRIyLB4g=="
DEFAULT_PAGE_ID = "FmSenT1_oYVY-sGi5LRJNQ=="
VERSION_RE = re.compile(r"^\d+\.\d+(?:\.\d+)?(?:[.-][A-Za-z0-9.]+)?$")


def expected_asset(tag: str) -> tuple[str, str]:
    """Return (filename, display_name) pair for ReaPrettyBrowser."""
    return (f"ReaPrettyBrowser_{tag}.zip", f"ReaPrettyBrowser_{tag}")


def run_gumroad(args: list[str]) -> str:
    """Invoke the gumroad CLI in non-interactive mode and return stdout."""
    cmd = ["gumroad", *args, "--non-interactive"]
    proc = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8")
    if proc.returncode != 0:
        raise RuntimeError(
            f"Command {' '.join(cmd)} failed with exit code {proc.returncode}:\n"
            f"STDOUT:\n{proc.stdout.strip()}\nSTDERR:\n{proc.stderr.strip()}"
        )
    return proc.stdout


def parse_json_output(raw: str, context: str) -> object:
    """Parse JSON from CLI output, raising a contextual error on failure."""
    try:
        return json.loads(raw)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"Failed to parse JSON from {context}: {exc}\nRaw:\n{raw[:1000]}") from exc


def find_target_page(pages: list[dict], page_id: str) -> dict:
    """Find the target rich-content page dict inside the content array."""
    for page in pages:
        if page.get("page_id") == page_id or page.get("id") == page_id:
            return page
    available = [(p.get("id"), p.get("page_id"), p.get("title")) for p in pages]
    raise RuntimeError(f"Rich content page {page_id!r} not found. Available pages: {available}")


def extract_product_files(product_payload: object) -> list[dict]:
    """Extract product.files list from gumroad products view/update JSON."""
    if not isinstance(product_payload, dict):
        raise RuntimeError(f"Unexpected product payload type: {type(product_payload).__name__}")
    product = product_payload.get("product", product_payload)
    files = product.get("files")
    if not isinstance(files, list):
        raise RuntimeError("Product JSON does not contain a 'files' list")
    return files


def file_tail(entry: dict) -> str:
    """Return URL basename or fallback name for a Gumroad file entry."""
    url_path = urllib.parse.urlparse(str(entry.get("url") or "")).path
    tail = url_path.rsplit("/", 1)[-1]
    return tail or str(entry.get("name") or "")


def is_reapretty_zip(entry: dict | None) -> bool:
    """Return True if a Gumroad file entry is a ReaPrettyBrowser release zip."""
    if not entry:
        return False
    tail = file_tail(entry)
    name = str(entry.get("name") or "")
    return tail.startswith("ReaPrettyBrowser_") or name.startswith("ReaPrettyBrowser_")


def has_published_version(page: dict, tag: str, files_by_id: dict[str, dict]) -> tuple[bool, list[str]]:
    """Return (already_published, embedded_names) for ReaPrettyBrowser tag."""
    filename, display_name = expected_asset(tag)
    published = False
    embedded_names: list[str] = []
    for node in (page.get("description") or {}).get("content") or []:
        if node.get("type") != "fileEmbed":
            continue
        fid = str((node.get("attrs") or {}).get("id") or "")
        entry = files_by_id.get(fid)
        if entry:
            # Gumroad can return only the display name supplied via --file-name.
            tail = file_tail(entry)
            embedded_names.append(tail)
            if tail in (filename, display_name) or entry.get("name") in (filename, display_name):
                published = True
    return published, embedded_names


def write_github_output(key: str, value: str) -> None:
    """Append key=value to GITHUB_OUTPUT when running inside GitHub Actions."""
    output_path = os.environ.get("GITHUB_OUTPUT")
    if not output_path:
        return
    with open(output_path, "a", encoding="utf-8", newline="\n") as fh:
        fh.write(f"{key}={value}\n")


def match_uploaded_file(new_files: list[dict], filename: str, display_name: str) -> str:
    """Find newly uploaded file ID matching filename or display_name."""
    matches = []
    for entry in new_files:
        if not entry.get("id"):
            continue
        url_path = urllib.parse.urlparse(str(entry.get("url") or "")).path
        if url_path.endswith("/" + filename) or entry.get("name") == display_name:
            matches.append(entry)
    if not matches:
        available = [{"id": f.get("id"), "name": f.get("name"), "tail": file_tail(f)} for f in new_files]
        raise RuntimeError(f"Could not match uploaded file {filename!r}. New files: {json.dumps(available)}")
    return str(matches[-1]["id"])


def build_updated_content(
    pages: list[dict],
    page_id: str,
    new_file_id: str,
    files_by_id: dict[str, dict],
) -> list[dict]:
    """Return a deep-copied pages payload with the single ReaPrettyBrowser zip updated."""
    updated_pages = copy.deepcopy(pages)
    page = find_target_page(updated_pages, page_id)
    description = page.setdefault("description", {"type": "doc", "content": []})
    old_nodes: list[dict] = list(description.get("content") or [])

    existing_uid: str | None = None
    for node in old_nodes:
        if node.get("type") != "fileEmbed":
            continue
        attrs = node.get("attrs") or {}
        fid = str(attrs.get("id") or "")
        uid = attrs.get("uid")
        if fid == new_file_id and isinstance(uid, str) and uid:
            existing_uid = uid
            break

    new_embed = {
        "type": "fileEmbed",
        "attrs": {
            "id": new_file_id,
            "uid": existing_uid or str(uuid.uuid4()),
            "collapsed": False,
        },
    }

    new_nodes: list[dict] = []
    inserted = False

    for node in old_nodes:
        if node.get("type") == "fileEmbed":
            fid = str((node.get("attrs") or {}).get("id") or "")
            if fid == new_file_id or is_reapretty_zip(files_by_id.get(fid)):
                if not inserted:
                    new_nodes.append(new_embed)
                    inserted = True
                continue
        new_nodes.append(node)

    if not inserted:
        if new_nodes and new_nodes[-1].get("type") == "paragraph" and not new_nodes[-1].get("content"):
            new_nodes.insert(len(new_nodes) - 1, new_embed)
        else:
            new_nodes.append(new_embed)

    if not new_nodes or new_nodes[-1].get("type") != "paragraph" or new_nodes[-1].get("content"):
        new_nodes.append({"type": "paragraph"})

    embeds = [n for n in new_nodes if n.get("type") == "fileEmbed"]
    embed_ids = [(n.get("attrs") or {}).get("id") for n in embeds]
    if embed_ids != [new_file_id]:
        raise RuntimeError(f"Safety check failed: expected [{new_file_id!r}], got {embed_ids}")

    description["content"] = new_nodes
    return updated_pages


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Publish ReaPrettyBrowser zip to Gumroad.")
    parser.add_argument("--version", required=True, help="Release version or tag (e.g. v1.3.2).")
    parser.add_argument("--assets-dir", help="Directory containing ReaPrettyBrowser_<tag>.zip.")
    parser.add_argument("--product-id", default=DEFAULT_PRODUCT_ID, help="Gumroad product ID.")
    parser.add_argument("--page-id", default=DEFAULT_PAGE_ID, help="Gumroad rich content page ID.")
    parser.add_argument("--force", action="store_true", help="Re-upload even if already published.")
    parser.add_argument("--dry-run", action="store_true", help="Validate asset and transform without uploading.")
    parser.add_argument("--check-only", action="store_true", help="Only check if version is already live.")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    ver = args.version.strip().lstrip("v")
    if not VERSION_RE.match(ver):
        print(f"Invalid version {args.version!r}; expected X.Y or X.Y.Z", file=sys.stderr)
        return 2
    tag = f"v{ver}"

    if not args.check_only and not args.assets_dir:
        print("--assets-dir is required unless --check-only is set", file=sys.stderr)
        return 2

    pages_raw = run_gumroad(["products", "content", "get", args.product_id])
    pages = parse_json_output(pages_raw, "gumroad products content get")
    if not isinstance(pages, list):
        raise RuntimeError(f"Expected list from content get, got {type(pages).__name__}")
    target_page = find_target_page(pages, args.page_id)

    view_raw = run_gumroad(["products", "view", args.product_id, "--json"])
    before_files = extract_product_files(parse_json_output(view_raw, "gumroad products view"))
    files_by_id = {str(f["id"]): f for f in before_files if f.get("id")}

    published, embedded_names = has_published_version(target_page, tag, files_by_id)
    if args.check_only:
        write_github_output("already_published", "true" if published else "false")
        if published:
            print(f"Gumroad already has ReaPrettyBrowser {tag}: {embedded_names}")
        else:
            print(f"Gumroad does not yet have ReaPrettyBrowser {tag}; current: {embedded_names}")
        return 0

    if published and not args.force and not args.dry_run:
        write_github_output("already_published", "true")
        print(f"Gumroad already has ReaPrettyBrowser {tag}; skipping.")
        return 0

    write_github_output("already_published", "false")
    filename, display_name = expected_asset(tag)
    asset_path = Path(args.assets_dir) / filename
    if not asset_path.is_file() or asset_path.stat().st_size == 0:
        raise FileNotFoundError(f"Missing or empty release asset: {asset_path}")

    if args.dry_run:
        simulated = build_updated_content(pages, args.page_id, "dry-run-zip-id", files_by_id)
        embeds = [
            n for n in find_target_page(simulated, args.page_id)["description"]["content"] if n.get("type") == "fileEmbed"
        ]
        print(f"[DRY RUN] Verified local asset {asset_path.name} ({asset_path.stat().st_size} bytes).")
        print(f"[DRY RUN] Simulated {len(embeds)} fileEmbed node on page {args.page_id}.")
        return 0

    before_file_ids = set(files_by_id.keys())
    print(f"Uploading {filename} for ReaPrettyBrowser {tag} to Gumroad...")
    run_gumroad(
        [
            "products",
            "update",
            args.product_id,
            "--page",
            args.page_id,
            "--json",
            "--file",
            str(asset_path),
            "--file-name",
            display_name,
        ]
    )

    after_raw = run_gumroad(["products", "view", args.product_id, "--json"])
    after_files = extract_product_files(parse_json_output(after_raw, "gumroad products view (after upload)"))
    after_files_by_id = {str(f["id"]): f for f in after_files if f.get("id")}
    new_files = [f for f in after_files if str(f.get("id") or "") not in before_file_ids]
    new_file_id = match_uploaded_file(new_files, filename, display_name)

    refetched_raw = run_gumroad(["products", "content", "get", args.product_id])
    refetched_pages = parse_json_output(refetched_raw, "gumroad products content get (post-upload)")
    if not isinstance(refetched_pages, list):
        raise RuntimeError(f"Expected list from post-upload content get, got {type(refetched_pages).__name__}")

    updated_pages = build_updated_content(refetched_pages, args.page_id, new_file_id, after_files_by_id)

    with tempfile.NamedTemporaryFile(
        mode="w", suffix=".json", prefix="gumroad-content-", encoding="utf-8", delete=False
    ) as tmp:
        json.dump(updated_pages, tmp, indent=2)
        tmp.write("\n")
        tmp_path = Path(tmp.name)

    try:
        run_gumroad(["products", "content", "set", args.product_id, str(tmp_path), "--dry-run"])
        run_gumroad(["products", "content", "set", args.product_id, str(tmp_path), "--yes"])
    finally:
        tmp_path.unlink(missing_ok=True)

    verified_raw = run_gumroad(["products", "content", "get", args.product_id])
    verified_pages = parse_json_output(verified_raw, "gumroad products content get (verify)")
    if not isinstance(verified_pages, list):
        raise RuntimeError("Unexpected response from post-set verification")
    verified_page = find_target_page(verified_pages, args.page_id)
    ok, final_names = has_published_version(verified_page, tag, after_files_by_id)
    embedded_ids = [
        str((node.get("attrs") or {}).get("id"))
        for node in (verified_page.get("description") or {}).get("content") or []
        if node.get("type") == "fileEmbed"
    ]
    if not ok or embedded_ids != [new_file_id]:
        raise RuntimeError(f"Verification failed after content set: embeds={final_names}")

    print(f"Published ReaPrettyBrowser {tag} to Gumroad: {final_names}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
