"""Speaks PhoneCam's protocol, so the Linux app can be tested without an iPhone."""
import json
import math
import struct
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DELIMITER = b"\x00\x00\x00\x01\x09\xf0"


def make_clip(width, height, count=180, fps=30):
    """Frame n is a flat grey of 20 + n, so a test can tell which frame it received."""
    source = b"".join(bytes([20 + n]) * (width * height) + b"\x80" * (width * height // 2) for n in range(count))
    done = subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", f"{width}x{height}", "-r", str(fps), "-i", "-",
         "-c:v", "libx264", "-preset", "veryfast", "-tune", "zerolatency", "-crf", "12", "-g", "30",
         "-x264-params", "aud=1:sliced-threads=0:repeat-headers=1:scenecut=0", "-f", "h264", "-"],
        input=source, capture_output=True, check=True).stdout
    parts = done.split(DELIMITER[:5])[1:]
    frames = [part[1:] + DELIMITER for part in parts]
    assert len(frames) == count, (len(frames), count)
    return frames


class FakePhone:
    def __init__(self, port=0, size=(1920, 1080), answer="allow", tokens=(), clip=None):
        self.answer, self.tokens = answer, set(tokens)
        self.frames, self.fps = clip or make_clip(*size), 30
        self.sent, self.pairings, self.patches, self.refused = {}, [], [], 0
        self.silent = False
        self.status = {"lens": "front", "quality": "1080p30", "zoom": 1.0, "exposure": 0.0, "locked": False, "torch": False,
                       "mirror": False, "blur": False, "mic": False, "dim": False, "lenses": ["front", "back", "ultrawide"],
                       "maxZoom": 6.0, "hasTorch": False, "fps60": True, "battery": 80, "charging": True, "hot": False, "error": ""}
        phone = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def answer(self, code, value):
                body = json.dumps(value).encode()
                self.send_response(code)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(body)

            def allowed(self):
                if self.headers.get("Authorization", "").removeprefix("Bearer ") in phone.tokens:
                    return True
                phone.refused += 1
                self.answer(401, {"error": "not paired"})
                return False

            def body(self):
                return json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")

            def do_POST(self):
                if self.path == "/pair":
                    phone.pairings.append(self.body()["name"])
                    if phone.answer == "deny":
                        return self.answer(403, {"error": "declined"})
                    token = f"token{len(phone.pairings)}"
                    phone.tokens.add(token)
                    return self.answer(200, {"token": token})
                if self.path == "/control" and self.allowed():
                    patch = self.body()
                    phone.patches.append(patch)
                    phone.status.update(patch)
                    self.answer(200, phone.status)

            def do_GET(self):
                if self.path == "/hello":
                    return self.answer(200, {"app": "phonecam", "version": 2, "id": "FAKE"})
                if not self.allowed():
                    return
                if self.path == "/status":
                    return self.answer(200, phone.status)
                self.send_response(200)
                self.send_header("Connection", "close")
                self.end_headers()
                try:
                    phone.video(self.wfile) if self.path == "/video" else phone.audio(self.wfile)
                except OSError:
                    pass

        class Server(ThreadingHTTPServer):
            daemon_threads = True
            connections = []

            def process_request(self, request, address):
                self.connections.append(request)
                super().process_request(request, address)

        self.server = Server(("127.0.0.1", port), Handler)
        self.port = self.server.server_address[1]
        self.running = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def video(self, out):
        start, n = time.monotonic(), 0
        while self.running:
            if not self.silent:
                index = n % len(self.frames)
                self.sent[index] = time.monotonic()
                out.write(self.frames[index])
                out.flush()
            n += 1
            time.sleep(max(0, start + n / self.fps - time.monotonic()))

    def audio(self, out):
        start, n = time.monotonic(), 0
        while self.running:
            out.write(b"".join(struct.pack("<h", int(12000 * math.sin(2 * math.pi * 440 * (n * 480 + i) / 48000))) for i in range(480)))
            out.flush()
            n += 1
            time.sleep(max(0, start + n / 100 - time.monotonic()))

    def close(self):
        self.running = False
        self.server.shutdown()
        for connection in self.server.connections:
            try:
                connection.shutdown(2)
            except OSError:
                pass
        self.server.server_close()
