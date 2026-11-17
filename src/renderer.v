/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * renderer -- the pixel-rate path.  Evaluated on every clock of the visible
 * region, so it contains comparisons and lookups only.  For each pixel it
 * asks, in priority order,
 *
 *   score digit?  time bar?  car?  sun?  sky and scenery / far field / road
 *
 * and registers six colour bits.  The output register lags pix_x/pix_y by
 * one clock, exactly like hsync/vsync in vga_timing.
 *
 * Road.  Each road row has a centre and a half-width rw from the line engine.
 * With d the distance from the centre, d < rw - rw/8 is road, d < rw is
 * kerb, anything further out is grass.  Kerbs and
 * grass alternate in depth bands (band_l), which is the motion cue.
 *
 * Scenery.  The 64 rows above the horizon hold a mountain range and, in
 * front of it, a treeline.  Neither has a datapath of its own:
 *
 *   mountains  are the road stage run on sky rows.  There the line engine
 *              makes rw = 510 - 2*alt (alt = rows above the horizon) and a
 *              centre that ignores the road, and this module folds the
 *              distance every 256 pixels instead of once.  rw - d is then
 *              large exactly inside a triangle of slope 2:1 around each
 *              centre: three peaks, at x = 64, 320 and 576, from one
 *              subtraction that was already there.  Demanding more of
 *              rw - d left and right of the middle peak makes those two
 *              lower.
 *   snow       is alt compared with a line that two XORs of x step up and
 *              down.
 *   shading    is two bits of x: the face right of each ridge is lit.
 *   treeline   is two rows of firs 16 px apart, the back row offset by 8.
 *              A fir is the distance from its trunk compared with a width
 *              that grows a pixel a row and steps back two every fourth
 *              row, which is the serrated outline; a hash of the column
 *              makes some firs shorter.
 *
 * The colours are borrowed.  Shadowed rock is the zenith sky colour, snow
 * in shadow the horizon sky colour (the sky band multiplexer with other
 * selects); the front firs are the far-field colour and the back firs the
 * dark grass colour (those pixels fall through to the branches that are
 * already there).  Only lit rock has a colour of its own.
 *
 * Registers without reset: wrap, side, d and d_far, rewritten on every clock.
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
 *   mountains  y 96..159, peaks at x 64, 320 and 576: 47, 63 and 31 px high
 *   treeline   y 128..159
 *   sun / moon y 32..63,  x 448..479                32 px, corners cut
 *   far field  y 160..175, and a plain verge y 176..183: the road is too far
 *              away there to draw cleanly
 *   road       y 184..479
 *   car        y 392..447, x 224..415              24 x 8 cells of 8 px, in a 256 x 64 window at (192, 384); the top row is empty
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
    input  wire        side_next,   // hc[7] ^ hc[6] at the next clock: the right half of the car's window
    input  wire [9:0]  pix_y,
    input  wire        active,
    input  wire [11:0] rc,          // road centre - 1
    input  wire [8:0]  rw,          // road half-width: this row's dy; 510 - 2*alt on sky rows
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
  //
  // On a mountain row the low eight bits are folded about bit 7 instead of
  // the sign: the distance to the nearest of a row of centres 256 pixels
  // apart, 0..127 in d[6:0] with d[7] = 0.  It is one multiplexer, and it
  // splits the sign's eleven loads into two nets of eight and four.
  //
  // The mountain rows are y 96..159, the top three bits of an eight-bit y
  // being 011 or 100.  They are decoded from the line counter, not from rw:
  // rw has no reset, and the first line after reset is drawn before it has
  // been loaded.  (That line is sky whatever rw holds.)
  wire        in_sky = !pix_y[9] && !pix_y[8] && !(pix_y[7] && (pix_y[6] || pix_y[5]));   // y < 160
  wire        mtn    = in_sky && (pix_y[7] || (pix_y[6] && pix_y[5]));                    // y 96..159
  wire        fold   = mtn ? e_n[7] : e_n[11];                  // which half of the period, or the sign
  wire [10:0] d_n    = {e_n[10:8] ^ {3{e_n[11]}},               // next pixel's distance from the centre,
                        e_n[7:0]  ^ {8{fold}}};                 // or from the nearest peak
  reg  [8:0]  d;                                                // this pixel's distance, if under 512
  reg         d_far;                                            // this pixel is 512 or more from the centre

  always @(posedge clk) begin                                   // datapath only: no reset needed
    d     <= d_n[8:0];
    d_far <= d_n[10] | d_n[9];
  end

  // ------------------------------------------------------------------ road
  // Below the horizon the first 24 rows (dy 0..23, y 160..183) have no road:
  // it is too narrow there to draw without aliasing.  The first 16 are the
  // far field and the last 8 a verge in the dark grass colour.  rw is dy,
  // so the tests need no row decode of their own.  "plain" rows -- the verge
  // and the mountain rows -- are painted by the grass branch at the end of
  // the chain with the road and the bands switched off.
  wire       near0   = (rw[8:5] == 4'd0);                       // dy < 32
  wire       far     = near0 && !rw[4];                         // dy 0..15
  wire       verge   = near0 && rw[4] && !rw[3];                // dy 16..23
  wire       plain   = mtn || verge;
  wire       band    = band_l && !plain;                        // light grass band

  // r = rw - d: positive and non-zero inside the kerb's outer edge; the
  // kerb is the last rw/8 of it, so road is r > rw/8 (d < rw - rw/8).
  wire [9:0] r       = {1'b0, rw} - {1'b0, d};                  // bit 9 is the borrow: d > rw
  wire       on_kerb = !plain && !d_far && !r[9] && (r[8:0] != 9'd0);   // d < rw: road or kerb
  wire       on_road = on_kerb && ((r[8:6] != 3'd0) || (r[5:0] > rw[8:3]));   // r > rw/8 (rw/8 <= 39)

  // --------------------------------------------------------------- scenery
  // Mountains.  On a mountain row rw[7:0] is 254 - 2*alt and d is 0..127, so
  // the low byte of r never borrows: it is 254 - 2*alt - d.  Bit 7 says
  // 2*alt + d <= 126, a triangle 63 rows high and 126 px to each side.
  // With bit 6 or 5 as well it is <= 94, 47 rows high; with bit 6, <= 62,
  // 31 rows.  Which one applies depends on x alone, and the boundaries are
  // where the fold hands over from one peak to the next: 192 and 448.
  wire       x_c0  = pix_x[7] & pix_x[6];                             // x 192..255 of every 256
  wire       minor = pix_x[9] | (pix_x[8] & x_c0);                    // x >= 448: the right peak
  wire       tall  = pix_x[8] | x_c0;                                 // x >= 192: the middle peak, if not minor
  wire       rock  = mtn && r[7] && (r[6] || (!minor && (r[5] || tall)));
  wire       lit   = pix_x[7] ^ pix_x[6];                             // x 64..191 of every 256: right of a ridge

  // alt is the row's height above the horizon: rw[6:1] is 63 - alt (bit 0
  // is not needed).  The snow line is at alt 44, and 2 or 4 rows lower where
  // two XORs of x say so, in blocks 4 px wide.
  wire [5:1] alt   = ~rw[6:2];
  wire       sn_a  = pix_x[5] ^ pix_x[3];                             // lower the line to 42 ...
  wire       sn_b  = pix_x[4] ^ pix_x[2];                             // ... or to 40
  wire       snow  = alt[5] && (alt[4] || (alt[3] && (alt[2] || (sn_a && (alt[1] || sn_b)))));

  // Treeline: the 32 rows above the horizon, where rw[6] is set, numbered
  // downward by rw[5:1].  Firs stand 16 px apart; u is the distance from the
  // trunk, 0..7, by folding x[3:0] about its middle.  A fir is "u < width",
  // and the width is row/4 + row%4: a pixel wider on each row, and two back
  // on every fourth, which is the serrated outline.  It is a function of the
  // row alone, so the adder is shared by every fir and sits still for a
  // whole line.
  //
  // Short firs: a hash of the column adds 4 to u, which is the same fir
  // seen through a narrower window, its tip ten rows lower.  The back row
  // is the same test on the mirrored u, so its trunks stand in the front
  // row's gaps; there the hash adds 2, and it is x[4] ^ x[3], the one bit
  // that is the same on both sides of a column boundary: every other fir.
  wire       pines = mtn & rw[6];                                     // rows 128..159
  wire [3:0] width = {1'b0, rw[5:3]} + {2'b00, rw[2:1]};              // 0..10
  wire [2:0] u     = pix_x[2:0] ^ {3{!pix_x[3]}};                     // 7..0, 0..7 across 16 px
  wire       sh_f  = pix_x[4] ^ pix_x[6] ^ pix_x[7];                  // front row: a short fir in this column
  wire       sh_b  = pix_x[4] ^ pix_x[3];                             // back row: this fir is short
  wire [3:0] u_f   = {1'b0,  u} + {1'b0, sh_f, 2'b00};                // u, or u + 4
  wire [3:0] u_b   = {1'b0, ~u} + {2'b00, sh_b, 1'b0};                // 7 - u, or 9 - u
  wire       front = pines && (u_f < width);
  wire       back  = pines && (u_b < width);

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
  wire [5:0] c_grass0 = phase[1] ? (phase[0] ? 6'b000000 : 6'b000100) : (phase[0] ? 6'b001000 : 6'b001001);
  wire [5:0] c_grass1 = phase[1] ? (phase[0] ? 6'b000100 : 6'b001000) : (phase[0] ? 6'b011000 : 6'b011001);

  // Sun by day, moon at night: 4 x 4 cells of 8 px with the corners cut, in
  // the aligned window x 448..479, y 32..63, so the decode is bit slices.
  // At golden hour and dusk the sun has set behind the mountains: it is shown
  // only when the two phase bits agree (day 00, night 11).
  wire       sun   = (phase[1] == phase[0])
                   && (pix_x[9:5] == 5'd14) && (pix_y[9:5] == 5'd1)
                   && !(((pix_x[4:3] == 2'd0) || (pix_x[4:3] == 2'd3)) && ((pix_y[4:3] == 2'd0) || (pix_y[4:3] == 2'd3)));
  wire [5:0] c_sun = phase[1] ? 6'b101010 : 6'b111100;                // moon : sun

  // The sky is three colours blended by a 2x2 ordered dither.  Each pixel
  // gets a threshold 0..3 from the Bayer pattern {x0^y0, y0}; a pixel moves
  // to the next colour once its 8-row step reaches 7 (or 15) plus that
  // threshold, so across rows 56..79 and 120..143 the next colour takes
  // 1/4, 2/4, then 3/4 of the pixels, and all of them after.  Rock in
  // shadow takes the top colour whatever the row, and snow in shadow the
  // bottom one: the scenery only changes the selects.  Lit rock is the one
  // colour made for it, and it is wiring: grey by day, then brown, crimson
  // and, by moonlight, dark purple.
  wire       day    = (phase == 2'd0);
  wire       golden = (phase == 2'd1);
  wire [5:0] c_rock = {!night, night, day, golden, day, !day};        // 101010 100101 100001 010001
  wire [1:0] bay    = {pix_x[0] ^ pix_y[0], pix_y[0]};               // dither threshold 0..3
  wire [4:0] ystep  = pix_y[7:3];                                    // 8-row steps
  wire       sky_g1 = (ystep >= 5'd7  + {3'd0, bay});                // into the middle colour
  wire       sky_g2 = (ystep >= 5'd15 + {3'd0, bay});                // into the horizon colour
  wire [5:0] c_sky  = (rock ? snow : sky_g2) ? c_sky2
                    : (!rock && sky_g1)      ? c_sky1 : c_sky0;

  // -------------------------------------------------------------------- car
  wire flash = crashing & fc2;                                   // the car flashes orange in a crash

  // 24 x 8 cells of 8 x 8 px, centred on x = 320, in a 32-column window at
  // x 192..447 (columns 4..27 are the car).  pix_x - 192 only changes bits
  // 9:6, so the column is {pix_x[7:6] + 1, pix_x[5:3]}; the row is pix_y[5:3].
  //
  // The column's top bit, pix_x[7] ^ pix_x[6], says which half of the window
  // this is, and it mirrors both the column and the pixel within the cell:
  // seven loads.  It is taken from hc_next and registered.  As a gate on the
  // counter it shared its net with everything else that wanted that XOR
  // (the mountains' shading, and the end-of-line decode that synthesis
  // built on it), the net needed a fan-out buffer, and with that buffer in
  // front of them the car and the line counter both missed the slow corner.
  reg        side;                                               // the right half of the window
  always @(posedge clk) side <= side_next;                       // a decode of hc: no reset needed
  wire       in_car = (pix_x[9:6] >= 4'd3) && (pix_x[9:6] <= 4'd6) && (pix_y[9:6] == 4'd6);   // y 384..447
  wire [3:0] scol   = {~pix_x[6], pix_x[5:3]};                   // column within the half: low bits of the sum
  wire [2:0] srow   = pix_y[5:3];                                // 0..7,  8 px per row
  wire [3:0] hcol   = scol ^ {4{side}};                          // mirror about the centre line
  wire [2:0] sub_x  = pix_x[2:0] ^ {3{side}};                    // pixel within the cell, mirrored likewise
  wire       car_on;
  wire [1:0] car_code;
  wire       car_lamp;

  car_sprite u_car (
      .row (srow),
      .col (hcol),
      .px  (sub_x),
      .py  (pix_y[2:0]),
      .on  (car_on),
      .code(car_code),
      .lamp(car_lamp)
  );

  wire car = in_car && car_on;

  // UW on the number plate, yellow on black, California style.  The plate is
  // four car cells: rows 4..5, columns 14..15 and their mirror images (x
  // 304..335, y 416..431).  The letters are 2 x 2 px font pixels, 20 x 12 px
  // at (310, 418), centred on the car.  Every font pixel starts on an even x
  // and y, so the font column is {~pix_x[4], pix_x[3:1]} (x - 304 is
  // pix_x[4:0] with bit 4 flipped) and the row is pix_y[3:1]: the offsets
  // are folded into the constants, no arithmetic.
  //   rows 1..3   #..#.#...#        U, gap, W
  //   rows 4..5   #..#.#.#.#
  //   row  6      ####..#.#.
  // In a crash the plate inverts (black on yellow) in step with the body's
  // flash.  The plate's cells are black in the sprite, so the letters are a
  // yellow-or-black choice inside the car's black colour.
  wire        plate  = (srow[2:1] == 2'b10) && (hcol[3:1] == 3'b111);  // rows 4..5, columns 14..15
  wire [2:0]  lr     = pix_y[3:1];                                    // 2-px font rows; letters on 1..6
  wire [15:0] uw_row = ((lr >= 3'd1) && (lr <= 3'd3)) ? 16'h1148 :
                       ((lr == 3'd4) || (lr == 3'd5)) ? 16'h1548 :
                       (lr == 3'd6)                   ? 16'h0A78 : 16'h0000;
  wire        ink    = plate && (uw_row[{~pix_x[4], pix_x[3:1]}] ^ flash);   // yellow: a letter, or in a crash its background
  reg  [5:0] c_car;

  // Seven colours from four codes.  White, yellow and orange differ only in
  // G0 and blue, so the crash flash and the corner lamp are variations of
  // the body, not entries of their own: the body is white and flashes
  // orange, the lamp is orange and flashes yellow, so that it stays visible.
  always @(*) begin
    case (car_code)
      2'd0:    c_car = car_lamp ? (flash ? C_YELLOW : C_ORANGE)  // corner lamp
                                : (flash ? C_ORANGE : C_WHITE);  // body: flashes in a crash
      2'd1:    c_car = flash ? C_ORANGE : C_GREY;                // lower body and exhaust: flash with the body
      2'd2:    c_car = ink ? C_YELLOW : C_BLACK;                 // plate and letters; slot, panel, valance, tyres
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

  // What a sky pixel shows.  The firs are not sky: the front row is the far
  // field come up over the horizon, and the back row falls through to the
  // last branch below, which on a plain row is the dark grass colour.  The
  // mountains hide the stars; lit snow is white.
  wire sky_px = in_sky && !front && !back;
  wire white  = rock ? (lit && snow) : star;

  // --------------------------------------------------------------- output

  always @(posedge clk) begin
    if (!rst_n)       rgb <= C_BLACK;
    else if (!active) rgb <= C_BLACK;
    else if (digit)   rgb <= game_over ? (fc2 ? C_YELLOW : C_ORANGE) : C_WHITE;
    else if (tbar)    rgb <= (secs < 6'd10) ? C_RED : C_WHITE;
    else if (car)     rgb <= c_car;
    else if (sun)     rgb <= c_sun;
    else if (sky_px)  rgb <= white ? C_WHITE : (rock && lit) ? c_rock : c_sky;
    else if (far || front) rgb <= c_far;
    else if (on_road) rgb <= C_ROAD;
    else if (on_kerb) rgb <= band_l ? C_RED : C_WHITE;
    else              rgb <= band ? c_grass1 : c_grass0;
  end

endmodule
