/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * renderer -- the pixel-rate path.  Evaluated on every clock of the visible
 * region, so it contains comparisons and lookups only.  For each pixel it
 * asks, in priority order,
 *
 *   score digit?  time bar?  car?  sky / far field / road
 *
 * and registers six colour bits.  The output register lags pix_x/pix_y by
 * one clock, exactly like hsync/vsync in vga_timing.
 *
 * Road.  Each road row has a centre and a half-width rw from the line engine.
 * With d the distance from the centre, d < rw - rw/8 is road, d < rw is
 * kerb, anything further out is grass.  Kerbs and
 * grass alternate in depth bands (band_l), which is the motion cue.
 *
 * Registers without reset: wrap, d and d_far, rewritten on every clock.
 *
 * Time of day follows the time extensions, a tribute to Night Driver: you
 * drive until it is night.  Each extension (every 200 points) moves it on:
 *
 *   score 0..199 day   200..399 golden hour   400..599 dusk   600+ night
 *
 * The attract screen is night.  Each phase has its own sky, far-field and
 * grass colours; stars come out at night only.
 *
 * Layout (all windows are aligned so the decode is free):
 *
 *   time bar   y 16..23,  x 64 .. 64 + 8*secs      8 px per second, white, red under 10 s
 *   score      y 32..51,  x 64..111                3 digits, 16 px pitch
 *   sky        y 0..159 in three bands (y 0..63, 64..127, 128..159)
 *   sun / moon y 32..63,  x 448..479                32 px, corners cut
 *   far field  y 160..183, where the road is too far away to draw cleanly
 *   road       y 184..479
 *   car        y 384..447, x 224..415              24 x 8 cells of 8 px, in a 256 x 64 window at (192, 384)
 */

`default_nettype none

module renderer #(
    parameter ENABLE_SCORE = 1,
    parameter ENABLE_STARS = 1
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [9:0]  pix_x,
    input  wire        wrap_next,   // hc will be 768..799 at the next clock
    input  wire [9:0]  pix_y,
    input  wire        active,
    input  wire [11:0] rc,          // road centre - 1
    input  wire [8:0]  rw,          // road half-width: this row's dy
    input  wire        band_l,
    input  wire        game_over,
    input  wire        crashing,
    input  wire        braking,     // brake button, synchronised in controls
    input  wire        fc2,
    input  wire [5:0]  secs,
    input  wire [11:0] score,
    output reg  [5:0]  rgb          // {R1,R0,G1,G0,B1,B0}
);

  localparam [5:0] C_BLACK   = 6'b000000;
  localparam [5:0] C_WHITE   = 6'b111111;
  localparam [5:0] C_YELLOW  = 6'b111100;
  localparam [5:0] C_ORANGE  = 6'b111000;
  localparam [5:0] C_RED     = 6'b110000;
  localparam [5:0] C_DARKRED = 6'b100000;
  localparam [5:0] C_ROAD    = 6'b010101;
  localparam [5:0] C_GREY    = 6'b101010;

  // --------------------------------------------------- early stage (next pixel)
  // Work that is too deep for one clock is done one clock early, for the
  // pixel coming up, and registered.  rc is centre - 1, so pix_x - rc is
  // already (x + 1) - centre.  rc is written at hc 672, so the early stage
  // for pixel 0 (at hc 799) always sees the current line's centre.
  //
  // At hc 799 the pixel coming up is pixel 0, so the operand must be -1.
  // 799 is 11_0001_1111: OR-ing ones into its three zero bits, and into the
  // two bits above the counter, makes it -1.  That takes no decoder.  Bits 9
  // and 8 are both set only at hc 768..799, all of it blanking, and 799 is
  // the only one of those clocks whose result reaches a visible pixel -- so
  // "bits 9 and 8" serves as "hc is 799".  It is taken from hc_next and
  // registered, so the subtraction below starts at a flip-flop with five
  // loads rather than behind the fan-out buffers of two counter bits.
  reg wrap;                                                     // hc 768..799; only 799 matters
  always @(posedge clk) wrap <= wrap_next;                      // a decode of hc: no reset needed
  wire [11:0] x_ahead = {wrap, wrap, pix_x[9:8],                // pix_x as it is, or at 799 ...
                         pix_x[7:5] | {3{wrap}}, pix_x[4:0]};   // ... -1: pixel 0 of the next line
  wire [11:0] e_n     = x_ahead - rc;                           // next x - centre

  // The distance is |x - centre| by inversion: x - centre on the right,
  // centre - x - 1 on the left.  The road is therefore symmetric about
  // centre - 1/2.  The half-width never exceeds 319, so a distance of 512 or
  // more is off the road however far it is: bits 10 and 9 share a flip-flop.
  wire [10:0] d_n = e_n[10:0] ^ {11{e_n[11]}};                  // next pixel's distance from the centre
  reg  [8:0]  d;                                                // this pixel's distance, if under 512
  reg         d_far;                                            // this pixel is 512 or more from the centre

  always @(posedge clk) begin                                   // datapath only: no reset needed
    d     <= d_n[8:0];
    d_far <= d_n[10] | d_n[9];
  end

  // ------------------------------------------------------------------ road
  // r = rw - d: positive and non-zero inside the kerb's outer edge; the
  // kerb is the last rw/8 of it, so road is r > rw/8 (d < rw - rw/8).
  wire [9:0] r       = {1'b0, rw} - {1'b0, d};                  // bit 9 is the borrow: d > rw
  wire       on_kerb = !d_far && !r[9] && (r[8:0] != 9'd0);     // d < rw: road or kerb
  wire       on_road = on_kerb && ((r[8:6] != 3'd0) || (r[5:0] > rw[8:3]));   // r > rw/8 (rw/8 <= 39)

  // Below the horizon the first 24 rows (dy 0..23, y 160..183) are the far
  // field: the road is too narrow there to draw without aliasing.  rw is dy,
  // so the test needs no row decode of its own.
  wire       far     = (rw < 9'd24);

  // ----------------------------------------------------------- time of day
  // Half the hundreds digit is the number of extensions so far: score[10:9]
  // for 0..799, and night from 800 (score[11]) as well as from 600.
  wire [1:0] phase = (game_over || score[11]) ? 2'd3 : score[10:9];   // day, golden, dusk, night
  wire       night = (phase == 2'd3);

  // Colours per phase, as 4:1 multiplexers of constants.
  //                                     night        dusk                golden       day
  wire [5:0] c_sky0   = phase[1] ? (phase[0] ? 6'b000001 : 6'b010001) : (phase[0] ? 6'b010111 : 6'b000110);
  wire [5:0] c_sky1   = phase[1] ? (phase[0] ? 6'b000001 : 6'b100010) : (phase[0] ? 6'b101011 : 6'b011011);
  wire [5:0] c_sky2   = phase[1] ? (phase[0] ? 6'b010001 : 6'b110101) : (phase[0] ? 6'b111001 : 6'b101111);
  wire [5:0] c_far    = phase[1] ? (phase[0] ? 6'b000000 : 6'b010001) : (phase[0] ? 6'b010100 : 6'b000100);
  wire [5:0] c_grass0 = phase[1] ? (phase[0] ? 6'b000000 : 6'b000100) : (phase[0] ? 6'b001000 : 6'b001000);
  wire [5:0] c_grass1 = phase[1] ? (phase[0] ? 6'b000100 : 6'b001000) : (phase[0] ? 6'b011000 : 6'b001100);

  wire in_sky = !pix_y[9] && !pix_y[8] && !(pix_y[7] && (pix_y[6] || pix_y[5]));   // y < 160

  // Sun by day, moon at night: 4 x 4 cells of 8 px with the corners cut, in
  // the aligned window x 448..479, y 32..63, so the decode is bit slices.
  wire       sun   = (pix_x[9:5] == 5'd14) && (pix_y[9:5] == 5'd1)
                   && !(((pix_x[4:3] == 2'd0) || (pix_x[4:3] == 2'd3)) && ((pix_y[4:3] == 2'd0) || (pix_y[4:3] == 2'd3)));
  //                                    moon          dusk          golden        day
  wire [5:0] c_sun = phase[1] ? (phase[0] ? 6'b101010 : 6'b110100) : (phase[0] ? 6'b111000 : 6'b111100);
  wire [5:0] c_sky = pix_y[7] ? c_sky2 : pix_y[6] ? c_sky1 : c_sky0;

  // -------------------------------------------------------------------- car
  wire flash = crashing & fc2;                                   // the car flashes orange in a crash

  // 24 x 8 cells of 8 x 8 px, centred on x = 320, in a 32-column window at
  // x 192..447 (columns 4..27 are the car).  pix_x - 192 only changes bits
  // 9:6, so the column is {pix_x[7:6] + 1, pix_x[5:3]}; the row is pix_y[5:3].
  wire       in_car = (pix_x[9:6] >= 4'd3) && (pix_x[9:6] <= 4'd6) && (pix_y[9:6] == 4'd6);   // y 384..447
  wire [4:0] scol   = {pix_x[7:6] + 2'd1, pix_x[5:3]};          // 0..31, 8 px per column
  wire [2:0] srow   = pix_y[5:3];                                // 0..7,  8 px per row
  wire [3:0] hcol   = scol[4] ? ~scol[3:0] : scol[3:0];          // mirror about the centre line
  wire       car_on;
  wire [1:0] car_code;

  car_sprite u_car (
      .row (srow),
      .col (hcol),
      .on  (car_on),
      .code(car_code)
  );

  wire car = in_car && car_on;

  // UW on the number plate, yellow on black, California style.  The plate is
  // car cells (rows 4..5, columns 10..13: x 304..335, y 416..431) plus a 2 px
  // rim on each side (x 302..337).  The rim is the outer 2 px of the cells
  // next to it, found with the pixel-within-cell mirrored like the column,
  // so one test covers both sides.  In rows 4..5 the plate is the only black
  // on the car, so the letters are just a
  // yellow-or-black choice inside the car's black colour.  They are 2 x 2 px
  // font pixels, 20 x 12 px at (310, 418), centred on the car.  Every font
  // pixel starts on an even x and y, so the font column is {~pix_x[4],
  // pix_x[3:1]} (x - 304 is pix_x[4:0] with bit 4 flipped) and the row is
  // pix_y[3:1]: the offsets are folded into the constants, no arithmetic.
  //   rows 1..3   #..#.#...#        U, gap, W
  //   rows 4..5   #..#.#.#.#
  //   row  6      ####..#.#.
  // In a crash the plate inverts (black on yellow) in step with the body's flash.
  wire        on_plate = (srow[2:1] == 2'b10);                        // rows 4..5: the only black there is the plate
  wire [2:0]  lr       = pix_y[3:1];                                  // 2-px font rows; letters on 1..6
  wire [15:0] uw_row   = ((lr >= 3'd1) && (lr <= 3'd3)) ? 16'h1148 :
                         ((lr == 3'd4) || (lr == 3'd5)) ? 16'h1548 :
                         (lr == 3'd6)                   ? 16'h0A78 : 16'h0000;
  wire        uw       = on_plate && uw_row[{~pix_x[4], pix_x[3:1]}];
  wire [1:0]  msub     = pix_x[2:1] ^ {2{scol[4]}};                   // pixel pair within the cell, mirrored
  wire        rim      = on_plate && (hcol == 4'd13) && (msub == 2'b11);
  wire [1:0]  code     = rim ? 2'd2 : car_code;
  reg  [5:0] c_car;

  always @(*) begin
    case (code)
      2'd0:    c_car = flash ? C_ORANGE : C_WHITE;               // body: flashes in a crash
      2'd1:    c_car = flash ? C_WHITE : C_GREY;                 // wing and struts: flash white in a crash
      2'd2:    c_car = (uw ^ (flash & on_plate)) ? C_YELLOW : C_BLACK;   // plate and letters (inverted in a crash), gap, tyres
      default: c_car = braking ? C_RED : C_DARKRED;              // tail lights
    endcase
  end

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
  // coordinates hits one value.  Night only.
  wire [5:0] star_h = pix_x[8:3] ^ {pix_y[4], pix_y[7], pix_y[3], pix_y[6], pix_y[8], pix_y[5]}
                                 ^ {5'd0, pix_x[9]};
  wire star = (ENABLE_STARS != 0) && night
           && (pix_x[2:0] == 3'd5) && (pix_y[2:0] == 3'd3) && (star_h == 6'd37);

  // --------------------------------------------------------------- output

  always @(posedge clk) begin
    if (!rst_n)       rgb <= C_BLACK;
    else if (!active) rgb <= C_BLACK;
    else if (digit)   rgb <= game_over ? (fc2 ? C_YELLOW : C_ORANGE) : C_WHITE;
    else if (tbar)    rgb <= (secs < 6'd10) ? C_RED : C_WHITE;
    else if (car)     rgb <= c_car;
    else if (sun)     rgb <= c_sun;
    else if (in_sky)  rgb <= star ? C_WHITE : c_sky;
    else if (far)     rgb <= c_far;
    else if (on_road) rgb <= C_ROAD;
    else if (on_kerb) rgb <= band_l ? C_RED : C_WHITE;
    else              rgb <= band_l ? c_grass1 : c_grass0;
  end

endmodule
