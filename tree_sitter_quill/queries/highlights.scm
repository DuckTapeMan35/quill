(identifier) @variable

((identifier) @type
  (#match? @type "^[A-Z]"))

; Effects. Everything in an effect position is a type-like name; the effects
; the compiler defines itself stand out from user types.
(effect name: (identifier) @type)

((effect name: (identifier) @type.builtin)
  (#any-of? @type.builtin "i8" "i16" "i32" "i64" "u8" "u16" "u32" "u64" "f32" "f64" "bool" "void"))

((effect name: (identifier) @attribute)
  (#any-of? @attribute
    "own" "ref" "refmut" "keeps" "frees" "fails" "io" "from" "nullable" "fresh"
    "cannot_be_rolled_back" "has"))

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

(call_expression function: (identifier) @function.call)
(call_expression
  function: (field_expression field: (identifier) @function.method.call))

(self) @variable.builtin
(error_value name: (identifier) @constant)

"fn" @keyword.function
["struct" "states" "trait" "enum" "union"] @keyword.type
["pub" "extern"] @keyword.modifier
(constant) @keyword.modifier
["if" "else" "switch"] @keyword.conditional
["while" "for" "break" "continue"] @keyword.repeat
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
 "==" "!=" "<" ">" "<=" ">=" "+" "-" "*" "/" "%" "+%" "-%" "*%" "&&" "||" "&" "|" "^" "<<" ">>" "->"]
  @operator

(unary_expression operator: "!" @operator)

["(" ")" "[" "]" "{" "}"] @punctuation.bracket
(effect_arguments ["<" ">"] @punctuation.bracket)
["," ";" ":" "."] @punctuation.delimiter

; `!`, `?` and `&` in effect positions are effects, not operators.
(fails_marker) @attribute
(irrevocable_marker) @attribute
(nullable_marker) @attribute
(effect ["&" "*" "~"] @attribute)
