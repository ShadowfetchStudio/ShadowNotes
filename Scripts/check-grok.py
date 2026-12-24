"""Run only with the development fixture broker. The tool must never see a live notebook."""
import json, os, pathlib, subprocess, sys, tempfile
root = pathlib.Path(__file__).resolve().parents[1]
helper = pathlib.Path(sys.argv[1]).resolve()
host = root / ".build/debug/shadownotes-devhost"
with tempfile.TemporaryDirectory(dir=root / "build") as path:
    home = pathlib.Path(path)
    env = dict(PATH=os.environ["PATH"], HOME=path, GROK_HOME=str(home / ".grok"), LANG="en_US.UTF-8")
    broker = subprocess.Popen([host, home / "fixture", "--seed", "--permission", "readOnly"], stdout=subprocess.PIPE, env=env)
    try:
        info = json.loads(broker.stdout.readline())
        config = home / ".grok/config.toml"
        config.parent.mkdir(exist_ok=True)
        config.write_text('[mcp_servers.shadownotes]\ncommand = '+json.dumps(str(helper))+'\nargs = ["mcp"]\nenv = { SHADOWNOTES_TOKEN = '+json.dumps(info["token"])+', SHADOWNOTES_SOCKET = '+json.dumps(info["socket"])+' }\n')
        config.chmod(0o600)
        for command in ["doctor", "list-tools"]:
            check = subprocess.run(["grok","mcp",command,"shadownotes"],env=env,cwd=home,timeout=40,capture_output=True,text=True)
            print((check.stdout+check.stderr).replace(info["token"],"<redacted>")[:1800])
            check.check_returncode()
            if command == "list-tools":
                assert "shadownotes_search" in check.stdout
        local = dict(env,SHADOWNOTES_TOKEN=info["token"],SHADOWNOTES_SOCKET=info["socket"])
        def call(*args):
            return subprocess.run([helper,*args],env=local,cwd=home,timeout=10,capture_output=True,text=True)
        result = call("search","anemones")
        assert result.returncode == 0 and info["noteId"].lower() in result.stdout.lower() and info["privateNoteId"].lower() not in result.stdout.lower()
        assert call("get-note",info["privateNoteId"]).returncode != 0
        print("Scoped synthetic CLI query passed and private note denied.")
    finally:
        broker.terminate()
        broker.wait(timeout=10)
