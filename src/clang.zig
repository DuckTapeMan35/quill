pub const Index = opaque {};
pub const TranslationUnit = opaque {};
pub const Diagnostic = opaque {};

pub const String = extern struct { data: ?*const anyopaque, private_flags: c_uint };
pub const Cursor = extern struct { kind: c_int, xdata: c_int, data: [3]?*const anyopaque };
pub const Type = extern struct { kind: TypeKind, data: [2]?*anyopaque };
pub const UnsavedFile = extern struct { filename: [*:0]const u8, contents: [*]const u8, length: c_ulong };

pub const TypeKind = enum(c_int) {
    void = 2,
    bool = 3,
    char_u = 4,
    uchar = 5,
    ushort = 8,
    uint = 9,
    ulong = 10,
    ulonglong = 11,
    char_s = 13,
    schar = 14,
    short = 16,
    int = 17,
    long = 18,
    longlong = 19,
    float = 21,
    double = 22,
    pointer = 101,
    record = 105,
    @"enum" = 106,
    typedef = 107,
    function_no_proto = 110,
    function_proto = 111,
    constant_array = 112,
    incomplete_array = 114,
    elaborated = 119,
    _,
};

pub const ChildVisit = enum(c_int) { @"break", @"continue", recurse };
pub const Visitor = *const fn (Cursor, Cursor, ?*anyopaque) callconv(.c) ChildVisit;
pub const FieldVisitor = *const fn (Cursor, ?*anyopaque) callconv(.c) c_int; // 0 stops, 1 goes on

pub const function_decl: c_int = 8;
pub const struct_decl: c_int = 2;
pub const union_decl: c_int = 3;
pub const storage_static: c_int = 3;
pub const severity_error: c_int = 3;
pub const skip_function_bodies: c_uint = 0x40;

pub extern fn clang_createIndex(exclude_pch: c_int, display_diagnostics: c_int) ?*Index;
pub extern fn clang_disposeIndex(*Index) void;
pub extern fn clang_parseTranslationUnit(
    *Index,
    source: [*:0]const u8,
    args: [*]const [*:0]const u8,
    arg_count: c_int,
    unsaved: [*]UnsavedFile,
    unsaved_count: c_uint,
    options: c_uint,
) ?*TranslationUnit;
pub extern fn clang_disposeTranslationUnit(*TranslationUnit) void;

pub extern fn clang_getNumDiagnostics(*TranslationUnit) c_uint;
pub extern fn clang_getDiagnostic(*TranslationUnit, c_uint) *Diagnostic;
pub extern fn clang_getDiagnosticSeverity(*Diagnostic) c_int;
pub extern fn clang_getDiagnosticSpelling(*Diagnostic) String;
pub extern fn clang_disposeDiagnostic(*Diagnostic) void;

pub extern fn clang_getTranslationUnitCursor(*TranslationUnit) Cursor;
pub extern fn clang_visitChildren(Cursor, Visitor, ?*anyopaque) c_uint;
pub extern fn clang_getCursorKind(Cursor) c_int;
pub extern fn clang_getCursorSpelling(Cursor) String;
pub extern fn clang_getCursorType(Cursor) Type;
pub extern fn clang_Cursor_getArgument(Cursor, c_uint) Cursor;
pub extern fn clang_Cursor_getStorageClass(Cursor) c_int;
pub extern fn clang_Cursor_isFunctionInlined(Cursor) c_uint;

pub const InclusionVisitor = *const fn (file: ?*anyopaque, stack: ?*anyopaque, depth: c_uint, data: ?*anyopaque) callconv(.c) void;
pub extern fn clang_getInclusions(*TranslationUnit, InclusionVisitor, ?*anyopaque) void;
pub extern fn clang_getFileName(?*anyopaque) String;
pub extern fn clang_getCString(String) ?[*:0]const u8;
pub extern fn clang_disposeString(String) void;

pub extern fn clang_getTypeSpelling(Type) String;
pub extern fn clang_getResultType(Type) Type;
pub extern fn clang_getNumArgTypes(Type) c_int;
pub extern fn clang_getArgType(Type, c_uint) Type;
pub extern fn clang_isFunctionTypeVariadic(Type) c_uint;
pub extern fn clang_getCanonicalType(Type) Type;
pub extern fn clang_getPointeeType(Type) Type;
pub extern fn clang_getArrayElementType(Type) Type;
pub extern fn clang_isConstQualifiedType(Type) c_uint;
pub extern fn clang_Type_getNamedType(Type) Type;
pub extern fn clang_getTypedefName(Type) String;
pub extern fn clang_getTypeDeclaration(Type) Cursor;
pub extern fn clang_getEnumDeclIntegerType(Cursor) Type;
pub extern fn clang_Type_visitFields(Type, FieldVisitor, ?*anyopaque) c_uint;
pub extern fn clang_Type_getSizeOf(Type) c_longlong;
pub extern fn clang_getArraySize(Type) c_longlong;
pub extern fn clang_Cursor_isBitField(Cursor) c_uint;
pub extern fn clang_getCursorUSR(Cursor) String;
