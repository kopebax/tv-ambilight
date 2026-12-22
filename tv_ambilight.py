#!/usr/bin/env python3
"""EXPERIMENT: a Magic Home A3 LED strip in the colours of an Android TV screen.

Picture: `adb exec-out screenrecord` (low resolution H.264 from the TV)
-> ffmpeg scales it down to one column per LED, 8 rows -> pixel colours -> A3 controller.

    tv_ambilight.py --tv 192.0.2.10 --led 192.0.2.20
    tv_ambilight.py --tv 192.0.2.10 --led 192.0.2.20 --mode single   # one colour
    tv_ambilight.py --test --no-led                                  # no hardware

Works for everything except DRM-protected (Netflix etc.) and Dolby content.
"""
from __future__ import annotations

import argparse
import asyncio
import colorsys
import fcntl
import os
import shutil
import signal
import struct
import subprocess
import sys
import time

ROWS = 8               # thumbnail height (averaged vertically)
SEND_HZ = 60           # how often a frame may be sent (skipped while the controller is busy)


def log(*args: object) -> None:
    print(time.strftime("%H:%M:%S"), *args, flush=True)


# --------------------------------------------------------------------------
# Picture source
# --------------------------------------------------------------------------

def capture_command(args: argparse.Namespace) -> tuple[list[str], list[str]]:
    """(H.264 source command or [], ffmpeg input arguments)."""
    if args.test:
        # Generated moving picture: checks decoding and colours without a TV.
        return [], ["-re", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=15"]
    source = ["adb", "-s", args.tv, "exec-out", "screenrecord",
              "--output-format=h264", f"--size={args.size}",
              "--bit-rate=1000000", "--time-limit=180", "-"]
    # (-probesize 32 / -analyzeduration 0 make ffmpeg fail to detect this stream)
    return source, ["-threads", "1", "-flags", "low_delay", "-f", "h264", "-i", "pipe:0"]


class FrameReader:
    """Runs (adb ->) ffmpeg and keeps the latest RGB thumbnail, pixels x ROWS."""

    def __init__(self, args: argparse.Namespace) -> None:
        self.args = args
        self.latest: bytes | None = None
        self.frames = 0
        self.procs: list[subprocess.Popen] = []
        self.stopped = False

    async def run(self) -> None:
        size = self.args.pixels * ROWS * 3
        while not self.stopped:
            source, ffin = capture_command(self.args)
            src = None
            if source:
                src = subprocess.Popen(source, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            ff = subprocess.Popen(
                ["ffmpeg", "-hide_banner", "-loglevel", "error", *ffin,
                 "-vf", f"scale={self.args.pixels}:{ROWS}:flags=area", "-fps_mode", "passthrough",
                 "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"],
                stdin=src.stdout if src else subprocess.DEVNULL,
                stdout=subprocess.PIPE)
            self.procs = [p for p in (src, ff) if p]
            log("Capturing:", "test picture" if self.args.test else f"TV {self.args.tv}")
            loop = asyncio.get_running_loop()
            while True:
                data = await loop.run_in_executor(None, ff.stdout.read, size)
                if not data or len(data) < size:
                    break
                self.latest = data
                self.frames += 1
            for p in self.procs:
                p.kill()
            if self.stopped:
                break
            # screenrecord ends after 180 s (an Android limit): just start it again.
            log("Picture stream ended, restarting in 1 s.")
            await asyncio.sleep(1.0)

    def stop(self) -> None:
        self.stopped = True
        for p in self.procs:
            p.kill()


# --------------------------------------------------------------------------
# Colours
# --------------------------------------------------------------------------

def boost(rgb: tuple[float, float, float], saturation: float, gamma: float) -> tuple[float, float, float]:
    h, s, v = colorsys.rgb_to_hsv(*(c / 255.0 for c in rgb))
    s = min(1.0, s * saturation)
    v = v ** gamma
    return tuple(c * 255.0 for c in colorsys.hsv_to_rgb(h, s, v))


def target_colors(frame: bytes, mode: str, saturation: float, gamma: float) -> list[tuple[float, float, float]]:
    """Picture column -> LED; dark pixels (letterbox bars) are skipped."""
    pixels = len(frame) // (ROWS * 3)
    columns = []
    for x in range(pixels):
        acc = [0.0, 0.0, 0.0]
        n = 0
        for y in range(ROWS):
            i = (y * pixels + x) * 3
            r, g, b = frame[i], frame[i + 1], frame[i + 2]
            if max(r, g, b) < 18:   # black bars / background would dull the colour
                continue
            acc[0] += r; acc[1] += g; acc[2] += b; n += 1
        columns.append(tuple(c / n for c in acc) if n else (0.0, 0.0, 0.0))
    if mode == "single":
        lit = [c for c in columns if max(c) > 0]
        mean = tuple(sum(c[k] for c in lit) / len(lit) for k in range(3)) if lit else (0.0, 0.0, 0.0)
        columns = [mean] * pixels
    else:
        # slight spatial blur: a calmer strip
        blurred = []
        for x in range(pixels):
            near = columns[max(0, x - 2):x + 3]
            blurred.append(tuple(sum(c[k] for c in near) / len(near) for k in range(3)))
        columns = blurred
    return [boost(c, saturation, gamma) for c in columns]


# --------------------------------------------------------------------------
# LED strip
# --------------------------------------------------------------------------

def unacked_bytes(bulb) -> int:
    transport = getattr(getattr(bulb, "_aio_protocol", None), "transport", None)
    if transport is None:
        return 0
    total = transport.get_write_buffer_size()
    sock = transport.get_extra_info("socket")
    if sock is not None:
        try:
            total += struct.unpack("i", fcntl.ioctl(sock.fileno(), 0x5411, b"\0" * 4))[0]
        except OSError:
            pass
    return total


async def main_async(args: argparse.Namespace) -> None:
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, stop.set)
    reader = FrameReader(args)
    reader_task = asyncio.create_task(reader.run())
    bulb = effect = None
    was_on = True
    if not args.no_led:
        from flux_led.aio import AIOWifiLedBulb
        from flux_led.const import MultiColorEffects
        bulb = AIOWifiLedBulb(args.led)
        await bulb.async_setup(lambda *_: None)
        effect = MultiColorEffects.STATIC
        was_on = bool(bulb.is_on)
        if not was_on:
            log("The strip was off: turning it on, it will be turned off again at exit.")
            await bulb.async_turn_on()
    shown = [(0.0, 0.0, 0.0)] * args.pixels
    sent = 0
    last_report = time.monotonic()
    last = time.monotonic()
    try:
        while not stop.is_set():
            now = time.monotonic()
            dt, last = now - last, now
            if reader.latest is not None:
                target = target_colors(reader.latest, args.mode, args.saturation, args.gamma)
                # smoothing over time (time constant in seconds)
                a = 1.0 - pow(2.718281828, -dt / max(0.01, args.smoothing))
                shown = [tuple(s + (t - s) * a for s, t in zip(sc, tc)) for sc, tc in zip(shown, target)]
                frame = [tuple(max(0, min(255, round(c * args.brightness))) for c in px) for px in shown]
                if bulb is not None and unacked_bytes(bulb) <= 3 * args.pixels + 30:
                    await bulb.async_set_zones(frame, 100, effect)
                    sent += 1
                elif bulb is None:
                    sent += 1
            if now - last_report >= 5.0:
                f = shown[args.pixels // 2]
                log(f"picture {reader.frames / (now - last_report):4.1f} fps, strip {sent / (now - last_report):4.1f} fps, "
                    f"middle of the strip RGB {tuple(round(c) for c in f)}")
                reader.frames = sent = 0
                last_report = now
            await asyncio.sleep(1.0 / SEND_HZ)
    finally:
        log("Stopping...")
        reader.stop()          # kills adb/ffmpeg -> the reading thread gets EOF
        reader_task.cancel()
        try:
            await asyncio.wait_for(reader_task, timeout=3)
        except BaseException:
            pass
        if bulb is not None:
            if not was_on:
                await bulb.async_turn_off()   # as it was before
                log("Strip turned off, as it was before.")
            await bulb.async_stop()


def main() -> None:
    p = argparse.ArgumentParser(description="EXPERIMENT: LED strip in the colours of the TV screen")
    p.add_argument("--tv", default=os.environ.get("TV"), metavar="HOST[:PORT]",
                   help="ADB address of the TV, port 5555 by default (environment: TV)")
    p.add_argument("--led", default=os.environ.get("LED"), metavar="HOST",
                   help="address of the A3 controller (environment: LED)")
    p.add_argument("--pixels", type=int, default=int(os.environ.get("PIXELS") or 70),
                   help="number of LEDs set in the controller (default %(default)s, environment: PIXELS)")
    p.add_argument("--mode", choices=("columns", "single"), default="columns",
                   help="columns = the picture from left to right along the strip; single = one colour")
    p.add_argument("--saturation", type=float, default=1.3, help="saturation boost (1 = unchanged)")
    p.add_argument("--gamma", type=float, default=1.2, help="above 1 darkens dark scenes more")
    p.add_argument("--brightness", type=float, default=1.0, help="brightness multiplier, 0-1")
    p.add_argument("--smoothing", type=float, default=0.25, help="smoothing time constant [s]")
    p.add_argument("--size", default="320x180", help="capture resolution")
    p.add_argument("--test", action="store_true", help="use a generated picture instead of the TV")
    p.add_argument("--no-led", action="store_true", help="do not drive the strip, only measure")
    p.add_argument("--pause-service", default=os.environ.get("PAUSE_SERVICE"), metavar="NAME",
                   help="systemd service that also drives the strip, stopped while this runs "
                        "(environment: PAUSE_SERVICE)")
    args = p.parse_args()
    if not args.test and not args.tv:
        p.error("no TV address: use --tv, set TV or try --test")
    if not args.no_led and not args.led:
        p.error("no LED controller address: use --led, set LED or try --no-led")
    if args.pixels < 1:
        p.error("--pixels must be positive")
    if args.tv and ":" not in args.tv:
        args.tv += ":5555"      # adb -s needs the full serial

    for tool in (["ffmpeg"] + ([] if args.test else ["adb"])):
        if not shutil.which(tool):
            sys.exit(f"{tool} not found.")
    if not args.test:
        out = subprocess.run(["adb", "connect", args.tv], capture_output=True, text=True, timeout=15)
        log("adb:", (out.stdout or out.stderr).strip())
        state = subprocess.run(["adb", "-s", args.tv, "get-state"], capture_output=True, text=True).stdout.strip()
        if state != "device":
            sys.exit(f"The TV is not ready (state: {state or 'none'}). Enable network debugging and accept "
                     "the 'Allow debugging?' prompt on the TV.")

    service = None if args.no_led else args.pause_service
    if service and subprocess.run(["systemctl", "is-active", "--quiet", service]).returncode:
        service = None          # not running: nothing to stop or bring back
    if service:
        subprocess.run(["sudo", "-n", "systemctl", "stop", service], check=False)
        log(f"Service {service} stopped for now.")
    try:
        asyncio.run(main_async(args))
    except KeyboardInterrupt:
        pass
    finally:
        if service:
            subprocess.run(["sudo", "-n", "systemctl", "start", service], check=False)
            log(f"Service {service} started again.")


if __name__ == "__main__":
    main()
