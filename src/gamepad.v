/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * gamepad pmod module, the receiver for the tiny tapeout gamepad pmod (snes pad)
 *
 * the pmod's microcontroller polls the controller and re-sends the 12 button
 * bits over a three wire serial link, the same way as the official
 * gamepad_pmod_driver / gamepad_pmod_decoder:
 *
 *   pmod_clk   -> one rising edge per bit, data is sampled on it
 *   pmod_data  -> button bits, first bit first, active high (1 = pressed)
 *   pmod_latch -> a rising edge marks the end of a frame
 *
 * bit order within a 12 bit group (snes report order):
 *   0 b, 1 y, 2 select, 3 start, 4 up, 5 down, 6 left, 7 right, 8 a, 9 x, 10 l, 11 r
 *
 * a group of all ones means "no controller connected" (the decoder's
 * convention), so it's reported as nothing pressed.
 *
 * the pmod sends 24 bits per latch (second controller first), so a bit counter
 * that wraps every 12 leaves the first controller's group sitting in the
 * shadow registers when the latch arrives. only the five buttons the game uses
 * are kept: accel = b | up, brake = y | down, left, right, start. the outputs
 * only change on a latch edge, and only if a whole number of groups came in,
 * so the game never sees a half received frame.
 *
 * lock in: nothing is committed until a latch edge has been followed by a
 * clock edge ("present") and then a second latch. static levels on unconnected
 * pins make at most one edge each after reset, so a missing pmod can never
 * register a press, and the raw buttons stay in control.
 *
 * s_data, idx, the shadow registers and all1 have no reset, since each is
 * written before anything made from it's committed. same for latch_q and
 * clk_q, the edge detectors' memory: an edge needs the synchroniser's second
 * stage to be 1, and that stage is reset, so they've followed it to 0 before
 * it can be.
 */

`default_nettype none

module gamepad #(
    parameter ACTIVE_LOW = 0    // 0 means 1 on the wire is pressed (tiny tapeout gamepad pmod)
) (
    input  wire clk,
    input  wire rst_n,
    input  wire pmod_latch,
    input  wire pmod_clk,
    input  wire pmod_data,
    output reg  left,
    output reg  right,
    output reg  accel,
    output reg  brake,
    output reg  start,
    output reg  present       // the pmod is sending frames
);

  // two stage synchronisers on the two edge detected lines. the data line is
  // sampled when the clock edge is detected, two clocks after it arrived.
  reg [1:0] s_latch, s_clk;
  reg       s_data;
  reg       latch_q, clk_q;

  always @(posedge clk) begin
    if (!rst_n) begin
      s_latch <= 2'b00;
      s_clk   <= 2'b00;
    end else begin
      s_latch <= {s_latch[0], pmod_latch};
      s_clk   <= {s_clk[0], pmod_clk};
    end
  end

  always @(posedge clk) begin                                // no reset needed (see the header)
    latch_q <= s_latch[1];
    clk_q   <= s_clk[1];
    s_data  <= pmod_data;
  end

  wire latch_rise = s_latch[1] & ~latch_q;
  wire clk_rise   = s_clk[1] & ~clk_q;
  wire bit_in     = (ACTIVE_LOW != 0) ? ~s_data : s_data;

  // bit index within the current 12 bit group. it counts the clock edges
  // themselves: adding clk_rise is +1 on an edge and a hold otherwise.
  reg [3:0] idx;

  always @(posedge clk) begin
    if (latch_rise || (clk_rise && (idx == 4'd11))) idx <= 4'd0;   // new frame, or new group
    else                                            idx <= idx + {3'd0, clk_rise};
  end

  // shadow copy of the group being received, and "every bit so far was 1".
  reg sh_accel, sh_brake, sh_left, sh_right, sh_start;
  reg all1;

  always @(posedge clk) begin
    if (clk_rise) begin
      all1 <= (idx == 4'd0) ? s_data : (all1 & s_data);   // wire level
      case (idx)
        4'd0:    sh_accel <= bit_in;               // b
        4'd1:    sh_brake <= bit_in;               // y
        4'd3:    sh_start <= bit_in;               // start
        4'd4:    sh_accel <= sh_accel | bit_in;    // up
        4'd5:    sh_brake <= sh_brake | bit_in;    // down
        4'd6:    sh_left  <= bit_in;               // left
        4'd7:    sh_right <= bit_in;               // right
        default: ;                                 // select, a, x, l, r unused
      endcase
    end
  end

  // armed means a latch edge has been seen, present means a clock edge followed it.
  reg  armed;
  wire commit = latch_rise & present & (idx == 4'd0);
  wire keep   = ~all1;                             // all ones means no controller

  always @(posedge clk) begin
    if (!rst_n) begin
      armed   <= 1'b0;
      present <= 1'b0;
      left    <= 1'b0;
      right   <= 1'b0;
      accel   <= 1'b0;
      brake   <= 1'b0;
      start   <= 1'b0;
    end else begin
      if (latch_rise)       armed   <= 1'b1;
      if (clk_rise & armed) present <= 1'b1;
      if (commit) begin
        accel <= sh_accel & keep;
        brake <= sh_brake & keep;
        left  <= sh_left  & keep;
        right <= sh_right & keep;
        start <= sh_start & keep;
      end
    end
  end

endmodule
