// SPDX-License-Identifier: Apache-2.0
// Check every decoder output against the instruction tables in docs/isa.md.
module check;
  reg [15:0] instr;
  reg [2:0] side_count;
  reg side_en;
  wire is_jmp,is_wait,is_in,is_out,is_push,is_pull,is_mov,is_irq,is_set,is_nop;
  wire [4:0] delay,side_data,f_lo;
  wire [2:0] f_hi,mov_src;
  wire [1:0] wait_src,mov_op;
  wire side_valid,wait_pol,pp_if,pp_block,irq_clr,irq_wait;
  pio_decode dut(.*);
  wire [9:0] flags = {is_nop,is_set,is_irq,is_mov,is_pull,is_push,is_out,is_in,is_wait,is_jmp};

  integer n, opt, word, arg, kind, field, unit, width, cases;
  initial begin
    cases = 0;
    for (n=0; n<=5; n=n+1)
      for (opt=0; opt<=1; opt=opt+1)
        for (word=0; word<65536; word=word+1) begin
          side_count=n;
          side_en=opt;
          instr=word;
          #1;
          arg=word%256;
          case (word/8192)
            0: kind=0;
            1: kind=(arg%128>=96) ? 9 : 1;
            2: kind=(arg>=128 && arg<192) ? 9 : 2;
            3: kind=3;
            4: kind=(arg%32!=0) ? 9 : 4+arg/128;
            5: kind=(arg%32>=24) ? 9 : 6; // CRC slots are legal
            6: kind=(arg>=128) ? 9 : 7;
            7: kind=(arg<96 || (arg>=128 && arg<160)) ? 8 : 9;
          endcase
          field=(word/256)%32;
          unit=2**(5-n);
          width=(n>opt) ? n-opt : 0;
          if (flags !== (10'b1 << kind) ||
              delay !== field%unit || side_data !== (field/unit)%(2**width) ||
              side_valid !== (width>0 && (!opt || field>=16)) ||
              {f_hi,f_lo} !== instr[7:0] ||
              {wait_pol,wait_src} !== instr[7:5] ||
              {pp_if,pp_block} !== instr[6:5] ||
              {irq_clr,irq_wait} !== instr[6:5] ||
              {mov_op,mov_src} !== instr[4:0])
            $fatal(1,"instr=%h count=%d opt=%b flags=%b delay=%d valid=%b data=%d",
                   instr,side_count,side_en,flags,delay,side_valid,side_data);
          cases=cases+1;
        end
    $display("PASS: %0d decoder cases",cases);
  end
endmodule
