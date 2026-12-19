#!/usr/bin/env python3
"""Logged-out public verification for the v2.5.0 DeepSeek CLI x agy-cu launch."""
import sys
import urllib.request
import urllib.error


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def fetch_text(url, timeout=15):
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.status, resp.read().decode("utf-8", errors="ignore")


def check_redirect(url, expected_target, timeout=15):
    opener = urllib.request.build_opener(NoRedirect)
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    try:
        resp = opener.open(req, timeout=timeout)
        loc = resp.headers.get("Location", "")
        code = resp.status
    except urllib.error.HTTPError as e:
        loc = e.headers.get("Location", "")
        code = e.code
    ok = loc.rstrip("/") == expected_target.rstrip("/")
    return ok, code, loc


def main():
    bad_mode = "--bad-url" in sys.argv
    li_url = (
        "https://www.linkedin.com/feed/update/urn:li:ugcPost:0000000000000000001/"
        if bad_mode
        else "https://www.linkedin.com/feed/update/urn:li:ugcPost:7539933369736871937/"
    )
    tco_url = "https://t.co/WRU646iugr"
    gh_url = "https://github.com/jsharpe-8020/agy-computer-use"
    expected_gh = "https://github.com/jsharpe-8020/agy-computer-use"

    ok = True
    try:
        st, body = fetch_text(li_url)
        has_phrase = "DeepSeek ships computer use" in body
        print(f"LINKEDIN status={st} has_phrase={has_phrase} url={li_url}")
        if st != 200 or not has_phrase:
            ok = False
    except Exception as e:
        print(f"LINKEDIN ERROR url={li_url} err={e}")
        ok = False

    r_ok, r_code, r_loc = check_redirect(tco_url, expected_gh)
    print(f"X_TCO status={r_code} ok={r_ok} location={r_loc}")
    if not r_ok:
        ok = False

    try:
        st, body = fetch_text(gh_url)
        has_v25 = ("237/237" in body) or ("v2.5.0" in body) or ("2.5.0" in body)
        print(f"GITHUB status={st} has_v25={has_v25} url={gh_url}")
        if st != 200 or not has_v25:
            ok = False
    except Exception as e:
        print(f"GITHUB ERROR url={gh_url} err={e}")
        ok = False

    print("SUMMARY:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
