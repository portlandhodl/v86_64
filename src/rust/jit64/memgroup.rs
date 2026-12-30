//! Groups of memory accesses that share one look up of their page (see jit64::gen_lookup).
//!
//! Accesses in a block often use the same base register with different displacements (struct
//! fields, the stack). If the first access of such a group checks that the whole range accessed by
//! the group is within one page of cpu::jit_tlb, the others don't have to look up anything.
//!
//! The first access has to know the range, so a block is generated twice: the first time records
//! the accesses, with their addresses as an unknown value (SymbolicAddress::base) plus a constant.
//! The code generated then is kept if there are no groups.
//!
//! A group ends at every call into the interpreter's handlers: these can change translations
//! (invlpg, mov cr3, ...), permissions (cpl, cr0.wp) and registers. The slow paths of other memory
//! accesses don't end a group. They may write to page tables or evict tlb entries, but processors
//! may keep using a translation until it's invalidated.

use crate::jit64::Val;

/// Groups cover at most this many bytes: larger ranges more often cross a page, which makes all
/// accesses of the group use the slow path. 0 disables groups.
pub static mut MAX_GROUP_SPAN: u32 = 128;

/// The value of an address or register: that of `base` (an opaque number) plus `offset`
#[derive(Copy, Clone, PartialEq)]
pub struct SymbolicAddress {
    pub base: u32,
    pub offset: i64,
}
impl SymbolicAddress {
    pub fn add(self, x: i64) -> SymbolicAddress {
        SymbolicAddress {
            base: self.base,
            offset: self.offset.wrapping_add(x),
        }
    }
}

struct Access {
    address: Option<SymbolicAddress>,
    bytes: u32,
    write: bool,
    /// Number of the interval between two calls into the interpreter
    interval: u32,
}

#[derive(Copy, Clone, PartialEq, Debug)]
pub enum Role {
    /// Does its own look up
    Single,
    /// Checks the bytes from first to last, relative to its address, for the group
    Head {
        group: usize,
        first: i64,
        last: i64,
    },
    Member {
        group: usize,
    },
}

pub struct Group {
    /// Whether any access of the group writes
    pub write: bool,
    members_left: u32,
    /// The tlb entry's page, or 1 if every access has to use the slow path
    pub entry: Option<Val>,
}

#[derive(PartialEq)]
enum Mode {
    Off,
    Record,
    Generate,
}

/// The base of rip-relative addresses (whose offsets are relative to the start of the page)
const BASE_RIP: u32 = 0;
/// The base of absolute addresses
const BASE_ZERO: u32 = 1;
const FIRST_BASE: u32 = 2;

pub struct MemGroups {
    mode: Mode,
    registers: [SymbolicAddress; 16],
    next_base: u32,
    /// Bases that are computed from others: (base, index, shift, segment) -> base
    combined: Vec<((u32, u32, u8, u16), u32)>,
    /// The symbolic value of the address in a local, valid for the next look up
    address: Option<(u8, SymbolicAddress)>,
    interval: u32,
    /// Nesting depth of the block: accesses that are deeper are conditional
    depth: usize,
    accesses: Vec<Access>,
    roles: Vec<Role>,
    groups: Vec<Group>,
    next_access: usize,
}

impl MemGroups {
    pub fn new() -> MemGroups {
        MemGroups {
            mode: Mode::Off,
            registers: [SymbolicAddress { base: 0, offset: 0 }; 16],
            next_base: FIRST_BASE,
            combined: Vec::new(),
            address: None,
            interval: 0,
            depth: 0,
            accesses: Vec::new(),
            roles: Vec::new(),
            groups: Vec::new(),
            next_access: 0,
        }
    }

    fn start(&mut self, mode: Mode) {
        self.mode = mode;
        self.next_base = FIRST_BASE;
        self.combined.clear();
        self.interval = 0;
        self.next_access = 0;
        self.address = None;
        self.clobber_all();
    }

    pub fn start_recording(&mut self, depth: usize) {
        self.accesses.clear();
        self.depth = depth;
        self.start(Mode::Record);
    }

    /// Returns whether there are any groups, in which case the block has to be generated again
    pub fn plan(&mut self) -> bool {
        dbg_assert!(self.mode == Mode::Record);
        self.mode = Mode::Off;
        self.roles.clear();
        self.roles.resize(self.accesses.len(), Role::Single);
        self.groups.clear();

        let max_span = unsafe { MAX_GROUP_SPAN } as i64;
        for i in 0..self.accesses.len() {
            let head = &self.accesses[i];
            let address = match head.address {
                Some(a) if self.roles[i] == Role::Single => a,
                _ => continue,
            };
            let mut start = address.offset;
            let mut end = start.wrapping_add(head.bytes as i64);
            let mut write = head.write;
            let mut members = 0;
            for j in i + 1..self.accesses.len() {
                let other = &self.accesses[j];
                if other.interval != head.interval {
                    break;
                }
                let offset = match other.address {
                    Some(a) if a.base == address.base && self.roles[j] == Role::Single => a.offset,
                    _ => continue,
                };
                let new_start = i64::min(start, offset);
                let new_end = i64::max(end, offset.wrapping_add(other.bytes as i64));
                if !(0..=max_span).contains(&new_end.wrapping_sub(new_start)) {
                    continue;
                }
                start = new_start;
                end = new_end;
                write |= other.write;
                members += 1;
                self.roles[j] = Role::Member {
                    group: self.groups.len(),
                };
            }
            if members != 0 {
                self.roles[i] = Role::Head {
                    group: self.groups.len(),
                    first: start - address.offset,
                    last: end - 1 - address.offset,
                };
                self.groups.push(Group {
                    write,
                    members_left: members,
                    entry: None,
                });
            }
        }
        !self.groups.is_empty()
    }

    pub fn start_generating(&mut self) { self.start(Mode::Generate) }

    pub fn finish(&mut self) {
        dbg_assert!(self.mode != Mode::Generate || self.next_access == self.roles.len());
        dbg_assert!(self.groups.iter().all(|g| g.entry.is_none()));
        self.mode = Mode::Off;
    }

    /// The role of the next access, whose address is in the given local
    pub fn next_access(&mut self, local: u8, bytes: u32, write: bool, depth: usize) -> Role {
        let address = match self.address.take() {
            Some((l, address)) if l == local && depth == self.depth => Some(address),
            _ => None,
        };
        match self.mode {
            Mode::Off => Role::Single,
            Mode::Record => {
                self.accesses.push(Access {
                    address,
                    bytes,
                    write,
                    interval: self.interval,
                });
                Role::Single
            },
            Mode::Generate => {
                let i = self.next_access;
                self.next_access += 1;
                dbg_assert!(
                    self.accesses[i].address == address
                        && self.accesses[i].bytes == bytes
                        && self.accesses[i].write == write
                );
                self.roles[i]
            },
        }
    }

    pub fn group(&mut self, group: usize) -> &mut Group { &mut self.groups[group] }

    /// The tlb entry's page for a member of the group. Returns it by value for the last one,
    /// which has to free it
    pub fn use_entry(&mut self, group: usize) -> (Val, bool) {
        let g = &mut self.groups[group];
        g.members_left -= 1;
        let is_last = g.members_left == 0;
        let entry = match g.entry.as_ref().unwrap() {
            Val::I32(l) => Val::I32(l.unsafe_clone()),
            Val::I64(l) => Val::I64(l.unsafe_clone()),
        };
        if is_last {
            g.entry = None;
        }
        (entry, is_last)
    }

    fn new_base(&mut self) -> u32 {
        self.next_base += 1;
        self.next_base - 1
    }

    /// The register gets an unknown value
    pub fn clobber(&mut self, r: u32) {
        if self.mode != Mode::Off {
            self.registers[r as usize] = SymbolicAddress {
                base: self.new_base(),
                offset: 0,
            };
        }
    }
    fn clobber_all(&mut self) {
        for r in 0..16 {
            self.clobber(r);
        }
    }
    /// A handler of the interpreter is called
    pub fn end_groups(&mut self) {
        self.interval += 1;
        self.address = None;
        self.clobber_all();
    }

    pub fn register(&self, r: u32) -> SymbolicAddress { self.registers[r as usize] }
    pub fn set_register(&mut self, r: u32, value: SymbolicAddress) {
        self.registers[r as usize] = value
    }

    /// The next look up uses the address in the given local
    pub fn set_address(&mut self, local: u8, address: SymbolicAddress) {
        self.address = Some((local, address))
    }
    pub fn clear_address(&mut self) { self.address = None }

    pub fn rip_relative(&self, offset_in_page: i64) -> SymbolicAddress {
        SymbolicAddress {
            base: BASE_RIP,
            offset: offset_in_page,
        }
    }

    /// base + (index << shift) + displacement + segment base
    pub fn combine(
        &mut self,
        base: Option<SymbolicAddress>,
        index: Option<SymbolicAddress>,
        shift: u8,
        displacement: i64,
        segment: u16,
    ) -> SymbolicAddress {
        let zero = SymbolicAddress {
            base: BASE_ZERO,
            offset: 0,
        };
        let base = base.unwrap_or(zero);
        let index = index.unwrap_or(zero);
        let offset = base
            .offset
            .wrapping_add(index.offset.wrapping_shl(shift as u32))
            .wrapping_add(displacement);
        if index.base == BASE_ZERO && segment == 0 {
            return SymbolicAddress {
                base: base.base,
                offset,
            };
        }
        let key = (base.base, index.base, shift, segment);
        let base = match self.combined.iter().find(|(k, _)| *k == key) {
            Some(&(_, b)) => b,
            None => {
                let b = self.new_base();
                self.combined.push((key, b));
                b
            },
        };
        SymbolicAddress { base, offset }
    }
}
