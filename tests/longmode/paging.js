#!/usr/bin/env node
// Page permissions, invalidation of large pages and compiled code on pages that are mapped more than
// once, in 64-bit mode (see paging.asm). The results are compared with a model of the test program.
// In debug builds, the tlb and the caches of entry points are checked after every time slice.
//
// Other knobs as in run.js: DISABLE_JIT, JIT_THRESHOLD, JIT64_CHAINING=0, JIT64_MAX_PAGES,
// JIT64_MERGE_SAMPLES, JIT64_MERGE_BYTES_PER_SAMPLE, JIT64_MAX_MERGED_PAGES, JIT64_GROUP_SPAN, JIT64_CARRY_FLAGS,
// V86_WASM_PATH, TEST_RELEASE_BUILD.

import url from "node:url";
import path from "node:path";
import { execFileSync } from "node:child_process";

const __dirname = url.fileURLToPath(new URL(".", import.meta.url));
const root_path = path.join(__dirname, "..", "..");

process.on("unhandledRejection", exn => { throw exn; });

const asm_file = path.join(__dirname, "paging.asm");
const bin_file = path.join(__dirname, "paging.bin");

try {
    execFileSync("nasm", ["-w+error", "-f", "bin", "-o", bin_file, asm_file]);
} catch(e) {
    if(e.code !== "ENOENT") throw e;
    console.log("nasm not available, test skipped");
    process.exit(0);
}

const TEST_RELEASE_BUILD = +process.env.TEST_RELEASE_BUILD;
const { V86 } = await import(TEST_RELEASE_BUILD ? root_path + "/build/libv86.mjs" : root_path + "/src/main.js");

const ROUNDS = 3000;

const mul_add = (hash, value) => BigInt.asUintN(64, hash * 31n + BigInt(value));

// A user write to a page that is read-only for the user faults, a read returns the kernel's value
const expected_wp = BigInt(ROUNDS * 0x107 + ROUNDS * (ROUNDS + 1) / 2);
const expected_smep = BigInt(ROUNDS * 0x111);
const expected_user = BigInt(20 * (1 + 0x105 + 0x105));
const expected_large = BigInt(ROUNDS * (0x1111 + 3 * 0x2222));

function expected_alias(offsets)
{
    const [jmp, jcc_not_taken, jcc, same, flags_not_taken, flags] = offsets;
    let hash = 0n;
    for(let i = 40000; i; i--)
    {
        const edi = i & 7;
        hash = mul_add(hash, jmp + 0x1000);
        hash = mul_add(hash, edi < 4 ? jcc + 0x1000 : jcc_not_taken + 1);
        hash = mul_add(hash, edi & 1 ? same + 0x1000 : same);
        hash = mul_add(hash, edi <= 5 ? flags + 0x1000 + ((edi < 5) << 16) + ((edi === 5) << 24) : flags_not_taken);
    }
    return hash;
}

// 63 calls that alternate between 0 and 1
const expected_remap = 0x2AAAAAAAAAAAAAAAn;

const emulator = new V86({
    bios: { url: bin_file },
    autostart: true,
    memory_size: 32 * 1024 * 1024,
    log_level: 0,
    disable_jit: +process.env.DISABLE_JIT,
    wasm_path: process.env.V86_WASM_PATH,
});

emulator.bus.register("emulator-started", () => {
    const set_jit_config = emulator.v86.cpu.wm.exports["set_jit_config"];
    set_jit_config(12, 1);
    for(const [name, index] of [
        ["JIT_THRESHOLD", 5], ["JIT64_CHAINING", 7], ["JIT64_MAX_PAGES", 11], ["JIT_MAX_MODULES", 13],
        ["JIT64_MERGE_SAMPLES", 16], ["JIT64_MERGE_BYTES_PER_SAMPLE", 19], ["JIT64_MAX_MERGED_PAGES", 17],
        ["JIT64_GROUP_SPAN", 14],
        ["JIT64_CARRY_FLAGS", 15],
    ])
    {
        if(process.env[name]) set_jit_config(index, +process.env[name]);
    }
});

const timeout = setTimeout(() => {
    console.log("[-] Timeout");
    emulator.destroy();
    process.exit(1);
}, 120 * 1000);

emulator.add_listener("serial0-output-byte", function(byte)
{
    if(byte !== 0x4B) // 'K'
    {
        return;
    }
    clearTimeout(timeout);

    // the offsets of the targets of the jumps are stored after the results
    const offsets = emulator.read_memory(0x90100, 6 * 4);
    const alias = expected_alias([...new Uint32Array(offsets.buffer, offsets.byteOffset, 6)]);
    const RESULTS = [
        ["write to a read-only page with cr0.wp=0", expected_wp],
        ["write to a page in a read-only directory", expected_wp],
        ["write to a page in a read-only directory, upper half", expected_wp],
        ["smep after a write with cr0.wp=0", expected_smep],
        ["user code on a kernel page", expected_user],
        ["invlpg of a large page", expected_large],
        ["invlpg of a large page, upper half", expected_large],
        ["jumps to the same physical page", alias],
        ["jumps to the same physical page, upper half", alias],
        ["flags after a jump to a remapped page", expected_remap],
    ];
    const data = emulator.read_memory(0x90000, RESULTS.length * 8);
    const results = new BigUint64Array(data.buffer, data.byteOffset, RESULTS.length);

    let failed = false;
    for(const [i, [name, expected]] of RESULTS.entries())
    {
        if(results[i] !== expected)
        {
            console.log(`[-] ${name}: expected 0x${expected.toString(16)}, got 0x${results[i].toString(16)}`);
            failed = true;
        }
    }
    emulator.destroy();
    if(failed)
    {
        process.exit(1);
    }
    console.log("[+] paging test passed");
});
