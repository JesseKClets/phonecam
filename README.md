# PhoneCam

Streams an iPhone camera to a Linux virtual webcam. Needs iOS 17 or newer. Video only.

## Build
Push this folder to a GitHub repo. Open Actions > Build IPA, then download `PhoneCam-ipa`
from the finished run and unzip it to get the unsigned `PhoneCam.ipa`.

    git init -b main && git add . && git commit -m "PhoneCam"
    git remote add origin YOUR-REPO-URL && git push -u origin main

## Sign and install with your own certificate
You need the `.p12`, its password and the matching `.mobileprovision`.
The profile must include your iPhone's UDID, unless it is an enterprise profile.

On the iPhone: import the certificate files and the IPA into your signing app, then sign and install.

On Linux, with `zsign` and `ideviceinstaller`:

    zsign -k cert.p12 -p 'PASSWORD' -m profile.mobileprovision -o signed.ipa PhoneCam.ipa
    ideviceinstaller install signed.ipa

If the profile is tied to one bundle ID, add `-b that.bundle.id` to zsign.
Never commit the certificate, profile or password.

## Use
    sudo modprobe v4l2loopback video_nr=10 exclusive_caps=1 card_label="Phone"
    ./phonecam.sh CODE IPHONE-IP     # Wi-Fi
    ./phonecam.sh CODE usb           # cable, uses iproxy from libusbmuxd

The app shows the code and IP. For 1080p, pick it in the app and put `SIZE=1920:1080` before the command.
Keep the app open. The stream is not encrypted, so use it on a network you trust.
