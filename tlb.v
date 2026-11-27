
module tlb
#(
    parameter TLBNUM = 16
)
(
    input  wire                      clk,

    // search port 0 (for fetch)
    input  wire [              18:0] s0_vppn,
    input  wire                      s0_va_bit12,
    input  wire [               9:0] s0_asid,
    output wire                      s0_found,
    output wire [              19:0] s0_ppn,
    output wire [               5:0] s0_ps,
    output wire [               1:0] s0_plv,
    output wire [               1:0] s0_mat,
    output wire                      s0_d,
    output wire                      s0_v,
    output wire [$clog2(TLBNUM)-1:0] s0_index,

    // search port 1 (for load/store)
    input  wire [              18:0] s1_vppn,
    input  wire                      s1_va_bit12,
    input  wire [               9:0] s1_asid,
    output wire                      s1_found,
    output wire [              19:0] s1_ppn,
    output wire [               5:0] s1_ps,
    output wire [               1:0] s1_plv,
    output wire [               1:0] s1_mat,
    output wire                      s1_d,
    output wire                      s1_v,
    output wire [$clog2(TLBNUM)-1:0] s1_index,

    // invtlb opcode
    input  wire                      invtlb_valid,
    input  wire [               4:0] invtlb_op,

    // write port
    input  wire                      we,
    input  wire [$clog2(TLBNUM)-1:0] w_index,
    input  wire                      w_e,
    input  wire [              18:0] w_vppn,
    input  wire [               5:0] w_ps,
    input  wire [               9:0] w_asid,
    input  wire                      w_g,
    input  wire [              19:0] w_ppn0,
    input  wire [               1:0] w_plv0,
    input  wire [               1:0] w_mat0,
    input  wire                      w_d0,
    input  wire                      w_v0,
    input  wire [              19:0] w_ppn1,
    input  wire [               1:0] w_plv1,
    input  wire [               1:0] w_mat1,
    input  wire                      w_d1,
    input  wire                      w_v1,

    // read port
    input  wire [$clog2(TLBNUM)-1:0] r_index,
    output wire                      r_e,
    output wire [              18:0] r_vppn,
    output wire [               5:0] r_ps,
    output wire [               9:0] r_asid,
    output wire                      r_g,
    output wire [              19:0] r_ppn0,
    output wire [               1:0] r_plv0,
    output wire [               1:0] r_mat0,
    output wire                      r_d0,
    output wire                      r_v0,
    output wire [              19:0] r_ppn1,
    output wire [               1:0] r_plv1,
    output wire [               1:0] r_mat1,
    output wire                      r_d1,
    output wire                      r_v1
);

reg                      tlb_e      [0:TLBNUM-1];
reg [              18:0] tlb_vppn   [0:TLBNUM-1];
reg [               5:0] tlb_ps     [0:TLBNUM-1];
reg [               9:0] tlb_asid   [0:TLBNUM-1];
reg                      tlb_g      [0:TLBNUM-1];
reg [              19:0] tlb_ppn0   [0:TLBNUM-1];
reg [               1:0] tlb_plv0   [0:TLBNUM-1];
reg [               1:0] tlb_mat0   [0:TLBNUM-1];
reg                      tlb_d0     [0:TLBNUM-1];
reg                      tlb_v0     [0:TLBNUM-1];
reg [              19:0] tlb_ppn1   [0:TLBNUM-1];
reg [               1:0] tlb_plv1   [0:TLBNUM-1];
reg [               1:0] tlb_mat1   [0:TLBNUM-1];
reg                      tlb_d1     [0:TLBNUM-1];
reg                      tlb_v1     [0:TLBNUM-1];

// PS 是页大小的 log2；本环境使用 12/21，也支持 22。
function page_match;
    input [18:0] query, entry;
    input [5:0] ps;
    begin
        case (ps)
            6'd12: page_match = (query == entry);
            6'd21: page_match = (query[18:9] == entry[18:9]);
            6'd22: page_match = (query[18:10] == entry[18:10]);
            default: page_match = 1'b0;
        endcase
    end
endfunction

wire [TLBNUM-1:0] match0, match1;
genvar i;
generate
for (i = 0; i < TLBNUM; i = i + 1) begin: entries
    wire asid_match = s1_asid == tlb_asid[i];
    wire vpn_match = page_match(s1_vppn, tlb_vppn[i], tlb_ps[i]);
    wire invalidate = (invtlb_op == 0 || invtlb_op == 1)
        || (invtlb_op == 2 && tlb_g[i])
        || (invtlb_op == 3 && !tlb_g[i])
        || (invtlb_op == 4 && !tlb_g[i] && asid_match)
        || (invtlb_op == 5 && !tlb_g[i] && asid_match && vpn_match)
        || (invtlb_op == 6 && (tlb_g[i] || asid_match) && vpn_match);
    assign match0[i] = tlb_e[i] && (tlb_g[i] || s0_asid == tlb_asid[i])
                      && page_match(s0_vppn, tlb_vppn[i], tlb_ps[i]);
    assign match1[i] = tlb_e[i] && (tlb_g[i] || asid_match) && vpn_match;
    // 接口没有 reset；使用前应写入或 INVTLB 清空。写同项优先于无效化。
    always @(posedge clk) begin
        if (we && w_index == i) begin
            tlb_e[i]     <= w_e;
            tlb_vppn[i]  <= w_vppn;
            tlb_ps[i]    <= w_ps;
            tlb_asid[i]  <= w_asid;
            tlb_g[i]     <= w_g;
            tlb_ppn0[i]  <= w_ppn0;
            tlb_plv0[i]  <= w_plv0;
            tlb_mat0[i]  <= w_mat0;
            tlb_d0[i]    <= w_d0;
            tlb_v0[i]    <= w_v0;
            tlb_ppn1[i]  <= w_ppn1;
            tlb_plv1[i]  <= w_plv1;
            tlb_mat1[i]  <= w_mat1;
            tlb_d1[i]    <= w_d1;
            tlb_v1[i]    <= w_v1;
        end else if (invtlb_valid && invalidate) begin
            tlb_e[i]     <= 1'b0;
        end
    end
end
endgenerate

assign r_e      = tlb_e[r_index];
assign r_vppn   = tlb_vppn[r_index];
assign r_ps     = tlb_ps[r_index];
assign r_asid   = tlb_asid[r_index];
assign r_g      = tlb_g[r_index];
assign r_ppn0   = tlb_ppn0[r_index];
assign r_plv0   = tlb_plv0[r_index];
assign r_mat0   = tlb_mat0[r_index];
assign r_d0     = tlb_d0[r_index];
assign r_v0     = tlb_v0[r_index];
assign r_ppn1   = tlb_ppn1[r_index];
assign r_plv1   = tlb_plv1[r_index];
assign r_mat1   = tlb_mat1[r_index];
assign r_d1     = tlb_d1[r_index];
assign r_v1     = tlb_v1[r_index];

// 匹配并行产生；正常软件保证唯一命中，多命中时选择最低索引。
reg [$clog2(TLBNUM)-1:0] index0;
integer j0;
always @(*) begin
    index0 = 0;
    for (j0 = TLBNUM-1; j0 >= 0; j0 = j0-1)
        if (match0[j0]) index0 = j0;
end
assign s0_found = |match0;
assign s0_index = index0;
wire odd0 = tlb_ps[index0] == 6'd12 ? s0_va_bit12 :
            tlb_ps[index0] == 6'd21 ? s0_vppn[8] : s0_vppn[9];
assign s0_ps    = s0_found ? tlb_ps[index0] : 6'b0;
assign s0_ppn   = s0_found ? (odd0 ? tlb_ppn1[index0] : tlb_ppn0[index0]) : 20'b0;
assign s0_plv   = s0_found ? (odd0 ? tlb_plv1[index0] : tlb_plv0[index0]) : 2'b0;
assign s0_mat   = s0_found ? (odd0 ? tlb_mat1[index0] : tlb_mat0[index0]) : 2'b0;
assign s0_d     = s0_found ? (odd0 ? tlb_d1[index0] : tlb_d0[index0]) : 1'b0;
assign s0_v     = s0_found ? (odd0 ? tlb_v1[index0] : tlb_v0[index0]) : 1'b0;

// 匹配并行产生；正常软件保证唯一命中，多命中时选择最低索引。
reg [$clog2(TLBNUM)-1:0] index1;
integer j1;
always @(*) begin
    index1 = 0;
    for (j1 = TLBNUM-1; j1 >= 0; j1 = j1-1)
        if (match1[j1]) index1 = j1;
end
assign s1_found = |match1;
assign s1_index = index1;
wire odd1 = tlb_ps[index1] == 6'd12 ? s1_va_bit12 :
            tlb_ps[index1] == 6'd21 ? s1_vppn[8] : s1_vppn[9];
assign s1_ps    = s1_found ? tlb_ps[index1] : 6'b0;
assign s1_ppn   = s1_found ? (odd1 ? tlb_ppn1[index1] : tlb_ppn0[index1]) : 20'b0;
assign s1_plv   = s1_found ? (odd1 ? tlb_plv1[index1] : tlb_plv0[index1]) : 2'b0;
assign s1_mat   = s1_found ? (odd1 ? tlb_mat1[index1] : tlb_mat0[index1]) : 2'b0;
assign s1_d     = s1_found ? (odd1 ? tlb_d1[index1] : tlb_d0[index1]) : 1'b0;
assign s1_v     = s1_found ? (odd1 ? tlb_v1[index1] : tlb_v0[index1]) : 1'b0;

endmodule
