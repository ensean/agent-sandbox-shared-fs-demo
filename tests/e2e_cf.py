"""经 CloudFront 的端到端自测：登录 → EC2 pty 里 vi 写 EFS / S3 Files → 沙箱读 → 观察 S3 导出延迟。"""
import asyncio, json, sys, time
import aiohttp

BASE, PW = sys.argv[1].rstrip("/"), sys.argv[2]
tag = time.strftime("%H%M%S")


async def main():
    jar = aiohttp.CookieJar()
    async with aiohttp.ClientSession(cookie_jar=jar) as s:
        r = await s.get(BASE + "/api/bucket")
        print("unauth api ->", r.status)
        r = await s.post(BASE + "/login", data={"p": PW}, allow_redirects=False)
        print("login ->", r.status, r.headers.get("Location"))

        async def ec2(keys):
            out = bytearray()
            async with s.ws_connect(BASE.replace("https", "wss") + "/ttyd/ws", protocols=["tty"]) as ws:
                await ws.send_bytes(json.dumps({"AuthToken": "", "columns": 120, "rows": 30}).encode())

                async def rd():
                    async for m in ws:
                        if m.type == aiohttp.WSMsgType.BINARY and m.data[:1] == b"0":
                            out.extend(m.data[1:])
                t = asyncio.create_task(rd())
                await asyncio.sleep(1.5)
                for k in keys:
                    await ws.send_bytes(b"0" + k)
                    await asyncio.sleep(0.8)
                await asyncio.sleep(1)
                t.cancel()
            return out.decode(errors="replace")

        async def sbx(cmd, cwd):
            r = await s.post(BASE + "/api/exec", json={"cmd": cmd, "cwd": cwd})
            return await r.json()

        o = await ec2([b"id; curl -s -m 2 http://169.254.169.254/ || echo IMDS-BLOCKED\r",
                       f"vi /mnt/efs/hello-{tag}.txt\r".encode(), f"iefs written by vi {tag}".encode() + b"\x1b", b":wq\r",
                       f"vi /mnt/s3files/hello-{tag}.txt\r".encode(), f"is3files written by vi {tag}".encode() + b"\x1b", b":wq\r"])
        print("EC2:", "IMDS-BLOCKED" in o, "uid=" in o)
        t0 = time.time()
        for cwd in ("/mnt/efs", "/mnt/s3files"):
            r = await sbx(f"cat hello-{tag}.txt", cwd)
            print("sandbox", cwd, "->", r["stdout"].strip(), f"({r['ms']} ms)")
            assert tag in r["stdout"]
        while time.time() - t0 < 150:
            b = await (await s.get(BASE + "/api/bucket")).json()
            if any(x["key"] == f"demo/hello-{tag}.txt" for x in b["objects"]):
                print(f"S3 object demo/hello-{tag}.txt appeared ~{time.time() - t0:.0f}s after vi save")
                break
            await asyncio.sleep(3)
        else:
            print("S3 object not seen in 150s")
        await sbx("rm -f hello*.txt", "/mnt/efs")
        await sbx("rm -f hello*.txt", "/mnt/s3files")
        print("E2E OK")

asyncio.run(main())
