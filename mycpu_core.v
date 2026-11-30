`include "mycpu.vh"

module mycpu_core(
    input  wire        clk,
    input  wire        resetn,

    // inst sram interface
    output wire        inst_sram_req,
    output wire        inst_sram_wr,
    output wire [ 1:0] inst_sram_size,
    input  wire        inst_sram_addr_ok,
    input  wire        inst_sram_data_ok,
    output wire [ 3:0] inst_sram_wstrb,
    output wire [31:0] inst_sram_addr,
    output wire [31:0] inst_sram_wdata,
    input  wire [31:0] inst_sram_rdata,
    // data sram interface
    output wire        data_sram_req,
    output wire        data_sram_wr,
    output wire [ 1:0] data_sram_size,
    input  wire        data_sram_addr_ok,
    input  wire        data_sram_data_ok,
    output wire [ 3:0] data_sram_wstrb,
    output wire [31:0] data_sram_addr,
    output wire [31:0] data_sram_wdata,
    input  wire [31:0] data_sram_rdata,
    // trace debug interface
    output wire [31:0] debug_wb_pc,
    output wire [ 3:0] debug_wb_rf_we,
    output wire [ 4:0] debug_wb_rf_wnum,
    output wire [31:0] debug_wb_rf_wdata
);
wire inst_req_core, data_req_core;
assign inst_sram_req = inst_req_core && resetn;
assign data_sram_req = data_req_core && resetn;
reg         reset;
always @(posedge clk) reset <= ~resetn;

// WB统一访问CSR；CSR返回旧值给WB，并提供ertn的返回地址给IF。
wire        ertn_flush;             // WB -> 各流水级/CSR：返回生效，取消年轻指令并恢复状态
wire [31:0] ertn_entry;             // CSR -> IF：返回目标地址，后续由ERA提供
wire        wb_ex;                  // WB -> 各流水级/CSR：正式报告任意异常或中断。
wire [31:0] WB_pc;
wire [ 5:0] wb_ecode;               // WB -> CSR：异常一级编码。
wire [ 8:0] wb_esubcode;            // WB -> CSR：异常子码。
wire [31:0] ex_entry;               // CSR -> IF：EENTRY异常入口。
wire        mem_ex;                 // MEM -> EX：前面的指令已检测到异常；在它到WB处理前，禁止EX发出访存和除法请求
wire        WB_allowin;
wire        has_int;                // CSR -> ID：当前有需要响应的中断
wire [31:0] wb_vaddr;               // WB -> CSR：异常访问的原始虚地址
// 这三个信号通知ID：前面的CSR写指令或ertn将改变中断使能/状态，目前还不能使用新状态。
// ID需暂停发射，等CSR在WB更新后再判断中断；ertn生效时则直接取消ID中的旧路径指令。
wire        int_state_pending_EX;   // EX -> ID：相关指令还在EX，修改尚未生效
wire        int_state_pending_MEM;  // MEM -> ID：相关指令已到MEM，修改仍未生效
wire        int_state_pending_WB;   // WB -> ID：本周期结束的时钟沿才更新，ID本拍仍须等待
wire        csr_re;                 // WB -> CSR：有效的读请求
wire        csr_we;                 // WB -> CSR：有效的写请求
wire [`CSR_NUM_WD-1:0] csr_num;     // WB -> CSR：读写共用的编号
wire [31:0] csr_rvalue;             // CSR -> WB：更新前的旧值，写回rd并供WB前递使用
wire [31:0] csr_wmask;              // WB -> CSR：逐位写掩码
wire [31:0] csr_wvalue;             // WB -> CSR：来自原GR[rd]的写入数据
// EX/MEM反馈给ID的指令类型标记，均已结合所在级的valid。
wire        csr_in_EX;              // CSR返回值尚未就绪，相关的ID指令需等待
wire        csr_in_MEM;             // CSR仍需等到WB才能提供返回值
wire        ertn_in_MEM;            // MEM -> EX：禁止年轻访存或除法请求，等待WB统一清空

// TLB维护指令与CSR的连接
wire        wb_refetch;
wire        refetch_in_MEM;
wire        mmu_state_pending_EX;
wire        mmu_state_pending_MEM;
wire        mmu_state_pending_WB;
wire        tlbsrch_pending_MEM;
wire        tlbsrch_pending_WB; 
wire        tlbsrch_we;
wire        tlbsrch_found;
wire [`TLB_IDX_WD-1:0] tlbsrch_index;
wire        tlbrd_we;
wire        tlbwr_we;
wire        tlbfill_we;
wire        invtlb_valid;
wire [ 4:0] invtlb_op; 
// 用于地址翻译模式的选择
wire        csr_mapped;
wire [ 1:0] csr_plv;
wire [31:0] csr_dmw0;
wire [31:0] csr_dmw1;

wire [18:0] csr_tlbehi_vppn;
wire [ 9:0] csr_asid;
wire [`TLB_IDX_WD-1:0] csr_tlbidx_index;
wire [ 5:0] csr_tlbidx_ps;
wire [31:0] csr_tlbelo0;
wire [31:0] csr_tlbelo1;
wire        tlb_w_e; 
// search port 0(取指)
wire        s0_found;
wire [19:0] s0_ppn;
wire [ 5:0] s0_ps;
wire [ 1:0] s0_plv;
wire        s0_v;
// search port 1(访存)
wire [18:0] s1_vppn;
wire        s1_va_bit12;
wire [ 9:0] s1_asid;
wire        s1_found;
wire [19:0] s1_ppn;
wire [ 5:0] s1_ps;
wire [ 1:0] s1_plv;
wire        s1_d;
wire        s1_v;
wire [`TLB_IDX_WD-1:0] s1_index;
wire        r_e; 
wire [18:0] r_vppn;
wire [ 5:0] r_ps;
wire [ 9:0] r_asid;
wire        r_g;
wire [19:0] r_ppn0;
wire [ 1:0] r_plv0;
wire [ 1:0] r_mat0;
wire        r_d0;
wire        r_v0;
wire [19:0] r_ppn1;
wire [ 1:0] r_plv1;
wire [ 1:0] r_mat1;
wire        r_d1;
wire        r_v1;
// 自由运行的LFSR(每拍更新的 16 位线性反馈移位寄存器)为TLBFILL提供硬件伪随机替换索引，低4位覆盖16项。
reg [15:0] tlb_random;
always @(posedge clk) begin
    if (reset)
        tlb_random <= 16'h0001;
    else
        tlb_random <= {tlb_random[14:0], tlb_random[15] ^ tlb_random[13] ^ tlb_random[12] ^ tlb_random[10]};
end

csr u_csr (
    .clk                (clk                ),
    .reset              (reset              ),
    .coreid_in          (32'b0              ),
    
    .csr_re             (csr_re             ),
    .csr_num            (csr_num            ),
    .csr_rvalue         (csr_rvalue         ),
    .csr_we             (csr_we             ),
    .csr_wmask          (csr_wmask          ),
    .csr_wvalue         (csr_wvalue         ),
    .hw_int             (8'h00              ),
    .has_int            (has_int            ),
    
    .wb_ex              (wb_ex              ),
    .wb_pc              (WB_pc              ),
    .wb_vaddr           (wb_vaddr           ),
    .wb_ecode           (wb_ecode           ),
    .wb_esubcode        (wb_esubcode        ),
    
    .ex_entry           (ex_entry           ),
    
    .ertn_flush         (ertn_flush         ),
    .ertn_entry         (ertn_entry         ),
    
    .tlbsrch_we         (tlbsrch_we         ),
    .tlbsrch_found      (tlbsrch_found      ),
    .tlbsrch_index      (tlbsrch_index      ),
    .tlbrd_we           (tlbrd_we           ),
    
    .r_e                (r_e                ),
    .r_vppn             (r_vppn             ),
    .r_ps               (r_ps               ),
    .r_asid             (r_asid             ),
    .r_g                (r_g                ),
    .r_ppn0             (r_ppn0             ),
    .r_plv0             (r_plv0             ),
    .r_mat0             (r_mat0             ),
    .r_d0               (r_d0               ),
    .r_v0               (r_v0               ),
    .r_ppn1             (r_ppn1             ), 
    .r_plv1             (r_plv1             ), 
    .r_mat1             (r_mat1             ), 
    .r_d1               (r_d1               ), 
    .r_v1               (r_v1               ),
    
    .csr_mapped         (csr_mapped         ),
    .csr_plv            (csr_plv            ),
    .csr_dmw0           (csr_dmw0           ),
    .csr_dmw1           (csr_dmw1           ),
    
    .csr_tlbidx_index   (csr_tlbidx_index   ),
    .csr_tlbidx_ps      (csr_tlbidx_ps      ),
    .csr_tlbehi_vppn    (csr_tlbehi_vppn    ),
    .csr_asid           (csr_asid           ),
    .csr_tlbelo0        (csr_tlbelo0        ),
    .csr_tlbelo1        (csr_tlbelo1        ),
    .tlb_w_e            (tlb_w_e            )
    );

// pre-IF 和 EX 分别提供虚地址，只有送到类 SRAM 接口的地址(即core文件的地址接口)使用物理地址。
wire [31:0] inst_vaddr; // pre-IF发出的虚址
wire [31:0] data_vaddr; // EX级发出的访存虚址
wire        dmw0_plv_allowed;   // 直接映射模式配置窗口中的特权级判断
wire        dmw1_plv_allowed;
wire        inst_dmw0_hit;      // 取指虚址是否命中直接映射
wire        inst_dmw1_hit;      
wire        inst_use_tlb;       // 取指虚址是否要用页表映射模式翻译（即查tlb）
wire        data_dmw0_hit;      // 访存虚址是否命中直接映射
wire        data_dmw1_hit;
wire        data_use_tlb;       // 访存虚址是否要用页表映射模式翻译
wire [31:0] inst_tlb_paddr;     // 取指虚址通过tlb查到的物理地址
wire [31:0] data_tlb_paddr;     // 访存虚址通过tlb查到的物理地址
wire [`INST_TLB_EXC_WD-1:0] inst_tlb_exception_flags;
wire [`DATA_TLB_EXC_WD-1:0] data_tlb_exception_flags;

assign dmw0_plv_allowed = (csr_plv == 2'd0 && csr_dmw0[0]) ||
                          (csr_plv == 2'd3 && csr_dmw0[3]);
assign dmw1_plv_allowed = (csr_plv == 2'd0 && csr_dmw1[0]) ||
                          (csr_plv == 2'd3 && csr_dmw1[3]);

assign inst_dmw0_hit = dmw0_plv_allowed && (inst_vaddr[31:29] == csr_dmw0[31:29]);
assign inst_dmw1_hit = dmw1_plv_allowed && (inst_vaddr[31:29] == csr_dmw1[31:29]);
assign data_dmw0_hit = dmw0_plv_allowed && (data_vaddr[31:29] == csr_dmw0[31:29]);
assign data_dmw1_hit = dmw1_plv_allowed && (data_vaddr[31:29] == csr_dmw1[31:29]);
assign inst_use_tlb  = csr_mapped && !inst_dmw0_hit && !inst_dmw1_hit;
assign data_use_tlb  = csr_mapped && !data_dmw0_hit && !data_dmw1_hit;

// TLB 命中时，PS 只能为 12 或 21
assign inst_tlb_paddr = (s0_ps == 6'd12) ? {s0_ppn,       inst_vaddr[11:0]} :
                                           {s0_ppn[19:9], inst_vaddr[20:0]};

assign data_tlb_paddr = (s1_ps == 6'd12) ? {s1_ppn,       data_vaddr[11:0]} :
                                           {s1_ppn[19:9], data_vaddr[20:0]};

// 真正的物理地址的选择（从IF级和EX级拿到顶层文件core中）
assign inst_sram_addr = !csr_mapped   ? inst_vaddr :
                        inst_dmw0_hit ? {csr_dmw0[27:25], inst_vaddr[28:0]} :
                        inst_dmw1_hit ? {csr_dmw1[27:25], inst_vaddr[28:0]} :
                                        inst_tlb_paddr;
assign data_sram_addr = !csr_mapped   ? data_vaddr :
                        data_dmw0_hit ? {csr_dmw0[27:25], data_vaddr[28:0]} :
                        data_dmw1_hit ? {csr_dmw1[27:25], data_vaddr[28:0]} :
                                        data_tlb_paddr;

// 同一次访问的 TLB 异常条件互斥，每个后续分支都以前面的检查通过为前提。
// 这里!..._use_tlb包括直接映射模式命中或者直接地址翻译模式(DMW hit已经包含了检查权限，直接地址翻译不需要检查权限)
assign inst_tlb_exception_flags = !inst_use_tlb ? 3'b0   :
                                  !s0_found     ? 3'b100 :
                                  !s0_v         ? 3'b010 :
                                                 {2'b0, csr_plv > s0_plv};
assign data_tlb_exception_flags = (!data_use_tlb    )   ? 5'b0      :
                                  (!s1_found        )   ? 5'b10000  :
                                  (!s1_v            )   ? ((data_sram_wr) ? 5'b00100 : 5'b01000) :
                                  (csr_plv > s1_plv )   ? 5'b00010  :
                                                         {4'b0, data_sram_wr && !s1_d};

// 端口 0 用候选虚拟 PC 查找。端口 1 由 EX 在普通访存、TLBSRCH 和 INVTLB 之间选择。
tlb #(.TLBNUM(`TLBNUM)) u_tlb (
    .clk            (clk                    ),
    // search port 0:取指
    .s0_vppn        (inst_vaddr[31:13]      ),
    .s0_va_bit12    (inst_vaddr[12]         ),
    .s0_asid        (csr_asid               ),
    .s0_found       (s0_found               ),
    .s0_index       (),
    .s0_ppn         (s0_ppn                 ),
    .s0_ps          (s0_ps                  ),
    .s0_plv         (s0_plv                 ),
    .s0_mat         (),
    .s0_d           (),
    .s0_v           (s0_v                   ),
    
    // search port 1:访存
    .s1_vppn        (s1_vppn                ),
    .s1_va_bit12    (s1_va_bit12            ),
    .s1_asid        (s1_asid                ),
    .s1_found       (s1_found               ),
    .s1_index       (s1_index               ),
    .s1_ppn         (s1_ppn                 ),
    .s1_ps          (s1_ps                  ),
    .s1_plv         (s1_plv                 ),
    .s1_mat         (),
    .s1_d           (s1_d                   ),
    .s1_v           (s1_v                   ),
    
    // INVTLB
    .invtlb_valid   (invtlb_valid           ),
    .invtlb_op      (invtlb_op              ),    
    
    // write
    .we             (tlbwr_we || tlbfill_we ),
    .w_index        (tlbfill_we ? tlb_random[`TLB_IDX_WD-1:0] : csr_tlbidx_index),
    .w_e            (tlb_w_e                ),
    .w_vppn         (csr_tlbehi_vppn        ),
    .w_ps           (csr_tlbidx_ps          ),
    .w_asid         (csr_asid               ),
    .w_g            (csr_tlbelo0[6] && csr_tlbelo1[6]),
    .w_ppn0         (csr_tlbelo0[27:8]      ),
    .w_plv0         (csr_tlbelo0[3:2]       ),
    .w_mat0         (csr_tlbelo0[5:4]       ),
    .w_d0           (csr_tlbelo0[1]         ),
    .w_v0           (csr_tlbelo0[0]         ),
    .w_ppn1         (csr_tlbelo1[27:8]      ),
    .w_plv1         (csr_tlbelo1[3:2]       ),
    .w_mat1         (csr_tlbelo1[5:4]       ),
    .w_d1           (csr_tlbelo1[1]         ),
    .w_v1           (csr_tlbelo1[0]         ),
    
    // read
    .r_index        (csr_tlbidx_index       ),
    .r_e            (r_e                    ),
    .r_vppn         (r_vppn                 ),
    .r_ps           (r_ps                   ),
    .r_asid         (r_asid                 ),
    .r_g            (r_g                    ), 
    .r_ppn0         (r_ppn0                 ),
    .r_plv0         (r_plv0                 ),
    .r_mat0         (r_mat0                 ),
    .r_d0           (r_d0                   ),
    .r_v0           (r_v0                   ),
    .r_ppn1         (r_ppn1                 ),
    .r_plv1         (r_plv1                 ),
    .r_mat1         (r_mat1                 ),
    .r_d1           (r_d1                   ),
    .r_v1           (r_v1                   )
);

wire        br_stall;
wire        br_taken;
wire [31:0] br_target;
wire        ID_allowin;
wire        IF_to_ID_valid;
wire [`IF_TO_ID_BUS_WD-1:0] IF_to_ID_bus;
wire         br_taken_cancel;
IF_stage u_IF_stage (
    .wb_refetch         (wb_refetch             ),
    .refetch_pc         (WB_pc                  ),
    .clk                (clk                    ),
    .reset              (reset                  ),
    .wb_ex              (wb_ex                  ),
    .ex_entry           (ex_entry               ),
    .ertn_flush         (ertn_flush             ),
    .ertn_entry         (ertn_entry             ),
    .br_stall           (br_stall               ),
    .br_taken           (br_taken               ),
    .br_target          (br_target              ),
    .ID_allowin         (ID_allowin             ),
    .IF_to_ID_valid     (IF_to_ID_valid         ),
    .inst_sram_addr_ok  (inst_sram_addr_ok      ),
    .inst_sram_data_ok  (inst_sram_data_ok      ),
    .inst_sram_wr       (inst_sram_wr           ),
    .inst_sram_size     (inst_sram_size         ),
    .inst_sram_rdata    (inst_sram_rdata        ),
    .inst_sram_wdata    (inst_sram_wdata        ),
    .inst_vaddr         (inst_vaddr             ),
    .inst_tlb_exception_flags(inst_tlb_exception_flags),
    .inst_sram_req      (inst_req_core          ),
    .inst_sram_wstrb    (inst_sram_wstrb        ),
    .IF_to_ID_bus       (IF_to_ID_bus           ),
    .br_taken_cancel    (br_taken_cancel        )
    );

wire         EX_allowin;
wire [`ID_TO_EX_BUS_WD-1:0] ID_to_EX_bus;
wire         ID_to_EX_valid;
wire         WB_rf_we;
wire [  4:0] WB_rf_waddr;
wire [ 31:0] WB_rf_wdata;

wire         EX_valid;
wire [  4:0] EX_dest;
wire         EX_rf_we;
wire         load_in_EX;
wire [ 31:0] EX_wdata_forward;

wire         load_in_MEM;
wire         ms_forward_ready;
wire         MEM_valid;
wire [  4:0] MEM_dest;
wire         MEM_rf_we;
wire [ 31:0] MEM_wdata_forward;
wire         WB_valid;
ID_stage u_ID_stage (
    .wb_refetch         (wb_refetch       ),
    .mmu_state_pending_EX(mmu_state_pending_EX),
    .mmu_state_pending_MEM(mmu_state_pending_MEM), 
    .mmu_state_pending_WB(mmu_state_pending_WB),

    .clk                (clk              ),
    .reset              (reset            ),
    .wb_ex              (wb_ex            ),
    .ertn_flush         (ertn_flush       ),
    .has_int            (has_int          ),
    .int_state_pending_EX (int_state_pending_EX),
    .int_state_pending_MEM(int_state_pending_MEM),
    .int_state_pending_WB (int_state_pending_WB),
    .IF_to_ID_valid     (IF_to_ID_valid   ),
    .IF_to_ID_bus       (IF_to_ID_bus     ),
    .EX_allowin         (EX_allowin       ),
    .ID_to_EX_bus       (ID_to_EX_bus     ),
    .ID_to_EX_valid     (ID_to_EX_valid   ),
    .ID_allowin         (ID_allowin       ),
    .WB_rf_we           (WB_rf_we         ),
    .WB_rf_waddr        (WB_rf_waddr      ),
    .WB_rf_wdata        (WB_rf_wdata      ),

    .br_taken           (br_taken         ),
    .br_target          (br_target        ),
    .br_stall           (br_stall         ),

    .EX_valid           (EX_valid         ),
    .EX_dest            (EX_dest          ),
    .EX_rf_we           (EX_rf_we         ),
    .load_in_EX         (load_in_EX       ),
    .csr_in_EX          (csr_in_EX        ),
    .EX_wdata_forward   (EX_wdata_forward ),

    .MEM_valid          (MEM_valid        ),
    .load_in_MEM        (load_in_MEM      ),
    .ms_forward_ready   (ms_forward_ready ),
    .MEM_dest           (MEM_dest         ),
    .MEM_rf_we          (MEM_rf_we        ),
    .csr_in_MEM         (csr_in_MEM       ),
    .MEM_wdata_forward  (MEM_wdata_forward),

    .WB_valid           (WB_valid         ),

    .br_taken_cancel    (br_taken_cancel  )
    );

wire         MEM_allowin;
wire         EX_to_MEM_valid;
wire [`EX_TO_MEM_BUS_WD-1:0] EX_to_MEM_bus;
wire         EX_data_sram_req;
wire [  3:0] EX_data_sram_wstrb;
wire [ 31:0] EX_data_sram_wdata;
EX_stage u_EX_stage (
    .wb_refetch         (wb_refetch         ),
    .refetch_in_MEM     (refetch_in_MEM     ),
    .tlbsrch_pending_MEM(tlbsrch_pending_MEM),
    .tlbsrch_pending_WB (tlbsrch_pending_WB ),
    .csr_tlbehi_vppn    (csr_tlbehi_vppn    ),
    .csr_asid           (csr_asid           ),
    .s1_vppn            (s1_vppn            ),
    .s1_va_bit12        (s1_va_bit12        ),
    .s1_asid            (s1_asid            ),
    .s1_found           (s1_found           ), 
    .s1_index           (s1_index           ),
    .invtlb_valid       (invtlb_valid       ), 
    .invtlb_op          (invtlb_op          ),
    .mmu_state_pending_EX(mmu_state_pending_EX),

    .clk                (clk                ),
    .reset              (reset              ),
    .wb_ex              (wb_ex              ),
    .mem_ex             (mem_ex             ),
    .ertn_flush         (ertn_flush         ),
    .ertn_in_MEM        (ertn_in_MEM        ),
    .ID_to_EX_bus       (ID_to_EX_bus       ),
    .ID_to_EX_valid     (ID_to_EX_valid     ),
    .MEM_allowin        (MEM_allowin        ),
    .EX_allowin         (EX_allowin         ),
    .EX_to_MEM_valid    (EX_to_MEM_valid    ),
    .EX_to_MEM_bus      (EX_to_MEM_bus      ),
    .EX_data_sram_addr_ok(data_sram_addr_ok ),
    .EX_data_sram_wr    (data_sram_wr       ),
    .EX_data_sram_size  (data_sram_size     ),
    .EX_data_sram_req   (EX_data_sram_req   ),
    .EX_data_sram_wstrb (EX_data_sram_wstrb ),
    .data_vaddr         (data_vaddr         ),
    .data_tlb_exception_flags(data_tlb_exception_flags),
    .EX_data_sram_wdata (EX_data_sram_wdata ),
    .es_valid           (EX_valid           ),
    .es_dest            (EX_dest            ),
    .es_rf_we           (EX_rf_we           ),
    .load_in_EX         (load_in_EX         ),
    .EX_wdata_forward   (EX_wdata_forward   ),
    .csr_in_EX          (csr_in_EX          ),
    .int_state_pending_EX(int_state_pending_EX)
    );
assign data_req_core         = EX_data_sram_req;
assign data_sram_wstrb         = EX_data_sram_wstrb;
assign data_sram_wdata      = EX_data_sram_wdata;

wire [31:0] MEM_data_sram_rdata;
wire        MEM_to_WB_valid;
wire [`MEM_TO_WB_BUS_WD-1:0] MEM_to_WB_bus;
MEM_stage u_MEM_stage (
    .wb_refetch             (wb_refetch             ),
    .refetch_in_MEM         (refetch_in_MEM         ),
    .mmu_state_pending_MEM  (mmu_state_pending_MEM  ),
    .tlbsrch_pending_MEM    (tlbsrch_pending_MEM    ),

    .clk                    (clk                    ),
    .reset                  (reset                  ),
    .wb_ex                  (wb_ex                  ),
    .ertn_flush             (ertn_flush             ),

    .EX_to_MEM_valid        (EX_to_MEM_valid        ),
    .WB_allowin             (WB_allowin             ),
    .EX_to_MEM_bus          (EX_to_MEM_bus          ),
    .MEM_data_sram_data_ok(data_sram_data_ok),
    .load_in_MEM(load_in_MEM),
    .ms_forward_ready(ms_forward_ready),
    .MEM_data_sram_rdata    (MEM_data_sram_rdata    ),

    .MEM_allowin            (MEM_allowin            ),
    .MEM_to_WB_valid        (MEM_to_WB_valid        ),
    .MEM_to_WB_bus          (MEM_to_WB_bus          ),

    .ms_valid               (MEM_valid              ),
    .ms_dest                (MEM_dest               ),
    .ms_rf_we               (MEM_rf_we              ),
    .MEM_wdata_forward      (MEM_wdata_forward      ),
    .csr_in_MEM             (csr_in_MEM             ),
    .ertn_in_MEM            (ertn_in_MEM            ),
    .mem_ex                 (mem_ex                 ),
    .int_state_pending_MEM  (int_state_pending_MEM  )
    );
assign MEM_data_sram_rdata  = data_sram_rdata;

wire [ 4:0] WB_dest;
wire [31:0] WB_res;
WB_stage u_WB_stage (
    .wb_refetch             (wb_refetch             ),
    .mmu_state_pending_WB   (mmu_state_pending_WB   ),
    .tlbsrch_pending_WB     (tlbsrch_pending_WB     ),
    .tlbsrch_we             (tlbsrch_we             ),
    .tlbsrch_found          (tlbsrch_found          ),
    .tlbsrch_index          (tlbsrch_index          ),
    .tlbrd_we               (tlbrd_we               ),
    .tlbwr_we               (tlbwr_we               ),
    .tlbfill_we             (tlbfill_we             ),

    .clk                (clk            ),
    .reset              (reset          ),
    .MEM_to_WB_valid    (MEM_to_WB_valid),
    .MEM_to_WB_bus      (MEM_to_WB_bus  ),
    .WB_allowin         (WB_allowin     ),
    .WB_pc              (WB_pc          ),
    .WB_rf_we           (WB_rf_we       ),
    .WB_dest            (WB_dest        ),
    .WB_res             (WB_res         ),
    .ws_valid           (WB_valid       ),
    .csr_re             (csr_re         ),
    .csr_we             (csr_we         ),
    .csr_num            (csr_num        ),
    .csr_wmask          (csr_wmask      ),
    .csr_wvalue         (csr_wvalue     ),
    .csr_rvalue         (csr_rvalue     ),
    .ertn_flush         (ertn_flush     ),
    .wb_ex              (wb_ex          ),
    .wb_ecode           (wb_ecode       ),
    .wb_esubcode        (wb_esubcode    ),
    .wb_vaddr           (wb_vaddr       ),
    .int_state_pending_WB(int_state_pending_WB)
    );
assign WB_rf_wdata          = WB_res;
assign WB_rf_waddr          = WB_dest;

assign debug_wb_pc          = WB_pc;
assign debug_wb_rf_we       = {4{WB_rf_we}};
assign debug_wb_rf_wnum     = WB_dest;
assign debug_wb_rf_wdata    = WB_res;

endmodule
