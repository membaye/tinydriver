/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * audio module for the tt audio pmod, single bit on uio_out[7]
 *
 * the line counter vc already holds square waves: bit k toggles every 2^k lines,
 * so it's a tone at 31 469 / 2^(k+1) hz. the bits used here:
 * (vc[1] ~7870 hz, vc[2] ~3930, vc[3] ~1970, vc[4] ~980, vc[5] ~490)
 * every sound picks one or a mix of those bits, in the following order of priority:
 *
 *   attract screen -> silent (this also covers the 5 s start lockout after a game)
 *   crash -> vc[2] mixed with vc[1], vc[3] and vc[5] under sec_div[2:0], so the buzz changes every frame
 *   chirp -> for 7 frames after a new game or time extension: 4 frames at ~980 hz, then 3 at ~1970 hz, rising
 *   10 s countdown -> a 0.13 s beep (~980 hz) at the start of each second
 *   else -> silent
 *
 * i did attempt to implement an engine sound that steps with speed to simulate gears,
 * it became very annoying; we will assume an electric car!
 *
 * cheeky optimization, audio_out has no reset branch (chirp_t keeps its own).
 * normally you'd write if (!rst_n) audio_out <= 0, but the game state hears reset
 * a cycle before the audio block would, and its very first move is to switch to the
 * attract screen, which is already silent through if (game_over) audio_out <= 0.
 *
 * so by the time a separate reset would have reached the audio block and told it to
 * go quiet, the attract screen has already said the same thing on that same cycle.
 * the game also stays on the attract screen until someone presses start, so it stays
 * quiet. a reset branch here would only repeat what the game state already said, so
 * dropping it changes nothing.
 */

`default_nettype none

module audio (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       frame_tick,
    input  wire       chirp,       // new game or time extension, valid on frame_tick
    input  wire       game_over,
    input  wire       crashing,
    input  wire [5:0] secs,
    input  wire [5:0] sec_div,
    input  wire [5:1] vc,          // the line counter (bits 5..1 are all it uses)
    output reg        audio_out
);

  // frames of chirp left; 7 on the event, counting down to 0 and stopping.
  // what it subtracts is its own enable which is 1 on a frame tick while it
  // is running, and then 0 otherwise; so it needs no hold mux.
  reg  [2:0] chirp_t;
  wire       chirp_dec = frame_tick && (chirp_t != 3'd0);

  always @(posedge clk) begin
    if (!rst_n)                   chirp_t <= 3'd0;
    else if (frame_tick && chirp) chirp_t <= 3'd7;
    else                          chirp_t <= chirp_t - {2'd0, chirp_dec};
  end

  wire noise      = vc[2] ^ (vc[3] & sec_div[0]) ^ (vc[5] & sec_div[1]) ^ (vc[1] & sec_div[2]);
  wire chirp_tone = chirp_t[2] ? vc[4] : vc[3];                  // 7..4 low, 3..1 high
  wire beep       = (secs < 6'd10) && (sec_div[5:3] == 3'd0);  // first 8 frames of each second

  always @(posedge clk) begin                                    // silent in reset through game_over
    if (game_over)             audio_out <= 1'b0;
    else if (crashing)         audio_out <= noise;
    else if (chirp_t != 3'd0)  audio_out <= chirp_tone;
    else if (beep)             audio_out <= vc[4];
    else                       audio_out <= 1'b0;
  end

endmodule
