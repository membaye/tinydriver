# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge

HSYNC = 1 << 7
RGB_MASK = 0b0111_0111   # uo_out bits for R, G and B


@cocotb.test()
async def test_vga_timing(dut):
    cocotb.start_soon(Clock(dut.clk, 40, "ns").start())   # ~25 MHz

    dut.ena.value = 1
    dut.ui_in.value = 0
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1

    # Find two consecutive hsync falling edges and measure the gap
    edges = []
    prev = 1
    for cycle in range(2000):
        await RisingEdge(dut.clk)
        hs = 1 if (int(dut.uo_out.value) & HSYNC) else 0
        if prev == 1 and hs == 0:
            edges.append(cycle)
            if len(edges) == 2:
                break
        prev = hs

    assert len(edges) == 2, "hsync never pulsed"
    assert edges[1] - edges[0] == 800, f"line length {edges[1] - edges[0]}, expected 800"

    # During the sync pulse itself the colour outputs must be black
    assert int(dut.uo_out.value) & RGB_MASK == 0, "colour not blanked during hsync"
    dut._log.info("VGA line timing OK")