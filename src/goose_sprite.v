/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * goose_sprite -- a Canada goose constellation in the night sky, for the
 * University of Waterloo.
 *
 * The goose is stored as a solid, low-resolution silhouette: 24 x 12 cells
 * of 8 x 8 pixels, inside a 32 x 16-cell window at x 256..511, y 0..127.
 * A solid shape merges into far less logic than a list of scattered stars,
 * so the star field is made afterwards, for free: each goose cell lights
 * exactly one pixel, at an offset inside the cell scrambled from the cell's
 * own coordinates.  The dots come out irregular, like a real constellation.
 *
 * The window sits on power-of-two boundaries, so the cell address is plain
 * wiring: col = pix_x[7:3], row = pix_y[6:3].  The comment beside each table
 * row is the picture, column 0 on the left; in the hex constant, bit n is
 * column n.  Columns 0..7 and rows 0..3 are empty margin.
 *
 *   in_cell : this 8 x 8 cell belongs to the goose (random stars are hidden here)
 *   dot     : this pixel is the goose's star for its cell
 *
 * Purely combinational: no flip-flops.
 */

`default_nettype none

module goose_sprite (
    input  wire [9:0] pix_x,
    input  wire [9:0] pix_y,
    output wire       in_cell,
    output wire       dot
);

  wire       in_win = (pix_x[9:8] == 2'b01) && (pix_y[9:7] == 3'b000);   // x 256..511, y 0..127
  wire [4:0] c      = pix_x[7:3];
  wire [3:0] r      = pix_y[6:3];

  reg [31:0] line;

  always @(*) begin
    case (r)
      4'd4 : line = 32'hE0000000;   // .............................###
      4'd5 : line = 32'hF0180000;   // ...................##.......####
      4'd6 : line = 32'h78380000;   // ...................###.....####.
      4'd7 : line = 32'h3C700000;   // ....................###...####..
      4'd8 : line = 32'h1EE00C00;   // ..........##.........###.####...
      4'd9 : line = 32'h0FC01F00;   // ........#####.........######....
      4'd10: line = 32'h07C07800;   // ...........####.......#####.....
      4'd11: line = 32'h07E3C000;   // ..............####...######.....
      4'd12: line = 32'h07FE0000;   // .................##########.....
      4'd13: line = 32'h0FFC0000;   // ..................##########....
      4'd14: line = 32'h1BF00000;   // ....................######.##...
      4'd15: line = 32'h18C00000;   // ......................##...##...
      default: line = 32'h00000000;
    endcase
  end

  assign in_cell = in_win && line[c];

  // Where in the cell the star sits: a few XORs of the cell coordinates.
  wire [2:0] ox = {c[0] ^ r[1], c[2] ^ r[0] ^ c[1], c[1] ^ r[2]};
  wire [2:0] oy = {r[0] ^ c[1], c[0] ^ r[2] ^ c[3], r[1] ^ c[2]};

  assign dot = in_cell && (pix_x[2:0] == ox) && (pix_y[2:0] == oy);

endmodule
