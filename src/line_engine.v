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
 *   z        = 8192 / dy                 depth, used to space the pylons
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
 *   hc 672      latch pl_c, pl_w, post_l, acc
 *
 * The offset is linear in dy, and dy grows by exactly one per row, so an
 * accumulator that subtracts player_x once per line replaces the multiply:
 * acc = 320*256 - player_x*dy, and centre's base term is just acc[17:8].
 *
 * Pylons.  A post exists on rows where (z + odometer phase) mod 32 < 8.  As
 * the odometer grows the pattern slides toward the viewer -- that is the
 * entire forward-motion animation.  A post spans several rows; its centre
 * and width are captured on its first (farthest) row so it stands vertical
 * instead of leaning with the road.
 *
 * Registers without reset: acc (re-initialised every frame at row 159,
 * before any road row), z_lo (loaded every line at hc 656), pl_c and pl_w
 * (read only while post_l is set, and post_l is reset).
 */

`default_nettype none

module line_engine (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [9:0]  pix_x,
    input  wire [9:0]  pix_y,
    input  wire [8:0]  player_x,    // two's complement
    input  wire        curve_neg,
    input  wire [3:0]  curve_mag,
    input  wire [4:0]  odo_phase,   // odo[7:3]
    output reg  [11:0] pl_c,        // road centre on the pylon's first row, two's complement
    output reg  [8:0]  pl_w,        // road half-width on that row
    output reg         post_l,      // the current line carries a pylon
    output wire [1:0]  lvl          // pylon brightness 1..3 from distance
);

  localparam [9:0]  HORIZON  = 10'd160;
  localparam [9:0]  DY_MIN   = 10'd24;       // nearer the horizon than this aliases badly
  localparam [17:0] ACC_INIT = 18'd81920;    // 320 << 8

  // ----------------------------------------------- the line being prepared
  wire [9:0] next_dy   = pix_y - (HORIZON - 10'd1);                    // (pix_y + 1) - HORIZON
  wire       next_road = (pix_y >= (HORIZON + DY_MIN - 10'd1)) && (pix_y < 10'd479);

  // ----------------------------------------------------- divider schedule
  wire       win      = (pix_x[9:5] == 5'b10100);                       // 640..671
  wire       nib_run  = (pix_x[3:0] != 4'd0) && (pix_x[3:0] <= 4'd10);  // low nibble 1..10
  wire       div_load = win && (pix_x[3:0] == 4'd0);                    // 640 and 656
  wire       div_run  = win && nib_run;                                 // 641..650, 657..666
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
  reg  [17:0] acc;
  wire [17:0] acc_next = (pix_y == (HORIZON - 10'd1)) ? ACC_INIT
                                                      : acc - {{9{player_x[8]}}, player_x};
  wire [9:0]  term     = acc_next[17:8];                                // 320 - player_x*dy/256

  // ------------------------------------------------------------ road centre
  wire [11:0] coff_x      = {2'b00, q} ^ {12{curve_neg}};
  wire [11:0] center_next = {2'b00, term} + coff_x + {11'd0, curve_neg};   // term +- bend

  // ----------------------------------------------------------------- pylons
  wire [4:0] post_ph   = z_lo + odo_phase;
  wire       post_next = next_road && (post_ph[4:3] == 2'b00);

  wire latch = (pix_x == 10'd672);

  always @(posedge clk) begin
    if (!rst_n)     post_l <= 1'b0;
    else if (latch) post_l <= post_next;
  end

  always @(posedge clk) begin
    if (latch) begin
      acc <= acc_next;
      if (post_next && !post_l) begin        // first row of a new pylon
        pl_c <= center_next;
        pl_w <= next_dy[8:0];
      end
    end
  end

  // Headlight falloff: z < 96 (dy >= 86) bright, z < 200 (dy >= 41) mid, else dim.
  assign lvl = (pl_w >= 9'd86) ? 2'd3 : (pl_w >= 9'd41) ? 2'd2 : 2'd1;

  wire _unused_ok = &{next_dy[9], post_ph[2:0], 1'b0};   // only the top two phase bits select a post

endmodule
