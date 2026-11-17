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
 * Reset is active low, and synchronous everywhere except the two video
 * counters (see vga_timing.v).  Registers that hold game or control state
 * are reset; pure datapath registers that are always loaded before
 * they are read are not (see each module header), which saves one gate per
 * flip-flop on a tile where every gate counts.  Neither are registers whose
 * input is already at its reset value for as long as the chip is in reset
 * (the two syncs, the audio pin).  Most of the game state gets its reset for
 * nothing: the frame strobes are held high during reset, and the frame
 * update already has a branch that loads the power-up state (see
 * game_state.v).
 *
 * rst_n is registered on chip before it is used, as a three-stage chain
 * with one tap per group of blocks.  The pin arrives late (the flow assumes
 * 20% of the clock period of external delay); three small trees that start
 * at flip-flops keep reset off the critical path.  The groups enter and
 * leave reset 1, 2 and 3 clocks after the pin; nothing depends on that
 * order, because the game only moves on frame_tick, hundreds of thousands
 * of clocks later.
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
  localparam ENABLE_STARS = 1;   // night-time stars

  // uio[7] is the audio output (Tiny Tapeout Audio Pmod); the rest are unused inputs.
  wire audio_out;
  assign uio_out = {audio_out, 7'd0};
  assign uio_oe  = 8'b1000_0000;

  // ----------------------------------------------------------------- reset
  // A chain, not three parallel copies: identical parallel flip-flops would
  // be merged back into one by synthesis, with the whole fan-out.
  reg rst_t_n;   // colour output and the two frame strobes
  reg rst_g_n;   // game state: ~30 gates, not one per flip-flop (see game_state.v)
  reg rst_c_n;   // gamepad receiver and audio

  // rst_v_n is the asynchronous reset of the two video counters, the only
  // reset the timing block has (see vga_timing.v).  It has the same input as
  // rst_t_n and so the same value; it has its own name because a net should
  // not be both an asynchronous reset and ordinary data.  Synthesis may
  // merge the two, which is fine.
  reg rst_v_n;

  always @(posedge clk) begin
    rst_t_n <= rst_n;
    rst_v_n <= rst_n;
    rst_g_n <= rst_t_n;
    rst_c_n <= rst_g_n;
  end

  // ---------------------------------------------------------------- timing
  wire [9:0] pix_x, pix_y, pix_x_next;
  wire [5:4] pix_y_n;
  wire       hsync, vsync, h_active, active, line_end;

  vga_timing u_vga (
      .clk     (clk),
      .arst_n  (rst_v_n),
      .hc      (pix_x),
      .vc      (pix_y),
      .hsync   (hsync),
      .vsync   (vsync),
      .h_active(h_active),
      .active  (active),
      .line_end(line_end),
      .hc_next (pix_x_next),
      .vc_n    (pix_y_n)
  );

  // The renderer's view of the row: the same number as pix_y, with bits 5:4
  // taken from their second copy (see vga_timing.v).
  wire [9:0] pix_y_px = {pix_y[9:6], ~pix_y_n, pix_y[3:0]};

  // First clock of vertical blanking (480, 0): the whole game advances here.
  // Decoded one clock early, at (479, 799), and registered: it steers ~70
  // flip-flops, and that fan-out tree should start at a flip-flop rather
  // than at a compare.  "hc is 799" is line_end, a flip-flop already, so
  // the compare is the line number alone -- and nine bits of it: 479 + 512
  // is past the last line, so the top bit of vc has nothing to tell apart.
  //
  // Two copies, each serving about half of the game state: frame_tick for
  // the control state, frame_tick_b for odo, lfsr and score.  The second is
  // held inverted so that synthesis cannot merge the two back into one
  // flip-flop with the whole fan-out.
  //
  // Both are also high on every clock that the game is in reset, which is
  // what lets game_state take its reset through the frame update instead of
  // through a gate on every flip-flop.  They are set from rst_t_n, one stage
  // up the chain, so they rise and fall on the same clocks as rst_g_n.  No
  // real frame can be due as reset ends: the video counters left reset one
  // clock earlier, at (0, 0).
  //
  // frame_step is a third copy, for the counters that step by a gated
  // addend (speed, curve, secs, sec_div): there the strobe stands in front
  // of an adder, not of a multiplexer.  The two copies above have some
  // thirty loads each, which the tool spreads over up to three fan-out
  // buffers in a chain, and whichever adder ended up behind the third had
  // the slowest path on the chip (2.7 ns to spare).  This copy has six
  // loads and needs no buffer.  It is not held high in reset -- reset loads
  // those counters outright, overriding the step -- so it is a different
  // function from the other two and synthesis cannot merge it with them.
  wire frame_due = line_end && (pix_y[8:0] == 9'd479);
  wire tick_next = frame_due | !rst_t_n;      // a frame, or reset
  reg  frame_tick;
  reg  frame_tick_bn;
  reg  frame_step;

  always @(posedge clk) begin
    frame_tick    <=  tick_next;
    frame_tick_bn <= !tick_next;
    frame_step    <=  frame_due;
  end

  wire frame_tick_b = !frame_tick_bn;

  // -------------------------------------------------------------- controls
  wire btn_left, btn_right, btn_accel, btn_brake, btn_start;

  controls u_ctl (
      .clk      (clk),
      .rst_n    (rst_c_n),
      .ui_in    (ui_in),
      .btn_left (btn_left),
      .btn_right(btn_right),
      .btn_accel(btn_accel),
      .btn_brake(btn_brake),
      .btn_start(btn_start)
  );

  // ------------------------------------------------------------ frame path
  wire [3:0]  odo_phase;
  wire [8:0]  player_x;
  wire        curve_neg;
  wire [3:0]  curve_mag;
  wire [5:0]  secs;
  wire        game_over, crashing, fc2;
  wire [11:0] score;
  wire [5:0]  sec_div;
  wire        chirp;

  game_state #(
      .ENABLE_SCORE(ENABLE_SCORE)
  ) u_game (
      .clk       (clk),
      .rst_n     (rst_g_n),
      .frame_tick(frame_tick),
      .frame_tick_b(frame_tick_b),
      .frame_step(frame_step),
      .btn_left  (btn_left),
      .btn_right (btn_right),
      .btn_accel (btn_accel),
      .btn_brake (btn_brake),
      .btn_start (btn_start),
      .odo_phase (odo_phase),
      .player_x  (player_x),
      .curve_neg (curve_neg),
      .curve_mag (curve_mag),
      .secs      (secs),
      .game_over (game_over),
      .crashing  (crashing),
      .fc2       (fc2),
      .score     (score),
      .sec_div   (sec_div),
      .chirp     (chirp)
  );

  // ------------------------------------------------------------------ audio
  audio u_aud (
      .clk       (clk),
      .rst_n     (rst_c_n),
      .frame_tick(frame_tick),
      .chirp     (chirp),
      .game_over (game_over),
      .crashing  (crashing),
      .secs      (secs),
      .sec_div   (sec_div),
      .vc        (pix_y[5:1]),
      .audio_out (audio_out)
  );

  // ------------------------------------------------------------- line path
  wire [11:0] rc;      // road centre at hc 672, then the pixel counter (see line_engine.v)
  wire [8:0]  rw;
  wire        band_l;

  line_engine u_line (
      .clk      (clk),
      .slot_no  (pix_x[5:4]),
      .pix_x_next(pix_x_next),
      .h_active (h_active),
      .line_end (line_end),
      .pix_y    (pix_y),
      .player_x (player_x),
      .curve_neg(curve_neg),
      .curve_mag(curve_mag),
      .odo_phase(odo_phase),
      .rc       (rc),
      .rw       (rw),
      .band_l   (band_l)
  );

  // ------------------------------------------------------------ pixel path
  wire [5:0] rgb;   // {R1,R0,G1,G0,B1,B0}

  renderer #(
      .ENABLE_SCORE(ENABLE_SCORE),
      .ENABLE_STARS(ENABLE_STARS)
  ) u_px (
      .clk       (clk),
      .rst_n     (rst_t_n),
      .pix_x     (pix_x),
      .side_next (pix_x_next[7] ^ pix_x_next[6]),
      .pix_y     (pix_y_px),
      .active    (active),
      .rc        (rc),
      .rw        (rw),
      .band_l    (band_l),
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

  wire _unused_ok = &{ena, uio_in, 1'b0};

endmodule
