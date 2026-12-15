"""AgentCore Runtime 里的 pty 服务。

/ws：WebSocket 双向流。客户端发 JSON {"t":"i","d":"<按键>"} 或 {"t":"r","rows":R,"cols":C}，
服务端把 pty 输出原样以 binary 帧推回去，浏览器用 xterm.js 渲染，所以 vi/top/less 都能用。
同一个 runtime session 内 bash 常驻，断线重连会回放最近 64KB 输出。
/invocations：返回主机信息和挂载情况，方便演示时对照。
"""
import asyncio, fcntl, json, os, pty, signal, socket, struct, subprocess, termios

from bedrock_agentcore.runtime import BedrockAgentCoreApp

app = BedrockAgentCoreApp()
MOUNT = "/mnt/efs"


class Pty:
    def __init__(self):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            env = dict(os.environ, TERM="xterm-256color", HOME="/tmp",
                       PS1=r"\[\e[1;33m\][runtime]\[\e[0m\] \u@\h:\w\$ ")
            try:
                os.chdir(MOUNT)
            except OSError:
                os.chdir("/tmp")
            os.execvpe("bash", ["bash", "--norc", "-i"], env)
        os.set_blocking(self.fd, False)
        self.buf = bytearray()
        self.clients = set()
        asyncio.get_running_loop().add_reader(self.fd, self._on_read)

    def alive(self):
        try:
            return os.waitpid(self.pid, os.WNOHANG) == (0, 0)
        except ChildProcessError:
            return False

    def _on_read(self):
        try:
            data = os.read(self.fd, 65536)
        except (BlockingIOError, OSError):
            return
        if not data:
            return
        self.buf += data
        del self.buf[:-65536]
        for q in list(self.clients):
            q.put_nowait(data)

    def write(self, s: str):
        os.write(self.fd, s.encode())

    def resize(self, rows, cols):
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        os.kill(self.pid, signal.SIGWINCH)


_pty: Pty | None = None


def get_pty() -> Pty:
    global _pty
    if _pty is None or not _pty.alive():
        _pty = Pty()
    return _pty


@app.websocket
async def ws_handler(websocket, context):
    await websocket.accept()
    p = get_pty()
    q: asyncio.Queue = asyncio.Queue()
    p.clients.add(q)
    if p.buf:
        await websocket.send_bytes(bytes(p.buf))

    async def pump_out():
        while True:
            await websocket.send_bytes(await q.get())

    out_task = asyncio.create_task(pump_out())
    try:
        while True:
            msg = await websocket.receive_text()
            m = json.loads(msg)
            if m.get("t") == "i":
                p.write(m["d"])
            elif m.get("t") == "r":
                p.resize(int(m["rows"]), int(m["cols"]))
    except Exception as e:
        print(f"ws closed: {e!r}")
    finally:
        out_task.cancel()
        p.clients.discard(q)


@app.entrypoint
def info(payload):
    mnt = subprocess.run(f"mount | grep {MOUNT}", shell=True, capture_output=True, text=True).stdout.strip()
    return {"hostname": socket.gethostname(), "uid": os.getuid(), "mount": mnt,
            "ls": sorted(os.listdir(MOUNT)) if os.path.isdir(MOUNT) else None}


if __name__ == "__main__":
    app.run()
