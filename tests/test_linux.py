"""End-to-end tests for the Linux app. Run: python3 tests/test_linux.py"""
import os
import statistics
import sys
import tempfile
import threading
import time
from pathlib import Path

os.environ["XDG_CONFIG_HOME"] = tempfile.mkdtemp()
os.environ["XDG_RUNTIME_DIR_REAL"] = os.environ.get("XDG_RUNTIME_DIR", "")
ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT / "linux"), str(ROOT / "tests")]
sys.dont_write_bytecode = True
import engine  # noqa: E402
from fake_phone import FakePhone, make_clip  # noqa: E402

CLIP = make_clip(1920, 1080)
PORTRAIT = make_clip(1080, 1920)
NULL = ["-f", "null", "-"]


def wait_for(check, seconds=12, what=""):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if check():
            return
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting: {what}")


def middle(frame, size=(1920, 1080)):
    return frame[size[0] * (size[1] // 2) + size[0] // 2]


class Session:
    def __init__(self, phone, **options):
        self.states, self.shown, self.previews = [], [], []
        config = engine.load_config()
        config.update(options.pop("config", {}))
        self.engine = engine.Engine(config, host=f"127.0.0.1:{phone.port}", output=NULL, usb=False,
                                    on_state=self.states.append, on_preview=self.previews.append, **options)
        real = self.engine.camera.show

        def show(frame):
            self.shown.append((time.monotonic(), bytes(frame[::4001]), middle(frame), frame[1920 * 540 + 20]))
            real(frame)
        self.engine.camera.show = show
        self.engine.start()

    def phase(self):
        return self.engine.state["phase"]

    def __enter__(self):
        return self

    def __exit__(self, *_):
        begin = time.monotonic()
        self.engine.close()
        assert time.monotonic() - begin < 8, "slow shutdown"


def test_stream_and_delay():
    phone = FakePhone(clip=CLIP)
    with Session(phone) as session:
        wait_for(lambda: session.phase() == "live", what="live")
        assert len(phone.pairings) == 1
        time.sleep(6)
        delays = []
        for at, _, grey, _ in session.shown[60:]:
            index = min(range(len(CLIP)), key=lambda n: abs(20 + n - grey))
            sent = phone.sent.get(index)
            if sent and 0 < at - sent < 1:
                delays.append((at - sent) * 1000)
        rate = len(session.shown) / (session.shown[-1][0] - session.shown[0][0])
        print(f"   {rate:.1f} fps, delay median {statistics.median(delays):.0f} ms, worst {max(delays):.0f} ms")
        assert 28 < rate < 32
        assert statistics.median(delays) < 25
        assert any(session.previews)
        session.engine.control(zoom=1.5)
        session.engine.control(zoom=2.0, blur=True)
        wait_for(lambda: session.engine.state["phone"].get("zoom") == 2.0, what="control")
        assert phone.status["blur"] is True
    phone.close()


def test_remembers_pairing():
    phone = FakePhone(clip=CLIP)
    for _ in range(2):
        with Session(phone) as session:
            wait_for(lambda: session.phase() == "live", what="live")
    assert len(phone.pairings) <= 1
    mode = engine.CONFIG.stat().st_mode & 0o777
    assert mode == 0o600, oct(mode)
    phone.tokens.clear()  # "Forget paired computers" on the phone
    with Session(phone) as session:
        wait_for(lambda: session.phase() == "live", what="live after forget")
    phone.close()


def test_declined():
    phone = FakePhone(clip=CLIP, answer="deny")
    engine.CONFIG.unlink(missing_ok=True)
    with Session(phone) as session:
        wait_for(lambda: session.phase() == "declined", what="declined")
        time.sleep(1.5)
        assert len(phone.pairings) == 1, "must not nag"
        phone.answer = "allow"
        session.engine.retry()
        wait_for(lambda: session.phase() == "live", what="live after retry")
    phone.close()


def test_reconnects():
    phone = FakePhone(clip=CLIP)
    with Session(phone) as session:
        wait_for(lambda: session.phase() == "live", what="live")
        port, tokens, camera = phone.port, phone.tokens, session.engine.camera.process
        phone.close()
        wait_for(lambda: session.phase() == "searching", what="searching")
        assert session.engine.camera.frame is None, "must show the waiting picture"
        assert camera.poll() is None, "the webcam must stay open"
        phone = FakePhone(port=port, clip=CLIP, tokens=tokens)
        wait_for(lambda: session.phase() == "live", what="live again")
        assert session.engine.camera.process is camera
        count = len(session.shown)
        phone.silent = True
        wait_for(lambda: session.engine.camera.frame is None, what="notices a frozen phone")
        phone.silent = False
        wait_for(lambda: len(session.shown) > count + 60 and session.phase() == "live", what="recovers")
    phone.close()


def test_pause():
    phone = FakePhone(clip=CLIP)
    with Session(phone) as session:
        wait_for(lambda: session.phase() == "live", what="live")
        session.engine.pause(True)
        wait_for(lambda: session.phase() == "paused", what="paused")
        time.sleep(0.5)
        count = len(session.shown)
        time.sleep(1)
        assert len(session.shown) == count
        session.engine.pause(False)
        wait_for(lambda: session.phase() == "live" and len(session.shown) > count, what="resumed")
    phone.close()


def test_rotation_and_framing():
    # The phone turns from landscape to upright in the middle of a stream.
    phone = FakePhone(clip=CLIP[:60] + PORTRAIT[:120])
    with Session(phone) as session:
        wait_for(lambda: len(session.shown) > 150, what="frames")
        black_bars = [edge <= 17 for _, _, _, edge in session.shown[:150]]
        assert not black_bars[10] and any(black_bars), "upright video gets bars"
        session.shown.clear()
        session.engine.set_fit("fill")
        time.sleep(1)
        session.shown.clear()
        wait_for(lambda: len(session.shown) > 170, what="frames")
        assert not any(edge <= 17 for _, _, _, edge in session.shown), "filled video has no bars"
    phone.close()


def test_survives_garbage():
    phone = FakePhone(clip=CLIP)
    phone.frames = [os.urandom(4000) for _ in range(50)]
    with Session(phone) as session:
        time.sleep(7)
        phone.frames = CLIP
        wait_for(lambda: session.phase() == "live", 20, "live after garbage")
    phone.close()


if __name__ == "__main__":
    wanted = sys.argv[1:]
    before = threading.active_count()
    for name, test in list(globals().items()):
        if name.startswith("test_") and (not wanted or name in wanted):
            print(name, flush=True)
            test()
            print("   ok", flush=True)
