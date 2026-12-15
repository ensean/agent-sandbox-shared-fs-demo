# 在沙箱/Runtime 内常驻：持有一个真实 pty 跑 bash -i，
# 输入从 /tmp/ptyd/in(FIFO) 读，输出追加到 /tmp/ptyd/out，窗口大小从 /tmp/ptyd/size 读。
import os, pty, select, fcntl, termios, struct, signal, sys

D = "/tmp/ptyd"
os.makedirs(D, exist_ok=True)
FIFO, OUT, SIZE = f"{D}/in", f"{D}/out", f"{D}/size"
if not os.path.exists(FIFO):
    os.mkfifo(FIFO)
open(OUT, "wb").close()

cwd = sys.argv[1] if len(sys.argv) > 1 else "/mnt/efs"
pid, fd = pty.fork()
if pid == 0:
    env = dict(os.environ, TERM="xterm-256color", PS1=os.environ.get("DEMO_PS1", r"\u@\h:\w\$ "))
    try:
        os.chdir(cwd)
    except OSError:
        pass
    os.execvpe("bash", ["bash", "--norc", "-i"], env)

def resize():
    try:
        rows, cols = map(int, open(SIZE).read().split())
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        os.kill(pid, signal.SIGWINCH)
    except Exception:
        pass

resize()
last_size = None
inp = os.open(FIFO, os.O_RDWR | os.O_NONBLOCK)  # RDWR: 没有写者时也不会 EOF
out = open(OUT, "ab", 0)
while True:
    r, _, _ = select.select([fd, inp], [], [], 0.5)
    if fd in r:
        try:
            data = os.read(fd, 65536)
        except OSError:
            break  # bash 退出
        if not data:
            break
        out.write(data)
    if inp in r:
        b = os.read(inp, 65536)
        if b:
            os.write(fd, b)
    try:
        st = os.stat(SIZE).st_mtime
        if st != last_size:
            last_size = st
            resize()
    except FileNotFoundError:
        pass
