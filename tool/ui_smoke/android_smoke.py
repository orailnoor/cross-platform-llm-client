#!/usr/bin/env python3
"""Read-only navigation smoke tests for the real Android PrivateLM UI.

Uses Android SDK Platform-Tools (adb) + Python 3, not an emulator or SaaS.
The only UI input is launching the app and tapping navigation/setting rows.
"""
from __future__ import annotations

import argparse
import datetime
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
import uuid
import xml.etree.ElementTree as ET

PACKAGE = "com.orailnoor.privatelm"
SUITE = "android-navigation-v1"
TABS = ("Chat", "Models", "Server", "Settings", "Apps")


class SmokeError(Exception):
    """Report only fixed test labels and setup errors, never UI contents."""


def normalize(text):
    return " ".join(text.split()).casefold()


def matches(node, label):
    # Flutter's semantics may merge the text and tooltip into a multiline
    # content-desc. Match a complete line, not arbitrary conversation text.
    wanted = normalize(label)
    return any(
        normalize(line) == wanted
        for field in ("text", "content-desc")
        for line in node.get(field, "").splitlines()
    )


def bounds(node):
    found = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", node.get("bounds", ""))
    if not found:
        return None
    x1, y1, x2, y2 = map(int, found.groups())
    return (x1, y1, x2, y2) if x2 > x1 and y2 > y1 else None


def center(box):
    x1, y1, x2, y2 = box
    return ((x1 + x2) // 2, (y1 + y2) // 2)


class Surface:
    def __init__(self, xml, package=PACKAGE):
        root = ET.fromstring(xml)
        self.nodes = [
            node for node in root.iter("node")
            if node.get("package") == package and bounds(node)
            and node.get("visible-to-user") != "false"
        ]

    def candidates(self, label):
        return [node for node in self.nodes if matches(node, label)]

    def has(self, *labels):
        return all(self.candidates(label) for label in labels)

    def tabs(self):
        # Headings and model filters may duplicate a navigation label; the
        # five bottom destinations share a row. Do not tap an unrelated match.
        row = {}
        for label in TABS:
            nodes = self.candidates(label)
            if not nodes:
                return None
            row[label] = max((bounds(n) for n in nodes), key=lambda b: center(b)[1])
        ys = [center(box)[1] for box in row.values()]
        heights = [box[3] - box[1] for box in row.values()]
        xs = [center(row[label])[0] for label in TABS]
        if max(ys) - min(ys) > max(heights) or not all(
            xs[i] < xs[i + 1] for i in range(len(xs) - 1)
        ):
            return None
        return row

    def unique(self, label):
        boxes = set(bounds(node) for node in self.candidates(label)
                    if node.get("enabled") != "false")
        if len(boxes) != 1:
            return None
        return next(iter(boxes))


class Adb:
    def __init__(self, executable, serial):
        self.base = [executable, "-s", serial]
        self.remote_dump = "/data/local/tmp/private-lm-ui-" + uuid.uuid4().hex + ".xml"

    def run(self, *args, timeout=20):
        try:
            result = subprocess.run(
                [*self.base, *args], capture_output=True, timeout=timeout,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise SmokeError("ADB command unavailable or timed out") from exc
        if result.returncode:
            # stdout/stderr can include user state or private paths.
            raise SmokeError("ADB command failed; check the selected test device")
        return result.stdout.decode("utf-8", errors="replace")

    def ready(self):
        if self.run("get-state").strip() != "device":
            raise SmokeError("Test device is not connected/authorized")
        if "package:" not in self.run("shell", "pm", "path", PACKAGE):
            raise SmokeError(f"Install the test APK ({PACKAGE}) first")

    def launch(self, timeout=90):
        result = self.run(
            "shell", "am", "start", "-W", "-n", PACKAGE + "/.MainActivity",
            timeout=timeout,
        )
        if "Error" in result or "Exception" in result:
            raise SmokeError("App launch failed")

    def surface(self):
        try:
            self.run("shell", "uiautomator", "dump", self.remote_dump)
            return Surface(self.run("exec-out", "cat", self.remote_dump))
        finally:
            # UI trees can include sensitive app text. Never retain one in a
            # report or leave an owned temporary copy on the test device.
            try:
                self.run("shell", "rm", "-f", self.remote_dump)
            except SmokeError:
                pass

    def tap(self, box):
        x, y = center(box)
        self.run("shell", "input", "tap", str(x), str(y))

    def back(self):
        self.run("shell", "input", "keyevent", "KEYCODE_BACK")

    def identity(self):
        def prop(key):
            return self.run("shell", "getprop", key).strip() or None
        # Do not include an ADB serial, API key, account or model path.
        package = self.run("shell", "dumpsys", "package", PACKAGE)
        version = re.search(r"^\s*versionName=(.+)$", package, re.M)
        code = re.search(r"^\s*versionCode=(\d+)", package, re.M)
        return {
            "device_model": prop("ro.product.model"),
            "android_api": prop("ro.build.version.sdk"),
            "app_version": version.group(1).strip() if version else None,
            "app_version_code": int(code.group(1)) if code else None,
        }

    def pss_kib(self):
        output = self.run("shell", "dumpsys", "meminfo", PACKAGE)
        pss = re.search(r"TOTAL PSS:\s*(\d+)", output)
        return int(pss.group(1)) if pss else None


class Navigator:
    def __init__(self, device, timeout=30):
        self.device = device
        self.timeout = timeout
        self.results = []

    def wait(self, predicate, description, timeout=None):
        deadline = time.monotonic() + (self.timeout if timeout is None else timeout)
        while time.monotonic() < deadline:
            try:
                value = predicate(self.device.surface())
                if value:
                    return value
            except (SmokeError, ET.ParseError):
                # Newly launched Flutter activity may not yet expose semantics.
                pass
            time.sleep(0.5)
        raise SmokeError(f"Timed out waiting for {description}; unlock the test phone and dismiss permission dialogs manually")

    def tab(self, label):
        box = self.wait(
            lambda surface: (surface.tabs() or {}).get(label),
            f"navigation row ({label})",
        )
        self.device.tap(box)

    def visible(self, *labels):
        self.wait(lambda surface: surface.has(*labels), " / ".join(labels))

    def step(self, case_id, action):
        started = time.monotonic()
        result = {"case_id": case_id, "status": "pass"}
        try:
            action()
        except SmokeError as exc:
            result.update(status="fail", reason=str(exc))
        result["elapsed_ms"] = round((time.monotonic() - started) * 1000)
        self.results.append(result)
        return result["status"] == "pass"

    def run(self, launch_timeout):
        def startup():
            self.device.ready()
            self.device.launch(timeout=launch_timeout)
            self.wait(lambda surface: surface.tabs(), "bottom navigation", launch_timeout)

        def chat():
            self.tab("Chat")
            self.visible("Chats")  # app-bar drawer tooltip, not the Chat tab

        def models():
            self.tab("Models")
            self.visible("My models", "Browse", "Cloud")

        def server():
            self.tab("Server")
            self.visible("Local API server")

        def settings():
            self.tab("Settings")
            self.visible("Appearance", "Haptic feedback", "Inference mode")

        def runtimes():
            row = self.wait(lambda surface: surface.unique("Inference mode"),
                            "Inference mode setting")
            self.device.tap(row)
            self.visible("Local (on-device)", "Tarkh", "Cloud API")
            self.device.back()
            self.wait(lambda surface: surface.tabs(), "return to Settings")

        def apps():
            self.tab("Apps")
            self.visible("New app")  # app-bar tooltip, works with populated list

        cases = [
            ("launch-v1", startup), ("chat-v1", chat), ("models-v1", models),
            ("server-v1", server), ("settings-v1", settings),
            ("runtime-options-v1", runtimes), ("apps-v1", apps),
            ("return-chat-v1", chat),
        ]
        for index, (case_id, action) in enumerate(cases):
            if not self.step(case_id, action):
                # Avoid unintended taps once UI state is unknown.
                self.results.extend(
                    {"case_id": name, "status": "skipped", "reason": "previous step failed"}
                    for name, _ in cases[index + 1:]
                )
                break
        return self.results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serial", default=os.environ.get("ANDROID_SERIAL"),
                        help="Explicit serial shown by adb devices (or ANDROID_SERIAL)")
    parser.add_argument("--adb", default=shutil.which("adb"), help="Path to adb")
    parser.add_argument("--build-id", required=True, help="APK commit/artifact label under test")
    parser.add_argument("--output", type=Path, help="Write sanitized JSON report to this file")
    parser.add_argument("--timeout", type=int, default=30)
    parser.add_argument("--launch-timeout", type=int, default=90)
    args = parser.parse_args()
    if not args.serial or not args.adb:
        parser.error("select an authorized test phone/emulator (--serial) and install SDK Platform-Tools (adb)")
    if args.timeout <= 0 or args.launch_timeout <= 0:
        parser.error("timeouts must be positive")
    if args.output and args.output.exists():
        parser.error("output already exists; choose a fresh report filename")
    device = Adb(args.adb, args.serial)
    nav = Navigator(device, args.timeout)
    report = {
        "schema_version": 1, "suite": SUITE, "build_id": args.build_id,
        "timestamp_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "cases": nav.run(args.launch_timeout),
    }
    if report["cases"][0]["status"] == "pass":
        try:
            report["environment"] = device.identity()
            report["post_navigation_pss_kib"] = device.pss_kib()
        except SmokeError:
            report["metrics_note"] = "Some device/app metrics were unavailable"
    text = json.dumps(report, indent=2) + "\n"
    if args.output:
        # Never overwrite pre-existing evidence.
        with args.output.open("x", encoding="utf-8") as file:
            file.write(text)
    print(text, end="")
    return 0 if all(case["status"] == "pass" for case in report["cases"]) else 1


if __name__ == "__main__":
    sys.exit(main())
