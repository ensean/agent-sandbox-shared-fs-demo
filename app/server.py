"""EFS / S3 Files 双挂载演示页。

部署在 Agent EC2 上，只经 CloudFront VPC origin 对外；本身监听 0.0.0.0:8080（安全组只放 CloudFront）。
左：EC2 上的真 pty（ttyd 监听 127.0.0.1:7681，以无 sudo、无 IMDS 访问的 demo 用户运行），反向代理到 /ttyd/。
右上：Code Interpreter 沙箱，每条命令一次 executeCommand；沙箱会话同时挂 /mnt/efs 和 /mnt/s3files。
右下：用 S3 API 直接列 S3 Files 背后 bucket 的 demo/ 前缀，观察导出到 S3 的延迟。
"""
import asyncio, hashlib, hmac, json, os, secrets, time

import aiohttp
import boto3
from aiohttp import web

HERE = os.path.dirname(os.path.abspath(__file__))
CFG = json.load(open(os.path.join(HERE, "config.json")))
REGION = CFG["region"]
TTYD = os.environ.get("TTYD_UPSTREAM", "http://127.0.0.1:7681")
sess = boto3.Session(region_name=REGION) if not os.environ.get("AWS_PROFILE_NAME") else \
    boto3.Session(profile_name=os.environ["AWS_PROFILE_NAME"], region_name=REGION)
ci = sess.client("bedrock-agentcore")
s3 = sess.client("s3")
PASSWORD = os.environ.get("DEMO_PASSWORD") or sess.client("ssm").get_parameter(
    Name=CFG["password_param"], WithDecryption=True)["Parameter"]["Value"]
SECRET = secrets.token_bytes(32)
COOKIE = "efsdemo"

SANDBOX = {"sid": None}
MOUNTS = [
    {"efsConfiguration": {"accessPointArn": CFG["efs_ap_arn"], "fileSystemArn": CFG["efs_fs_arn"], "mountPath": "/mnt/efs"}},
    {"s3FilesConfiguration": {"accessPointArn": CFG["s3f_ap_arn"], "fileSystemArn": CFG["s3f_fs_arn"], "mountPath": "/mnt/s3files"}},
]
ALLOWED_DIRS = {"/mnt/efs", "/mnt/s3files"}
_lock = asyncio.Lock()


def _token():
    exp = str(int(time.time()) + 12 * 3600)
    return exp + "." + hmac.new(SECRET, exp.encode(), hashlib.sha256).hexdigest()


def _valid(tok):
    try:
        exp, sig = tok.split(".")
        return int(exp) > time.time() and hmac.compare_digest(sig, hmac.new(SECRET, exp.encode(), hashlib.sha256).hexdigest())
    except Exception:
        return False


@web.middleware
async def auth(req, handler):
    if req.path in ("/login", "/healthz") or _valid(req.cookies.get(COOKIE, "")):
        return await handler(req)
    if req.path.startswith("/api/") or req.headers.get("Upgrade", "").lower() == "websocket":
        return web.json_response({"error": "unauthorized"}, status=401)
    raise web.HTTPFound("/login")


LOGIN_HTML = """<!doctype html><meta charset=utf-8><title>登录</title>
<style>body{background:#0f1720;color:#d7dee6;font:15px -apple-system,'PingFang SC',sans-serif;display:grid;place-items:center;height:100vh;margin:0}
form{background:#16202b;padding:28px;border:1px solid #2a3644;border-radius:8px;display:grid;gap:12px;width:300px}
input,button{padding:8px;border-radius:4px;border:1px solid #2a3644;background:#000;color:#d7dee6}button{background:#1f6feb;border:0;cursor:pointer}</style>
<form method=post><b>EFS / S3 Files 双挂载演示</b>%ERR%<input type=password name=p placeholder=访问密码 autofocus><button>进入</button></form>"""


async def login(req):
    if req.method == "POST":
        data = await req.post()
        if hmac.compare_digest(str(data.get("p", "")), PASSWORD):
            r = web.HTTPFound("/")
            r.set_cookie(COOKIE, _token(), httponly=True, secure=True, samesite="Strict", max_age=12 * 3600)
            raise r
        await asyncio.sleep(1)
        return web.Response(text=LOGIN_HTML.replace("%ERR%", "<span style=color:#f87171>密码不对</span>"), content_type="text/html")
    return web.Response(text=LOGIN_HTML.replace("%ERR%", ""), content_type="text/html")


def _start_session():
    t = time.time()
    sid = ci.start_code_interpreter_session(codeInterpreterIdentifier=CFG["ci_id"], sessionTimeoutSeconds=3600,
                                            filesystemConfigurations=MOUNTS)["sessionId"]
    SANDBOX["sid"] = sid
    return sid, time.time() - t


def _exec(cmd, cwd):
    if not SANDBOX["sid"]:
        _start_session()
    t = time.time()
    try:
        r = ci.invoke_code_interpreter(codeInterpreterIdentifier=CFG["ci_id"], sessionId=SANDBOX["sid"],
                                       name="executeCommand", arguments={"command": f"cd {cwd} && {cmd}"})
    except (ci.exceptions.ResourceNotFoundException, ci.exceptions.ValidationException):
        _start_session()
        return _exec(cmd, cwd)
    out, err, code = "", "", None
    for ev in r["stream"]:
        res = ev.get("result", {})
        sc = res.get("structuredContent") or {}
        if sc:
            out += sc.get("stdout", "") or ""
            err += sc.get("stderr", "") or ""
            code = sc.get("exitCode", code)
        else:
            out += "".join(i.get("text", "") for i in res.get("content", []))
    return {"stdout": out[:20000], "stderr": err[:5000], "exitCode": code, "ms": int((time.time() - t) * 1000)}


async def api_exec(req):
    body = await req.json()
    cmd = str(body.get("cmd", "")).strip()[:2000]
    cwd = body.get("cwd", "/mnt/efs")
    if not cmd or cwd not in ALLOWED_DIRS:
        return web.json_response({"error": "bad request"}, status=400)
    async with _lock:
        res = await asyncio.to_thread(_exec, cmd, cwd)
    res["sessionId"] = SANDBOX["sid"]
    return web.json_response(res)


async def api_new_session(req):
    async with _lock:
        if SANDBOX["sid"]:
            try:
                await asyncio.to_thread(ci.stop_code_interpreter_session, codeInterpreterIdentifier=CFG["ci_id"], sessionId=SANDBOX["sid"])
            except Exception:
                pass
        sid, dt = await asyncio.to_thread(_start_session)
    return web.json_response({"sessionId": sid, "startMs": int(dt * 1000)})


async def api_bucket(req):
    def ls():
        r = s3.list_objects_v2(Bucket=CFG["s3f_bucket"], Prefix=CFG["s3f_prefix"], MaxKeys=200)
        return [{"key": o["Key"], "size": o["Size"], "lastModified": o["LastModified"].strftime("%H:%M:%S")}
                for o in r.get("Contents", [])]
    return web.json_response({"bucket": CFG["s3f_bucket"], "prefix": CFG["s3f_prefix"],
                              "now": time.strftime("%H:%M:%S", time.gmtime()), "objects": await asyncio.to_thread(ls)})


# ---------------- Agent 报表 demo ----------------
import threading
import agent as ag

ag.MODEL_ID = os.environ.get("MODEL_ID") or CFG.get("model_id")
if not ag.MODEL_ID:
    raise SystemExit("缺少模型配置：设置环境变量 MODEL_ID 或 config.json 的 model_id")

bedrock = sess.client("bedrock-runtime")


def _job_sandbox():
    """每个任务一个新沙箱会话（新 microVM），同样挂 EFS + S3 Files。"""
    sid = ci.start_code_interpreter_session(codeInterpreterIdentifier=CFG["ci_id"], sessionTimeoutSeconds=900,
                                            filesystemConfigurations=MOUNTS)["sessionId"]

    def exec_code(code):
        t = time.time()
        r = ci.invoke_code_interpreter(codeInterpreterIdentifier=CFG["ci_id"], sessionId=sid, name="executeCode",
                                       arguments={"language": "python", "code": code})
        out, err, is_err = "", "", False
        for ev in r["stream"]:
            res = ev.get("result", {})
            is_err |= bool(res.get("isError"))
            sc = res.get("structuredContent") or {}
            if sc:
                out += sc.get("stdout", "") or ""
                err += sc.get("stderr", "") or ""
            else:
                out += "".join(i.get("text", "") for i in res.get("content", []))
        return out, err, is_err, int((time.time() - t) * 1000)
    return sid, exec_code


def _run_job_thread(job):
    box = {}

    def lazy_exec(code):
        # 模型给出代码后才启动沙箱；被拒绝的需求不会开沙箱
        if "exec" not in box:
            job["phase"] = "正在启动新的沙箱会话并挂载 EFS / S3 Files…"
            sid, fn = _job_sandbox()
            job["phase"] = "沙箱正在执行代码：读取 CSV、画图、写 HTML 报表…"
            box.update(sid=sid, exec=fn)
            job["steps"].append({"t": time.strftime("%H:%M:%S"), "kind": "sandbox",
                                 "title": f"启动新沙箱会话 {sid}，挂载 /mnt/efs + /mnt/s3files", "body": ""})
        return box["exec"](code)

    try:
        ag.run_job(job, bedrock, lazy_exec)
    finally:
        if box.get("sid"):
            try:
                ci.stop_code_interpreter_session(codeInterpreterIdentifier=CFG["ci_id"], sessionId=box["sid"])
            except Exception:
                pass


def _fs(v):
    if v not in ag.FS_MOUNTS:
        raise web.HTTPBadRequest(text="bad fs")
    return v


async def agent_page(req):
    return web.FileResponse(os.path.join(HERE, "agent.html"), headers={"Cache-Control": "no-store"})


async def api_agent_samples(req):
    fs = _fs((await req.json()).get("fs"))
    paths = await asyncio.to_thread(ag.write_samples, fs)
    return web.json_response({"written": paths, "samples": ag.SAMPLES})


async def api_agent_meta(req):
    return web.json_response({"samples": ag.SAMPLES})


async def api_agent_upload(req):
    reader = await req.multipart()
    fs, path = None, None
    async for part in reader:
        if part.name == "fs":
            fs = _fs((await part.text()).strip())
        elif part.name == "file" and fs:
            data = await part.read(decode=False)
            if len(data) > 30 * 1024 * 1024:
                return web.json_response({"error": "文件超过 30 MB"}, status=400)
            path = await asyncio.to_thread(ag.save_upload, fs, part.filename, data)
    if not path:
        return web.json_response({"error": "缺少 fs 或 file（fs 字段要放在 file 前面）"}, status=400)
    return web.json_response({"written": path, "name": os.path.basename(path)})


async def api_agent_files(req):
    fs = _fs(req.query.get("fs"))
    return web.json_response(await asyncio.to_thread(ag.list_files, fs))


async def api_agent_run(req):
    b = await req.json()
    fs = _fs(b.get("fs"))
    name = ag.safe_name(b.get("csv", ""))
    if not os.path.exists(os.path.join(ag.FS_MOUNTS[fs], "data", name)):
        return web.json_response({"error": f"{name} 不存在，先放入 CSV"}, status=400)
    prompt = str(b.get("prompt", "")).strip()[:1000] or "生成一份数据分析报表"
    running = sum(1 for j in ag.JOBS.values() if j["status"] == "running")
    if running >= 3:
        return web.json_response({"error": "同时运行的任务已达 3 个，请稍后"}, status=429)
    job = ag.new_job(fs, name, prompt)
    threading.Thread(target=_run_job_thread, args=(job,), daemon=True).start()
    return web.json_response({"id": job["id"]})


async def api_agent_job(req):
    job = ag.JOBS.get(req.match_info["id"])
    if not job:
        raise web.HTTPNotFound()
    return web.json_response({k: job[k] for k in ("id", "fs", "csv", "prompt", "status", "steps")} | {"report": job.get("report"), "phase": job.get("phase")})


async def report_file(req):
    fs = _fs(req.match_info["fs"])
    name = os.path.basename(req.match_info["name"])
    path = os.path.join(ag.FS_MOUNTS[fs], "reports", name)
    if not name.endswith(".html") or not os.path.isfile(path):
        raise web.HTTPNotFound()
    # LLM 生成的 HTML：sandbox 让它跑在独立的 opaque origin，拿不到本站 cookie
    return web.FileResponse(path, headers={"Content-Security-Policy": "sandbox allow-scripts allow-popups",
                                           "Cache-Control": "no-store", "Content-Type": "text/html; charset=utf-8"})


async def index(req):
    return web.FileResponse(os.path.join(HERE, "shell.html"), headers={"Cache-Control": "no-store"})


async def fs_page(req):
    return web.FileResponse(os.path.join(HERE, "index.html"), headers={"Cache-Control": "no-store"})


async def healthz(req):
    return web.Response(text="ok")


async def ttyd_proxy(req):
    url = TTYD + req.rel_url.path_qs
    if req.headers.get("Upgrade", "").lower() == "websocket":
        protos = [p.strip() for p in req.headers.get("Sec-WebSocket-Protocol", "").split(",") if p.strip()]
        ws_client = web.WebSocketResponse(protocols=protos, heartbeat=30)
        await ws_client.prepare(req)
        async with aiohttp.ClientSession() as s:
            async with s.ws_connect(url.replace("http", "ws", 1), protocols=protos) as ws_up:
                async def up():
                    async for m in ws_client:
                        if m.type == aiohttp.WSMsgType.BINARY:
                            await ws_up.send_bytes(m.data)
                        elif m.type == aiohttp.WSMsgType.TEXT:
                            await ws_up.send_str(m.data)
                    await ws_up.close()
                t = asyncio.create_task(up())
                async for m in ws_up:
                    if m.type == aiohttp.WSMsgType.BINARY:
                        await ws_client.send_bytes(m.data)
                    elif m.type == aiohttp.WSMsgType.TEXT:
                        await ws_client.send_str(m.data)
                t.cancel()
        return ws_client
    async with aiohttp.ClientSession(auto_decompress=False) as s:
        hdrs = {k: v for k, v in req.headers.items() if k.lower() not in ("host", "cookie")}
        async with s.request(req.method, url, headers=hdrs, data=await req.read()) as r:
            body = await r.read()
            out = {k: v for k, v in r.headers.items() if k.lower() not in ("transfer-encoding", "content-length", "connection")}
            return web.Response(status=r.status, body=body, headers=out)


app = web.Application(middlewares=[auth], client_max_size=32 * 1024 * 1024)
app.router.add_get("/", index)
app.router.add_get("/healthz", healthz)
app.router.add_route("*", "/login", login)
app.router.add_post("/api/exec", api_exec)
app.router.add_post("/api/new-session", api_new_session)
app.router.add_get("/api/bucket", api_bucket)
app.router.add_get("/agent", agent_page)
app.router.add_get("/fs", fs_page)
app.router.add_get("/api/agent/meta", api_agent_meta)
app.router.add_post("/api/agent/samples", api_agent_samples)
app.router.add_post("/api/agent/upload", api_agent_upload)
app.router.add_get("/api/agent/files", api_agent_files)
app.router.add_post("/api/agent/run", api_agent_run)
app.router.add_get("/api/agent/job/{id}", api_agent_job)
app.router.add_get("/reports/{fs}/{name}", report_file)
app.router.add_route("*", "/ttyd/{tail:.*}", ttyd_proxy)
app.router.add_route("*", "/ttyd", ttyd_proxy)

if __name__ == "__main__":
    web.run_app(app, host=os.environ.get("HOST", "0.0.0.0"), port=int(os.environ.get("PORT", "8080")))
