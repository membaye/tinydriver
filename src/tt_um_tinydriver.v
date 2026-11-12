/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * tt_um_tinydriver -- top level.
 *
 * Tiny Driver: a pseudo-3D night-driving game on one GF180 tile, driving a
 * VGA monitor through the TinyVGA Pmod.  No framebuffer: every pixel is
 * derived from ~70 bits of game state the moment the monitor asks for it.
 *
 * The design is a single 25.175 MHz clock domain organised as three groups
 * of logic that update at three rates:
 *
 *   game_state   once per frame   (vertical blanking,  ~36 000 idle clocks)
 *   line_engine  once per line    (horizontal blanking,    160 idle clocks)
 *   renderer     every clock      (visible region, comparisons only)
 *
 * Data flows strictly downward (frame -> line -> pixel); there is no
 * feedback, no handshaking and no second clock.
 *
 * Pin map (TinyVGA Pmod on uo_out, Tiny Tapeout Gamepad Pmod on ui_in[6:4]):
 *
 *   ui_in[0] STEER_L   ui_in[4] PMOD_LATCH   uo_out[0] R1   uo_out[4] R0
 *   ui_in[1] STEER_R   ui_in[5] PMOD_CLK     uo_out[1] G1   uo_out[5] G0
 *   ui_in[2] THROTTLE  ui_in[6] PMOD_DATA    uo_out[2] B1   uo_out[6] B0
 *   ui_in[3] BRAKE     ui_in[7] START        uo_out[3] VSYNC uo_out[7] HSYNC
 *
 * Reset is synchronous and active low.  Registers that hold game or control
 * state are reset; pure datapath registers that are always loaded before
 * they are read are not (see each module header), which saves one gate per
 * flip-flop on a tile where every gate counts.
 */

`default_nettype none

module tt_um_tinydriver (
    input  wire [7:0] ui_in,    // dedicated inputs
    output wire [7:0] uo_out,   // dedicated outputs
    input  wire [7:0] uio_in,   // bidirectional: unused
    output wire [7:0] uio_out,  // bidirectional: unused, driven 0
    output wire [7:0] uio_oe,   // bidirectional: all inputs
    input  wire       ena,      // 1 while the design is selected (unused)
    input  wire       clk,      // 25.175 MHz
    input  wire       rst_n     // synchronous reset, active low
);

  // Feature switches: set one to 0 to remove that feature and its logic if
  // the tile is short of area.  Everything else is unaffected.
  localparam ENABLE_SCORE = 1;
  localparam ENABLE_STARS = 1;
  localparam ENABLE_GOOSE = 1;   // 0 removes the goose constellation and its logic

  assign uio_out = 8'd0;
  assign uio_oe  = 8'd0;

  // ---------------------------------------------------------------- timing
  wire [9:0] pix_x, pix_y;
  wire       hsync, vsync, active;

  vga_timing u_vga (
      .clk   (clk),
      .rst_n (rst_n),
      .hc    (pix_x),
      .vc    (pix_y),
      .hsync (hsync),
      .vsync (vsync),
      .active(active)
  );

  // First clock of vertical blanking: the whole game advances here.
  wire frame_tick = (pix_y == 10'd480) && (pix_x == 10'd0);

  // -------------------------------------------------------------- controls
  wire btn_left, btn_right, btn_accel, btn_brake, btn_start;

  controls u_ctl (
      .clk      (clk),
      .rst_n    (rst_n),
      .ui_in    (ui_in),
      .btn_left (btn_left),
      .btn_right(btn_right),
      .btn_accel(btn_accel),
      .btn_brake(btn_brake),
      .btn_start(btn_start)
  );

  // ------------------------------------------------------------ frame path
  wire [11:0] odo;
  wire [8:0]  player_x;
  wire        curve_neg;
  wire [3:0]  curve_mag;
  wire [5:0]  secs;
  wire        game_over, crashing, fc2;
  wire [11:0] score;

  game_state #(
      .ENABLE_SCORE(ENABLE_SCORE)
  ) u_game (
      .clk       (clk),
      .rst_n     (rst_n),
      .frame_tick(frame_tick),
      .btn_left  (btn_left),
      .btn_right (btn_right),
      .btn_accel (btn_accel),
      .btn_brake (btn_brake),
      .btn_start (btn_start),
      .odo       (odo),
      .player_x  (player_x),
      .curve_neg (curve_neg),
      .curve_mag (curve_mag),
      .secs      (secs),
      .game_over (game_over),
      .crashing  (crashing),
      .fc2       (fc2),
      .score     (score)
  );

  // ------------------------------------------------------------- line path
  wire [11:0] pl_c;
  wire [8:0]  pl_w;
  wire        post_l;
  wire [1:0]  lvl;

  line_engine u_line (
      .clk      (clk),
      .rst_n    (rst_n),
      .pix_x    (pix_x),
      .pix_y    (pix_y),
      .player_x (player_x),
      .curve_neg(curve_neg),
      .curve_mag(curve_mag),
      .odo_phase(odo[7:3]),
      .pl_c     (pl_c),
      .pl_w     (pl_w),
      .post_l   (post_l),
      .lvl      (lvl)
  );

  // ------------------------------------------------------------ pixel path
  wire [5:0] rgb;   // {R1,R0,G1,G0,B1,B0}

  renderer #(
      .ENABLE_SCORE(ENABLE_SCORE),
      .ENABLE_STARS(ENABLE_STARS),
      .ENABLE_GOOSE(ENABLE_GOOSE)
  ) u_px (
      .clk      (clk),
      .rst_n    (rst_n),
      .pix_x    (pix_x),
      .pix_y    (pix_y),
      .active   (active),
      .pl_c     (pl_c),
      .pl_w     (pl_w),
      .post_l   (post_l),
      .lvl      (lvl),
      .game_over(game_over),
      .crashing (crashing),
      .braking  (btn_brake),   // tail lights follow the (synchronised) brake button directly
      .fc2      (fc2),
      .secs     (secs),
      .score    (score),
      .rgb      (rgb)
  );

  // TinyVGA Pmod order: {hsync, B0, G0, R0, vsync, B1, G1, R1}
  assign uo_out = {hsync, rgb[0], rgb[2], rgb[4], vsync, rgb[1], rgb[3], rgb[5]};

  wire _unused_ok = &{ena, uio_in, odo[11:8], odo[2:0], 1'b0};

endmodule
