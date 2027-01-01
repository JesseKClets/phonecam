"""Connects to PhoneCam on an iPhone and feeds a virtual camera and microphone."""
import fcntl
import http.client
import json
import os
import queue
import shutil
import socket
import struct
import subprocess
import threading
import time
from pathlib import Path

PORT = 8080
HERE = Path(__file__).resolve().parent
CONFIG = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "phonecam" / "config.json"
RUNTIME = Path(os.environ.get("XDG_RUNTIME_DIR") or "/tmp") / f"phonecam-{os.getuid()}"
PREVIEW = (480, 270)
MODPROBE = 'sudo modprobe v4l2loopback video_nr=10 exclusive_caps=1 card_label="Phone"'
DEFAULTS = {"device": "", "size": "1920x1080", "fit": "fit", "host": "", "tokens": {}}


class Refused(Exception):
    """The phone answered, but said no."""

    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


# ---------------------------------------------------------------- settings

def load_config():
    config = json.loads(json.dumps(DEFAULTS))
    try:
        saved = json.loads(CONFIG.read_text())
        config.update({k: v for k, v in saved.items() if k in DEFAULTS and type(v) is type(DEFAULTS[k])})
    except (OSError, ValueError, AttributeError):
        pass
    return config


def save_config(config):
    CONFIG.parent.mkdir(parents=True, exist_ok=True)
    temp = CONFIG.with_suffix(".tmp")
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as file:
        json.dump(config, file, indent=2)
    temp.replace(CONFIG)


def runtime_dir():
    RUNTIME.mkdir(mode=0o700, exist_ok=True)
    return RUNTIME


# ---------------------------------------------------------------- phone

class Phone:
    """One reachable PhoneCam app."""

    def __init__(self, host, port=PORT, usb=False):
        self.host, self.port, self.usb = host, port, usb
        self.id, self.token = "", ""

    def call(self, method, path, body=None, timeout=4):
        connection = http.client.HTTPConnection(self.host, self.port, timeout=timeout)
        try:
            data = json.dumps(body).encode() if body is not None else None
            headers = {"Authorization": "Bearer " + self.token} if self.token else {}
            connection.request(method, path, data, headers)
            response = connection.getresponse()
            answer = json.loads(response.read() or b"{}")
        except (http.client.HTTPException, ValueError) as error:
            raise OSError(str(error) or "no answer") from error
        finally:
            connection.close()
        if response.status != 200:
            raise Refused(response.status, answer.get("error", "refused"))
        return answer

    def hello(self, timeout=1.5):
        answer = self.call("GET", "/hello", timeout=timeout)
        if answer.get("app") != "phonecam":
            raise OSError("not PhoneCam")
        self.id = str(answer.get("id", ""))
        return self

    def stream(self, path, timeout=4):
        """Returns (socket, response). Shutting the socket down ends a blocked read."""
        connection = http.client.HTTPConnection(self.host, self.port, timeout=timeout)
        try:
            connection.connect()
            sock = connection.sock
            connection.request("GET", path, headers={"Authorization": "Bearer " + self.token})
            response = connection.getresponse()
        except http.client.HTTPException as error:
            connection.close()
            raise OSError(str(error) or "no answer") from error
        except OSError:
            connection.close()
            raise
        if response.status != 200:
            response.read()
            connection.close()
            raise Refused(response.status, "refused")
        return sock, response


class Cable:
    """Forwards a local port to the phone over USB with iproxy."""

    def __init__(self):
        self.process, self.port = None, 0

    def phone(self):
        if not shutil.which("iproxy"):
            return None
        if self.process is None or self.process.poll() is not None:
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                self.port = probe.getsockname()[1]
            self.process = subprocess.Popen(
                ["iproxy", f"{self.port}:{PORT}"],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(0.4)
        try:
            return Phone("127.0.0.1", self.port, usb=True).hello()
        except (OSError, Refused):
            return None

    def close(self):
        stop_process(self.process)
        self.process = None


def local_addresses():
    found = []
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        for _, name in socket.if_nameindex():
            if name == "lo" or name.startswith(("docker", "br-", "veth", "virbr")):
                continue
            try:
                raw = fcntl.ioctl(sock.fileno(), 0x8915, struct.pack("256s", name.encode()[:15]))  # SIOCGIFADDR
                found.append(socket.inet_ntoa(raw[20:24]))
            except OSError:
                pass
    return found or ["0.0.0.0"]


def discover(seconds=1.5):
    """Addresses of devices on this network that announce PhoneCam over mDNS."""
    name = b"\x09_phonecam\x04_tcp\x05local\x00"
    question = struct.pack(">6H", 0, 0, 1, 0, 0, 0) + name + struct.pack(">2H", 12, 1)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    found = []
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if hasattr(socket, "SO_REUSEPORT"):
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
        try:
            sock.bind(("", 5353))  # answers to this port pass common firewalls
        except OSError:
            sock.bind(("", 0))
        sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 255)
        for address in local_addresses():
            try:
                interface = socket.inet_aton(address)
                sock.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton("224.0.0.251") + interface)
                sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, interface)
                sock.sendto(question, ("224.0.0.251", 5353))
            except OSError:
                pass
        deadline = time.monotonic() + seconds
        while (left := deadline - time.monotonic()) > 0:
            sock.settimeout(left)
            try:
                packet, (sender, _) = sock.recvfrom(9000)
            except (TimeoutError, socket.timeout):
                break
            is_answer = len(packet) > 12 and packet[2] & 0x80
            if is_answer and b"\x09_phonecam\x04_tcp" in packet and sender not in found:
                found.append(sender)
                deadline = min(deadline, time.monotonic() + 0.3)
    except OSError:
        pass
    finally:
        sock.close()
    return found


def stop_process(process):
    if process is None or process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(2)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()


# ---------------------------------------------------------------- virtual camera

def find_device(wanted=""):
    """The v4l2loopback device to write to, or None."""
    if wanted:
        return wanted if os.path.exists(wanted) else None
    virtual = sorted(Path("/sys/devices/virtual/video4linux").glob("video*"), key=lambda p: int(p.name[5:]))
    names = [f"/dev/{path.name}" for path in virtual]
    return "/dev/video10" if "/dev/video10" in names else (names[0] if names else None)


class VirtualCamera:
    """Keeps the webcam alive the whole time, with a waiting picture when the phone is away.

    Apps such as browsers then never lose the camera when the phone reconnects.
    """

    def __init__(self, size, device="", output=None, on_error=lambda message: None):
        self.width, self.height = size
        self.device, self.output, self.on_error = device, output, on_error
        self.bytes = self.width * self.height * 3 // 2
        self.waiting = self._waiting_picture()
        self.frame, self.frame_time = None, 0.0
        self.changed = threading.Condition()
        self.stopping = False
        self.process = None
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def _waiting_picture(self):
        size = f"{self.width}:{self.height}"
        try:
            done = subprocess.run(
                ["ffmpeg", "-v", "error", "-i", str(HERE / "waiting.png"), "-vf", f"scale={size},format=yuv420p",
                 "-frames:v", "1", "-f", "rawvideo", "pipe:1"], capture_output=True, timeout=10)
            if len(done.stdout) == self.bytes:
                return done.stdout
        except (OSError, subprocess.TimeoutExpired):
            pass
        luma = self.width * self.height
        return b"\x10" * luma + b"\x80" * (self.bytes - luma)

    def show(self, frame):
        with self.changed:
            self.frame, self.frame_time = frame, time.monotonic()
            self.changed.notify()

    def clear(self):
        with self.changed:
            self.frame = None
            self.changed.notify()

    def _open(self):
        if self.output:
            target = self.output
        else:
            device = find_device(self.device)
            if not device:
                raise OSError(f"No virtual camera. Run: {MODPROBE}")
            target = ["-f", "v4l2", device]
        self.process = subprocess.Popen(
            ["ffmpeg", "-hide_banner", "-loglevel", "error", "-nostdin", "-probesize", "32", "-analyzeduration", "0",
             "-f", "rawvideo", "-pix_fmt", "yuv420p",
             "-video_size", f"{self.width}x{self.height}", "-framerate", "30", "-i", "pipe:0",
             "-fps_mode", "passthrough", "-threads", "1", *target],
            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        grow_pipe(self.process.stdin)

    def _run(self):
        while not self.stopping:
            try:
                self._open()
                self.on_error("")
                self._write_frames()
            except OSError as error:
                message = str(error)
                if self.process:
                    self.process.kill()
                    detail = self.process.stderr.read().decode(errors="replace").strip().splitlines()
                    self.process.wait()
                    if detail:
                        message = "Virtual camera: " + detail[0].split("] ")[-1]
                        if "busy" in " ".join(detail).lower():
                            message = "The virtual camera is in use by another program, maybe DroidCam. Close it first."
                if self.stopping:
                    break
                self.on_error(message)
                with self.changed:
                    self.changed.wait(3)
            self.process = None

    def _write_frames(self):
        last = None
        while not self.stopping:
            with self.changed:
                if self.frame is last or self.frame is None:
                    self.changed.wait(0.1)
                frame = self.frame
            if frame is last and frame is not None:
                continue
            last = frame
            self.process.stdin.write(frame if frame is not None else self.waiting)
            self.process.stdin.flush()

    def close(self):
        self.stopping = True
        with self.changed:
            self.changed.notify()
        self.thread.join(2)
        process = self.process
        if process:
            try:
                process.stdin.close()
            except OSError:
                pass
            try:
                process.wait(1)
            except subprocess.TimeoutExpired:
                stop_process(process)


def grow_pipe(pipe, size=1 << 20):
    try:
        fcntl.fcntl(pipe, 1031, size)  # F_SETPIPE_SZ
    except OSError:
        pass


# ---------------------------------------------------------------- virtual microphone

class VirtualMicrophone:
    SINK, SOURCE = "phonecam_sink", "phonecam_mic"

    def __init__(self):
        self.modules = []
        self.ready = False
        if not (shutil.which("pactl") and shutil.which("pacat")):
            return
        self._remove_leftovers()
        try:
            self._load("module-null-sink", f"sink_name={self.SINK}", "rate=48000", "channels=1",
                       "sink_properties=device.description=PhoneCam_internal")
            self._load("module-remap-source", f"master={self.SINK}.monitor", f"source_name={self.SOURCE}",
                       "source_properties=device.description=PhoneCam_Microphone")
            self.ready = True
        except (OSError, subprocess.SubprocessError):
            self.close()

    def _load(self, *arguments):
        done = subprocess.run(["pactl", "load-module", *arguments], capture_output=True, text=True, timeout=5, check=True)
        self.modules.append(done.stdout.strip())

    def _remove_leftovers(self):
        try:
            listed = subprocess.run(["pactl", "list", "short", "modules"], capture_output=True, text=True, timeout=5)
            old = [line.split("\t")[0] for line in listed.stdout.splitlines() if self.SINK in line]
            for module in reversed(old):
                subprocess.run(["pactl", "unload-module", module], capture_output=True, timeout=5)
        except (OSError, subprocess.SubprocessError):
            pass

    def play(self, response, stop):
        """Plays the phone's audio until it ends. Drops old sound instead of falling behind."""
        player = subprocess.Popen(
            ["pacat", "--playback", "--raw", "--format=s16le", "--rate=48000", "--channels=1", "--latency-msec=30",
             f"--device={self.SINK}", "--client-name=PhoneCam"],
            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        grow_pipe(player.stdin, 4096)
        chunks = queue.Queue(maxsize=8)

        def write():
            try:
                while (chunk := chunks.get()) is not None:
                    player.stdin.write(chunk)
                    player.stdin.flush()
            except (OSError, ValueError):
                pass

        writer = threading.Thread(target=write, daemon=True)
        writer.start()
        odd = b""
        try:
            while not stop.is_set() and player.poll() is None:
                data = response.read1(1920)
                if not data:
                    break
                data = odd + data
                even = len(data) & ~1
                data, odd = data[:even], data[even:]
                while data:
                    try:
                        chunks.put_nowait(data)
                        break
                    except queue.Full:
                        try:
                            chunks.get_nowait()
                        except queue.Empty:
                            pass
        finally:
            stop_process(player)
            try:
                chunks.put_nowait(None)
            except queue.Full:
                pass

    def close(self):
        for module in reversed(self.modules):
            try:
                subprocess.run(["pactl", "unload-module", module], capture_output=True, timeout=5)
            except (OSError, subprocess.SubprocessError):
                pass
        self.modules, self.ready = [], False


# ---------------------------------------------------------------- engine

class Engine:
    """Finds the phone, pairs, streams, and starts over when anything drops."""

    def __init__(self, config=None, host="", output=None, usb=True, on_state=None, on_preview=None, save=True):
        self.config = config or load_config()
        self.fixed_host, self.use_usb, self.save = host, usb, save
        self.on_state = on_state or (lambda state: None)
        self.on_preview = on_preview
        self.size = tuple(int(n) for n in self.config["size"].split("x"))
        self.state = {"phase": "searching", "message": "Looking for your iPhone", "camera_error": "", "usb": False, "fps": 0, "phone": {}}
        self.state_lock = threading.Lock()
        self.stop_event, self.paused, self.wake = threading.Event(), threading.Event(), threading.Event()
        self.session_stop = threading.Event()
        self.phone = None
        self.pending, self.pending_ready = {}, threading.Condition()
        self.cable = Cable()
        self.camera = VirtualCamera(self.size, self.config["device"], output, lambda m: self._set(camera_error=m))
        self.microphone = VirtualMicrophone()
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.controls = threading.Thread(target=self._send_controls, daemon=True)

    def start(self):
        self.thread.start()
        self.controls.start()
        return self

    def close(self):
        self.stop_event.set()
        self.session_stop.set()
        self.wake.set()
        with self.pending_ready:
            self.pending_ready.notify()
        self.thread.join(8)
        self.camera.close()
        self.microphone.close()
        self.cable.close()
        if self.save:
            (RUNTIME / "phone.json").unlink(missing_ok=True)

    def pause(self, on):
        if on:
            self.paused.set()
        else:
            self.paused.clear()
        self.session_stop.set()
        self.wake.set()

    def set_fit(self, fit):
        self.config["fit"] = fit
        self._save()
        self.session_stop.set()

    def control(self, **patch):
        """Changes settings on the phone. Quick successive changes are combined."""
        with self.pending_ready:
            self.pending.update(patch)
            self.pending_ready.notify()

    def _save(self):
        if self.save:
            try:
                save_config(self.config)
            except OSError:
                pass

    def _set(self, **changes):
        with self.state_lock:
            if all(self.state.get(k) == v for k, v in changes.items()):
                return
            self.state.update(changes)
            snapshot = dict(self.state)
        self.on_state(snapshot)

    def _send_controls(self):
        while not self.stop_event.is_set():
            with self.pending_ready:
                while not self.pending and not self.stop_event.is_set():
                    self.pending_ready.wait()
                patch, self.pending = self.pending, {}
            phone = self.phone
            if not patch or phone is None:
                continue
            try:
                self._set(phone=phone.call("POST", "/control", patch))
            except (OSError, Refused):
                pass

    # finding and pairing

    def _find(self):
        if self.fixed_host:
            host, _, port = self.fixed_host.partition(":")
            try:
                return Phone(host, int(port or PORT)).hello()
            except (OSError, Refused):
                return None
        if self.use_usb and (phone := self.cable.phone()):
            return phone
        tried = []
        for source in (lambda: [self.config["host"]] if self.config["host"] else [], discover):
            for host in source():
                if host in tried or self.stop_event.is_set():
                    continue
                tried.append(host)
                try:
                    return Phone(host).hello()
                except (OSError, Refused):
                    pass
        return None

    def _pair(self, phone):
        self._set(phase="pairing", message="Tap Allow on your iPhone")
        phone.token = ""
        try:
            answer = phone.call("POST", "/pair", {"name": socket.gethostname()}, timeout=65)
        except Refused as refused:
            if refused.code == 403:
                self._set(phase="declined", message="The iPhone declined. Press Connect to ask again.")
                self.wake.clear()
                self.wake.wait()
            return False
        phone.token = str(answer["token"])
        self.config["tokens"][phone.id] = phone.token
        self._save()
        return True

    def retry(self):
        self.wake.set()

    def _run(self):
        while not self.stop_event.is_set():
            if self.paused.is_set():
                self.camera.clear()
                self._set(phase="paused", message="Camera paused", fps=0)
                self.wake.clear()
                if self.paused.is_set() and not self.stop_event.is_set():
                    self.wake.wait()
                continue
            phone = self._find()
            if phone is None:
                self._set(phase="searching", message="Open PhoneCam on your iPhone", fps=0, phone={})
                self.stop_event.wait(1)
                continue
            phone.token = self.config["tokens"].get(phone.id, "")
            try:
                if not phone.token and not self._pair(phone):
                    self.stop_event.wait(1)
                    continue
                try:
                    status = phone.call("GET", "/status")
                except Refused as refused:
                    if refused.code != 401:
                        raise
                    if not self._pair(phone):
                        continue
                    status = phone.call("GET", "/status")
                self._stream(phone, status)
            except (OSError, Refused, KeyError):
                self.stop_event.wait(0.5)
            finally:
                self.phone = None
                self.camera.clear()
                if self.on_preview:
                    self.on_preview(None)

    # streaming

    def _decoder(self, preview_fd):
        width, height = self.size
        ratio = "increase" if self.config["fit"] == "fill" else "decrease"
        frame = f"crop={width}:{height}" if ratio == "increase" else f"pad={width}:{height}:(ow-iw)/2:(oh-ih)/2"
        chain = (f"scale={width}:{height}:force_original_aspect_ratio={ratio}:force_divisible_by=2"
                 f":out_color_matrix=bt601:out_range=tv,{frame},setsar=1,format=yuv420p")
        command = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-nostdin", "-flags", "low_delay",
                   "-probesize", "32", "-analyzeduration", "0", "-fpsprobesize", "0", "-threads", "1",
                   "-f", "h264", "-i", "pipe:0"]
        # One output thread: with more, ffmpeg holds every frame back until the next one.
        raw = ["-fps_mode", "passthrough", "-threads", "1", "-f", "rawvideo"]
        if preview_fd is None:
            command += ["-vf", chain, *raw, "pipe:1"]
        else:
            graph = f"[0:v]{chain},split[full][copy];[copy]fps=12,scale={PREVIEW[0]}:{PREVIEW[1]},format=rgb24[small]"
            command += ["-filter_complex", graph,
                        "-map", "[full]", *raw, "pipe:1", "-map", "[small]", *raw, f"pipe:{preview_fd}"]
        process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                   pass_fds=[preview_fd] if preview_fd is not None else [])
        grow_pipe(process.stdout)
        return process

    def _stream(self, phone, status):
        stop = self.session_stop
        stop.clear()
        if self.paused.is_set() or self.stop_event.is_set():
            return
        sock, video = phone.stream("/video")
        self.phone = phone
        if not phone.usb and not self.fixed_host:
            self.config["host"] = phone.host
            self._save()
        if self.save:
            self._write_runtime(phone)
        read_fd, write_fd = os.pipe() if self.on_preview else (None, None)
        decoder = self._decoder(write_fd)
        if write_fd is not None:
            os.close(write_fd)
        counter = {"frames": 0, "last": time.monotonic()}

        def feed():
            try:
                while not stop.is_set() and (data := video.read1(65536)):
                    decoder.stdin.write(data)
                    decoder.stdin.flush()
            except (OSError, ValueError):
                pass
            stop.set()

        def frames():
            size = self.camera.bytes
            while not stop.is_set():
                frame = bytearray(size)
                if not read_exactly(decoder.stdout, memoryview(frame)):
                    break
                self.camera.show(frame)
                counter["frames"] += 1
                counter["last"] = time.monotonic()
            stop.set()

        def previews():
            size = PREVIEW[0] * PREVIEW[1] * 3
            with os.fdopen(read_fd, "rb", buffering=0) as pipe:
                while True:
                    picture = bytearray(size)
                    if not read_exactly(pipe, memoryview(picture)):
                        break
                    if not stop.is_set():
                        self.on_preview(bytes(picture))

        workers = [threading.Thread(target=feed, daemon=True), threading.Thread(target=frames, daemon=True)]
        if read_fd is not None:
            workers.append(threading.Thread(target=previews, daemon=True))
        for worker in workers:
            worker.start()
        sound = None
        message = "Connected with cable" if phone.usb else "Connected over Wi-Fi"
        try:
            shown, checked, misses = 0, time.monotonic(), 0
            usb_checked = checked
            while not stop.wait(0.5 if not counter["frames"] else 1):
                now = time.monotonic()
                if now - counter["last"] > 5:
                    break
                fps = round((counter["frames"] - shown) / max(now - checked, 0.01))
                shown, checked = counter["frames"], now
                try:
                    status = phone.call("GET", "/status", timeout=3)
                    misses = 0
                except OSError:
                    misses += 1
                    if misses >= 3:
                        break
                if shown:
                    self._set(phase="live", message=message, usb=phone.usb, fps=fps, phone=status)
                if status.get("mic") and self.microphone.ready:
                    if sound is None or not sound.alive():
                        sound = Sound(phone, self.microphone)
                elif sound is not None:
                    sound.close()
                    sound = None
                # Plugging in a cable moves the stream to it.
                if not phone.usb and not self.fixed_host and self.use_usb and now - usb_checked > 5:
                    usb_checked = now
                    wired = self.cable.phone()
                    if wired and wired.id == phone.id:
                        break
        finally:
            stop.set()
            if sound is not None:
                sound.close()
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            stop_process(decoder)
            for worker in workers:
                worker.join(2)
            video.close()

    def _write_runtime(self, phone):
        path = runtime_dir() / "phone.json"
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as file:
            json.dump({"host": phone.host, "port": phone.port, "id": phone.id}, file)


class Sound:
    """Carries the phone's microphone while it is switched on."""

    def __init__(self, phone, microphone):
        self.stop, self.sock = threading.Event(), None
        self.thread = threading.Thread(target=self._run, args=(phone, microphone), daemon=True)
        self.thread.start()

    def _run(self, phone, microphone):
        try:
            self.sock, response = phone.stream("/audio", timeout=10)
            with response:
                if not self.stop.is_set():
                    microphone.play(response, self.stop)
        except (OSError, Refused, ValueError):
            pass

    def alive(self):
        return self.thread.is_alive()

    def close(self):
        self.stop.set()
        if self.sock:
            try:
                self.sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        self.thread.join(3)


def read_exactly(pipe, view):
    while view:
        count = pipe.readinto(view)
        if not count:
            return False
        view = view[count:]
    return True
