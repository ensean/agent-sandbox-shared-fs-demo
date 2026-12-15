import boto3, time, base64, os, sys
st = dict(l.strip().split("=", 1) for l in open(os.path.join(os.path.dirname(__file__), "../infra/state.env")) if "=" in l)
c = boto3.Session(profile_name=os.environ.get("AWS_PROFILE_NAME", "default"), region_name="ap-northeast-1").client("bedrock-agentcore")
ci = st["CI_ID"]
sid = c.start_code_interpreter_session(codeInterpreterIdentifier=ci, sessionTimeoutSeconds=900,
    filesystemConfigurations=[{"efsConfiguration": {"accessPointArn": st["AP_ARN"], "fileSystemArn": st["FS_ARN"], "mountPath": "/mnt/efs"}}])["sessionId"]

def cmd(s):
    t = time.time()
    r = c.invoke_code_interpreter(codeInterpreterIdentifier=ci, sessionId=sid, name="executeCommand", arguments={"command": s})
    o = ""
    for ev in r["stream"]:
        res = ev.get("result", {})
        sc = res.get("structuredContent") or {}
        o += sc.get("stdout") or "".join(i.get("text", "") for i in res.get("content", []))
    return o, time.time() - t

c.invoke_code_interpreter(codeInterpreterIdentifier=ci, sessionId=sid, name="writeFiles",
    arguments={"content": [{"path": "ptyd.py", "text": open(os.path.join(os.path.dirname(__file__), "ptyd.py")).read()}]})
print(cmd("which vi vim nano bash python3; id; mkdir -p /tmp/ptyd; echo '24 100' > /tmp/ptyd/size; "
          "nohup setsid python3 $PWD/ptyd.py /mnt/efs >/tmp/ptyd.log 2>&1 < /dev/null & sleep 0.5; echo started")[0])

def send(b):
    k = base64.b64encode(b).decode()
    o, t = cmd(f"echo {k} | base64 -d > /tmp/ptyd/in; sleep 0.3; tail -c 3000 /tmp/ptyd/out | base64 -w0")
    return base64.b64decode(o.strip() or b"").decode(errors="replace"), t

o, t = send(b"pwd; touch hello.txt; ls -la; hostname\r"); print(f"{t:.2f}s", o[-600:])
send(b"vi note.txt\r"); time.sleep(0.5)
send(b"ihello from sandbox vi\x1b:wq\r")
o, t = send(b"cat note.txt\r"); print(f"{t:.2f}s", o[-300:])
print(cmd("cat /tmp/ptyd.log; pgrep -af ptyd")[0])
c.stop_code_interpreter_session(codeInterpreterIdentifier=ci, sessionId=sid)
