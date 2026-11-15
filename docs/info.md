<!---

This file is used to generate your project datasheet. Please fill in the information below and delete any unused
sections.

You can also include images in this folder and reference them in the markdown. Each image must be less than
512 kb in size, and the combined size of all images must be less than 1 MB.
-->

## How it works

**Tiny Driver** is a pseudo-3D driving game, after Atari's 1976 *Night Driver*, implemented entirely
in digital logic on a single Tiny Tapeout GF180MCU tile. You steer a car down an endless winding road
between pylons; the chip generates the VGA signal itself and plugs straight into a monitor through
the TinyVGA Pmod. Controls are five buttons on the input pins or an SNES pad on the Tiny Tapeout
Gamepad Pmod. There is no processor, no program and no memory.

![Tiny Driver gameplay]("Frame rendered by the RTL in simulation")

The constraint that shapes the whole design is that **a tile has no RAM**. One frame of 640×480 at
6-bit colour is 1.84 Mbit; the whole design holds 218 flip-flops. The usual approach — fill a
framebuffer and shift it out to the screen — is not available. So the chip never stores the picture:
it holds about seventy bits of game state and *derives* every pixel the instant the monitor asks
for it, 25,175,000 times a second.

---

## Architecture

![Block Diagram]("Functional block diagram")

One clock domain at 25.175 MHz, organised as three groups of logic that update at three rates. Two
counters drive everything: `hc` counts 0–799 across a scanline and `vc` counts 0–524 down a frame
(800 × 525 × 60 Hz = 25.175 MHz). End of pixel, end of line and end of frame are the only three
events in the chip; each one triggers one group below. Data flows strictly downward — frame → line →
pixel — so there is no feedback path, no handshaking and no clock-domain crossing.

| File | Module | Rate | Function |
| ---- | ------ | ---- | -------- |
| `tt_um_tinydriver.v` | top | — | Pin mapping, instantiates everything |
| `vga_timing.v` | `vga_timing` | 25.175 MHz | `hc`/`vc` counters, registered `hsync`/`vsync`, `active` |
| `controls.v` | `controls` | — | Raw button synchroniser, merged with the gamepad |
| `gamepad_pmod.v` | `gamepad_pmod` | — | Serial receiver for the Tiny Tapeout Gamepad Pmod |
| `game_state.v` | `game_state` | 60 Hz | Physics, drift, track LFSR, timer, crash, score |
| `depth_divider.v` | `depth_divider` | 31.5 kHz | Serial restoring divider, one quotient bit per clock |
| `line_engine.v` | `line_engine` | 31.5 kHz | Per-row depth, road centre and width, pylon capture |
| `renderer.v` | `renderer` | 25.175 MHz | Pylon test, car, HUD, stars, colour priority mux |
| `car_sprite.v` | `car_sprite` | 25.175 MHz | 20 × 7 one-bit sprite ROM, half stored and mirrored |
| `score_digits.v` | `score_digits` | 25.175 MHz | Three BCD digits in a 3 × 5 dot font |
| `goose_sprite.v` | `goose_sprite` | 25.175 MHz | Canada goose constellation in the sky, for the University of Waterloo |

### Frame path — 60 Hz (`game_state`)

Runs on the first clock of vertical blanking, when the monitor is idle for ~36,000 clocks. The whole
game advances on that one edge, in a fixed priority order:

| Block | What it does |
| ----- | ------------ |
| **Controls** | The five raw pins pass through one flip-flop; the game samples them once per frame into its own registers, which makes those the second synchroniser stage. Sampling at 60 Hz is also the debounce. |
| **Car physics** | Adders only. `speed` ±1 from throttle and brake; `player_x` moves by ±(3 + `speed[5:4]`) per frame while steering. |
| **Cornering drift** | Subtracts (\|`curve`\| × `speed[5:3]`) >> 3 from `player_x` toward the outside of every bend. Drift grows faster with speed than steering does, so above about ¾ throttle a sharp bend beats full steering and you have to brake for corners. |
| **Track generator** | An 8-bit Galois LFSR stepped every 256 distance units picks the next bend; one segment in four is a straight. Eight flip-flops and one XOR give an endless, non-repeating road that is deterministic from reset, so a testbench can predict every corner. |
| **Game state** | Odometer, 1 Hz tick, 60-second countdown, 1–2 s crash hold, three-digit BCD score (+1 per 64 units). |
| **Attract screen** | Power-up and the end of every game land here: the road keeps scrolling at a fixed speed with the car centred, controls are ignored and the last score pulses yellow/orange. START is locked out for 5 s so a mashed button can't skip the score, then begins a new game. It *is* the game-over state, so it costs almost nothing. |

### Line path — 31.5 kHz (`line_engine`, `depth_divider`)

Runs in the 160 idle clocks at the end of every scanline and prepares the *next* line. Perspective
is per row: every pixel on a row is the same distance away, so depth is a function of the row alone.
With `dy = row − horizon`:

| Quantity | Formula | Hardware |
| -------- | ------- | -------- |
| depth `z` | 8192 / dy | serial divider, 10 clocks (hc 641–650) |
| bend | \|curve\| × 1024 / dy | **the same divider**, 10 clocks (hc 657–666) |
| road half-width | dy | the row counter itself — the road is scaled so the projection is free |
| player offset | player_x × dy / 256 | an accumulator that subtracts `player_x` once per row |
| road centre | 320 + bend − offset | one 12-bit adder |

Both divisions have the same divisor, so one restoring divider does both back to back; the bend
needs no multiplier and the offset needs none either, because it is linear in `dy` and `dy` grows by
exactly one per row. The line path contains **no multiplier at all**.

A pylon exists on rows where (z + odometer phase) mod 32 < 8. As the odometer grows the pattern slides
toward the viewer — that is the entire forward-motion animation; nothing is stored and nothing is
moved. A post spans several rows; its centre and width are latched on its first (farthest) row so it
stands vertical instead of leaning with the road. The offset accumulator steps at hc = 640, the start of
blanking, and everything for the next line is latched at hc = 672 by a strobe that is decoded one
clock early and registered, so its fan-out starts at a flip-flop.

### Pixel path — 25.175 MHz (`renderer`)

Evaluated on every visible clock, so it contains comparisons only — no multiply, no divide, no
counters. The pylon test is the one deep piece, and it is split over two clocks (below), which is what
keeps the full-rate path inside the clock period at the slow corner:

| Block | What it does |
| ----- | ------------ |
| **Pylon comparator** | `abs(abs(x − centre) − w) ≤ w >> 5`. The two posts sit symmetrically about the centre, so one absolute-difference test covers both. Both absolute values are taken by inversion only (one short when negative); the two shortfalls are added back in the final 4-bit compare, which keeps the test exact without two 11-bit incrementers. Verified exhaustively: 364 million cases, zero mismatches. Two pipeline stages: `abs(x − centre)` is computed one clock early for the pixel coming up and registered, so the second subtraction and the compare get a clock of their own. "The pixel coming up" needs no incrementer, because the line engine stores `pl_c` as centre − 1 (folded into the accumulator's start value, 319 × 256); the wrap from hc 799 to pixel 0 forces the operand to −1. The picture is unchanged pixel for pixel. |
| **Car sprite** | 20 × 7 pixels at 4×, white, one bit per pixel, left half stored (70 bits) and mirrored by inverting the column index. Tail lights are a two-column decode that turns bright red while the brake button is held; they read the synchronised button directly, with no register of their own. |
| **HUD** | Time bar: one comparison per pixel, 8 px per second, white, red under 10 s. Score: three digits from a 3 × 5 font. Both windows are aligned so the address decode is free. |
| **Stars** | One candidate pixel per 8 × 8 cell of sky, lit when a 6-bit hash of its coordinates hits one value. No star list. |
| **Goose constellation** | A Canada goose in flight, upper right of the sky. Stored as a solid 24 × 12-cell silhouette, which merges into far less logic than a list of scattered stars; each cell then lights one pixel at an offset scrambled from its coordinates, so the dots look irregular. No flip-flops: the table is written as AND-OR logic, because Yosys turns a constant `case` table into a ROM and folds the row register into it, which cost 22 flip-flops. `ENABLE_GOOSE = 0` removes it. |
| **Priority mux** | Score → bar → car → pylon → goose or star → black; six colour bits into output flip-flops. |

![Where the clocks are]("Spare clock cycles per line and per frame")

### Reset policy

Every register that holds game or control state is reset. Pure datapath registers that are always
loaded before they are read are deliberately left without reset, which saves one gate per flip-flop
on a tile where every gate counts: the divider's remainder and quotient (loaded at hc = 640 on every
line), `z_lo` (loaded every line), the offset accumulator (initialised at row 159 of every frame),
`pl_c`/`pl_w` (only read while `post_l` is set, and `post_l` is reset), the gamepad's bit index
and data synchroniser (only used after the receiver has locked), and the timing copies described
below. Each module header lists its own.

### Timing copies

Three pieces of frame-rate logic are registered every clock even though they are only used at the
frame tick: the signed drift, and the two "odometer crossed a segment / score boundary" bits. Their
inputs change only at the frame tick, and the frame tick never falls on two consecutive clocks, so the
copy is always current when it is read. The result is bit-exact, and it takes a multiply and a 12-bit
add off the clock period. `frame_tick` itself, the divider's load and run strobes, and the pylon capture enable are decoded
one clock early and registered for the same fan-out reason as the line latch.

`rst_n` is registered on chip as a three-stage chain with one tap per group of blocks (timing, line
and pixel; game; controls); the game group has a second, inverted tap on the same clock for its
odometer, LFSR and score, so each tap drives about 30 flip-flops. The pin arrives late, because the flow assumes 20% of the clock period of
external delay, and it fanned out to about 120 flip-flops; three small trees that start at
flip-flops replace one large late one. It is a chain rather than three parallel copies because
synthesis merges identical flip-flops. The groups leave reset one clock apart, which nothing depends
on: the game only moves on `frame_tick`. Testbenches should allow three clocks after releasing
`rst_n` before poking internal state, as `test.py` does.

---

## How the game works

![What generates what]("Annotated frame")

> **The car is bolted to the centre of the screen and never moves.** Steering slides the whole road
> one way; the bend in the track slides it the other. Playing the game is cancelling the two so the
> pylons stay centred on you. If either wins, the nearest post arrives at the car's own column — and
> that is the crash.

The crash rule is one comparison per frame: is \|`player_x`\| ≥ 224? That is the same question as
whether the nearest post has reached the car's column. There is no collision geometry and no sprite
overlap test.

### Complete game state

| Register | Width | Meaning |
| -------- | ----- | ------- |
| `odo` | 12 | Distance travelled, 3 fractional bits |
| `speed` | 6 | 0–63, in ⅛ distance units per frame |
| `player_x` | 9 | Lateral position, two's complement; crash at \|x\| ≥ 224 |
| `curve` | 5 | Current bend, two's complement, −15…+15 |
| `lfsr` | 8 | Track generator |
| `secs` | 6 | Seconds remaining; doubles as the 5 s attract-screen START lockout |
| `sec_div` | 6 | Counts 60 frames; its low bits are the frame sub-counter |
| `crash_t` | 2 | Crash hold, in seconds |
| `game_over` | 1 | Attract screen |
| `score` | 12 | Three BCD digits |

Sixty-seven bits. Everything on screen is those numbers put through comparators. The full design is
218 flip-flops in the RTL: 22 video timing, 29 controls and gamepad, 76 game (67 state, 9 timing
copies and the frame strobe), 19 divider, 49 line engine (including four registered strobes),
19 pixel path (6 colour, 13 pylon stage) and 4 reset; 206 with the score compiled out, and the goose
adds none.

---

## Table of I/O Assignments

The output bit order is **fixed by the TinyVGA Pmod**; the gamepad pins are **fixed by the Tiny Tapeout
Gamepad Pmod**. One bit in the wrong place on either produces a black screen or a dead controller.

| Internal Mapping | Pin Mapping | I/O |
| ---------------- | ----------- | --- |
| STEER_L | ui_in[0] | In — steer left |
| STEER_R | ui_in[1] | In — steer right |
| THROTTLE | ui_in[2] | In — accelerate |
| BRAKE | ui_in[3] | In — brake |
| PMOD_LATCH | ui_in[4] | In — Gamepad Pmod: rising edge ends a frame |
| PMOD_CLK | ui_in[5] | In — Gamepad Pmod: one rising edge per bit |
| PMOD_DATA | ui_in[6] | In — Gamepad Pmod: button bits, MSB first, active low |
| START | ui_in[7] | In — start / restart |
| R1 | uo_out[0] | Out — red, high bit |
| G1 | uo_out[1] | Out — green, high bit |
| B1 | uo_out[2] | Out — blue, high bit |
| VSYNC | uo_out[3] | Out — frame sync, active low |
| R0 | uo_out[4] | Out — red, low bit |
| G0 | uo_out[5] | Out — green, low bit |
| B0 | uo_out[6] | Out — blue, low bit |
| HSYNC | uo_out[7] | Out — line sync, active low |
| — | uio[7:0] | Unused; `uio_oe` tied to 0, so there are no internal tri-states |
| CLK | clk | In — 25.175 MHz |
| RST_N | rst_n | In — synchronous reset, active low |
| ENA | ena | In — tied high by the harness, unused |

**Gamepad.** The Pmod's microcontroller polls an SNES pad and re-sends the 12 button bits (B, Y,
Select, Start, Up, Down, Left, Right, A, X, L, R) on a three-wire serial link, 24 bits per latch for
two controllers, second controller first. The receiver counts bits modulo 12 and captures only the
five it needs, straight into their final registers: `accel = B | Up`, `brake = Y | Down`, Left, Right,
Start. Nothing is captured until a latch edge has been followed by a clock edge, so static levels on
unconnected pins can never register a press. Once a frame has been received the raw pins are ignored
entirely, because the Pmod leaves them unconnected and a floating input must not be able to steer the
car (a reset re-enables them).

---

## Specifications

| Specification | Target Value |
| ------------- | ------------ |
| Process | GF180MCU (gf180mcuD) |
| Die area | 1 tile, 340 × 160 µm |
| Clock | 25.175 MHz, single domain |
| Reset | `rst_n`, synchronous, active low; registered on chip (blocks leave reset 1–3 clocks after the pin) |
| Video output | 640 × 480 @ 60 Hz VGA, TinyVGA Pmod |
| Colour depth | 6 bits, 2 per channel |
| Flip-flops | 218 (206 without score) |
| On-chip memory | **0 bits** |
| Multipliers | **0** — one 4 × 3 bit product in the frame path; the line path uses one serial divider twice |
| Clock domains | 1 |
| Internal tri-states | none |
| Controls | 5 buttons on `ui_in`, or SNES pad via the Gamepad Pmod |

The clock is not a free parameter: VGA 640 × 480 @ 60 Hz requires 800 × 525 × 60 = 25.175 MHz, and
the monitor will not lock if the design is driven far from it. Make sure the hardening flow uses a
**39 ns** clock period (`clock_hz: 25175000` in `info.yaml`); the template's default 20 ns reports
timing failures that are not real.

If the tile runs short of area, the feature switches in `tt_um_tinydriver.v` each remove one feature
and nothing else: `ENABLE_GOOSE = 0` drops the constellation, `ENABLE_SCORE = 0` drops the score
counter, BCD incrementer and digit renderer (12 flip-flops and roughly a hundred cells).

---

## Work Schedule

| Date | Deliverable |
| ---- | ----------- |
| Oct 8 | Task 2 — video timing, road and pylon rendering correct in simulation; first cocotb tests passing |
| Oct 22 | Game logic complete: physics, drift, crash, score. First full hardening run to measure area |
| Nov 5 | Task 3 — feature freeze. Gate-level simulation against the same cocotb suite as the RTL |
| Nov 26 | Task 4 — post-layout verification, timing closure, DRC / LVS / antenna clean |
| Dec 3 | Final GDS submitted with `info.yaml` and documentation |

**Matthew Embaye — design:** architecture and all RTL, video timing, divider and geometry, game logic
and sprites, gamepad receiver, hardening runs.

**Yacine Ouhrouche — test and verification:** Python reference model, cocotb suite and CI, gate-level
and post-layout simulation, area and timing review.

**Both:** documentation, `info.yaml`, final submission.

---

## How to test

`test/model.py` is a bit-exact reference model written from the specification rather than from the
RTL: signed integers, floor division, an explicit 20 × 7 car bitmap and a two-post pylon test. Every
test below checks the chip against it.

### cocotb (`make -C test`, and `GATES=yes` for the gate-level netlist)

| Test | Mode | What it proves |
| ---- | ---- | -------------- |
| `test_reset` | RTL + GL | Syncs idle high, colour black, bidirectional pins disabled after reset |
| `test_vga_timing` | RTL + GL | hsync low 96 clocks in an 800-clock line; vsync low 2 lines in a 525-line frame |
| `test_frame_match` | RTL + GL | One complete frame compared pixel-by-pixel with the model |
| `test_gamepad` | RTL + GL | Pmod serial protocol: first frame arms, second decodes; Y and Down both brake; raw pins masked once a pad is present — all observed through the tail-light pixel |
| `test_divider` | RTL | Every road row (dy 24…319), both divisions, against integer division |
| `test_gameplay` | RTL | 2000 frames of random driving — crashes, timeouts, restarts — every state register equal to the model after every frame |
| `test_attract` | RTL | Powers up in attract; road scrolls and controls are ignored; START locked out for the 5 s hold, then begins a game |

The white-box tests poke the video counters to jump straight to each frame tick, so 2000 frames take
seconds instead of 840 million clocks. The track is a deterministic LFSR, so the model knows every bend
before it arrives.

### On hardware

TinyVGA Pmod on the output header, monitor on the Pmod, clock at 25.175 MHz. Either drive
`ui_in[3:0]` and `ui_in[7]` from buttons or the demo board, or plug the Gamepad Pmod into the input
header and press any button once (the first frame only arms the receiver). The chip powers up on the attract screen; press START to play. If the monitor does not
lock, check the clock frequency first and the output bit order second: those are the only two things
that produce no picture at all. If the gamepad does not respond, the bit order and polarity are the
`idx` case and `ACTIVE_LOW` parameter in `gamepad_pmod.v`.

---

## External hardware

- **TinyVGA Pmod** — resistor-ladder DAC on the dedicated output pins, driving a standard VGA monitor.
- **Tiny Tapeout Gamepad Pmod** (optional) — SNES controller interface on `ui_in[6:4]`.
- Otherwise, five momentary buttons or switches on `ui_in[3:0]` and `ui_in[7]`.

---

## References

- Tiny Tapeout — clock and VGA specifications: [https://tinytapeout.com/specs/clock/](https://tinytapeout.com/specs/clock/)
- TinyVGA Pmod: [https://github.com/mole99/tiny-vga](https://github.com/mole99/tiny-vga)
- Tiny Tapeout Gamepad Pmod (protocol, firmware, reference driver): [https://github.com/psychogenic/gamepad-pmod](https://github.com/psychogenic/gamepad-pmod)
- VGA 640×480 @ 60 Hz timing: [http://tinyvga.com/vga-timing/640x480@60Hz](http://tinyvga.com/vga-timing/640x480@60Hz)
- GF180MCU open PDK: [https://gf180mcu-pdk.readthedocs.io/](https://gf180mcu-pdk.readthedocs.io/)
- Atari *Night Driver* (1976): [https://en.wikipedia.org/wiki/Night_Driver_(video_game)](https://en.wikipedia.org/wiki/Night_Driver_(video_game))
- Lou's Pseudo-3D Page — row-based perspective projection: [http://www.extentofthejam.com/pseudo/](http://www.extentofthejam.com/pseudo/)

---

## Day/night build: what changed

This build keeps everything above except the pylons, the goose constellation and the small car. The University of Waterloo reference is now the number plate. Changes:

| Area | Taped-out design | Day/night build |
|---|---|---|
| Road | White pylons at the road edges, one centre/width captured per pylon | Grey road, red/white kerbs, light/dark grass; the line engine latches the centre and width on every road row (rows 184–479) |
| Road test | `| |x − c| − w | ≤ w/32` | `r = rw − d`: kerb if `r > 0`, road if `r > rw/8`; one subtraction and two comparisons |
| Motion cue | Pylons on rows where `(z + odo[7:3]) mod 32 < 8` | Kerbs and grass alternate on bit 3 of the same sum |
| Sky | Black with hashed stars and the goose constellation | Three colour bands (rows 0, 64, 128); dark far field on rows 160–183; stars at night only |
| Time of day | — | From the game clock: day (60–45 s), golden hour (44–30), dusk (29–15), night (14–0 and the attract screen) |
| Goose | Constellation (`goose_sprite.v`) | Removed. A flying goose was tried and cost about 6% of the tile, because anything that moves needs a position register and the logic around it |
| Car | 20 × 7 cells of 4 px (80 × 28), one colour, tail lights overlaid | 24 × 8 cells of 8 px (192 × 64) on rows 384–447: roof, grey rear wing with struts, dark gap under the wing, tail lights, black number plate, tyres. Four colours, chosen by where the cell is, so no table. Doubling the cell size is free: the column and row are still bit slices of `pix_x` and `pix_y` |
| Number plate | — | "UW" in yellow on black, California style: 32 × 16 px of car cells, with 20 × 12 px letters made of 2 × 2 px font pixels. Every font pixel starts on an even x and y, so each font row is a 16-bit constant indexed by `pix_x` bits directly. In rows 4–5 the plate is the only black on the car, so the letters are a yellow-or-black choice inside the car's black colour, with no plate test of their own |
| Crash | Pylons flash red | The car's body flashes orange and the plate inverts (black on yellow) on the same beat; the wing and tyres keep their colour |
| Pins, clock, controls, game rules | unchanged | unchanged |

Utilisation: about 88% of the tile with 214 flip-flops (the taped-out design is 88.1% with 218).

A lesson from the first CI run: deriving the road's half-width from `pix_y` (dy = y − 160 is a 4-bit subtraction) saved 10 flip-flops and about 2.4% of the tile, but missed setup by 1.6 ns at the slow corner. `pix_y` drives logic all over the chip, so the resizer buffered it with `dlyb_1` delay cells, adding about 11 ns before the road test started. The half-width register is back: it is a low-fanout copy of exactly the bits the road test needs, and that is worth its area. The collision rule is unchanged: you crash at the same steering offset as before, whatever the size of the car.
