# TV Ambilight (experimental)

<p align="center"><img src="assets/logo.png" alt="TV Ambilight logo" width="220"></p>

[![CI](https://github.com/kopebax/tv-ambilight/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/kopebax/tv-ambilight/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/github/license/kopebax/tv-ambilight?color=blue)](LICENSE)
[![Status: experimental](https://img.shields.io/badge/status-experimental-orange)](#what-works)
[![Haskell](https://img.shields.io/badge/Haskell-GHC%209.6-5e5086?logo=haskell&logoColor=white)](#development)
[![Platform: Linux](https://img.shields.io/badge/platform-Linux-555?logo=linux&logoColor=white)](#requirements)
[![Android TV over ADB](https://img.shields.io/badge/Android%20TV-ADB-3ddc84?logo=android&logoColor=white)](#how-it-works)
[![LED: Magic Home A3](https://img.shields.io/badge/LED-Magic%20Home%20A3-e91e63)](#requirements)

Lights an LED strip in the colours of an Android TV screen, with no capture card and nothing installed on the TV.

A Linux machine in the same network reads the picture over ADB and drives a Magic Home A3 controller over Wi-Fi.

## What works

It works for everything shown on the TV except DRM-protected and Dolby content:

| Content | Result |
| --- | --- |
| Home screen, menus, apps and video | works |
| DRM-protected content, such as Netflix | does not work: Android hides it from screen capture |
| Dolby content | does not work |

The project is experimental and was tested on one setup: a Sharp AQUOS TV with Android 14 and a 70-pixel strip. On the home screen it reached about 30 fps from the TV and 21 fps on the strip.

## Requirements

- Linux, x86_64 for the ready-made program (other machines can [build it](#development))
- `adb` and `ffmpeg` 5.1 or newer (Arch: `android-tools ffmpeg`, Debian/Ubuntu: `adb ffmpeg`)
- an Android TV with ADB debugging over the network enabled
- an addressable LED strip on a Magic Home **A3** controller

## Installation

```bash
git clone https://github.com/kopebax/tv-ambilight.git
cd tv-ambilight
mkdir -p bin
curl -fsSL https://github.com/kopebax/tv-ambilight/releases/latest/download/tv-ambilight-linux-x86_64.tar.gz | tar -xz -C bin
```

Try it without a TV or a strip first. This decodes a generated picture and prints the frame rate until you press Ctrl+C:

```bash
bin/tv-ambilight --test --no-led
```

Then set the addresses and allow the connection on the TV:

```bash
cp config.example config        # set TV, LED and PIXELS
adb connect 192.0.2.10:5555     # your TV's address; accept the prompt on the TV
```

## Usage

```bash
./ambilight start [options]     # runs in the background, log in log.txt
./ambilight status | log | stop
```

| Option | Default | Meaning |
| --- | --- | --- |
| `--mode` | `columns` | `columns`: the picture from left to right along the strip; `single`: one colour for the whole strip |
| `--brightness` | `1.0` | brightness multiplier, 0–1 |
| `--saturation` | `1.3` | saturation boost, 1 = unchanged |
| `--gamma` | `1.2` | above 1 darkens dark scenes more |
| `--smoothing` | `0.25` | smoothing time constant in seconds |
| `--size` | `320x180` | capture resolution |

`bin/tv-ambilight --help` lists all options, including `--tv`, `--led` and `--pixels`, which override `config`.

If the strip was off, it is turned on at start and off again at exit.

### Sharing the strip with another service

If a systemd service already drives the strip, set `PAUSE_SERVICE` in `config`. The service is stopped while Ambilight runs and started again at exit. This needs passwordless `sudo` for the user that runs Ambilight, for example in `/etc/sudoers.d/tv-ambilight`:

```
your-user ALL=(root) NOPASSWD: /usr/bin/systemctl stop my-led-service, /usr/bin/systemctl start my-led-service
```

## How it works

```
TV ── adb exec-out screenrecord (H.264) ──► ffmpeg ──► 70×8 thumbnail ──► LED colours ──► A3 controller
```

- ffmpeg scales each frame down to one column per LED and 8 rows. Dark pixels are skipped, so letterbox bars do not dull the colours.
- Colours are blurred slightly along the strip and smoothed over time.
- A frame is sent only when the controller has taken the previous ones, so the strip does not lag behind.
- The controller is driven directly over TCP, with the messages of the [flux_led](https://github.com/Danielhiversen/flux_led) library.
- Android ends `screenrecord` after 180 s. It is restarted automatically, with a gap of about a second.

ADB gives full control over the TV. Enable network debugging only on a network you trust.

## Development

TV Ambilight is written in Haskell. Build it with GHC 9.6 and cabal 3.10 (for example from [GHCup](https://www.haskell.org/ghcup/)):

```bash
cabal build
cabal install --installdir=bin --install-method=copy --overwrite-policy=always   # into bin/, where ambilight looks
```

The tests need neither a TV nor a strip. The decoding test is skipped without `ffmpeg`.

```bash
cabal test
```

`scripts/build-release.sh` builds the release archive in Docker.

Adding `-probesize 32 -analyzeduration 0` to reduce latency does not work: ffmpeg then fails to detect the stream.

## Disclaimer

This is an independent project, not affiliated with or endorsed by Google, Sharp, Magic Home or Philips. "Ambilight" is a trademark of its owner and is used here only to describe the effect.

## License

[MIT](LICENSE)
