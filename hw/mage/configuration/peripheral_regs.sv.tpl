// Copyright 2025 Politecnico di Torino.
// Solderpad Hardware License, Version 2.1, see LICENSE.md for details.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// File: peripheral_registers.sv
// Author: Alessio Naclerio
// Date: 26/02/2025
// Description: This module contains the configuration registers for the CGRA
<%import math as m%>
module peripheral_regs
  import agu_pkg::*;
  import xbar_pkg::*;
  import pea_pkg::*;
  import reg_pkg::*;
  import mage_reg_pkg::*;
(
    input logic clk_i,
    input logic rst_n_i,
    input reg_req_t reg_req_i,
    output reg_rsp_t reg_rsp_o,
    ////////////////////////////////
    //     DAE Configuration      //
    ////////////////////////////////
    input state_t state_i,
    input logic end_i,
    input logic fsm_intr_i,
    output logic mage_intr_o,
    ////////////////////////////////
    //    Performance Counter     //
    ////////////////////////////////
    input  logic [31:0] perf_exec_cycles_i,
    output logic        perf_cnt_clear_o,
    ////////////////////////////////
    //   General Configuration    //
    ////////////////////////////////
    // Start
    output logic reg_start_o,
    // Iteration Interval
    output logic [NBIT_II-1:0] reg_II_o,
  %if kernel_len != 1:
    output logic [N-1:0][M-1:0] reg_static_n_timemux_cgra_pea_o,
    output logic reg_static_n_timemux_mage_o,
    output logic reg_static_n_timemux_cgra_pea_out_regs_o,
    output logic reg_static_n_timemux_cgra_xbar_o,
  %endif
  %if format_part == 1:
    // vector mode for packet SIMD
    output logic [1:0] reg_acc_vec_mode_o,
  %endif
    ////////////////////////////////
    //     AGU Configuration      //
    ////////////////////////////////
  %if kernel_len != 1:
    output loop_pipeline_info_t reg_lp_info_o,
  %endif
    output loop_vars_t [N_LP-1:0] reg_loop_vars_o,
    output logic [N_AGE_TOT-1:0][N_IVS-1:0][NBIT_LP_IV-1:0] reg_age_strides_o,
    output logic [N_AGE_TOT-1:0][LOG2_HWLP_RF_SIZE-1:0] reg_age_acc_hwlp_sel_o,
    output logic [ACC_CFGMEM_SIZE-1:0][N_AGE_TOT-1:0][NBIT_CFG_STREAM_WORD-1:0] reg_agu_cfgmem_o,
    ////////////////////////////////
    //    XBars Configuration     //
    ////////////////////////////////
    output logic [N_OUT_PEA-1:0][KMEM_SIZE-1:0][${int(max(m.ceil(m.log2(n_pea_cols)), 2))}-1:0] reg_cfg_sel_out_pea_o,
    output logic [N_AGE_TOT-1:0][KMEM_SIZE-1:0][${int(max(m.ceil(m.log2(n_age_per_stream)), 2))}-1:0] reg_cfg_load_age_sel_o,
    output logic [N_BANKS-1:0][KMEM_SIZE-1:0][${int(max(m.ceil(m.log2(n_age_per_stream)), 2))}-1:0] reg_cfg_pea_dmem_sel_o,
    output logic [2:0] reg_block_size_o,
    output logic [N_STREAMS-1:0] reg_stream_xor_mode_o,
    ////////////////////////////////
    //     PEA Configuration      //
    ////////////////////////////////
    output logic [N-1:0][M-1:0][31:0] reg_pea_constants_o,
    output logic [N-1:0][M-1:0][KMEM_SIZE-1:0][32-1:0] reg_cfg_pea_o
);
  ////////////////////////////////////////////////////////////////
  //     Zero-Copy Ping-Pong Shadow CSR Banks & Controller      //
  ////////////////////////////////////////////////////////////////
  logic shadow_en_q;
  logic read_active_bank_q;
  logic active_bank_q;
  logic next_pending_q;
  logic armed_q;
  logic auto_restart_q;
  logic done_q;
  logic [1:0] irq_pending_cnt_q;

  logic is_shadow_ctrl_addr;
  logic is_exec_cnt_addr;
  logic is_status_addr;
  logic is_out_of_range_addr;
  logic wr_shadow_ctrl_raw;
  logic wr_shadow_ctrl;
  logic wr_irq_ack;
  logic wr_status_start;
  logic shadow_en_eff;

  assign is_shadow_ctrl_addr  = (reg_req_i.addr[11:0] == 12'(MAGE_SHADOW_CTRL_OFFSET));
  assign is_exec_cnt_addr     = (reg_req_i.addr[11:0] == 12'(MAGE_EXEC_CYCLE_CNT_OFFSET));
  assign is_status_addr       = (reg_req_i.addr[11:0] == 12'(MAGE_STATUS_OFFSET));
  assign is_out_of_range_addr = (reg_req_i.addr[11:0] > 12'(MAGE_STATUS_OFFSET));
  assign perf_cnt_clear_o     = reg_req_i.valid && reg_req_i.write && is_exec_cnt_addr && (|reg_req_i.wstrb);
  assign wr_shadow_ctrl_raw   = reg_req_i.valid && reg_req_i.write && is_shadow_ctrl_addr && reg_req_i.wstrb[0];
  // Pure IRQ_ACK write (wdata[6] == 1) pops 1 pending IRQ without altering SHADOW_EN or READ_ACTIVE_BANK
  assign wr_irq_ack           = wr_shadow_ctrl_raw && reg_req_i.wdata[6];
  assign wr_shadow_ctrl       = wr_shadow_ctrl_raw && !reg_req_i.wdata[6];
  assign wr_status_start      = reg_req_i.valid && reg_req_i.write && is_status_addr && reg_req_i.wstrb[0] && reg_req_i.wdata[0];
  assign shadow_en_eff        = wr_shadow_ctrl ? reg_req_i.wdata[0] : shadow_en_q;

  // In shadow mode, hold mage_intr_o level-high while any stage completion is unacknowledged
  // (lossless with CVA6's level-triggered PLIC gateway even when T_stage < T_isr).
  // In legacy mode (shadow_en_q == 0), preserve the exact 1-cycle DONE pulse.
  assign mage_intr_o = shadow_en_q ? (|irq_pending_cnt_q) : fsm_intr_i;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      shadow_en_q        <= 1'b0;
      read_active_bank_q <= 1'b0;
      active_bank_q      <= 1'b0;
      next_pending_q     <= 1'b0;
      armed_q            <= 1'b0;
      auto_restart_q     <= 1'b0;
      done_q             <= 1'b0;
      irq_pending_cnt_q  <= 2'd0;
    end else begin
      // Consume 1-cycle FSM start pulses
      if (state_i == IDLE && armed_q) begin
        armed_q <= 1'b0;
      end
      if (state_i == DONE && auto_restart_q) begin
        auto_restart_q <= 1'b0;
      end

      // Lossless 2-bit pending stage-completion IRQ counter (active in shadow mode).
      // Increments on the exact EXEC -> DONE edge so mage_intr_o, DONE, and IRQ_PENDING_CNT
      // are all updated atomically on the first cycle of DONE.
      if (wr_shadow_ctrl && !reg_req_i.wdata[0]) begin
        irq_pending_cnt_q <= 2'd0;
      end else if (shadow_en_eff) begin
        unique case ({(state_i == EXEC && end_i), wr_irq_ack && (|irq_pending_cnt_q)})
          2'b10: begin
            if (irq_pending_cnt_q != 2'd3) begin
              irq_pending_cnt_q <= irq_pending_cnt_q + 2'd1;
            end
          end
          2'b01: begin
            irq_pending_cnt_q <= irq_pending_cnt_q - 2'd1;
          end
          default: begin
            // 2'b00 or 2'b11 (simultaneous DONE + ACK): count unchanged
            irq_pending_cnt_q <= irq_pending_cnt_q;
          end
        endcase
      end else begin
        irq_pending_cnt_q <= 2'd0;
      end

      // 1. SHADOW_CTRL register write (offset 0x00, global non-duplicated)
      if (wr_shadow_ctrl) begin
        shadow_en_q        <= reg_req_i.wdata[0];
        read_active_bank_q <= reg_req_i.wdata[1];
        if (!reg_req_i.wdata[0]) begin
          next_pending_q <= 1'b0;
          if (state_i == IDLE && !armed_q) begin
            active_bank_q  <= 1'b0;
            auto_restart_q <= 1'b0;
          end
        end
      end

      // 2. FSM lifecycle, bank swap, and START trigger handling
      if (state_i == EXEC) begin
        if (end_i) begin
          // Transitioning EXEC -> DONE on next cycle:
          // swap active_bank_q NOW so hwlp/k_controller latch the new bank's ILB/len_p
          // during the 1-cycle DONE state (where exec == 0).
          if (shadow_en_eff && (next_pending_q || wr_status_start)) begin
            active_bank_q  <= ~active_bank_q;
            next_pending_q <= 1'b0;
            auto_restart_q <= 1'b1;
            done_q         <= 1'b0;
          end else begin
            auto_restart_q <= 1'b0;
            done_q         <= 1'b1;
          end
        end else if (wr_status_start && shadow_en_eff) begin
          next_pending_q <= 1'b1;
        end
      end else if (state_i == DONE) begin
        if (!auto_restart_q) begin
          if (!shadow_en_eff) begin
            active_bank_q <= 1'b0;
          end else if (wr_status_start) begin
            // Corner case: START arrives on exact DONE cycle while stopping
            active_bank_q <= ~active_bank_q;
            armed_q       <= 1'b1;
            done_q        <= 1'b0;
          end
        end else if (wr_status_start && shadow_en_eff) begin
          // Corner case: START arrives on exact DONE auto-restart cycle
          next_pending_q <= 1'b1;
        end
      end else begin
        // state_i == IDLE
        if (wr_status_start) begin
          if (!armed_q) begin
            if (shadow_en_eff) begin
              // Bootstrap or resume after stall: swap to newly written shadow bank
              // and hold IDLE for 1 preload cycle so hwlp/k_controller latch new ILB/len_p
              active_bank_q <= ~active_bank_q;
            end
            armed_q <= 1'b1;
            done_q  <= 1'b0;
          end else if (shadow_en_eff) begin
            // Corner case: START arrives during the 1-cycle armed preload
            next_pending_q <= 1'b1;
          end
        end
      end
    end
  end

  // Two physical CSR banks (Bank 0 and Bank 1) — zero register-to-register copying
  reg_req_t     [1:0] bank_req;
  reg_rsp_t     [1:0] bank_rsp;
  mage_reg2hw_t [1:0] reg2hw_bank;
  mage_reg2hw_t       reg2hw;

  logic wr_bank;
  logic rd_bank;
  logic sel_bank;

  assign wr_bank  = shadow_en_q ? ~active_bank_q : 1'b0;
  assign rd_bank  = shadow_en_q ? (read_active_bank_q ? active_bank_q : ~active_bank_q) : 1'b0;
  assign sel_bank = reg_req_i.write ? wr_bank : rd_bank;

  always_comb begin
    bank_req[0] = '0;
    bank_req[1] = '0;
    reg_rsp_o   = '0;

    if (is_shadow_ctrl_addr) begin
      reg_rsp_o.ready = 1'b1;
      reg_rsp_o.error = 1'b0;
      reg_rsp_o.rdata = {
        23'd0,
        irq_pending_cnt_q,
        1'b0,
        next_pending_q,
        done_q,
        (state_i == EXEC),
        active_bank_q,
        read_active_bank_q,
        shadow_en_q
      };
    end else if (is_exec_cnt_addr) begin
      reg_rsp_o.ready = 1'b1;
      reg_rsp_o.error = 1'b0;
      reg_rsp_o.rdata = perf_exec_cycles_i;
    end else if (is_status_addr) begin
      reg_rsp_o.ready = 1'b1;
      reg_rsp_o.error = 1'b0;
      reg_rsp_o.rdata = {30'd0, done_q, (state_i == EXEC) || armed_q};
    end else if (is_out_of_range_addr) begin
      reg_rsp_o.ready = 1'b1;
      reg_rsp_o.error = 1'b1;
      reg_rsp_o.rdata = 32'd0;
    end else begin
      bank_req[sel_bank] = reg_req_i;
      reg_rsp_o          = bank_rsp[sel_bank];
    end
  end

  for (genvar b = 0; b < 2; b++) begin : gen_csr_bank
    mage_reg_top #(
        .reg_req_t(reg_req_t),
        .reg_rsp_t(reg_rsp_t)
    ) mage_reg_top_i (
        .clk_i    (clk_i),
        .rst_ni   (rst_n_i),
        .reg_req_i(bank_req[b]),
        .reg_rsp_o(bank_rsp[b]),
        .reg2hw   (reg2hw_bank[b]),
        .devmode_i(1'b1)
    );
  end

  // Zero-copy combinational 2:1 output mux from the active CSR bank
  assign reg2hw = active_bank_q ? reg2hw_bank[1] : reg2hw_bank[0];

<%load_age_sel_count = int(m.ceil(((n_age_tot*m.log2(max(n_age_per_stream,4)))*kernel_len)/32))%>
<%pea_dmem_sel_count = int(m.ceil(((n_age_tot*m.log2(max(n_age_per_stream,4)))*kernel_len)/32))%>
<%out_pea_sel_count = int(m.ceil(((2*n_pea_rows*m.log2(max(n_pea_cols, 4)))*kernel_len)/32))%>
  logic [${load_age_sel_count*32-1}:0] flat_load_age_sel;
  logic [${pea_dmem_sel_count*32-1}:0] flat_pea_dmem_sel;
  logic [${out_pea_sel_count*32-1}:0] flat_out_pea_sel;

  always_comb begin
    ////////////////////////////////
    //     DAE Configuration      //
    ////////////////////////////////

    ////////////////////////////////
    //           Status           //
    ////////////////////////////////
    reg_start_o = (state_i == IDLE) ? armed_q : ((state_i == DONE) ? auto_restart_q : 1'b0);
    reg_block_size_o = {reg2hw.block_size.cpu_xor_mode.q, reg2hw.block_size.bs.q};
    reg_stream_xor_mode_o = reg2hw.stream_xor_mode.q;

    ////////////////////////////////
    //   General Configuration    //
    ////////////////////////////////
    reg_II_o = reg2hw.gen_cfg.ii.q;
%if format_part == 1:
    reg_acc_vec_mode_o = reg2hw.gen_cfg.acc_vec_mode.q[1:0];
%endif
%if kernel_len != 1:
    for(int i = 0; i < N; i++) begin
        for(int j = 0; j < M; j++) begin
            reg_static_n_timemux_cgra_pea_o[i][j] = reg2hw.pea_control_snt.q[i * M + j];
        end
    end
    //reg_static_n_timemux_cgra_pea_o = reg2hw.gen_cfg.s_n_t_mage_pea.q;
    reg_static_n_timemux_cgra_pea_out_regs_o = reg2hw.gen_cfg.s_n_t_mage_pea_out_regs.q;
    reg_static_n_timemux_cgra_xbar_o = reg2hw.gen_cfg.s_n_t_mage_xbar.q;
    reg_static_n_timemux_mage_o = reg2hw.gen_cfg.s_n_t_mage.q;
%endif

    ////////////////////////////////
    //        AGE Strides         //
    ////////////////////////////////
%for s in range(n_age_tot):
  %for i in range(4):
    reg_age_strides_o[${s}][${i}] = reg2hw.strides[${s}].s${i}.q;
  %endfor
%endfor

    ////////////////////////////////
    //    Acc HWLP RF Selectors   //
    ////////////////////////////////
  %for i in range(n_age_tot):
    reg_age_acc_hwlp_sel_o[${i}] = reg2hw.acc_hwlp_sel_${int(i/8)}.s${int(i%8)}.q;
  %endfor

    ////////////////////////////////
    //            HWLP            //
    ////////////////////////////////
    reg_loop_vars_o[0].iv = reg2hw.ilb_hwl.ilb_0.q;
    reg_loop_vars_o[1].iv = reg2hw.ilb_hwl.ilb_1.q;
    reg_loop_vars_o[2].iv = reg2hw.ilb_hwl.ilb_2.q;
    reg_loop_vars_o[3].iv = reg2hw.ilb_hwl.ilb_3.q;
    reg_loop_vars_o[0].fv = reg2hw.flb_hwl.flb_0.q;
    reg_loop_vars_o[1].fv = reg2hw.flb_hwl.flb_1.q;
    reg_loop_vars_o[2].fv = reg2hw.flb_hwl.flb_2.q;
    reg_loop_vars_o[3].fv = reg2hw.flb_hwl.flb_3.q;
    reg_loop_vars_o[0].inc = reg2hw.inc_hwl.inc_0.q;
    reg_loop_vars_o[1].inc = reg2hw.inc_hwl.inc_1.q;
    reg_loop_vars_o[2].inc = reg2hw.inc_hwl.inc_2.q;
    reg_loop_vars_o[3].inc = reg2hw.inc_hwl.inc_3.q;

    ////////////////////////////////
    //            AGU             //
    ////////////////////////////////
    for(int i = 0; i < ACC_CFGMEM_SIZE; i++) begin
%for i in range(n_age_tot):
      reg_agu_cfgmem_o[i][${i}] = reg2hw.cfg_mage_age_${i}[i].q[NBIT_CFG_STREAM_WORD-1:0];
%endfor

    end
%if kernel_len != 1:
    ////////////////////////////////
    //            PKE             //
    ////////////////////////////////
    reg_lp_info_o.len_e = reg2hw.pke.len_e.q[N_CFG_ADDR_BITS-1:0];
    reg_lp_info_o.len_k = reg2hw.pke.len_k.q[N_CFG_ADDR_BITS-1:0];
    reg_lp_info_o.len_p = reg2hw.pke.len_p.q[N_CFG_ADDR_BITS-1:0];
    reg_lp_info_o.len_dfg = reg2hw.pke.len_dfg.q;
%endif

    ////////////////////////////////
    //           XBars            //
    ////////////////////////////////
%for r in range(load_age_sel_count):
    flat_load_age_sel[${(r+1)*32-1}:${r*32}] = reg2hw.load_age_sel[${r}].q;
%endfor
<%prev_idx = 0%>
<%sel_bits = int(max(m.ceil(m.log2(n_age_per_stream)), 2))%>
<%idx = sel_bits%>
%for s in range(n_age_tot):
    %for k in range(kernel_len):
    reg_cfg_load_age_sel_o[${s}][${k}] = flat_load_age_sel[${idx-1}:${prev_idx}]; <%prev_idx = idx%> <%idx = idx + sel_bits%>
    %endfor
%endfor

%for r in range(pea_dmem_sel_count):
    flat_pea_dmem_sel[${(r+1)*32-1}:${r*32}] = reg2hw.pea_dmem_sel[${r}].q;
%endfor
<%prev_idx = 0%>
<%idx = sel_bits%>
%for s in range(n_age_tot):
    %for k in range(kernel_len):
    reg_cfg_pea_dmem_sel_o[${s}][${k}] = flat_pea_dmem_sel[${idx-1}:${prev_idx}]; <%prev_idx = idx%> <%idx = idx + sel_bits%>
    %endfor
%endfor

%for r in range(out_pea_sel_count):
    flat_out_pea_sel[${(r+1)*32-1}:${r*32}] = reg2hw.out_pea_sel[${r}].q;
%endfor
<%prev_idx = 0%>
<%out_sel_bits = int(max(m.ceil(m.log2(n_pea_cols)), 2))%>
<%idx = out_sel_bits%>
%for r in range(min(n_age_tot, 16)):
    %for k in range(kernel_len):
    reg_cfg_sel_out_pea_o[${r}][${k}] = flat_out_pea_sel[${idx-1}:${prev_idx}]; <%prev_idx = idx%> <%idx = idx + out_sel_bits%>
    %endfor
%endfor
%for r in range(min(n_age_tot, 16), n_age_tot):
    %for k in range(kernel_len):
    reg_cfg_sel_out_pea_o[${r}][${k}] = '0;
    %endfor
%endfor

    ////////////////////////////////
    //            PEA             //
    ////////////////////////////////
%for r in range(n_pea_rows):
  %for c in range(n_pea_cols):
    reg_pea_constants_o[${r}][${c}] = reg2hw.pea_constants[${r*n_pea_cols+c}].q; 
  %endfor
%endfor
    for (int i = 0; i < KMEM_SIZE; i++) begin
%for r in range(n_pea_rows):
  %for c in range(n_pea_cols):
      reg_cfg_pea_o[${r}][${c}][i] = reg2hw.cfg_pe_${r}${c}[i].q; 
  %endfor
%endfor
    end
  end

endmodule : peripheral_regs
