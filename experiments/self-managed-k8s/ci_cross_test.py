"""跨端互通：K8s Pod <-> AgentCore Code Interpreter 沙箱（会话级挂载 EFS + S3 Files）。
用法: python3 ci_cross_test.py <CI_ID> <EFS_FS_ARN> <EFS_AP_ARN> <S3F_FS_ARN> <S3F_AP_ARN>
Pod 侧需同时运行 xpod 脚本：先写 k8s-test/pod2ci.txt，再轮询 k8s-test/ci2pod.txt。
"""
import sys, time, json, boto3

ci_id, efs_fs, efs_ap, s3f_fs, s3f_ap = sys.argv[1:6]
ci = boto3.Session(profile_name=os.environ.get("AWS_PROFILE_NAME", "default"), region_name="ap-northeast-1").client("bedrock-agentcore")
MOUNTS = [
    {"efsConfiguration": {"accessPointArn": efs_ap, "fileSystemArn": efs_fs, "mountPath": "/mnt/efs"}},
    {"s3FilesConfiguration": {"accessPointArn": s3f_ap, "fileSystemArn": s3f_fs, "mountPath": "/mnt/s3files"}},
]


def run(sid, code):
    r = ci.invoke_code_interpreter(codeInterpreterIdentifier=ci_id, sessionId=sid, name="executeCode",
                                   arguments={"language": "python", "code": code})
    out = ""
    for ev in r["stream"]:
        res = ev.get("result", {})
        sc = res.get("structuredContent") or {}
        out += (sc.get("stdout") or "") + (sc.get("stderr") or "") if sc else "".join(i.get("text", "") for i in res.get("content", []))
    return out


t = time.time()
sid = ci.start_code_interpreter_session(codeInterpreterIdentifier=ci_id, sessionTimeoutSeconds=900,
                                        filesystemConfigurations=MOUNTS)["sessionId"]
print(f"CI_SESSION_START_SECONDS={time.time() - t:.1f}")
try:
    print(run(sid, "import subprocess;print(subprocess.run('mount | grep /mnt/; id', shell=True, capture_output=True, text=True).stdout)"))
    print(run(sid, r'''
import os, time
paths = {"efs": "/mnt/efs/k8s-test/pod2ci.txt", "s3files": "/mnt/s3files/k8s-test/pod2ci.txt"}
seen = {}
end = time.time() + 120
while time.time() < end and len(seen) < 2:
    for k, p in paths.items():
        if k not in seen and os.path.exists(p):
            c = open(p).read().strip()
            if c and not c.startswith("0 "):  # "0 init" = 预置占位内容（覆盖写模式）
                seen[k] = c
                print(f"CI_SEEN {k} now={time.time():.0f} content={c} delay_s={time.time() - float(c.split()[0]):.1f}")
    time.sleep(0.2)
print("CI_SEEN_ALL" if len(seen) == 2 else f"CI_TIMEOUT seen={list(seen)}")
for d in ("/mnt/efs", "/mnt/s3files"):
    with open(f"{d}/k8s-test/ci2pod.txt", "w") as f:
        f.write(f"{time.time():.0f} ci\n")
print(f"CI_WROTE {time.time():.0f}")
'''))
finally:
    ci.stop_code_interpreter_session(codeInterpreterIdentifier=ci_id, sessionId=sid)
    print("CI_SESSION_STOPPED")
