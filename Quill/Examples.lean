import Quill.Syntax

namespace Quill

structure Test where
  name    : String
  program : List FnDecl
  expect  : Option String  -- none: must compile; some s: an error mentioning s

-- x: [own<Struct>, ownership]
def ownParam (x struct ownership : String) : Param :=
  { name := x, effects := [eff "own" [struct], eff ownership] }

def refParam (x struct : String) : Param :=
  { name := x, effects := [eff "ref" [struct]] }

def refMutParam (x struct : String) : Param :=
  { name := x, effects := [eff "refmut" [struct]] }

-- fn len(list: &List) -> void { use(list); }
def len : FnDecl :=
  { name := "len", params := [refParam "list" "List"], body := [.use "list"] }

-- fn copy(dst: &mut Bar, src: &Bar) -> void { }
def copy : FnDecl :=
  { name := "copy", params := [refMutParam "dst" "Bar", refParam "src" "Bar"], body := [] }

-- fn touch(b: &mut Bar) -> void { use(b); }
def touch : FnDecl :=
  { name := "touch", params := [refMutParam "b" "Bar"], body := [.use "b"] }

-- fn first(list: &List) -> &Item from<list> { ... }
def first : FnDecl :=
  { name := "first", params := [refParam "list" "List"],
    returns := [eff "ref" ["Item"], eff "from" ["list"]], body := [] }

-- fn free_list(list: [own<List>, frees]) -> void { destroy(list); }
def freeList : FnDecl :=
  { name := "free_list", params := [ownParam "list" "List" "frees"], body := [.destroy "list"] }

-- fn free_bar(bar: [own<Bar>, frees]) -> void { destroy(bar); }
def freeBar : FnDecl :=
  { name := "free_bar", params := [ownParam "bar" "Bar" "frees"],
    body := [.destroy "bar"] }

-- fn flush(b: [own<Bar>, keeps]) -> !void { }
def flush : FnDecl :=
  { name := "flush", params := [ownParam "b" "Bar" "keeps"],
    effects := [eff "fails"],
    body := [] }

-- fn try_free_bar(bar: [own<Bar>, frees]) -> !void { try flush(bar); destroy(bar); }
def tryFreeBar : FnDecl :=
  { name := "try_free_bar", params := [ownParam "bar" "Bar" "frees"],
    effects := [eff "fails"],
    body := [.call "flush" ["bar"] .propagate, .destroy "bar"] }

def tests : List Test := [
  { name := "keeps but the body frees",
    expect := some "`foo` is declared `keeps`",
    program := [
      { name := "free_foo", params := [ownParam "foo" "Foo" "keeps"],
        body := [.destroy "foo"] } ] },

  { name := "frees and the body frees",
    expect := none,
    program := [freeBar] },

  { name := "use after a call that frees",
    expect := some "using it needs `bar` to be Live",
    program := [freeBar,
      { name := "caller",
        body := [.create "bar" "Bar", .call "free_bar" ["bar"] .cannotFail, .use "bar"] } ] },

  { name := "catch: a failed frees call leaves bar Live",
    expect := none,
    program := [flush, tryFreeBar,
      { name := "caller",
        body := [
          .create "bar" "Bar",
          .call "try_free_bar" ["bar"] (.handle [.use "bar", .destroy "bar"]) ] } ] },

  { name := "catch handler forgets bar",
    expect := some "`bar` may still be Live at exit",
    program := [flush, tryFreeBar,
      { name := "caller",
        body := [
          .create "bar" "Bar",
          .call "try_free_bar" ["bar"] (.handle [.use "bar"]) ] } ] },

  { name := "freed in one branch, used after the if",
    expect := some "may be {Live, Freed}",
    program := [
      { name := "maybe", params := [ownParam "bar" "Bar" "keeps"],
        body := [.ifElse [.destroy "bar"] [], .use "bar"] } ] },

  { name := "local never freed",
    expect := some "leaks",
    program := [
      { name := "leaky", body := [.create "x" "Bar", .use "x"] } ] },

  { name := "error path needs no cleanup",
    expect := none,
    program := [flush,
      { name := "careful", effects := [eff "fails"],
        body := [.create "x" "Bar", .call "flush" ["x"] .propagate, .destroy "x"] } ] },

  { name := "double free",
    expect := some "destroying it needs `x` to be Live, but it may be {Freed}",
    program := [
      { name := "twice", body := [.create "x" "Bar", .destroy "x", .destroy "x"] } ] },

  { name := "same owned value passed twice",
    expect := some "passed to `swap` twice",
    program := [
      { name := "swap", params := [ownParam "a" "Bar" "keeps", ownParam "b" "Bar" "keeps"],
        body := [] },
      { name := "caller",
        body := [.create "x" "Bar", .call "swap" ["x", "x"] .cannotFail, .destroy "x"] } ] },

  { name := "try in a function that cannot fail",
    expect := some "`oops` cannot fail",
    program := [flush,
      { name := "oops", params := [ownParam "b" "Bar" "keeps"],
        body := [.call "flush" ["b"] .propagate] } ] },

  { name := "missing ownership effect",
    expect := some "add `frees` to `bar`",
    program := [
      { name := "no_effect", params := [{ name := "bar", effects := [eff "own" ["Bar"]] }],
        body := [.destroy "bar"] } ] },

  { name := "unknown effect",
    expect := some "unknown effect `frobs`",
    program := [
      { name := "typo",
        params := [{ name := "bar", effects := [eff "own" ["Bar"], eff "keeps", eff "frobs"] }],
        body := [] } ] },

  { name := "ownership effect on the function instead of a parameter",
    expect := some "`frees` describes a parameter",
    program := [
      { name := "misplaced", params := [ownParam "bar" "Bar" "keeps"],
        effects := [eff "frees"],
        body := [] } ] },

  { name := "frees on a value that isn't owned",
    expect := some "`n` has `frees` but is not an owned value",
    program := [
      { name := "scalar", params := [{ name := "n", effects := [eff "i64", eff "frees"] }],
        body := [] } ] },

  { name := "borrow for a call, then destroy",
    expect := none,
    program := [len,
      { name := "caller",
        body := [.create "l" "List", .call "len" [.ref "l"] .cannotFail, .destroy "l"] } ] },

  { name := "borrowing a freed value",
    expect := some "borrowing it needs `l` to be Live, but it may be {Freed}",
    program := [len,
      { name := "caller",
        body := [.create "l" "List", .destroy "l", .call "len" [.ref "l"] .cannotFail] } ] },

  { name := "&mut and & of the same value in one call",
    expect := some "`x` is borrowed with `&mut` and also used",
    program := [copy,
      { name := "caller",
        body := [.create "x" "Bar", .call "copy" [.refMut "x", .ref "x"] .cannotFail,
                 .destroy "x"] } ] },

  { name := "two different values, one &mut and one &",
    expect := none,
    program := [copy,
      { name := "caller",
        body := [.create "x" "Bar", .create "y" "Bar",
                 .call "copy" [.refMut "x", .ref "y"] .cannotFail,
                 .destroy "x", .destroy "y"] } ] },

  { name := "destroying a borrowed parameter",
    expect := some "`r` is borrowed, so only its owner can destroy it",
    program := [
      { name := "bad", params := [refParam "r" "Bar"], body := [.destroy "r"] } ] },

  { name := "a borrow where ownership is needed",
    expect := some "`free_bar` takes ownership of `bar`, but `x` is only borrowed",
    program := [freeBar,
      { name := "caller",
        body := [.create "x" "Bar", .call "free_bar" [.ref "x"] .cannotFail, .destroy "x"] } ] },

  { name := "an owned value where a borrow is needed",
    expect := some "pass `&l`",
    program := [len,
      { name := "caller",
        body := [.create "l" "List", .call "len" ["l"] .cannotFail, .destroy "l"] } ] },

  { name := "passing a reference on, and reborrowing it",
    expect := none,
    program := [len,
      { name := "outer", params := [refParam "r" "List"],
        body := [.call "len" ["r"] .cannotFail, .call "len" [.ref "r"] .cannotFail] } ] },

  { name := "&mut from a shared reference",
    expect := some "cannot borrow `r` as `&mut`",
    program := [touch,
      { name := "outer", params := [refParam "r" "Bar"],
        body := [.call "touch" [.refMut "r"] .cannotFail] } ] },

  { name := "owner destroyed while a returned reference is still used",
    expect := some "cannot destroy `list` while `item` borrows it",
    program := [first,
      { name := "caller",
        body := [.create "list" "List", .letCall "item" "first" [.ref "list"] .cannotFail,
                 .destroy "list", .use "item"] } ] },

  { name := "owner destroyed after the reference's last use",
    expect := none,
    program := [first,
      { name := "caller",
        body := [.create "list" "List", .letCall "item" "first" [.ref "list"] .cannotFail,
                 .use "item", .destroy "list"] } ] },

  { name := "owner given away while borrowed",
    expect := some "cannot give away `list` while `item` borrows it",
    program := [first, freeList,
      { name := "caller",
        body := [.create "list" "List", .letCall "item" "first" [.ref "list"] .cannotFail,
                 .call "free_list" ["list"] .cannotFail, .use "item"] } ] },

  { name := "using the owner while a &mut reference is live",
    expect := some "cannot use `x` while `r` borrows it (`&mut`)",
    program := [
      { name := "caller",
        body := [.create "x" "Bar", .borrow "r" "x" true, .use "x", .use "r", .destroy "x"] } ] },

  { name := "reading the owner while & references are live",
    expect := none,
    program := [
      { name := "caller",
        body := [.create "x" "Bar", .borrow "r" "x" false, .use "x", .use "r", .destroy "x"] } ] },

  { name := "&mut while a & reference is live",
    expect := some "cannot mutably borrow `x` while `r` borrows it",
    program := [touch,
      { name := "caller",
        body := [.create "x" "Bar", .borrow "r" "x" false,
                 .call "touch" [.refMut "x"] .cannotFail, .use "r", .destroy "x"] } ] },

  { name := "loans pass through chains of references",
    expect := some "cannot destroy `list` while `item` borrows it",
    program := [first,
      { name := "caller",
        body := [.create "list" "List", .borrow "r" "list" false,
                 .letCall "item" "first" ["r"] .cannotFail,
                 .destroy "list", .use "item"] } ] },

  { name := "a reference into a borrowed parameter needs no loan",
    expect := none,
    program := [first,
      { name := "outer", params := [refParam "l" "List"],
        body := [.letCall "item" "first" ["l"] .cannotFail, .use "item"] } ] },

  { name := "returned reference without from",
    expect := some "must say what it borrows from",
    program := [
      { name := "bad", params := [refParam "l" "List"], returns := [eff "ref" ["Item"]],
        body := [] } ] },

  { name := "from naming an owned parameter",
    expect := some "`from<l>` must name a reference parameter",
    program := [
      { name := "bad", params := [ownParam "l" "List" "keeps"],
        returns := [eff "ref" ["Item"], eff "from" ["l"]], body := [] } ] },

  { name := "error return needs no cleanup",
    expect := none,
    program := [
      { name := "early_exit", effects := [eff "fails"],
        body := [.create "x" "Bar", .ifElse [.retError "Oops"] [], .destroy "x"] } ] },

  { name := "error return in a function that cannot fail",
    expect := some "`return error.Oops` in a function that cannot fail",
    program := [
      { name := "infallible", body := [.retError "Oops"] } ] }
]

end Quill
