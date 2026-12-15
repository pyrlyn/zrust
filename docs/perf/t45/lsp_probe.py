"""Starts a rust-analyzer binary as an LSP server on a small project and times the first useful hover answer."""
import json, os, subprocess, sys, time

exe, proj = sys.argv[1], os.path.abspath(sys.argv[2])
main = os.path.join(proj, "src", "main.rs")
uri = "file://" + main
t0 = time.time()
p = subprocess.Popen([exe], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)

def send(msg):
    body = json.dumps(msg).encode()
    p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    p.stdin.flush()

def recv():
    length = 0
    while True:
        line = p.stdout.readline()
        if not line:
            raise SystemExit("server exited")
        if line in (b"\r\n", b"\n"):
            break
        if line.lower().startswith(b"content-length:"):
            length = int(line.split(b":")[1])
    return json.loads(p.stdout.read(length))

opts = {"cargo": {"sysroot": None, "buildScripts": {"enable": False}}, "procMacro": {"enable": False},
        "cachePriming": {"enable": False}, "checkOnSave": False}
send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"processId": os.getpid(), "rootUri": "file://" + proj,
      "capabilities": {"experimental": {"serverStatusNotification": True}}, "initializationOptions": opts}})
pending = {1}
next_id = 2
hover_text = None
t_init = None
while hover_text is None:
    msg = recv()
    if msg.get("id") == 1 and "result" in msg:
        t_init = time.time()
        send({"jsonrpc": "2.0", "method": "initialized", "params": {}})
        send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {
              "uri": uri, "languageId": "rust", "version": 1, "text": open(main).read()}}})
    elif "method" in msg and "id" in msg:  # a request from the server: answer it
        result = [opts] if msg["method"] == "workspace/configuration" else None
        send({"jsonrpc": "2.0", "id": msg["id"], "result": result})
    elif msg.get("method") == "experimental/serverStatus" and msg["params"].get("quiescent"):
        send({"jsonrpc": "2.0", "id": next_id, "method": "textDocument/hover", "params": {
              "textDocument": {"uri": uri}, "position": {"line": 6, "character": 13}}})
        pending.add(next_id); next_id += 1
    elif msg.get("id") in pending and msg.get("id") != 1:
        r = msg.get("result")
        if r and "answer" in json.dumps(r):
            hover_text = r["contents"]["value"] if isinstance(r.get("contents"), dict) else json.dumps(r)
        else:  # not ready yet: ask again
            time.sleep(0.02)
            send({"jsonrpc": "2.0", "id": next_id, "method": "textDocument/hover", "params": {
                  "textDocument": {"uri": uri}, "position": {"line": 6, "character": 13}}})
            pending.add(next_id); next_id += 1
t_hover = time.time()
send({"jsonrpc": "2.0", "id": 0, "method": "shutdown"}); send({"jsonrpc": "2.0", "method": "exit"})
p.wait(timeout=10)
print("%.3f\t%.3f\t%s" % (t_init - t0, t_hover - t0, "ok" if "fn answer() -> u32" in hover_text else "bad"))
