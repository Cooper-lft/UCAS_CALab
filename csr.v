
`include "mycpu.vh"

module csr (
    input  wire                   clk,
    input  wire                   reset,
    input  wire [31:0]            coreid_in,   // 单核编号，复位时作为TID的初值

    // 以下请求均来自WB级，仅在有效指令到达WB时使能。
    // csr_re/csr_we为0时应忽略对应编号和数据，无需要求它们也变为0。
    input  wire                   csr_re,      // 读使能；csrrd、csrwr、csrxchg均需读取旧值
    input  wire [`CSR_NUM_WD-1:0] csr_num,     // 读写共用的CSR编号，不是内存字节地址
    output wire [31:0]            csr_rvalue,  // 组合读出的CSR旧值，供WB写回通用寄存器rd
    input  wire                   csr_we,      // 写使能；仅csrwr、csrxchg更新CSR
    input  wire [31:0]            csr_wmask,   // 写掩码：1表示请求更新该位，仍需遵守CSR各位的读写属性
    input  wire [31:0]            csr_wvalue,  // 写入值，来自指令执行前的GR[rd]

    // 中断状态在CSR内部维护，has_int送ID为当前有效指令附加中断标记。
    input  wire [7:0]             hw_int,      // 八路硬中断，后续逐拍采样到ESTAT.IS[9:2]
    output wire                   has_int,     // CRMD.IE开启，且至少一路挂起中断的局部使能开启

    // wb_ex为1表示本拍有异常需要提交；wb_pc是异常指令自身的PC。
    // wb_ecode/wb_esubcode描述异常原因，例如syscall对应6'h0b和9'b0。
    input  wire                   wb_ex,
    input  wire [31:0]            wb_pc,
    input  wire [31:0]            wb_vaddr,    // ALE 或 TLB 异常的出错虚地址，ADEF 使用 wb_pc
    input  wire [5:0]             wb_ecode,
    input  wire [8:0]             wb_esubcode,
    output wire [31:0]            ex_entry,    // 重填异常走 TLBRENTRY，其余异常走 EENTRY

    // ertn在WB生效：由CSR模块将PRMD.PPLV/PIE恢复至CRMD.PLV/IE。
    input  wire                   ertn_flush,  // WB发出的返回生效信号，同时用于流水线清空
    output wire [31:0]            ertn_entry,  // 返回目标地址，后续由CSR.ERA提供给IF级

    input  wire                   tlbsrch_we,       // TLBSRCH在WB更新CSR.TLBIDX的使能
    input  wire                   tlbsrch_found,    // TLBSRCH是否命中，用于更新TLBIDX.NE
    input  wire [`TLB_IDX_WD-1:0] tlbsrch_index,    // TLBSRCH命中项的索引，用于更新TLBIDX.Index
    input  wire                   tlbrd_we,         // TLBRD在WB更新TLB相关CSR的使能
    
    input  wire                   r_e,              // 读出TLB表项的存在位E，区别于单页有效位V
    input  wire [18:0]            r_vppn,
    input  wire [5:0]             r_ps,
    input  wire [9:0]             r_asid,
    input  wire                   r_g,
    input  wire [19:0]            r_ppn0,
    input  wire [1:0]             r_plv0,
    input  wire [1:0]             r_mat0,
    input  wire                   r_d0,
    input  wire                   r_v0,
    input  wire [19:0]            r_ppn1,
    input  wire [1:0]             r_plv1,
    input  wire [1:0]             r_mat1,
    input  wire                   r_d1,
    input  wire                   r_v1,
    
    // 地址翻译使用已提交的 CSR 状态。
    output wire                   csr_mapped,   // 采用映射地址翻译模式
    output wire [1:0]             csr_plv,      // 当前特权态
    output wire [31:0]            csr_dmw0,     // 直接映射窗口0
    output wire [31:0]            csr_dmw1,     // 直接映射窗口1

    output wire [`TLB_IDX_WD-1:0] csr_tlbidx_index, // TLBIDX.Index，供TLBRD和TLBWR选择表项
    output wire [5:0]             csr_tlbidx_ps,    // TLBIDX.PS，作为写入TLB的页大小编码
    output wire [18:0]            csr_tlbehi_vppn,  // TLBEHI.VPPN，供TLBSRCH查询及TLB写入使用
    output wire [9:0]             csr_asid,         // ASID.ASID，供TLB查找和写入使用
    output wire [31:0]            csr_tlbelo0,      // TLBELO0，提供待写入TLB的偶数页信息
    output wire [31:0]            csr_tlbelo1,      // TLBELO1，提供待写入TLB的奇数页信息
    output wire                   tlb_w_e           // 写入TLB的存在位：重填处理期间为1，否则为~TLBIDX.NE
);


// crmd：特权级plv，中断使能ie，直接地址翻译模式da，映射地址翻译模式pg，
// PLV对应[1:0]，IE对应[2]；DA/PG对应[3]/[4]，选择地址翻译模式。
// DATF对应[6:5]、DATM对应[8:7]，分别记录直接地址翻译模式下取指和数据访存的属性。
reg  [ 1:0] crmd_plv;
reg         crmd_ie;
reg         crmd_da;
reg         crmd_pg;
reg  [ 1:0] crmd_datf;
reg  [ 1:0] crmd_datm;
// 异常前的特权级。
// PPLV/PIE对应PRMD[1:0]/[2]，供ertn恢复到CRMD。
reg  [ 1:0] prmd_pplv;
reg         prmd_pie;
// ECFG.LIE[12:0]为局部中断使能，保留位[10]不能写成1。
reg  [12:0] ecfg_lie;
// ESTAT.IS[1:0]由软件写，[9:2]采样硬中断，[11]由定时器置起、TICLR写1清除。
// sw_is对应[1:0]；ecode/esubcode分别对应[21:16]/[30:22]。
reg  [ 1:0] estat_sw_is;  
reg  [ 7:0] estat_hw_is;
reg         estat_timer_is;
reg  [ 5:0] estat_ecode;
reg  [ 8:0] estat_esubcode;
// BADV只在最终提交地址异常时记录错误地址，软件写无效。
reg  [31:0] badv;
// TID为计时器编号；TCFG控制另一个32位倒计时器，与rdcntv的64位计数器相互独立。
reg  [31:0] tid;
reg         tcfg_en;
reg         tcfg_periodic;
reg  [29:0] tcfg_initval;
reg  [31:0] timer_cnt;
wire [31:0] tcfg_next_value;    //本次掩码写之后的完整TCFG值
wire        ticlr_clr;          // 写1清除只捕获写动作，读值恒为0
// 异常返回地址
reg  [31:0] era;

// 异常入口地址
reg  [25:0] eentry_va;   
// 异常处理程序所用地址
// SAVE0~3：软件暂存数据；异常和ertn不会自动修改它们。
reg  [31:0] save0;
reg  [31:0] save1;
reg  [31:0] save2;
reg  [31:0] save3;

// MMU相关CSR
// PALEN=32，TLBELO.PPN位于[27:8]，其余保留位读0、写忽略。
reg  [`TLB_IDX_WD-1:0] tlbidx_index;
reg  [ 5:0] tlbidx_ps;
reg         tlbidx_ne;
reg  [18:0] tlbehi_vppn;
reg  [31:0] tlbelo0;
reg  [31:0] tlbelo1;
reg  [ 9:0] asid;
reg  [25:0] tlbrentry_pa;
reg  [31:0] dmw0;   // 直接映射配置窗口 0
reg  [31:0] dmw1;   //     ...         1
wire [31:0] tlbidx_value; 
wire [31:0] tlbehi_value;
wire [31:0] asid_value;
wire        tlb_csr_update;
wire        wb_tlb_refill;
wire        wb_tlb_exception;       // 是TLB相关异常（包括TLBR，PIF 取指也无效例外，PIL load页无效例外，PIS store页无效例外，PPI 页权限等级不合规例外，PME页修改例外）
assign wb_tlb_refill    = wb_ex && (wb_ecode == `ECODE_TLBR);
assign wb_tlb_exception = wb_tlb_refill || (wb_ex &&
                           (wb_ecode == `ECODE_PIF || wb_ecode == `ECODE_PIL ||
                            wb_ecode == `ECODE_PIS || wb_ecode == `ECODE_PPI ||
                            wb_ecode == `ECODE_PME));
assign tlb_csr_update   = !reset && !wb_ex && !ertn_flush;
assign tlbidx_value     = {tlbidx_ne, 1'b0, tlbidx_ps, {(24-`TLB_IDX_WD){1'b0}}, tlbidx_index};
assign tlbehi_value     = {tlbehi_vppn, 13'b0};
assign asid_value       = {8'b0, 8'd10, 6'b0, asid}; // ASIDBITS只读，固定返回10

assign csr_mapped       = !crmd_da && crmd_pg;
assign csr_plv          = crmd_plv;
assign csr_dmw0         = dmw0;
assign csr_dmw1         = dmw1;

assign csr_tlbidx_index = tlbidx_index;
assign csr_tlbidx_ps    = tlbidx_ps;
assign csr_tlbehi_vppn  = tlbehi_vppn;
assign csr_asid         = asid;
assign csr_tlbelo0      = tlbelo0;
assign csr_tlbelo1      = tlbelo1;
// 写入TLB表项中的E位：如果是TLBR异常，要写入的TLB的E位一定为1，否则看TLBIDX的NE位，E位为NE位取反
assign tlb_w_e          = (estat_ecode == `ECODE_TLBR) || !tlbidx_ne;   // 32位精简指令集架构文档中，对TLBFILL指令的表述中有提到

// 正常的csrwr/csrxchg允许写入；异常提交或ertn生效时，屏蔽软件写请求。
wire        csr_write;
assign csr_write        = csr_we && !wb_ex && !ertn_flush;

// 中断有效条件：全局使能开启，且至少一路挂起中断的局部使能开启。
wire [12:0] estat_is;   // 各中断源拼合后的状态，区别于异常原因编码
assign estat_is         = {1'b0, estat_timer_is, 1'b0, estat_hw_is, estat_sw_is};
assign has_int          = ((estat_is & ecfg_lie) != 13'b0) && crmd_ie;

// 普通异常保留地址翻译配置；CRMD.DA/PG/DATF/DATM现在支持软件掩码写入。
// CRMD的PLV/IE更新优先级：复位 > 异常提交 > ertn恢复 > CSR掩码写。
always @(posedge clk) begin
    if (reset) begin
        // 复位后进入特权级0、关闭中断，并使用直接地址翻译模式。
        crmd_plv  <= 2'b0;
        crmd_ie   <= 1'b0;
    end
    else begin
        if (wb_ex) begin
            // 进入异常处理时提升至特权级0，并暂时关闭中断。
            crmd_plv <= 2'b0;
            crmd_ie  <= 1'b0;
        end
        else if (ertn_flush) begin
            // 异常返回清空指令
            crmd_plv <= prmd_pplv;
            crmd_ie  <= prmd_pie;
        end
        else if (csr_write && csr_num == `CSR_CRMD) begin
            // 掩码为1的位采用新值，为0的位保留旧值；其它CSR字段同样处理。
            crmd_plv <= (crmd_plv & ~csr_wmask[1:0]) | (csr_wvalue[1:0] & csr_wmask[1:0]);
            crmd_ie  <= (crmd_ie & ~csr_wmask[2]) | (csr_wvalue[2] & csr_wmask[2]);
        end
    end
end

// 复位进入直接模式；重填异常进入直接模式，从重填异常返回时恢复映射模式。
always @(posedge clk) begin
    if (reset) begin
        crmd_da   <= 1'b1;
        crmd_pg   <= 1'b0;
        crmd_datf <= 2'b0;
        crmd_datm <= 2'b0;
    end else begin
        if (wb_tlb_refill) begin
            crmd_da <= 1'b1;
            crmd_pg <= 1'b0;
        end else if (ertn_flush && estat_ecode == `ECODE_TLBR) begin
            crmd_da <= 1'b0;
            crmd_pg <= 1'b1;
        end else if (csr_write && csr_num == `CSR_CRMD) begin
            crmd_da <= (crmd_da & ~csr_wmask[3]) | (csr_wvalue[3] & csr_wmask[3]);
            crmd_pg <= (crmd_pg & ~csr_wmask[4]) | (csr_wvalue[4] & csr_wmask[4]);
        end
        if (csr_write && csr_num == `CSR_CRMD) begin
            crmd_datf <= (crmd_datf & ~csr_wmask[6:5]) | (csr_wvalue[6:5] & csr_wmask[6:5]);
            crmd_datm <= (crmd_datm & ~csr_wmask[8:7]) | (csr_wvalue[8:7] & csr_wmask[8:7]);
        end
    end
end

always @(posedge clk) begin
    if (reset) begin
        prmd_pplv <= 2'b0;
        prmd_pie  <= 1'b0;
    end
    else if (wb_ex) begin
        prmd_pplv <= crmd_plv;
        prmd_pie  <= crmd_ie;
    end
    else if (csr_write && csr_num == `CSR_PRMD) begin
        prmd_pplv <= (prmd_pplv & ~csr_wmask[1:0]) | (csr_wvalue[1:0] & csr_wmask[1:0]);
        prmd_pie  <= (prmd_pie & ~csr_wmask[2]) | (csr_wvalue[2] & csr_wmask[2]);
    end
end

// ECFG仅由软件更新，13'h1bff保证保留位[10]始终为0。
always @(posedge clk) begin
    if (reset)
        ecfg_lie <= 13'b0;
    else if (csr_write && csr_num == `CSR_ECFG)
        ecfg_lie <= ((ecfg_lie & ~csr_wmask[12:0]) | (csr_wvalue[12:0] & csr_wmask[12:0])) & 13'h1bff;
end

// estat只有is[1:0]可由csr指令写入；Ecode/EsubCode由异常提交更新。
always @(posedge clk) begin
    if (reset) begin
        estat_sw_is    <= 2'b0;
        estat_ecode    <= 6'b0;
        estat_esubcode <= 9'b0;
    end
    else begin
        if (csr_write && csr_num == `CSR_ESTAT)
            estat_sw_is <= (estat_sw_is & ~csr_wmask[1:0]) | (csr_wvalue[1:0] & csr_wmask[1:0]);
        if (wb_ex) begin
            estat_ecode    <= wb_ecode;
            estat_esubcode <= wb_esubcode;
        end
    end
end

// 硬中断为电平输入，每拍采样；定时器中断则保持置位，不能简单采样timer_cnt是否为0。
always @(posedge clk) begin
    if (reset)
        estat_hw_is <= 8'b0;
    else
        estat_hw_is <= hw_int;
end

always @(posedge clk) begin
    if (reset)
        estat_timer_is <= 1'b0;
    else if (tcfg_en && timer_cnt == 32'b0)     // 到0置位优先于同拍软件清除，尽量避免漏掉中断
        estat_timer_is <= 1'b1;
    else if (csr_write && csr_num == `CSR_TICLR && csr_wmask[0] && csr_wvalue[0])
        estat_timer_is <= 1'b0;                 // 写0或掩码为0均不清除
end

// BADV按WB最终选中的异常更新；INT等高优先级异常不能误写BADV。
always @(posedge clk) begin
    if (reset)
        badv <= 32'b0;
    else if (wb_ex && wb_ecode == `ECODE_ADE && wb_esubcode == 9'b0)    // 当前仅有ADEF
        badv <= wb_pc;
    else if (wb_tlb_exception || (wb_ex && wb_ecode == `ECODE_ALE))
        badv <= wb_vaddr;   // 使用完整有效地址，不能使用load结果或地址低两位
end

// TID按核编号复位，软件可通过csrwr或csrxchg修改，rdcntid在WB读取它。
always @(posedge clk) begin
    if (reset)
        tid <= coreid_in;
    else if (csr_write && csr_num == `CSR_TID)
        tid <= (tid & ~csr_wmask) | (csr_wvalue & csr_wmask);
end 

// 先计算本次掩码写的新配置，装载计数器时必须使用新InitVal，不能使用旧寄存器值。
assign tcfg_next_value = (csr_wmask & csr_wvalue) |
                         (~csr_wmask & {tcfg_initval, tcfg_periodic, tcfg_en});
always @(posedge clk) begin
    if (reset) begin
        tcfg_en       <= 1'b0;
        tcfg_periodic <= 1'b0;
        tcfg_initval  <= 30'b0;
    end
    else if (csr_write && csr_num == `CSR_TCFG) begin
        tcfg_en       <= tcfg_next_value[0];
        tcfg_periodic <= tcfg_next_value[1];
        tcfg_initval  <= tcfg_next_value[31:2];
    end
end

// 定时器：写TCFG且新En为1时装载；使能后每拍减1；周期模式到0后重新装载。
// 非周期模式到0后减成32'hffffffff并停住，关闭使能或装载新值均不自动清中断。
always @(posedge clk) begin
    if (reset)
        timer_cnt <= 32'hffffffff;
    else if (csr_write && csr_num == `CSR_TCFG && tcfg_next_value[0])
        timer_cnt <= {tcfg_next_value[31:2], 2'b0};     // 初值为InitVal乘4
    else if (tcfg_en && timer_cnt != 32'hffffffff) begin
        if (timer_cnt == 32'b0 && tcfg_periodic)
            timer_cnt <= {tcfg_initval, 2'b0};
        else
            timer_cnt <= timer_cnt - 1'b1;
    end
end
assign ticlr_clr = 1'b0;    // TICLR.CLR为W1属性，读出恒为0，无需专门的寄存器

always @(posedge clk) begin
    if (reset)
        era <= 32'b0;
    else if (wb_ex) //高优先级
        era <= wb_pc;
    else if (csr_write && csr_num == `CSR_ERA)
        era <= (era & ~csr_wmask) | (csr_wvalue & csr_wmask);
end

// eentry最低6位只读为0，仅存储地址的高26位。
always @(posedge clk) begin
    if (reset)
        eentry_va <= 26'b0;
    else if (csr_write && csr_num == `CSR_EENTRY)
        eentry_va <= (eentry_va & ~csr_wmask[31:6]) | (csr_wvalue[31:6] & csr_wmask[31:6]);
end

// SAVE0~3：按csr_num选中一个寄存器，再对其32位数据进行掩码写。
always @(posedge clk) begin
    if (csr_write && csr_num==`CSR_SAVE0)
        save0 <= (csr_wmask & csr_wvalue | ~csr_wmask & save0);
    if (csr_write && csr_num==`CSR_SAVE1)
        save1 <= (csr_wmask & csr_wvalue | ~csr_wmask & save1);
    if (csr_write && csr_num==`CSR_SAVE2)
        save2 <= (csr_wmask & csr_wvalue | ~csr_wmask & save2);
    if (csr_write && csr_num==`CSR_SAVE3)
        save3 <= (csr_wmask & csr_wvalue | ~csr_wmask & save3);
end

// TLBIDX：TLBSRCH只改NE与命中Index，未命中时保留原Index；TLBRD不改Index。
always @(posedge clk) begin
    if (reset) begin
        tlbidx_index <= {`TLB_IDX_WD{1'b0}};
        tlbidx_ps <= 6'b0;
        tlbidx_ne <= 1'b0;
    end else if (tlb_csr_update && tlbsrch_we) begin
        tlbidx_ne <= !tlbsrch_found;
        if (tlbsrch_found)
            tlbidx_index <= tlbsrch_index;
    end else if (tlb_csr_update && tlbrd_we) begin
        tlbidx_ne <= !r_e;
        tlbidx_ps <= r_e ? r_ps : 6'b0;
    end else if (csr_write && csr_num == `CSR_TLBIDX) begin
        tlbidx_index <= (tlbidx_index & ~csr_wmask[`TLB_IDX_WD-1:0]) |
                        (csr_wvalue[`TLB_IDX_WD-1:0] & csr_wmask[`TLB_IDX_WD-1:0]);
        tlbidx_ps <= (tlbidx_ps & ~csr_wmask[29:24]) | (csr_wvalue[29:24] & csr_wmask[29:24]);
        tlbidx_ne <= (tlbidx_ne & ~csr_wmask[31]) | (csr_wvalue[31] & csr_wmask[31]);
    end
end

// TLBRD读取空项时清空ASID、TLBEHI、TLBELO0/1和PS，NE置1，Index保持。
always @(posedge clk) begin
    if (reset) begin
        tlbehi_vppn <= 19'b0;
        asid <= 10'b0;
        tlbelo0 <= 32'b0;
        tlbelo1 <= 32'b0;
    end else if (wb_tlb_exception) begin    // 架构要求，TLB相关异常时，要将VPPN放在TLBEHI中
        tlbehi_vppn <= wb_vaddr[31:13];
    end else if (tlb_csr_update && tlbrd_we) begin
        tlbehi_vppn <= r_e ? r_vppn : 19'b0;
        asid <= r_e ? r_asid : 10'b0;
        tlbelo0 <= r_e ? {4'b0, r_ppn0, 1'b0, r_g, r_mat0, r_plv0, r_d0, r_v0} : 32'b0;
        tlbelo1 <= r_e ? {4'b0, r_ppn1, 1'b0, r_g, r_mat1, r_plv1, r_d1, r_v1} : 32'b0;
    end else begin
        if (csr_write && csr_num == `CSR_TLBEHI)
            tlbehi_vppn <= (tlbehi_vppn & ~csr_wmask[31:13]) | (csr_wvalue[31:13] & csr_wmask[31:13]);
        if (csr_write && csr_num == `CSR_ASID)
            asid <= (asid & ~csr_wmask[9:0]) | (csr_wvalue[9:0] & csr_wmask[9:0]);
        if (csr_write && csr_num == `CSR_TLBELO0)
            tlbelo0 <= ((tlbelo0 & ~csr_wmask) | (csr_wvalue & csr_wmask)) & 32'h0fffff7f;
        if (csr_write && csr_num == `CSR_TLBELO1)
            tlbelo1 <= ((tlbelo1 & ~csr_wmask) | (csr_wvalue & csr_wmask)) & 32'h0fffff7f;
    end
end

// TLBRENTRY低6位恒0。
always @(posedge clk) begin
    if (reset) begin
        tlbrentry_pa <= 26'b0;
        dmw0 <= 32'b0;
        dmw1 <= 32'b0;
    end else begin
        if (csr_write && csr_num == `CSR_TLBRENTRY)
            tlbrentry_pa <= (tlbrentry_pa & ~csr_wmask[31:6]) | (csr_wvalue[31:6] & csr_wmask[31:6]);
        if (csr_write && csr_num == `CSR_DMW0)
            dmw0 <= ((dmw0 & ~csr_wmask) | (csr_wvalue & csr_wmask)) & 32'hee000039;
        if (csr_write && csr_num == `CSR_DMW1)
            dmw1 <= ((dmw1 & ~csr_wmask) | (csr_wvalue & csr_wmask)) & 32'hee000039;
    end
end

wire [31:0] crmd_value;
wire [31:0] prmd_value;
wire [31:0] estat_value;
wire [31:0] ecfg_value;
wire [31:0] tcfg_value;
wire [31:0] csr_read_data;

assign crmd_value = {23'b0, crmd_datm, crmd_datf, crmd_pg, crmd_da, crmd_ie, crmd_plv};
assign prmd_value = {29'b0, prmd_pie, prmd_pplv};
// ESTAT依次为：保留位、异常子码、异常码、保留位、13位中断状态。
assign estat_value = {1'b0, estat_esubcode, estat_ecode, 3'b0, estat_is};
assign ecfg_value  = {19'b0, ecfg_lie};
assign tcfg_value  = {tcfg_initval, tcfg_periodic, tcfg_en};

assign csr_read_data = ({32{csr_num == `CSR_CRMD  }} & crmd_value)
                     | ({32{csr_num == `CSR_PRMD  }} & prmd_value)
                     | ({32{csr_num == `CSR_ESTAT }} & estat_value)
                     | ({32{csr_num == `CSR_ERA   }} & era)
                     | ({32{csr_num == `CSR_EENTRY}} & {eentry_va, 6'b0})
                     | ({32{csr_num == `CSR_SAVE0 }} & save0)
                     | ({32{csr_num == `CSR_SAVE1 }} & save1)
                     | ({32{csr_num == `CSR_SAVE2 }} & save2)
                     | ({32{csr_num == `CSR_SAVE3 }} & save3)
                     | ({32{csr_num == `CSR_ECFG  }} & ecfg_value)
                     | ({32{csr_num == `CSR_BADV  }} & badv)
                     | ({32{csr_num == `CSR_TID   }} & tid)
                     | ({32{csr_num == `CSR_TCFG  }} & tcfg_value)
                     | ({32{csr_num == `CSR_TVAL  }} & timer_cnt)   // TVAL只读，直接返回倒计时器当前值
                     | ({32{csr_num == `CSR_TICLR }} & {31'b0, ticlr_clr})
                     | ({32{csr_num == `CSR_TLBIDX}} & tlbidx_value)
                     | ({32{csr_num == `CSR_TLBEHI}} & tlbehi_value)
                     | ({32{csr_num == `CSR_TLBELO0}} & tlbelo0)
                     | ({32{csr_num == `CSR_TLBELO1}} & tlbelo1)
                     | ({32{csr_num == `CSR_ASID}} & asid_value)
                     | ({32{csr_num == `CSR_TLBRENTRY}} & {tlbrentry_pa, 6'b0})
                     | ({32{csr_num == `CSR_DMW0}} & dmw0)
                     | ({32{csr_num == `CSR_DMW1}} & dmw1);

// 当csr-re = 1  的时候才进行并
assign csr_rvalue = {32{csr_re}} & csr_read_data;
// 返回地址与异常入口持续输出，不受csr_re或当前csr_num的影响。
assign ertn_entry = era;
// 异常处理程序地址如果是TLB重填异常，会单独用TLBRENTRY的物理地址，其余异常用EENTRY的地址
assign ex_entry   = wb_tlb_refill ? {tlbrentry_pa, 6'b0} : {eentry_va, 6'b0};

endmodule
