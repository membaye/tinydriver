"""
model.py -- bit-exact reference model of Tiny Driver.

Written from the specification, not from the RTL: signed integers, floor
division, an explicit 24x8 car bitmap, a road-and-kerb test per row and a
time of day taken from the game clock.  Used by
the cocotb tests (and by the in-sandbox RTL simulator) to check the design
frame by frame.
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


# W body (orange in a crash), G grey, K black, T tail light (red when braking)
CAR = [
    "....WWWWWWWWWWWWWWWW....",   # roof
    ".GGGGGGGGGGGGGGGGGGGGGG.",   # rear wing
    "..WWWGWKKKKKKKKKKWGWWW..",   # deck, wing struts, dark gap under the wing
    "WWWWWWWWWWWWWWWWWWWWWWWW",   # body
    "WTTTTWWWWWKKKKWWWWWTTTTW",   # tail lights, number plate (black)
    "WWWWWWWWWWKKKKWWWWWWWWWW",   # number plate
    "WWWWWWWWWWWWWWWWWWWWWWWW",   # bumper
    "KKKKK..............KKKKK",   # tyres
]
assert all(len(r) == 24 and r == r[::-1] for r in CAR)
# UW on the black plate (x 304..335, y 416..431), yellow, in 2 x 2 px font
# pixels: 20 x 12 px at (310, 418), so it is centred on the car.
UW_X0, UW_Y0 = 310, 418
UW_FONT = ["#..#.#...#", "#..#.#...#", "#..#.#...#", "#..#.#.#.#", "#..#.#.#.#", "####..#.#."]   # U, gap, W

def rgb6(r, g, b):
    """2-bit channels -> the chip's 6-bit colour {R1,R0,G1,G0,B1,B0}."""
    return (r << 4) | (g << 2) | b


ROAD_Y0 = HORIZON + DY_MIN          # first road row (184); 160..183 is the far field

# Time of day comes from the game clock: day (secs >= 45), golden hour (>= 30),
# dusk (>= 15), night (< 15).  The attract screen (secs 5..0) is night.
#              sky y<64     sky 64..127   sky 128..159  far field    grass dark   grass light
PALETTE = [
    dict(sky0=(0, 1, 2), sky1=(1, 2, 3), sky2=(2, 3, 3), far=(0, 1, 0), g0=(0, 2, 0), g1=(0, 3, 0)),   # day
    dict(sky0=(1, 1, 3), sky1=(2, 2, 3), sky2=(3, 2, 1), far=(1, 1, 0), g0=(0, 2, 0), g1=(1, 2, 0)),   # golden
    dict(sky0=(1, 0, 1), sky1=(2, 0, 2), sky2=(3, 1, 1), far=(1, 0, 1), g0=(0, 1, 0), g1=(0, 2, 0)),   # dusk
    dict(sky0=(0, 0, 1), sky1=(0, 0, 1), sky2=(1, 0, 1), far=(0, 0, 0), g0=(0, 0, 0), g1=(0, 1, 0)),   # night
]
ROAD, KERB_R = rgb6(1, 1, 1), rgb6(3, 0, 0)


def phase_of(secs):
    return 0 if secs >= 45 else 1 if secs >= 30 else 2 if secs >= 15 else 3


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
    """State the chip keeps between frames, and the once-per-frame update."""

    def __init__(self, enable_score=True):
        self.enable_score = enable_score
        self.odo = 0            # 12 bits, 3 fractional
        self.speed = 24         # 0..63; power-up is the attract screen
        self.player_x = 0       # signed, |x| < 256
        self.curve = 0          # signed, -15..15
        self.lfsr = 0xE1
        self.secs = 0
        self.sec_div = 0
        self.crash_t = 0
        self.game_over = True
        self.braking = False
        self.score = 0          # as an integer 0..999 (BCD in hardware)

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
        bend = to_signed(self.lfsr & 0x1F, 5)
        if bend == -16:
            bend = -15
        return 0 if (self.lfsr >> 6) == 0 else bend

    def hit(self):
        return self.player_x >= 224 or self.player_x <= -225

    # --- one frame ---------------------------------------------------------
    ATTRACT_SPEED = 24

    def frame(self, left=0, right=0, accel=0, brake=0, start=0):
        """One frame tick.  Everything is decided from the pre-frame state,
        as the hardware does on a single clock edge."""
        self.braking = bool(brake)          # renderer: the brake button as currently held
        sec_tick = (self.sec_div == 59)
        fc = self.sec_div & 7
        secs_zero = (self.secs == 0)
        playing = not self.game_over and not secs_zero
        tgt = self.curve_target()
        cneg, cmag = self.curve_neg, self.curve_mag     # drift uses the pre-frame bend
        odo_next = (self.odo + self.speed) & 0xFFF

        self.sec_div = 0 if sec_tick else self.sec_div + 1
        if sec_tick and not secs_zero:
            self.secs -= 1

        # the road advances in every state
        if ((odo_next >> 11) & 1) != ((self.odo >> 11) & 1):
            self.lfsr = self.lfsr_next()
        if self.enable_score and playing and ((odo_next >> 9) & 1) != ((self.odo >> 9) & 1):
            self.score = min(self.score + 1, 999)
        if (fc & 1) == 0:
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
        assert -256 <= px_next <= 255

        if self.hit():
            self.speed = 0
            self.player_x = 0
            self.crash_t = 2
        else:
            self.player_x = px_next
            if crashing:
                if sec_tick:
                    self.crash_t -= 1
            elif brake:
                self.speed = self.speed - 2 if self.speed > 2 else 0
            elif accel:
                if (fc & 1) and self.speed != 63:
                    self.speed += 1
            elif fc == 0 and moving:
                self.speed -= 1


# ------------------------------------------------------------- renderer
def road_rows(g):
    """Per-row geometry: dict row -> (centre, half_w, kerb_start, band)."""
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


def star_at(x, y):
    if y < HORIZON and (x & 7) == 5 and (y & 7) == 3:
        yb = lambda b: (y >> b) & 1
        h = ((x >> 3) & 63) ^ ((yb(4) << 5) | (yb(7) << 4) | (yb(3) << 3) |
                               (yb(6) << 2) | (yb(8) << 1) | yb(5)) ^ ((x >> 9) & 1)
        return h == 37
    return False


def pixel(g, rows, x, y):
    """Colour of one pixel, from the spec: first match wins."""
    P = PALETTE[phase_of(g.secs)]
    night = phase_of(g.secs) == 3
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
    if CAR_X0 <= x < CAR_X0 + 24 * CAR_CELL and CAR_Y0 <= y < CAR_Y0 + 8 * CAR_CELL:
        row, col = (y - CAR_Y0) // CAR_CELL, (x - CAR_X0) // CAR_CELL
        if row in (4, 5) and 10 <= col <= 13:                      # the number plate
            letter = (UW_X0 <= x < UW_X0 + 20 and UW_Y0 <= y < UW_Y0 + 12 and
                      UW_FONT[(y - UW_Y0) // 2][(x - UW_X0) // 2] == "#")
            inverted = g.crashing and g.fc2                         # flips in step with the body's flash
            return YELLOW if letter != inverted else BLACK
        ch = CAR[(y - CAR_Y0) // CAR_CELL][(x - CAR_X0) // CAR_CELL]
        if ch == "T":
            return RED if g.braking else DARKRED
        if ch == "G":
            return grey(2)
        if ch == "K":
            return BLACK
        if ch == "W":
            return ORANGE if (g.crashing and g.fc2) else WHITE      # the car flashes in a crash
    # sky, far field, road
    if y < HORIZON:
        if night and star_at(x, y):
            return WHITE
        return rgb6(*(P["sky2"] if y >= 128 else P["sky1"] if y >= 64 else P["sky0"]))
    if y < ROAD_Y0:
        return rgb6(*P["far"])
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


def rgb_to_uo(rgb, hsync=1, vsync=1):
    """Pack a 6-bit {R1,R0,G1,G0,B1,B0} colour the way uo_out carries it."""
    r1, r0 = (rgb >> 5) & 1, (rgb >> 4) & 1
    g1, g0 = (rgb >> 3) & 1, (rgb >> 2) & 1
    b1, b0 = (rgb >> 1) & 1, rgb & 1
    return (hsync << 7) | (b0 << 6) | (g0 << 5) | (r0 << 4) | (vsync << 3) | (b1 << 2) | (g1 << 1) | r1


def uo_to_rgb(uo):
    r1, g1, b1 = uo & 1, (uo >> 1) & 1, (uo >> 2) & 1
    r0, g0, b0 = (uo >> 4) & 1, (uo >> 5) & 1, (uo >> 6) & 1
    return (r1 << 5) | (r0 << 4) | (g1 << 3) | (g0 << 2) | (b1 << 1) | b0
