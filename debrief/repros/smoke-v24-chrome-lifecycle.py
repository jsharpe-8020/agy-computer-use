import json
import os
import subprocess
import sys
import time

BIN = os.path.expanduser("~/.gemini/config/plugins/computer-use/bin/agy-cu")


class MCPClient:
    def __init__(self):
        self.proc = subprocess.Popen(
            [BIN],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        self.next_id = 1

    def call(self, method, params):
        req_id = self.next_id
        self.next_id += 1
        line = json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
        self.proc.stdin.write(line + "\n")
        self.proc.stdin.flush()
        while True:
            out = self.proc.stdout.readline()
            if not out:
                err = self.proc.stderr.read()
                raise RuntimeError(f"EOF from agy-cu waiting for id={req_id}; stderr={err}")
            out = out.strip()
            if not out:
                continue
            msg = json.loads(out)
            if msg.get("id") == req_id:
                return msg

    def tool(self, name, args):
        resp = self.call("tools/call", {"name": name, "arguments": args})
        if "error" in resp:
            raise AssertionError(f"{name} JSON-RPC error: {resp['error']}")
        res = resp["result"]
        text = res["content"][0]["text"]
        payload = json.loads(text)
        if res.get("isError"):
            raise AssertionError(f"{name} returned isError=True: {payload}")
        return payload

    def close_eof(self):
        self.proc.stdin.close()
        rc = self.proc.wait(timeout=15)
        stderr = self.proc.stderr.read()
        self.proc.stdout.close()
        self.proc.stderr.close()
        return rc, stderr


def main():
    # --- Flow A: new_tab -> omitted tab_id eval -> cu_release ---
    c1 = MCPClient()
    init = c1.call("initialize", {"protocolVersion": "2024-11-05"})["result"]
    ver = tuple(int(p) for p in init["serverInfo"]["version"].split(".")[:3])
    assert ver >= (2, 4, 0), init

    tools = c1.call("tools/list", {})["result"]["tools"]
    by_name = {t["name"]: t["inputSchema"]["properties"] for t in tools}
    assert set(["new_window", "close_tab", "close_window"]).issubset(by_name["cu_chrome"]["action"]["enum"])
    assert "close" in by_name["cu_apps"]["action"]["enum"]
    assert "close_chrome" in by_name["cu_release"] and "close_apps" in by_name["cu_release"]

    tabs_before = c1.tool("cu_chrome", {"action": "tabs"})
    baseline_ids = sorted(int(t["tab_id"]) for t in tabs_before["tabs"])
    print(f"Baseline Chrome tab count: {len(baseline_ids)}")

    t0 = time.monotonic()
    opened = c1.tool("cu_chrome", {
        "action": "new_tab",
        "url": "https://example.com",
        "background": True,
        "wait_ready": True,
    })
    dt_open = time.monotonic() - t0
    print(f"Flow A new_tab: {json.dumps(opened)} (elapsed={dt_open:.3f}s)")
    assert opened["ok"] is True
    assert opened["tab_id"] > 0
    assert opened["ephemeral"] is True
    assert opened["owned"] is True
    assert opened["timed_out"] is False
    tab_id_a = int(opened["tab_id"])

    ev = c1.tool("cu_chrome", {"action": "eval", "js": "document.title"})
    print(f"Flow A auto-targeted eval (no tab_id): {json.dumps(ev)}")
    assert ev["ok"] is True
    assert ev["result"] == "Example Domain"
    assert int(ev["tab_id"]) == tab_id_a
    assert int(ev["chrome_window_id"]) > 0

    rel = c1.tool("cu_release", {})
    print(f"Flow A cu_release: {json.dumps(rel)}")
    assert rel["ok"] is True
    closed_ids = [int(x) for x in rel.get("closed_tab_ids", [])]
    assert tab_id_a in closed_ids, f"Expected {tab_id_a} in {closed_ids}"

    tabs_after_a = c1.tool("cu_chrome", {"action": "tabs"})
    after_a_ids = sorted(int(t["tab_id"]) for t in tabs_after_a["tabs"])
    assert after_a_ids == baseline_ids, f"Tabs changed! before={baseline_ids}, after={after_a_ids}"
    rc1, err1 = c1.close_eof()
    assert rc1 == 0, f"Flow A exited with {rc1}: {err1}"
    print("Flow A PASS")

    # --- Flow B: new_window -> close_window -> EOF tab cleanup ---
    c2 = MCPClient()
    c2.call("initialize", {"protocolVersion": "2024-11-05"})
    t1 = time.monotonic()
    nw = c2.tool("cu_chrome", {
        "action": "new_window",
        "url": "https://example.com",
        "background": True,
        "wait_ready": True,
    })
    dt_nw = time.monotonic() - t1
    print(f"Flow B new_window: {json.dumps(nw)} (elapsed={dt_nw:.3f}s)")
    assert nw["ok"] is True
    assert int(nw["chrome_window_id"]) > 0
    assert int(nw["tab_id"]) > 0
    assert nw["ephemeral"] is True
    assert nw["owned"] is True
    win_id_b = int(nw["chrome_window_id"])

    cw = c2.tool("cu_chrome", {"action": "close_window", "chrome_window_id": win_id_b})
    print(f"Flow B close_window: {json.dumps(cw)}")
    assert cw["ok"] is True

    nt2 = c2.tool("cu_chrome", {
        "action": "new_tab",
        "url": "https://example.com",
        "background": True,
        "wait_ready": True,
    })
    print(f"Flow B EOF scratch new_tab: {json.dumps(nt2)}")
    eof_tab_id = int(nt2["tab_id"])
    assert eof_tab_id > 0

    rc2, err2 = c2.close_eof()
    assert rc2 == 0, f"Flow B exited with {rc2}: {err2}"
    print(f"Flow B EOF process exited cleanly rc={rc2}")

    # Verify with a fresh session that both Flow B resources are gone and user tabs untouched
    c3 = MCPClient()
    c3.call("initialize", {"protocolVersion": "2024-11-05"})
    tabs_final = c3.tool("cu_chrome", {"action": "tabs"})
    final_ids = sorted(int(t["tab_id"]) for t in tabs_final["tabs"])
    assert eof_tab_id not in final_ids, f"EOF scratch tab {eof_tab_id} leaked!"
    assert final_ids == baseline_ids, f"Final tabs mismatch! before={baseline_ids}, final={final_ids}"
    rc3, err3 = c3.close_eof()
    assert rc3 == 0, f"Flow C exited with {rc3}: {err3}"
    print("Flow B + EOF cleanup PASS (baseline tabs 100% intact)")


if __name__ == "__main__":
    main()
