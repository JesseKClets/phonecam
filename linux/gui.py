"""The PhoneCam window and tray icon."""
import signal
import sys
import time

from PyQt6.QtCore import Qt, QTimer, pyqtSignal
from PyQt6.QtGui import QAction, QIcon, QImage, QPainter, QPixmap
from PyQt6.QtWidgets import (QApplication, QComboBox, QFormLayout, QGridLayout, QHBoxLayout, QLabel, QMenu, QPushButton,
                             QSlider, QSystemTrayIcon, QVBoxLayout, QWidget)

import engine

LENSES = {"front": "Front", "back": "Back", "ultrawide": "Ultra wide"}
QUALITIES = {"720p30": "720p", "1080p30": "1080p", "1080p60": "1080p, 60 fps"}
SWITCHES = [("mic", "Microphone"), ("blur", "Blur background"), ("mirror", "Mirror"),
            ("locked", "Lock focus"), ("torch", "Light"), ("dim", "Dim phone")]
STYLE = """
QWidget { background: #17171b; color: #f2f2f4; font-size: 14px; }
QLabel#status { font-size: 16px; font-weight: 600; }
QLabel#detail { color: #a9a9b4; }
QLabel#error { color: #ffb52e; }
QPushButton { background: #2a2a31; border: 1px solid #3c3c46; border-radius: 10px; padding: 9px 14px; }
QPushButton:hover { background: #34343d; }
QPushButton:focus, QComboBox:focus { border-color: #ffb52e; }
QPushButton:checked { background: #ffb52e; border-color: #ffb52e; color: #17171b; font-weight: 600; }
QPushButton:disabled, QComboBox:disabled { color: #6d6d78; }
QComboBox { background: #2a2a31; border: 1px solid #3c3c46; border-radius: 10px; padding: 8px 12px; }
QComboBox::drop-down { border: 0; width: 30px; }
QComboBox QAbstractItemView { background: #2a2a31; selection-background-color: #ffb52e; selection-color: #17171b; }
QSlider::groove:horizontal { height: 6px; border-radius: 3px; background: #3c3c46; }
QSlider::sub-page:horizontal { border-radius: 3px; background: #ffb52e; }
QSlider::handle:horizontal { width: 18px; height: 18px; margin: -6px 0; border-radius: 9px; background: #ffffff; }
"""


class Preview(QWidget):
    def __init__(self, icon):
        super().__init__()
        self.setMinimumSize(*engine.PREVIEW)
        self.icon, self.picture = icon, None
        self.setAccessibleName("Camera preview")

    def show_picture(self, data):
        width, height = engine.PREVIEW
        self.picture = QImage(data, width, height, width * 3, QImage.Format.Format_RGB888).copy() if data else None
        self.update()

    def paintEvent(self, _):
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.SmoothPixmapTransform)
        painter.fillRect(self.rect(), Qt.GlobalColor.black)
        if self.picture:
            size = self.picture.size().scaled(self.size(), Qt.AspectRatioMode.KeepAspectRatio)
            area = self.rect()
            painter.drawImage(area.adjusted((area.width() - size.width()) // 2, (area.height() - size.height()) // 2,
                                            -((area.width() - size.width() + 1) // 2), -((area.height() - size.height() + 1) // 2)),
                              self.picture)
        else:
            self.icon.paint(painter, self.rect().center().x() - 48, self.rect().center().y() - 48, 96, 96)


class Window(QWidget):
    state_changed = pyqtSignal(dict)
    preview_changed = pyqtSignal(object)

    def __init__(self, arguments, icon):
        super().__init__()
        self.setWindowTitle("PhoneCam")
        self.setWindowIcon(icon)
        self.touched, self.loading, self.quitting = {}, False, False
        self.preview = Preview(icon)
        self.status, self.detail, self.error = QLabel("Looking for your iPhone"), QLabel(""), QLabel("")
        self.status.setObjectName("status")
        self.detail.setObjectName("detail")
        self.error.setObjectName("error")
        self.error.setWordWrap(True)
        self.error.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
        self.error.hide()
        self.pause = QPushButton("Pause")
        self.pause.setCheckable(True)
        self.pause.toggled.connect(self.toggle_pause)
        self.connect_button = QPushButton("Connect")
        self.connect_button.hide()

        self.lens = self.combo(LENSES, lambda key: self.change(lens=key))
        self.quality = self.combo(QUALITIES, lambda key: self.change(quality=key))
        self.fit = self.combo({"fit": "Show everything", "fill": "Fill the frame"}, lambda key: self.engine.set_fit(key))
        self.zoom = self.slider(10, 60, lambda value: self.change(zoom=value / 10))
        self.exposure = self.slider(-20, 20, lambda value: self.change(exposure=value / 10))
        self.switches = {}
        grid = QGridLayout()
        grid.setSpacing(8)
        for index, (key, title) in enumerate(SWITCHES):
            button = QPushButton(title)
            button.setCheckable(True)
            button.clicked.connect(lambda checked, key=key: self.change(**{key: checked}))
            self.switches[key] = button
            grid.addWidget(button, index // 3, index % 3)

        form = QFormLayout()
        form.setSpacing(10)
        for title, control in (("Camera", self.lens), ("Quality", self.quality), ("Framing", self.fit),
                               ("Zoom", self.zoom), ("Brightness", self.exposure)):
            form.addRow(title, control)
        words = QVBoxLayout()
        words.setSpacing(2)
        words.addWidget(self.status)
        words.addWidget(self.detail)
        header = QHBoxLayout()
        header.addLayout(words, 1)
        header.addWidget(self.connect_button)
        header.addWidget(self.pause)
        layout = QVBoxLayout(self)
        layout.setContentsMargins(18, 18, 18, 18)
        layout.setSpacing(14)
        layout.addWidget(self.preview, 1)
        layout.addLayout(header)
        layout.addWidget(self.error)
        layout.addLayout(form)
        layout.addLayout(grid)

        self.tray = self.make_tray(icon)
        self.state_changed.connect(self.show_state)
        self.preview_changed.connect(self.preview.show_picture)
        config = engine.load_config()
        if arguments.size:
            config["size"] = arguments.size
        self.fit.setCurrentIndex(max(0, self.fit.findData(config["fit"])))
        output = ["-f", "rawvideo", "-y", arguments.output] if arguments.output else None
        self.engine = engine.Engine(
            config, host=arguments.host, output=output, usb=not arguments.no_usb,
            on_state=self.state_changed.emit, on_preview=self.preview_changed.emit)
        self.connect_button.clicked.connect(self.engine.retry)
        self.show_state(dict(self.engine.state))
        self.engine.start()

    def combo(self, items, action):
        box = QComboBox()
        for key, title in items.items():
            box.addItem(title, key)
        box.activated.connect(lambda _: action(box.currentData()))
        return box

    def slider(self, low, high, action):
        slider = QSlider(Qt.Orientation.Horizontal)
        slider.setRange(low, high)
        slider.valueChanged.connect(lambda value: None if self.loading else action(value))
        return slider

    def make_tray(self, icon):
        tray = QSystemTrayIcon(icon, self)
        menu = QMenu()
        self.show_action = QAction("Show PhoneCam", self, triggered=self.bring_up)
        self.pause_action = QAction("Pause camera", self, checkable=True, triggered=self.pause.setChecked)
        menu.addAction(self.show_action)
        menu.addAction(self.pause_action)
        menu.addSeparator()
        self.menu_lenses = {}
        for key, title in LENSES.items():
            self.menu_lenses[key] = QAction(f"{title} camera", self, checkable=True,
                                            triggered=lambda _, key=key: self.change(lens=key))
            menu.addAction(self.menu_lenses[key])
        menu.addSeparator()
        self.menu_switches = {}
        for key, title in SWITCHES[:2]:
            self.menu_switches[key] = QAction(title, self, checkable=True,
                                              triggered=lambda checked, key=key: self.change(**{key: checked}))
            menu.addAction(self.menu_switches[key])
        menu.addSeparator()
        menu.addAction(QAction("Quit", self, triggered=self.quit))
        self.menu = menu
        tray.setContextMenu(menu)
        tray.setToolTip("PhoneCam")
        tray.activated.connect(self.tray_clicked)
        tray.show()
        return tray

    def tray_clicked(self, reason):
        if reason == QSystemTrayIcon.ActivationReason.Trigger:
            self.hide() if self.isVisible() else self.bring_up()

    def bring_up(self):
        self.show()
        self.raise_()
        self.activateWindow()

    def change(self, **patch):
        now = time.monotonic()
        self.touched.update({key: now for key in patch})
        self.engine.control(**patch)

    def toggle_pause(self, on):
        self.pause.setText("Resume" if on else "Pause")
        self.pause_action.setChecked(on)
        self.engine.pause(on)

    def show_state(self, state):
        phone, live = state["phone"], state["phase"] == "live"
        self.status.setText(state["message"])
        details = []
        if live:
            details = [f"{state['fps']} fps"]
            if phone.get("battery", -1) >= 0:
                details.append(f"iPhone battery {phone['battery']}%" + (", charging" if phone.get("charging") else ""))
            if phone.get("hot"):
                details.append("iPhone is warm")
        self.detail.setText(" · ".join(details))
        self.detail.setVisible(bool(details))
        error = state["camera_error"] or (phone.get("error", "") if live else "")
        self.error.setText(error)
        self.error.setVisible(bool(error))
        self.connect_button.setVisible(state["phase"] == "declined")
        self.tray.setToolTip("PhoneCam: " + state["message"])
        controls = [self.lens, self.quality, self.zoom, self.exposure, *self.switches.values(),
                    *self.menu_lenses.values(), *self.menu_switches.values()]
        for control in controls:
            control.setEnabled(live)
        if not live:
            return
        self.loading = True
        fresh = lambda key: key in phone and time.monotonic() - self.touched.get(key, -9) > 1.5  # noqa: E731
        for key, box in (("lens", self.lens), ("quality", self.quality)):
            if fresh(key):
                box.setCurrentIndex(max(0, box.findData(phone[key])))
        available = phone.get("lenses", [])
        for index in range(self.lens.count()):
            self.lens.model().item(index).setEnabled(self.lens.itemData(index) in available)
        self.quality.model().item(2).setEnabled(bool(phone.get("fps60")))
        self.zoom.setMaximum(max(10, int(phone.get("maxZoom", 6) * 10)))
        for key, slider in (("zoom", self.zoom), ("exposure", self.exposure)):
            if fresh(key) and not slider.isSliderDown():
                slider.setValue(round(phone[key] * 10))
        for key, button in self.switches.items():
            if fresh(key):
                button.setChecked(phone[key])
        for key, action in self.menu_switches.items():
            action.setChecked(bool(phone.get(key)))
        for key, action in self.menu_lenses.items():
            action.setChecked(phone.get("lens") == key)
            action.setVisible(key in available)
        self.switches["torch"].setEnabled(bool(phone.get("hasTorch")))
        self.loading = False

    def closeEvent(self, event):
        if self.tray.isSystemTrayAvailable() and not self.quitting:
            event.ignore()
            self.hide()
        else:
            event.accept()
            self.quit()

    def quit(self):
        if not self.quitting:
            self.quitting = True
            self.tray.hide()
            QApplication.quit()


def main(arguments):
    app = QApplication(sys.argv[:1])
    app.setApplicationName("PhoneCam")
    app.setDesktopFileName("phonecam")
    app.setStyle("Fusion")
    app.setStyleSheet(STYLE)
    app.setQuitOnLastWindowClosed(False)
    icon = QIcon(QPixmap(str(engine.HERE / "phonecam.png")))
    window = Window(arguments, icon)
    for name in (signal.SIGINT, signal.SIGTERM):
        signal.signal(name, lambda *_: window.quit())
    heartbeat = QTimer()  # lets Python notice Ctrl+C
    heartbeat.timeout.connect(lambda: None)
    heartbeat.start(300)
    if not (arguments.hidden and window.tray.isSystemTrayAvailable()):
        window.show()
    code = app.exec()
    window.engine.close()
    return code
