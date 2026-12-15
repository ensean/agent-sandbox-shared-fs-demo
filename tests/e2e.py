"""端到端自测：经本机代理进 EC2 的 ttyd pty 敲命令（含 vi），再在沙箱里读；反向再测一次。"""
import asyncio, json, time, urllib.request
import aiohttp

BASE = "http://127.0.0.1:8765"


def sandbox(cmd):
    req = urllib.request.Request(BASE + "/api/exec", data=json.dumps({"cmd": cmd}).encode(),
                                 headers={"content-type": "application/json"})
    return json.load(urllib.request.urlopen(req, timeout=60))


async def ec2_type(keys_list):
    out = bytearray()
    async with aiohttp.ClientSession() as s:
        async with s.ws_connect(BASE.replace("http", "ws") + "/ttyd/ws", protocols=["tty"]) as ws:
            await ws.send_bytes(json.dumps({"AuthToken": "", "columns": 120, "rows": 30}).encode())

            async def reader():
                async for m in ws:
                    if m.type == aiohttp.WSMsgType.BINARY and m.data[:1] == b"0":
                        out.extend(m.data[1:])
            t = asyncio.create_task(reader())
            await asyncio.sleep(1)
            for k in keys_list:
                await ws.send_bytes(b"0" + k)
                await asyncio.sleep(0.8)
            await asyncio.sleep(1)
            t.cancel()
    return out.decode(errors="replace")


tag = time.strftime("%H%M%S")
o = asyncio.run(ec2_type([b"vi from-ec2.txt\r", f"iwritten by vi on agent-ec2 at {tag}".encode() + b"\x1b", b":wq\r",
                          b"cat /proc/sys/kernel/hostname; ls -l\r"]))
print("--- EC2 pty tail ---\n", o[-500:])
t0 = time.time()
r = sandbox("cat from-ec2.txt; echo host=$(cat /proc/sys/kernel/hostname)")
print("--- sandbox reads ---\n", r["stdout"], f"({r['ms']} ms)")
assert tag in r["stdout"], "sandbox did not see EC2 write"

r = sandbox(f"echo 'written by sandbox at {tag}' > from-sandbox.txt; ls -l")
print("--- sandbox wrote ---\n", r["stdout"])
o = asyncio.run(ec2_type([b"cat from-sandbox.txt\r"]))
print("--- EC2 reads ---\n", o[-300:])
assert f"written by sandbox at {tag}" in o, "EC2 did not see sandbox write"
print("E2E OK")
