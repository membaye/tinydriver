/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * controls module merges the button input pins with the gamepad pmod
 *
 *   ui_in[0] steer left     ui_in[4] pmod latch
 *   ui_in[1] steer right    ui_in[5] pmod clock
 *   ui_in[2] throttle       ui_in[6] pmod data
 *   ui_in[3] brake          ui_in[7] start
 *
 * the pins pass through one ff, and the game only acts on them once per frame
 * in gamelogic's own registers, so those registers are the second
 * synchroniser stage. a button that changes near a clock edge has a full 40 ns
 * cycle to settle before anything depends on it. this kinda gives debouncing
 * for free too, since nothing is sampled more often than 60 hz (but nobody
 * quote me on that)
 *
 * raw is a single ff stage that copies the button pins: every cycle it takes
 * ui_in[7] and ui_in[3:0], so it's always holding what the pins were one clock
 * ago. normally you'd reset a register so it starts at a known value, but here
 * it doesn't really matter. one clock after power up, raw holds real values
 * anyway, and nothing can notice the random garbage before that, for two
 * reasons. one, during reset the game ignores the buttons: gamelogic is busy
 * reloading its reset values every clock, so a button's value has no effect.
 * two, during reset the screen is black: the colour output register is held
 * in reset, so no car is drawn and no garbage brake light can show up. so when
 * reset ends, raw has already been copying the real pins for many clocks and
 * it's correct. a reset branch would just add a wire and a gate to set a value
 * that gets overwritten on the next clock anyway.
 *
 * and once a gamepad frame has been received, the raw pins are ignored
 * entirely. the pmod leaves ui_in[3:0] and ui_in[7] unconnected, and a
 * floating input shouldn't be able to steer the car.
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

  reg [4:0] raw;   // start, brake, accel, right, left

  always @(posedge clk) raw <= {ui_in[7], ui_in[3:0]};        // synchroniser, no reset needed

  wire p_left, p_right, p_accel, p_brake, p_start, present;

  gamepad u_pad (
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
