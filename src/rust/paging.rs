pub type OrPageFault<T> = Result<T, ()>;

macro_rules! return_on_pagefault {
    ($expr:expr) => {
        match $expr {
            Ok(v) => v,
            Err(()) => return,
        }
    };
    ($expr:expr, $ret:expr) => {
        match $expr {
            Ok(v) => v,
            Err(()) => return $ret,
        }
    };
}

macro_rules! break_on_pagefault {
    ($expr:expr) => {
        match $expr {
            Ok(v) => v,
            Err(()) => break,
        }
    };
}

// An OrPageFault with a value is returned through memory, which is slow and requires a stack frame in
// every caller. Functions used by most instructions return the plain value instead and set this flag
// on a fault: they're split into a wrapper that is inlined (from_register) and the function itself
// (to_register).
#[allow(non_upper_case_globals)]
static mut fault_in_callee: bool = false;

#[inline(always)]
pub unsafe fn to_register<T: Default>(result: OrPageFault<T>) -> T {
    match result {
        Ok(value) => value,
        Err(()) => {
            fault_in_callee = true;
            T::default()
        },
    }
}

/// value: just returned by a function that uses to_register
#[inline(always)]
pub unsafe fn from_register<T>(value: T) -> OrPageFault<T> {
    if fault_in_callee {
        fault_in_callee = false;
        Err(())
    }
    else {
        Ok(value)
    }
}
