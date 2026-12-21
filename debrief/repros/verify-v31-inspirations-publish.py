#!/usr/bin/env python3
"""Logged-out verification for the 2026-12-21 agy-cu v3.1.0 LinkedIn and X launch posts."""

from __future__ import annotations

import argparse
import json
import subprocess
import sys


def curl_text(url: str, user_agent: str | None = None) -> str:
    cmd = ["curl", "-sL", "--max-time", "20"]
    if user_agent:
        cmd.extend(["-A", user_agent])
    cmd.append(url)
    res = subprocess.run(
        cmd,
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode != 0:
        raise RuntimeError(f"curl failed ({res.returncode}) for {url}: {res.stderr.strip()}")
    return res.stdout


def curl_redirect(url: str) -> str:
    res = subprocess.run(
        ["curl", "-s", "--max-time", "20", "-o", "/dev/null", "-w", "%{redirect_url}", url],
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode != 0:
        raise RuntimeError(f"curl redirect failed ({res.returncode}) for {url}")
    return res.stdout.strip()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--linkedin-url",
        default="https://www.linkedin.com/feed/update/urn:li:activity:7540877603138654209/",
    )
    parser.add_argument("--x-status", default="2135111796101157170")
    parser.add_argument("--tco-url", default="https://t.co/WRU646iugr")
    parser.add_argument(
        "--expected-repo",
        default="https://github.com/jsharpe-8020/agy-computer-use",
    )
    args = parser.parse_args()

    errors: list[str] = []

    # 1. LinkedIn signed-out HTML check
    li_html = curl_text(args.linkedin_url, user_agent="Mozilla/5.0")
    li_needles = [
        "Computer use lets an AI model click buttons",
        "Antigravity coding agent",
        "511/511",
        "Fault #14",
        "github.com/jsharpe-8020/agy-computer-use",
    ]
    for needle in li_needles:
        ok = needle in li_html
        print(f"LI  [{ 'OK' if ok else 'FAIL' }] {needle}")
        if not ok:
            errors.append(f"LinkedIn HTML missing: {needle}")

    # 2. X server-side media + text check via vxtwitter API
    x_raw = curl_text(f"https://api.vxtwitter.com/8020principal/status/{args.x_status}")
    try:
        x_data = json.loads(x_raw)
    except json.JSONDecodeError as exc:
        print(f"X   [FAIL] invalid JSON: {exc}")
        errors.append("X API returned invalid JSON")
        x_data = {}

    if x_data:
        has_media = x_data.get("hasMedia") is True
        media_list = x_data.get("media_extended") or []
        size = (media_list[0].get("size") or {}) if media_list else {}
        dims_ok = size.get("width") == 1344 and size.get("height") == 756
        text_ok = (x_data.get("text") or "").startswith(
            "Computer use lets an AI click, type, and run your Mac apps."
        )
        print(f"X   [{ 'OK' if has_media else 'FAIL' }] hasMedia={has_media}")
        print(f"X   [{ 'OK' if dims_ok else 'FAIL' }] media_size={size}")
        print(f"X   [{ 'OK' if text_ok else 'FAIL' }] opening_text_match={text_ok}")
        if not has_media:
            errors.append("X post missing media")
        if not dims_ok:
            errors.append(f"X post media dimensions mismatch: {size}")
        if not text_ok:
            errors.append("X post opening text mismatch")

    # 3. t.co redirect check
    redirect = curl_redirect(args.tco_url)
    redir_ok = redirect == args.expected_repo
    print(f"TCO [{ 'OK' if redir_ok else 'FAIL' }] {args.tco_url} -> {redirect or '<none>'}")
    if not redir_ok:
        errors.append(f"t.co redirect mismatch: got {redirect!r}, expected {args.expected_repo!r}")

    if errors:
        print("RESULT: FAIL (" + "; ".join(errors) + ")")
        return 1
    print("RESULT: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
