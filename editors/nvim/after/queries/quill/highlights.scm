; extends

; `std.io.print(...)`: what's imported, what it goes through, and a function at the end
((field_expression field: (identifier) @function)
  (#match? @function "^[a-z_]")
  (#quill-imported? @function))

; `red` in `shapes.Color.red` isn't one
((field_expression
  value: (field_expression field: (identifier) @_type)
  field: (identifier) @property)
  (#match? @_type "^[A-Z]"))

(call_expression
  function: (field_expression field: (identifier) @function.call)
  (#quill-imported? @function.call))

((field_expression value: (identifier) @module)
  (#match? @module "^[a-z_]")
  (#quill-imported? @module))

((field_expression value: (field_expression field: (identifier) @module))
  (#match? @module "^[a-z_]")
  (#quill-imported? @module))
