"""用 headless Chrome 截图验证页面效果：先登录拿 cookie，再经 CDP 注入 cookie 后截图。
用法：python3 shot.py <base_url> <password> <out_dir> [run_agent]"""
import asyncio, base64, http.cookiejar, json, os, subprocess, sys, time, urllib.parse, urllib.request
import websockets

BASE, PW, OUT = sys.argv[1].rstrip("/"), sys.argv[2], sys.argv[3]
RUN = len(sys.argv) > 4
os.makedirs(OUT, exist_ok=True)
cj = http.cookiejar.CookieJar()
op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cj))
op.open(BASE + "/login", data=urllib.parse.urlencode({"p": PW}).encode())
cookie = next(c for c in cj if c.name == "efsdemo")

port = int(os.environ.get("CDP_PORT", "9333"))
prof = os.path.join(OUT, "chrome-profile")
chrome = None if os.environ.get("CDP_PORT") else subprocess.Popen([os.environ.get('CHROME_BIN','google-chrome'), f"--remote-debugging-port={port}", "--remote-debugging-address=127.0.0.1",
                           f"--user-data-dir={prof}", "--no-first-run", "--no-sandbox", "--window-size=1600,960", "--hide-scrollbars", "about:blank"],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


async def main():
    global TAB
    for _ in range(100):
        try:
            req = urllib.request.Request(f"http://127.0.0.1:{port}/json/new?about:blank", method="PUT")
            t = json.load(urllib.request.urlopen(req))
            break
        except Exception:
            time.sleep(0.2)
    TAB, ws_url = t["id"], t["webSocketDebuggerUrl"]
    async with websockets.connect(ws_url, max_size=50_000_000) as ws:
        n = 0

        async def cdp(method, **params):
            nonlocal n
            n += 1
            mid = n
            await ws.send(json.dumps({"id": mid, "method": method, "params": params}))
            while True:
                m = json.loads(await ws.recv())
                if m.get("id") == mid:
                    return m.get("result", {})

        await cdp("Network.enable")
        await cdp("Emulation.setDeviceMetricsOverride", width=1600, height=960, deviceScaleFactor=1, mobile=False)
        await cdp("Network.setCookie", name=cookie.name, value=cookie.value, domain=urllib.parse.urlparse(BASE).hostname,
                  path="/", secure=True, httpOnly=True)

        async def shot(name):
            r = await cdp("Page.captureScreenshot", format="png")
            p = os.path.join(OUT, name)
            open(p, "wb").write(base64.b64decode(r["data"]))
            print(p)

        async def js(expr):
            return (await cdp("Runtime.evaluate", expression=expr, awaitPromise=True, returnByValue=True)).get("result", {}).get("value")

        await cdp("Page.navigate", url=BASE + "/")
        await asyncio.sleep(4)
        await shot("1-agent.png")
        if RUN:
            await js("document.getElementById('f-agent').contentDocument.getElementById('run').click()")
            for _ in range(60):
                await asyncio.sleep(3)
                st = await js("document.getElementById('f-agent').contentDocument.getElementById('status').textContent")
                if st and st != "运行中":
                    break
            await asyncio.sleep(3)
            await shot("2-agent-done.png")
        await js("document.querySelector('.tabs button[data-tab=fs]').click()")
        await asyncio.sleep(6)
        await js("(async()=>{const d=document.getElementById('f-fs').contentDocument;d.querySelector('button[data-c]').click();})()")
        await asyncio.sleep(4)
        await shot("3-fs.png")

TAB = None
try:
    asyncio.run(main())
finally:
    if TAB:
        urllib.request.urlopen(f"http://127.0.0.1:{port}/json/close/{TAB}")
    if chrome:
        chrome.terminate()
