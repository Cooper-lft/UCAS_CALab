`include "mycpu.vh"

module EX_stage (
    input  wire        clk,
    input  wire        reset,
    input  wire        wb_ex,       // WB提交异常，清空EX并屏蔽所有请求
    input  wire        mem_ex,      // MEM中有任意有效异常，年轻指令不得提前访存
    input  wire        ertn_flush,  // 来自WB：清除本级valid及除法控制状态，并禁止访存
    input  wire        ertn_in_MEM, // MEM中有有效ertn，禁止EX年轻指令发出访存或除法请求

    input  wire        wb_refetch,           // WB重取清空
    input  wire        refetch_in_MEM,       // MEM已有重取记录，禁止年轻指令产生执行效果
    input  wire        tlbsrch_pending_MEM,  // MEM将写ASID/TLBEHI或执行TLBRD
    input  wire        tlbsrch_pending_WB,   // WB更新尚未在时钟沿生效
    input  wire [18:0] csr_tlbehi_vppn,      // TLBSRCH使用的虚双页号
    input  wire [ 9:0] csr_asid,             // 当前地址空间标识
    output wire [18:0] s1_vppn,              // 访存、TLBSRCH和INVTLB复用查找端口1
    output wire        s1_va_bit12,
    output wire [ 9:0] s1_asid,
    input  wire        s1_found,
    input  wire [`TLB_IDX_WD-1:0] s1_index,
    output wire        invtlb_valid,        // 仅本条有效INVTLB离开EX时无效化
    output wire [ 4:0] invtlb_op,
    output wire        mmu_state_pending_EX,

    input  wire [`ID_TO_EX_BUS_WD-1:0] ID_to_EX_bus,
    input  wire         ID_to_EX_valid,
    input  wire         MEM_allowin,

    output wire         EX_allowin,
    output wire         EX_to_MEM_valid,
    output wire [`EX_TO_MEM_BUS_WD-1:0] EX_to_MEM_bus,
    output wire         EX_data_sram_req,
    output wire         EX_data_sram_wr,
    output wire [  1:0] EX_data_sram_size,
    input  wire         EX_data_sram_addr_ok,
    output wire [  3:0] EX_data_sram_wstrb,
    output wire [ 31:0] data_vaddr,  // ALU 算出的访存虚地址
    input  wire [`DATA_TLB_EXC_WD-1:0] data_tlb_exception_flags, // core 给出的 {TLBR, PIL, PIS, PPI, PME}
    output wire [ 31:0] EX_data_sram_wdata,

    // data_harzard detect & forwarding path
    output wire         es_valid,
    output wire [  4:0] es_dest,
    output wire         es_rf_we,
    output wire         load_in_EX,        // EX中有有效load，用于ID的load-use停顿判断
    output wire [ 31:0] EX_wdata_forward,   // 由EX级前递的数据
    output wire         csr_in_EX,   // 已结合EX_valid的CSR指令标记，通知ID返回值尚未就绪
    // EX中有一条会修改中断使能或中断状态的CSR写指令，或者一条将恢复CRMD.IE的ertn。
    // 它们还没有到WB，CSR中的状态仍是旧值；ID需要暂停发射，不能根据这些旧值标记中断。
    output wire         int_state_pending_EX
);
    
wire        EX_readygo;    
reg         EX_valid;
reg [`ID_TO_EX_BUS_WD-1:0] EX_data;
wire        pipeline_flush; // 异常、ertn与重取统一清空

// 除法
reg         div_done;
reg  [31:0] div_result_r;       // 除法器当拍结果的缓存
wire [31:0] div_result_now;     // 除法器当拍获得的结果
wire        div_result_valid;
// 用触发器保存除法器中被除数和除数各自的握手信号
reg         dividend_signed_handshake;
reg         dividend_unsigned_handshake;
reg         divisor_signed_handshake;
reg         divisor_unsigned_handshake;
reg         div_sent;           // 表明除法器的两个输入已经被除法器接收
wire        div_req;            // 表明此时需要发送除法器输入数据有效的信号
wire        div_input_handshake;
wire        div_out_valid;
wire [63:0] div_out_data;
// 被除数
wire [31:0] dividend_tdata;
wire        dividend_tvalid_signed;
wire        dividend_tready_signed;
wire        dividend_tvalid_unsigned;
wire        dividend_tready_unsigned;
// 除数
wire [31:0] divisor_tdata;  
wire        divisor_tvalid_signed;
wire        divisor_tready_signed;  
wire        divisor_tvalid_unsigned;
wire        divisor_tready_unsigned;  
// 除法器结果
wire [63:0] dout_tdata_signed;
wire        dout_tvalid_signed;
wire [63:0] dout_tdata_unsigned;
wire        dout_tvalid_unsigned;  
// 商和余数：
wire [31:0] quotient;   // 商
wire [31:0] remainder;  // 余数
wire [31:0] div_result; // 除法最终的结果，跟alu的结果（包含可能的乘法结果）进行选择

wire [31:0] EX_alu_src1;
wire [31:0] EX_alu_src2;
wire [`ALU_OP_WD-1:0] EX_alu_op;
wire [ 3:0] EX_mem_we;
wire        EX_mem_en;
wire        EX_is_div;      // 除法或取余指令
wire        EX_div_signed;  // 有符号运算(求商或者取余)
wire        EX_div_is_mod;  // 选择余数，否则选择商
wire [ 1:0] EX_mem_size;    // 00为字节，01为半字，10为字
wire        EX_load_unsigned;
wire [31:0] EX_mem_vaddr;   // load/store 的有效虚地址
wire [31:0] EX_store_data;  // store 从ID接收的原始rd数据
wire [ 3:0] EX_store_mask;

wire [31:0] EX_pc;
wire        EX_rf_we;
wire [ 4:0] EX_dest;
wire        EX_sel_rf_res;
wire [31:0] EX_alu_res;
wire [31:0] EX_wdata;
// 从ID锁存并传至MEM的CSR信息；EX本级不读写CSR。
wire        EX_csr_re;        // 该指令需在WB读CSR并返回旧值
wire        EX_csr_we;        // 该指令需在WB更新CSR
wire [`CSR_NUM_WD-1:0] EX_csr_num; // CSR编号
wire [31:0] EX_csr_wmask;     // ID已取得的写掩码
wire [31:0] EX_csr_wvalue;    // ID已取得的写入值，后续不再重新读取GR[rd]
wire        EX_is_ertn;       // ertn标记随指令流向WB
wire [`EXCEPTION_BUS_WD-1:0] EX_exception_flags_in;         // 从ID锁存，含中断和取指/译码异常
wire [`EXCEPTION_BUS_WD-1:0] EX_exception_flags;            // 合入 EX 级检测结果的完整异常向量
wire [ `DATA_TLB_EXC_WD-1:0] EX_data_tlb_exception_flags;   // 对无 ALE 的访存保留数据 TLB 异常
wire [31:0] EX_exception_vaddr;     // 取指异常用虚拟 PC，访存异常用 ALU 算出的虚地址
wire        EX_ale;                 // ALE 数据地址对齐错，按 load/store 访问宽度检查
wire        EX_has_exception;
wire        EX_request_allowed;     // 本拍允许访存或启动除法；地址和数据无需因取消而清零
wire        EX_is_rdcntvl;
wire        EX_is_rdcntvh;
reg  [63:0] timer_64;           // 独立递增计时器，复位为0，流水停顿和异常清空不影响计时
wire [31:0] EX_cnt_res;         // 计时器高低32位选择结果

wire [`TLB_OP_WD-1:0] EX_tlb_op;
wire [4:0]  EX_invtlb_op;
wire        EX_refetch;
wire        EX_tlbsrch_hazard;

// 教材7.4：使用流水线时钟计时，每拍加1；不受TCFG、TICLR或流水级valid控制。
always @(posedge clk) begin
    if (reset)
        timer_64 <= 64'b0;
    else
        timer_64 <= timer_64 + 1'b1;
end
assign EX_cnt_res = EX_is_rdcntvh ? timer_64[63:32] : timer_64[31:0];

// EX 在访存请求发出前检测 ALE（访存地址非对齐异常）。
// 字访问检查地址低两位，半字检查最低位，字节无需对齐（教材 7.3.1.2）。
assign EX_ale = EX_mem_en && (((EX_mem_size == 2'b10) && (EX_mem_vaddr[1:0] != 2'b00)) ||
                              ((EX_mem_size == 2'b01) && EX_mem_vaddr[0]));
// 走 TLB 翻译的 load/store 还会使用 core 给出的数据 TLB 异常结果。
// 包括 TLBR（未命中）、PIL（读页无效）、PIS（写页无效）、PPI（页特权级不合规）和 PME（store 访问 D=0 的页）。
// ALE 优先于数据 TLB 异常，只有访存指令才使用数据端口TLB的检测结果。
assign EX_data_tlb_exception_flags = (EX_mem_en && !EX_ale) ? data_tlb_exception_flags :
                                                             {`DATA_TLB_EXC_WD{1'b0}};
// 将前级传来的中断、取指和译码标记与本级检测的访存异常拼接成完整异常向量一起送到 MEM。
assign EX_exception_flags = {EX_exception_flags_in[`EXC_INT:`EXC_SYS],
                             EX_ale, EX_data_tlb_exception_flags};
assign EX_has_exception   = (EX_exception_flags != 0);
// 看产生异常的虚地址是取指阶段的PC还是访存的地址
assign EX_exception_vaddr = (EX_exception_flags_in[`EXC_ADEF:`EXC_IF_PPI] != 0) ? EX_pc : EX_mem_vaddr;
// EX自身有异常或重取标记、MEM有异常/ertn/重取记录、WB正在清空时，禁止EX访存、除法或INVTLB。
assign EX_request_allowed = EX_valid && !reset && !EX_has_exception && !EX_refetch &&
                            !mem_ex && !ertn_in_MEM && !refetch_in_MEM && !pipeline_flush;

// EX_readygo置1，要不然是非除法指令，要不然是除法指令且结果已经拿到下，下一拍就能送入MEM级(div_result_valid)或者EX级中有除法器结果的缓存（div_done）
// 被标记中断的除法不启动IP，也不能等待除法结果；异常记录直接向WB传递。
assign EX_readygo       = EX_has_exception || EX_refetch ||
                          (!EX_tlbsrch_hazard &&
                           (EX_mem_en ? (EX_data_sram_req && EX_data_sram_addr_ok) :
                            (!EX_is_div || div_done || div_result_valid)));
assign EX_to_MEM_valid  = EX_valid && EX_readygo && !pipeline_flush;
assign EX_allowin       = !EX_valid || EX_to_MEM_valid && MEM_allowin;
assign pipeline_flush   = wb_ex || ertn_flush || wb_refetch;
always @(posedge clk) begin
    if (reset || pipeline_flush) begin
        EX_valid <= 1'b0;
    end
    else if (EX_allowin) begin
        EX_valid <= ID_to_EX_valid;
    end
    
    if (reset || pipeline_flush) begin // 清除锁存的操作数和控制。
        EX_data <= {`ID_TO_EX_BUS_WD{1'b0}};
    end
    else if (EX_allowin && ID_to_EX_valid) begin
        EX_data <= ID_to_EX_bus;
    end
end

assign EX_to_MEM_bus    = {EX_pc,
                            EX_rf_we,
                            EX_dest,
                            EX_sel_rf_res,
                            EX_wdata,
                            EX_mem_size,
                            EX_load_unsigned,
                            EX_mem_vaddr[1:0],              // 地址最低两位
                            EX_csr_re,
                            EX_csr_we,
                            EX_csr_num,
                            EX_csr_wmask,
                            EX_csr_wvalue,
                            EX_is_ertn,
                            EX_exception_flags,
                            EX_exception_vaddr,             // 出错的虚地址
                            EX_mem_en && !EX_has_exception, // 正常load/store均等待data_ok
                            EX_tlb_op,
                            s1_found,
                            s1_index,
                            EX_refetch
                            };

assign EX_wdata     = (EX_is_rdcntvl || EX_is_rdcntvh) ? EX_cnt_res :
                      (EX_is_div                       ? div_result :
                                                         EX_alu_res);

assign {EX_pc,
        EX_rf_we,
        EX_dest,
        EX_sel_rf_res,
        EX_alu_src1,
        EX_alu_src2,
        EX_alu_op,
        EX_store_data,
        EX_mem_we,
        EX_mem_en,
        EX_is_div,
        EX_div_signed,
        EX_div_is_mod,
        EX_mem_size,
        EX_load_unsigned,
        EX_csr_re,
        EX_csr_we,
        EX_csr_num,
        EX_csr_wmask,
        EX_csr_wvalue,
        EX_is_ertn,
        EX_exception_flags_in,
        EX_is_rdcntvl,
        EX_is_rdcntvh,
        EX_tlb_op,
        EX_invtlb_op,
        EX_refetch}    = EX_data;


assign EX_store_mask        = (EX_mem_size == 2'b00) ? (4'b0001 << EX_mem_vaddr[1:0])         :
                              (EX_mem_size == 2'b01) ? (EX_mem_vaddr[1] ? 4'b1100 : 4'b0011)  :
                               4'b1111;
assign EX_data_sram_wstrb      = {4{EX_request_allowed}} & EX_mem_we & EX_store_mask; // 屏蔽异常或ertn或重取之后的年轻store
assign EX_data_sram_wdata   = (EX_mem_size == 2'b00) ? {4{EX_store_data[7:0]}}  :
                              (EX_mem_size == 2'b01) ? {2{EX_store_data[15:0]}} :
                              EX_store_data;
assign EX_data_sram_wr      = |EX_mem_we;
assign EX_data_sram_size    = EX_mem_size;
assign EX_data_sram_req     = EX_request_allowed && EX_mem_en && MEM_allowin;
// 访存地址直接计算基址加偏移，独立于 ALU 的加减选择。
assign EX_mem_vaddr = EX_alu_src1 + EX_alu_src2;
assign data_vaddr   = EX_mem_vaddr;
alu u_alu(
    .alu_op     (EX_alu_op  ),
    .alu_src1   (EX_alu_src1),
    .alu_src2   (EX_alu_src2),
    .alu_result (EX_alu_res )
    );

assign  es_valid    = EX_valid;
assign  es_rf_we    = EX_rf_we && !EX_has_exception && !EX_refetch;
assign  es_dest     = EX_dest;

// 向ID报告结果尚未就绪的指令：load要等MEM，CSR和复用CSR读通路的rdcntid要等WB。
// 根据指令属性判断load，避免将是否允许发出访存请求混入类型判断。
assign  load_in_EX          = EX_valid && EX_sel_rf_res && !EX_has_exception && !EX_refetch;
assign  EX_wdata_forward    = EX_wdata;
assign  csr_in_EX           = EX_valid && EX_csr_re && !EX_has_exception && !EX_refetch;
// 只有写CRMD、ECFG、ESTAT、TCFG、TICLR，或执行ertn，才可能改变ID判断中断所用的状态。
// 普通CSR读不修改状态；ERA/PRMD的写入也不直接影响has_int，因此不触发这里的等待。
assign int_state_pending_EX = EX_valid && !reset && !EX_has_exception && !EX_refetch &&
                              (EX_is_ertn || (EX_csr_we && `CSR_INT_RELATED(EX_csr_num)));

// TLBSRCH只在CSR写入生效之后查询；停顿时不将旧查询结果送入MEM。
assign EX_tlbsrch_hazard = EX_tlb_op[`TLB_SRCH] && (tlbsrch_pending_MEM || tlbsrch_pending_WB);
assign s1_vppn     = EX_tlb_op[`TLB_INV]  ? EX_alu_src2[31:13] :
                     EX_tlb_op[`TLB_SRCH] ? csr_tlbehi_vppn : EX_mem_vaddr[31:13];
assign s1_va_bit12 = EX_tlb_op[`TLB_INV]  ? EX_alu_src2[12] :
                      EX_tlb_op[`TLB_SRCH] ? 1'b0            : EX_mem_vaddr[12];
assign s1_asid     = EX_tlb_op[`TLB_INV] ? EX_alu_src1[9:0] : csr_asid;
assign invtlb_op   = EX_invtlb_op;
assign invtlb_valid = EX_tlb_op[`TLB_INV] && EX_request_allowed && EX_to_MEM_valid && MEM_allowin;
// 生产者自身正常执行，只有它后面的指令才由ID附加重取标记。
assign mmu_state_pending_EX = EX_valid && !reset && !pipeline_flush && !EX_has_exception && !EX_refetch &&
                              (EX_tlb_op[`TLB_RD] || EX_tlb_op[`TLB_WR] || EX_tlb_op[`TLB_FILL] ||
                               EX_tlb_op[`TLB_INV] || (EX_csr_we && `CSR_MMU_RELATED(EX_csr_num)));

// 除法器：
// 本条指令已带异常，或前面的指令将触发异常/ertn返回时，不向除法器发送新的操作数。
// 否则流水线虽然随后被清空，除法器仍可能返回已被取消指令的结果，干扰返回后的新除法。
assign div_req                  = EX_request_allowed && EX_is_div && !div_done && !div_sent;
assign dividend_tvalid_signed   = div_req   && EX_div_signed;
assign divisor_tvalid_signed    = dividend_tvalid_signed;
assign dividend_tvalid_unsigned = div_req   && !EX_div_signed;
assign divisor_tvalid_unsigned  = dividend_tvalid_unsigned;
assign div_input_handshake      = div_req   &&
                                ((EX_div_signed) ?
                                (dividend_tready_signed   && divisor_tready_signed   ) :
                                (dividend_tready_unsigned && divisor_tready_unsigned ));


always @(posedge clk) begin
    if (reset || pipeline_flush || EX_allowin)
        div_sent <= 1'b0;
    else if (div_input_handshake)
        div_sent <= 1'b1;
end

assign      dividend_tdata      = EX_alu_src1;
assign      divisor_tdata       = EX_alu_src2;

assign      div_out_valid       = (EX_div_signed) ? dout_tvalid_signed: dout_tvalid_unsigned;
assign      div_out_data        = (EX_div_signed) ? dout_tdata_signed : dout_tdata_unsigned;
assign      quotient            = div_out_data[63:32];
assign      remainder           = div_out_data[31:0];

assign      div_result_valid    = EX_valid && !reset && !pipeline_flush && EX_is_div && div_sent && div_out_valid;
assign      div_result_now      = (EX_div_is_mod) ? remainder : quotient;
assign      div_result          = (div_done) ? div_result_r : div_result_now; // 如果div_done为1，说明除法器得到结果且并没有在得到结果的下一拍将结果送入MEM级
always @(posedge clk) begin
    if(reset || pipeline_flush || EX_allowin) begin
        div_done        <= 1'b0;
    end
    else if(div_result_valid && !div_done) begin
        div_done        <= 1'b1;
        div_result_r    <= div_result_now;          // 除法器的结果存到寄存器中作为缓存（如果结果不能及时被流入MEM级）
    end
end

// 有符号除法
mydiv_sign u_div_sign(
    .s_axis_divisor_tdata   (divisor_tdata          ),
    .s_axis_divisor_tready  (divisor_tready_signed  ),
    .s_axis_divisor_tvalid  (divisor_tvalid_signed  ),
    .s_axis_dividend_tdata  (dividend_tdata         ),
    .s_axis_dividend_tready (dividend_tready_signed ),
    .s_axis_dividend_tvalid (dividend_tvalid_signed ),
    .aclk                   (clk                    ),
    .m_axis_dout_tdata      (dout_tdata_signed      ),
    .m_axis_dout_tvalid     (dout_tvalid_signed     )
    );

// 无符号除法
mydiv_unsign u_div_unsign(
    .s_axis_divisor_tdata   (divisor_tdata              ),
    .s_axis_divisor_tready  (divisor_tready_unsigned    ),
    .s_axis_divisor_tvalid  (divisor_tvalid_unsigned    ),
    .s_axis_dividend_tdata  (dividend_tdata             ),
    .s_axis_dividend_tready (dividend_tready_unsigned   ),
    .s_axis_dividend_tvalid (dividend_tvalid_unsigned   ),
    .aclk                   (clk                        ),
    .m_axis_dout_tdata      (dout_tdata_unsigned        ),
    .m_axis_dout_tvalid     (dout_tvalid_unsigned       )
    );



endmodule
