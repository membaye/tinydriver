/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * the line rate engine module calculates everything the next row needs during 
 * horizontal blanking it so the renderer only has to compare
 *
 * perspective is per row, not per pixel: every pixel on a row is the same
 * distance away, so depth only depends on the row. with dy = row - horizon:
 *
 *   z        = 8192 / dy                 depth, used to space the kerb and grass bands
 *   width    = dy                        road half-width, which is just the row counter;
 *                                        the road is scaled so the projection is free
 *   centre   = 320 + bend - offset
 *     bend   = |curve| * 1024 / dy       far rows swing more than near rows
 *     offset = player_x * dy / 256       the road slides past a car that never moves
 *
 * one serial divider does both divisions back to back (same divisor), so
 * there's no multiplier anywhere in the line path. the work is laid out in
 * three 16 clock slots at the start of blanking:
 *
 *   hc 640      rw is dy of the next row from here on (twice dy above the
 *               horizon); step acc (the player offset, below)
 *               load 16          hc 641..650  shift -> rc[9:0] = 16384/dy, z = rc[9:1]
 *   hc 656      band_l <= bit 3 of (z + odometer phase)
 *               load |curve|     hc 657..666  shift -> rc[9:0] = |curve|*1024/dy
 *   hc 672      rc <= road centre
 *   hc 799      rc starts to count; one down per pixel, to the end of the row
 *
 * the offset is linear in dy, and dy grows by exactly one per row, so an
 * accumulator that subtracts player_x once per line replaces the multiply,
 * acc = 319*256 - player_x*dy, and the centre's base term is just acc[17:8]
 *
 * rc holds centre - 1, not centre; counted down by x, that's exactly the one's
 * complement of x - centre, the form the renderer folds (see below). the -1 is
 * free, since it's folded into the accumulator's start value (319*256 instead
 * of 320*256; floor((a - 256) / 256) = floor(a / 256) - 1)
 *
 * another cheeky optimization here, rc is four registers in one. the renderer 
 * only reads it for visible pixels, so during screen blanking its low ten bits 
 * are free to be the divider's quotient shift register; first for z, then for 
 * the bend, and at hc 672 the centre is built from the bend sitting in it and 
 * written back over it. a separate quotient register would be ten more ffs
 *
 * its fourth job is the renderer's subtraction. the renderer needs every
 * pixel's distance from the centre, x - centre, but x goes up by one every
 * clock, so the difference is just a count: starting from the centre, rc steps
 * down once per pixel and holds centre - 1 - x. that's the one's complement of
 * x - centre, and the renderer's distance is an xor with the sign, which gives
 * the same answer from either. the 12 bit subtractor that used to sit between
 * the pixel counter and the distance register is gone, and with it a dozen
 * loads on the busiest nets on the chip
 *
 * and there's no decrementer either! the centre adder is only needed on one
 * clock per line, so outside the slot strobes its first operand is all ones
 * (minus one) and the carry input chooses: -1 + 0 steps rc down, -1 + 1 holds
 * it. so rc has no hold mux
 *
 * rw is the divisor as well as the half width. it follows the line counter a
 * clock behind and moves on to the next row at hc 640, once the last visible
 * pixel is gone, so the same nine ffs serve the renderer on screen and the
 * divider in blanking
 *
 * for the road, kerbs and grass, every road row has its own centre and half width, so
 * the renderer can colour road, kerb and grass with one subtraction and two
 * comparisons per pixel. the kerbs and grass alternate in bands: band = bit 3
 * of (z + odometer phase), so each band is 8 depth units long, and as the
 * odometer grows the bands slide toward the viewer. this is the entire forward
 * motion animation!
 *
 * for the mountains, above the horizon the engine has nothing to do, so the same
 * registers describe the mountain range instead. a mountain is a road turned
 * upside down, with a centre and a half width per row, the half width shrinking
 * toward the peak. on the lines that prepare a sky row:
 *
 *   rw <= 2 * dy          dy is negative there, so rw is 510 - 2*alt with
 *                         alt = 159 - row: it drops two per row going up,
 *                         which is a 2:1 slope
 *   rc <= 312 + jitter    both quotients are forced to zero, leaving the
 *                         accumulator's start value, three of whose bits are
 *                         row number bits: the ridge moves 0..7 pixels from
 *                         row to row, which roughens up the slopes
 *
 * the renderer folds the count every 256 pixels on those rows, so one centre
 * becomes a whole range of peaks. this costs a 2:1 mux on rw and one gate; the
 * jitter bits replace constant bits, picked so that the line before the first
 * road row (159) loads the road's own start value
 *
 * and nothing here has a reset, the three strobes are decodes of the pixel counter,
 * which is reset, and rw is a function of the two counters, rewritten every
 * clock. acc, rc, band_l and the divider's remainder are loaded on every line
 * before the next visible pixel, and acc restarts on every row above the
 * horizon, long before the first road row reads it
 */

`default_nettype none

module lines (
    input  wire        clk,
    input  wire [1:0]  slot_no,     // hc[5:4], 0, 1, 2 in the three slots of the schedule
    input  wire [9:0]  pix_x_next,  // hc at the next clock, for the registered strobes
    input  wire        h_active,    // hc < 640, the line is on screen
    input  wire        line_end,    // hc == 799, from a ff
    input  wire [9:0]  pix_y,
    input  wire [8:0]  player_x,    // two's complement
    input  wire        curve_neg,
    input  wire [3:0]  curve_mag,
    input  wire [3:0]  odo_phase,   // odo[6:3]
    output reg  [11:0] rc,          // road centre - 1 at hc 672, then the pixel count, centre - 1 - x for the pixel coming up
    output reg  [8:0]  rw,          // this row's dy, road half width (outer edge of the kerb); 2*dy in the sky
    output reg         band_l       // kerb red / grass light on this row
);

  localparam [9:0]  HORIZON  = 10'd160;

  // ----------------------------------------------------------- schedule
  // three strobes run everything. they're decoded from hc_next and
  // registered, so at hc = x they hold the decode of x (the same schedule),
  // but their fan-out trees start at a ff instead of at the heavily loaded
  // pixel counter bits
  //
  //   slot     the first clock of each slot: hc 640, 656 and 672
  //   step     the first of those alone: hc 640, once per line
  //   div_run  the ten clocks after each of the first two: 641..650, 657..666
  //
  // step gets a ff of its own because an 18 bit subtraction starts at it (the
  // accumulator, below); decoded from slot and the counter, it would arrive
  // behind the counter's fan-out buffers. same reason it drives the
  // accumulator and nothing else. everywhere else the slot number comes
  // straight from the counter (slot_no = hc[5:4]), since nothing deep comes after it
  wire win_n     = (pix_x_next[9:5] == 5'b10100);                                 // 640..671: slots 0 and 1
  wire win2_n    = (pix_x_next[9:4] == 6'b101010);                                // 672..687: slot 2
  wire nib_run_n = (pix_x_next[3:0] != 4'd0) && (pix_x_next[3:0] <= 4'd10);       // low nibble 1..10
  wire nib0_n    = (pix_x_next[3:0] == 4'd0);                                     // low nibble 0: a slot starts
  reg  slot;
  reg  step;
  reg  div_run;

  always @(posedge clk) begin                                   // decodes of hc, no reset needed
    slot    <= (win_n || win2_n) && nib0_n;
    step    <= win_n && !pix_x_next[4] && nib0_n;               // 640 is the only multiple of 32 in 640..671
    div_run <= win_n && nib_run_n;
  end

  wire second = slot_no[0];                                     // slot 1: the second division (the bend)

  // rows 0..159 are sky. this is the line counter, so it's true on the
  // lines that prepare rows 1..160: the sky rows and the row at the horizon
  wire above  = (pix_y < HORIZON);

  // ------------------------------------------------------ this row's dy: rw
  // dy = row - HORIZON, where the row is the line on screen until its last
  // visible pixel is gone (hc 640), then the line after it, which is the one
  // the divider is about to work on. that "+ 1" is the adder's carry input, so
  // rw needs no strobe and no enable; it's loaded every clock, and what's
  // loaded only changes at hc 640. (it's still a register, because the line
  // counter's bits are too heavily loaded to sit in front of the renderer's
  // subtraction; rw is their copy for the two blocks that do maths on the row)
  //
  // above the horizon dy is negative and gets doubled: rw = 510 - 2*alt, with
  // alt the row's height above the horizon (see "mountains" in the header).
  // the sign of dy says which, so the choice needs no comparator. (HORIZON is
  // subtracted by adding its negative, a constant, because an adder only has
  // one carry input and a subtraction would have used it up)
  wire [9:0] dy = pix_y + (10'd0 - HORIZON) + {9'd0, !h_active};   // of this row, or the next one in blanking

  always @(posedge clk)                                         // a function of hc and vc, no reset needed
    rw <= dy[9] ? {dy[7:0], 1'b0} : dy[8:0];                    // sky; twice dy. road: dy, at most 365

  // ------------------------------------------------ player offset accumulator
  // stepped at hc 640, the start of blanking, so by hc 672 the centre adder
  // reads it straight from the register. from line 160 on, the step subtracts
  // player_x, so on the line that prepares road row y the accumulator holds
  // 319*256 - player_x * (y - 160). that's the multiply, done as repeated
  // subtraction, one row at a time
  //
  // the register has no enable. it subtracts every clock, and what it
  // subtracts is player_x at the step and zero otherwise: nine and gates on
  // the operand instead of eighteen hold muxes on the result
  //
  // above the horizon it's loaded instead, every clock, with the start value
  // 319 << 8 (so rc comes out as centre - 1), except the three lowest bits of
  // the 319 are bits of the line number. that's the mountains' centre,
  // 312..319, different on every row: three wires where there were three
  // constants. line 159 is ...1_1111, so all three are set and the first road
  // row starts from exactly 319
  reg  [17:0] acc;
  wire [8:0]  px_step  = player_x & {9{step}};                  // player_x at hc 640, otherwise 0
  wire [17:0] acc_sky  = {7'b0100111, pix_y[2], pix_y[4], pix_y[0], 8'd0};   // (312 + 0..7) << 8
  wire [17:0] acc_next = above ? acc_sky
                               : acc - {{9{px_step[8]}}, px_step};

  always @(posedge clk) begin                                   // datapath only, no reset needed
    acc <= acc_next;
  end

  // --------------------------------------------------------------- divider
  // the divider is loaded at the start of every slot; 16 (for 16384), then
  // |curve| (for |curve|*1024), then 0. the third load parks it, since zero
  // shifted is still zero, so the remainder (which has no enable) sits still
  // for the rest of the line instead of dividing on, and its nine ffs and
  // subtractor stop toggling
  wire [4:0] div_init = {slot_no == 2'd0, curve_mag & {4{second}}};
  wire       qbit;                                              // one quotient bit per clock, msb first

  depthdivider u_div (
      .clk (clk),
      .load(slot),
      .init(div_init),
      .d   (rw),
      .qbit(qbit)
  );

  // ----------------------------------------- road centre and pixel counter
  // centre = base + bend when the road bends one way, base - bend the other.
  // subtracting is adding the inverse plus one, so when curve_neg is set the
  // bend's quotient bits are inverted on their way into the shift register
  // (one xor instead of a row of them), and the "plus one" is the adder's
  // carry input. the two bits above the quotient are its sign extension
  //
  // above the horizon the quotient bits are dropped. what's shifted in is
  // then all zeros, or all ones for a negative curve (minus zero, which the
  // carry input turns back into zero), so the centre is the accumulator alone
  // and the mountains don't lean with the road
  wire        qbit_in = (qbit & !above) ^ (curve_neg & second); // only the bend is signed, z isn't

  // one adder, rc + a + carry, and what it adds is the whole schedule:
  //
  //   a slot starts         a = the base, under the bend's sign   carry = curve_neg   rc <= base + rc
  //   a pixel is coming up  a = -1                                carry = 0           rc <= rc - 1
  //   otherwise             a = -1                                carry = 1           rc <= rc
  //
  // the first line is the centre at hc 672, when rc is the bend. it also runs
  // at hc 640 and 656, where the sum means nothing and does no harm; at 640 rc
  // is spent, and at 656 the band below reads z on the same edge that
  // overwrites it, and ten quotient bits follow both times. so the operand is
  // switched by slot, a ff, and not by a decode of the pixel counter sitting
  // in front of a twelve bit carry chain
  //
  // "a pixel is coming up" is hc 799 and hc 0..639: the renderer registers
  // what it makes of rc, so rc runs one pixel ahead of the screen. it's
  // centre - 1 through the back porch, and has stepped down x + 1 times when
  // pixel x is on screen. (the step at hc 639 is one too many but lands on
  // nothing, since the next thing rc holds is a quotient.) both halves of that
  // test come ready made, one from a ff and one from three counter bits, and
  // they meet the adder at its carry input: one load
  //
  // while the divider runs, the low ten bits take the quotient instead and the
  // top two are cleared, so at hc 672 the adder finds a ten bit bend with
  // nothing above it, and the base brings the sign extension
  
  wire        count  = line_end || h_active;                    // the pixel coming up is on screen
  wire [11:0] rc_a   = slot ? {{2{curve_neg}}, acc[17:8]}       // 319 - player_x*dy/256, under the bend's sign
                            : 12'hFFF;                          // -1
  wire        rc_cin = slot ? curve_neg                         // + 1 to finish the negation
                            : !count;                           // + 1 to cancel the -1, hold
  wire [11:0] rc_sum = rc_a + rc + {11'd0, rc_cin};

  always @(posedge clk) begin                                   // datapath only, no reset needed
    rc[11:10] <= div_run ? 2'b00 : rc_sum[11:10];               // dividing, nothing above the quotient
    rc[9:0]   <= div_run ? {rc[8:0], qbit_in}                   // dividing, next quotient bit in
                         : rc_sum[9:0];                         // hc 672, the bend becomes the centre, then it counts
  end

  // ------------------------------------------------------------ road bands
  // bit 3 of (z + odo[7:3]): only the low four bits of each matter, and z is
  // rc[9:1] once the first division is done, at the start of slot 1. (on
  // sky rows the result means nothing, and the renderer ignores it)
  wire [3:0] band_ph = rc[4:1] + odo_phase;

  always @(posedge clk) begin                                   // datapath only, no reset needed
    if (slot && second) band_l <= band_ph[3];                   // hc 656
  end

  // only bit 3 of the band phase is used.
  wire _unused_ok = &{band_ph[2:0], 1'b0};

endmodule
