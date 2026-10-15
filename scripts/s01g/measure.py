"""S01G, in the browser VM (run by scripts/test-s01g.sh). Prints JSON lines.

  connects   UDP bursts as QUIC opens them (S01D), then N TCP connects at once
             to 1.1.1.1:443, for N = 30, 64, 128: how many succeed, how long
             the slowest took, and what the others got.
  pages      Chromium (over DevTools, a fresh context per page) loads heavy
             public pages while /proc/net/tcp{,6} is sampled every 50 ms for
             SYN-SENT sockets: connects waiting for the network helper. Per
             page: the peak, the samples above 32 (the helper's limit), the
             load time and Chromium's failed requests by reason.

  python3 measure.py connects|pages"""
import collections
import concurrent.futures as cf
import json
import socket
import sys
import threading
import time

PAGES = [
    "https://www.bbc.com/news",
    "https://www.theguardian.com/international",
    "https://edition.cnn.com",
    "https://www.nytimes.com",
    "https://www.yahoo.com",
    "https://www.amazon.com",
    "https://www.reddit.com",
    "https://en.wikipedia.org/wiki/Main_Page",
    "https://www.youtube.com",
    "https://x.com/explore",
]
LIMIT = 32


def emit(record):
    print(json.dumps(record), flush=True)


def connects(n, timeout=30.0):
    def one(_):
        s = socket.socket()
        s.settimeout(timeout)
        t0 = time.monotonic()
        try:
            s.connect(("1.1.1.1", 443))
            return "ok", time.monotonic() - t0, s
        except OSError as e:
            return type(e).__name__, time.monotonic() - t0, None
    t0 = time.monotonic()
    with cf.ThreadPoolExecutor(n) as pool:
        results = list(pool.map(one, range(n)))
    for _, _, s in results:
        if s:
            s.close()
    ok = sorted(t for r, t, _ in results if r == "ok")
    return {"n": n, "results": dict(collections.Counter(r for r, _, _ in results)),
            "okMedianSeconds": round(ok[len(ok) // 2], 3) if ok else None,
            "okMaxSeconds": round(ok[-1], 3) if ok else None,
            "seconds": round(time.monotonic() - t0, 3)}


def bursts():
    for flow in range(10):  # ten flows, eight datagrams each, back to back
        u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        for i in range(8):
            u.sendto(bytes([flow, i]) * 600, ("1.1.1.1", 443))
        u.close()


def syn_sent():
    n = 0
    for path in ("/proc/net/tcp", "/proc/net/tcp6"):
        try:
            with open(path) as f:
                next(f)
                n += sum(1 for line in f if line.split()[3] == "02")
        except OSError:
            pass
    return n


class Sampler(threading.Thread):
    def __init__(self):
        super().__init__(daemon=True)
        self.lock = threading.Lock()
        self.samples = []
        self.stopped = threading.Event()

    def run(self):
        while not self.stopped.is_set():
            n = syn_sent()
            with self.lock:
                self.samples.append(n)
            time.sleep(0.05)

    def take(self):
        with self.lock:
            taken, self.samples = self.samples, []
        return taken


def pages():
    from playwright.sync_api import sync_playwright
    sampler = Sampler()
    sampler.start()
    with sync_playwright() as p:
        browser = p.chromium.connect_over_cdp("http://127.0.0.1:9222")
        for url in PAGES:
            context = browser.new_context()  # a fresh cache: every connection is new
            page = context.new_page()
            failed = collections.Counter()
            page.on("requestfailed", lambda r: failed.update([r.failure or "unknown"]))
            sampler.take()
            t0 = time.monotonic()
            try:
                page.goto(url, wait_until="load", timeout=60000)
                outcome = "load"
            except Exception as e:  # a timeout or a navigation error; the samples still count
                outcome = type(e).__name__
            loaded = time.monotonic() - t0
            page.wait_for_timeout(5000)  # late requests
            samples = sampler.take()
            emit({"page": url, "outcome": outcome, "loadSeconds": round(loaded, 2),
                  "synSentPeak": max(samples, default=0),
                  "samplesAboveLimit": sum(1 for n in samples if n > LIMIT), "samples": len(samples),
                  "failedRequests": dict(failed)})
            context.close()
    sampler.stopped.set()


if __name__ == "__main__":
    if sys.argv[1] == "connects":
        emit({"step": "before-bursts", **connects(30)})
        bursts()
        time.sleep(2)
        for n in (30, 64, 128):
            emit({"step": "after-bursts", **connects(n)})
            time.sleep(3)
    else:
        pages()
