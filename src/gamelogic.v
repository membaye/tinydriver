/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * game state module, the core of tiny driver. everything the chip remembers
 * in between frames lives here (66 bits), and it all steps forward on one
 * clock edge per frame (frame_tick, the first clock of vertical blanking)
 *
 *   odo       11  distance travelled, 3 fractional bits; wraps every 256 units
 *   speed      6  0..63, in 1/8 distance units per frame
 *   player_x   9  lateral position across the road, two's complement
 *   curve      5  current bend, two's complement -15..15
 *   lfsr       8  track generator
 *   secs       6  seconds left; doubles as the end screen hold timer
 *   sec_div    6  counts 60 frames; its low bits are the frame sub-counter
 *   crash_t    2  seconds of crash hold remaining
 *   game_over  1
 *   score     12  three bcd digits (ENABLE_SCORE)
 *
 * the game logic/rules, in order of priority:
 *   - game over / power up     -> attract screen: road scrolls, last score pulses,
 *                                 start input accepted once the 5 s hold has passed
 *   - time's up                -> attract screen
 *   - car outside the road     -> stop, recentre the car, and hold 1-2 s (time penalty)
 *   - brake / throttle / coast -> speed -2 per frame / +1 per 2 frames / -1 per 8 frames
 *   - steering  +-(3 + speed[5:4]) per frame, only while moving
 *   - drift     (|curve| * speed[5:3]) >> 3 toward the outside of the bend, so above ~3/4
 *               throttle a sharp bend beats full steering, and the player has to either
 *               brake or let off the gas in corners. this is one of the ways i ramp up difficulty
 *   - the bend eases 1 unit per 4 frames toward the lfsr's target, which
 *     changes every 256 distance units; 1 segment in 4 is a straight. the
 *     target's sharpness grows with distance, a quarter below 100 points,
 *     a half below 200, full from 200 on (arithmetic shifts)
 *   - time extension: +20 seconds each time the score reaches another 200 (200, 400, 600, 800)
 *                     it and a new game raise `chirp` for the audio
 *
 * player_x is bounded: |delta| <= 19 per frame and the crash test fires at
 * |player_x| >= 224, so the 9 bit register can never wrap around
 *
 * no multiplier bigger than 4x3 bits and no signed arithmetic anywhere; signed
 * comparisons use offset binary (flip the sign bit, then compare unsigned)
 *
 * cheeky space optimizations: one adder per counter, and no hold mux. sec_div, secs,
 * speed, curve and the score digits each step by one of a few small constants,
 * so each gets a single adder and the rules just pick what it adds, instead of
 * one adder per rule and a mux after. the addend is zero on every clock that
 * isn't a frame tick, so the adder itself holds the value for the 419 999
 * clocks in between, and these registers need no enable
 *
 * reset has no gates of its own on most of these ffs either. the top level
 * holds frame_tick high for as long as rst_n is low, so reset is just a frame
 * update like any other, and rst_n only steers it down a branch it already
 * has; time's up loads the same attract screen state that reset needs (minus
 * the 5 s hold), and "new game" already clears the score. only the registers
 * with no such branch (curve, odo, lfsr) test rst_n themselves
 *
 * drift_1c, seg_cross and score_cross also have no reset. they're copies,
 * rewritten every clock from registers that are already reset
 */

`default_nettype none

module gamelogic #(
    parameter ENABLE_SCORE = 1
) (
    input  wire        clk,
    input  wire        rst_n,        // low means the frame update loads the power up state
    input  wire        frame_tick,   // one clock per frame, and every clock while rst_n is low
    input  wire        frame_tick_b, // a second copy of frame_tick, for odo, lfsr and score
    input  wire        frame_step,   // one clock per frame, low in reset, steps the counters
    input  wire        btn_left,
    input  wire        btn_right,
    input  wire        btn_accel,
    input  wire        btn_brake,
    input  wire        btn_start,
    output wire [3:0]  odo_phase,    // odo[6:3], slides the kerb and grass bands toward the viewer
    output reg  [8:0]  player_x,
    output wire        curve_neg,
    output wire [3:0]  curve_mag,
    output reg  [5:0]  secs,
    output reg         game_over,
    output wire        crashing,
    output wire        fc2,          // ~4 hz square wave for flashing
    output reg  [11:0] score,
    output reg  [5:0]  sec_div,      // frame counter within the second, for the audio
    output wire        chirp         // a new game or a time extension, valid on frame_tick
);

  reg [10:0] odo;
  reg [5:0]  speed;
  reg [4:0]  curve;
  reg [7:0]  lfsr;
  reg [1:0]  crash_t;

  // ------------------------------------------------------------ timebase
  wire       sec_tick = (sec_div == 6'd59);                     // last frame of the second
  wire [2:0] fc       = sec_div[2:0];                           // frame sub-counter
  assign fc2 = sec_div[2];

  // ------------------------------------------------------------ odometer
  // odo + speed, written as two adders in a row so the two carries the game
  // needs get names. it's still one chain.
  //   carry out of bit 8  : another 64 distance units -> one point
  //   carry out of bit 10 : another 256 units         -> a new track segment
  // nothing needs the distance past 256 units, so odo stops at bit 10 and the
  // segment boundary is just the register wrapping around
  wire [9:0] odo_lo = {1'b0, odo[8:0]}  + {4'd0, speed};         // bit 9 is the carry
  wire [2:0] odo_hi = {1'b0, odo[10:9]} + {2'd0, odo_lo[9]};     // bit 2 is the carry

  assign odo_phase = odo[6:3];                                  // 8 units per band step

  // both carries are registered every clock. odo and speed only change on
  // frame_tick, so the copies are always up to date when the next frame_tick
  // reads them, and the 11 bit carry chain isn't sitting in front of the lfsr
  // and bcd score enables in the same clock
  reg seg_cross, score_cross;
  always @(posedge clk) begin                                   // datapath only, no reset needed
    seg_cross   <= odo_hi[2];                                   // every 256 units
    score_cross <= odo_lo[9];                                   // every 64 units
  end

  // ------------------------------------------------------------- track
  // galois lfsr, shoutout https://www.moria.us/articles/demystifying-the-lfsr/
  // taps x^8+x^6+x^5+x^4+1, period 255. bend -16 is excluded so |curve|
  // always fits in four bits. the bend is scaled by the hundreds digit of the
  // score so the road gets harder as you go; an arithmetic shift right by 2
  // below 100 points (-4..3), by 1 below 200 (-8..7), and none from 200 on
  // (-15..15). constant shifts are just wiring, so the ramp is only a mux
  wire [4:0] bend_full    = (lfsr[4:0] == 5'b10000) ? 5'b10001 : lfsr[4:0];
  wire [4:0] bend         = (score[11:8] == 4'd0) ? {{2{bend_full[4]}}, bend_full[4:2]} :
                            (score[11:8] == 4'd1) ? {bend_full[4], bend_full[4:1]} : bend_full;
  wire [4:0] curve_target = (lfsr[7:6] == 2'b00) ? 5'd0 : bend;
  wire [7:0] lfsr_step    = lfsr[0] ? ({1'b0, lfsr[7:1]} ^ 8'hB8)
                                    : {1'b0, lfsr[7:1]};

  // the bend eases one unit toward its target every fourth frame. +1 is 00001
  // and -1 is 11111, so the step is the direction bit copied into the top four
  // addend bits, and one adder goes both ways
  wire       curve_gt   = ({~curve[4], curve[3:0]} >                       // offset binary,
                           {~curve_target[4], curve_target[3:0]});         // curve is above its target
  wire       ease       = frame_step && (fc[1:0] == 2'b00)                 // every 4th frame ...
                                     && (curve != curve_target);           // ... until it arrives
  wire [4:0] curve_step = {{4{ease && curve_gt}}, ease};                   // -1 if above, else +1, 0 if not easing

  assign curve_neg = curve[4];
  assign curve_mag = curve[4] ? (4'd0 - curve[3:0]) : curve[3:0];

  // --------------------------------------------------------------- car
  // |player_x| >= 224  <=>  player_x[8:5] is 0111 (224..255) or 1000 (-256..-225)
  wire hit = (player_x[8] ^ player_x[7]) & ~(player_x[7] ^ player_x[6])
                                         & ~(player_x[6] ^ player_x[5]);

  assign crashing = (crash_t != 2'd0);
  wire moving     = (speed != 6'd0);

  // brake, throttle and coasting all go through one adder, the rules only
  // pick what it adds. the pedals work while a game is on and the car isn't
  // held in a crash; otherwise, and between frames, the adder adds 0.
  // (a crash, the end of the game and a new game load speed directly)
  wire       drive      = frame_step && !game_over && !crashing;
  wire [5:0] speed_step =
      !drive    ? 6'd0
    : btn_brake ? ((speed[5:1] != 5'd0) ? 6'b111110                 // -2 per frame ...
                                        : {6{speed[0]}})            // ... or the last 1, down to 0
    : btn_accel ? {5'd0, fc[0] && (speed != 6'd63)}                 // +1 every other frame, up to 63
    :             {6{(fc == 3'd0) && moving}};                      // -1 every eighth frame, down to 0

  // -------------------------------------------------- steering and drift
  // player_x moves by the steering (toward the held button) plus the drift
  // (toward the outside of the bend), and either can be negative. two's
  // complement negation is "invert, then add 1". good optimization here, only
  // the invert is done at this point, and each +1 rides into an adder on a carry
  // input that was sitting free:
  //
  //   steer_1c = steer or ~steer   (~steer = -steer - 1, so 1 is owed when steering left)
  //   drift_1c = drift or ~drift   (~drift = -drift - 1, so 1 is owed when the bend is positive)
  //
  // so there's no incrementer anywhere between the buttons and player_x
  wire [2:0] steer     = 3'd3 + {1'b0, speed[5:4]};               // 3..6
  wire       steer_on  = (btn_left ^ btn_right) & moving;         // exactly one button, and moving
  wire       steer_neg = steer_on & btn_left;                     // left is negative
  wire [5:0] steer_1c  = {{3{steer_neg}},                         // sign extension
                          (steer ^ {3{steer_neg}}) & {3{steer_on}}};   // +steer, ~steer, or 0

  wire [6:0] drift_prod = {3'd0, curve_mag} * {4'd0, speed[5:3]}; // 0..105, drift is its top four bits, 0..13
  wire       drift_neg  = !curve_neg;                             // a positive bend pushes toward -x

  // curve and speed only change on frame_tick, so a copy of the drift
  // registered every clock is always up to date when the next frame_tick
  // reads it. it's exact, and it takes the negate and multiply off the clock
  // period. the copy is stored already inverted where it needs to be, with its
  // sign as a fifth bit. the sign is just drift_neg, but drift_neg is the
  // curve's sign bit behind an inverter, and that bit has the whole line
  // engine to drive; read directly, the sign reached the adder below through
  // two fan-out buffers, which was the slowest path on the chip (2.4 ns to
  // spare). one ff puts it right next to the bits it belongs to
  reg [4:0] drift_1c;                                             // {sign, drift or ~drift}
  always @(posedge clk)                                           // datapath only, no reset needed
    drift_1c <= {drift_neg, drift_prod[6:3] ^ {4{drift_neg}}};

  wire [5:0] delta   = steer_1c + {drift_1c[4], drift_1c}         // steering + drift, -20..19 ...
                     + {5'd0, drift_1c[4]};                       // ... + the 1 the drift owes
  wire [8:0] px_next = player_x + {{3{delta[5]}}, delta}          // sign extended to nine bits ...
                     + {8'd0, steer_neg};                         // ... + the 1 the steering owes

  // ------------------------------------------------------------- score
  // the digits are bcd, so they never go past 9, and 9 is the only value they
  // take with bits 3 and 0 both set, so two bits decide "is this digit 9"
  wire u9 = score[3]  & score[0];                               // units    == 9
  wire t9 = score[7]  & score[4];                               // tens     == 9
  wire h9 = score[11] & score[8];                               // hundreds == 9

  // -------------------------------------------------------- frame update
  // attract mode is the game over state: the road keeps scrolling at
  // ATTRACT_SPEED with the car centred and the last score pulsing. start is
  // accepted once the 5 s hold runs out. the chip powers up here
  localparam [5:0] ATTRACT_SPEED = 6'd24;

  wire secs_zero = (secs == 6'd0);
  wire playing   = !game_over && !secs_zero;
  wire new_game  = rst_n && game_over && secs_zero && btn_start;
  wire scoring   = (ENABLE_SCORE != 0) && playing && score_cross;   // +1 point per 64 units

  // time extension: the score is about to reach another 200 (199 -> 200,
  // 399, 599, 799), i.e. x99 with an odd hundreds digit that isn't 9. for a
  // bcd digit, "odd and not 9" is just bit 0 set and bit 3 clear
  wire ext = scoring && u9 && t9 && score[8] && !score[11];

  // the score counts in bcd, one digit at a time. each digit's "add one" is
  // its adder's carry input, so a digit that isn't being stepped adds 0 and
  // holds, and a 9 that's stepped goes to 0 and steps the digit above. at 999 nothing steps
  wire inc_u = frame_tick_b && scoring && !(u9 && t9 && h9);    // units    + 1, one more point
  wire inc_t = inc_u && u9;                                     // tens     + 1, the units wrap
  wire inc_h = inc_t && t9;                                     // hundreds + 1, the tens wrap too

  // secs has one adder. the second ticking is -1, an extension is +20, or +19
  // if the second ticks on the same frame. no cap is needed: 200 points take
  // at least 27 s even at top speed, so secs is at most 33 at the first
  // extension and never more than 53 after any of them
  wire       secs_dec  = frame_step && sec_tick && !secs_zero;  // the countdown stops at 0
  wire       secs_ext  = frame_step && ext;
  wire [5:0] secs_step = secs_ext ? {3'b010, !secs_dec, secs_dec, secs_dec}   // +20 (010100) or +19 (010011)
                                  : {6{secs_dec}};                           // -1 (111111) or 0

  assign chirp = new_game | ext;

  always @(posedge clk) begin
    // the counters: stepped every clock, by zero unless it's a frame tick. they
    // take the strobe from frame_step, which is low in reset, since every one
    // of them is loaded outright in reset (below) and the step doesn't count
    sec_div <= (frame_step && sec_tick) ? 6'd0                  // 59 -> 0
                                        : sec_div + {5'd0, frame_step};
    secs    <= secs  + secs_step;
    speed   <= speed + speed_step;
    curve   <= curve + curve_step;
    if (!rst_n) curve <= 5'd0;                              // nothing below loads curve, so it gets its own reset

    // the rules that load a register outright, and the registers that aren't
    // counters. a later assignment wins, so these override the steps above
    if (frame_tick) begin
      if (rst_n && game_over) begin                         // attract screen, only start does anything
        if (new_game) begin                                 // new game
          speed     <= 6'd0;
          player_x  <= 9'd0;
          secs      <= 6'd60;
          sec_div   <= 6'd0;
          game_over <= 1'b0;
        end

      end else if (!rst_n || secs_zero) begin               // reset, or time's up, to the attract screen
        game_over <= 1'b1;
        speed     <= ATTRACT_SPEED;
        player_x  <= 9'd0;
        crash_t   <= 2'd0;
        secs      <= rst_n ? 6'd5 : 6'd0;                   // start locked out 5 s after a game, not after reset
        sec_div   <= 6'd0;

      end else if (hit) begin                               // playing, crash
        speed    <= 6'd0;
        player_x <= 9'd0;
        crash_t  <= 2'd2;

      end else begin                                        // playing
        player_x <= px_next;
        if (crashing && sec_tick) crash_t <= crash_t - 2'd1;   // crash hold, 1-2 s, counted in seconds
      end
    end
  end

  // odo, lfsr and score get their own block and their own copy of the frame
  // strobe (frame_tick_b, high on the same clocks as frame_tick), so neither
  // strobe has to drive all ~70 ffs of this module. the first ci run of the
  // colour build showed why: one net that wide picked up a chain of five
  // delay cell buffers from the resizer
  always @(posedge clk) begin
    // the road moves in every state, so the track keeps scrolling on the
    // attract screen. (odo keeps its enable, because the registered carries
    // above need the sum with speed on every clock, not with zero)
    if (frame_tick_b) odo <= {odo_hi[1:0], odo_lo[8:0]};

    // the lfsr is never reloaded after reset, so every game gets a different road
    if (frame_tick_b && seg_cross) lfsr <= lfsr_step;       // new segment

    score[3:0]  <= inc_t ? 4'd0 : score[3:0]  + {3'd0, inc_u};   // 9 -> 0, or + 1, or + 0
    score[7:4]  <= inc_h ? 4'd0 : score[7:4]  + {3'd0, inc_t};
    score[11:8] <=                score[11:8] + {3'd0, inc_h};   // never stepped at 9
    if (frame_tick_b && (new_game || !rst_n)) score <= 12'd0;    // frame_tick_b is high all through reset

    if (!rst_n) begin
      odo  <= 11'd0;
      lfsr <= 8'hE1;                                        // not 0, the one state a galois lfsr can never leave
    end
  end

  wire _unused_ok = &{drift_prod[2:0], 1'b0};

  // note for review later on; drift_1c, seg_cross and score_cross are one clock behind
  // the state they're computed from. i think this is safe because a frame_tick that
  // changes that state is never followed by another on the next clock (once
  // per 420 000 on the chip, once per 2 in the fastest test). the exception is
  // reset, when frame_tick is high every clock, but reset loads constants and
  // reads none of the three. hoping this doesnt break anything

endmodule
