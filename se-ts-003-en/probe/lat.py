# fsync-append latency probe: N ops/s, prints p50/p95/max/slow per 5 s window; optional working set touch (MB)
import os, sys, time, random, mmap
path, rate, secs = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]); ws = int(sys.argv[4]) if len(sys.argv) > 4 else 0
buf = bytearray(ws * 1048576)
for i in range(0, len(buf), 4096): buf[i] = 1
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
t_end = time.time() + secs; win = []; wstart = time.time(); nxt = time.time()
while time.time() < t_end:
    t = time.time()
    if ws:
        for _ in range(2000): buf[random.randrange(0, len(buf) // 4096) * 4096] += 1
    os.write(fd, b'{"order":1,"pad":"' + b'x' * 300 + b'"}\n'); os.fsync(fd)
    win.append(time.time() - t)
    if time.time() - wstart >= 5:
        w = sorted(win); n = len(w)
        print(f"{time.strftime('%T')} n={n} p50={w[n//2]*1000:.1f}ms p95={w[int(n*.95)]*1000:.1f}ms max={w[-1]*1000:.1f}ms slow500={sum(x>0.5 for x in w)}", flush=True)
        win = []; wstart = time.time()
    nxt += 1 / rate; d = nxt - time.time()
    if d > 0: time.sleep(d)
    else: nxt = time.time()
