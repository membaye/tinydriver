/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * game_state -- the frame-rate engine.  Everything the chip remembers
 * between frames lives here, and it all advances on one clock edge per
 * frame (frame_tick, the first clock of vertical blanking).
 *
 *   odo       12  distance travelled, 3 fractional bits
 *   speed      6  0..63, in 1/8 distance units per frame
 *   player_x   9  lateral position across the road, two's complement
 *   curve      5  current bend, two's complement -15..15
 *   lfsr       8  track generator
 *   secs       6  seconds left; doubles as the end-screen hold timer
 *   sec_div    6  counts 60 frames; its low bits are the frame sub-counter
 *   crash_t    2  seconds of crash hold remaining
 *   game_over  1
 *   score     12  three BCD digits (ENABLE_SCORE)
 *
 * The rules, in priority order:
 *   - game over / power-up     -> attract: road scrolls, last score pulses,
 *                                 START accepted once the 5 s hold has expired
 *   - time's up                -> attract
 *   - car outside the road     -> stop, recentre, hold 1-2 s
 *   - brake / throttle / coast -> speed -2 per frame / +1 per 2 frames / -1 per 8 frames
 *   - steering  +-(3 + speed[5:4]) per frame, only while moving
 *   - drift     (|curve| * speed[5:3]) >> 3 toward the outside of the bend,
 *               so above ~3/4 throttle a sharp bend beats full steering and
 *               the player has to brake for corners
 *   - the bend eases 1 unit per 4 frames toward the LFSR's target, which
 *     changes every 256 distance units; 1 segment in 4 is a straight.  The
 *     target's sharpness grows with distance: a quarter below 100 points,
 *     a half below 200, full from 200 on (arithmetic shifts)
 *   - time extension: +20 s each time the score passes an even hundred
 *     (200, 400, 600, 800); it and a new game raise `chirp` for the audio
 *
 * player_x is bounded: |delta| <= 19 per frame and the crash test fires at
 * |player_x| >= 224, so the 9-bit register can never wrap.
 *
 * No multiplier larger than 4x3 bits and no signed arithmetic: signed
 * comparisons use offset-binary (flip the sign bit, compare unsigned).
 */

`default_nettype none

module game_state #(
    parameter ENABLE_SCORE = 1
) (
    input  wire        clk,
    input  wire        rst_n,       // reset for the control state
    input  wire        rst_b,       // active high, same timing: reset for odo, lfsr, score
    input  wire        frame_tick,
    input  wire        frame_tick_b, // a second copy of frame_tick, for odo, lfsr and score
    input  wire        btn_left,
    input  wire        btn_right,
    input  wire        btn_accel,
    input  wire        btn_brake,
    input  wire        btn_start,
    output reg  [11:0] odo,
    output reg  [8:0]  player_x,
    output wire        curve_neg,
    output wire [3:0]  curve_mag,
    output reg  [5:0]  secs,
    output reg         game_over,
    output wire        crashing,
    output wire        fc2,         // ~4 Hz square wave for flashing
    output reg  [11:0] score,
    output reg  [5:0]  sec_div,     // frame counter within the second, for the audio
    output wire        chirp        // a new game or a time extension, valid on frame_tick
);

  reg [5:0] speed;
  reg [4:0] curve;
  reg [7:0] lfsr;
  reg [1:0] crash_t;

  // ------------------------------------------------------------ timebase
  wire       sec_tick = (sec_div == 6'd59);
  wire [2:0] fc       = sec_div[2:0];
  assign fc2 = sec_div[2];

  wire [11:0] odo_next = odo + {6'd0, speed};

  // Whether this frame's step crosses a segment (bit 11, every 256 distance
  // units) or score (bit 9, every 64 units) boundary.  Registered every clock for the same reason as drift below:
  // odo and speed only change on frame_tick, so the copy is always current
  // when it is used, and the 12-bit add no longer feeds the LFSR and BCD
  // score enables in the same clock.
  reg seg_cross, score_cross;
  always @(posedge clk) begin                                   // datapath only: no reset needed
    seg_cross   <= odo_next[11] ^ odo[11];                        // every 256 units
    score_cross <= odo_next[9]  ^ odo[9];
  end

  // ------------------------------------------------------------- track
  // Galois LFSR, taps x^8+x^6+x^5+x^4+1, period 255.  Bend -16 is excluded
  // so |curve| always fits in four bits.  The bend is scaled by the hundreds
  // digit of the score so the road gets harder as you go: an arithmetic
  // shift right by 2 below 100 points (-4..3), by 1 below 200 (-8..7), none
  // from 200 on (-15..15).  Constant shifts are wiring: the ramp is a mux.
  wire [4:0] bend_full    = (lfsr[4:0] == 5'b10000) ? 5'b10001 : lfsr[4:0];
  wire [4:0] bend         = (score[11:8] == 4'd0) ? {{2{bend_full[4]}}, bend_full[4:2]} :
                            (score[11:8] == 4'd1) ? {bend_full[4], bend_full[4:1]} : bend_full;
  wire [4:0] curve_target = (lfsr[7:6] == 2'b00) ? 5'd0 : bend;
  wire [7:0] lfsr_step    = lfsr[0] ? ({1'b0, lfsr[7:1]} ^ 8'hB8)
                                    : {1'b0, lfsr[7:1]};

  wire [4:0] cv_ob    = {~curve[4], curve[3:0]};          // offset binary
  wire [4:0] ct_ob    = {~curve_target[4], curve_target[3:0]};
  wire [5:0] cdiff    = {1'b0, ct_ob} - {1'b0, cv_ob};          // target - curve
  wire       curve_gt = cdiff[5];                                // negative: curve is above target
  wire       curve_lt = !cdiff[5] && (cdiff[4:0] != 5'd0);       // positive: curve is below target

  assign curve_neg = curve[4];
  assign curve_mag = curve[4] ? (4'd0 - curve[3:0]) : curve[3:0];

  // --------------------------------------------------------------- car
  // |player_x| >= 224  <=>  player_x[8:5] is 0111 (224..255) or 1000 (-256..-225)
  wire hit = (player_x[8] ^ player_x[7]) & ~(player_x[7] ^ player_x[6])
                                         & ~(player_x[6] ^ player_x[5]);

  assign crashing = (crash_t != 2'd0);
  wire moving     = (speed != 6'd0);

  wire [2:0] steer      = 3'd3 + {1'b0, speed[5:4]};           // 3..6
  wire [6:0] drift_prod = {3'd0, curve_mag} * {4'd0, speed[5:3]};

  // curve and speed change only on frame_tick, so a copy of the product
  // registered every clock is always current when the next frame_tick reads
  // it -- exact, and it takes the negate-and-multiply off the clock period.
  // The sign (toward the outside of the bend) is folded into the copy too,
  // so the 6-bit negation is off the clock period as well.
  wire [5:0] drift_nx = {2'd0, drift_prod[6:3]};                // 0..13
  reg  [5:0] drift_s;                                           // signed, -13..13
  always @(posedge clk)                                         // datapath only: no reset needed
    drift_s <= curve_neg ? drift_nx : (6'd0 - drift_nx);

  wire       steer_on = (btn_left ^ btn_right) & moving;
  wire [5:0] steer_s  = !steer_on ? 6'd0
                      : btn_right ? {3'd0, steer}
                                  : (6'd0 - {3'd0, steer});
  wire [5:0] delta    = steer_s + drift_s;                      // -19..19
  wire [8:0] px_next  = player_x + {{3{delta[5]}}, delta};

  // ------------------------------------------------------------- score
  wire [11:0] score_inc =
      (score[3:0]  != 4'd9) ? {score[11:4], score[3:0] + 4'd1} :
      (score[7:4]  != 4'd9) ? {score[11:8], score[7:4] + 4'd1, 4'd0} :
      (score[11:8] != 4'd9) ? {score[11:8] + 4'd1, 8'd0} : 12'h999;

  // -------------------------------------------------------- frame update
  // Attract mode is the game-over state: the road keeps scrolling at
  // ATTRACT_SPEED with the car centred and the last score pulsing.  START is
  // accepted once the 5 s hold has run out.  The chip powers up in it.
  localparam [5:0] ATTRACT_SPEED = 6'd24;

  wire secs_zero = (secs == 6'd0);
  wire playing   = !game_over && !secs_zero;
  wire new_game  = game_over && secs_zero && btn_start;

  // Time extension: the score is about to pass an even hundred (199 -> 200,
  // 399, 599, 799): x99 with an odd hundreds digit, not 999.
  wire ext = (ENABLE_SCORE != 0) && playing && score_cross
          && (score[7:0] == 8'h99) && score[8] && (score[11:8] != 4'h9);
  // +20, or +19 when the second also ticks: one adder.  No cap is needed:
  // 200 points take at least 27 s even at top speed, so secs is at most 33
  // at the first extension and never more than 53 after any of them.
  wire [5:0] secs_ext = secs + {3'b010, !sec_tick, sec_tick, sec_tick};

  assign chirp = new_game | ext;

  always @(posedge clk) begin
    if (!rst_n) begin
      speed     <= ATTRACT_SPEED;
      player_x  <= 9'd0;
      curve     <= 5'd0;
      secs      <= 6'd0;
      sec_div   <= 6'd0;
      crash_t   <= 2'd0;
      game_over <= 1'b1;
    end else if (frame_tick) begin
      sec_div <= sec_tick ? 6'd0 : sec_div + 6'd1;
      if (ext)                         secs <= secs_ext;
      else if (sec_tick && !secs_zero) secs <= secs - 6'd1;

      if (fc[1:0] == 2'b00) begin                   // the bend eases 1 unit per 4 frames
        if (curve_lt)      curve <= curve + 5'd1;
        else if (curve_gt) curve <= curve - 5'd1;
      end

      if (game_over) begin
        if (new_game) begin                         // new game
          speed     <= 6'd0;
          player_x  <= 9'd0;
          secs      <= 6'd60;
          sec_div   <= 6'd0;
          game_over <= 1'b0;
        end

      end else if (secs_zero) begin                 // time's up: attract, START locked out 5 s
        game_over <= 1'b1;
        speed     <= ATTRACT_SPEED;
        player_x  <= 9'd0;
        crash_t   <= 2'd0;
        secs      <= 6'd5;
        sec_div   <= 6'd0;

      end else if (hit) begin                       // playing: crash
        speed    <= 6'd0;
        player_x <= 9'd0;
        crash_t  <= 2'd2;

      end else begin                                // playing
        player_x <= px_next;
        if (crashing) begin
          if (sec_tick) crash_t <= crash_t - 2'd1;
        end else if (btn_brake) begin
          speed <= (speed > 6'd2) ? speed - 6'd2 : 6'd0;
        end else if (btn_accel) begin
          if (fc[0] && (speed != 6'd63)) speed <= speed + 6'd1;
        end else if ((fc == 3'd0) && moving) begin
          speed <= speed - 6'd1;
        end
      end
    end
  end

  // odo, lfsr and score have their own block, their own copy of the reset
  // (rst_b, asserted on exactly the same clocks as !rst_n) and their own copy
  // of the frame strobe (frame_tick_b, high on the same clocks as frame_tick).
  // The first CI run of the colour build showed why: while they shared the
  // block above, rst_n gated their updates too, so it fanned out to every
  // flip-flop here and the resizer chained five delay-cell buffers onto it.
  always @(posedge clk) begin
    if (rst_b) begin
      odo   <= 12'd0;
      lfsr  <= 8'hE1;
      score <= 12'd0;
    end else if (frame_tick_b) begin
      // The road advances in every state, so the track keeps moving on the
      // attract screen.  The LFSR never resets, so every game is different.
      odo <= odo_next;
      if (seg_cross) lfsr <= lfsr_step;                                          // new segment
      if (new_game)                                          score <= 12'd0;
      else if ((ENABLE_SCORE != 0) && playing && score_cross) score <= score_inc;  // +1 per 64 units
    end
  end

  wire _unused_ok = &{drift_prod[2:0], 1'b0};

  // Note for review: drift_s, seg_cross and score_cross are one clock behind
  // the state they are computed from.  That is safe because frame_tick is
  // never on two consecutive clocks (once per 420 000 in the chip; once per
  // 2 in the fastest test), so it never sees a stale copy.

endmodule
