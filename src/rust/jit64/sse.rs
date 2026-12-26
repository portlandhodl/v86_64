//! Native code generation for SSE instructions: floating point, comparisons, conversions, moves
//! and packed integer operations.
//!
//! The registers stay in the cpu state in memory. A source operand is a host pointer, to a register
//! or to guest memory after its tlb lookup, so it can be loaded as whatever type (and as often as)
//! an instruction needs. Like the integer instructions in jit64.rs, these don't sync the registers
//! or lazy flags and keep the data tlb cache.
//!
//! x86 specifies which NaN an operation returns, wasm doesn't. Instructions that return a NaN are
//! handled by the interpreter's handler (cpu::jit64_sse_slow), everything else inline.

use super::*;
use crate::wasmgen::wasm_opcodes as op;

/// Operand types: how a source is loaded
#[derive(Copy, Clone, PartialEq)]
enum Ty {
    F32,
    F64,
    V128,
}

enum Src {
    /// Offset of the register in the cpu state
    Xmm(u32),
    /// Local with a host pointer
    Mem(Val),
}

fn xmm(r: u32) -> u32 { global_pointers::get_reg_xmm_offset(r) }
fn reg_field(ctx: &JitContext, modrm_byte: u8) -> u32 {
    (modrm_byte >> 3 & 7) as u32 | ctx.cpu.rex_r()
}
fn rm_field(ctx: &JitContext, modrm_byte: u8) -> u32 { (modrm_byte & 7) as u32 | ctx.cpu.rex_b() }

/// Decode the r/m operand and look up its page. bits is the size of the access. The pointer is
/// valid until the next memory access.
fn gen_src(ctx: &mut JitContext, bits: u32, modrm_byte: u8, imm_len: u32) -> (Src, u8) {
    if modrm_byte >= 0xC0 {
        let imm = if imm_len != 0 { ctx.cpu.read_imm8() } else { 0 };
        return (Src::Xmm(xmm(rm_field(ctx, modrm_byte))), imm);
    }
    let m = decode_modrm(ctx.cpu, modrm_byte);
    // before the address is generated: rip-relative addresses are relative to the end of the
    // instruction
    let imm = if imm_len != 0 { ctx.cpu.read_imm8() } else { 0 };
    let address = gen_modrm_address_local(ctx, &m);
    gen_lookup(ctx, bits, &address, Access::Read);
    let entry = cached_entry_val(&tlb_cache(ctx));
    gen_pointer_from_entry(ctx, &address, &entry);
    ctx.builder.free_local_i64(address);
    let pointer = if cfg!(feature = "mem64") {
        Val::I64(ctx.builder.set_new_local_i64())
    }
    else {
        Val::I32(ctx.builder.set_new_local())
    };
    (Src::Mem(pointer), imm)
}

impl Src {
    fn i32(&self, ctx: &mut JitContext) {
        match self {
            Src::Xmm(offset) => ctx.builder.load_fixed_i32(*offset),
            Src::Mem(p) => {
                p.get(ctx);
                gen_load(ctx, 32);
            },
        }
    }
    fn i64(&self, ctx: &mut JitContext) {
        match self {
            Src::Xmm(offset) => ctx.builder.load_fixed_i64(*offset),
            Src::Mem(p) => {
                p.get(ctx);
                gen_load(ctx, 64);
            },
        }
    }
    fn v128(&self, ctx: &mut JitContext) {
        match self {
            Src::Xmm(offset) => {
                ctx.builder.const_i32(*offset as i32);
                ctx.builder.load_v128(0);
            },
            Src::Mem(p) => {
                p.get(ctx);
                if cfg!(feature = "mem64") {
                    ctx.builder.load_guest_v128(0);
                }
                else {
                    ctx.builder.load_v128(0);
                }
            },
        }
    }
    fn load(&self, ctx: &mut JitContext, ty: Ty) {
        match ty {
            Ty::F32 => {
                self.i32(ctx);
                ctx.builder.op(op::OP_F32REINTERPRETI32);
            },
            Ty::F64 => {
                self.i64(ctx);
                ctx.builder.op(op::OP_F64REINTERPRETI64);
            },
            Ty::V128 => self.v128(ctx),
        }
    }
    fn free(self, ctx: &mut JitContext) {
        if let Src::Mem(p) = self {
            p.free(ctx)
        }
    }
}

/// Store the i64 on the stack to an aligned offset in the cpu state
fn store_i64_from_stack(ctx: &mut JitContext, offset: u32) {
    let l = ctx.builder.set_new_local_i64();
    ctx.builder.const_i32(offset as i32);
    ctx.builder.get_local_i64(&l);
    ctx.builder.store_aligned_i64(0);
    ctx.builder.free_local_i64(l);
}
fn store_zero_i64(ctx: &mut JitContext, offset: u32) {
    ctx.builder.const_i32(offset as i32);
    ctx.builder.const_i64(0);
    ctx.builder.store_aligned_i64(0);
}

/// Load a whole register (movdqa, movaps, movups, ...) from a register or memory.
///
/// Processors forward a store to a load that is contained in it, but stall if the load needs data
/// of several recent stores. Scalar instructions store the low half only, so copies between
/// registers use halves, except for the integer moves, which are followed by packed instructions.
pub fn gen_mov_load(ctx: &mut JitContext, modrm_byte: u8, is_integer: bool) {
    gen_sse_task_switch_check(ctx);
    let r = xmm(reg_field(ctx, modrm_byte));
    let (src, _) = gen_src(ctx, 128, modrm_byte, 0);
    match src {
        Src::Xmm(offset) if !is_integer => {
            for i in [0, 8] {
                ctx.builder.const_i32((r + i) as i32);
                ctx.builder.load_fixed_i64(offset + i);
                ctx.builder.store_aligned_i64(0);
            }
        },
        _ => {
            ctx.builder.const_i32(r as i32);
            src.v128(ctx);
            ctx.builder.store_v128(0);
        },
    }
    src.free(ctx);
}

/// xorps/xorpd/pxor of a register with itself
fn gen_zero(ctx: &mut JitContext, r: u32) {
    ctx.builder.const_i32(xmm(r) as i32);
    ctx.builder.const_v128(&[0; 16]);
    ctx.builder.store_v128(0);
}

/// andps, andnps, orps, xorps and the pd forms. In halves: these are mostly used on scalars (to
/// negate, for the absolute value), whose low half was just stored (see gen_mov_load)
fn gen_float_logic(ctx: &mut JitContext, opcode: u32, modrm_byte: u8) {
    let r = xmm(reg_field(ctx, modrm_byte));
    let (src, _) = gen_src(ctx, 128, modrm_byte, 0);
    let mut halves = vec![];
    for i in [0, 8] {
        match &src {
            Src::Xmm(offset) => ctx.builder.load_fixed_i64(offset + i),
            Src::Mem(p) => {
                p.get(ctx);
                if cfg!(feature = "mem64") {
                    ctx.builder.load_guest_i64(i);
                }
                else {
                    ctx.builder.load_unaligned_i64(i);
                }
            },
        }
        halves.push(ctx.builder.set_new_local_i64());
    }
    src.free(ctx);
    for (half, i) in halves.into_iter().zip([0, 8]) {
        ctx.builder.const_i32((r + i) as i32);
        ctx.builder.load_fixed_i64(r + i);
        if opcode & 0xFF == 0x55 {
            ctx.builder.const_i64(-1);
            ctx.builder.xor_i64();
        }
        ctx.builder.get_local_i64(&half);
        match opcode & 0xFF {
            0x54 | 0x55 => ctx.builder.and_i64(),
            0x56 => ctx.builder.or_i64(),
            _ => ctx.builder.xor_i64(),
        }
        ctx.builder.store_aligned_i64(0);
        ctx.builder.free_local_i64(half);
    }
}

/// dst = simd op (dst, src), or op (src, dst) if swapped
fn gen_packed(ctx: &mut JitContext, modrm_byte: u8, simd_op: u32, swapped: bool) {
    let r = xmm(reg_field(ctx, modrm_byte));
    let (src, _) = gen_src(ctx, 128, modrm_byte, 0);
    let dst = Src::Xmm(r);
    ctx.builder.const_i32(r as i32);
    if swapped {
        src.v128(ctx);
        dst.v128(ctx);
    }
    else {
        dst.v128(ctx);
        src.v128(ctx);
    }
    ctx.builder.simd_binop(simd_op);
    ctx.builder.store_v128(0);
    src.free(ctx);
}

/// dst = bytes selected from dst (0-15) and src (16-31)
fn gen_shuffle(ctx: &mut JitContext, r: u32, src: &Src, lanes: &[u8; 16]) {
    ctx.builder.const_i32(r as i32);
    Src::Xmm(r).v128(ctx);
    src.v128(ctx);
    ctx.builder.i8x16_shuffle(lanes);
    ctx.builder.store_v128(0);
}

/// Bytes of a shuffle given in elements of the given size
fn lanes_of(size: usize, elements: &[u8]) -> [u8; 16] {
    let mut lanes = [0; 16];
    for (i, lane) in lanes.iter_mut().enumerate() {
        *lane = elements[i / size] * size as u8 + (i % size) as u8;
    }
    lanes
}

fn gen_unpack(ctx: &mut JitContext, modrm_byte: u8, size: usize, high: bool) {
    let r = xmm(reg_field(ctx, modrm_byte));
    let (src, _) = gen_src(ctx, 128, modrm_byte, 0);
    let n = 16 / size;
    let first = if high { n / 2 } else { 0 };
    let elements: Vec<u8> = (0..n)
        .map(|i| (first + i / 2 + if i % 2 == 1 { n } else { 0 }) as u8)
        .collect();
    gen_shuffle(ctx, r, &src, &lanes_of(size, &elements));
    src.free(ctx);
}

/// The result of an operation is in a local: store it to the low bits of register r, or let the
/// interpreter's handler compute it if it's (in any lane) a NaN
fn gen_store_unless_nan(ctx: &mut JitContext, opcode: u32, r: u32, src: &Src, src_ty: Ty, ty: Ty) {
    let wasm_type = match ty {
        Ty::F32 => op::TYPE_F32,
        Ty::F64 => op::TYPE_F64,
        Ty::V128 => op::TYPE_V128,
    };
    let result = ctx.builder.set_new_local_typed(wasm_type);
    ctx.builder.get_local_typed(&result);
    ctx.builder.get_local_typed(&result);
    match ty {
        Ty::F32 => ctx.builder.op(op::OP_F32NE),
        Ty::F64 => ctx.builder.op(op::OP_F64NE),
        Ty::V128 => {
            // works for packed doubles too: only the operand's comparison depends on the type
            if is_packed_double_result(opcode) {
                ctx.builder.simd_binop(op::SIMD_F64X2_EQ);
            }
            else {
                ctx.builder.simd_binop(op::SIMD_F32X4_EQ);
            }
            ctx.builder.simd_binop(op::SIMD_I32X4_ALL_TRUE);
            ctx.builder.eqz_i32();
        },
    }
    ctx.builder.if_void_unlikely();
    {
        ctx.builder.const_i32(opcode as i32);
        match (src_ty, src) {
            (Ty::V128, Src::Xmm(offset)) => {
                ctx.builder.load_fixed_i64(*offset);
                ctx.builder.load_fixed_i64(*offset + 8);
            },
            (Ty::V128, Src::Mem(p)) => {
                p.get(ctx);
                gen_load(ctx, 64);
                p.get(ctx);
                if cfg!(feature = "mem64") {
                    ctx.builder.load_guest_i64(8);
                }
                else {
                    ctx.builder.load_unaligned_i64(8);
                }
            },
            (Ty::F64, _) => {
                src.i64(ctx);
                ctx.builder.const_i64(0);
            },
            (Ty::F32, _) => {
                src.i32(ctx);
                ctx.builder.extend_unsigned_i32_to_i64();
                ctx.builder.const_i64(0);
            },
        }
        ctx.builder.const_i32(r as i32);
        ctx.builder.call_fn4_i32_i64_i64_i32_ret("jit64_sse_slow");
        ctx.builder.drop_();
    }
    ctx.builder.else_();
    {
        ctx.builder.const_i32(xmm(r) as i32);
        ctx.builder.get_local_typed(&result);
        match ty {
            Ty::F32 => {
                ctx.builder.op(op::OP_I32REINTERPRETF32);
                ctx.builder.store_aligned_i32(0);
            },
            Ty::F64 => {
                ctx.builder.op(op::OP_I64REINTERPRETF64);
                ctx.builder.store_aligned_i64(0);
            },
            Ty::V128 => ctx.builder.store_v128(0),
        }
    }
    ctx.builder.block_end();
    ctx.builder.free_local_typed(result);
}

fn is_packed_double_result(opcode: u32) -> bool { opcode >> 16 == 0x66 || opcode == 0x0F5A }

/// add, mul, sub, min, div, max, sqrt (opcodes 51, 58, 59, 5C-5F)
fn gen_arith(ctx: &mut JitContext, opcode: u32, modrm_byte: u8) {
    let ty = match opcode >> 8 {
        0xF20F => Ty::F64,
        0xF30F => Ty::F32,
        _ => Ty::V128,
    };
    let bits = match ty {
        Ty::F32 => 32,
        Ty::F64 => 64,
        Ty::V128 => 128,
    };
    let r = reg_field(ctx, modrm_byte);
    let (src, _) = gen_src(ctx, bits, modrm_byte, 0);
    let dst = Src::Xmm(xmm(r));
    let which = opcode & 0xFF;
    match (which, ty) {
        (0x51, _) => src.load(ctx, ty),
        // min: dst < src ? dst : src, which is wasm's pmin(src, dst)
        (0x5D | 0x5F, Ty::V128) => {
            src.load(ctx, ty);
            dst.load(ctx, ty);
        },
        (0x5D | 0x5F, _) => {
            dst.load(ctx, ty);
            src.load(ctx, ty);
            dst.load(ctx, ty);
            src.load(ctx, ty);
        },
        _ => {
            dst.load(ctx, ty);
            src.load(ctx, ty);
        },
    }
    if ty == Ty::V128 {
        let double = opcode >> 16 == 0x66;
        ctx.builder.simd_binop(match which {
            0x51 => 0xE3 + if double { 0xC } else { 0 },
            0x58 => 0xE4 + if double { 0xC } else { 0 },
            0x5C => 0xE5 + if double { 0xC } else { 0 },
            0x59 => 0xE6 + if double { 0xC } else { 0 },
            0x5E => 0xE7 + if double { 0xC } else { 0 },
            0x5D => 0xEA + if double { 0xC } else { 0 }, // pmin
            0x5F => 0xEB + if double { 0xC } else { 0 }, // pmax
            _ => unreachable!(),
        });
    }
    else {
        let double = ty == Ty::F64;
        match which {
            0x5D | 0x5F => {
                ctx.builder.op(match (which, double) {
                    (0x5D, true) => op::OP_F64LT,
                    (0x5D, false) => op::OP_F32LT,
                    (_, true) => op::OP_F64GT,
                    (_, false) => op::OP_F32GT,
                });
                ctx.builder.select();
            },
            _ => ctx.builder.op(match (which, double) {
                (0x51, true) => op::OP_F64SQRT,
                (0x51, false) => op::OP_F32SQRT,
                (0x58, true) => op::OP_F64ADD,
                (0x58, false) => op::OP_F32ADD,
                (0x59, true) => op::OP_F64MUL,
                (0x59, false) => op::OP_F32MUL,
                (0x5C, true) => op::OP_F64SUB,
                (0x5C, false) => op::OP_F32SUB,
                (0x5E, true) => op::OP_F64DIV,
                (0x5E, false) => op::OP_F32DIV,
                _ => unreachable!(),
            }),
        }
    }
    gen_store_unless_nan(ctx, opcode, r, &src, ty, ty);
    src.free(ctx);
}

/// ucomiss/ucomisd/comiss/comisd: zf, pf and cf from the comparison, the other flags are cleared
fn gen_comis(ctx: &mut JitContext, opcode: u32, modrm_byte: u8) {
    let double = opcode >> 16 == 0x66;
    let (ty, wasm_type, bits) =
        if double { (Ty::F64, op::TYPE_F64, 64) } else { (Ty::F32, op::TYPE_F32, 32) };
    let (lt, gt, ge, ne) = if double {
        (op::OP_F64LT, op::OP_F64GT, op::OP_F64GE, op::OP_F64NE)
    }
    else {
        (op::OP_F32LT, op::OP_F32GT, op::OP_F32GE, op::OP_F32NE)
    };
    let dst = Src::Xmm(xmm(reg_field(ctx, modrm_byte)));
    let (src, _) = gen_src(ctx, bits, modrm_byte, 0);
    dst.load(ctx, ty);
    let a = ctx.builder.set_new_local_typed(wasm_type);
    src.load(ctx, ty);
    let b = ctx.builder.set_new_local_typed(wasm_type);
    src.free(ctx);

    // all flags are overwritten, but later instructions that leave af undefined compute it from
    // last_op1, like the interpreter
    gen_commit_deferred_flags(ctx);
    ctx.builder.const_i32(global_pointers::flags_changed as i32);
    ctx.builder.const_i32(0);
    ctx.builder.store_aligned_i32(0);

    let compare = |ctx: &mut JitContext, x, y, opcode| {
        ctx.builder.get_local_typed(x);
        ctx.builder.get_local_typed(y);
        ctx.builder.op(opcode);
    };
    ctx.builder.const_i32(global_pointers::flags as i32);
    ctx.builder.load_fixed_i32(global_pointers::flags as u32);
    ctx.builder.const_i32(!FLAGS_ALL);
    ctx.builder.and_i32();
    // cf: less or unordered
    compare(ctx, &a, &b, ge);
    ctx.builder.eqz_i32();
    ctx.builder.or_i32();
    // zf: equal or unordered
    compare(ctx, &a, &b, lt);
    compare(ctx, &a, &b, gt);
    ctx.builder.or_i32();
    ctx.builder.eqz_i32();
    ctx.builder.const_i32(6);
    ctx.builder.shl_i32();
    ctx.builder.or_i32();
    // pf: unordered
    compare(ctx, &a, &a, ne);
    compare(ctx, &b, &b, ne);
    ctx.builder.or_i32();
    ctx.builder.const_i32(2);
    ctx.builder.shl_i32();
    ctx.builder.or_i32();
    ctx.builder.store_aligned_i32(0);
    ctx.builder.free_local_typed(a);
    ctx.builder.free_local_typed(b);
    ctx.flags64 = Flags64::Word;
}

/// cmpps/cmppd/cmpss/cmpsd with the predicate in an immediate
fn gen_cmp(ctx: &mut JitContext, opcode: u32, modrm_byte: u8) {
    let r = xmm(reg_field(ctx, modrm_byte));
    let dst = Src::Xmm(r);
    let ty = match opcode >> 8 {
        0xF20F => Ty::F64,
        0xF30F => Ty::F32,
        _ => Ty::V128,
    };
    let bits = match ty {
        Ty::F32 => 32,
        Ty::F64 => 64,
        Ty::V128 => 128,
    };
    let (src, imm) = gen_src(ctx, bits, modrm_byte, 1);
    let predicate = imm & 7;
    let negate = predicate & 4 != 0;
    let double = ty == Ty::F64 || opcode >> 16 == 0x66;
    // simd opcodes: eq, lt, le; the scalar opcodes are in the same order with different gaps
    let (simd_op, scalar_op) = match (predicate & 3, double) {
        (0, false) => (op::SIMD_F32X4_EQ, op::OP_F32EQ),
        (1, false) => (op::SIMD_F32X4_LT, op::OP_F32LT),
        (2, false) => (op::SIMD_F32X4_LE, op::OP_F32LE),
        (_, false) => (op::SIMD_F32X4_EQ, op::OP_F32EQ),
        (0, true) => (op::SIMD_F64X2_EQ, op::OP_F64EQ),
        (1, true) => (op::SIMD_F64X2_LT, op::OP_F64LT),
        (2, true) => (op::SIMD_F64X2_LE, op::OP_F64LE),
        (_, true) => (op::SIMD_F64X2_EQ, op::OP_F64EQ),
    };
    ctx.builder.const_i32(r as i32);
    if predicate & 3 == 3 {
        // ordered: both operands are equal to themselves
        for x in [&dst, &src] {
            x.load(ctx, ty);
            x.load(ctx, ty);
            if ty == Ty::V128 {
                ctx.builder.simd_binop(simd_op)
            }
            else {
                ctx.builder.op(scalar_op)
            }
        }
        if ty == Ty::V128 {
            ctx.builder.simd_binop(op::SIMD_V128_AND);
        }
        else {
            ctx.builder.and_i32();
        }
    }
    else {
        dst.load(ctx, ty);
        src.load(ctx, ty);
        if ty == Ty::V128 {
            ctx.builder.simd_binop(simd_op)
        }
        else {
            ctx.builder.op(scalar_op)
        }
    }
    // predicate 3 is unordered, 7 is ordered: the other way around than the others
    let negate = negate != (predicate & 3 == 3);
    match ty {
        Ty::V128 => {
            if negate {
                ctx.builder.simd_binop(op::SIMD_V128_NOT);
            }
            ctx.builder.store_v128(0);
        },
        _ => {
            // 0 or 1 to a mask: 0 - x, or x - 1 if negated
            let x = ctx.builder.set_new_local();
            if negate {
                ctx.builder.get_local(&x);
                ctx.builder.const_i32(1);
            }
            else {
                ctx.builder.const_i32(0);
                ctx.builder.get_local(&x);
            }
            ctx.builder.sub_i32();
            ctx.builder.free_local(x);
            if ty == Ty::F64 {
                ctx.builder.extend_signed_i32_to_i64();
                ctx.builder.store_aligned_i64(0);
            }
            else {
                ctx.builder.store_aligned_i32(0);
            }
        },
    }
    src.free(ctx);
}

/// cvtsi2ss/cvtsi2sd: the source is a general purpose register or memory
fn gen_cvtsi2s(ctx: &mut JitContext, opcode: u32, modrm_byte: u8) {
    let bits = if ctx.cpu.rex_w() { 64 } else { 32 };
    let r = xmm(reg_field(ctx, modrm_byte));
    let src = if modrm_byte >= 0xC0 {
        Opnd::Reg(rm_field(ctx, modrm_byte))
    }
    else {
        Opnd::Mem(decode_modrm(ctx.cpu, modrm_byte))
    };
    gen_get_operand(ctx, bits, &src);
    let value = set_new_val(ctx, bits);
    ctx.builder.const_i32(r as i32);
    value.get(ctx);
    if opcode == 0xF20F2A {
        ctx.builder
            .op(if bits == 64 { op::OP_F64CONVERTSI64 } else { op::OP_F64CONVERTSI32 });
        ctx.builder.op(op::OP_I64REINTERPRETF64);
        ctx.builder.store_aligned_i64(0);
    }
    else {
        ctx.builder
            .op(if bits == 64 { op::OP_F32CONVERTSI64 } else { op::OP_F32CONVERTSI32 });
        ctx.builder.op(op::OP_I32REINTERPRETF32);
        ctx.builder.store_aligned_i32(0);
    }
    value.free(ctx);
}

/// cvttss2si/cvttsd2si
fn gen_cvtts2si(ctx: &mut JitContext, opcode: u32, modrm_byte: u8) {
    let bits = if ctx.cpu.rex_w() { 64 } else { 32 };
    let r = reg_field(ctx, modrm_byte);
    let double = opcode == 0xF20F2C;
    let (src, _) = gen_src(ctx, if double { 64 } else { 32 }, modrm_byte, 0);
    if double {
        src.load(ctx, Ty::F64);
    }
    else {
        src.load(ctx, Ty::F32);
        ctx.builder.op(op::OP_F64PROMOTEF32);
    }
    src.free(ctx);
    let x = ctx.builder.set_new_local_typed(op::TYPE_F64);
    // the bounds of the values that fit after truncation; false for NaN
    ctx.builder.get_local_typed(&x);
    let (low, high): (f64, f64) = if bits == 64 {
        (-9223372036854775808.0, 9223372036854775808.0)
    }
    else {
        (-2147483649.0, 2147483648.0)
    };
    ctx.builder.const_i64(low.to_bits() as i64);
    ctx.builder.op(op::OP_F64REINTERPRETI64);
    ctx.builder
        .op(if bits == 64 { op::OP_F64GE } else { op::OP_F64GT });
    ctx.builder.get_local_typed(&x);
    ctx.builder.const_i64(high.to_bits() as i64);
    ctx.builder.op(op::OP_F64REINTERPRETI64);
    ctx.builder.op(op::OP_F64LT);
    ctx.builder.and_i32();
    if bits == 64 {
        ctx.builder.if_i64();
        ctx.builder.get_local_typed(&x);
        ctx.builder.op(op::OP_I64TRUNCSF64);
        ctx.builder.else_();
        ctx.builder.const_i64(i64::MIN);
    }
    else {
        ctx.builder.if_i32();
        ctx.builder.get_local_typed(&x);
        ctx.builder.op(op::OP_I32TRUNCSF64);
        ctx.builder.else_();
        ctx.builder.const_i32(i32::MIN);
    }
    ctx.builder.block_end();
    ctx.builder.free_local_typed(x);
    gen_set_reg_from_stack(ctx, bits, r);
}

/// Store the low bits of a register to memory (movss, movsd, movd, movq, movlps, movhps stores)
fn gen_store_scalar(ctx: &mut JitContext, modrm_byte: u8, bits: u32, offset: u32) {
    let m = decode_modrm(ctx.cpu, modrm_byte);
    let address = gen_modrm_address_local(ctx, &m);
    if bits == 64 {
        ctx.builder.load_fixed_i64(offset);
    }
    else {
        ctx.builder.load_fixed_i32(offset);
    }
    let value = set_new_val(ctx, bits);
    gen_safe_write(ctx, bits, &address, &value);
    value.free(ctx);
    ctx.builder.free_local_i64(address);
}

/// Generate an instruction of the list in generate_jit64.js (native_sse). The register form of
/// instructions that only have a memory form (and the other way around) isn't handled here.
pub fn gen_sse(ctx: &mut JitContext, opcode: u32, modrm_byte: u8) {
    gen_sse_task_switch_check(ctx);
    let is_reg = modrm_byte >= 0xC0;
    match opcode {
        // full register moves
        0x660F10 | 0x660F28 => return gen_mov_load(ctx, modrm_byte, false),
        0x660F11 | 0x660F29 | 0x0F2B | 0x660F2B | 0x660FE7 => {
            return gen_sse_mov_store(ctx, modrm_byte)
        },

        0xF20F10 | 0xF30F10 | 0xF30F7E => {
            // movsd, movss, movq xmm, xmm/m
            let bits = if opcode == 0xF30F10 { 32 } else { 64 };
            let r = xmm(reg_field(ctx, modrm_byte));
            let (src, _) = gen_src(ctx, bits, modrm_byte, 0);
            if is_reg && bits == 32 {
                ctx.builder.const_i32(r as i32);
                src.i32(ctx);
                ctx.builder.store_aligned_i32(0);
            }
            else {
                ctx.builder.const_i32(r as i32);
                if bits == 32 {
                    src.i32(ctx);
                    ctx.builder.extend_unsigned_i32_to_i64();
                }
                else {
                    src.i64(ctx);
                }
                ctx.builder.store_aligned_i64(0);
            }
            if !is_reg || opcode == 0xF30F7E {
                store_zero_i64(ctx, r + 8);
            }
            src.free(ctx);
        },
        0xF20F11 | 0xF30F11 | 0x660FD6 => {
            // movsd, movss, movq xmm/m, xmm
            let bits = if opcode == 0xF30F11 { 32 } else { 64 };
            let r = xmm(reg_field(ctx, modrm_byte));
            if !is_reg {
                return gen_store_scalar(ctx, modrm_byte, bits, r);
            }
            let rm = xmm(rm_field(ctx, modrm_byte));
            ctx.builder.const_i32(rm as i32);
            if bits == 32 {
                ctx.builder.load_fixed_i32(r);
                ctx.builder.store_aligned_i32(0);
            }
            else {
                ctx.builder.load_fixed_i64(r);
                ctx.builder.store_aligned_i64(0);
            }
            if opcode == 0x660FD6 {
                store_zero_i64(ctx, rm + 8);
            }
        },
        0x0F12 | 0x0F16 | 0x660F12 | 0x660F16 => {
            // movlps/movhps load, movhlps/movlhps
            let high = opcode & 0xFF == 0x16;
            let r = xmm(reg_field(ctx, modrm_byte)) + if high { 8 } else { 0 };
            if is_reg {
                let rm = xmm(rm_field(ctx, modrm_byte)) + if high { 0 } else { 8 };
                ctx.builder.const_i32(r as i32);
                ctx.builder.load_fixed_i64(rm);
                ctx.builder.store_aligned_i64(0);
            }
            else {
                let (src, _) = gen_src(ctx, 64, modrm_byte, 0);
                ctx.builder.const_i32(r as i32);
                src.i64(ctx);
                ctx.builder.store_aligned_i64(0);
                src.free(ctx);
            }
        },
        0x0F13 | 0x660F13 => {
            let r = xmm(reg_field(ctx, modrm_byte));
            gen_store_scalar(ctx, modrm_byte, 64, r)
        },
        0x0F17 | 0x660F17 => {
            let r = xmm(reg_field(ctx, modrm_byte)) + 8;
            gen_store_scalar(ctx, modrm_byte, 64, r)
        },
        0x660F6E => {
            // movd/movq xmm, r/m
            let bits = if ctx.cpu.rex_w() { 64 } else { 32 };
            let r = xmm(reg_field(ctx, modrm_byte));
            let src = if is_reg {
                Opnd::Reg(rm_field(ctx, modrm_byte))
            }
            else {
                Opnd::Mem(decode_modrm(ctx.cpu, modrm_byte))
            };
            gen_get_operand(ctx, bits, &src);
            if bits == 32 {
                ctx.builder.extend_unsigned_i32_to_i64();
            }
            store_i64_from_stack(ctx, r);
            store_zero_i64(ctx, r + 8);
        },
        0x660F7E => {
            // movd/movq r/m, xmm
            let bits = if ctx.cpu.rex_w() { 64 } else { 32 };
            let r = xmm(reg_field(ctx, modrm_byte));
            if !is_reg {
                return gen_store_scalar(ctx, modrm_byte, bits, r);
            }
            if bits == 64 {
                ctx.builder.load_fixed_i64(r);
            }
            else {
                ctx.builder.load_fixed_i32(r);
            }
            let rm = rm_field(ctx, modrm_byte);
            gen_set_reg_from_stack(ctx, bits, rm);
        },
        0x0F50 | 0x660F50 | 0x660FD7 => {
            // movmskps, movmskpd, pmovmskb
            Src::Xmm(xmm(rm_field(ctx, modrm_byte))).v128(ctx);
            ctx.builder.simd_binop(match opcode {
                0x0F50 => op::SIMD_I32X4_BITMASK,
                0x660F50 => op::SIMD_I64X2_BITMASK,
                _ => op::SIMD_I8X16_BITMASK,
            });
            let r = reg_field(ctx, modrm_byte);
            gen_set_reg_from_stack(ctx, 32, r);
        },

        0xF20F2A | 0xF30F2A => gen_cvtsi2s(ctx, opcode, modrm_byte),
        0xF20F2C | 0xF30F2C => gen_cvtts2si(ctx, opcode, modrm_byte),
        0xF20F5A | 0xF30F5A => {
            // cvtsd2ss, cvtss2sd
            let r = reg_field(ctx, modrm_byte);
            let from_double = opcode == 0xF20F5A;
            let (src_ty, bits) = if from_double { (Ty::F64, 64) } else { (Ty::F32, 32) };
            let (src, _) = gen_src(ctx, bits, modrm_byte, 0);
            src.load(ctx, src_ty);
            ctx.builder
                .op(if from_double { op::OP_F32DEMOTEF64 } else { op::OP_F64PROMOTEF32 });
            let ty = if from_double { Ty::F32 } else { Ty::F64 };
            gen_store_unless_nan(ctx, opcode, r, &src, src_ty, ty);
            src.free(ctx);
        },
        0x0F5A | 0xF30FE6 => {
            // cvtps2pd, cvtdq2pd: from the low half
            let r = reg_field(ctx, modrm_byte);
            let (src, _) = gen_src(ctx, 64, modrm_byte, 0);
            if opcode == 0x0F5A {
                src.i64(ctx);
                ctx.builder.simd_binop(op::SIMD_I64X2_SPLAT);
                ctx.builder.simd_binop(op::SIMD_F64X2_PROMOTE_LOW_F32X4);
                gen_store_unless_nan(ctx, opcode, r, &src, Ty::F64, Ty::V128);
            }
            else {
                ctx.builder.const_i32(xmm(r) as i32);
                src.i64(ctx);
                ctx.builder.simd_binop(op::SIMD_I64X2_SPLAT);
                ctx.builder.simd_binop(op::SIMD_F64X2_CONVERT_LOW_I32X4_S);
                ctx.builder.store_v128(0);
            }
            src.free(ctx);
        },
        0x0F5B => {
            // cvtdq2ps
            let r = xmm(reg_field(ctx, modrm_byte));
            let (src, _) = gen_src(ctx, 128, modrm_byte, 0);
            ctx.builder.const_i32(r as i32);
            src.v128(ctx);
            ctx.builder.simd_binop(op::SIMD_F32X4_CONVERT_I32X4_S);
            ctx.builder.store_v128(0);
            src.free(ctx);
        },

        0x0F2E | 0x0F2F | 0x660F2E | 0x660F2F => gen_comis(ctx, opcode, modrm_byte),
        0x0FC2 | 0x660FC2 | 0xF20FC2 | 0xF30FC2 => gen_cmp(ctx, opcode, modrm_byte),

        0x0FC6 | 0x660FC6 => {
            // shufps, shufpd
            let r = xmm(reg_field(ctx, modrm_byte));
            let (src, imm) = gen_src(ctx, 128, modrm_byte, 1);
            let lanes = if opcode == 0x0FC6 {
                lanes_of(
                    4,
                    &[imm & 3, imm >> 2 & 3, 4 + (imm >> 4 & 3), 4 + (imm >> 6)],
                )
            }
            else {
                lanes_of(8, &[imm & 1, 2 + (imm >> 1 & 1)])
            };
            gen_shuffle(ctx, r, &src, &lanes);
            src.free(ctx);
        },
        0xF20F70 | 0xF30F70 | 0x660F70 => {
            // pshuflw, pshufhw, pshufd: all elements from the source
            let r = xmm(reg_field(ctx, modrm_byte));
            let (src, imm) = gen_src(ctx, 128, modrm_byte, 1);
            let sel = [imm & 3, imm >> 2 & 3, imm >> 4 & 3, imm >> 6];
            let mut lanes = match opcode {
                0xF20F70 => lanes_of(2, &[sel[0], sel[1], sel[2], sel[3], 4, 5, 6, 7]),
                0xF30F70 => lanes_of(
                    2,
                    &[0, 1, 2, 3, 4 + sel[0], 4 + sel[1], 4 + sel[2], 4 + sel[3]],
                ),
                _ => lanes_of(4, &sel),
            };
            for lane in lanes.iter_mut() {
                *lane += 16;
            }
            gen_shuffle(ctx, r, &src, &lanes);
            src.free(ctx);
        },
        0x660F60 => gen_unpack(ctx, modrm_byte, 1, false),
        0x660F61 => gen_unpack(ctx, modrm_byte, 2, false),
        0x660F62 | 0x0F14 => gen_unpack(ctx, modrm_byte, 4, false),
        0x660F6C | 0x660F14 => gen_unpack(ctx, modrm_byte, 8, false),
        0x660F68 => gen_unpack(ctx, modrm_byte, 1, true),
        0x660F69 => gen_unpack(ctx, modrm_byte, 2, true),
        0x660F6A | 0x0F15 => gen_unpack(ctx, modrm_byte, 4, true),
        0x660F6D | 0x660F15 => gen_unpack(ctx, modrm_byte, 8, true),

        0x660FF4 => {
            // pmuludq: the even dwords
            let r = xmm(reg_field(ctx, modrm_byte));
            let (src, _) = gen_src(ctx, 128, modrm_byte, 0);
            let lanes = lanes_of(4, &[0, 2, 0, 2]);
            ctx.builder.const_i32(r as i32);
            for x in [&Src::Xmm(r), &src] {
                x.v128(ctx);
                x.v128(ctx);
                ctx.builder.i8x16_shuffle(&lanes);
            }
            ctx.builder.simd_binop(op::SIMD_I64X2_EXTMUL_LOW_I32X4_U);
            ctx.builder.store_v128(0);
            src.free(ctx);
        },
        0x660FE4 | 0x660FE5 => {
            // pmulhuw, pmulhw: the high words of the products
            let r = xmm(reg_field(ctx, modrm_byte));
            let (src, _) = gen_src(ctx, 128, modrm_byte, 0);
            let (low, high) = if opcode == 0x660FE5 {
                (
                    op::SIMD_I32X4_EXTMUL_LOW_I16X8_S,
                    op::SIMD_I32X4_EXTMUL_HIGH_I16X8_S,
                )
            }
            else {
                (
                    op::SIMD_I32X4_EXTMUL_LOW_I16X8_U,
                    op::SIMD_I32X4_EXTMUL_HIGH_I16X8_U,
                )
            };
            ctx.builder.const_i32(r as i32);
            for simd_op in [low, high] {
                Src::Xmm(r).v128(ctx);
                src.v128(ctx);
                ctx.builder.simd_binop(simd_op);
            }
            ctx.builder
                .i8x16_shuffle(&lanes_of(2, &[1, 3, 5, 7, 9, 11, 13, 15]));
            ctx.builder.store_v128(0);
            src.free(ctx);
        },

        0x0F57 | 0x660F57 | 0x660FEF
            if is_reg && reg_field(ctx, modrm_byte) == rm_field(ctx, modrm_byte) =>
        {
            let r = reg_field(ctx, modrm_byte);
            gen_zero(ctx, r)
        },
        0x0F54..=0x0F57 | 0x660F54..=0x660F57 => gen_float_logic(ctx, opcode, modrm_byte),

        _ if matches!(opcode & 0xFF, 0x51 | 0x58 | 0x59 | 0x5C..=0x5F) => {
            gen_arith(ctx, opcode, modrm_byte)
        },
        _ => {
            let (simd_op, swapped) = match opcode {
                0x660FDB => (op::SIMD_V128_AND, false),
                // ~dst & src: wasm complements the second operand
                0x660FDF => (op::SIMD_V128_ANDNOT, true),
                0x660FEB => (op::SIMD_V128_OR, false),
                0x660FEF => (op::SIMD_V128_XOR, false),
                0x660F63 => (0x65, false), // packsswb
                0x660F64 => (0x27, false), // pcmpgtb
                0x660F65 => (0x31, false), // pcmpgtw
                0x660F66 => (0x3B, false), // pcmpgtd
                0x660F67 => (0x66, false), // packuswb
                0x660F6B => (0x85, false), // packssdw
                0x660F74 => (0x23, false), // pcmpeqb
                0x660F75 => (0x2D, false), // pcmpeqw
                0x660F76 => (0x37, false), // pcmpeqd
                0x660FD4 => (0xCE, false), // paddq
                0x660FD5 => (0x95, false), // pmullw
                0x660FD8 => (0x73, false), // psubusb
                0x660FD9 => (0x93, false), // psubusw
                0x660FDA => (0x77, false), // pminub
                0x660FDC => (0x70, false), // paddusb
                0x660FDD => (0x90, false), // paddusw
                0x660FDE => (0x79, false), // pmaxub
                0x660FE0 => (0x7B, false), // pavgb
                0x660FE3 => (0x9B, false), // pavgw
                0x660FE8 => (0x72, false), // psubsb
                0x660FE9 => (0x92, false), // psubsw
                0x660FEA => (0x96, false), // pminsw
                0x660FEC => (0x6F, false), // paddsb
                0x660FED => (0x8F, false), // paddsw
                0x660FEE => (0x98, false), // pmaxsw
                0x660FF5 => (0xBA, false), // pmaddwd
                0x660FF8 => (op::SIMD_I8X16_SUB, false),
                0x660FF9 => (op::SIMD_I16X8_SUB, false),
                0x660FFA => (op::SIMD_I32X4_SUB, false),
                0x660FFB => (0xD1, false), // psubq
                0x660FFC => (op::SIMD_I8X16_ADD, false),
                0x660FFD => (op::SIMD_I16X8_ADD, false),
                0x660FFE => (op::SIMD_I32X4_ADD, false),
                _ => {
                    dbg_assert!(false, "gen_sse: opcode {:x}", opcode);
                    return;
                },
            };
            gen_packed(ctx, modrm_byte, simd_op, swapped);
        },
    }
}
