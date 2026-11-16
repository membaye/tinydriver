/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * controls -- merges the raw button pins with the Gamepad Pmod.
 *
 *   ui_in[0] steer left     ui_in[4] Pmod latch
 *   ui_in[1] steer right    ui_in[5] Pmod clock
 *   ui_in[2] throttle       ui_in[6] Pmod data
 *   ui_in[3] brake          ui_in[7] start
 *
 * The raw pins pass through one flip-flop here.  The game only acts on them
 * once per frame, in game_state's own registers, so those registers are the
 * second synchroniser stage: a button that changes near a clock edge has a
 * full 40 ns cycle to settle before anything depends on it.  (Debounce is
 * free for the same reason: nothing is sampled more often than 60 Hz.)
 *
 * Register without reset: raw.  It is a copy of the pins, one clock old, and
 * needs no other starting value: while the chip is in reset the game ignores
 * the buttons, and no car pixel is on screen to show the brake.
 *
 * Once a gamepad frame has been received the raw pins are ignored entirely.
 * The Pmod leaves ui_in[3:0] and ui_in[7] unconnected, and a floating input
 * must not be able to steer the car.
 */

`default_nettype none

module controls (
    input  wire       clk,
    input  wire       rst_n,
    input  wire [7:0] ui_in,
    output wire       btn_left,
    output wire       btn_right,
    output wire       btn_accel,
    output wire       btn_brake,
    output wire       btn_start
);

  reg [4:0] raw;   // {start, brake, accel, right, left}

  always @(posedge clk) raw <= {ui_in[7], ui_in[3:0]};        // synchroniser: no reset needed

  wire p_left, p_right, p_accel, p_brake, p_start, present;

  gamepad_pmod u_pad (
      .clk       (clk),
      .rst_n     (rst_n),
      .pmod_latch(ui_in[4]),
      .pmod_clk  (ui_in[5]),
      .pmod_data (ui_in[6]),
      .left      (p_left),
      .right     (p_right),
      .accel     (p_accel),
      .brake     (p_brake),
      .start     (p_start),
      .present   (present)
  );

  wire [4:0] raw_en = raw & {5{~present}};

  assign btn_left  = raw_en[0] | p_left;
  assign btn_right = raw_en[1] | p_right;
  assign btn_accel = raw_en[2] | p_accel;
  assign btn_brake = raw_en[3] | p_brake;
  assign btn_start = raw_en[4] | p_start;

endmodule
