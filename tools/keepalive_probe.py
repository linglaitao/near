# -*- coding: utf-8 -*-
"""实测 HTTP 空闲连接几秒被服务端关掉。

为什么值得测：如果服务端 Keep-Alive 真的太短（比如 5 秒），
而 URLSession 的池子还留着这条连接，那么「两条消息间隔久一点」
就会发生「复用一条已经死掉的连接」——写失败、静默丢包。

用法: python tools/keepalive_probe.py <base> [等待秒数...]
默认: python tools/keepalive_probe.py http://127.0.0.1:42774 3 5.5 6.5 8 12
"""
import socket
import sys
import time
import urllib.parse


def once(base, wait, path="/"):
    u = urllib.parse.urlparse(base)
    host = u.hostname
    port = u.port or 80

    s = socket.create_connection((host, port), timeout=10)
    s.settimeout(10)

    # 第 1 个请求：建连接、拿响应
    req = ("GET %s HTTP/1.1\r\nHost: %s\r\nConnection: keep-alive\r\n\r\n"
           % (path, host if port == 80 else "%s:%d" % (host, port)))
    t0 = time.time()
    s.sendall(req.encode())
    buf = b""
    try:
        while b"\r\n\r\n" not in buf:
            chunk = s.recv(4096)
            if not chunk:
                return ("建连就断了", 0.0, "")
            buf += chunk
    except socket.timeout:
        s.close()
        return ("建连超时", time.time() - t0, "")
    head = buf.split(b"\r\n\r\n")[0].decode("latin-1")
    status = head.split("\r\n")[0]

    # 空闲等待
    time.sleep(wait)

    # 第 2 个请求：复用同一条连接
    t1 = time.time()
    try:
        s.sendall(req.encode())
        resp = s.recv(4096)
        took = time.time() - t1
        if not resp:
            # 服务端已关：sendall 可能成功（进内核缓冲），recv 拿到 EOF
            return ("服务端已关（recv 得到 EOF）", took, status)
        first = resp.split(b"\r\n")[0].decode("latin-1", "ignore")
        return ("复用成功 " + first, took, status)
    except socket.timeout:
        return ("复用后无响应（挂起）", time.time() - t1, status)
    except (BrokenPipeError, ConnectionResetError) as e:
        return ("复用失败 %s" % type(e).__name__, time.time() - t1, status)
    except OSError as e:
        # Windows 上服务端 FIN 之后写/读会抛 WinError 10053（ConnectionAborted）
        return ("连接已被服务端中止 %s" % (getattr(e, "winerror", "") or ""),
                time.time() - t1, status)
    finally:
        try:
            s.close()
        except Exception:
            pass


def main():
    base = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:42774"
    waits = [float(x) for x in sys.argv[2:]] or [3, 5.5, 6.5, 8, 12]
    print("目标 %s\n" % base)
    for w in waits:
        result, took, status = once(base, w)
        print("  空闲 %4.1fs → %-34s 第1个请求=%s  耗时 %.2fs"
              % (w, result, status, took))
    return 0


if __name__ == "__main__":
    sys.exit(main())
