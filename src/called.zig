// Where a call that can wait was made, for a panic in it to say: once it has waited, it's resumed from
// the runtime, so what called it isn't on the stack
pub const Called = extern struct {
    site: ?*const Site = null, // none when the compiler made the call
    by: ?*const Called = null,
};

// As codegen writes it
pub const Site = extern struct {
    function: Text,
    file: Text,
    dir: Text,
    line: u32,
    column: u32,
    started: bool, // on its own, with `io.async`, so what started it may have ended
};

pub const Text = extern struct {
    ptr: [*]const u8,
    len: usize,

    pub fn slice(t: Text) []const u8 {
        return t.ptr[0..t.len];
    }
};
