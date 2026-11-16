/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * line_engine -- the line-rate engine.  During horizontal blanking it works
 * out everything the NEXT scanline needs.
 *
 * Perspective is per row, not per pixel: every pixel on a row is the same
 * distance away, so depth is a function of the row alone.  With dy = row -
 * horizon:
 *
 *   z        = 8192 / dy                 depth, used to space the kerb and grass bands
 *   width    = dy                        road half-width -- the row counter
 *                                        itself; the road is scaled so that
 *                                        the projection costs nothing
 *   centre   = 320 + bend - offset
 *     bend   = |curve| * 1024 / dy       far rows swing more than near rows
 *     offset = player_x * dy / 256       the road slides past a fixed car
 *
 * One serial divider does both divisions back to back (same divisor), so
 * there is no multiplier anywhere in the line path.  The work is laid out
 * in three 16-clock slots at the start of blanking:
 *
 *   hc 640      rw <= dy of the next row (twice dy above the horizon; written
 *               again, unchanged, at 656 and 672); step acc
 *               (the player offset, below)
 *               load 16          hc 641..650  shift -> rc[9:0] = 16384/dy, z = rc[9:1]
 *   hc 656      band_l <= bit 3 of (z + odometer phase)
 *               load |curve|     hc 657..666  shift -> rc[9:0] = |curve|*1024/dy
 *   hc 672      rc <= road centre
 *
 * The offset is linear in dy, and dy grows by exactly one per row, so an
 * accumulator that subtracts player_x once per line replaces the multiply:
 * acc = 319*256 - player_x*dy, and centre's base term is just acc[17:8].
 *
 * rc holds centre - 1, not centre: the renderer tests the pixel one ahead
 * of pix_x, and the -1 lets it do that without an incrementer.  It costs
 * nothing here, because it is folded into the accumulator's start value
 * (319*256 instead of 320*256; floor((a - 256) / 256) = floor(a / 256) - 1).
 *
 * rc is three registers in one.  The renderer only reads it on visible
 * pixels, so during blanking its low ten bits are free to be the divider's
 * quotient shift register: first for z, then for the bend, and at hc 672
 * the centre is built from the bend that is sitting in it and written back
 * over it.  A separate quotient register would be ten more flip-flops.
 *
 * rw is the divisor as well as the half-width.  It moves on to the next row
 * at hc 640, when the last visible pixel has gone, so the same nine
 * flip-flops serve the divider during blanking and the renderer after it.
 *
 * Road, kerbs and grass.  Every road row has its own centre and half-width,
 * so the renderer can colour road, kerb and grass with one subtraction and
 * two comparisons per pixel.  The kerbs and the grass alternate in bands:
 * band = bit 3 of (z + odometer phase), so each band is 8 depth units long,
 * and as the odometer grows the bands slide toward the viewer -- that is
 * the entire forward-motion animation.
 *
 * Mountains.  Above the horizon the engine has nothing to do, so the same
 * registers describe the mountain range instead.  A mountain is a road
 * turned upside down: a centre and a half-width per row, the half-width
 * shrinking toward the peak.  On the lines that prepare a sky row
 *
 *   rw <= 2 * dy          dy is negative there, so rw is 510 - 2*alt with
 *                         alt = 159 - row: it falls two per row going up,
 *                         which is a slope of 2:1
 *   rc <= 312 + jitter    both quotients are forced to zero, leaving the
 *                         accumulator's start value, three of whose bits
 *                         are row-number bits: the ridge moves 0..7 pixels
 *                         from row to row, which roughens the slopes
 *
 * The renderer folds x - rc every 256 pixels on those rows, so one centre
 * is a whole range of peaks.  This costs a 2:1 multiplexer on rw and one
 * gate; the jitter bits replace constant bits and are chosen so that the
 * line before the first road row (159) loads the road's own start value.
 *
 * No register here has a reset.  The three strobes are decodes of the pixel
 * counter, which is reset.  rw, acc, rc, band_l and the divider's remainder
 * are loaded on every line before the next visible pixel; acc restarts on
 * every row above the horizon, long before the first road row reads it.
 */

`default_nettype none

module line_engine (
    input  wire        clk,
    input  wire [1:0]  slot_no,     // hc[5:4]: 0, 1, 2 in the three slots of the schedule
    input  wire [9:0]  pix_x_next,  // hc at the next clock, for the registered strobes
    input  wire [9:0]  pix_y,
    input  wire [8:0]  player_x,    // two's complement
    input  wire        curve_neg,
    input  wire [3:0]  curve_mag,
    input  wire [3:0]  odo_phase,   // odo[6:3]
    output reg  [11:0] rc,          // this row's road centre - 1, two's complement
    output reg  [8:0]  rw,          // this row's dy: road half-width (outer edge of the kerb); 2*dy in the sky
    output reg         band_l       // kerb red / grass light on this row
);

  localparam [9:0]  HORIZON  = 10'd160;

  // ----------------------------------------------------------- schedule
  // Three strobes run everything.  They are decoded from hc_next and
  // registered, so at hc = X they hold the decode of X -- the same schedule
  // -- but their fan-out trees start at a flip-flop instead of at the heavily
  // loaded pixel-counter bits.
  //
  //   slot     the first clock of each slot: hc 640, 656 and 672
  //   step     the first of those alone: hc 640, once per line
  //   div_run  the ten clocks after each of the first two: 641..650, 657..666
  //
  // step has a flip-flop of its own because an 18-bit subtraction starts at
  // it (the accumulator, below); decoded from slot and the counter it would
  // arrive behind the counter's fan-out buffers.  For the same reason it
  // drives the accumulator and nothing else: with rw's nine enables on it as
  // well, two fan-out buffers stood in front of the subtraction and the path
  // had 0.8 ns to spare.  Elsewhere the slot number comes straight from the
  // counter (slot_no = hc[5:4]), because nothing deep comes after it.
  wire win_n     = (pix_x_next[9:5] == 5'b10100);                                 // 640..671: slots 0 and 1
  wire win2_n    = (pix_x_next[9:4] == 6'b101010);                                // 672..687: slot 2
  wire nib_run_n = (pix_x_next[3:0] != 4'd0) && (pix_x_next[3:0] <= 4'd10);       // low nibble 1..10
  wire nib0_n    = (pix_x_next[3:0] == 4'd0);                                     // low nibble 0: a slot starts
  reg  slot;
  reg  step;
  reg  div_run;

  always @(posedge clk) begin                                   // decodes of hc: no reset needed
    slot    <= (win_n || win2_n) && nib0_n;
    step    <= win_n && !pix_x_next[4] && nib0_n;               // 640 is the only multiple of 32 in 640..671
    div_run <= win_n && nib_run_n;
  end

  wire second = slot_no[0];                                     // slot 1: the second division (the bend)
  wire latch  = slot && slot_no[1];                             // hc 672: once per line

  // Rows 0..159 are sky.  This is the line counter, so it is true on the
  // lines that prepare rows 1..160: the sky rows and the row at the horizon.
  wire above  = (pix_y < HORIZON);

  // ------------------------------------------------- the row being prepared
  // dy of the next row: (pix_y + 1) - HORIZON, in nine bits.  Below the
  // horizon that is the road's half-width.  Above it dy is negative and is
  // doubled: rw = 510 - 2*alt, alt being the row's height above the horizon
  // (see "Mountains" in the header).  On line 159 dy is 0 either way.
  //
  // It has to be loaded at hc 640, after the last visible pixel and before
  // the first division.  It is loaded in all three slots: the line counter
  // does not move during blanking, so the second and third loads write the
  // value that is already there, and the enable needs no decode of its own.
  wire [8:0] dy = pix_y[8:0] - 9'd159;

  always @(posedge clk) begin                                   // datapath only: no reset needed
    if (slot) rw <= above ? {dy[7:0], 1'b0} : dy;
  end

  // ------------------------------------------------ player offset accumulator
  // Stepped at hc 640, at the start of blanking, so that by hc 672 the
  // centre adder reads it straight from the register.  From line 160 on the
  // step subtracts player_x, so on the line that prepares road row y the
  // accumulator holds 319*256 - player_x * (y - 160).
  //
  // The register has no enable.  It subtracts on every clock, and what it
  // subtracts is player_x at the step and zero otherwise: nine AND gates on
  // the operand instead of eighteen hold multiplexers on the result.
  //
  // Above the horizon it is loaded instead, on every clock, with the start
  // value 319 << 8 (rc comes out as centre - 1) -- except that the three
  // lowest bits of the 319 are bits of the line number.  That is the
  // mountains' centre, 312..319, different on every row; three wires where
  // there were three constants.  Line 159 is ...1_1111, so all three are set
  // and the first road row starts from 319 exactly.
  reg  [17:0] acc;
  wire [8:0]  px_step  = player_x & {9{step}};                  // player_x at hc 640, otherwise 0
  wire [17:0] acc_sky  = {7'b0100111, pix_y[2], pix_y[4], pix_y[0], 8'd0};   // (312 + 0..7) << 8
  wire [17:0] acc_next = above ? acc_sky
                               : acc - {{9{px_step[8]}}, px_step};

  always @(posedge clk) begin                                   // datapath only: no reset needed
    acc <= acc_next;
  end

  // --------------------------------------------------------------- divider
  // The divider is loaded at the start of every slot: 16 (for 16384), then
  // |curve| (for |curve|*1024), then 0.  The third load parks it.  Zero
  // shifted is still zero, so the remainder -- which has no enable -- sits
  // still for the rest of the line instead of dividing on, and its nine
  // flip-flops and subtractor stop toggling.
  wire [4:0] div_init = {slot_no == 2'd0, curve_mag & {4{second}}};
  wire       qbit;                                              // one quotient bit per clock, MSB first

  depth_divider u_div (
      .clk (clk),
      .load(slot),
      .init(div_init),
      .d   (rw),
      .qbit(qbit)
  );

  // ------------------------------------------------------------ road centre
  // centre = base + bend when the road bends one way, base - bend the other.
  // Subtracting is adding the inverse plus one, so when curve_neg is set the
  // bend's quotient bits are inverted on their way into the shift register
  // -- one XOR instead of a row of them -- and the "plus one" is the adder's
  // carry input.  The two bits above the quotient are its sign extension.
  //
  // Above the horizon the quotient bits are dropped.  What is shifted in is
  // then all zeros or, for a negative curve, all ones -- minus zero, which
  // the carry input turns back into zero -- so the centre is the
  // accumulator alone and the mountains do not lean with the road.
  wire        qbit_in = (qbit & !above) ^ (curve_neg & second); // only the bend is signed; z is not
  wire [11:0] centre  = {2'b00, acc[17:8]}                      // 319 - player_x*dy/256
                      + {{2{curve_neg}}, rc[9:0]}               // + bend, or + ~bend
                      + {11'd0, curve_neg};                     // + 1 to finish the negation

  always @(posedge clk) begin                                   // datapath only: no reset needed
    if (latch)        rc      <= centre;                        // hc 672: the bend becomes the centre
    else if (div_run) rc[9:0] <= {rc[8:0], qbit_in};            // dividing: next quotient bit in
  end

  // ------------------------------------------------------------ road bands
  // Bit 3 of (z + odo[7:3]): only the low four bits of each matter, and z is
  // rc[9:1] once the first division is done, at the start of slot 1.  (On
  // sky rows the result means nothing, and the renderer ignores it.)
  wire [3:0] band_ph = rc[4:1] + odo_phase;

  always @(posedge clk) begin                                   // datapath only: no reset needed
    if (slot && second) band_l <= band_ph[3];                   // hc 656
  end

  // Only bit 3 of the band phase is used.
  wire _unused_ok = &{band_ph[2:0], 1'b0};

endmodule
