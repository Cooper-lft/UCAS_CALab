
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
    output wire [$clog2(TLBNUM)-1:0] s0_index,  // 关键字$clog2()是对括号内的数以2为底取对数的结果向上取整(ceiling)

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

reg        tlb_e      [0:TLBNUM-1];
reg [18:0] tlb_vppn   [0:TLBNUM-1];
reg [ 5:0] tlb_ps     [0:TLBNUM-1];
reg [ 9:0] tlb_asid   [0:TLBNUM-1];
reg        tlb_g      [0:TLBNUM-1];
reg [19:0] tlb_ppn0   [0:TLBNUM-1];
reg [ 1:0] tlb_plv0   [0:TLBNUM-1];
reg [ 1:0] tlb_mat0   [0:TLBNUM-1];
reg        tlb_d0     [0:TLBNUM-1];
reg        tlb_v0     [0:TLBNUM-1];
reg [19:0] tlb_ppn1   [0:TLBNUM-1];
reg [ 1:0] tlb_plv1   [0:TLBNUM-1];
reg [ 1:0] tlb_mat1   [0:TLBNUM-1];
reg        tlb_d1     [0:TLBNUM-1];
reg        tlb_v1     [0:TLBNUM-1];

// LoongArch32 精简版支持 PS=12 和 PS=21，分别对应单页 4 KB 和 2 MB。
// 这里的function是可综合的，本质上是封装组合逻辑。按 PS 选择虚双页号的比较范围。
function page_match;            // verilog函数写法，这里没有显式声明返回值page_match的位宽(在关键字function和函数名之间声明)，则默认为1bit
    input [18:0] query, entry;  // query是待查找的虚双页号， entry是TLB表项中记录的虚双页号
    input [5:0] ps;             // TLB表项中记录的页大小（2的幂数）
    begin
        case (ps)
            6'd12: page_match = (query == entry);
            6'd21: page_match = (query[18:9] == entry[18:9]);
            default: page_match = 1'b0;
        endcase
    end
endfunction

// generate-for循环语句，用于在模块内部批量生成重复的硬件结构，generate-for在设计展开阶段执行，而不是在硬件运行时执行（空间展开）
// 对每个TLB表项生成一个查找比较，无效化判断和寄存器写入逻辑
wire [TLBNUM-1:0] match0, match1;
wire [31:0] s1_entry_data [0:TLBNUM-1];
wire [31:0] s1_read_data;
genvar i;
generate
    for (i = 0; i < TLBNUM; i = i + 1) begin: entries   //  块名称：entries(为生成的代码块指定名称).最终会展开成entries[0],entries[1]等代码块名称，因此这里虽然不同代码块声明了同名变量，但是互不影响
        // 在声明时赋值，这里是连续赋值，等同于先声明wire后再assign
        wire asid_match = s1_asid == tlb_asid[i];
        wire vpn_match  = page_match(s1_vppn, tlb_vppn[i], tlb_ps[i]);  // 调用函数，获取返回值
        wire invalidate = (invtlb_op == 0 || invtlb_op == 1)
            || (invtlb_op == 2 && tlb_g[i])
            || (invtlb_op == 3 && !tlb_g[i])
            || (invtlb_op == 4 && !tlb_g[i] && asid_match)
            || (invtlb_op == 5 && !tlb_g[i] && asid_match   && vpn_match)
            || (invtlb_op == 6 && (tlb_g[i] || asid_match)  && vpn_match);
        assign match0[i] = tlb_e[i] && (tlb_g[i] || s0_asid == tlb_asid[i])
                                    && page_match(s0_vppn, tlb_vppn[i], tlb_ps[i]);
        assign match1[i] = tlb_e[i] && (tlb_g[i] || asid_match) && vpn_match;

        // 用每项自身的 PS 并行选奇偶页，命中多项时仍只取最低索引。
        wire s1_odd_page = (tlb_ps[i] == 6'd21) ? s1_vppn[8] : s1_va_bit12;
        wire s1_entry_selected;
        if (i == 0) begin : first_s1_entry
            assign s1_entry_selected = match1[i];
        end else begin : later_s1_entry
            assign s1_entry_selected = match1[i] && !(|match1[i-1:0]);
        end
        assign s1_entry_data[i] = {32{s1_entry_selected}} & {
            tlb_ps[i],
            s1_odd_page ? tlb_ppn1[i] : tlb_ppn0[i],
            s1_odd_page ? tlb_plv1[i] : tlb_plv0[i],
            s1_odd_page ? tlb_mat1[i] : tlb_mat0[i],
            s1_odd_page ? tlb_d1[i]   : tlb_d0[i],
            s1_odd_page ? tlb_v1[i]   : tlb_v0[i]
        };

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
assign  s0_found = |match0;
assign  s0_index = index0;
wire    odd0 = (tlb_ps[index0] == 6'd21) ? s0_vppn[8] : s0_va_bit12;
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
// 按位归约已选表项。未命中时所有表项都输出零。
genvar s1_bit, s1_entry;
generate
    for (s1_bit = 0; s1_bit < 32; s1_bit = s1_bit + 1) begin : s1_data_bits
        wire [TLBNUM-1:0] entry_bits;
        for (s1_entry = 0; s1_entry < TLBNUM; s1_entry = s1_entry + 1) begin : s1_entries
            assign entry_bits[s1_entry] = s1_entry_data[s1_entry][s1_bit];
        end
        assign s1_read_data[s1_bit] = |entry_bits;
    end
endgenerate
assign {s1_ps, s1_ppn, s1_plv, s1_mat, s1_d, s1_v} = s1_read_data;

endmodule
