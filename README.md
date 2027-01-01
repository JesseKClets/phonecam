# PhoneCam

<img src="linux/phonecam.png" width="96" alt="PhoneCam icon">

Use an iPhone as webcam and microphone on Linux, over a cable or Wi-Fi.

- Finds the phone by itself. The first time, tap **Allow** on the iPhone.
- Hardware H.264 at 720p, 1080p or 1080p 60 fps
- Front, back and ultra wide camera, zoom, tap to focus, brightness, focus lock, light, mirror
- Background blur on the phone, so it works in every app
- iPhone as microphone
- Dim mode: black screen, still streaming
- Linux window and tray icon. The webcam stays available when the phone is away.

Needs iOS 17 or newer, and Linux with PipeWire or PulseAudio.

## Linux

    git clone https://github.com/JesseKClets/phonecam
    cd phonecam
    ./linux/install.sh              # add --autostart to start at login

Open PhoneCam from your launcher, then pick **Phone** as camera and **PhoneCam_Microphone** as microphone.

Without a window: `phonecam run`. To change settings from a script or a hotkey:

    phonecam set lens=back zoom=2 blur=on
    phonecam status

## iPhone

Download the unsigned `PhoneCam.ipa` from [Releases](https://github.com/JesseKClets/phonecam/releases) and sign it with your own certificate:

    zsign -k cert.p12 -p 'PASSWORD' -m profile.mobileprovision -o signed.ipa PhoneCam.ipa
    ideviceinstaller -i signed.ipa

Never commit a certificate, profile or password.

## Privacy

Only computers you allowed, or a browser with the code from the app's settings, can watch, and only while PhoneCam is open on the iPhone. The code can't change settings or use the microphone. **Forget paired computers** also changes the code. Nothing goes to the internet.
Video over Wi-Fi is not encrypted, so use a network you trust, or a cable.

## Tests

    python3 tests/test_linux.py

GitHub also runs the Linux app with a real virtual camera and microphone. The iPhone simulator test is started by hand.

To publish a release, raise `CFBundleShortVersionString` in `project.yml`, describe the changes in `RELEASE.md` and merge to `main`. GitHub does the rest.

`phonecam.sh` is the older, simpler script and still works: `./phonecam.sh CODE usb`.
