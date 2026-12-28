#!/usr/bin/env python3
"""Run an actual helper against three disposable devhosts. Persist only redacted checks."""
import argparse
import hashlib
import http.client
import json
import os
from pathlib import Path
import selectors
import socket
import sqlite3
import stat
import subprocess
import tempfile
import uuid


class ProbeFailure(Exception):
    pass


def require(value, message):
    if not value:
        raise ProbeFailure(message)


def exercise(helper, host, scratch, results, permission):
    # macOS limits sockaddr_un.sun_path to 103 usable bytes.
    with tempfile.TemporaryDirectory(prefix="h", dir=scratch) as temporary:
        root = Path(temporary).resolve()
        workspace = root / "w"
        sock = workspace / "agent.sock"
        require(len(os.fsencode(sock)) <= 103, "shorten --scratch for the Unix socket")
        home, tmp = root / "home", root / "tmp"
        for directory in (home, tmp):
            directory.mkdir(mode=0o700)
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(home), CFFIXED_USER_HOME=str(home),
                   TMPDIR=str(tmp) + "/", SHADOWNOTES_WORKSPACE=str(workspace),
                   SHADOWNOTES_SOCKET=str(sock), SHADOWNOTES_DISABLE_PET="1")
        synthetic = []
        def check(name, result):
            results.append({"permission": permission, "check": name, "passed": bool(result)})
            require(result, f"{permission} / {name}")

        def run(*arguments, expected=0, token=None, lines=None):
            local = dict(env)
            if token is not None:
                local["SHADOWNOTES_TOKEN"] = token
            raw = None if lines is None else "".join(json.dumps(r) + "\n" for r in lines)
            outcome = subprocess.run([helper, *arguments], env=local, cwd=root, input=raw,
                                     text=True, capture_output=True, timeout=30)
            for item in synthetic:
                require(item not in outcome.stdout + outcome.stderr, "sensitive helper output")
            require(outcome.returncode == expected, f"{arguments[0]} exit {outcome.returncode}, expected {expected}")
            if lines is not None:
                return [json.loads(line) for line in outcome.stdout.splitlines()]
            return json.loads(outcome.stdout)

        process = subprocess.Popen([host, workspace, "--seed", "--permission", permission, "--http", "0"],
                                   env=env, cwd=root, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(process.stdout, selectors.EVENT_READ)
                require(ready.select(timeout=30), "devhost startup deadline")
                line = process.stdout.readline(4096)
            require(line.endswith(b"\n"), "devhost handshake missing")
            fixture = json.loads(line)
            token = fixture.pop("token")
            synthetic.extend([token, fixture["privateNoteId"], fixture["privateNotebookId"], "Private anemone diary",
                              "Synthetic private note that is never shared."])
            check("isolated socket and library", Path(fixture["socket"]).resolve() == sock and sock.is_socket()
                  and stat.S_IMODE(sock.stat().st_mode) == 0o600 and stat.S_IMODE(workspace.stat().st_mode) == 0o700
                  and (workspace / "ShadowNotes.sqlite").is_file())
            check("no inherited token", run("status", expected=4)["error"]["code"] == "unauthorized")
            credential = root / "temporary-credential"
            credential.write_text(token)
            credential.chmod(0o600)
            try:
                identity = run("status", "--token-file", str(credential))
                check("protected credential file", identity.get("ok") is True and permission in json.dumps(identity))
                # This file holds only the disposable devhost token.
                credential.chmod(0o640)
                run("status", "--token-file", str(credential), expected=4)
                check("excess credential file permissions refused", True)
            finally:
                credential.unlink(missing_ok=True)

            check("CLI reads shared notebook", fixture["sharedNotebookId"] in json.dumps(run("list-notebooks", token=token)))
            shared = run("search", "anemone", token=token)
            check("CLI scoped search", fixture["noteId"] in json.dumps(shared))
            existing = run("get-note", fixture["noteId"], token=token)
            check("CLI read actual fixture", "limpets" in json.dumps(existing))
            unknown = run("get-note", fixture["privateNoteId"], expected=6, token=token)
            check("CLI unshared object indistinguishable from missing", unknown["error"]["code"] == "not_found")
            doctor = run("doctor", token=token)
            check("CLI diagnostic redaction", isinstance(doctor, dict))
            request = dict(v=1, token=token, client={"name": "Offline fixture", "version": "1", "transport": "cli"})
            def direct(tool, parameters, key=None):
                identifier = str(uuid.uuid4())
                payload = dict(request, id=identifier, tool="shadownotes_" + tool, arguments=parameters)
                if key:
                    payload["idempotencyKey"] = key
                with socket.socket(socket.AF_UNIX) as channel:
                    channel.settimeout(15)
                    channel.connect(str(sock))
                    channel.sendall((json.dumps(payload) + "\n").encode())
                    with channel.makefile("rb") as reader:
                        raw_reply = reader.readline(2 ** 20).decode()
                require(all(x not in raw_reply for x in synthetic), "sensitive socket reply")
                parsed = json.loads(raw_reply)
                require(parsed["id"] == identifier, "socket request ID mismatch")
                return parsed
            check("Unix newline framing and scoped read", "limpets" in json.dumps(direct("get_note", {"id": fixture["noteId"]})))
            check("Unix denies private lookup", direct("get_note", {"id": fixture["privateNoteId"]})["error"]["code"] == "not_found")
            params = {"notebookId": fixture["sharedNotebookId"], "title": "Private payload marker 0879", "markdown": "Synthetic packet"}
            proposed = direct("propose_note", params, "offline-idempotent")
            if permission == "readOnly":
                check("read-only proposal refused", proposed["error"]["code"] == "forbidden")
            else:
                check("write requires a pending suggestion", proposed["ok"] and "pending" in json.dumps(proposed))
                repeated = direct("propose_note", params, "offline-idempotent")
                check("replayed valid request creates one suggestion", repeated["result"] == proposed["result"])
                check("no automatic human-note changes", run("get-note", fixture["noteId"], token=token) == existing)

            def call_http(method, path, *, auth=True, body=None, expected=200):
                connection = http.client.HTTPConnection("127.0.0.1", fixture["httpPort"], timeout=10)
                try:
                    headers = {"Content-Type": "application/json"}
                    if auth:
                        headers["Authorization"] = "Bearer " + token
                    connection.request(method, path, json.dumps(body) if body is not None else None, headers)
                    response = connection.getresponse()
                    content = response.read().decode()
                    require(response.status == expected, f"HTTP {path} returned {response.status}")
                    require(all(item not in content for item in synthetic), "sensitive HTTP reply")
                    return json.loads(content)
                finally:
                    connection.close()

            call_http("GET", "/v1/status", auth=False, expected=401)
            check("loopback HTTP requires consent", True)
            check("loopback status", permission in json.dumps(call_http("GET", "/v1/status")))
            check("loopback search", fixture["noteId"] in json.dumps(call_http(
                "POST", "/v1/tools/shadownotes_search", body={"query": "anemone"})))
            call_http("POST", "/v1/tools/shadownotes_get_note", body={"id": fixture["privateNoteId"]}, expected=404)
            check("loopback private item hidden", True)

            def rpc(number, method, **parameters):
                return dict(jsonrpc="2.0", id=number, method=method, params=parameters)

            hello = rpc(1, "initialize", protocolVersion="2025-11-25", capabilities={},
                        clientInfo=dict(name="Offline acceptance", version="1"))
            tools = rpc(2, "tools/list")
            find = rpc(3, "tools/call", name="shadownotes_search", arguments={"query": "anemone"})
            deny = rpc(4, "tools/call", name="shadownotes_get_note", arguments={"id": fixture["privateNoteId"]})
            replies = run("mcp", token=token, lines=[hello, {"jsonrpc": "2.0", "method": "notifications/initialized"},
                                                    tools, find, deny, rpc(5, "resources/list"), rpc(6, "prompts/list")])
            by_id = {row["id"]: row["result"] for row in replies if "id" in row and "result" in row}
            check("MCP initialize and notifications", sorted(by_id) == list(range(1, 7)) and len(replies) == 6)
            check("MCP offers only tools", list(by_id[1]["capabilities"]) == ["tools"] and
                  by_id[5]["resources"] == [] and by_id[6]["prompts"] == [])
            names = {row["name"] for row in by_id[2]["tools"]}
            check("MCP tool catalog", {"shadownotes_get_note", "shadownotes_search", "shadownotes_status"} <= names)
            check("MCP scoped tool success", by_id[3]["isError"] is False and
                  fixture["noteId"] in json.dumps(by_id[3]["structuredContent"]))
            check("MCP scoped tool denial", by_id[4]["isError"] is True and
                  by_id[4]["structuredContent"]["error"]["code"] == "not_found")
            meta = {"io.modelcontextprotocol/protocolVersion": "2026-07-28"}
            newer = run("mcp", token=token, lines=[rpc(7, "server/discover", _meta=meta),
                                                  rpc(8, "tools/list", _meta=meta)])
            check("MCP discovery", len(newer) == 2 and "result" in newer[0] and
                  {r["name"] for r in newer[1]["result"]["tools"]} == names)

            db = sqlite3.connect((workspace / "ShadowNotes.sqlite").as_uri() + "?mode=ro", uri=True, timeout=6)
            try:
                history = db.execute("SELECT tool,summary,succeeded,error_code FROM agent_activity").fetchall()
                logged = json.dumps(history)
                check("activity logged and redacted", len(history) >= 6 and all(value not in logged for value in
                      synthetic + ["anemone", params["title"], params["markdown"], "Tide pools", str(root)]))
                check("one pending write or zero for read-only",
                      db.execute("SELECT COUNT(*) FROM proposals WHERE status='pending'").fetchone()[0] ==
                      (0 if permission == "readOnly" else 1))
                check("handshake recorded", db.execute("SELECT last_handshake_at FROM agent_clients").fetchone()[0] is not None)
                check("credential not stored in plain text", token not in json.dumps(
                      db.execute("SELECT token_hash,token_salt FROM agent_clients").fetchall(), default=str))
                # Retry the same edit through the packaged MCP executable. Neither
                # permission denial nor a pending proposal may mutate the source note.
                edit = dict(noteId=fixture["noteId"], expectedRevision=existing["result"]["revision"],
                            operations=[dict(op="set_title", title="Unapproved title")],
                            idempotencyKey="proposed-edit-01")
                batch = [hello, {"jsonrpc":"2.0", "method":"notifications/initialized"}]
                batch.extend(rpc(i, "tools/call", name="shadownotes_propose_edit", arguments=edit) for i in [9,10])
                edits = run("mcp", token=token, lines=batch)
                responses = {r["id"]:r["result"] for r in edits if r.get("id") in [9,10]}
                check("MCP edit and retry received", set(responses) == {9,10} and len(edits) == 3)
                if permission == "writeWithApproval":
                    payload = responses[9]["structuredContent"]
                    check("MCP edit requires approval", all(r["isError"] is False for r in responses.values())
                          and payload["status"] == "pending" and payload["proposalId"]
                          and payload == responses[10]["structuredContent"])
                else:
                    check("MCP edits refused by permission", all(r["isError"] is True and
                          r["structuredContent"]["error"]["code"] == "forbidden" for r in responses.values()))
                check("MCP edits preserve original", run("get-note", fixture["noteId"], token=token) == existing)
                check("MCP pending count after retry",
                      db.execute("SELECT COUNT(*) FROM proposals WHERE status='pending'").fetchone()[0] ==
                      {"readOnly":0,"propose":1,"writeWithApproval":2}[permission])
            finally:
                db.close()
        finally:
            if process.poll() is None:
                process.terminate()
            try:
                second, errors = process.communicate(timeout=15)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate()
                raise ProbeFailure("devhost did not shut down")
            require(all(item.encode() not in errors + second for item in synthetic), "sensitive host log")
        check("clean shutdown and socket cleanup", process.returncode == 0 and not os.path.lexists(sock))
        offline = run("status", expected=3, token=token)
        check("offline status reports unavailable", offline["error"]["code"] == "unavailable")
        offline_mcp = run("mcp", token=token, lines=[hello, tools, find])
        check("offline MCP advertises tools but cannot read", bool(offline_mcp[1]["result"]["tools"]) and
              offline_mcp[2]["result"]["structuredContent"]["error"]["code"] == "unavailable")


def main():
    parser = argparse.ArgumentParser()
    for name in ("helper", "host", "scratch", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    os.umask(0o077)
    require(not args.out.exists() and args.scratch.is_dir(), "need a fresh JSON destination and existing scratch root")
    report = {"helper_sha256": hashlib.sha256(args.helper.read_bytes()).hexdigest(),
              "host_sha256": hashlib.sha256(args.host.read_bytes()).hexdigest(), "checks": [], "passed": False}
    try:
        for level in ("readOnly", "propose", "writeWithApproval"):
            exercise(args.helper.resolve(), args.host.resolve(), args.scratch.resolve(), report["checks"], level)
        report["passed"] = True
    except Exception as error:
        # Never write arbitrary transport output, subprocess commands or exceptions.
        report["failure"] = str(error) if isinstance(error, ProbeFailure) else type(error).__name__
    finally:
        with args.out.open("x") as stream:
            json.dump(report, stream, indent=2)
            stream.write("\n")
    print("Helper checks", len(report["checks"]), report.get("failure", "passed"))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
