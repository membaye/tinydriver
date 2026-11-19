/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * top level of tiny driver, a pseudo 3d racing game on one gf180 tile that
 * drives a vga monitor through the tinyvga pmod. there's no framebuffer, so
 * every pixel is worked out from ~70 bits of game state the moment the
 * monitor asks for it (racing the beam).
 *
 * everything runs on one 25.175 mhz clock, split into three groups of logic
 * that each work at the slowest rate they can get away with:
 *
 *   gamelogic   once per frame   (vertical blanking,  ~36 000 idle clocks)
 *   lines  once per line    (horizontal blanking,    160 idle clocks)
 *   renderer     every clock      (visible pixels, comparisons only)
 *
 * data only ever flows downward (frame -> line -> pixel), so there's no
 * feedback, no handshaking and no second clock.
 *
 * pin map (tinyvga pmod on uo_out, tiny tapeout gamepad pmod on ui_in[6:4]):
 *
 *   ui_in[0] steer_l   ui_in[4] pmod_latch   uo_out[0] r1   uo_out[4] r0
 *   ui_in[1] steer_r   ui_in[5] pmod_clk     uo_out[1] g1   uo_out[5] g0
 *   ui_in[2] throttle  ui_in[6] pmod_data    uo_out[2] b1   uo_out[6] b0
 *   ui_in[3] brake     ui_in[7] start        uo_out[3] vsync uo_out[7] hsync
 *
 * reset is active low, and synchronous everywhere except the two video
 * counters (see vga.v). the rule i follow for what gets a reset:
 *   - game and control state: reset
 *   - datapath registers that are always loaded before they're read: no reset
 *     (see each module header), which saves a gate per ff on a tile where
 *     every gate counts
 *   - registers whose input already sits at its reset value for as long as the
 *     chip is in reset (the two syncs, the audio pin): no reset either
 * most of the game state gets its reset for free: the frame strobes are held
 * high during reset, and the frame update already has a branch that loads
 * the power up state (see gamelogic.v).
 *
 * rst_n is registered on chip before it's used, as a three stage chain with
 * one tap per group of blocks. the pin arrives late (the flow assumes 20% of
 * the clock period of external delay), so three small trees that start at
 * ffs keep reset off the critical path. the groups enter and leave reset
 * 1, 2 and 3 clocks after the pin, and nothing cares about that order,
 * because the game only moves on frame_tick, hundreds of thousands of clocks
 * later.
 */

`default_nettype none

module tt_um_tinydriver (
    input  wire [7:0] ui_in,    // dedicated inputs
    output wire [7:0] uo_out,   // dedicated outputs
    input  wire [7:0] uio_in,   // bidirectional: unused
    output wire [7:0] uio_out,  // bidirectional: bit 7 is audio, the rest driven 0
    output wire [7:0] uio_oe,   // bidirectional: bit 7 an output, the rest inputs
    input  wire       ena,      // 1 while the design is selected (unused)
    input  wire       clk,      // 25.175 mhz
    input  wire       rst_n     // synchronous reset, active low
);

  // feature switches: set one to 0 to rip out that feature and its logic if
  // the tile is short on area. nothing else changes.
  localparam ENABLE_SCORE = 1;
  localparam ENABLE_STARS = 1;   // night-time stars

  // uio[7] is the audio output (tiny tapeout audio pmod); the rest are unused inputs.
  wire audio_out;
  assign uio_out = {audio_out, 7'd0};
  assign uio_oe  = 8'b1000_0000;

  // ----------------------------------------------------------------- reset
  // a chain, not three parallel copies, because synthesis would merge
  // identical parallel ffs back into one with the whole fan-out.
  reg rst_t_n;   // colour output and the two frame strobes
  reg rst_g_n;   // game state: ~30 gates, not one per ff (see gamelogic.v)
  reg rst_c_n;   // gamepad receiver and audio

  // rst_v_n is the async reset of the two video counters, the only reset the
  // timing block has (see vga.v). it's the same value as rst_t_n, but
  // gets its own name because a net shouldn't be both an async reset and
  // ordinary data. if synthesis merges the two, that's fine.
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

  vga u_vga (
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

  // the renderer's view of the row: same number as pix_y, but bits 5:4 come
  // from their second copy so the busiest row bits have fewer loads (see vga.v).
  wire [9:0] pix_y_px = {pix_y[9:6], ~pix_y_n, pix_y[3:0]};

  // the frame tick: the first clock of vertical blanking (480, 0), where the
  // whole game takes one step. it's decoded one clock early, at (479, 799),
  // and registered, because it steers ~70 ffs and a fan-out that big should
  // start at a ff, not at the end of a compare. "hc is 799" is line_end,
  // already a ff, so the compare is only the line number, and only nine bits
  // of it: 479 + 512 is past the last line, so vc's top bit never matters.
  //
  // two copies, each driving about half of the game state: frame_tick for the
  // control state, frame_tick_b for odo, lfsr and score. the second is stored
  // inverted so synthesis can't merge them back into one ff with all the loads.
  //
  // both are also held high on every clock the game is in reset, which is what
  // lets gamelogic take its reset through the frame update instead of through
  // a gate on every ff. they come from rst_t_n, one stage up the chain, so
  // they rise and fall on the same clocks as rst_g_n. a real frame can't be
  // due as reset ends, since the video counters left reset one clock earlier
  // at (0, 0).
  //
  // frame_step is a third copy, for the counters that step by a gated addend
  // (speed, curve, secs, sec_div), where the strobe sits in front of an adder
  // instead of a mux. the two copies above have ~30 loads each, which the tool
  // spreads over up to three fan-out buffers in a chain, and whichever adder
  // landed behind the third had the slowest path on the chip (2.7 ns to spare).
  // this copy has six loads and needs no buffer. it isn't held high in reset
  // (reset loads those counters outright anyway), so it's a different function
  // from the other two and synthesis can't merge it with them.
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

  gamelogic #(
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
  wire [11:0] rc;      // road centre at hc 672, then the pixel counter (see lines.v)
  wire [8:0]  rw;
  wire        band_l;

  lines u_line (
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
  wire [5:0] rgb;   // {r1,r0,g1,g0,b1,b0}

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
      .braking  (btn_brake),   // tail lights follow the synchronised brake button directly
      .fc2      (fc2),
      .secs     (secs),
      .score    (score),
      .rgb      (rgb)
  );

  // tinyvga pmod order: {hsync, b0, g0, r0, vsync, b1, g1, r1}
  assign uo_out = {hsync, rgb[0], rgb[2], rgb[4], vsync, rgb[1], rgb[3], rgb[5]};

  wire _unused_ok = &{ena, uio_in, 1'b0};

endmodule
