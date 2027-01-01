"""Tests the real app in an iPhone simulator. Runs on a Mac on GitHub."""
import json
import os
import statistics
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

os.environ["XDG_CONFIG_HOME"] = tempfile.mkdtemp()
ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT / "linux"), str(ROOT / "tests")]
import engine  # noqa: E402

APP = "com.example.phonecam"
CODE = "482913"


def simctl(*arguments, **options):
    return subprocess.run(["xcrun", "simctl", *arguments], capture_output=True, text=True, **options).stdout


def launch(*arguments):
    simctl("terminate", "booted", APP)
    # Launch arguments override saved settings, so the test always knows the code.
    print("launch", simctl("launch", "booted", APP, "-code", CODE, *arguments).strip())


def wait_for(check, seconds=30, what=""):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        try:
            if value := check():
                return value
        except OSError:
            pass
        time.sleep(0.1)
    raise AssertionError(f"timed out waiting: {what}")


def refused(call):
    try:
        call()
    except engine.Refused as error:
        return error.code
    return 0


launch("-allowPairing", "YES")
phone = engine.Phone("127.0.0.1")
wait_for(phone.hello, 60, "the app answers")
assert refused(lambda: phone.call("GET", "/status")) == 401
phone.token = "wrong"
assert refused(lambda: phone.call("POST", "/control", {"zoom": 2})) == 401
assert refused(lambda: phone.stream("/video")) == 401
assert refused(lambda: phone.call("GET", "/nothing")) == 404
phone.token = phone.call("POST", "/pair", {"name": "test-pc"}, timeout=20)["token"]
print("status", json.dumps(phone.call("GET", "/status")))
print("sign-in works")

after = phone.call("POST", "/control", {"lens": "back", "zoom": 99, "exposure": -9, "mirror": True, "blur": "yes", "quality": "bogus", "x": 1})
assert (after["lens"], after["zoom"], after["exposure"], after["mirror"], after["blur"], after["quality"]) == \
    ("back", 6, -2, True, False, "1080p30"), after
phone.call("POST", "/control", {"lens": "front", "mirror": False, "exposure": 0})
print("controls work")

shown, states = [], []
session = engine.Engine(host="127.0.0.1", output=["-f", "null", "-"], usb=False, on_state=states.append)
session.config["tokens"][phone.id] = phone.token
original = session.camera.show


def show(frame):
    row = frame[1920 * 540:1920 * 541]
    shown.append((time.monotonic(), max(range(0, 1920, 8), key=lambda x: row[x]), row[::240]))
    original(frame)


session.camera.show = show
session.start()
wait_for(lambda: len(shown) > 60, 30, "video")


def measure(quality, **extra):
    session.control(quality=quality, **extra)
    began = len(states)
    time.sleep(4)
    shown.clear()
    try:
        wait_for(lambda: len(shown) > 20, 40, f"{quality} video")
    except AssertionError:
        print("states", [(s["phase"], s["fps"]) for s in states[began:]], phone.call("GET", "/status"))
        raise
    time.sleep(4)
    times = [item[0] for item in shown]
    gaps = [(b - a) * 1000 for a, b in zip(times, times[1:])]
    moving = len({item[1] for item in shown}) > 10
    rate = len(times) / (times[-1] - times[0])
    print(f"{quality} {extra or ''}: {rate:.0f} fps, longest gap {max(gaps):.0f} ms, typical {statistics.median(gaps):.0f} ms, moving={moving}")
    return rate, moving


rate, moving = measure("1080p30")
assert rate > 15 and moving
assert measure("720p30")[1]
assert measure("1080p60")[1]
blurred = measure("720p30", blur=True)
assert blurred[0] > 1, "blur delivers frames"
session.control(blur=False, mic=True)

sock, response = None, None
wait_for(lambda: phone.call("GET", "/status")["mic"], what="mic on")
sock, response = phone.stream("/audio", timeout=10)
pcm = b"".join(response.read1(4096) for _ in range(200))[:96000]
samples = [int.from_bytes(pcm[i:i + 2], "little", signed=True) for i in range(0, len(pcm) - 1, 2)]
frequency = sum(1 for a, b in zip(samples, samples[1:]) if a < 0 <= b) / (len(samples) / 48000)
response.close()
sock.close()
print(f"audio {frequency:.0f} Hz from {len(samples)} samples")
assert 430 < frequency < 450

with urllib.request.urlopen(f"http://127.0.0.1:8080/{CODE}", timeout=10) as mjpeg:
    assert b"image/jpeg" in mjpeg.read(3000)
print("browser stream works")

simctl("terminate", "booted", APP)
wait_for(lambda: session.state["phase"] == "searching", what="notices the app closed")
launch("-allowPairing", "YES")
shown.clear()
wait_for(lambda: session.state["phase"] == "live" and len(shown) > 30, 40, "reconnects")
print("reconnects after the app restarts, still paired")

guesses = engine.Phone("127.0.0.1")
guesses.token = CODE
assert refused(lambda: guesses.call("POST", "/control", {"mic": True})) == 401, "the code can't change settings"
assert refused(lambda: guesses.stream("/audio")) == 401, "the code can't listen"
guesses.token = ""


def open_browser_stream(code):
    sock, response = guesses.stream("/" + code)
    response.close()
    sock.close()


open_browser_stream(CODE)
for number in range(25):
    assert refused(lambda: open_browser_stream(f"{number:06d}")) == 404
    time.sleep(0.1)  # the app closes each connection after half a second and allows 16 at once
assert refused(lambda: open_browser_stream(CODE)) == 404, "guessing must lock the code"
assert phone.call("GET", "/status"), "paired computers keep working"
print("guessing is blocked")

found = subprocess.Popen(["dns-sd", "-B", "_phonecam._tcp"], stdout=subprocess.PIPE, text=True)
time.sleep(4)
found.terminate()
listing = found.stdout.read()
assert "_phonecam._tcp" in listing.split("\n", 2)[-1] and "Add" in listing, listing
print("announces itself on the network")


def screenshot(name):
    simctl("io", "booted", "screenshot", f"/tmp/{name}.png")


session.control(blur=False, mic=True, quality="1080p30")
time.sleep(3)
screenshot("live")
launch("-allowPairing", "YES", "-openSettings", "YES")
time.sleep(5)
screenshot("settings")
session.close()
launch()
fresh = engine.Phone("127.0.0.1")
wait_for(fresh.hello, 30, "the app answers")
asking = subprocess.Popen([sys.executable, "-c", f"import sys; sys.path.insert(0, {str(ROOT / 'linux')!r}); import engine; "
                           "engine.Phone('127.0.0.1').call('POST', '/pair', {'name': 'cachyos'}, timeout=15)"], stderr=subprocess.DEVNULL)
time.sleep(5)
screenshot("pairing")
asking.kill()
time.sleep(2)
screenshot("idle")

launch()
wait_for(fresh.hello, 30, "the app answers")
assert phone.call("GET", "/status"), "still paired before forgetting"
open_browser_stream(CODE)
launch("-forgetComputers", "YES")
wait_for(lambda: refused(lambda: phone.call("GET", "/status")) == 401, 30, "forgets the computer")
assert refused(lambda: open_browser_stream(CODE)) == 404, "forgetting must change the code"
print("forgetting also changes the code")
print("phone tests ok")
