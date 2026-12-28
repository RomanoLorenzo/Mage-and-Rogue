// Copyright 2026 Politecnico di Torino.
// Solderpad Hardware License, Version 2.1, see LICENSE.md for details.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// File: mage_perf_cnt.sv
// Description: Hardware execution cycle performance counter for Mage CGRA.
//              Counts exact clock cycles spent in pea_pkg::EXEC state.
//              Conditionally instantiated inside mage_top under `ifdef MAGE_PERF_CNT.

module mage_perf_cnt
  import pea_pkg::*;
#(
    parameter int unsigned CNT_WIDTH = 32
) (
    input  logic                   clk_i,
    input  logic                   rst_n_i,
    input  state_t                 state_i,
    input  logic                   clear_i,
    output logic   [CNT_WIDTH-1:0] exec_cycles_o
);

  logic [CNT_WIDTH-1:0] exec_cnt_q;

  always_ff @(posedge clk_i or negedge rst_n_i) begin : proc_exec_cnt
    if (!rst_n_i) begin
      exec_cnt_q <= '0;
    end else if (clear_i) begin
      exec_cnt_q <= '0;
    end else if (state_i == EXEC) begin
      exec_cnt_q <= exec_cnt_q + CNT_WIDTH'(1);
    end
  end

  assign exec_cycles_o = exec_cnt_q;

endmodule : mage_perf_cnt
