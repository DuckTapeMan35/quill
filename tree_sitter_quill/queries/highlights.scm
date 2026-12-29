(identifier) @variable

((identifier) @type
  (#match? @type "^[A-Z]"))

; Effects. Everything in an effect position is a type-like name; the effects
; the compiler defines itself stand out from user types.
(effect name: (identifier) @type)

((effect name: (identifier) @type.builtin)
  (#any-of? @type.builtin
    "bool" "void" "type" "Self" "Allocator" "f32" "f64" "usize" "isize" "c_short" "c_ushort" "c_int" "c_uint"
    "c_long" "c_ulong" "c_longlong" "c_ulonglong"))

; Integers can have any width: `u3`
((effect name: (identifier) @type.builtin)
  (#match? @type.builtin "^[iu][0-9]+$"))

((effect name: (identifier) @attribute)
  (#any-of? @attribute
    "own" "static" "moves" "keeps" "frees" "from" "out" "into" "has" "nullable" "fresh" "private" "symbol"
    "io" "suspends" "undo" "irrevocable" "effect" "spreads" "commutes" "start" "end"))

; `from<self>`
((effect name: (identifier) @variable.builtin)
  (#eq? @variable.builtin "self"))

; The states a transition goes between
(transition (effect name: (identifier) @constant))

(mutable) @keyword.modifier

(struct_declaration name: (identifier) @type)
(enum_declaration name: (identifier) @type)
(union_declaration name: (identifier) @type)
(variant name: (identifier) @constant)
(union_field name: (identifier) @constant)
(enum_literal name: (identifier) @constant)
(states_declaration name: (identifier) @type)
(bundle_declaration name: (identifier) @type)
(trait_declaration name: (identifier) @type)
(trait_method name: (identifier) @function.method)
(state name: (identifier) @constant)
(function_declaration name: (identifier) @function)
(extern_function name: (identifier) @function)
(parameter name: (identifier) @variable.parameter)
(field_declaration name: (identifier) @property)
(field_initializer name: (identifier) @property)
(field_expression field: (identifier) @property)
((field_expression field: (identifier) @type)
  (#match? @type "^[A-Z]"))

(call_expression function: (identifier) @function.call)
(call_expression
  function: (field_expression field: (identifier) @function.method.call))

; `std = @import("std");`, and what a dotted name goes through: `std.io` in `std.io.Writer`
(import_declaration name: (identifier) @module)
((scoped_name (identifier) @module . ".")
  (#match? @module "^[a-z_]"))
((effect name: (scoped_name (identifier) @type .)))
((field_expression value: (identifier) @module)
  (#eq? @module "std"))

(builtin_name) @function.builtin
((builtin_name) @keyword.import
  (#any-of? @keyword.import "@import" "@cImport" "@cInclude"))

(self) @variable.builtin
(error_value name: (identifier) @constant)


["pub" "extern" "fn"] @keyword
["struct" "states" "trait" "enum" "union"] @keyword.type
(constant) @keyword.modifier
["if" "else" "switch"] @keyword.conditional
["while" "for" "break" "continue"] @keyword.repeat
[(arm_break) (arm_continue)] @keyword.repeat
"return" @keyword.return
["try" "catch" "error"] @keyword.exception
"orelse" @keyword.operator

(integer) @number
(float) @number.float
(string) @string
(char) @character
(boolean) @boolean
(null) @constant.builtin
(undefined) @constant.builtin
(comment) @comment @spell

["=" "+=" "-=" "*=" "/=" "%=" "&=" "|=" "^=" "<<=" ">>=" "+%=" "-%=" "*%="
 "==" "!=" "<" ">" "<=" ">=" "+" "-" "*" "/" "%" "+%" "-%" "*%" "&&" "||" "&" "|" "^" "<<" ">>" "->" "=>" ".."]
  @operator

(unary_expression operator: ["!" "~"] @operator)

["(" ")" "[" "]" "{" "}"] @punctuation.bracket
(effect_arguments ["<" ">"] @punctuation.bracket)
["," ";" ":" "."] @punctuation.delimiter

; `!`, `?` and `&` in effect positions are effects, not operators.
(fails_marker) @attribute
(irrevocable_marker) @attribute
(nullable_marker) @attribute
(effect ["&" "*" "~"] @attribute)
; C's own kind of pointer stands out from Quill's
(effect "[*c]" @punctuation.special)
