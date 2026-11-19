/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * score digits module, three bcd digits in a tiny 3 x 5 dot font
 *
 * each digit cell is 4 columns wide (3 glyph columns and a 1 column gap) and 5
 * rows tall, and the renderer draws every dot at 4 x 4 pixels, so a digit ends
 * up 16 px wide and 20 px tall. it's addressed by digit index, column and row,
 * and the gap column (dcol = 3) is masked off by the renderer.
 *
 * the font is written as a table of (digit, row) -> three dots, rather than as
 * a 15 bit glyph with an indexed bit select, which hands the synthesiser a flat
 * 7 input truth table to squash down.
 */

`default_nettype none

module score (
    input  wire [11:0] score,   // {hundreds, tens, units}, bcd
    input  wire [1:0]  didx,    // 0 = hundreds, 1 = tens, 2 = units
    input  wire [1:0]  dcol,    // 0..2 glyph column (3 = gap)
    input  wire [2:0]  drow,    // 0..4 glyph row
    output wire        pix
);

  reg [3:0] dval;
  always @(*) begin
    case (didx)
      2'd0:    dval = score[11:8];
      2'd1:    dval = score[7:4];
      default: dval = score[3:0];
    endcase
  end

  reg [2:0] dots;   // left dot is the msb
  always @(*) begin
    case ({dval, drow})
      // 0
      {4'd0, 3'd0}: dots = 3'b111;  {4'd0, 3'd1}: dots = 3'b101;  {4'd0, 3'd2}: dots = 3'b101;
      {4'd0, 3'd3}: dots = 3'b101;  {4'd0, 3'd4}: dots = 3'b111;
      // 1
      {4'd1, 3'd0}: dots = 3'b010;  {4'd1, 3'd1}: dots = 3'b110;  {4'd1, 3'd2}: dots = 3'b010;
      {4'd1, 3'd3}: dots = 3'b010;  {4'd1, 3'd4}: dots = 3'b111;
      // 2
      {4'd2, 3'd0}: dots = 3'b111;  {4'd2, 3'd1}: dots = 3'b001;  {4'd2, 3'd2}: dots = 3'b111;
      {4'd2, 3'd3}: dots = 3'b100;  {4'd2, 3'd4}: dots = 3'b111;
      // 3
      {4'd3, 3'd0}: dots = 3'b111;  {4'd3, 3'd1}: dots = 3'b001;  {4'd3, 3'd2}: dots = 3'b111;
      {4'd3, 3'd3}: dots = 3'b001;  {4'd3, 3'd4}: dots = 3'b111;
      // 4
      {4'd4, 3'd0}: dots = 3'b101;  {4'd4, 3'd1}: dots = 3'b101;  {4'd4, 3'd2}: dots = 3'b111;
      {4'd4, 3'd3}: dots = 3'b001;  {4'd4, 3'd4}: dots = 3'b001;
      // 5
      {4'd5, 3'd0}: dots = 3'b111;  {4'd5, 3'd1}: dots = 3'b100;  {4'd5, 3'd2}: dots = 3'b111;
      {4'd5, 3'd3}: dots = 3'b001;  {4'd5, 3'd4}: dots = 3'b111;
      // 6
      {4'd6, 3'd0}: dots = 3'b111;  {4'd6, 3'd1}: dots = 3'b100;  {4'd6, 3'd2}: dots = 3'b111;
      {4'd6, 3'd3}: dots = 3'b101;  {4'd6, 3'd4}: dots = 3'b111;
      // 7
      {4'd7, 3'd0}: dots = 3'b111;  {4'd7, 3'd1}: dots = 3'b001;  {4'd7, 3'd2}: dots = 3'b001;
      {4'd7, 3'd3}: dots = 3'b001;  {4'd7, 3'd4}: dots = 3'b001;
      // 8
      {4'd8, 3'd0}: dots = 3'b111;  {4'd8, 3'd1}: dots = 3'b101;  {4'd8, 3'd2}: dots = 3'b111;
      {4'd8, 3'd3}: dots = 3'b101;  {4'd8, 3'd4}: dots = 3'b111;
      // 9
      {4'd9, 3'd0}: dots = 3'b111;  {4'd9, 3'd1}: dots = 3'b101;  {4'd9, 3'd2}: dots = 3'b111;
      {4'd9, 3'd3}: dots = 3'b001;  {4'd9, 3'd4}: dots = 3'b111;
      default:      dots = 3'b000;
    endcase
  end

  assign pix = (dcol == 2'd0) ? dots[2] : (dcol == 2'd1) ? dots[1] : dots[0];

endmodule
