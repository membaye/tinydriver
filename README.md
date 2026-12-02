![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# Tiny Driver

Tiny Driver is a pseudo 3D racing game on a single tiny tapeout GF180nm tile, inspired by Atari's Night Driver. You drive down an endless winding road against a 60 second clock, and every 200 points buys 20 more seconds and moves the day on toward night, where the roads continually turn tighter as your score rises. Veering off costs you a time penalty, so stay on the road. The goal is in the title of the original, drive until it's night!

![Tiny Driver at the four times of day](docs/gameplay.png)

- **How it works, how to play, and what hardware you need:** [docs/info.md](docs/info.md)
- **Hardware:** TinyVGA Pmod (required), Gamepad Pmod or 5 buttons, Audio Pmod (optional)
- **Tests:** `make -C test` runs the cocotb suite against `test/model.py`, a Python reference model of the game

## What is Tiny Tapeout?

Tiny Tapeout is an educational project that aims to make it easier and cheaper than ever to get your digital and analog designs manufactured on a real chip.

To learn more and get started, visit https://tinytapeout.com.