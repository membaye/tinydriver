/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 */

`default_nettype none

module hvsync_generator (
    input  wire       clk,
    input  wire       reset,
    output reg        hsync,
    output reg        vsync,
    output wire       display_on,
    output reg  [9:0] hpos,
    output reg  [9:0] vpos
);

  localparam H_DISPLAY = 640, H_FRONT = 16, H_SYNC = 96, H_BACK = 48;
  localparam V_DISPLAY = 480, V_FRONT = 10, V_SYNC = 2,  V_BACK = 33;

  localparam H_SYNC_START = H_DISPLAY + H_FRONT;                        // 656
  localparam H_SYNC_END   = H_SYNC_START + H_SYNC - 1;                  // 751
  localparam H_MAX        = H_DISPLAY + H_FRONT + H_SYNC + H_BACK - 1;  // 799
  localparam V_SYNC_START = V_DISPLAY + V_FRONT;                        // 490
  localparam V_SYNC_END   = V_SYNC_START + V_SYNC - 1;                  // 491
  localparam V_MAX        = V_DISPLAY + V_FRONT + V_SYNC + V_BACK - 1;  // 524

  wire hmax = (hpos == H_MAX);
  wire vmax = (vpos == V_MAX);

  always @(posedge clk) begin
    if (reset) begin
      hpos  <= 10'd0;
      vpos  <= 10'd0;
      hsync <= 1'b1;
      vsync <= 1'b1;
    end else begin
      hpos <= hmax ? 10'd0 : hpos + 10'd1;
      if (hmax) vpos <= vmax ? 10'd0 : vpos + 10'd1;
      hsync <= ~((hpos >= H_SYNC_START) && (hpos <= H_SYNC_END));
      vsync <= ~((vpos >= V_SYNC_START) && (vpos <= V_SYNC_END));
    end
  end

  assign display_on = (hpos < H_DISPLAY) && (vpos < V_DISPLAY);

endmodule