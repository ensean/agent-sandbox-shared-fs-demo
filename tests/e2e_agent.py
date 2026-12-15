"""经 CloudFront 自测 Agent 报表 demo：写示例 CSV → 运行 Agent → 检查报表能打开。"""
import asyncio, sys, time
import aiohttp

BASE, PW = sys.argv[1].rstrip("/"), sys.argv[2]
CASES = [("efs", "ecom-orders.csv"), ("s3files", "ecom-funnel.csv")]


async def main():
    async with aiohttp.ClientSession(cookie_jar=aiohttp.CookieJar()) as s:
        await s.post(BASE + "/login", data={"p": PW}, allow_redirects=False)
        r = await s.get(BASE + "/agent"); print("agent page", r.status)
        meta = await (await s.get(BASE + "/api/agent/meta")).json()
        for fs, csv in CASES:
            w = await (await s.post(BASE + "/api/agent/samples", json={"fs": fs})).json()
            print(fs, "samples:", [p.split("/")[-1] for p in w["written"]])
            jid = (await (await s.post(BASE + "/api/agent/run", json={"fs": fs, "csv": csv, "prompt": meta["samples"][csv]["prompt"]})).json())["id"]
            t0 = time.time()
            while True:
                j = await (await s.get(f"{BASE}/api/agent/job/{jid}")).json()
                if j["status"] != "running":
                    break
                await asyncio.sleep(3)
            for st in j["steps"]:
                print(f"  [{st['kind']}] {st['title']}")
            print(f"  status={j['status']} in {time.time() - t0:.0f}s report={j.get('report')}")
            if j.get("report"):
                r = await s.get(BASE + j["report"])
                body = await r.text()
                print("  report GET", r.status, len(body), "bytes, CSP:", r.headers.get("Content-Security-Policy"), "| has <img base64:", "data:image/png;base64" in body)

asyncio.run(main())
