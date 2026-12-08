// 目前是2路组相联，每一路Cache的容量定义为4KB，指令Cache和数据Cache的容量均为8KB，Cache行大小均为16B，采用VIPT即虚拟地址获取index，物理地址获取tag

module cache (
    input  wire         clk,
    input  wire         resetn,  

    // CPU 读写接口
    input  wire         valid,      // 表明CPU的请求有效
    input  wire         op,         // 0 为读，1 为写
    input  wire [  7:0] index,      // 地址的index域：addr[11:4]，用来选组
    input  wire [ 19:0] tag,        // 物理地址 addr[31:12]，用来判断是否命中（由组合逻辑获得，跟index同拍）
    input  wire [  3:0] offset,     // 地址的offset域 addr[3:0]，其中 [3:2] 选中行内的一个字
    input  wire [  3:0] wstrb,      // 写字节使能，哪一位为 1，就写 wdata 中对应的字节
    input  wire [ 31:0] wdata,      // CPU这次要写的数据
    output wire         addr_ok,    // 该次请求的地址传输ok；valid 和 addr_ok 都为 1 时，Cache 收下这笔请求
    output wire         data_ok,    // 该次请求的数据传输ok；读：数据返回。写：数据写入完成（即CPU可以结束这笔请求的等待，虽然实际上不一定数据已经写入了）
    output wire [ 31:0] rdata,      // 读cache的结果

    // 从总线读一行。每次返回 32 位，从低地址到高地址共四个字。
    output wire         rd_req,     // 读请求有效信号（高电平有效）；rd_req 和 rd_rdy 都为 1 时，总线桥收下读请求
    output wire [  2:0] rd_type,    // 读请求类型。3'b000-字节, 3'b001-半字, 3'b010-字, 3'b100-cache行(支持除行外的其他类型是为了支持uncache)
    output wire [ 31:0] rd_addr,    // 读请求起始地址
    input  wire         rd_rdy,     // 读请求能否被接收的握手信号。高电平有效
    input  wire         ret_valid,  // 返回数据有效信号。高电平有效。为 1 时才接收 ret_data 并更新计数
    input  wire         ret_last,   // 返回数据是一次读请求对应的最后一个返回数据。与 ret_valid 同时为 1 表示最后一个字已返回
    input  wire [ 31:0] ret_data,   // 读返回数据

    // 写回脏行时，一次把整行16Byte（128位）数据交给总线桥。
    output wire         wr_req,     // 写请求有效信号，高电平有效
    output wire [  2:0] wr_type,    // 写请求类型。3'b000——字节，3'b001——半字，3'b010——字，3'b100——Cache行
    output wire [ 31:0] wr_addr,    // 写请求起始地址
    output wire [  3:0] wr_wstrb,   // 写操作的字节掩码。仅在写请求类型为为3'b000、3'b001、3'b010情况下才有意义
    output wire [127:0] wr_data,    // 写数据
    input  wire         wr_rdy      // 写请求能否被接收的握手信号。高电平有效。此处要求wr_rdy要先于wr_req置起，wr_req看到wr_rdy后才可能置上。
                                    // 所以wr_rdy的生成不要组合逻辑依赖wr_req，它应该是当AXI总线接口内部的16字节写缓存为空时就置上
);

    localparam [2:0] INIT    = 3'd0,
                     IDLE    = 3'd1,
                     LOOKUP  = 3'd2,
                     MISS    = 3'd3,
                     REPLACE = 3'd4,
                     REFILL  = 3'd5;

    localparam [2:0] LINE_TRANSFER = 3'b100;

    reg [2:0] state;
    reg [7:0] init_index;           // 当前要清的组号，从 0 到 255，两路一起清

    // Request Buffer; 请求缓冲保存本次读写的信息。遇到缺失时仍要用这里的地址。
    // offset 只保留选字用的 [3:2]，字内要写哪些字节由 wstrb 决定。
    reg        req_write;
    reg [ 7:0] req_index;
    reg [19:0] req_tag;
    reg [ 1:0] req_bank;            // 保存请求的地址的offset[3:2]
    reg [ 3:0] req_wstrb;
    reg [31:0] req_wdata;

    // Write Buffer相关数据。写缓冲可以一边把上一笔数据写进 Cache，一边记下下一笔命中写请求。
    reg        wb_valid;            // 为 1 时，本拍写入缓存并把该行的脏位置 1
    reg        wb_way;              // 为1时保存第1路，否则保存第0路
    reg [ 7:0] wb_index;
    reg [ 1:0] wb_bank;
    reg [ 3:0] wb_wstrb;
    reg [31:0] wb_wdata;

    // Miss Buffer;处理缺失时，记下要替换哪一路，以及已经收到了几个字。
    reg        replace_way;         // 本次替换选中的路，新行也填到这一路
    reg [ 1:0] refill_word_index;   // 等待返回的字在行内的编号，范围为 0 到 3

    reg        writeback_pending;   // 为 1 表示还有一行脏数据要交给总线桥
    reg [ 7:0] lfsr;                // 线性反馈移位寄存器，两路都有效时用最低位选一路
    reg [95:0] refill_words;        // 暂存前三个字，第四个字到达时拼成一行


    wire [ 20:0] way_tagv [0:1];    // [20:1] 是标签，[0] （第0位）是有效位
    wire [127:0] way_line [0:1];    // 把各路四个 Bank 的输出拼成 128 位。普通读只更新被读出的 Bank，读旧行准备替换时会同时更新整路的四个 Bank
    wire [  1:0] way_dirty;
    wire [  1:0] way_hit;

    assign way_hit[0] = way_tagv[0][0] && (way_tagv[0][20:1] == req_tag);
    assign way_hit[1] = way_tagv[1][0] && (way_tagv[1][20:1] == req_tag);

    wire hit                = |way_hit;
    wire hit_store          = (state == LOOKUP) && req_write && hit; // 当前处在 LOOKUP，正在处理的是写，且写命中.让当前 Store 下一拍进入 Write Buffer。
    wire [1:0] input_bank   = offset[3:2];

    // 上一笔写还在查表时，如果下一笔要读同一个字，就先等，避免读到旧值。
    // 读请求要同时读两路。写缓冲正在写同编号的 Bank 时，即使组号不同也得等。
    // store_to_same_word比较当前 Store 和新 Load 是否访问同一个字(写后读相关)
    wire store_to_same_word = (state == LOOKUP) && req_write &&             // 判断旧请求是不是store
                              (req_index == index) && (req_tag == tag) &&   // 是否写后读相关
                              (req_bank == input_bank);
    wire bank_busy          = wb_valid && (wb_bank == input_bank);          // Write buffer的地址跟请求的地址“重叠”
    wire load_conflict      = !op && (store_to_same_word || bank_busy);

    // 当前状态允许尝试为新请求读一次 Cache RAM
    wire lookup_slot = (state == IDLE) || (state == LOOKUP);
    // RAM 可以提前读，只有 accept 为 1 才记下新请求。  
    wire lookup_read = resetn && lookup_slot && valid && !load_conflict;    // 控制 RAM 是否开始查表

    assign addr_ok  = resetn && !load_conflict &&
                     ((state == IDLE) || ((state == LOOKUP) && hit));

    wire accept = valid && addr_ok;

// Request Buffer
    always @(posedge clk) begin
        if (accept) begin
            req_write <= op;
            req_index <= index;
            req_tag   <= tag;
            req_bank  <= input_bank;
            req_wstrb <= wstrb;
            req_wdata <= wdata;
        end
    end

// Write Buffer
    always @(posedge clk) begin
        if (!resetn) begin
            wb_valid <= 1'b0;               // wb_valid=0 对应教材的 IDLE，wb_valid=1 对应 WRITE
        end else begin
            wb_valid <= hit_store;
            if (hit_store) begin
                wb_way   <= way_hit[1];     // way_hit[1]为1就保存第1路，否则保存第0路
                wb_index <= req_index;
                wb_bank  <= req_bank;
                wb_wstrb <= req_wstrb;
                wb_wdata <= req_wdata;
            end
        end
    end

    // 有空位就优先用空位，两路都有效才用伪随机数lfsr选路。一次缺失只选一次。
    wire replace_way_next   = way_tagv[0][0]  && (!way_tagv[1][0] || lfsr[0]);
    // replace_read表示现在可以发起旧行读取
    wire replace_read       = (state == MISS) && wr_rdy;      // 只要cache Miss就得等待wr_rdy，才能保证如果要向内存写回数据时，AXI桥有能力接收

    // 同时读出旧行的四个 Bank。等待总线桥接收时，RAM 输出保持旧行的标签和数据。
    wire [127:0] replace_data = way_line[replace_way];

    // cache向AXI的写请求
    assign wr_req   = resetn && (state == REPLACE) && writeback_pending && wr_rdy;
    assign wr_type  = LINE_TRANSFER;
    assign wr_addr  = {way_tagv[replace_way][20:1], req_index, 4'b0000};
    assign wr_wstrb = 4'b1111;
    assign wr_data  = replace_data;

    // 旧行是干净的，可以直接读新行。如果要写回，就等总线桥能接收旧行时再发读请求。
    // 写回用旧行的标签tag，读新行用请求的标签。两笔请求可以在同一拍被接收。
    assign rd_req  = resetn && (state == REPLACE) && (!writeback_pending || wr_rdy);
    assign rd_type = LINE_TRANSFER;
    assign rd_addr = {req_tag, req_index, 4'b0000};

    // 表示 Cache 正在回填，且本拍返回的数据有效。word是字，32位
    wire refill_word_valid      = (state == REFILL) && ret_valid;
    // 当前等的字和 CPU 先前写缺失前lookup时要访问的是不是同一个字
    wire refill_is_target_word  = (refill_word_index == req_bank);
    // 收到第四个字且 ret_last 为 1 时，把整行数据、标签、有效位和脏位一起写入。
    wire refill_commit          = refill_word_valid && ret_last && (refill_word_index == 2'd3);

    // 写缺失时，只替换 wstrb 选中的字节，其余字节沿用内存返回的数据。
    wire [31:0] store_mask = {{8{req_wstrb[3]}}, {8{req_wstrb[2]}},
                              {8{req_wstrb[1]}}, {8{req_wstrb[0]}}};
    wire [31:0] refill_word = (req_write && refill_is_target_word)
                            ? ((req_wdata & store_mask) | (ret_data & ~store_mask))
                            : ret_data;
    wire [127:0] refill_line = {refill_word, refill_words};

    // 读命中的cache行
    wire [127:0] hit_line = way_hit[1] ? way_line[1] : way_line[0];
    // 这里 [req_bank * 32 +: 32] 是指从req_bank*32位开始向高位连续取32位
    assign rdata = (state == REFILL) ? ret_data : hit_line[req_bank * 32 +: 32];    // 读cache的结果，要么是从AXI总线返回的，要么是从两路中选出命中的cache line

    // 写请求在查表时确认一次。即使写缺失，后续填入新行时也不用再确认。
    // 读命中时直接返回数据，读缺失时，等请求的那个字从内存返回。
    assign data_ok = resetn && (((state == LOOKUP) && (hit || req_write)) ||                    // 在LOOKUP响应，读命中或者是写操作
                                (refill_word_valid && refill_is_target_word && !req_write));    // 在REFILL响应，只要AXI返回来的数据是CPU的target即可，同时要求先前发生缺失请求是Load（因为store在lookup时已经发出data_ok了）

    always @(posedge clk) begin
        if (!resetn) begin
            state             <= INIT;
            init_index        <= 8'd0;
            lfsr              <= 8'h01;
            writeback_pending <= 1'b0;
        end else begin
            case (state)
                INIT: begin     // 用于硬件初始化
                    init_index <= init_index + 1'b1;
                    if (init_index == 8'hff) begin
                        state <= IDLE;
                    end
                end
                IDLE: begin
                    if (accept) begin
                        state <= LOOKUP;
                    end
                end
                LOOKUP: begin
                    if (!hit) begin                     // 未命中时
                        replace_way <= replace_way_next;
                        lfsr        <= {lfsr[6:0], lfsr[7] ^ lfsr[5] ^ lfsr[4] ^ lfsr[3]};
                        state       <= MISS;
                    end else if (!accept) begin         // 旧请求命中且（没有新请求或无法接收新请求时）
                        state       <= IDLE;
                    end
                end
                MISS: begin
                    if (replace_read) begin                             // 可以发出旧行读取时（要等待wr_rdy）
                        writeback_pending   <= way_dirty[replace_way];    // 根据D位判断是否需要写回内存
                        state               <= REPLACE;
                    end
                end
                REPLACE: begin
                    if (wr_req)                                         
                        writeback_pending   <= 1'b0;  // 每次有新的写请求时，重置是否需要写回内存的记录信号
                    if (rd_req && rd_rdy) begin
                        refill_word_index   <= 2'd0;  // 桥刚刚收下一次整行读请求，四个字还没开始返回，所以重置接收到的32位数据的个数（从0记录）
                        state               <= REFILL;
                    end
                end
                REFILL: begin
                    if (refill_word_valid) begin    // 回填的数据有效时
                        refill_words        <= {refill_word, refill_words[95:32]};    // refill_words能存三个32位字。每次refill_word_valid=1，它就把新字放到最高的32位，同时把原来的高64位往低位移
                        refill_word_index   <= refill_word_index + 1'b1;
                        if (refill_commit)
                            state           <= IDLE;
                    end
                end
                default: begin
                    state      <= INIT;
                    init_index <= 8'd0;
                end
            endcase
        end
    end

    // 每路有一块标签 RAM 和四个数据 Bank，每个 Bank 存行内的一个字。每行另有一个脏位。
    genvar way, bank;
    generate
        for (way = 0; way < 2; way = way + 1) begin : gen_way
            // 初始化时两路一起清，替换时只读写选中的那一路。
            wire init_way         = (state == INIT);
            wire replace_read_way = replace_read && (replace_way == way);
            wire refill_write_way = refill_commit && (replace_way == way);
            wire hit_write_way    = wb_valid && (wb_way == way);

            // TagV 用一位写使能，每次把标签和有效位一起写入。
            wire        tagv_we   = init_way || refill_write_way;
            wire        tagv_en   = tagv_we  || lookup_read || replace_read_way;
            wire [ 7:0] tagv_addr = init_way ? init_index :                         // 选组
                                   (replace_read_way || refill_write_way) ? req_index : index;
            wire [20:0] tagv_in   = init_way ? 21'd0 : {req_tag, 1'b1};

            tagv_ram u_tagv_ram (
                .clka  (clk             ),
                .ena   (tagv_en         ),
                .wea   (tagv_we         ),
                .addra (tagv_addr       ),
                .dina  (tagv_in         ),
                .douta (way_tagv[way]   )   // 放入对应路中
            );

            // 初始化把有效位和脏位都清零。只有写入有效行才会置脏，所以检查脏位就能判断是否要写回。
            reg [255:0] dirty;
            always @(posedge clk) begin
                if (init_way)
                    dirty[init_index]   <= 1'b0;
                else if (refill_write_way)
                    dirty[req_index]    <= req_write;
                else if (hit_write_way)
                    dirty[wb_index]     <= 1'b1;
            end
            assign way_dirty[way] = dirty[req_index];

            for (bank = 0; bank < 4; bank = bank + 1) begin : gen_bank
                wire hit_write          = hit_write_way && (wb_bank == bank);
                wire lookup_bank_read   = lookup_read   && !op && (input_bank == bank);
                wire enable             = refill_write_way || hit_write || replace_read_way || lookup_bank_read;
                wire [ 7:0] addr        = hit_write ? wb_index :
                                         (replace_read_way || refill_write_way) ? req_index : index;
                // 填入新行时四个字节全写，写命中时只写 wstrb 选中的字节。
                wire [ 3:0] byte_we = refill_write_way ? 4'b1111 :
                                      hit_write ? wb_wstrb : 4'b0000;
                wire [31:0] word_in = refill_write_way ? refill_line[bank * 32 +: 32] : wb_wdata;

                data_bank_ram u_data_bank_ram (
                    .clka  (clk                             ),
                    .ena   (enable                          ),
                    .wea   (byte_we                         ),
                    .addra (addr                            ),
                    .dina  (word_in                         ),
                    .douta (way_line[way][bank * 32 +: 32]  )
                );
            end
        end
    endgenerate

endmodule
