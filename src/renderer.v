/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * renderer module runs on every clock of the visible region, so it can only do 
 * comparisons and lookups. for each pixel it asks in order of priority:
 *
 *   score digit -> time bar -> car -> sun -> sky and scenery / far field / road
 *
 * and the first yes picks the six colour bits, the
 * output register lags pix_x/pix_y by one clock, exactly like hsync/vsync in
 * vga, so they stay lined up
 *
 * each road row gets a centre and a half width rw from the line engine.
 * with d the distance from the centre, d < rw - rw/8 is road, d < rw is kerb,
 * and anything further out is grass. kerbs and grass alternate in depth bands
 * (band_l), which is what makes it feel like you're moving. the distance only
 * costs this module eleven xors, since the line engine counts it down across
 * the row in the register that held the centre (see lines.v)
 *
 * for the scenery, the 64 rows above the horizon hold a mountain range with a
 * treeline:
 *
 *   mountains  are the road stage run on sky rows. there the line engine makes
 *              rw = 510 - 2*alt (alt = rows above the horizon) and a centre that
 *              ignores the road, and this module folds the count every 256
 *              pixels instead of once. rw - d is then large exactly inside a
 *              triangle of slope 2:1 around each centre: three peaks, at
 *              x = 64, 320 and 576, from one subtraction that was already
 *              there. asking more of rw - d left and right of the middle
 *              peak makes those two shorter
 *   snow       is alt compared with a line that two xors of x step up and down.
 *   shading    is two bits of x: the face right of each ridge is lit.
 *   treeline   is two rows of treeds 16 px apart, the back row offset by 8. a tree
 *              is the distance from its trunk compared with a width that grows
 *              a pixel a row and steps back two every fourth row, which makes
 *              the jagged outline; a hash of the column makes some trees shorter
 *
 * the colours are shared; shadowed rock is the zenith sky colour, snow in
 * shadow the horizon sky colour (the same sky mux with other selects), the
 * front trees are the far grass colour and the back trees the dark grass colour
 * because those pixels just fall through to branches that are already there. only
 * lit rock has a colour of its own. worth it imo
 *
 * side, d and d_far have no reset, since they're rewritten every clock
 *
 * time of day follows the time extensions, soft nod to night driver; you
 * drive until it's night! each extension (every 200 points) moves it along
 *
 * score: 0..199 = day   200..399 = sunset   400..599 = dusk   600+ = night
 *
 * the attract screen starts at day, and fixes to whenevr you run out of time,
 * each phase has its own sky, far field and grass colours, the sun only shows 
 * by day (the moon by night), and stars only come out at night, kinda pricy 
 * but worth it
 *
 * layout (every window is aligned so the decode is free)
 *
 *   time bar   y 16..23,  x 64 .. 64 + 8*secs      8 px per second, white, red under 10 s
 *   score      y 32..51,  x 64..111                3 digits, 16 px pitch
 *   sky        y 0..159, three colours dithered together across rows 56..79 and 120..143
 *   mountains  y 96..159, peaks at x 64, 320 and 576: 47, 63 and 31 px high
 *   treeline   y 128..159
 *   sun / moon y 32..63,  x 448..479                32 px, corners cut
 *   far field  y 160..175, then a plain verge y 176..183, where the road is too
 *              far away to draw cleanly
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
    input  wire        side_next,   // hc[7] ^ hc[6] at the next clock, the right half of the car's window
    input  wire [9:0]  pix_y,
    input  wire        active,
    input  wire [11:0] rc,          // the line engine's pixel count, centre - 1 - x for the pixel coming up
    input  wire [8:0]  rw,          // road half width, this row's dy; 510 - 2*alt on sky rows
    input  wire        band_l,
    input  wire        game_over,
    input  wire        crashing,
    input  wire        braking,     // brake button, synchronised in controls
    input  wire        fc2,
    input  wire [5:0]  secs,
    input  wire [11:0] score,
    output reg  [5:0]  rgb          // {r1,r0,g1,g0,b1,b0}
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
  // work that's too much for one clock is done one clock early, for the
  // pixel coming up, here that's the distance from the
  // road centre, and the subtraction itself isn't actuslly here at all. the line
  // engine's rc counts down across the row, one pixel ahead of the screen,
  // and holds centre - 1 - x for the pixel coming up. it's centre - 1
  // from hc 672 until the last clock of the line, so pixel 0 needs no case
  // of its own
  //
  // the distance is |x - centre| done by inversion: x - centre on the right,
  // centre - x - 1 on the left, so the road is symmetric about centre - 1/2
  // (you can't see half a pixel). the count is centre - 1 - x. left of the
  // centre that's the distance as it stands; right of it the count is
  // negative and its inverse is the distance. so the distance is the count
  // xored with its own sign, on both sides. the half width never goes past
  // 319, so a distance of 512 or more is off the road however far it is, and
  // bits 10 and 9 can share a ff
  //
  // on a mountain row the low eight bits are folded about bit 7 instead of the
  // sign, giving the distance to the nearest of a row of centres 256 pixels
  // apart, 0..127 in d[6:0] with d[7] = 0. it's one mux, and it splits the
  // sign's eleven loads into two nets of eight and four
  //
  // the mountain rows are y 96..159, where the top three bits of an eight bit
  // y are 011 or 100. they're decoded from the line counter, not from rw,
  // which has already moved on to the next row by the time pixel 0 is folded
  wire        in_sky = !pix_y[9] && !pix_y[8] && !(pix_y[7] && (pix_y[6] || pix_y[5]));   // y < 160
  wire        mtn    = in_sky && (pix_y[7] || (pix_y[6] && pix_y[5]));                    // y 96..159
  wire        fold   = mtn ? rc[7] : rc[11];                    // which half of the period, or the sign
  wire [10:0] d_n    = {rc[10:8] ^ {3{rc[11]}},                 // next pixel's distance from the centre,
                        rc[7:0]  ^ {8{fold}}};                  // or from the nearest peak
  reg  [8:0]  d;                                                // this pixel's distance, if under 512
  reg         d_far;                                            // this pixel is 512 or more from the centre

  always @(posedge clk) begin                                   // datapath only, no reset needed
    d     <= d_n[8:0];
    d_far <= d_n[10] | d_n[9];
  end

  // ------------------------------------------------------------------ road
  // below the horizon the first 24 rows (dy 0..23, y 160..183) have no road,
  // since it's too narrow there to draw without aliasing. the first 16 are the
  // far field and the last 8 a verge in the dark grass colour. rw is dy, so the
  // tests need no row decode of their own. "plain" rows (the verge and the
  // mountain rows) are painted by the grass branch at the end of the chain,
  // with the road and the bands switched off
  wire       near0   = (rw[8:5] == 4'd0);                       // dy < 32
  wire       far     = near0 && !rw[4];                         // dy 0..15
  wire       verge   = near0 && rw[4] && !rw[3];                // dy 16..23
  wire       plain   = mtn || verge;
  wire       band    = band_l && !plain;                        // light grass band

  // r = rw - d is positive and non zero inside the kerb's outer edge. the kerb
  // is the last rw/8 of it, so road is r > rw/8 (d < rw - rw/8).
  wire [9:0] r       = {1'b0, rw} - {1'b0, d};                  // bit 9 is the borrow, d > rw
  wire       on_kerb = !plain && !d_far && !r[9] && (r[8:0] != 9'd0);   // d < rw, road or kerb
  wire       on_road = on_kerb && ((r[8:6] != 3'd0) || (r[5:0] > rw[8:3]));   // r > rw/8 (rw/8 <= 39)

  // --------------------------------------------------------------- scenery
  // mountains: on a mountain row rw[7:0] is 254 - 2*alt and d is 0..127, so
  // the low byte of r never borrows, it's just 254 - 2*alt - d. bit 7 says
  // 2*alt + d <= 126, a triangle 63 rows high and 126 px to each side. with
  // bit 6 or 5 as well it's <= 94, 47 rows high; with bit 6, <= 62, 31 rows.
  // which one applies depends on x alone, and the boundaries are where the
  // fold hands over from one peak to the next: 192 and 448
  wire       x_c0  = pix_x[7] & pix_x[6];                             // x 192..255 of every 256
  wire       minor = pix_x[9] | (pix_x[8] & x_c0);                    // x >= 448, the right peak
  wire       tall  = pix_x[8] | x_c0;                                 // x >= 192, the middle peak, if not minor
  wire       rock  = mtn && r[7] && (r[6] || (!minor && (r[5] || tall)));
  wire       lit   = pix_x[7] ^ pix_x[6];                             // x 64..191 of every 256, right of a ridge

  // alt is the row's height above the horizon: rw[6:1] is 63 - alt (bit 0
  // isn't needed). the snow line sits at alt 44, and 2 or 4 rows lower
  // wherever two xors of x say so, in blocks 4 px wide.
  wire [5:1] alt   = ~rw[6:2];
  wire       sn_a  = pix_x[5] ^ pix_x[3];                             // lower the line to 42 ...
  wire       sn_b  = pix_x[4] ^ pix_x[2];                             // ... or to 40
  wire       snow  = alt[5] && (alt[4] || (alt[3] && (alt[2] || (sn_a && (alt[1] || sn_b)))));

  // treeline: the 32 rows above the horizon, where rw[6] is set, numbered
  // downward by rw[5:1]. treess stand 16 px apart, and u is the distance from
  // the trunk, 0..7, made by folding x[3:0] about its middle. a tree is just
  // "u < width", and the width is row/4 + row%4: a pixel wider each row, and
  // two back every fourth, which makes the jagged outline. it's a function of
  // the row alone, so the adder is shared by every tree and sits still for a
  // whole line
  //
  // small trees: a hash of the column adds 4 to u, which is the same tree seen
  // through a narrower window, with its tip ten rows lower. the back row is the
  // same test on the mirrored u, so its trunks stand in the front row's gaps;
  // there the hash adds 2, and it's x[4] ^ x[3], the one bit that's the same on
  // both sides of a column boundary, so every other tree
  wire       pines = mtn & rw[6];                                     // rows 128..159
  wire [3:0] width = {1'b0, rw[5:3]} + {2'b00, rw[2:1]};              // 0..10
  wire [2:0] u     = pix_x[2:0] ^ {3{!pix_x[3]}};                     // 7..0, 0..7 across 16 px
  wire       sh_f  = pix_x[4] ^ pix_x[6] ^ pix_x[7];                  // front row, a short tree in this column
  wire       sh_b  = pix_x[4] ^ pix_x[3];                             // back row, this tree is short
  wire [3:0] u_f   = {1'b0,  u} + {1'b0, sh_f, 2'b00};                // u, or u + 4
  wire [3:0] u_b   = {1'b0, ~u} + {2'b00, sh_b, 1'b0};                // 7 - u, or 9 - u
  wire       front = pines && (u_f < width);
  wire       back  = pines && (u_b < width);

  // ----------------------------------------------------------- time of day --> actually got the idea from google's dino run
  // half the hundreds digit is the number of extensions so far; score[10:9]
  // for 0..799, and night from 800 (score[11]) as well as from 600
  wire [1:0] phase = score[11] ? 2'd3 : score[10:9];   // day, sunset, dusk, night
  wire       night = (phase == 2'd3);

  // colours per phase, each one a 4:1 mux of constants
  //                                             night        dusk                    sunset       day
  wire [5:0] c_sky0   = phase[1] ? (phase[0] ? 6'b000001 : 6'b010001) : (phase[0] ? 6'b010111 : 6'b000110);
  wire [5:0] c_sky1   = phase[1] ? (phase[0] ? 6'b000001 : 6'b100010) : (phase[0] ? 6'b101011 : 6'b011011);
  wire [5:0] c_sky2   = phase[1] ? (phase[0] ? 6'b010001 : 6'b110101) : (phase[0] ? 6'b111001 : 6'b101111);
  wire [5:0] c_far    = phase[1] ? (phase[0] ? 6'b000000 : 6'b010001) : (phase[0] ? 6'b010100 : 6'b000100);
  wire [5:0] c_grass0 = phase[1] ? (phase[0] ? 6'b000000 : 6'b000100) : (phase[0] ? 6'b001000 : 6'b001001);
  wire [5:0] c_grass1 = phase[1] ? (phase[0] ? 6'b000100 : 6'b001000) : (phase[0] ? 6'b011000 : 6'b011001);

  // sun by day, moon at night: 4 x 4 cells of 8 px with the corners cut, in
  // the aligned window x 448..479, y 32..63, so the decode is just bit slices.
  // at sunset and dusk the sun has set behind the mountains, so it's only
  // shown when the two phase bits agree (day 00, night 11), which also cuts
  // the colour mux down to two constants
  wire       sun   = (phase[1] == phase[0])
                   && (pix_x[9:5] == 5'd14) && (pix_y[9:5] == 5'd1)
                   && !(((pix_x[4:3] == 2'd0) || (pix_x[4:3] == 2'd3)) && ((pix_y[4:3] == 2'd0) || (pix_y[4:3] == 2'd3)));
  wire [5:0] c_sun = phase[1] ? 6'b101010 : 6'b111100;                // moon : sun

  // the sky is three colours blended by a 2x2 ordered dither. flat bands look
  // like stripes, so instead each pixel gets a threshold 0..3 from the bayer
  // pattern {x0^y0, y0}, and moves to the next colour once its 8 row step
  // reaches 7 (or 15) plus that threshold. so across rows 56..79 and 120..143
  // the next colour takes 1/4, 2/4, then 3/4 of the pixels, then all of them,
  // and your eye blends three colours into nine tones. it costs two 5 bit
  // compares and an xor
  //
  // rock in shadow takes the top colour whatever the row, and snow in shadow
  // the bottom one, so the scenery only changes the selects. lit rock is the
  // one colour made just for it, and it's pure wiring: grey by day, then
  // brown, crimson and, by moonlight, dark purple
  wire       day    = (phase == 2'd0);
  wire       golden = (phase == 2'd1);                               // sunset
  wire [5:0] c_rock = {!night, night, day, golden, day, !day};       // 101010 100101 100001 010001
  wire [1:0] bay    = {pix_x[0] ^ pix_y[0], pix_y[0]};               // dither threshold 0..3
  wire [4:0] ystep  = pix_y[7:3];                                    // 8 row steps
  wire       sky_g1 = (ystep >= 5'd7  + {3'd0, bay});                // into the middle colour
  wire       sky_g2 = (ystep >= 5'd15 + {3'd0, bay});                // into the horizon colour
  wire [5:0] c_sky  = (rock ? snow : sky_g2) ? c_sky2
                    : (!rock && sky_g1)      ? c_sky1 : c_sky0;

  // -------------------------------------------------------------------- car
  wire flash = crashing & fc2;                                        // the car flashes orange in a crash

  // 24 x 8 cells of 8 x 8 px, centred on x = 320, in a 32 column window at
  // x 192..447 (columns 4..27 are the car). pix_x - 192 only changes bits 9:6,
  // so the column is {pix_x[7:6] + 1, pix_x[5:3]} and the row is pix_y[5:3]
  //
  // the column's top bit, pix_x[7] ^ pix_x[6], says which half of the window
  // this is, and it mirrors both the column and the pixel within the cell,
  // so seven loads. it's taken from hc_next and registered. as a gate on the
  // counter it shared its net with everything else that wanted that xor (the
  // mountains' shading, and the end of line decode synthesis built on it), so
  // the net needed a fan-out buffer, and with that buffer in front of them the
  // car and the line counter both failed at the slow corner
  reg        side;                                               // the right half of the window
  always @(posedge clk) side <= side_next;                       // a decode of hc, no reset needed
  wire       in_car = (pix_x[9:6] >= 4'd3) && (pix_x[9:6] <= 4'd6) && (pix_y[9:6] == 4'd6);   // y 384..447
  wire [3:0] scol   = {~pix_x[6], pix_x[5:3]};                   // column within the half, low bits of the sum
  wire [2:0] srow   = pix_y[5:3];                                // 0..7,  8 px per row
  wire [3:0] hcol   = scol ^ {4{side}};                          // mirror about the centre line
  wire [2:0] sub_x  = pix_x[2:0] ^ {3{side}};                    // pixel within the cell, mirrored likewise
  wire       car_on;
  wire [1:0] car_code;
  wire       car_lamp;

  car u_car (
      .row (srow),
      .col (hcol),
      .px  (sub_x),
      .py  (pix_y[2:0]),
      .on  (car_on),
      .code(car_code),
      .lamp(car_lamp)
  );

  wire car = in_car && car_on;

  // UW on the license plate, yellow on black, like the cali plates. the plate is
  // four car cells; rows 4..5, columns 14..15 and their mirror images
  // (x 304..335, y 416..431). the letters are 2 x 2 px font pixels, 20 x 12 px
  // at (310, 418), centred on the car. every font pixel starts on an even x
  // and y, so the font column is {~pix_x[4], pix_x[3:1]} (x - 304 is
  // pix_x[4:0] with bit 4 flipped) and the row is pix_y[3:1]. the offsets are
  // folded into the constants, so there's no arithmetic at all
  //   rows 1..3   #..#.#...#        u, gap, w
  //   rows 4..5   #..#.#.#.#
  //   row  6      ####..#.#.
  // in a crash the plate inverts (black on yellow) in step with the body's
  // flash. the plate's cells are black in the sprite, so the letters are just
  // a yellow or black choice inside the car's black colour
  wire        plate  = (srow[2:1] == 2'b10) && (hcol[3:1] == 3'b111);  // rows 4..5, columns 14..15
  wire [2:0]  lr     = pix_y[3:1];                                    // 2 px font rows, letters on 1..6
  wire [15:0] uw_row = ((lr >= 3'd1) && (lr <= 3'd3)) ? 16'h1148 :
                       ((lr == 3'd4) || (lr == 3'd5)) ? 16'h1548 :
                       (lr == 3'd6)                   ? 16'h0A78 : 16'h0000;
  wire        ink    = plate && (uw_row[{~pix_x[4], pix_x[3:1]}] ^ flash);   // yellow, a letter, or in a crash its background
  reg  [5:0] c_car;

  // seven colours from four codes. white, yellow and orange only differ in g0
  // and blue, so the crash flash and the corner lamp are variations of the
  // body, not colours of their own: the body is white and flashes orange, and
  // the lamp is orange and flashes yellow, so it stays visible
  always @(*) begin
    case (car_code)
      2'd0:    c_car = car_lamp ? (flash ? C_YELLOW : C_ORANGE)  // corner lamp
                                : (flash ? C_ORANGE : C_WHITE);  // body, flashes in a crash
      2'd1:    c_car = flash ? C_ORANGE : C_GREY;                // lower body and exhaust, flash with the body
      2'd2:    c_car = ink ? C_YELLOW : C_BLACK;                 // plate and letters; rear window, panel, under the bumper, tyres
      default: c_car = braking ? C_RED : C_DARKRED;              // tail lights
    endcase
  end

  // ----------------------------------------------------------------- hud
  wire       bar_row = (pix_y[9:3] == 7'd2);                     // y 16..23, 8 px clear of the score
  wire [6:0] bar_col = pix_x[9:3];
  wire [6:0] bar_end = {1'b0, secs} + 7'd8;
  wire       tbar    = !game_over && bar_row && (bar_col >= 7'd8) && (bar_col < bar_end);

  wire in_score = (pix_x[9:6] == 4'b0001) && !(pix_x[5] & pix_x[4])             // x 64..111
               && (pix_y[9:5] == 5'b00001) && !(pix_y[4] & (pix_y[3] | pix_y[2])); // y 32..51
  wire [1:0] dcol = pix_x[3:2];
  wire       dig_px;

  score u_dig (
      .score(score),
      .didx (pix_x[5:4]),
      .dcol (dcol),
      .drow (pix_y[4:2]),
      .pix  (dig_px)
  );

  wire digit = (ENABLE_SCORE != 0) && in_score && (dcol != 2'd3) && dig_px;

  // ---------------------------------------------------------------- stars
  // one pixel per 8x8 cell of sky, lit when a hash of its
  // cell coordinates hits one value. there's no star list, and this is only for night
  wire [5:0] star_h = pix_x[8:3] ^ {pix_y[4], pix_y[7], pix_y[3], pix_y[6], pix_y[8], pix_y[5]}
                                 ^ {5'd0, pix_x[9]};
  wire star = (ENABLE_STARS != 0) && night
           && (pix_x[2:0] == 3'd5) && (pix_y[2:0] == 3'd3) && (star_h == 6'd37);

  // what a sky pixel shows. the treess aren't sky: the front row is the far
  // field poking up over the horizon, and the back row falls through to the
  // last branch below, which on a plain row is the dark grass colour. the
  // mountains hide the stars, and lit snow is white.
  wire sky_px = in_sky && !front && !back;
  wire white  = rock ? (lit && snow) : star;

  // --------------------------------------------------------------- output
  // the whole picture: the first yes wins, so the order is the layering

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
