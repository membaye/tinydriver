# SPDX-FileCopyrightText: © 2026 Matthew Embaye
# SPDX-License-Identifier: Apache-2.0
"""
cocotb tests for tt_um_tinydriver

these run the actual chip (the rtl, or the gate level netlist) in a simulator
and check it against model.py, the plain python version of the game. all
sampling happens on the falling edge of clk, once everything launched by the
rising edge before it has settled.

black box tests (run in both rtl and gate level simulation, only touch the pins):
  test_reset        outputs defined, syncs idle, attract screen sky after reset
  test_vga_timing   sync pulse widths and positions, 800 x 525 frame
  test_frame_match  one full frame compared pixel by pixel with model.py
  test_gamepad      gamepad pmod serial protocol, lock in and raw pin masking

white box tests (rtl only, they poke internal registers to skip ahead):
  test_divider      every road row, both divisions
  test_gameplay     2000 frames of random driving against the model
"""
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge

# model.py lives next to this file; make that importable however the
# simulator was launched.
_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)
if not os.path.isfile(os.path.join(_HERE, "model.py")):
    raise ImportError("test/model.py is missing: it is the reference model these "
                      "tests compare against.  Commit it alongside test.py.")
import model  # noqa: E402

GL = os.environ.get("GATES", "no") == "yes"


# ----------------------------------------------------------------- helpers
async def start(dut):
    cocotb.start_soon(Clock(dut.clk, 39.72, unit="ns").start())   # 25.175 mhz
    dut.ena.value = 1
    dut.ui_in.value = 0
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    # rst_n is registered on chip in a three stage chain (see the top level),
    # so the blocks leave reset 1-3 clocks after the pin. let it finish before
    # the white box tests start poking internal registers.
    await ClockCycles(dut.clk, 3)
    await FallingEdge(dut.clk)


def uo(dut):
    """uo_out as an integer; an undefined (x/z) bit reads as 0 and is
    flagged by uo_defined(), so gate level x propagation is reported
    rather than crashing the helper."""
    return int(str(dut.uo_out.value).lower().replace("x", "0").replace("z", "0"), 2)


def uo_defined(dut):
    s = str(dut.uo_out.value).lower()
    return "x" not in s and "z" not in s


def hsync(dut):
    return (uo(dut) >> 7) & 1


def vsync(dut):
    return (uo(dut) >> 3) & 1


async def tick(dut, n=1):
    """advance n clocks, landing on a falling edge."""
    await ClockCycles(dut.clk, n, rising=False)


LINE, FRAME = 800, 800 * 525


async def wait_while(dut, level, sync, limit):
    """clock for as long as `sync` (hsync or vsync) reads `level`, and return
    how many clocks that was. it fails, rather than waits for ever, if the
    sync bit is undefined or doesn't change within `limit` clocks: in a
    gate level run an x on a sync pin reads as 0, and a plain while loop on
    it never ends."""
    n = 0
    while sync(dut) == level:
        bit = str(dut.uo_out.value).lower()[0 if sync is hsync else 4]
        assert bit in "01", "%s is undefined (%s): uo_out = %s" % (sync.__name__, bit, dut.uo_out.value)
        assert n < limit, "%s stayed %d for more than %d clocks" % (sync.__name__, level, limit)
        await FallingEdge(dut.clk)
        n += 1
    return n


async def wait_for_frame_start(dut, settle=False):
    """return when the next falling edge will show pixel (0, 0).

    the frame tick (line 480) precedes the vsync pulse (lines 490-491). with
    settle=True an extra frame is skipped so that a frame tick is guaranteed
    to have sampled the inputs as they are now, wherever we are in the frame."""
    if settle:
        await wait_while(dut, 0, vsync, FRAME)
        await wait_while(dut, 1, vsync, FRAME)
        await wait_while(dut, 0, vsync, FRAME)
    await wait_while(dut, 1, vsync, FRAME)
    await wait_while(dut, 0, vsync, FRAME)
    # uo_out now shows (0, 492); lines 492..524 remain before (0, 0)
    await tick(dut, 33 * 800 - 1)


async def pixel_at(dut, x, y):
    """colour of pixel (x, y) in the first frame that reflects the current inputs."""
    await wait_for_frame_start(dut, settle=True)
    await tick(dut, y * 800 + x + 1)
    return model.uo_to_rgb(uo(dut))


def bcd(n):
    return ((n // 100) << 8) | (((n // 10) % 10) << 4) | (n % 10)


def game(dut):
    return dut.user_project.u_game


# ------------------------------------------------------------------- tests
@cocotb.test()
async def test_reset(dut):
    await start(dut)
    assert uo_defined(dut), "uo_out has undefined bits after reset: %s" % dut.uo_out.value
    assert hsync(dut) == 1 and vsync(dut) == 1, "syncs must idle high"
    # the top row is sky; after reset the game is on the attract screen, which is night.
    want = model.pixel(model.Game(), {}, 0, 0)
    assert model.uo_to_rgb(uo(dut)) == want, "top row after reset must be the night sky"
    # uio[7] is the audio output; it's silent on the attract screen.
    assert int(dut.uio_oe.value) == 0x80, "only uio[7] (audio) is an output"
    assert int(dut.uio_out.value) == 0, "audio must be silent after reset"


@cocotb.test()
async def test_vga_timing(dut):
    await start(dut)
    await wait_while(dut, 1, hsync, LINE)
    low = await wait_while(dut, 0, hsync, LINE)
    period = low + await wait_while(dut, 1, hsync, LINE)
    assert low == 96, "hsync low for %d clocks, expected 96" % low
    assert period == 800, "line is %d clocks, expected 800" % period

    await wait_while(dut, 1, vsync, FRAME)
    low = await wait_while(dut, 0, vsync, FRAME)
    period = low + await wait_while(dut, 1, vsync, FRAME)
    assert low == 2 * 800, "vsync low for %d clocks, expected 1600" % low
    assert period == 800 * 525, "frame is %d clocks, expected 420000" % period


@cocotb.test()
async def test_frame_match(dut):
    """with no input the car doesn't move, so the second frame after reset
    (the first one after a frame tick) must equal the model after one frame."""
    await start(dut)
    g = model.Game()
    g.frame()
    ref = model.render(g)
    await wait_for_frame_start(dut)
    bad = 0
    for y in range(480):
        for x in range(640):
            await FallingEdge(dut.clk)
            got = model.uo_to_rgb(uo(dut))
            if got != ref[y][x] or not uo_defined(dut):
                bad += 1
                if bad <= 10:
                    dut._log.error("pixel (%d,%d): dut %s model %s" % (x, y, format(got, "06b"), format(ref[y][x], "06b")))
        await tick(dut, 160)
    assert bad == 0, "%d pixels differ from the model" % bad


async def pad_frame(dut, bits, period=6):
    """clock `bits` (first bit first, 1 = pressed) into the pmod lines, then latch."""
    base = int(dut.ui_in.value) & 0x8F
    for b in bits:
        wire = 1 if b else 0                       # active high on the wire
        dut.ui_in.value = base | (wire << 6)
        await tick(dut, period)
        dut.ui_in.value = base | (wire << 6) | (1 << 5)
        await tick(dut, period)
    dut.ui_in.value = base
    await tick(dut, period)
    dut.ui_in.value = base | (1 << 4)
    await tick(dut, period)
    dut.ui_in.value = base
    await tick(dut, period)


def pad_bits(b=0, y=0, sel=0, st=0, up=0, down=0, left=0, right=0, a=0, x=0, l=0, r=0):
    return [b, y, sel, st, up, down, left, right, a, x, l, r]


async def tail_light(dut):
    """black box probe of the merged brake button: the tail lights are bright
    red while braking. samples the left tail light (x 244, row 420)."""
    return await pixel_at(dut, 244, 420)


@cocotb.test()
async def test_gamepad(dut):
    await start(dut)
    # raw brake pin -> bright red tail lights
    dut.ui_in.value = 1 << 3
    assert await tail_light(dut) == model.RED, "raw brake"
    dut.ui_in.value = 0
    assert await tail_light(dut) == model.DARKRED, "raw released"
    # the first pmod frame only arms the receiver; the second is decoded
    await pad_frame(dut, pad_bits() + pad_bits(y=1))
    await pad_frame(dut, pad_bits() + pad_bits(y=1))
    assert await tail_light(dut) == model.RED, "Y on the gamepad should brake"
    # raw pins are masked once a gamepad is present (they float behind the pmod)
    await pad_frame(dut, pad_bits() + pad_bits())
    dut.ui_in.value = 1 << 3
    assert await tail_light(dut) == model.DARKRED, "raw brake must be ignored with a gamepad"
    dut.ui_in.value = 0
    # down also brakes (merged with y); controller-2 bits are ignored
    await pad_frame(dut, pad_bits(y=1, b=1) + pad_bits(down=1))
    assert await tail_light(dut) == model.RED, "Down on the gamepad should brake"


@cocotb.test(skip=GL)
async def test_divider(dut):
    """every road row, both divisions, and what is built from them; then the
    mountain rows, which reuse the same registers. the
    quotient has no register of its own: it's collected in rc[9:0], the bend
    already inverted when the curve is negative, and at hc 672 the road centre
    is written over it."""
    await start(dut)
    vga, line = dut.user_project.u_vga, dut.user_project.u_line
    await tick(dut, 800)                                     # one whole line, so that every line register is loaded
    # sky rows first: there the same registers describe the mountains. the
    # half-width is twice the (negative) dy and the centre is the ridge,
    # whatever the curve.
    for vc in (0, 37, 94, 95, 126, 127, 157, 158):
        for curve in (0, 15, -15):
            game(dut).curve.value = curve & 31
            vga.vc.value = vc                                # this line prepares row vc + 1
            vga.hc.value = 639
            await tick(dut, 34)                              # past hc 672
            assert int(line.rw.value) == (2 * (vc - 159)) & 511, "sky rw, line %d" % vc
            assert int(line.rc.value) == model.ridge(vc + 1) - 1, "sky rc, line %d curve %d" % (vc, curve)
    vga.vc.value = 159                                       # the line before the first road row ...
    await tick(dut, 2)                                       # ... leaves the accumulator at the road's start value
    for dy in range(24, 320):
        for curve in (0, 1, 7, 15, -1, -7, -15):
            odo = (dy * 37 + curve) & 0x7FF                  # sweep the band phase as well
            game(dut).odo.value = odo
            game(dut).curve.value = curve & 31
            vga.vc.value = dy + 159
            vga.hc.value = 639
            await tick(dut, 12)                              # rw and load at 640, shift 641..650
            assert int(line.rw.value) == dy, "rw dy=%d" % dy
            q = int(line.rc.value) & 1023
            assert q == 16384 // dy, "dy=%d: q=%d expected %d" % (dy, q, 16384 // dy)
            await tick(dut, 16)                              # band_l and load |curve| at 656, shift 657..666
            band = ((8192 // dy + (odo >> 3)) >> 3) & 1
            assert int(line.band_l.value) == band, "band_l dy=%d odo=%d" % (dy, odo)
            bend = abs(curve) * 1024 // dy
            q = int(line.rc.value) & 1023
            assert q == (bend ^ 1023 if curve < 0 else bend), "dy=%d curve=%d: q=%d" % (dy, curve, q)
            await tick(dut, 6)                               # centre at 672
            centre = 320 + bend if curve >= 0 else 320 - bend   # player_x is 0 after reset
            rc = model.to_signed(int(line.rc.value), 12)
            assert rc == centre - 1, "dy=%d curve=%d: rc=%d expected %d" % (dy, curve, rc, centre - 1)


@cocotb.test(skip=GL)
async def test_gameplay(dut):
    """jump straight to each frame tick and compare every state register
    with the model over 2000 frames of random driving. the jump is to
    (798, 479): line_end is decoded from hc 798 and registered, and the frame
    strobes are built from it, so the update lands three clocks later."""
    await start(dut)
    g = model.Game()
    rnd = random.Random(42)
    btn = [0, 0, 1, 0, 0]
    for n in range(2000):
        if n % 23 == 0:
            btn = [int(rnd.random() < p) for p in (0.35, 0.35, 0.8, 0.15, 0.05)]
        left, right, accel, brake, st = btn
        dut.ui_in.value = (st << 7) | (brake << 3) | (accel << 2) | (right << 1) | left
        dut.user_project.u_vga.hc.value = 798                # the end of the line is a ff,
        dut.user_project.u_vga.vc.value = 479                # set from 798: start one clock back
        await tick(dut, 3)                                   # line_end (and the sync stage), frame_tick, update
        g.frame(left, right, accel, brake, st)
        gs = game(dut)
        got = dict(
            odo=int(gs.odo.value), speed=int(gs.speed.value),
            player_x=model.to_signed(int(gs.player_x.value), 9),
            curve=model.to_signed(int(gs.curve.value), 5),
            lfsr=int(gs.lfsr.value), secs=int(gs.secs.value),
            sec_div=int(gs.sec_div.value), crash_t=int(gs.crash_t.value),
            game_over=bool(int(gs.game_over.value)), score=int(gs.score.value),
            chirp_t=int(dut.user_project.u_aud.chirp_t.value))
        want = dict(odo=g.odo, speed=g.speed, player_x=g.player_x, curve=g.curve,
                    lfsr=g.lfsr, secs=g.secs, sec_div=g.sec_div, crash_t=g.crash_t,
                    game_over=g.game_over, score=bcd(g.score), chirp_t=g.chirp_t)
        assert got == want, "frame %d:\n dut   %s\n model %s" % (n, got, want)


@cocotb.test(skip=GL)
async def test_attract(dut):
    """power up and game end both land on the attract screen: the road scrolls,
    controls are ignored, start is locked out for the 5 s hold, then accepted."""
    await start(dut)
    gs = game(dut)

    async def tick_frame(buttons=0):
        dut.ui_in.value = buttons
        dut.user_project.u_vga.hc.value = 798
        dut.user_project.u_vga.vc.value = 479
        await tick(dut, 3)

    assert int(gs.game_over.value) == 1 and int(gs.secs.value) == 0, "must power up in attract"
    odo0 = int(gs.odo.value)
    for _ in range(30):
        await tick_frame(0b00000101)                     # steer left + throttle: ignored
    assert int(gs.odo.value) == odo0 + 30 * 24, "attract road must scroll at speed 24"
    assert int(gs.player_x.value) == 0 and int(gs.score.value) == 0
    await tick_frame(0x80)                               # start
    assert int(gs.game_over.value) == 0 and int(gs.secs.value) == 60, "START must begin a game"

    gs.secs.value = 0                                    # jump to the end of the game
    gs.score.value = 0x123
    await tick_frame(0)
    assert int(gs.game_over.value) == 1 and int(gs.secs.value) == 5
    for _ in range(4 * 60):
        await tick_frame(0x80)                           # start held during the hold
    assert int(gs.game_over.value) == 1 and int(gs.score.value) == 0x123, "START must be locked out"
    for _ in range(90):
        await tick_frame(0)
    assert int(gs.game_over.value) == 1, "no auto-restart after the hold"
    await tick_frame(0x80)
    assert int(gs.game_over.value) == 0 and int(gs.score.value) == 0, "START after the hold"


@cocotb.test(skip=GL)
async def test_audio(dut):
    """put the game in each sound state and compare the audio pin with the
    model on lines spread through one frame (no frame tick in between)."""
    await start(dut)
    gs, aud = game(dut), dut.user_project.u_aud
    cases = [
        ("quiet, slow", dict(speed=8,  secs=30, sec_div=20)),
        ("quiet, fast", dict(speed=56, secs=30, sec_div=20)),
        ("beep",       dict(speed=40, secs=7,  sec_div=3)),
        ("no beep",    dict(speed=40, secs=7,  sec_div=30)),
        ("chirp low",  dict(speed=0,  secs=60, sec_div=1, chirp_t=6)),
        ("chirp high", dict(speed=0,  secs=60, sec_div=5, chirp_t=2)),
        ("crash",      dict(speed=0,  secs=40, sec_div=37, crash_t=2)),
        ("attract",    dict(speed=24, secs=3,  sec_div=37, game_over=True)),
    ]
    for name, st in cases:
        g = model.Game()
        g.game_over = False
        for k, v in st.items():
            setattr(g, k, v)
        await wait_for_frame_start(dut)
        gs.speed.value, gs.secs.value, gs.sec_div.value = g.speed, g.secs, g.sec_div
        gs.crash_t.value, gs.game_over.value = g.crash_t, int(g.game_over)
        aud.chirp_t.value = g.chirp_t
        await tick(dut, 400)                                 # mid-line 0
        bad = []
        for y in range(470):
            got = (int(dut.uio_out.value) >> 7) & 1
            if got != model.audio(g, y):
                bad.append(y)
            await tick(dut, 800)
        assert not bad, "%s: audio differs from the model on lines %s" % (name, bad[:10])


@cocotb.test(skip=GL)
async def test_extension(dut):
    """time extensions and the curve ramp: start just below 100, 200, 800 and
    999 points at full speed and run model and rtl in lockstep across the
    boundary, comparing every state register each frame."""
    await start(dut)
    gs, aud = game(dut), dut.user_project.u_aud
    rnd = random.Random(7)
    for score0, lfsr0 in ((97, 0xD7), (197, 0x5B), (797, 0xC9), (997, 0x6E)):
        g = model.Game()
        g.game_over, g.secs, g.sec_div, g.speed = False, 20, 10, 63
        g.score, g.odo, g.lfsr, g.curve, g.player_x = score0, 0, lfsr0, 0, 0
        gs.game_over.value, gs.secs.value, gs.sec_div.value, gs.speed.value = 0, 20, 10, 63
        gs.score.value, gs.odo.value, gs.lfsr.value = bcd(score0), 0, lfsr0
        gs.curve.value, gs.player_x.value, gs.crash_t.value = 0, 0, 0
        aud.chirp_t.value = 0
        await tick(dut, 2)
        exts = 0
        for n in range(120):
            steer = rnd.choice((0, 0, 1, 2))
            left, right = int(steer == 1), int(steer == 2)
            dut.ui_in.value = (1 << 2) | (right << 1) | left
            dut.user_project.u_vga.hc.value = 798
            dut.user_project.u_vga.vc.value = 479
            await tick(dut, 3)
            before = g.secs
            g.frame(left, right, 1, 0, 0)
            exts += g.secs > before
            got = dict(secs=int(gs.secs.value), score=int(gs.score.value),
                       curve=model.to_signed(int(gs.curve.value), 5), lfsr=int(gs.lfsr.value),
                       speed=int(gs.speed.value), crash_t=int(gs.crash_t.value),
                       chirp_t=int(aud.chirp_t.value))
            want = dict(secs=g.secs, score=bcd(g.score), curve=g.curve, lfsr=g.lfsr,
                        speed=g.speed, crash_t=g.crash_t, chirp_t=g.chirp_t)
            assert got == want, "start %d, frame %d:\n dut   %s\n model %s" % (score0, n, got, want)
        # 197 -> 200 and 797 -> 800 extend once; 97 -> 100 and 997 never do
        assert exts == (1 if score0 in (197, 797) else 0), "start %d: %d extensions" % (score0, exts)
