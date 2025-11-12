// ================================================================
// 64-bit, 5-stage pipeline (IF, ID, EX, MEM, WB)
// - Integer ALU (single-cycle)
// - Floating-point DP64 path (multi-cycle via valid/ready)
// - Forwarding and simple stall control
// ================================================================
module cpu64_pipeline (
    input  logic         clk,
    input  logic         reset,

    // Instruction fetch interface (demo: one instr per cycle)
    input  logic [31:0]  instr_in,      // simplified 32-bit instruction word
    input  logic         instr_valid,

    // Data memory interface (demo: pass-through / write-back only)
    input  logic [63:0]  data_mem_rdata,
    output logic [63:0]  data_mem_wdata,
    output logic [63:0]  data_mem_addr,
    output logic         data_mem_we
);

    // -----------------------------
    // Simple encoding (demo only)
    // opcode[5:0], rs[4:0], rt[4:0], rd[4:0], funct[6:0] (R-type-ish)
    // Floating-point ops: opcode[5:3] == 3'b101
    // Integer ops: opcode[5:3] == 3'b100
    // -----------------------------
    // IF/ID pipeline reg
    typedef struct packed {
        logic [31:0] instr;
        logic        valid;
    } if_id_t;

    // ID/EX pipeline reg
    typedef struct packed {
        logic [5:0]  opcode;
        logic [4:0]  rs;
        logic [4:0]  rt;
        logic [4:0]  rd;
        logic [6:0]  funct;
        logic [63:0] regA;
        logic [63:0] regB;
        logic        is_fp;
        logic        valid;
    } id_ex_t;

    // EX/MEM pipeline reg
    typedef struct packed {
        logic [4:0]  rd;
        logic [63:0] ex_result;
        logic        valid;
    } ex_mem_t;

    // MEM/WB pipeline reg
    typedef struct packed {
        logic [4:0]  rd;
        logic [63:0] mem_result;
        logic        valid;
    } mem_wb_t;

    if_id_t  IF_ID;
    id_ex_t  ID_EX;
    ex_mem_t EX_MEM;
    mem_wb_t MEM_WB;

    // -----------------------------
    // Register file (32 x 64-bit)
    // -----------------------------
    logic [63:0] regfile [0:31];

    // -----------------------------
    // Decode fields
    // -----------------------------
    logic [5:0] opcode_d;
    logic [4:0] rs_d, rt_d, rd_d;
    logic [6:0] funct_d;
    logic       is_fp_d;

    // -----------------------------
    // Forwarding control
    // -----------------------------
    logic [1:0] fwdA_sel, fwdB_sel; // 00: ID_EX, 01: EX_MEM, 10: MEM_WB
    logic [63:0] fwdA_val, fwdB_val;

    // -----------------------------
    // Simple stall control (data hazards + FP busy)
    // -----------------------------
    logic stall_id_ex;
    logic ex_busy_fp;

    // -----------------------------
    // IF stage
    // -----------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            IF_ID.instr <= '0;
            IF_ID.valid <= 1'b0;
        end else begin
            IF_ID.instr <= (instr_valid) ? instr_in : IF_ID.instr;
            IF_ID.valid <= instr_valid;
        end
    end

    // -----------------------------
    // ID stage
    // -----------------------------
    assign opcode_d = IF_ID.instr[31:26];
    assign rs_d     = IF_ID.instr[25:21];
    assign rt_d     = IF_ID.instr[20:16];
    assign rd_d     = IF_ID.instr[15:11];
    assign funct_d  = IF_ID.instr[6:0];
    assign is_fp_d  = (opcode_d[5:3] == 3'b101);

    // Hazard: simple stall injection (e.g., FP busy)
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            ID_EX <= '0;
        end else if (!stall_id_ex) begin
            ID_EX.opcode <= opcode_d;
            ID_EX.rs     <= rs_d;
            ID_EX.rt     <= rt_d;
            ID_EX.rd     <= rd_d;
            ID_EX.funct  <= funct_d;
            ID_EX.regA   <= regfile[rs_d];
            ID_EX.regB   <= regfile[rt_d];
            ID_EX.is_fp  <= is_fp_d;
            ID_EX.valid  <= IF_ID.valid;
        end else begin
            // hold ID_EX when stalled
            ID_EX <= ID_EX;
        end
    end

    // -----------------------------
    // EX stage: integer + FP paths
    // -----------------------------
    // Forwarding selection
    always_comb begin
        fwdA_sel = 2'b00;
        fwdB_sel = 2'b00;

        // Forward from EX_MEM if rd matches
        if (EX_MEM.valid && EX_MEM.rd != 5'd0) begin
            if (EX_MEM.rd == ID_EX.rs) fwdA_sel = 2'b01;
            if (EX_MEM.rd == ID_EX.rt) fwdB_sel = 2'b01;
        end

        // Forward from MEM_WB if rd matches (lower priority)
        if (MEM_WB.valid && MEM_WB.rd != 5'd0) begin
            if (MEM_WB.rd == ID_EX.rs && fwdA_sel == 2'b00) fwdA_sel = 2'b10;
            if (MEM_WB.rd == ID_EX.rt && fwdB_sel == 2'b00) fwdB_sel = 2'b10;
        end
    end

    always_comb begin
        unique case (fwdA_sel)
            2'b00: fwdA_val = ID_EX.regA;
            2'b01: fwdA_val = EX_MEM.ex_result;
            2'b10: fwdA_val = MEM_WB.mem_result;
            default: fwdA_val = ID_EX.regA;
        endcase

        unique case (fwdB_sel)
            2'b00: fwdB_val = ID_EX.regB;
            2'b01: fwdB_val = EX_MEM.ex_result;
            2'b10: fwdB_val = MEM_WB.mem_result;
            default: fwdB_val = ID_EX.regB;
        endcase
    end

    // Integer ALU (single-cycle)
    logic [63:0] alu_result;
    alu64 u_alu64 (
        .a      (fwdA_val),
        .b      (fwdB_val),
        .opcode (ID_EX.opcode),
        .funct  (ID_EX.funct),
        .result (alu_result)
    );

    // FP: two options
    // 1) Synth-friendly handshake wrapper around FP IP (multi-cycle)
    // 2) Simulation-only unit (combinational using real conversions)
    //
    // Choose via parameter:
    parameter bit USE_SIM_FP = 1'b0;

    // Handshake wires
    logic        fp_req_valid, fp_req_ready;
    logic [63:0] fp_req_a, fp_req_b;
    logic [5:0]  fp_req_opcode;
    logic        fp_resp_valid;
    logic [63:0] fp_resp_result;

    assign fp_req_valid  = ID_EX.valid && ID_EX.is_fp;
    assign fp_req_a      = fwdA_val;
    assign fp_req_b      = fwdB_val;
    assign fp_req_opcode = ID_EX.opcode;

    generate
    if (!USE_SIM_FP) begin : gen_fp_ip
        // Example latency-aware FP adder/mul/div (placeholder IP)
        fpu_dp64_ip u_fpu_ip (
            .clk        (clk),
            .reset      (reset),
            .req_valid  (fp_req_valid),
            .req_ready  (fp_req_ready),
            .a          (fp_req_a),
            .b          (fp_req_b),
            .opcode     (fp_req_opcode),
            .resp_valid (fp_resp_valid),
            .result     (fp_resp_result)
        );
    end else begin : gen_fp_sim
        // Simulation-only: combinational
        assign fp_req_ready  = 1'b1;
        fpu_dp64_sim u_fpu_sim (
            .a      (fp_req_a),
            .b      (fp_req_b),
            .opcode (fp_req_opcode),
            .result (fp_resp_result)
        );
        assign fp_resp_valid = fp_req_valid; // combinational
    end
    endgenerate

    // EX stage output selection and busy indication
    logic [63:0] ex_chosen_result;
    always_comb begin
        if (ID_EX.is_fp) begin
            ex_chosen_result = fp_resp_result;
        end else begin
            ex_chosen_result = alu_result;
        end
    end

    // Busy when FP request not yet accepted or response not yet valid (for IP path)
    assign ex_busy_fp = (!USE_SIM_FP) ? (ID_EX.is_fp && !(fp_req_ready && fp_resp_valid)) : 1'b0;

    // Stall policy: hold ID/EX if FP path is busy
    assign stall_id_ex = ex_busy_fp;

    // EX/MEM pipeline reg
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            EX_MEM <= '0;
        end else begin
            EX_MEM.rd       <= ID_EX.rd;
            EX_MEM.ex_result<= ex_chosen_result;
            EX_MEM.valid    <= ID_EX.valid && (!ID_EX.is_fp || fp_resp_valid);
        end
    end

    // -----------------------------
    // MEM stage (demo: no actual memory op)
    // -----------------------------
    // For load/store, you'd decode and use EX_MEM.ex_result as address/data.
    // Here we just pass-through.
    assign data_mem_we    = 1'b0;
    assign data_mem_wdata = '0;
    assign data_mem_addr  = '0;

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            MEM_WB <= '0;
        end else begin
            MEM_WB.rd         <= EX_MEM.rd;
            MEM_WB.mem_result <= EX_MEM.ex_result; // pass-through
            MEM_WB.valid      <= EX_MEM.valid;
        end
    end

    // -----------------------------
    // WB stage
    // -----------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            // Optionally clear regfile
            integer i;
            for (i = 0; i < 32; i++) regfile[i] <= '0;
        end else begin
            if (MEM_WB.valid && MEM_WB.rd != 5'd0) begin
                regfile[MEM_WB.rd] <= MEM_WB.mem_result;
            end
        end
    end

endmodule

// ================================================================
// 64-bit Integer ALU (demo opcodes)
// opcode (upper class): 100xxx => integer
// funct subcodes to distinguish ops as needed
// ================================================================
module alu64 (
    input  logic [63:0] a,
    input  logic [63:0] b,
    input  logic [5:0]  opcode,
    input  logic [6:0]  funct,
    output logic [63:0] result
);
    always_comb begin
        if (opcode[5:3] == 3'b100) begin
            unique case (funct)
                7'h00: result = a + b;         // ADD
                7'h01: result = a - b;         // SUB
                7'h02: result = a & b;         // AND
                7'h03: result = a | b;         // OR
                7'h04: result = a ^ b;         // XOR
                7'h05: result = a << b[5:0];   // SLL (demo)
                7'h06: result = a >> b[5:0];   // SRL (demo)
                7'h07: result = ($signed(a)) >>> b[5:0]; // SRA
                default: result = 64'd0;
            endcase
        end else begin
            result = 64'd0;
        end
    end
endmodule

// ================================================================
// Double-precision FP (simulation-only)
// Uses $bitstoreal / $realtobits (non-synthesizable)
// opcode (upper class): 101xxx => FP
// funct subcodes: 0:add, 1:sub, 2:mul, 3:div
// ================================================================
module fpu_dp64_sim (
    input  logic [63:0] a,
    input  logic [63:0] b,
    input  logic [5:0]  opcode,
    output logic [63:0] result
);
    real ra, rb, rr;

    always_comb begin
        if (opcode[5:3] == 3'b101) begin
            ra = $bitstoreal(a);
            rb = $bitstoreal(b);
            // funct encoded in opcode[2:0] for demo
            unique case (opcode[2:0])
                3'b000: rr = ra + rb; // ADD
                3'b001: rr = ra - rb; // SUB
                3'b010: rr = ra * rb; // MUL
                3'b011: rr = ra / rb; // DIV
                default: rr = 0.0;
            endcase
            result = $realtobits(rr);
        end else begin
            result = 64'd0;
        end
    end
endmodule

// ================================================================
// Synthesizable FP wrapper (latency-aware, valid/ready)
// Replace arithmetic stubs with actual FP IP blocks.
// ================================================================
module fpu_dp64_ip #(
    parameter int LATENCY_ADD = 4,
    parameter int LATENCY_MUL = 5,
    parameter int LATENCY_DIV = 12
) (
    input  logic         clk,
    input  logic         reset,

    // Request
    input  logic         req_valid,
    output logic         req_ready,
    input  logic [63:0]  a,
    input  logic [63:0]  b,
    input  logic [5:0]   opcode,    // 101xxx with opcode[2:0] selecting op

    // Response
    output logic         resp_valid,
    output logic [63:0]  result
);
    // Track in-flight op and remaining cycles
    typedef enum logic [1:0] {OP_ADD=2'd0, OP_SUB=2'd1, OP_MUL=2'd2, OP_DIV=2'd3} op_e;
    op_e        op_cur;
    logic [15:0] cycles_left;
    logic [63:0] a_reg, b_reg;

    // Ready when no op in flight
    assign req_ready = (cycles_left == 16'd0);

    // Decode opcode
    function op_e decode_op(input logic [5:0] op);
        if (op[5:3] == 3'b101) begin
            unique case (op[2:0])
                3'b000: return OP_ADD;
                3'b001: return OP_SUB;
                3'b010: return OP_MUL;
                3'b011: return OP_DIV;
                default: return OP_ADD;
            endcase
        end else begin
            return OP_ADD;
        end
    endfunction

    // Latency mapping
    function int op_latency(input op_e op);
        unique case (op)
            OP_ADD: return LATENCY_ADD;
            OP_SUB: return LATENCY_ADD;
            OP_MUL: return LATENCY_MUL;
            OP_DIV: return LATENCY_DIV;
            default: return LATENCY_ADD;
        endcase
    endfunction

    // Pipeline control
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            cycles_left <= 16'd0;
            a_reg       <= '0;
            b_reg       <= '0;
            op_cur      <= OP_ADD;
            resp_valid  <= 1'b0;
            result      <= '0;
        end else begin
            resp_valid <= 1'b0;

            if (req_valid && req_ready) begin
                a_reg       <= a;
                b_reg       <= b;
                op_cur      <= decode_op(opcode);
                cycles_left <= op_latency(decode_op(opcode));
            end else if (cycles_left != 16'd0) begin
                cycles_left <= cycles_left - 16'd1;

                if (cycles_left == 16'd1) begin
                    // Produce result next cycle
                    // Stub arithmetic: replace with actual FP IP outputs
                    unique case (op_cur)
                        OP_ADD: result <= fp_add_stub(a_reg, b_reg);
                        OP_SUB: result <= fp_sub_stub(a_reg, b_reg);
                        OP_MUL: result <= fp_mul_stub(a_reg, b_reg);
                        OP_DIV: result <= fp_div_stub(a_reg, b_reg);
                        default: result <= 64'd0;
                    endcase
                    resp_valid <= 1'b1;
                end
            end
        end
    end

    // Stubs: replace with IEEE-754 cores
    function automatic logic [63:0] fp_add_stub(input logic [63:0] xa, xb);
        // Stub uses $bitstoreal for simulation-only synthesis won't use these; replace in IP
        real ra, rb;
        ra = $bitstoreal(xa); rb = $bitstoreal(xb);
        return $realtobits(ra + rb);
    endfunction

    function automatic logic [63:0] fp_sub_stub(input logic [63:0] xa, xb);
        real ra, rb;
        ra = $bitstoreal(xa); rb = $bitstoreal(xb);
        return $realtobits(ra - rb);
    endfunction

    function automatic logic [63:0] fp_mul_stub(input logic [63:0] xa, xb);
        real ra, rb;
        ra = $bitstoreal(xa); rb = $bitstoreal(xb);
        return $realtobits(ra * rb);
    endfunction

    function automatic logic [63:0] fp_div_stub(input logic [63:0] xa, xb);
        real ra, rb;
        ra = $bitstoreal(xa); rb = $bitstoreal(xb);
        return $realtobits(ra / rb);
    endfunction

endmodule

module tb_cpu64;
    logic clk = 0, reset = 1;
    logic [31:0] instr_in;
    logic        instr_valid;
    logic [63:0] data_mem_rdata;
    logic [63:0] data_mem_wdata, data_mem_addr;
    logic        data_mem_we;

    cpu64_pipeline #(.USE_SIM_FP(1)) dut (
        .clk(clk),
        .reset(reset),
        .instr_in(instr_in),
        .instr_valid(instr_valid),
        .data_mem_rdata(data_mem_rdata),
        .data_mem_wdata(data_mem_wdata),
        .data_mem_addr(data_mem_addr),
        .data_mem_we(data_mem_we)
    );

    always #5 clk = ~clk;

    initial begin
        reset = 1;
        instr_valid = 0;
        instr_in = '0;
        data_mem_rdata = '0;
        #20 reset = 0;

        // Demo: send a FP ADD opcode: 101000 with rs/rt/rd fields
        // Encode: opcode[31:26]=101000, rs=1, rt=2, rd=3
        instr_in = {6'b101000, 5'd1, 5'd2, 5'd3, 11'd0}; instr_valid = 1;
        #10 instr_valid = 0;

        // Send an integer ADD: 100000
        instr_in = {6'b100000, 5'd4, 5'd5, 5'd6, 11'd0}; instr_valid = 1;
        #10 instr_valid = 0;

        #200 $finish;
    end
endmodule



