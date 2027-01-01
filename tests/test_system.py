"""Uses a real v4l2loopback camera, PipeWire and mDNS. Runs on GitHub."""
import subprocess
import sys
import time

from test_linux import CLIP, Session, engine, middle, wait_for
from fake_phone import FakePhone


def loudest_frequency(pcm, rate=48000):
    samples = [int.from_bytes(pcm[i:i + 2], "little", signed=True) for i in range(0, len(pcm) - 1, 2)]
    crossings = sum(1 for a, b in zip(samples, samples[1:]) if a < 0 <= b)
    return crossings / (len(samples) / rate), max(map(abs, samples))


def grab(device):
    done = subprocess.run(["ffmpeg", "-v", "error", "-f", "v4l2", "-i", device, "-frames:v", "1", "-pix_fmt", "yuv420p",
                           "-f", "rawvideo", "-"], capture_output=True, timeout=20)
    assert len(done.stdout) == 3110400, done.stderr
    return done.stdout


device = engine.find_device()
print("device", device)
assert device == "/dev/video10"
phone = FakePhone(clip=CLIP)
config = engine.load_config()
session = Session.__new__(Session)
session.states, session.shown, session.previews = [], [], []
session.engine = engine.Engine(config, host=f"127.0.0.1:{phone.port}", usb=False, on_state=session.states.append).start()
wait_for(lambda: session.phase() == "live", what="live")
assert not session.engine.state["camera_error"], session.engine.state
time.sleep(1)
frame = grab(device)
print("camera shows", middle(frame))
assert 20 <= middle(frame) <= 200 and frame[0] == middle(frame)

reader = subprocess.Popen(["ffmpeg", "-v", "error", "-f", "v4l2", "-i", device, "-f", "null", "-"], stderr=subprocess.PIPE)
phone.close()
wait_for(lambda: session.phase() == "searching", what="searching")
time.sleep(2)
waiting = grab(device)
assert len(set(waiting[::997])) > 5, "waiting picture has content"
assert reader.poll() is None, "apps keep the camera while the phone is away"
reader.terminate()
print("camera survives a lost phone")

phone = FakePhone(port=phone.port, clip=CLIP, tokens=phone.tokens)
phone.status["mic"] = True
assert session.engine.microphone.ready, "virtual microphone"
wait_for(lambda: session.phase() == "live", what="live again")
time.sleep(2)
recorder = subprocess.Popen(["parec", "--device=phonecam_mic", "--raw", "--format=s16le", "--rate=48000", "--channels=1"], stdout=subprocess.PIPE)
pcm = recorder.stdout.read(48000 * 2 * 3)
recorder.terminate()
frequency, peak = loudest_frequency(pcm[48000:])
print(f"microphone hears {frequency:.0f} Hz, peak {peak}")
assert 430 < frequency < 450 and peak > 5000
session.engine.close()
modules = subprocess.run(["pactl", "list", "short", "modules"], capture_output=True, text=True).stdout
assert "phonecam" not in modules, "cleans up"
phone.close()

announce = subprocess.Popen(["avahi-publish-service", "Test iPhone", "_phonecam._tcp", "8080"])
time.sleep(3)
found = engine.discover(3)
announce.terminate()
print("found over the network:", found)
assert found
print("system tests ok")
sys.exit(0)
