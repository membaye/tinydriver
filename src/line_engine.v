/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * line_engine -- the line-rate engine.  During horizontal blanking it works
 * out everything the NEXT scanline needs and latches it at hc = 672.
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
 * there is no multiplier anywhere in the line path:
 *
 *   hc 640      load 16          hc 641..650  run   -> q = 16384/dy, z = q[9:1]
 *   hc 656      load |curve|     hc 657..666  run   -> q = |curve|*1024/dy
 *   hc 640      step acc (the player offset accumulator, below)
 *   hc 672      latch rc, rw, band_l, road_l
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
 * Road, kerbs and grass.  Every road row latches its own centre and
 * half-width, so the renderer can colour road, kerb and grass with one
 * subtraction and two comparisons per pixel.  The kerbs and the grass alternate in bands:
 * band = bit 3 of (z + odometer phase) mod 32, so each band is 8 depth
 * units long, and as the odometer grows the bands slide toward the viewer --
 * that is the entire forward-motion animation.
 *
 * Registers without reset: acc (re-initialised every frame at row 159,
 * before any road row), z_lo (loaded every line at hc 656), rc, rw and
 * band_l (read only while road_l is set, and road_l is reset).
 */

`default_nettype none

module line_engine (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [9:0]  pix_x,
    input  wire [9:0]  pix_x_next,  // hc at the next clock, for the registered divider strobes
    input  wire [9:0]  pix_y,
    input  wire [8:0]  player_x,    // two's complement
    input  wire        curve_neg,
    input  wire [3:0]  curve_mag,
    input  wire [4:0]  odo_phase,   // odo[7:3]
    output reg  [11:0] rc,          // this row's road centre - 1, two's complement
    output reg  [8:0]  rw,          // road half-width (outer edge of the kerb)
    output reg         band_l,      // kerb red / grass light on this row
    output reg         road_l       // this row is road (rows 184..479)
);

  localparam [9:0]  HORIZON  = 10'd160;
  localparam [9:0]  DY_MIN   = 10'd24;       // nearer the horizon than this aliases badly
  localparam [17:0] ACC_INIT = 18'd81664;    // 319 << 8: rc comes out as centre - 1

  // ----------------------------------------------- the line being prepared
  wire [9:0] next_dy   = pix_y - (HORIZON - 10'd1);                    // (pix_y + 1) - HORIZON
  wire       next_road = (pix_y >= (HORIZON + DY_MIN - 10'd1)) && (pix_y < 10'd479);

  // ----------------------------------------------------- divider schedule
  // The two strobes each drive all 19 divider flip-flops.  They are decoded
  // from hc_next and registered, so at hc = X they hold the decode of X --
  // the same schedule -- but their fan-out trees start at a flip-flop
  // instead of at the heavily loaded pixel-counter bits.
  wire win_n     = (pix_x_next[9:5] == 5'b10100);                                 // 640..671
  wire nib_run_n = (pix_x_next[3:0] != 4'd0) && (pix_x_next[3:0] <= 4'd10);       // low nibble 1..10
  reg  div_load;                                                                  // 640 and 656
  reg  div_run;                                                                   // 641..650, 657..666

  always @(posedge clk) begin
    if (!rst_n) begin
      div_load <= 1'b0;
      div_run  <= 1'b0;
    end else begin
      div_load <= win_n && (pix_x_next[3:0] == 4'd0);
      div_run  <= win_n && nib_run_n;
    end
  end

  wire [4:0] div_init = pix_x[4] ? {1'b0, curve_mag} : 5'd16;
  wire [9:0] q;

  depth_divider u_div (
      .clk (clk),
      .load(div_load),
      .run (div_run),
      .init(div_init),
      .d   (next_dy[8:0]),
      .q   (q)
  );

  // z[4:0] from the first division, captured as the second one is loaded
  reg [4:0] z_lo;
  always @(posedge clk) begin
    if (div_load && pix_x[4]) z_lo <= q[5:1];
  end

  // ------------------------------------------------ player offset accumulator
  // Stepped at hc 640, at the start of blanking, so that by the latch at 672
  // the centre adder reads it straight from the register.  It still steps
  // exactly once per line, so the values are the same as stepping at 672.
  reg  [17:0] acc;
  wire [17:0] acc_next = (pix_y == (HORIZON - 10'd1)) ? ACC_INIT
                                                      : acc - {{9{player_x[8]}}, player_x};
  wire        acc_step = div_load && !pix_x[4];                         // hc 640
  wire [9:0]  term     = acc[17:8];                                     // 319 - player_x*dy/256

  always @(posedge clk) begin
    if (acc_step) acc <= acc_next;
  end

  // ------------------------------------------------------------ road centre
  wire [11:0] coff_x      = {2'b00, q} ^ {12{curve_neg}};
  wire [11:0] center_next = {2'b00, term} + coff_x + {11'd0, curve_neg};   // term +- bend

  // ------------------------------------------------------------ road bands
  wire [4:0] band_ph = z_lo + odo_phase;                                 // (z + odo[7:3]) mod 32

  // The latch strobe is decoded a clock early and registered: it fans out to
  // 22 flip-flop enables, and starting that tree from a flip-flop instead of
  // a 10-bit compare keeps it off the critical path.  latch is high at hc 672.
  reg latch;

  always @(posedge clk) begin
    if (!rst_n) begin
      latch  <= 1'b0;
      road_l <= 1'b0;
    end else begin
      latch <= (pix_x == 10'd671);
      if (latch) road_l <= next_road;
    end
  end

  always @(posedge clk) begin
    if (latch) begin
      rc     <= center_next;
      rw     <= next_dy[8:0];
      band_l <= band_ph[3];
    end
  end

  // Only bit 3 of the band phase is used; hc_next bit 4 is not part of either
  // divider strobe (both divisions share the same low-nibble schedule).
  wire _unused_ok = &{next_dy[9], band_ph[4], band_ph[2:0], pix_x_next[4], 1'b0};

endmodule
