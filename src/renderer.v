/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * renderer -- the pixel-rate path.  Evaluated on every clock of the visible
 * region, so it contains comparisons only: no multiply, no divide, no
 * counters.  For each pixel it asks, in priority order,
 *
 *   score digit?  time bar?  car?  pylon?  goose or star?  -- first match wins,
 *
 * and registers six colour bits.  The output register lags pix_x/pix_y by
 * one clock, exactly like hsync/vsync in vga_timing.
 *
 * Pylon test.  The two posts on a row sit at centre +- w, so instead of
 * measuring the distance to each one, one comparison tests both:
 *
 *   | |x - centre| - w |  <=  w >> 5
 *
 * Layout (all windows are aligned so the decode is free -- no subtractors):
 *
 *   time bar   y 16..23,  x 64 .. 64 + 8*secs      8 px per second, white, red under 10 s
 *   score      y 32..51,  x 64..111                3 digits, 16 px pitch
 *   car        y 448..475, x 280..359              in a 128 x 32 window at (256, 448)
 *   stars      y < 160, one candidate pixel per 8x8 cell, lit by a 6-bit hash
 *   goose      x 256..511, y 32..127, constellation from goose_sprite.v
 */

`default_nettype none

module renderer #(
    parameter ENABLE_SCORE = 1,
    parameter ENABLE_STARS = 1,
    parameter ENABLE_GOOSE = 1
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [9:0]  pix_x,
    input  wire [9:0]  pix_y,
    input  wire        active,
    input  wire [11:0] pl_c,
    input  wire [8:0]  pl_w,
    input  wire        post_l,
    input  wire [1:0]  lvl,
    input  wire        game_over,
    input  wire        crashing,
    input  wire        braking,     // brake button, synchronised in controls
    input  wire        fc2,
    input  wire [5:0]  secs,
    input  wire [11:0] score,
    output reg  [5:0]  rgb        // {R1,R0,G1,G0,B1,B0}
);

  localparam [5:0] C_BLACK   = 6'b000000;
  localparam [5:0] C_WHITE   = 6'b111111;
  localparam [5:0] C_YELLOW  = 6'b111100;
  localparam [5:0] C_ORANGE  = 6'b111000;
  localparam [5:0] C_RED     = 6'b110000;
  localparam [5:0] C_DARKRED = 6'b100000;

  // ----------------------------------------------------------------- pylons
  // Absolute values by inversion only: ~v is -v - 1, so each |.| comes out
  // one short when its input was negative.  Both shortfalls are added back
  // in the final 4-bit compare (t), so the test is exact without the two
  // 11-bit "+1" incrementers a true negation needs.
  wire [11:0] e   = {2'b00, pix_x} - pl_c;                      // x - centre, two's complement
  wire        se  = e[11];
  wire [10:0] ae1 = e[10:0] ^ {11{se}};                         // |x - centre| - se
  wire [11:0] f1  = {1'b0, ae1} - {3'b000, pl_w};               // |x - centre| - w - se
  wire        sf  = f1[11];
  wire [10:0] af1 = f1[10:0] ^ {11{sf}};                        // |f1| - sf
  wire        t   = sf ^ se;                                    // the two shortfalls, combined
  wire [4:0]  lhs = {1'b0, af1[3:0]} + {4'd0, t};
  wire        pylon = post_l && (af1[10:4] == 7'd0) && (lhs <= {1'b0, pl_w[8:5]});   // | |x-c| - w | <= w>>5

  // -------------------------------------------------------------------- car
  wire       in_car = (pix_x[9:7] == 3'b010) && (pix_y[9:5] == 5'b01110);   // x 256..383, y 448..479
  wire [4:0] scol   = pix_x[6:2];                                // 0..31, 4 px per column
  wire [2:0] srow   = pix_y[4:2];                                // 0..7,  4 px per row
  wire [3:0] hcol   = scol[4] ? ~scol[3:0] : scol[3:0];          // mirror about the centre line
  wire       car_px;

  car_sprite u_car (
      .row(srow),
      .col(hcol),
      .pix(car_px)
  );

  wire car  = in_car && car_px;
  wire tail = (srow == 3'd3) && (hcol[3:1] == 3'b100);           // columns 8, 9 of row 3

  // ----------------------------------------------------------------- HUD
  wire       bar_row = (pix_y[9:3] == 7'd2);                     // y 16..23, 8 px clear of the score
  wire [6:0] bar_col = pix_x[9:3];
  wire [6:0] bar_end = {1'b0, secs} + 7'd8;
  wire       tbar    = !game_over && bar_row && (bar_col >= 7'd8) && (bar_col < bar_end);

  wire in_score = (pix_x[9:6] == 4'b0001) && !(pix_x[5] & pix_x[4])             // x 64..111
               && (pix_y[9:5] == 5'b00001) && !(pix_y[4] & (pix_y[3] | pix_y[2])); // y 32..51
  wire [1:0] dcol = pix_x[3:2];
  wire       dig_px;

  score_digits u_dig (
      .score(score),
      .didx (pix_x[5:4]),
      .dcol (dcol),
      .drow (pix_y[4:2]),
      .pix  (dig_px)
  );

  wire digit = (ENABLE_SCORE != 0) && in_score && (dcol != 2'd3) && dig_px;

  // ---------------------------------------------------------------- stars
  // One candidate pixel per 8x8 cell of sky; lit when a hash of its cell
  // coordinates hits one value, so about one cell in 64 holds a star.
  wire [5:0] star_h = pix_x[8:3] ^ {pix_y[4], pix_y[7], pix_y[3], pix_y[6], pix_y[8], pix_y[5]}
                                 ^ {5'd0, pix_x[9]};
  wire star = (ENABLE_STARS != 0) && (pix_y < 10'd160)
           && (pix_x[2:0] == 3'd5) && (pix_y[2:0] == 3'd3) && (star_h == 6'd37);

  // ---------------------------------------------------------------- goose
  // A goose constellation; random stars are hidden inside its cells.
  wire g_cell, g_dot;

  goose_sprite u_goose (
      .pix_x(pix_x),
      .pix_y(pix_y),
      .hash   (star_h),
      .in_cell(g_cell),
      .dot    (g_dot)
  );

  wire goose_on = (ENABLE_GOOSE != 0) && g_cell;
  wire sky_dot  = goose_on ? g_dot : star;

  // --------------------------------------------------------------- output
  wire flash = crashing & fc2;                                   // pylons flash red in a crash

  always @(posedge clk) begin
    if (!rst_n)       rgb <= C_BLACK;
    else if (!active) rgb <= C_BLACK;
    else if (digit)   rgb <= game_over ? (fc2 ? C_YELLOW : C_ORANGE) : C_WHITE;
    else if (tbar)    rgb <= (secs < 6'd10) ? C_RED : C_WHITE;
    else if (car)     rgb <= tail ? (braking ? C_RED : C_DARKRED) : C_WHITE;
    else if (pylon)   rgb <= flash ? C_RED : {lvl, lvl, lvl};
    else if (sky_dot) rgb <= C_WHITE;
    else              rgb <= C_BLACK;
  end

endmodule
