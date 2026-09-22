/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 */

`default_nettype none

// comment lines out to remove that feature and its area
// `define ENABLE_SCORE   // score digits, and the final score on the end screen
`define ENABLE_STARS   // single-pixel stars in the sky

module tt_um_tinydriver (
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);

  assign uio_out = 8'd0;
  assign uio_oe  = 8'd0;

  // ------------------------------------------------------------------
  // VGA timing
  // ------------------------------------------------------------------
  wire hsync, vsync, video_active;
  wire [9:0] pix_x, pix_y;
  reg  [1:0] R, G, B;

  assign uo_out = {hsync, B[0], G[0], R[0], vsync, B[1], G[1], R[1]};

  hvsync_generator vga_sync_gen (
      .clk(clk),
      .reset(~rst_n),
      .hsync(hsync),
      .vsync(vsync),
      .display_on(video_active),
      .hpos(pix_x),
      .vpos(pix_y)
  );

  // ------------------------------------------------------------------
  // Buttons: one synchronizer stage. The game only acts on them once per
  // frame, long after any metastability has settled; this also debounces.
  // ------------------------------------------------------------------
  reg [4:0] btn;
  always @(posedge clk) begin
    if (~rst_n) btn <= 5'd0;
    else        btn <= ui_in[4:0];
  end

  wire inp_left  = btn[0];
  wire inp_right = btn[1];
  wire accel     = btn[2];
  wire brake     = btn[3];
  wire inp_start = btn[4];

  localparam [9:0] HORIZON = 10'd160;
  localparam [9:0] DY_MIN  = 10'd24;   // don't draw closer to horizon (aliasing)

  // ------------------------------------------------------------------
  // Game state: updated once per frame, during vertical blanking
  // ------------------------------------------------------------------
  reg [11:0] odo;        // distance travelled, 3 fractional bits
  reg [5:0]  speed;      // 0..63, in 1/8 distance units per frame
  reg [8:0]  player_x;   // two's complement; crash beyond +/-224
  reg [4:0]  curve;      // two's complement, -15..15 (current bend)
  reg [7:0]  lfsr;       // random track generator
  reg [5:0]  secs;       // seconds left (shown as a bar)
  reg [5:0]  sec_div;    // counts 60 frames = 1 second
  reg [1:0]  crash_t;    // seconds left in a crash
  reg        game_over;
`ifdef ENABLE_SCORE
  reg [11:0] score;      // 3 BCD digits
`endif

  wire        frame_tick = (pix_y == 10'd480) && (pix_x == 10'd0);
  wire        sec_tick   = (sec_div == 6'd59);
  wire [2:0]  fc         = sec_div[2:0];   // doubles as a small frame counter
  wire [11:0] odo_next   = odo + {6'd0, speed};

  // Track: each segment's bend comes from the LFSR; 1 in 4 are straights
  wire [4:0] lfsr_bend    = (lfsr[4:0] == 5'b10000) ? 5'b10001 : lfsr[4:0];
  wire [4:0] curve_target = (lfsr[7:6] == 2'b00) ? 5'd0 : lfsr_bend;
  wire [7:0] lfsr_step    = lfsr[0] ? ({1'b0, lfsr[7:1]} ^ 8'hB8)
                                    : {1'b0, lfsr[7:1]};

  wire       curve_neg = curve[4];
  wire [3:0] cmag      = curve_neg ? (~curve[3:0] + 4'd1) : curve[3:0];

  wire hit_pylon = ($signed(player_x) > 9'sd224) || ($signed(player_x) < -9'sd224);
  wire crashing  = (crash_t != 2'd0);

  // Steering, plus centrifugal drift toward the outside of the bend.
  // Flat out, any bend sharper than half the maximum beats full steering.
  wire [2:0] steer      = 3'd3 + {1'b0, speed[5:4]};
  wire [6:0] drift_prod = cmag * speed[5:3];
  wire [3:0] drift      = drift_prod[6:3];
  wire       moving     = (speed != 6'd0);

  wire signed [9:0] px_cur   = $signed({player_x[8], player_x});
  wire signed [9:0] px_steer = px_cur
      + ((inp_right && moving) ? $signed({7'd0, steer}) : 10'sd0)
      - ((inp_left  && moving) ? $signed({7'd0, steer}) : 10'sd0);
  wire signed [9:0] px_next  = curve_neg ? px_steer + $signed({6'd0, drift})
                                         : px_steer - $signed({6'd0, drift});

`ifdef ENABLE_SCORE
  wire [11:0] score_inc =
      (score[3:0] != 4'd9) ? {score[11:4], score[3:0] + 4'd1} :
      (score[7:4] != 4'd9) ? {score[11:8], score[7:4] + 4'd1, 4'd0} :
      (score[11:8] != 4'd9) ? {score[11:8] + 4'd1, 8'd0} : 12'h999;
`endif

  always @(posedge clk) begin
    if (~rst_n) begin
      odo       <= 12'd0;
      speed     <= 6'd0;
      player_x  <= 9'd0;
      curve     <= 5'd0;
      lfsr      <= 8'hE1;
      secs      <= 6'd60;
      sec_div   <= 6'd0;
      crash_t   <= 2'd0;
      game_over <= 1'b0;
`ifdef ENABLE_SCORE
      score     <= 12'd0;
`endif
    end else if (frame_tick) begin
      sec_div <= sec_tick ? 6'd0 : sec_div + 6'd1;
      if (sec_tick && secs != 6'd0) secs <= secs - 6'd1;

      if (game_over) begin
        // Score screen: wait 5 seconds or Start, then new game
        if (secs == 6'd0 || inp_start) begin
          odo       <= 12'd0;
          player_x  <= 9'd0;
          curve     <= 5'd0;
          secs      <= 6'd60;
          sec_div   <= 6'd0;
          game_over <= 1'b0;
`ifdef ENABLE_SCORE
          score     <= 12'd0;
`endif
        end

      end else if (secs == 6'd0) begin
        // Time's up: hold the final screen for 5 seconds
        game_over <= 1'b1;
        speed     <= 6'd0;
        crash_t   <= 2'd0;
        secs      <= 6'd5;
        sec_div   <= 6'd0;

      end else begin
        odo <= odo_next;
`ifdef ENABLE_SCORE
        if (odo_next[9] != odo[9])   score <= score_inc;   // +1 per 64 units
`endif
        if (odo_next[11] != odo[11]) lfsr  <= lfsr_step;   // new track segment

        if (hit_pylon) begin
          // Crash: stop, recentre, and sit out 1-2 seconds
          speed    <= 6'd0;
          player_x <= 9'd0;
          crash_t  <= 2'd2;
        end else begin
          player_x <= px_next[8:0];
          if (crashing) begin
            if (sec_tick) crash_t <= crash_t - 2'd1;
          end else if (brake)
            speed <= (speed > 6'd2) ? speed - 6'd2 : 6'd0;
          else if (accel) begin
            if (fc[0] && speed != 6'd63) speed <= speed + 6'd1;
          end else if (fc == 3'd0 && moving)
            speed <= speed - 6'd1;
        end

        // Ease the current bend toward the segment's target bend
        if (fc[0] == 1'b0) begin
          if ($signed(curve) < $signed(curve_target))      curve <= curve + 5'd1;
          else if ($signed(curve) > $signed(curve_target)) curve <= curve - 5'd1;
        end
      end
    end
  end

  // ------------------------------------------------------------------
  // Line engine: during h-blank, compute everything the next line needs
  // ------------------------------------------------------------------
  wire [9:0] next_y    = pix_y + 10'd1;
  wire [9:0] next_dy   = next_y - HORIZON;
  wire       next_road = (next_y >= HORIZON + DY_MIN) && (next_y < 10'd480);

  // Serial restoring divider: z = 8192 / dy, one quotient bit per clock.
  // 8192 has a single 1 bit, so instead of a dividend register we shift a
  // 1 into the remainder on the first step only. Road rows (dy >= 24) have
  // quotients up to 341, so 9 quotient bits are enough.
  reg  [3:0] div_cnt;
  reg  [8:0] div_rem;
  reg  [8:0] div_q;
  reg  [8:0] div_d;
  wire       div_first = (div_cnt == 4'd14);
  wire [9:0] rem_shift = {div_rem, div_first};
  wire       rem_ge    = (rem_shift >= {1'b0, div_d});
  wire [9:0] rem_sub   = rem_shift - {1'b0, div_d};

  always @(posedge clk) begin
    if (~rst_n) begin
      div_cnt <= 4'd0;
      div_rem <= 9'd0;
      div_q   <= 9'd0;
      div_d   <= 9'd0;
    end else if (pix_x == 10'd640) begin
      div_cnt <= 4'd14;
      div_rem <= 9'd0;
      div_q   <= 9'd0;
      div_d   <= next_dy[8:0];
    end else if (div_cnt != 4'd0) begin
      div_rem <= rem_ge ? rem_sub[8:0] : rem_shift[8:0];
      div_q   <= {div_q[7:0], rem_ge};
      div_cnt <= div_cnt - 4'd1;
    end
  end

  // Player offset grows linearly with dy: accumulate player_x once per line
  reg  [17:0] acc;
  wire [17:0] acc_next = (next_y == HORIZON) ? 18'd0
                         : acc + {{9{player_x[8]}}, player_x};

  // Bend offset = curve * z / 8
  wire [8:0]  z_new = div_q;
  wire [12:0] cprod = z_new * cmag;
  wire [9:0]  coff  = cprod[12:3];

  wire signed [11:0] coff_s = curve_neg ? -$signed({2'b0, coff}) : $signed({2'b0, coff});
  wire signed [11:0] term_s = $signed({{2{acc_next[17]}}, acc_next[17:8]});
  wire signed [11:0] center_next = 12'sd320 + coff_s - term_s;

  // Pylons every 32 units of depth, 8 long; headlight falloff by depth
  wire [4:0] post_ph   = z_new[4:0] + odo[7:3];
  wire       post_next = next_road && (post_ph[4:3] == 2'b00);
  wire [1:0] lvl_next  = (z_new < 9'd96) ? 2'd3 : (z_new < 9'd200) ? 2'd2 : 2'd1;

  reg        post_l;
  reg [1:0]  lvl_l;
  reg [11:0] pl_c;     // road centre at the far end of the current pylon
  reg [8:0]  pl_w;     // road half-width at the far end of the current pylon

  always @(posedge clk) begin
    if (~rst_n) begin
      acc    <= 18'd0;
      post_l <= 1'b0;
      lvl_l  <= 2'd0;
      pl_c   <= 12'd320;
      pl_w   <= 9'd0;
    end else if (pix_x == 10'd660) begin   // divider finished at 654
      acc    <= acc_next;
      post_l <= post_next;
      if (post_next && !post_l) begin      // first line of a new pylon
        pl_c  <= center_next;
        pl_w  <= next_dy[8:0];
        lvl_l <= lvl_next;
      end
    end
  end

  // ------------------------------------------------------------------
  // Pixel path: pylons. The two pylons sit at centre +/- w, so instead of
  // measuring the distance to each one we test | |x - centre| - w | once.
  // ------------------------------------------------------------------
  wire signed [11:0] px = $signed({2'b00, pix_x});
  wire signed [11:0] e  = px - $signed(pl_c);
  wire [11:0] ae = e[11] ? (12'd0 - e) : e;                // |x - centre|
  wire signed [11:0] f  = $signed(ae) - $signed({3'b000, pl_w});
  wire [11:0] af = f[11] ? (12'd0 - f) : f;                // distance to a pylon

  wire pylon = post_l && (af <= {8'd0, pl_w[8:5]});

  // ------------------------------------------------------------------
  // Pixel path: car (20x7 sprite at 4x, left half stored and mirrored)
  // 2 bits per pixel: 0 = clear, 1 = yellow, 2 = grey, 3 = tail light
  // ------------------------------------------------------------------
  localparam [9:0] CAR_X = 10'd280;
  localparam [9:0] CAR_Y = 10'd440;

  wire [9:0] sx     = pix_x - CAR_X;
  wire [9:0] sy     = pix_y - CAR_Y;
  wire       in_car = (sx < 10'd80) && (sy < 10'd28);  // wraps when left/above
  wire [4:0] scol   = sx[6:2];
  wire [2:0] srow   = sy[4:2];
  wire [4:0] hcol5  = (scol >= 5'd10) ? (5'd19 - scol) : scol;
  wire [3:0] hcol   = hcol5[3:0];

  reg [19:0] car_row;
  always @(*) begin
    case (srow)
      3'd0: car_row = 20'b00_01_01_01_01_01_01_01_01_01;   // rear wing
      3'd1: car_row = 20'b00_00_01_00_00_00_10_10_10_10;   // struts, window
      3'd2: car_row = 20'b00_01_01_01_01_01_01_01_01_01;
      3'd3: car_row = 20'b01_11_11_11_01_01_01_01_01_01;   // tail lights
      3'd4: car_row = 20'b01_01_01_01_01_01_10_10_10_10;   // diffuser
      3'd5: car_row = 20'b10_10_10_01_01_01_01_01_01_01;   // tyres
      3'd6: car_row = 20'b10_10_10_00_00_00_00_00_00_00;
      default: car_row = 20'd0;
    endcase
  end

  wire [1:0] car_pix = car_row[{4'd9 - hcol, 1'b0} +: 2];
  wire       car     = in_car && (car_pix != 2'd0);

  // ------------------------------------------------------------------
  // Pixel path: HUD
  // ------------------------------------------------------------------
  localparam [9:0] BAR_X = 10'd96;   // time bar: 8 px per second left

  wire tbar = !game_over && (pix_y >= 10'd20) && (pix_y < 10'd32) &&
              (pix_x >= BAR_X) && ((pix_x - BAR_X) < {1'b0, secs, 3'b000});

`ifdef ENABLE_SCORE
  localparam [9:0] SC_X  = 10'd32;   // score, top left
  localparam [9:0] HUD_Y = 10'd16;
  localparam [9:0] BIG_X = 10'd272;  // score at 2x size on the end screen
  localparam [9:0] BIG_Y = 10'd200;

  wire [9:0] rx = pix_x - (game_over ? BIG_X : SC_X);
  wire [9:0] ry = pix_y - (game_over ? BIG_Y : HUD_Y);
  wire in_s = game_over ? ((rx < 10'd96) && (ry < 10'd40))
                        : ((rx < 10'd48) && (ry < 10'd20));

  // Digit renderer: 3x5 font, 16 px per digit (32 px on the end screen)
  wire [1:0] didx = game_over ? rx[6:5] : rx[5:4];
  wire [1:0] dcol = game_over ? rx[4:3] : rx[3:2];
  wire [2:0] drow = game_over ? ry[5:3] : ry[4:2];

  reg [3:0] dval;
  always @(*) begin
    case (didx)
      2'd0:    dval = score[11:8];
      2'd1:    dval = score[7:4];
      default: dval = score[3:0];
    endcase
  end

  reg [14:0] glyph;   // five 3-bit rows, top row first, left pixel = MSB
  always @(*) begin
    case (dval)
      4'd0: glyph = 15'b111_101_101_101_111;
      4'd1: glyph = 15'b010_110_010_010_111;
      4'd2: glyph = 15'b111_001_111_100_111;
      4'd3: glyph = 15'b111_001_111_001_111;
      4'd4: glyph = 15'b101_101_111_001_001;
      4'd5: glyph = 15'b111_100_111_001_111;
      4'd6: glyph = 15'b111_100_111_101_111;
      4'd7: glyph = 15'b111_001_001_001_001;
      4'd8: glyph = 15'b111_101_111_101_111;
      default: glyph = 15'b111_101_111_001_111;
    endcase
  end

  wire [3:0] gidx  = {drow, 1'b0} + {1'b0, drow} + {2'b00, dcol};   // row*3 + col
  wire       digit = in_s && (dcol != 2'd3) && glyph[4'd14 - gidx];
  wire _unused_score = &{rx[9:7], ry[9:6], 1'b0};
`else
  wire digit = 1'b0;
`endif

`ifdef ENABLE_STARS
  // At most one pixel per 8x8 cell of sky, picked by a scrambled bit hash
  wire [5:0] star_h = pix_x[8:3] ^ {pix_y[4], pix_y[7], pix_y[3],
                                    pix_y[6], pix_y[8], pix_y[5]};
  wire star = (pix_y < HORIZON) && (pix_x[2:0] == 3'd5) &&
              (pix_y[2:0] == 3'd3) && (star_h == 6'd37);
`else
  wire star = 1'b0;
`endif

  wire flash = crashing && fc[2];   // pylons flash red during a crash

  always @(posedge clk) begin
    if (~rst_n) begin
      {R, G, B} <= 6'd0;
    end else if (!video_active) begin
      {R, G, B} <= 6'd0;
    end else if (digit) begin
      {R, G, B} <= !game_over ? 6'b11_11_11                              // score
                 : fc[2]      ? {2'd3, 2'd3, 2'd0} : {2'd3, 2'd2, 2'd0}; // pulsing
    end else if (tbar) begin
      {R, G, B} <= (secs < 6'd10) ? {2'd3, 2'd0, 2'd0} : {2'd3, 2'd3, 2'd0};
    end else if (car) begin
      case (car_pix)
        2'd1:    {R, G, B} <= {2'd3, 2'd3, 2'd0};                 // yellow body
        2'd2:    {R, G, B} <= {2'd1, 2'd1, 2'd1};                 // grey glass, tyres
        default: {R, G, B} <= brake ? {2'd3, 2'd0, 2'd0}          // tail lights
                                    : {2'd2, 2'd0, 2'd0};
      endcase
    end else if (pylon) begin
      {R, G, B} <= flash ? {2'd3, 2'd0, 2'd0} : {lvl_l, lvl_l, lvl_l};
    end else if (star) begin
      {R, G, B} <= 6'b11_11_11;
    end else begin
      {R, G, B} <= 6'd0;
    end
  end

  wire _unused_ok = &{ena, ui_in[7:5], uio_in, px_next[9], drift_prod[2:0],
                      cprod[2:0], next_dy[9], post_ph[2:0], hcol5[4],
                      rem_sub[9], 1'b0};

endmodule