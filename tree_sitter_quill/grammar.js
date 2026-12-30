/**
 * @file Quill grammar for tree-sitter
 * @license GPL-3.0-or-later
 */

/// <reference types="tree-sitter-cli/dsl" />
// @ts-check

const PREC = {
  or: 1,
  and: 2,
  compare: 3,
  bitwise: 4,
  shift: 5,
  add: 6,
  multiply: 7,
  unary: 8,
  call: 9,
};

/** @param {RuleOrLiteral} rule */
const commaSep1 = (rule) => seq(rule, repeat(seq(',', rule)), optional(','));
/** @param {RuleOrLiteral} rule */
const commaSep = (rule) => optional(commaSep1(rule));

// `+%=` and its like wrap where `+=` would overflow
const ASSIGN = ['=', '+=', '-=', '*=', '/=', '%=', '&=', '|=', '^=', '<<=', '>>=', '+%=', '-%=', '*%='];

module.exports = grammar({
  name: 'quill',

  extras: ($) => [/\s/, $.comment],

  word: ($) => $.identifier,

  rules: {
    // A `.qu` file declares things, and a `build.qu.ill` is one value
    source_file: ($) => choice(repeat($._item), $.struct_literal),

    _item: ($) => choice(
      $.function_declaration,
      $.extern_function,
      $.struct_declaration,
      $.enum_declaration,
      $.union_declaration,
      $.states_declaration,
      $.bundle_declaration,
      $.trait_declaration,
      $.import_declaration,
      $.alias_declaration
    ),

    // shapes = @import("shapes.qu");   as in Zig, a file is a namespace of what it declares `pub`. Nothing
    // at the top of a file can be changed, so unlike Zig nothing there says `const`.
    import_declaration: ($) => seq(
      optional(field('visibility', 'pub')),
      field('name', $.identifier),
      '=',
      field('value', $.builtin_call),
      ';',
    ),

    // Writer = std.io.Writer;   another name for a declaration, as Zig's `const Writer = std.io.Writer;`
    alias_declaration: ($) => seq(
      optional(field('visibility', 'pub')),
      field('name', $.identifier),
      '=',
      field('value', choice($.identifier, $.scoped_name)),
      ';',
    ),

    comment: (_) => token(seq('//', /.*/)),

    // Bar = struct { x: i64 = 0, fn init() -> Bar { ... } };
    // File = struct: own { fd: i64 };   effects on every File: it needs cleanup, so it's always `~File`
    struct_declaration: ($) => seq(
      optional(field('visibility', 'pub')),
      field('name', $.identifier),
      '=',
      'struct',
      optional(seq(':', field('effects', choice($.effect_list, $.effect)))),
      '{',
      repeat(choice($.field_declaration, $.function_declaration)),
      '}',
      ';',
    ),

    // Color = enum { red, green, blue };   Op = enum(u8) { add = 1, sub, mul = 10, fn ... };
    // As in Zig, the tag type is the smallest that fits unless it's given, and a value not given is
    // one past the last.
    enum_declaration: ($) => seq(
      optional(field('visibility', 'pub')),
      field('name', $.identifier),
      '=',
      'enum',
      optional(seq('(', field('tag', $.identifier), ')')),
      '{',
      commaSep($.variant),
      repeat($.function_declaration),
      '}',
      ';',
    ),

    variant: ($) => seq(field('name', $.identifier), optional(seq('=', field('value', choice($.integer, $.negative))))),

    // Shape = union(enum) { circle: f32, empty, fn ... };   Raw = union { whole: i64, bits: f64 };
    // A tagged union holds one variant at a time, and knows which; `empty` holds nothing.
    union_declaration: ($) => seq(
      optional(field('visibility', 'pub')),
      field('name', $.identifier),
      '=',
      'union',
      optional(seq('(', field('tagged', 'enum'), ')')),
      '{',
      commaSep($.union_field),
      repeat($.function_declaration),
      '}',
      ';',
    ),

    union_field: ($) => seq(field('name', $.identifier), optional(seq(':', field('effects', $._effects)))),

    // Conn = states { closed: [start, end], retrying: u8, open };
    // A value is in one state at a time. `start` is where a new one begins, a value can only go out of
    // scope in an `end` state, and `retrying: u8` carries a value known at compile time.
    states_declaration: ($) => seq(
      optional(field('visibility', 'pub')),
      field('name', $.identifier),
      '=',
      'states',
      '{',
      commaSep($.state),
      '}',
      ';',
    ),

    // storage = [db, log];   a name for effects, which stands for all of them wherever it's put
    // logged<n> = [audit<n>, io];   with values or types it's given, in place of its parameters
    bundle_declaration: ($) => seq(
      optional(field('visibility', 'pub')),
      field('name', $.identifier),
      optional(field('parameters', $.bundle_parameters)),
      '=',
      field('effects', $.effect_list),
      ';',
    ),

    bundle_parameters: ($) => seq('<', commaSep1($.identifier), '>'),

    // Ordered = trait { fn less(a: &Self, b: &Self) -> bool; };
    // What a type needs to be used as one: methods, each with its effects. `Self` is the type.
    trait_declaration: ($) => seq(
      optional(field('visibility', 'pub')),
      field('name', $.identifier),
      '=',
      'trait',
      '{',
      repeat($.trait_method),
      '}',
      ';',
    ),

    trait_method: ($) => seq(
      'fn',
      field('name', $.identifier),
      field('parameters', $.parameters),
      field('return', $.return_spec),
      ';',
    ),

    state: ($) => seq(
      field('name', $.identifier),
      optional(seq(':', field('effects', choice($.effect_list, $.effect)))),
    ),

    field_declaration: ($) => seq(
      optional(field('visibility', 'pub')),
      field('name', $.identifier),
      ':',
      field('effects', $._effects),
      optional(seq('=', field('default', $._expression))),
      ',',
    ),

    function_declaration: ($) => seq(
      optional(field('visibility', 'pub')),
      'fn',
      field('name', $.identifier),
      field('parameters', $.parameters),
      field('return', $.return_spec),
      field('body', $.block),
    ),

    // extern fn alloc() -> !own<Bar>;
    extern_function: ($) => seq(
      optional(field('visibility', 'pub')),
      'extern',
      'fn',
      field('name', $.identifier),
      field('parameters', $.parameters),
      field('return', $.return_spec),
      ';',
    ),

    parameters: ($) => seq('(', commaSep($.parameter), ')'),

    parameter: ($) => seq(
      field('name', choice($.identifier, $.self)),
      ':',
      field('effects', $._effects),
    ),

    // -> void    -> !void    -> $void    -> ?own<Item>    -> !void: io    -> [own<Foo>, fresh]: [fails, io]    -> &Item from<list>
    // The returned value's effects come first, then the call's, as a parameter's name comes before its effects
    return_spec: ($) => seq(
      '->',
      optional(field('fails', choice($.fails_marker, $.irrevocable_marker))),
      field('value', $._effects),
      optional(seq(':', field('call_effects', choice($.effect_list, $.effect)))),
    ),

    fails_marker: (_) => '!',
    irrevocable_marker: (_) => '$',
    nullable_marker: (_) => '?',

    // `?` marks a value that may be null, wherever the value's effects are written.
    // More than one effect needs brackets, which is checked after parsing, to say so better.
    _effects: ($) => seq(
      optional(field('nullable', $.nullable_marker)),
      choice($.effect_list, repeat1($.effect)),
    ),

    // [?own<Bar>, frees] is [own<Bar>, nullable, frees]
    effect_list: ($) => seq('[', commaSep1(seq(optional($.nullable_marker), $.effect)), ']'),

    effect: ($) => choice(
      seq(field('name', choice($.identifier, $.scoped_name)), optional($.effect_arguments)),
      // List(i64): the struct a function that makes types makes for `i64`
      seq(field('name', choice($.identifier, $.scoped_name)), field('types', $.type_arguments)),
      seq('&', optional($.mutable), field('target', $.effect)),
      seq('~', field('owned', $.effect)),
      seq('*', field('pointee', $.effect)),
      seq('[', optional(field('length', $.integer)), ']', field('element', $.effect)),
      seq('[*c]', optional(field('constant', $.constant)), field('c_pointee', $.effect)),
    ),

    constant: (_) => 'const',

    type_arguments: ($) => seq('(', commaSep1($.effect), ')'),

    // `mul<100>` gives an effect a value, which must be known at compile time
    effect_arguments: ($) => seq('<', commaSep(choice($.effect, $.integer, $.negative, $.boolean, $.transition, $.offset)), '>'),

    // Lock<unlocked -> locked>    Conn<retrying<n> -> retrying<n - 1>>
    transition: ($) => seq(field('from', $.effect), '->', field('to', $.effect)),

    // `n - 1`: a state's value, worked out from one a transition is given
    offset: ($) => seq(field('name', $.identifier), field('operator', choice('+', '-')), field('amount', $.integer)),

    negative: ($) => seq('-', $.integer),

    // shapes.Point: a name declared in another file
    scoped_name: ($) => seq($.identifier, repeat1(seq('.', $.identifier))),

    mutable: (_) => 'mut',

    block: ($) => seq('{', repeat($._statement), '}'),

    _statement: ($) => choice(
      $.declaration,
      $.assignment,
      $.expression_statement,
      $.if_statement,
      $.while_statement,
      $.break_statement,
      $.continue_statement,
      $.return_statement,
      $.block,
      $.switch_statement,
      $.for_statement,
    ),

    // As in Zig, a `switch` on its own needs no `;`
    switch_statement: ($) => prec(1, $.switch_expression),

    // bar: Bar = Bar.init();    maybe: ?own<Item> = null;    line: [&[]u8, log] = "hi";
    // n: i64;    n: i64 = undefined;    no value yet, so it must be given one before it's read
    declaration: ($) => seq(
      field('name', $.identifier),
      ':',
      field('effects', $._effects),
      optional(seq('=', field('value', choice($.undefined, $._expression)))),
      ';',
    ),

    undefined: (_) => 'undefined',

    assignment: ($) => seq(
      field('target', $._expression),
      field('operator', choice(...ASSIGN)),
      field('value', $._expression),
      ';',
    ),

    expression_statement: ($) => seq($._expression, ';'),

    // if (ok) { ... }    if (maybe) |p| { ... }
    if_statement: ($) => prec.right(seq(
      'if',
      '(',
      field('condition', $._expression),
      ')',
      optional(seq('|', field('capture', $.capture), '|')),
      field('consequence', $.block),
      optional(seq('else', field('alternative', choice($.block, $.if_statement)))),
    )),

    // while (i < n) : (i += 1) { ... }   the step runs after each pass, and on `continue`
    // while (it.next()) |x| { ... }      until it gives null
    while_statement: ($) => seq(
      'while',
      '(',
      field('condition', $._expression),
      ')',
      optional(seq('|', field('capture', $.capture), '|')),
      optional(seq(':', '(', field('step', choice($.bare_assignment, $._expression)), ')')),
      field('body', $.block),
    ),

    // for (0..n) |i| { ... }    for (0..n, 0..) |i, j| { ... }
    for_statement: ($) => seq(
      'for',
      '(',
      commaSep1(field('iterable', choice($.range, $._expression))),
      ')',
      '|',
      commaSep1(field('capture', $.capture)),
      '|',
      field('body', $.block),
    ),

    // |item|    |&item|    |&mut item|
    capture: ($) => seq(optional(seq(field('borrow', '&'), optional($.mutable))), field('name', $.identifier)),

    // 0..n    0..
    range: ($) => seq(field('start', $._expression), '..', optional(field('end', $._expression))),

    return_statement: ($) => seq('return', optional($._expression), ';'),

    break_statement: (_) => seq('break', ';'),

    continue_statement: (_) => seq('continue', ';'),

    _expression: ($) => choice(
      $.identifier,
      $.self,
      $.integer,
      $.float,
      $.string,
      $.char,
      $.boolean,
      $.null,
      $.error_value,
      $.enum_literal,
      $.field_expression,
      $.call_expression,
      $.builtin_call,
      $.borrow_expression,
      $.slice_type,
      $.unary_expression,
      $.binary_expression,
      $.try_expression,
      $.catch_expression,
      $.if_expression,
      $.struct_expression,
      $.orelse_expression,
      $.switch_expression,
      $.struct_literal,
      $.array_literal,
      $.index_expression,
      $.dereference_expression,
      $.parenthesized_expression,
    ),

    field_expression: ($) => prec(PREC.call, seq(
      field('value', $._expression),
      '.',
      field('field', $.identifier),
    )),

    // x.*
    dereference_expression: ($) => prec(PREC.call, seq(field('value', $._expression), '.', '*')),

    call_expression: ($) => prec(PREC.call, seq(
      field('function', $._expression),
      field('arguments', $.arguments),
    )),

    arguments: ($) => seq('(', commaSep($._expression), ')'),

    // @intCast(n): as in Zig, built into the compiler, and typed by where it's used
    builtin_call: ($) => seq(field('name', $.builtin_name), field('arguments', $.arguments)),
    builtin_name: (_) => /@[a-zA-Z_][a-zA-Z0-9_]*/,

    // points[i]    points[1..3]    points[1..]
    index_expression: ($) => prec(PREC.call, seq(
      field('value', $._expression),
      '[',
      field('index', choice($.range, $._expression)),
      ']',
    )),

    // &x    &mut x
    borrow_expression: ($) => prec(PREC.unary, seq('&', optional($.mutable), field('value', $._expression))),

    // `[]u8` where a type is given: `List(&[]u8)`
    slice_type: ($) => prec(PREC.unary, seq('[', ']', field('element', $._expression))),

    unary_expression: ($) => prec(PREC.unary, seq(
      field('operator', choice('-', '-%', '!', '~')),
      field('value', $._expression),
    )),

    binary_expression: ($) => {
      /** @type {[number, RuleOrLiteral][]} */
      const table = [
        [PREC.or, '||'],
        [PREC.and, '&&'],
        [PREC.compare, choice('==', '!=', '<', '>', '<=', '>=')],
        // As in Zig, these bind tighter than comparisons: `x & mask == 0` is `(x & mask) == 0`
        [PREC.bitwise, choice('&', '|', '^')],
        [PREC.shift, choice('<<', '>>')],
        [PREC.add, choice('+', '-', '+%', '-%')],
        [PREC.multiply, choice('*', '/', '%', '*%')],
      ];
      return choice(...table.map(([p, op]) => prec.left(p, seq(
        field('left', $._expression),
        field('operator', op),
        field('right', $._expression),
      ))));
    },

    try_expression: ($) => prec(PREC.unary, seq('try', field('value', $._expression))),

    // flush(bar) catch { ... }    load() catch empty()    load() catch |e| switch (e) { ... }
    catch_expression: ($) => prec.left(seq(
      field('value', $._expression),
      'catch',
      optional(seq('|', field('capture', $.identifier), '|')),
      field('handler', choice($.block, $._leave, $._expression)),
    )),

    // switch (e) { error.NotFound => Bar.empty(), error.Full, error.Busy => { ... }, else => return e, }
    switch_expression: ($) => seq(
      'switch',
      '(',
      field('value', $._expression),
      ')',
      '{',
      commaSep($.switch_arm),
      '}',
    ),

    switch_arm: ($) => seq(
      choice(field('default', 'else'), commaSep1(field('pattern', choice($.error_value, $.integer, $.negative, $.boolean, $.char, $.enum_literal)))),
      '=>',
      // `.circle => |r| ...`: what the variant holds
      optional(seq('|', field('capture', $.capture), '|')),
      field('body', choice($.block, $._leave, $.bare_assignment, $._expression)),
    ),

    // What gives a value can leave instead: `else => return e,`    maybe orelse break    f() catch return 1
    _leave: ($) => choice($.arm_return, $.arm_break, $.arm_continue),
    arm_return: ($) => prec.right(seq('return', optional($._expression))),
    arm_break: (_) => 'break',
    arm_continue: (_) => 'continue',

    // An assignment with no `;`: a `switch` arm, `'a', 'e' => vowels += 1,`, or a loop's step
    bare_assignment: ($) => seq(
      field('target', $._expression),
      field('operator', choice(...ASSIGN)),
      field('value', $._expression),
    ),

    // if (n > 0) n else 0    if (maybe) |v| v.x else 0   as in Zig, an `if` that gives a value
    if_expression: ($) => prec.right(seq(
      'if',
      '(',
      field('condition', $._expression),
      ')',
      optional(seq('|', field('capture', $.capture), '|')),
      field('consequence', $._expression),
      'else',
      field('alternative', $._expression),
    )),

    // maybe orelse fallback
    orelse_expression: ($) => prec.left(seq(
      field('value', $._expression),
      'orelse',
      field('handler', choice($._leave, $._expression)),
    )),

    // return error.TooBig;
    error_value: ($) => seq('error', '.', field('name', $.identifier)),

    // struct { items: []T, len: i64 = 0, ... }   as in Zig, what a function that makes a type returns:
    // `fn List(T: type) -> type { return struct { ... }; }`
    struct_expression: ($) => seq(
      'struct',
      optional(seq(':', field('effects', choice($.effect_list, $.effect)))),
      '{',
      repeat(choice($.field_declaration, $.function_declaration)),
      '}',
    ),

    // .{ .x = 1, .y = 2 }
    struct_literal: ($) => seq('.', '{', commaSep($.field_initializer), '}'),

    // .red: which enum depends on where it's used
    enum_literal: ($) => seq('.', field('name', $.identifier)),

    field_initializer: ($) => seq('.', field('name', $.identifier), '=', field('value', $._expression)),

    // .{ a, b, c }
    array_literal: ($) => seq('.', '{', commaSep1($._expression), '}'),

    parenthesized_expression: ($) => seq('(', $._expression, ')'),

    self: (_) => 'self',
    boolean: (_) => choice('true', 'false'),
    null: (_) => 'null',
    // 255    0xff    0o377    0b1111_1111
    integer: (_) => /0x[0-9a-fA-F_]+|0o[0-7_]+|0b[01_]+|\d[\d_]*/,
    float: (_) => /\d[\d_]*\.\d[\d_]*/,
    // "banana"    "two\nlines"    "\x41"
    string: (_) => token(seq('"', repeat(choice(/[^"\\\n]/, /\\x[0-9a-fA-F]{2}/, /\\./)), '"')),
    // 'a'    '\n'    '\x41'
    char: (_) => token(seq("'", choice(/[^'\\\n]/, /\\x[0-9a-fA-F]{2}/, /\\./), "'")),
    identifier: (_) => /[a-zA-Z_][a-zA-Z0-9_]*/,
  },
});
