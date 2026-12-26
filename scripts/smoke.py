"""Exercise the installed CLI and stdio MCP over real loopback SMTP and HTTP."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BIN = str(Path(sys.argv[1]).resolve())
DEMO = str(ROOT / "examples" / "booking.py")


def execute(*args, env, expected=0):
    result = subprocess.run(args, text=True, env=env, capture_output=True, timeout=25)
    if result.returncode != expected:
        raise RuntimeError(f"{args[0]} exited {result.returncode}. {result.stderr}")
    return result.stdout


def cli(env):
    execute(sys.executable, DEMO, env=env)
    matched = json.loads(execute(BIN, "wait", "--tag", "variant-b", "--json", env=env))
    assert matched["ok"] and matched["matched"]
    execute(BIN, "check", matched["message"], "--contains", "HL-2841",
            "--links", "1", "--require-text", "--https-only", env=env)
    result = json.loads(execute(
        BIN, "compare", "--experiment", "cabin-confirmation",
        "--variant", "variant-a", "--variant", "variant-b", "--contains", "HL-2841",
        "--links", "1", "--require-text", "--https-only", "--json", env=env, expected=1))
    assert [variant["ok"] for variant in result["variants"]] == [False, True]
    assert set(result["variants"][0]["failed"]) == {"plainText", "httpsOnly"}
    assert result["variants"][0]["inspection"]["warnings"] == 2
    print("CLI booking comparison passed. A met two checks and B met all four.")


def mcp(env):
    proc = subprocess.Popen([BIN, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            env=env, text=True)
    serial = 0

    def rpc(method, params):
        nonlocal serial
        serial += 1
        data = {"jsonrpc": "2.0", "method": method, "params": params, "id": serial}
        print(json.dumps(data), file=proc.stdin, flush=True)
        reply = json.loads(proc.stdout.readline())
        assert reply["id"] == serial and "result" in reply, reply
        return reply["result"]

    def call(tool, **fields):
        result = rpc("tools/call", {"name": tool, "arguments": fields})
        assert not result["isError"], result
        return result["structuredContent"]

    try:
        rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                           "clientInfo": {"name": "smoke", "version": "1"}})
        print('{"jsonrpc":"2.0","method":"notifications/initialized"}', file=proc.stdin, flush=True)
        assert len(rpc("tools/list", {})["tools"]) >= 8
        run = call("start_run", project="Harbour", name="MCP booking")
        rid = run["run"]
        assert not call("list_mail", run=rid)["messages"], "An unrelated capture appeared"
        execute(sys.executable, DEMO, env={**env, "SMTP_HOST": run["smtpHost"],
                                          "SMTP_PORT": str(run["smtpPort"])})
        match = call("wait_for_mail", run=rid, tags=["checkout", "variant-a"], timeoutMs=1000)
        capture = match["message"]
        assert call("inspect_mail", run=rid, id=capture)["inspection"]["warnings"] == 2
        call("check_mail", run=rid, id=capture, contains="HL-2841", links=1)
        call("compare_mail", run=rid, experiment="cabin-confirmation",
             variants=["variant-a", "variant-b"], checks={"contains": "HL-2841", "links": 1})
        call("tag_mail", run=rid, id=capture, tags=["reviewed"])
        assert call("list_mail", run=rid, tags=["reviewed"])["messages"][0]["message"] == capture
        call("end_run", run=rid)
        print("All eight MCP tools passed on a fresh run.")
    finally:
        proc.stdin.close()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        assert proc.returncode == 0


def main():
    with tempfile.TemporaryDirectory() as root:
        service = subprocess.Popen([BIN, "serve", "--data-dir", root, "--http", "127.0.0.1:0",
                                    "--smtp", "127.0.0.1:0"], stderr=subprocess.PIPE, text=True)
        try:
            address = service.stderr.readline().split()[-1]
            assert address.startswith("http://127.0.0.1:")
            env = {**os.environ, "MCATCH_URL": address}
            print(execute(BIN, "run", "--project", "Harbour", "--name", "CLI booking", "--",
                          sys.executable, __file__, BIN, "child", env=env).strip())
            mcp(env)
        finally:
            service.terminate()
            service.wait(timeout=10)


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[2] == "child":
        cli(os.environ)
    else:
        main()
