cat >tests/run/integer_widths.qu <<'EOF'
// exit: 220
// As in Zig, an integer can have any number of bits up to 65535, and its bits can be worked on:
// `&`, `|`, `^` and `~`, and `<<` and `>>`, which bind tighter than comparisons. `>>` keeps the sign
// of a signed integer. A literal can be written in hex, octal or binary.
Flags = struct {
    mode: u3,
    level: i5,
};

fn pack(f: Flags) -> u8 {
    m: u8 = @intCast(f.mode);
    l: u8 = @intCast(f.level & 15);
    return m << 5 | l;
}

fn main() -> i64 {
    a: u3 = 5;
    b: u3 = 6;
    c: u3 = a ^ b;
    d: u3 = ~a;
    e: u12 = 0xF_FF;
    octal: u9 = 0o777;
    big: u200 = 1;
    big = big << 199;
    back: u200 = big >> 199;
    neg: i9 = -256;
    shifted: i9 = neg >> 4;
    x: u8 = 0b1010_1010;
    x &= 0x0F;
    x |= 0x30;
    x <<= 1;
    x ^= 1;
    y: i64 = 7;
    y %= 4;
    total: i64 = @intCast(c);
    total += @intCast(d);
    total += @intCast(back);
    total += @intCast(shifted);
    total += @intCast(x);
    total += y;
    total += @intCast(e - 0xFFF);
    total += @intCast(octal - 511);
    total += @intCast(pack(.{ .mode = 3, .level = -2 }));
    return total;
}
EOF
cat >tests/run/wide_integers.qu <<'EOF'
// exit: 210
// Integers wider than 128 bits multiply, divide and shift as any other
fn main() -> i64 {
    a: u256 = 1;
    a = a << 200;
    b: u256 = 3;
    c: u256 = a * b;
    d: u256 = c / a;
    e: i300 = -7;
    f: i300 = e * e * e;
    g: i300 = f / 7;
    h: i300 = f % 10;
    r: i64 = @intCast(d);
    r += @intCast(g);
    r += @intCast(h);
    small: u2 = 3;
    small += 0;
    r += @intCast(small);
    return r;
}
EOF
cat >tests/run/int_cast_wide_truncated.qu <<'EOF'
// panic: integer cast truncated bits
// Narrowing is checked however wide the integer is
fn narrowed(x: u200) -> i64 {
    return @intCast(x);
}

fn main() -> i64 {
    x: u200 = 1;
    x = x << 100;
    return narrowed(x);
}
EOF
cat >tests/run/int_cast_signed_to_narrower.qu <<'EOF'
// panic: integer cast truncated bits
// `-9` is below what an `i4` holds
fn narrowed(x: i16) -> i4 {
    return @intCast(x);
}

fn main() -> i64 {
    fine: i4 = narrowed(-8);
    also: i4 = narrowed(7);
    bad: i4 = narrowed(-9);
    return 0;
}
EOF
cat >tests/run/shift_too_far.qu <<'EOF'
// panic: shift amount is greater than the type size
// A shift by an amount only known when the program runs is checked then
fn shifted(x: u8, by: u8) -> u8 {
    return x << by;
}

fn main() -> i64 {
    fine: u8 = shifted(1, 7);
    bad: u8 = shifted(1, 8);
    return 0;
}
EOF
cat >tests/run/shift_by_negative.qu <<'EOF'
// panic: shift amount is greater than the type size
fn shifted(x: i64, by: i8) -> i64 {
    return x >> by;
}

fn main() -> i64 {
    return shifted(64, -1);
}
EOF
cat >tests/errors/shift_too_far.qu <<'EOF'
// error: `<<` shifts by 8, but `u8` has 8 bits
fn main() -> u8 {
    x: u8 = 1;
    return x << 8;
}
EOF
cat >tests/errors/bitwise_mixed_types.qu <<'EOF'
// error: `&` needs two integers of the same type, but got `u8` and `u16`
fn main() -> i64 {
    x: u8 = 1;
    y: u16 = 2;
    z: u8 = x & y;
    return 0;
}
EOF
cat >tests/errors/bits_of_a_bool.qu <<'EOF'
// error: `~` flips the bits of an integer, but this is `bool`
fn main() -> i64 {
    b: bool = true;
    c: bool = ~b;
    return 0;
}
EOF
cat >tests/errors/integer_without_bits.qu <<'EOF'
// error: `u0` is neither a type nor a known effect
// An integer has at least one bit
fn main() -> i64 {
    x: u0 = 0;
    return 0;
}
EOF
cat >tests/errors/integer_literal_too_big_for_its_bits.qu <<'EOF'
// error: `8` doesn't fit in `u3`, which holds 0 to 7
fn main() -> i64 {
    x: u3 = 8;
    return 0;
}
EOF
cat >tests/errors/wide_literal_bounds.qu <<'EOF'
// error: `-1` doesn't fit in `u200`, which holds 0 to 2^200 - 1
fn main() -> i64 {
    x: u200 = -1;
    return 0;
}
EOF
