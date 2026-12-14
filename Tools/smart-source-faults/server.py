#!/usr/bin/env python3
"""Fault-injection HLS sources for smart source tests (Docs/smart-source.md).

Every source serves the same 80-segment "film" unless it says otherwise, with segment bytes sized to its bitrate.
Paths: /<source>/master.m3u8, /<source>/<variant>/index.m3u8, /<source>/<variant>/<n>.ts

Sources:
  good4k     4K HDR (16 Mbps) and 1080P (5 Mbps), fast
  slow4k     4K only, throttled to 3 Mbps
  dead       every request answers 503
  ads1080    1080P with a 15 s ad break spliced in before segment 20
  intro1080  1080P, the same encode as ads1080 with a 12.5 s intro card in front
  other720   720P, a different encode (other segment durations)
  flaky1080  1080P, segment 30 onward answers 404 (a line dying mid-episode)
  slowseg1080 1080P, playlists fast but every segment waits 9 s before answering (a proxy that is slow to start)
  page       answers its master address with an HTML player page (a line that needs sniffing)
  bigfile    /bigfile/movie: a 40 MB file with no extension, throttled to 2 MB/s, honouring Range
  plain720   a media playlist only (/plain720/720/index.m3u8, no master, no RESOLUTION) whose segments are real
             1280x720 H.264 MPEG-TS: the probe reads the tier from the segment's own sequence header
Only the standard library; run with `python3 server.py --port 8931`.
"""
import argparse, base64, random, re, time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

def film(n=80, seed=7):
    rng = random.Random(seed)
    return [round(4 + rng.randrange(600) / 100, 3) for _ in range(n)]

BODY = film()
OTHER = film(seed=99)
VARIANTS = {
    "good4k": [("2160", 3840, 2160, 16_000_000, "PQ", "hvc1.2.4.L153"), ("1080", 1920, 1080, 5_000_000, "SDR", "avc1.640028")],
    "slow4k": [("2160", 3840, 2160, 16_000_000, "SDR", "hvc1.2.4.L153")],
    "dead": [("1080", 1920, 1080, 5_000_000, "SDR", "avc1.640028")],
    "ads1080": [("1080", 1920, 1080, 5_000_000, "SDR", "avc1.640028")],
    "intro1080": [("1080", 1920, 1080, 5_000_000, "SDR", "avc1.640028")],
    "other720": [("720", 1280, 720, 2_500_000, "SDR", "avc1.64001f")],
    "flaky1080": [("1080", 1920, 1080, 5_000_000, "SDR", "avc1.640028")],
    "slowseg1080": [("1080", 1920, 1080, 5_000_000, "SDR", "avc1.640028")],
    "page": [("1080", 1920, 1080, 5_000_000, "SDR", "avc1.640028")],
    "bigfile": [],
    "plain720": [("720", 1280, 720, 2_500_000, "SDR", "avc1.64001f")],
}
# One 1280x720 H.264 frame in MPEG-TS (ffmpeg -f lavfi -i color=black:s=1280x720 -c:v libx264 -frames:v 1 -f mpegts).
TS720 = base64.b64decode("R0AREABC8CUAAcEAAP8B/wAB/IAUSBIBBkZGbXBlZwlTZXJ2aWNlMDF3fEPK//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////9HQAAQAACwDQABwQAAAAHwACqxBLL//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////0dQABAAArASAAHBAADhAPAAG+EA8AAVvU1W////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////R0EAMAdQAAB7DH4AAAAB4AAAgIAFIQAH2GEAAAABCfAAAAABZ2QAH6zZQFAFuwEQAAADABAAAAMDIPGDGWAAAAABaOvjyyLAAAABBgX//6rcRem95tlIt5Ys2CDZI+7veDI2NCAtIGNvcmUgMTY0IHIzMTA4IDMxZTE5ZjkgLSBILjI2NC9NUEVHLTQgQVZDIGNvZGVjIC0gQ29weWxlZnQgMjAwMy0yMDIzIC0gaHR0cDovL3d3dy52aWRHAQARZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZUcBABI9MjEsMTEgZmFzdF9wc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9LTIgdGhyZWFkcz0zIGxvb2thaGVhZF90aHJlYWRzPTEgc2xpY2VkX3RocmVhZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNlZD0wIGJsdXJheV9jb21wYXQ9MCBjb25zdHJhaW5lZF9pbnRyYT0wIGJmcmFtZXM9MyBiX3B5cmFtaWQ9MiBiX2FkYXB0PTEgRwEAE2JfYmlhcz0wIGRpcmVjdD0xIHdlaWdodGI9MSBvcGVuX2dvcD0wIHdlaWdodHA9MiBrZXlpbnQ9MjUwIGtleWludF9taW49MjUgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVzaD0wIHJjX2xvb2thaGVhZD00MCByYz1jcmYgbWJ0cmVlPTEgY3JmPTIzLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JHAQAUYXRpbz0xLjQwIGFxPTE6MS4wMACAAAABZYiEACv//vZzfAprbbCVLgV292aj5dCS5fsQYPrQAAADAAADAAADAAADAVBmYQdGv0ySuoAAAAMAAD3AAD4AAG6AATMAA9gADJAAOIAA/gAEyAAhoAD7AAYoADrAAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAEcBADWFAP///////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////wADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADANmB")
NULL_PACKET = b"\x47\x1f\xff\x10" + b"\xff" * 184
THROTTLE = {"slow4k": 3_000_000 / 8}  # bytes per second
# Keep segments small: tests time the transfer of the probe's sample, not whole segments.
SCALE = 1 / 40

def media(source):
    lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:11", "#EXT-X-MEDIA-SEQUENCE:0"]
    body = OTHER if source == "other720" else BODY
    entries = [("%d.ts" % i, d) for i, d in enumerate(body)]
    if source == "intro1080":
        entries = [("intro.ts", 12.5)] + entries
    for name, d in entries:
        if source == "ads1080" and name == "20.ts":
            lines.append("#EXT-X-DISCONTINUITY")
            for k in range(3):
                lines += ["#EXTINF:5.000,", "http://127.0.0.1:%d/adserver/ad%d.ts" % (PORT, k)]
            lines.append("#EXT-X-DISCONTINUITY")
        lines += ["#EXTINF:%.3f," % d, name]
    lines.append("#EXT-X-ENDLIST")
    return "\n".join(lines) + "\n"

def master(source):
    out = ["#EXTM3U"]
    for name, w, h, bw, rng, codecs in VARIANTS[source]:
        out.append('#EXT-X-STREAM-INF:BANDWIDTH=%d,RESOLUTION=%dx%d,CODECS="%s,mp4a.40.2",VIDEO-RANGE=%s' % (bw, w, h, codecs, rng))
        out.append("%s/index.m3u8" % name)
    return "\n".join(out) + "\n"

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a):
        pass

    def send(self, code, body=b"", kind="application/vnd.apple.mpegurl", rate=None):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if rate:
            chunk = max(1, int(rate / 20))
            for i in range(0, len(body), chunk):
                self.wfile.write(body[i:i + chunk]); self.wfile.flush(); time.sleep(chunk / rate)
        else:
            self.wfile.write(body)

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/health":
            return self.send(200, b"ok", "text/plain")
        if path.startswith("/adserver/"):
            return self.send(200, b"\0" * 50_000, "video/mp2t")
        m = re.match(r"^/([a-z0-9]+)/(.*)$", path)
        if not m or m.group(1) not in VARIANTS:
            return self.send(404, b"no", "text/plain")
        source, rest = m.groups()
        if source == "dead":
            return self.send(503, b"down", "text/plain")
        if source == "page":
            return self.send(200, b"<!DOCTYPE html><html><body><video></video></body></html>", "text/html")
        if source == "bigfile":
            data = b"\x00" * 40_000_000
            rng = self.headers.get("Range")
            r = re.match(r"bytes=(\d+)-(\d*)", rng or "")
            if r:
                a, b = int(r.group(1)), int(r.group(2) or len(data) - 1)
                data = data[a:b + 1]
            return self.send(206 if r else 200, data, "application/octet-stream", 2_000_000)
        if rest == "master.m3u8":
            return self.send(200, master(source).encode())
        sm = re.match(r"^(\d+)/(index\.m3u8|(\d+|intro)\.ts)$", rest)
        if not sm:
            return self.send(404, b"no", "text/plain")
        variant, file = sm.group(1), sm.group(2)
        bw = next((v[3] for v in VARIANTS[source] if v[0] == variant), None)
        if bw is None:
            return self.send(404, b"no", "text/plain")
        if file == "index.m3u8":
            return self.send(200, media(source).encode())
        index = sm.group(3)
        if source == "slowseg1080":
            time.sleep(9)
        if source == "flaky1080" and index != "intro" and int(index) >= 30:
            return self.send(404, b"gone", "text/plain")
        body = OTHER if source == "other720" else BODY
        duration = 12.5 if index == "intro" else body[int(index)] if int(index) < len(body) else 0
        size = int(bw / 8 * duration * SCALE)
        rng = self.headers.get("Range")
        data = b"\x47" * size
        if source == "plain720":
            data = TS720 + NULL_PACKET * max(0, (size - len(TS720)) // 188)
        if rng:
            r = re.match(r"bytes=(\d+)-(\d*)", rng)
            if r:
                a, b = int(r.group(1)), int(r.group(2) or size - 1)
                data = data[a:b + 1]
        return self.send(200, data, "video/mp2t", THROTTLE.get(source))

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8931)
    PORT = ap.parse_args().port
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
