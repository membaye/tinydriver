/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * audio -- 1-bit sound on uio_out[7], for the Tiny Tapeout Audio Pmod.
 *
 * There are no oscillators.  The line counter vc already holds square waves:
 * bit k toggles every 2^k lines, so it is a tone at 31 469 / 2^(k+1) Hz
 * (vc[7] ~120 Hz, vc[6] ~250, vc[5] ~490, vc[4] ~980, vc[3] ~1970).  Every
 * sound below picks one of those bits, or a mix of them.  In priority order:
 *
 *   attract screen    silent
 *   crash             noise: vc[2] mixed with vc[1], vc[3] and vc[5] under
 *                     sec_div[2:0], so the buzz changes every frame
 *   chirp             7 frames after a new game or a time extension:
 *                     4 frames of ~980 Hz, then 3 of ~1970 Hz, rising
 *   last 10 seconds   a 0.13 s beep (~980 Hz) at the start of each second
 *   otherwise         silent (an engine note was tried and taken out)
 *
 * The output is registered so the pin never glitches.  It has no reset of
 * its own: reset puts the game on the attract screen on the very clock that
 * this block's reset arrives, and keeps it there, and the attract screen is
 * the silent branch.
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

  // Frames of chirp left: 7 on the event, counting down to 0 and stopping
  // there.  What it subtracts is its own enable -- 1 on a frame tick while it
  // is running, 0 otherwise -- so it needs no hold multiplexer.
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
