#!/usr/bin/env node

// Restores states into a new emulator (as initial_state does after reloading a page), as opposed
// to state.js, which restores into the emulator that saved the state: registers that are missing
// from the state image go unnoticed there.

import url from "node:url";
import assert from "node:assert/strict";

const __dirname = url.fileURLToPath(new URL(".", import.meta.url));

process.on("unhandledRejection", exn => { throw exn; });

const TEST_RELEASE_BUILD = +process.env.TEST_RELEASE_BUILD;
const { V86 } = await import(TEST_RELEASE_BUILD ? "../../build/libv86.mjs" : "../../src/main.js");

const config = {
    bios: { url: __dirname + "/../../bios/seabios.bin" },
    vga_bios: { url: __dirname + "/../../bios/vgabios.bin" },
    memory_size: 64 * 1024 * 1024,
    disable_jit: +process.env.DISABLE_JIT,
    log_level: 0,
};
if(process.env.V86_WASM_PATH) config.wasm_path = process.env.V86_WASM_PATH;

function create(extra)
{
    return new Promise(resolve => {
        const emulator = new V86({ ...config, ...extra });
        emulator.add_listener("emulator-loaded", () => resolve(emulator));
    });
}

// offset and size of the registers in the cpu state, see global_pointers.rs
const REGISTERS = {
    last_result: [112, 4],
    last_op1_64: [280, 8],
    last_result_64: [288, 8],
    efer: [296, 8],
    star: [304, 8],
    lstar: [312, 8],
    cstar: [320, 8],
    sfmask: [328, 8],
    fs_base: [336, 8],
    gs_base: [344, 8],
    kernel_gs_base: [352, 8],
    cr2_64: [384, 8],
    idtr_offset64: [392, 8],
    gdtr_offset64: [400, 8],
    sysenter_esp64: [408, 8],
    sysenter_eip64: [416, 8],
    misc_enable: [424, 8],
    nmi_pending: [432, 1],
    nmi_blocked: [433, 1],
    cr3_high: [440, 4],
    tss_base64: [456, 8],
    apic_enabled: [548, 1],
    mxcsr: [824, 4],
    fpu_status_word: [1040, 2],
};

function register_bytes(emulator, name)
{
    const [offset, size] = REGISTERS[name];
    return new Uint8Array(emulator.v86.cpu.wasm_memory.buffer, offset, size);
}

async function test_registers()
{
    const emulator = await create({ autostart: false });
    let value = 1;
    for(const name of Object.keys(REGISTERS))
    {
        const is_bool = name.startsWith("nmi_");
        register_bytes(emulator, name).forEach((_, i, bytes) => {
            // the apic is enabled in a new emulator, so test that it's disabled
            bytes[i] = name === "apic_enabled" ? 0 : is_bool ? 1 : value++ % 251 + 1;
        });
    }
    const expected = Object.keys(REGISTERS).map(name => [name, Array.from(register_bytes(emulator, name))]);
    // a page in the middle of unused memory
    emulator.write_memory(new Uint8Array(0x1000).fill(0xAB), 0x2345000);

    const state = await emulator.save_state();
    const state_copy = state.slice(0);

    const fresh = await create({ autostart: false, initial_state: { buffer: state } });
    for(const [name, bytes] of expected)
    {
        assert.deepEqual(Array.from(register_bytes(fresh, name)), bytes, name);
    }
    assert.ok(fresh.read_memory(0x2345000, 0x1000).every(x => x === 0xAB), "memory");
    assert.ok(fresh.read_memory(0x2344000, 0x1000).every(x => x === 0), "page before");
    assert.ok(fresh.read_memory(0x2346000, 0x1000).every(x => x === 0), "page after");

    // restoring over memory that was used: stale pages are cleared, the image isn't modified
    fresh.write_memory(new Uint8Array(0x3000).fill(0xCD), 0x2344000);
    fresh.write_memory(new Uint8Array(0x1000).fill(0xCD), 0x3000000);
    await fresh.restore_state(state);
    assert.ok(fresh.read_memory(0x2344000, 0x1000).every(x => x === 0), "stale page before");
    assert.ok(fresh.read_memory(0x2345000, 0x1000).every(x => x === 0xAB), "overwritten page");
    assert.ok(fresh.read_memory(0x2346000, 0x1000).every(x => x === 0), "stale page after");
    assert.ok(fresh.read_memory(0x3000000, 0x1000).every(x => x === 0), "stale page");
    assert.deepEqual(new Uint8Array(state), new Uint8Array(state_copy), "state image modified");

    // an image from before these registers were saved
    const old_state = emulator.v86.cpu.get_state();
    delete old_state[99];
    old_state[7] = 0x12345678; // gdtr_offset
    const get_state = emulator.v86.cpu.get_state;
    emulator.v86.cpu.get_state = () => old_state;
    const old_image = await emulator.save_state();
    emulator.v86.cpu.get_state = get_state;
    await fresh.restore_state(old_image);
    assert.deepEqual(Array.from(register_bytes(fresh, "gdtr_offset64")), [0x78, 0x56, 0x34, 0x12, 0, 0, 0, 0]);
    assert.ok(register_bytes(fresh, "gs_base").every(x => x === 0));

    await emulator.destroy();
    await fresh.destroy();
    console.log("Done: registers and memory");
}

// The guest's clocks continue where they were, by the same amount
async function test_timers()
{
    const read_clocks = emulator => {
        const cpu = emulator.v86.cpu;
        const now = performance.now();
        cpu.store_current_tsc();
        return {
            tsc: (cpu.current_tsc[0] + cpu.current_tsc[1] * 0x100000000) / 1e6, // TSC_RATE, in ms
            acpi: cpu.devices.acpi.get_timer(now) / 3579.545,
            pit: now - cpu.devices.pit.counter_start_time[0],
            apic: now - new Float64Array(cpu.wasm_memory.buffer, cpu.get_apic_addr() + 24, 1)[0],
            rtc: now - cpu.devices.rtc.last_update,
        };
    };

    const emulator = await create({ acpi: true, autostart: false });
    const before = read_clocks(emulator);
    const state = await emulator.save_state();
    await new Promise(resolve => setTimeout(resolve, 1500));
    const fresh = await create({ acpi: true, autostart: false, initial_state: { buffer: state } });
    const after = read_clocks(fresh);

    for(const name of Object.keys(before))
    {
        const difference = after[name] - before[name];
        assert.ok(difference > -5 && difference < 700, `${name} moved by ${difference} ms`);
    }

    await emulator.destroy();
    await fresh.destroy();
    console.log("Done: timers");
}

// A disk read that is in progress isn't lost
async function test_pending_read()
{
    const emulator = await create({
        cdrom: { url: __dirname + "/../../images/linux4.iso", async: true },
        autostart: false,
    });
    const cdrom = emulator.v86.cpu.devices.cdrom;
    let is_done = false;
    cdrom.read_buffer(0, 2048, () => { is_done = true; });
    assert.ok(!is_done);
    await emulator.save_state();
    assert.ok(is_done, "saved while a read was in progress");

    // ... and a read from before restoring doesn't complete afterwards
    const state = await emulator.save_state();
    is_done = false;
    cdrom.read_buffer(4096, 2048, () => { is_done = true; });
    await emulator.restore_state(state);
    await new Promise(resolve => setTimeout(resolve, 300));
    assert.ok(!is_done, "stale read completed");

    await emulator.destroy();
    console.log("Done: pending read");
}

async function test_guest()
{
    const guest = {
        cdrom: { url: __dirname + "/../../images/linux4.iso", async: true },
        autostart: true,
    };
    const emulator = await create(guest);
    await emulator.wait_until_vga_screen_contains("~% ");
    const state = await emulator.save_state();
    await emulator.destroy();

    const fresh = await create({ ...guest, initial_state: { buffer: state } });
    fresh.keyboard_send_text("sleep 1; echo -n test; echo passed\n");
    const timeout = setTimeout(() => {
        console.error(fresh.screen_adapter.get_text_screen());
        throw new Error("Timeout: restored guest doesn't respond");
    }, 30000);
    await fresh.wait_until_vga_screen_contains("testpassed");
    clearTimeout(timeout);
    await fresh.destroy();
    console.log("Done: guest");
}

await test_registers();
await test_timers();
await test_pending_read();
await test_guest();
