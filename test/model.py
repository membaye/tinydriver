"""
model.py, the bit exact reference model of tiny driver

this is the game written as plain python from the spec, not from the rtl:
signed integers, floor division, an explicit 24x8 car bitmap, a road and kerb
test per row, and a time of day taken from the game clock. no hardware tricks
at all, which is the point: the cocotb tests run the chip and check it against
this, frame by frame, so if the two ever disagree one of them is wrong.
"""

H_ACTIVE, V_ACTIVE = 640, 480
HORIZON, DY_MIN = 160, 24
CAR_X0, CAR_Y0, CAR_CELL = 224, 384, 8    # 24 x 8 cells of 8 px: 192 x 64 on screen
BAR_X0, BAR_Y0, BAR_Y1 = 64, 16, 24
SC_X0, SC_Y0 = 64, 32

BLACK, WHITE = 0b000000, 0b111111
YELLOW, ORANGE, RED, DARKRED = 0b111100, 0b111000, 0b110000, 0b100000


def grey(lvl):
    return (lvl << 4) | (lvl << 2) | lvl


# capital w body (orange in a crash), lowercase w roof (the lower 4 px of the cell),
# g grey (orange in a crash), k black, t tail light (red when braking),
# l corner lamp (orange, yellow in a crash), e exhaust
CAR = [
    "........................",
    "..wwwwwwwwwwwwwwwwwwww..",   # roof
    "..WKKKKKKKKKKKKKKKKKKW..",   # roof supports, rear window
    "WWWWWWWWWWWWWWWWWWWWWWWW",   # main body
    "WLTTTKKKKKKKKKKKKKKTTTLW",   # corner lamps, tail lights, black panel, plate
    "GGGGGGGGGGKKKKGGGGGGGGGG",   # bumper, plate
    "GGGGKKKEEKKKKKKEEKKKGGGG",   # exhausts
    "KKKKK..............KKKKK",   # tires
]
assert all(len(r) == 24 and r == r[::-1] for r in CAR)
# outer corners cut at 45 degrees, as (row, column from the outer edge): the
# roof and the body at the top of the cell, the tire at the bottom.
CAR_CUT_TOP, CAR_CUT_BOTTOM = {(1, 2), (3, 0)}, {(7, 0)}
# UW on the black plate (x 304..335, y 416..431), yellow, in 2 x 2 px font
# pixels: 20 x 12 px at (310, 418), so it's centred on the car.
UW_X0, UW_Y0 = 310, 418
PLATE_X0, PLATE_X1 = 304, 336       # the plate: car cells 10..13, rows 4..5
SUN_X0, SUN_Y0 = 448, 32            # sun / moon: 4 x 4 cells of 8 px, corners cut
SUN_COLOUR = [(3, 3, 0), None, None, (2, 2, 2)]   # day, golden hour, dusk (set: no sun), night (the moon)
UW_FONT = ["#..#.#...#", "#..#.#...#", "#..#.#...#", "#..#.#.#.#", "#..#.#.#.#", "####..#.#."]   # u, gap, w

def rgb6(r, g, b):
    """2 bit channels -> the chip's 6 bit colour {r1,r0,g1,g0,b1,b0}."""
    return (r << 4) | (g << 2) | b


ROAD_Y0 = HORIZON + DY_MIN          # first road row (184); 160..175 is the far field, 176..183 the verge
VERGE_Y0 = HORIZON + 16

# handling. these are the chip's values; a playtest script can override them to
# try a change by feel before it goes into the rtl.
SEGMENT_UNITS = 256                 # distance per bend: a new target each time odo wraps (11 bits)
CURVE_EASE_FRAMES = 4               # the bend moves 1 unit toward its target every 4 frames
TOP_SPEED = 63

# time of day follows the time extensions, a tribute to night driver: you
# drive until it's night. day below 200 points, golden hour after the first
# extension (200), dusk after the second (400), night from the third (600).
# the attract screen is night.
#              sky top      sky middle    sky horizon   far field    grass dark   grass light
#              (the three sky colours are dithered together, see sky_band)
PALETTE = [
    dict(sky0=(0, 1, 2), sky1=(1, 2, 3), sky2=(2, 3, 3), far=(0, 1, 0), g0=(0, 2, 1), g1=(1, 2, 1)),   # day
    dict(sky0=(1, 1, 3), sky1=(2, 2, 3), sky2=(3, 2, 1), far=(1, 1, 0), g0=(0, 2, 0), g1=(1, 2, 0)),   # golden
    dict(sky0=(1, 0, 1), sky1=(2, 0, 2), sky2=(3, 1, 1), far=(1, 0, 1), g0=(0, 1, 0), g1=(0, 2, 0)),   # dusk
    dict(sky0=(0, 0, 1), sky1=(0, 0, 1), sky2=(1, 0, 1), far=(0, 0, 0), g0=(0, 0, 0), g1=(0, 1, 0)),   # night
]
ROAD, KERB_R = rgb6(1, 1, 1), rgb6(3, 0, 0)


def phase_of(g):
    return 3 if g.game_over else min(g.score // 200, 3)


FONT = {
    0: ["###", "#.#", "#.#", "#.#", "###"],
    1: [".#.", "##.", ".#.", ".#.", "###"],
    2: ["###", "..#", "###", "#..", "###"],
    3: ["###", "..#", "###", "..#", "###"],
    4: ["#.#", "#.#", "###", "..#", "..#"],
    5: ["###", "#..", "###", "..#", "###"],
    6: ["###", "#..", "###", "#.#", "###"],
    7: ["###", "..#", "..#", "..#", "..#"],
    8: ["###", "#.#", "###", "#.#", "###"],
    9: ["###", "#.#", "###", "..#", "###"],
}


def to_signed(v, bits):
    v &= (1 << bits) - 1
    return v - (1 << bits) if v & (1 << (bits - 1)) else v


# ------------------------------------------------------------ frame engine
class Game:
    """the state the chip keeps between frames, and the once per frame update."""

    def __init__(self, enable_score=True):
        self.enable_score = enable_score
        self.odo = 0            # 11 bits, 3 fractional: wraps every segment (256 units)
        self.speed = 24         # 0..63; power up is the attract screen
        self.player_x = 0       # signed, |x| < 256
        self.curve = 0          # signed, -15..15
        self.lfsr = 0xE1
        self.secs = 0
        self.sec_div = 0
        self.crash_t = 0
        self.game_over = True
        self.braking = False
        self.score = 0          # as an integer 0..999 (bcd in hardware)
        self.chirp_t = 0        # frames of chirp left (new game, time extension)

    # --- helpers -----------------------------------------------------------
    @property
    def curve_neg(self):
        return self.curve < 0

    @property
    def curve_mag(self):
        return abs(self.curve)

    @property
    def crashing(self):
        return self.crash_t != 0

    @property
    def fc2(self):
        return (self.sec_div >> 2) & 1

    def lfsr_next(self):
        v = self.lfsr >> 1
        if self.lfsr & 1:
            v ^= 0xB8
        return v

    def curve_target(self):
        """the bend the road eases toward. lfsr[7:6] == 0 is a straight;
        otherwise lfsr[4:0] is the bend (-15..15, -16 excluded), scaled down
        early in a run by an arithmetic shift (floor): >> 2 below 100 points,
        >> 1 below 200, full from 200 on."""
        if (self.lfsr >> 6) == 0:
            return 0
        bend = to_signed(self.lfsr & 0x1F, 5)
        if bend == -16:
            bend = -15
        hundreds = self.score // 100
        if hundreds == 0:
            bend >>= 2
        elif hundreds == 1:
            bend >>= 1
        return bend

    def hit(self):
        return self.player_x >= 224 or self.player_x <= -225

    # --- one frame ---------------------------------------------------------
    ATTRACT_SPEED = 24

    def frame(self, left=0, right=0, accel=0, brake=0, start=0):
        """one frame tick. everything is decided from the pre-frame state,
        as the hardware does on a single clock edge."""
        self.braking = bool(brake)          # renderer: the brake button as currently held
        sec_tick = (self.sec_div == 59)
        fc = self.sec_div & 7
        secs_zero = (self.secs == 0)
        playing = not self.game_over and not secs_zero
        tgt = self.curve_target()
        cneg, cmag = self.curve_neg, self.curve_mag     # drift uses the pre-frame bend
        seg_len = SEGMENT_UNITS * 8                     # odo has 3 fractional bits
        odo_next = (self.odo + self.speed) % seg_len    # the register wraps at the segment boundary
        score_cross = ((odo_next >> 9) & 1) != ((self.odo >> 9) & 1)

        # time extension: +20 s each time the score reaches another 200
        # (199 -> 200, 399, 599, 799 -> 800). it plays the chirp, same as a new
        # game. secs never goes past 53 in play (200 points take >= 27 s), so
        # 6 bits need no cap.
        ext = (self.enable_score and playing and score_cross and
               self.score % 100 == 99 and (self.score // 100) % 2 == 1 and self.score // 100 != 9)
        new_game = self.game_over and secs_zero and bool(start)
        if new_game or ext:
            self.chirp_t = 7
        elif self.chirp_t:
            self.chirp_t -= 1

        self.sec_div = 0 if sec_tick else self.sec_div + 1
        secs_dec = self.secs - 1 if (sec_tick and not secs_zero) else self.secs
        self.secs = (secs_dec + 20) & 63 if ext else secs_dec

        # the road advances in every state
        if self.odo + self.speed >= seg_len:
            self.lfsr = self.lfsr_next()                # new segment
        if self.enable_score and playing and score_cross:
            self.score = min(self.score + 1, 999)
        if fc % CURVE_EASE_FRAMES == 0:
            if self.curve < tgt:
                self.curve += 1
            elif self.curve > tgt:
                self.curve -= 1
        self.odo = odo_next

        if self.game_over:
            if secs_zero and start:
                self.speed = 0
                self.player_x = 0
                self.secs = 60
                self.sec_div = 0
                self.game_over = False
                self.score = 0
            return

        if secs_zero:
            self.game_over = True
            self.speed = self.ATTRACT_SPEED
            self.player_x = 0
            self.crash_t = 0
            self.secs = 5
            self.sec_div = 0
            return

        crashing = self.crashing
        moving = self.speed != 0
        steer = 3 + (self.speed >> 4)
        drift = (cmag * (self.speed >> 3)) >> 3
        delta = 0
        if (left ^ right) and moving:
            delta += steer if right else -steer
        delta += drift if cneg else -drift
        px_next = self.player_x + delta

        if self.hit():
            self.speed = 0
            self.player_x = 0
            self.crash_t = 2
        else:
            # not crashed: |player_x| <= 223 and |delta| <= 19, so the 9 bit
            # register can't wrap. (on a crash frame px_next can overflow, but
            # it's thrown away, in the rtl as well as here.)
            assert -256 <= px_next <= 255
            self.player_x = px_next
            if crashing:
                if sec_tick:
                    self.crash_t -= 1
            elif brake:
                self.speed = self.speed - 2 if self.speed > 2 else 0
            elif accel:
                if (fc & 1) and self.speed < TOP_SPEED:
                    self.speed += 1
            elif fc == 0 and moving:
                self.speed -= 1


# ------------------------------------------------------------- renderer
def road_rows(g):
    """per-row geometry: dict row -> (centre, half_w, kerb_start, band)."""
    rows = {}
    for y in range(ROAD_Y0, V_ACTIVE):
        dy = y - HORIZON
        z = 8192 // dy
        coff = g.curve_mag * 1024 // dy
        term = (81920 - g.player_x * dy) // 256
        centre = term - coff if g.curve_neg else term + coff
        band = (((z + ((g.odo >> 3) & 31)) & 31) >> 3) & 1
        rows[y] = (centre, dy, dy - (dy >> 3), band)
    return rows


SKY_KEYS = ("sky0", "sky1", "sky2")


def sky_band(x, y):
    """which of the three sky colours pixel (x, y) takes: a 2x2 ordered dither
    over rows 56..79 and 120..143 blends each band into the next."""
    bay = (((x ^ y) & 1) << 1) | (y & 1)            # bayer threshold 0..3
    step = (y >> 3) & 31                            # pix_y[7:3]
    return 2 if step >= 15 + bay else 1 if step >= 7 + bay else 0


def star_at(x, y):
    if y < HORIZON and (x & 7) == 5 and (y & 7) == 3:
        yb = lambda b: (y >> b) & 1
        h = ((x >> 3) & 63) ^ ((yb(4) << 5) | (yb(7) << 4) | (yb(3) << 3) |
                               (yb(6) << 2) | (yb(8) << 1) | yb(5)) ^ ((x >> 9) & 1)
        return h == 37
    return False


# ---------------------------------------------------------------- scenery
# mountains and a treeline in the 64 rows above the horizon. the shapes are the
# ones the hardware gets almost for free (see renderer.v); the model just writes
# them down as geometry.
MOUNTAIN_ROWS = 64                  # y 96..159
PEAK_PITCH = 256                    # peaks at x = 64, 320, 576 (less the ridge jitter)
ROCK_LIT = [(2, 2, 2), (2, 1, 1), (2, 0, 1), (1, 0, 1)]   # day, golden hour, dusk, night


def ridge(y):
    """x of the ridge of the middle peak on row y: 313..320. it wanders with
    three bits of the number of the line above, which roughens the slopes."""
    p = y - 1
    return 313 + (((p >> 2) & 1) << 2 | ((p >> 4) & 1) << 1 | (p & 1))


def scenery_at(x, y):
    """what stands at a sky pixel: None, 'front' or 'back' (firs), 'rock',
    'rock_lit', 'snow' or 'snow_lit'."""
    alt = HORIZON - 1 - y                               # rows above the horizon
    if not 0 <= alt < MOUNTAIN_ROWS:
        return None
    if alt < 32:                                        # the treeline, y 128..159
        row = 31 - alt                                  # 0 at the top
        width = (row >> 2) + (row & 3)                  # a fir widens 1 px a row, and steps back 2 every 4th row
        u = (x & 7) if (x & 8) else 7 - (x & 7)         # distance from the trunk, firs 16 px apart
        col = x >> 4
        short_f = (col ^ (col >> 2) ^ (col >> 3)) & 1   # front row: a hash of the column picks the short firs
        short_b = ((x >> 3) ^ col) & 1                  # back row: every other fir is short
        if u + 4 * short_f < width:
            return "front"
        if (7 - u) + 2 * short_b < width:               # the back row stands in the front row's gaps
            return "back"
    d = (x - ridge(y)) % PEAK_PITCH                     # distance to the nearest ridge
    if d >= PEAK_PITCH // 2:
        d = PEAK_PITCH - 1 - d
    if 2 * alt + d > (94 if x < 192 else 126 if x < 448 else 62):   # slope 2:1; peaks 47, 63 and 31 rows high
        return None
    lit = ((x >> 6) ^ (x >> 7)) & 1                     # the face right of each ridge
    a, b = ((x >> 3) ^ (x >> 5)) & 1, ((x >> 2) ^ (x >> 4)) & 1
    snow = alt >= 44 - (0, 0, 2, 4)[a << 1 | b]         # a ragged snow line
    return ("snow" if snow else "rock") + ("_lit" if lit else "")


def car_at(g, x, y):
    """the car's colour at a pixel, or None where the car isn't."""
    if not (CAR_X0 <= x < CAR_X0 + 24 * CAR_CELL and CAR_Y0 <= y < CAR_Y0 + 8 * CAR_CELL):
        return None
    row, col = (y - CAR_Y0) // CAR_CELL, (x - CAR_X0) // CAR_CELL
    side = col if col < 12 else 23 - col                           # column, counted from the outer edge
    sx = (x - CAR_X0) % CAR_CELL                                   # pixel within the cell ...
    sx = sx if col < 12 else CAR_CELL - 1 - sx                     # ... counted from the outer side
    sy = (y - CAR_Y0) % CAR_CELL                                   # ... and from the top
    flash = g.crashing and g.fc2                                   # the car flashes in a crash
    ch = CAR[row][col]
    if ch == ".":
        return None
    if (row, side) in CAR_CUT_TOP and sx + sy < 7:                 # a corner cut away
        return None
    if (row, side) in CAR_CUT_BOTTOM and sx < sy:
        return None
    if row in (4, 5) and PLATE_X0 <= x < PLATE_X1:                 # the number plate
        letter = (UW_X0 <= x < UW_X0 + 20 and UW_Y0 <= y < UW_Y0 + 12 and
                  UW_FONT[(y - UW_Y0) // 2][(x - UW_X0) // 2] == "#")
        return YELLOW if letter != flash else BLACK                # inverted in step with the flash
    if ch == "w":
        return (ORANGE if flash else WHITE) if sy >= 4 else None   # the roof, only its lower half
    if ch == "W":
        return ORANGE if flash else WHITE
    if ch == "G":
        return ORANGE if flash else grey(2)
    if ch == "E":                                                  # exhaust: 4 px high
        return (ORANGE if flash else grey(2)) if 2 <= sy < 6 else BLACK
    if ch in "TL" and sy in (0, 7):                                # the lamps are 6 px high, set in the panel
        return BLACK
    if ch == "T":
        return RED if g.braking else DARKRED
    if ch == "L":
        return YELLOW if flash else ORANGE
    return BLACK


def pixel(g, rows, x, y):
    """colour of one pixel, from the spec: first match wins."""
    P = PALETTE[phase_of(g)]
    night = phase_of(g) == 3
    # score
    if g.enable_score and SC_X0 <= x < SC_X0 + 48 and SC_Y0 <= y < SC_Y0 + 20:
        cx, cy = x - SC_X0, y - SC_Y0
        didx, dcol, drow = cx // 16, (cx % 16) // 4, cy // 4
        if dcol != 3:
            dval = (g.score // (100, 10, 1)[didx]) % 10
            if FONT[dval][drow][dcol] == "#":
                if g.game_over:
                    return YELLOW if g.fc2 else ORANGE
                return WHITE
    # time bar
    if not g.game_over and BAR_Y0 <= y < BAR_Y1 and BAR_X0 <= x < BAR_X0 + 8 * g.secs:
        return RED if g.secs < 10 else WHITE
    # car
    c = car_at(g, x, y)
    if c is not None:
        return c
    # sun / moon
    if SUN_COLOUR[phase_of(g)] is not None and SUN_X0 <= x < SUN_X0 + 32 and SUN_Y0 <= y < SUN_Y0 + 32:
        cx, cy = (x - SUN_X0) // 8, (y - SUN_Y0) // 8
        if not (cx in (0, 3) and cy in (0, 3)):
            return rgb6(*SUN_COLOUR[phase_of(g)])
    # sky, far field, road
    if y < HORIZON:
        what = scenery_at(x, y)
        if what == "front":                             # the firs in front: the far field's colour
            return rgb6(*P["far"])
        if what == "back":                              # the firs behind them: dark grass
            return rgb6(*P["g0"])
        if what == "snow_lit":
            return WHITE
        if what == "snow":                              # snow in shadow: the horizon sky colour
            return rgb6(*P["sky2"])
        if what == "rock_lit":
            return rgb6(*ROCK_LIT[phase_of(g)])
        if what == "rock":                              # rock in shadow: the zenith sky colour
            return rgb6(*P["sky0"])
        if night and star_at(x, y):
            return WHITE
        return rgb6(*P[SKY_KEYS[sky_band(x, y)]])
    if y < VERGE_Y0:
        return rgb6(*P["far"])
    if y < ROAD_Y0:                                     # a plain strip between the far field and the bands
        return rgb6(*P["g0"])
    c, w, k, band = rows[y]
    d = x - c if x >= c else c - x - 1
    if d < k:
        return ROAD
    if d < w:
        return KERB_R if band else WHITE
    return rgb6(*(P["g1"] if band else P["g0"]))


def render(g):
    rows = road_rows(g)
    return [[pixel(g, rows, x, y) for x in range(H_ACTIVE)] for y in range(V_ACTIVE)]


# ---------------------------------------------------------------- audio
def audio(g, vc):
    """the 1-bit audio output (uio_out[7]) on scanline vc. every tone is a
    bit of the line counter, so there are no oscillators: bit k is a square
    wave at 31 469 / 2^(k+1) hz. first match wins:

      attract screen    silent
      crash             noise: vc[2] mixed with vc[1], vc[3] and vc[5] under
                        sec_div[2:0], so the buzz changes every frame
      chirp             7 frames after a new game or a time extension:
                        4 frames of vc[4] (~980 hz), then 3 of vc[3] (~1970 hz)
      last 10 seconds   a 0.13 s beep (8 frames) at the start of each second, vc[4]
      otherwise         silent (an engine note was tried and taken out)
    """
    vc &= 0x1FF
    b = lambda k: (vc >> k) & 1
    if g.game_over:
        return 0
    if g.crashing:
        d = g.sec_div
        return b(2) ^ (b(3) & d & 1) ^ (b(5) & (d >> 1) & 1) ^ (b(1) & (d >> 2) & 1)
    if g.chirp_t:
        return b(4) if g.chirp_t >= 4 else b(3)
    if g.secs < 10 and g.sec_div < 8:
        return b(4)
    return 0


def rgb_to_uo(rgb, hsync=1, vsync=1):
    """pack a 6-bit {r1,r0,g1,g0,b1,b0} colour the way uo_out carries it."""
    r1, r0 = (rgb >> 5) & 1, (rgb >> 4) & 1
    g1, g0 = (rgb >> 3) & 1, (rgb >> 2) & 1
    b1, b0 = (rgb >> 1) & 1, rgb & 1
    return (hsync << 7) | (b0 << 6) | (g0 << 5) | (r0 << 4) | (vsync << 3) | (b1 << 2) | (g1 << 1) | r1


def uo_to_rgb(uo):
    r1, g1, b1 = uo & 1, (uo >> 1) & 1, (uo >> 2) & 1
    r0, g0, b0 = (uo >> 4) & 1, (uo >> 5) & 1, (uo >> 6) & 1
    return (r1 << 5) | (r0 << 4) | (g1 << 3) | (g0 << 2) | (b1 << 1) | b0
