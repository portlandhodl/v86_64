#!/usr/bin/env node
// Jumps between compiled 64-bit modules while the pages are remapped and modified, and instructions
// that cross pages (see jumpcache.asm). The results are compared with a model of the test program.
// In debug builds, the tlb and the caches of entry points are checked after every time slice.
//
// JIT_MAX_MODULES=<n>: delete all modules when there are n, so that their indices are reused
// Other knobs as in run.js: DISABLE_JIT, JIT_THRESHOLD, JIT64_CHAINING=0, JIT64_MAX_PAGES,
// JIT64_MERGE_SAMPLES, JIT64_MERGE_BYTES_PER_SAMPLE, JIT64_MAX_MERGED_PAGES, JIT64_GROUP_SPAN, JIT64_CARRY_FLAGS,
// V86_WASM_PATH, TEST_RELEASE_BUILD.

import url from "node:url";
import path from "node:path";
import { execFileSync } from "node:child_process";

const __dirname = url.fileURLToPath(new URL(".", import.meta.url));
const root_path = path.join(__dirname, "..", "..");

process.on("unhandledRejection", exn => { throw exn; });

const asm_file = path.join(__dirname, "jumpcache.asm");
const bin_file = path.join(__dirname, "jumpcache.bin");

try {
    execFileSync("nasm", ["-w+error", "-f", "bin", "-o", bin_file, asm_file]);
} catch(e) {
    if(e.code !== "ENOENT") throw e;
    console.log("nasm not available, test skipped");
    process.exit(0);
}

const TEST_RELEASE_BUILD = +process.env.TEST_RELEASE_BUILD;
const { V86 } = await import(TEST_RELEASE_BUILD ? root_path + "/build/libv86.mjs" : root_path + "/src/main.js");

const PAGES = 64;
const ROUNDS = 1500;
const REPEAT = 4;

function expected_chain()
{
    const constants = Array.from({ length: PAGES * 2 }, (_, i) => BigInt(i * 7 + 1));
    const frames = Array.from({ length: PAGES }, (_, i) => i);
    let hash = 0n;
    for(let round = 0; round < ROUNDS; round++)
    {
        for(let i = 0; i < REPEAT * 3; i++)
        {
            for(const frame of frames)
            {
                hash = BigInt.asUintN(64, hash * 31n + constants[frame]);
            }
        }
        const page = round * 13 % PAGES;
        const next = (page + 1) % PAGES;
        switch(round % 4)
        {
            case 0: frames[page] ^= PAGES; break;
            case 1: constants[frames[page]] = BigInt(round * 0x10001); break;
            case 3: [frames[page], frames[next]] = [frames[next], frames[page]]; break;
        }
    }
    return hash;
}

function expected_alias()
{
    let hash = 0n;
    for(let i = 0; i < 20 * 2; i++)
    {
        const constant = i % 2 ? 0x3333333n : 0x1111111n;
        for(let ecx = 20000; ecx; ecx--)
        {
            hash = BigInt.asUintN(64, hash * 31n + (ecx & 1 ? 1n : 3n) + constant);
        }
    }
    return hash;
}

function expected_split(runs)
{
    const DATA = 0x0123456789ABCDEFn;
    let rax = 0n;
    for(let i = 0; i < runs; i++)
    {
        rax = BigInt.asUintN(64, (rax + 0x1122334455667788n + DATA) * 0x1234567n + 0xBEEFn) ^ 0x5An;
        rax = BigInt.asUintN(64, DATA + rax * 2n + 0x11n);
    }
    return rax;
}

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

    const data = emulator.read_memory(0x90000, 5 * 8);
    const [chain, split, faults, length, alias] = new BigUint64Array(data.buffer, data.byteOffset, 5);
    const split_length = Number(length);
    // every split position is tested at 3 addresses, 3 times each, with a page fault the first time
    const expected_faults = 3n * BigInt(split_length - 1);

    let failed = false;
    for(const [name, actual, expected] of [
        ["jumps between pages", chain, expected_chain()],
        ["instructions across pages", split, expected_split(9 * (split_length - 1))],
        ["page faults", faults, expected_faults],
        ["page mapped twice", alias, expected_alias()],
    ])
    {
        if(actual !== expected)
        {
            console.log(`[-] ${name}: expected 0x${expected.toString(16)}, got 0x${actual.toString(16)}`);
            failed = true;
        }
    }
    const merged_modules = emulator.v86.cpu.wm.exports["get_jit_config"](18);
    console.log(`merged modules: ${merged_modules}`);
    if(+process.env.JIT64_MERGE_SAMPLES && !merged_modules)
    {
        console.log("[-] no modules were merged");
        failed = true;
    }
    emulator.destroy();
    if(failed)
    {
        process.exit(1);
    }
    console.log("[+] jumpcache test passed");
});
