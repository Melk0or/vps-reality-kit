import os, select, socket, sys
# usage: http_connect.py <proxy_host> <proxy_port> <target_host> <target_port>  (ssh ProxyCommand helper)
ph, pp, th, tp = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
s = socket.create_connection((ph, pp), timeout=20)
s.sendall(f"CONNECT {th}:{tp} HTTP/1.1\r\nHost: {th}:{tp}\r\n\r\n".encode())
buf = b""
while b"\r\n\r\n" not in buf:
    chunk = s.recv(4096)
    if not chunk: sys.exit("proxy closed")
    buf += chunk
head, rest = buf.split(b"\r\n\r\n", 1)
if b" 200" not in head.split(b"\r\n", 1)[0]: sys.exit("proxy refused: " + head.split(b"\r\n", 1)[0].decode(errors="replace"))
s.settimeout(None)
if rest: os.write(1, rest)
fds = [0, s.fileno()]
while True:
    r, _, _ = select.select(fds, [], [])
    if 0 in r:
        d = os.read(0, 65536)
        if not d: s.shutdown(socket.SHUT_WR); fds.remove(0)
        else: s.sendall(d)
    if s.fileno() in r:
        d = s.recv(65536)
        if not d: break
        os.write(1, d)
