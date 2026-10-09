import socket, sys, threading, time
port = int(sys.argv[1])
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", port)); s.listen(8)
def serve(c, a):
    c.settimeout(4)
    total = 0
    def sender():
        try:
            c.sendall(b"B" * 200000)
        except Exception as e:
            print("send err", a, e, flush=True)
    threading.Thread(target=sender, daemon=True).start()
    try:
        while True:
            d = c.recv(65536)
            if not d: break
            total += len(d)
    except Exception as e:
        print("recv end", a, e, flush=True)
    print("conn", a, "received", total, flush=True)
    c.close()
def udp():
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    u.bind(("0.0.0.0", port + 1))
    while True:
        d, a = u.recvfrom(2048)
        print("udp", a, d, flush=True)
        u.sendto(d, a)
threading.Thread(target=udp, daemon=True).start()
while True:
    c, a = s.accept()
    print("accepted", a, flush=True)
    threading.Thread(target=serve, args=(c, a), daemon=True).start()
