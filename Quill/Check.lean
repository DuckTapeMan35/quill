import Std.Data.HashMap
import Quill.States
import Quill.Syntax

namespace Quill

structure Diagnostic where
  fn      : String
  message : String
  help    : Option String := none

instance : ToString Diagnostic where
  toString d :=
    let help := match d.help with
      | some h => s!"\n  = help: {h}"
      | none   => ""
    s!"error: {d.message}\n  --> in fn {d.fn}{help}"

structure Loan where
  owner     : String
  exclusive : Bool
  deriving BEq

structure RefLocal where
  exclusive : Bool
  loans     : List Loan

structure Env where
  heap : Std.HashMap String HeapSet  := {}  -- owned values
  refs : Std.HashMap String RefLocal := {}  -- local references and the loans they carry

def joinEnv (a b : Env) : Env :=
  { heap := b.heap.fold (init := a.heap) fun acc x s => acc.insert x ((acc.getD x {}).union s)
    refs := b.refs.fold (init := a.refs) fun acc r info =>
      match acc.get? r with
      | some old => acc.insert r { exclusive := old.exclusive || info.exclusive,
                                   loans := (old.loans ++ info.loans).eraseDups }
      | none => acc.insert r info }

-- `none` is a path that already ended in `return`.
def joinPaths : Option Env → Option Env → Option Env
  | none,   b      => b
  | a,      none   => a
  | some a, some b => some (joinEnv a b)

structure Ctx where
  fns  : List FnDecl
  self : FnDecl

abbrev CheckM := ReaderT Ctx (StateM (Array Diagnostic))

def report (message : String) (help : Option String := none) : CheckM Unit := do
  let fn := (← read).self.name
  modify (·.push { fn, message, help })

def ownershipEffectNames : List String := ["keeps", "frees"]

-- Until systems can be registered, this is the list of names they claim.
def knownEffects : List String :=
  ["own", "ref", "refmut", "from", "fails", "i64", "f64", "bool"] ++ ownershipEffectNames

inductive Access where
  | owned      -- own<T>
  | shared     -- &T
  | exclusive  -- &mut T
  deriving BEq

def accessOf (effects : List EffectApp) : Option Access :=
  let has (name : String) := effects.any (·.name == name)
  if has "own" then some .owned
  else if has "refmut" then some .exclusive
  else if has "ref" then some .shared
  else none

def Param.access (p : Param) : Option Access :=
  accessOf p.effects

def Param.isOwned (p : Param) : Bool :=
  p.access == some .owned

def Param.isReference (p : Param) : Bool :=
  p.access == some .shared || p.access == some .exclusive

def Param.ownership (p : Param) : List String :=
  p.effects.map (·.name) |>.filter ownershipEffectNames.contains

def fittingEffect (s : HeapSet) : Option String :=
  if s.isExactly .live then some "keeps"
  else if s.isExactly .freed then some "frees"
  else none

def requireLive (env : Env) (x : String) (action : String) : CheckM Unit := do
  match env.heap.get? x with
  | none => report s!"`{x}` is not an owned value in scope"
  | some s =>
    unless s.isExactly .live do
      report s!"{action} needs `{x}` to be Live, but it may be {s}"

-- `some true` for `&mut`, `some false` for `&`, `none` if `x` is not a reference.
def refKind (env : Env) (x : String) : CheckM (Option Bool) := do
  if let some r := env.refs.get? x then
    return some r.exclusive
  return match ((← read).self.params.find? (·.name == x)).bind (·.access) with
    | some .exclusive => some true
    | some .shared    => some false
    | _               => none

def isReference (env : Env) (x : String) : CheckM Bool := do
  return (← refKind env x).isSome

inductive Touch where
  | read     -- use x, &x
  | write    -- &mut x
  | consume  -- destroy x, give x away

-- `live` holds every name used by the current statement or after it: a loan
-- only blocks `x` while a reference carrying it still has a use ahead.
def checkLoans (env : Env) (live : List String) (x : String) (touch : Touch) (action : String) :
    CheckM Unit := do
  for (r, info) in env.refs.toList do
    if live.contains r then
      if let some loan := info.loans.find? (·.owner == x) then
        let conflict := match touch with
          | .read => loan.exclusive
          | .write | .consume => true
        if conflict then
          let kind := if loan.exclusive then "&mut" else "&"
          report s!"cannot {action} `{x}` while `{r}` borrows it (`{kind}`)"
            s!"`{r}` is used later; finish using it before this"

def requireBorrowable (env : Env) (live : List String) (x : String) (want : Access) : CheckM Unit := do
  if env.heap.contains x then
    requireLive env x "borrowing it"
    match want with
    | .exclusive => checkLoans env live x .write "mutably borrow"
    | _          => checkLoans env live x .read "borrow"
    return
  match ← refKind env x with
  | some true  => pure ()
  | some false =>
    if want == .exclusive then
      report s!"cannot borrow `{x}` as `&mut`: it is only a shared reference"
  | none => report s!"`{x}` is not a value in scope"

-- The loans a reference made from this argument would carry.
def loansOf (env : Env) (a : Arg) : List Loan :=
  if env.heap.contains a.name && !(a matches .value _) then
    [{ owner := a.name, exclusive := a matches .refMut _ }]
  else
    ((env.refs.get? a.name).map (·.loans)).getD []

def checkSignature : CheckM Unit := do
  let f := (← read).self
  for e in f.effects ++ f.returns ++ f.params.flatMap (·.effects) do
    unless knownEffects.contains e.name do
      report s!"unknown effect `{e.name}`" "no system handles this effect"
  for e in f.effects ++ f.returns do
    if ownershipEffectNames.contains e.name then
      report s!"`{e.name}` describes a parameter, not the function"
        "move it onto the parameter it applies to"
  for p in f.params do
    if !p.isOwned then
      for o in p.ownership do
        report s!"`{p.name}` has `{o}` but is not an owned value" s!"`{o}` only applies to `own<...>` parameters"
    else if p.ownership.length > 1 then
      report s!"`{p.name}` has more than one ownership effect" "use either `keeps` or `frees`"
  let returnsRef := match accessOf f.returns with
    | some .shared | some .exclusive => true
    | _ => false
  let sources := f.returns.filter (·.name == "from") |>.flatMap (·.args)
  if returnsRef && sources.isEmpty then
    report "a returned reference must say what it borrows from"
      "add `from<param>` naming the parameter it points into"
  if !returnsRef && !sources.isEmpty then
    report "`from<...>` only applies to a returned reference"
  for x in sources do
    unless f.params.any (fun p => p.name == x && p.isReference) do
      report s!"`from<{x}>` must name a reference parameter"

def checkSuccessExit (env : Env) : CheckM Unit := do
  let f := (← read).self
  let sameOnEveryPath := "it must end in the same state on every path"
  for p in f.params.filter (·.isOwned) do
    let s := env.heap.getD p.name {}
    match p.ownership, fittingEffect s with
    | [], some e => report s!"owned parameter `{p.name}` has no ownership effect" s!"add `{e}` to `{p.name}`"
    | [], none   => report s!"owned parameter `{p.name}` has no ownership effect" sameOnEveryPath
    | [d], fit =>
      if fit != some d then
        let help := match fit with
          | some e => s!"change it to `{e}`"
          | none   => sameOnEveryPath
        report s!"`{p.name}` is declared `{d}` but is {s} at exit" help
    | _, _ => pure ()
  let locals := env.heap.toList.filter (fun (x, _) => !f.params.any (·.name == x))
  for (x, s) in locals.mergeSort (fun a b => a.1 < b.1 || a.1 == b.1) do
    if s.live then
      report s!"`{x}` may still be Live at exit, so it leaks" s!"destroy `{x}` on every path"

def checkErrorHandling (callee : FnDecl) (onError : OnError) : CheckM Unit := do
  let self := (← read).self
  match onError, callee.canFail with
  | .cannotFail, false | .handle _, true => pure ()
  | .cannotFail, true =>
    report s!"`{callee.name}` can fail, but its error is not handled"
      s!"use `try {callee.name}(...)` or add a `catch`"
  | _, false =>
    report s!"`{callee.name}` cannot fail" "remove the `try` or `catch`"
  | .propagate, true =>
    unless self.canFail do
      report s!"`try` passes the error on, but `{self.name}` cannot fail"
        "mark its return with `!`, e.g. `-> !void`"

def checkAliasing (callee : FnDecl) (pairs : List (Param × Arg)) : CheckM Unit := do
  for x in (pairs.map (·.2.name)).eraseDups do
    let uses := pairs.filter (·.2.name == x)
    let exclusive := uses.any fun (p, a) => a matches .refMut _ || p.access == some .exclusive
    if exclusive && uses.length > 1 then
      report s!"`{x}` is borrowed with `&mut` and also used in another argument of `{callee.name}`"
        "a `&mut` borrow must be the only access to a value"
    else if (uses.filter (·.1.isOwned)).length > 1 then
      report s!"`{x}` is passed to `{callee.name}` twice" "an owned value can only be in one place"

def applyCall (env : Env) (live : List String) (callee : FnDecl) (args : List Arg) : CheckM Env := do
  if callee.params.length != args.length then
    report s!"`{callee.name}` takes {callee.params.length} arguments but got {args.length}"
    return env
  let pairs := callee.params.zip args
  checkAliasing callee pairs
  let mut after := env
  for (p, a) in pairs do
    match p.access, a with
    | some .owned, .value x =>
      if ← isReference env x then
        report s!"`{x}` is borrowed, so it can't be given to `{callee.name}`"
          s!"`{callee.name}` takes ownership of `{p.name}`"
      else
        requireLive env x s!"passing it to `{callee.name}`"
        checkLoans env live x .consume s!"give away"
        if p.ownership == ["frees"] then
          after := { after with heap := after.heap.insert x (.just .freed) }
    | some .owned, _ =>
      report s!"`{callee.name}` takes ownership of `{p.name}`, but `{a.name}` is only borrowed"
        s!"pass `{a.name}` instead of a borrow"
    | some .shared, .ref x => requireBorrowable env live x .shared
    | some .shared, .value x =>
      unless ← isReference env x do
        report s!"`{callee.name}` borrows `{p.name}`" s!"pass `&{x}`"
    | some .shared, .refMut x =>
      report s!"`{callee.name}` only needs a shared borrow of `{p.name}`" s!"pass `&{x}`"
    | some .exclusive, .refMut x => requireBorrowable env live x .exclusive
    | some .exclusive, .value x =>
      unless (← refKind env x) == some true do
        report s!"`{callee.name}` borrows `{p.name}` mutably" s!"pass `&mut {x}`"
    | some .exclusive, .ref x =>
      report s!"`{callee.name}` borrows `{p.name}` mutably" s!"pass `&mut {x}`"
    | none, _ => pure ()
  return after

def isDeclared (env : Env) (x : String) : Bool :=
  env.heap.contains x || env.refs.contains x

-- `later` holds every name used after the current statement.
mutual
  partial def checkBlock (env : Env) (after : List String) : List Stmt → CheckM (Option Env)
    | [] => return some env
    | s :: rest => do
      let later := rest.flatMap Stmt.mentions ++ after
      match ← checkStmt env later s with
      | some next => checkBlock next after rest
      | none      => return none

  partial def checkStmt (env : Env) (later : List String) (s : Stmt) : CheckM (Option Env) := do
    let live := s.mentions ++ later
    match s with
    | .create x _ =>
      if isDeclared env x then report s!"`{x}` is already declared"
      return some { env with heap := env.heap.insert x (.just .live) }
    | .destroy x =>
      if ← isReference env x then
        report s!"`{x}` is borrowed, so only its owner can destroy it"
        return some env
      requireLive env x "destroying it"
      checkLoans env live x .consume "destroy"
      return some { env with heap := env.heap.insert x (.just .freed) }
    | .use x =>
      unless ← isReference env x do
        requireLive env x "using it"
        checkLoans env live x .read "use"
      return some env
    | .borrow r x exclusive =>
      if isDeclared env r then report s!"`{r}` is already declared"
      let arg := if exclusive then Arg.refMut x else Arg.ref x
      requireBorrowable env live x (if exclusive then .exclusive else .shared)
      return some { env with refs := env.refs.insert r { exclusive, loans := loansOf env arg } }
    | .call f args onError =>
      match (← read).fns.find? (·.name == f) with
      | none =>
        report s!"call to unknown function `{f}`"
        return some env
      | some callee =>
        checkErrorHandling callee onError
        let onSuccess ← applyCall env live callee args
        match onError with
        -- The failed call was rolled back, so the handler starts from `env`.
        | .handle handler => return joinPaths (some onSuccess) (← checkBlock env later handler)
        -- On error this function exits and is rolled back: nothing to check.
        | _ => return some onSuccess
    | .letCall x f args onError =>
      if isDeclared env x then report s!"`{x}` is already declared"
      match (← read).fns.find? (·.name == f) with
      | none =>
        report s!"call to unknown function `{f}`"
        return some env
      | some callee =>
        checkErrorHandling callee onError
        if onError matches .handle _ then
          report "`catch` on a `let` is not supported yet" "use `try`"
        let onSuccess ← applyCall env live callee args
        match accessOf callee.returns with
        | some .owned =>
          return some { onSuccess with heap := onSuccess.heap.insert x (.just .live) }
        | some .shared | some .exclusive =>
          let sources := callee.returns.filter (·.name == "from") |>.flatMap (·.args)
          let loans := (callee.params.zip args).filter (sources.contains ·.1.name)
            |>.flatMap (fun (_, a) => loansOf env a)
          let exclusive := accessOf callee.returns == some .exclusive
          return some { onSuccess with refs := onSuccess.refs.insert x { exclusive, loans } }
        | none => return some onSuccess
    | .ifElse thenB elseB =>
      return joinPaths (← checkBlock env later thenB) (← checkBlock env later elseB)
    | .ret =>
      checkSuccessExit env
      return none
    | .retError err =>
      unless (← read).self.canFail do
        report s!"`return error.{err}` in a function that cannot fail" "mark its return with `!`, e.g. `-> !void`"
      return none
end

def checkFn (fns : List FnDecl) (f : FnDecl) : Array Diagnostic :=
  let run : CheckM Unit := do
    checkSignature
    let owned := f.params.filter (·.isOwned)
    let env : Env := { heap := owned.foldl (fun h p => h.insert p.name (.just .live)) {} }
    match ← checkBlock env [] f.body with
    | some atEnd => checkSuccessExit atEnd
    | none       => pure ()
  (Id.run ((run.run { fns, self := f }).run #[])).2

def checkProgram (fns : List FnDecl) : Array Diagnostic :=
  fns.foldl (fun acc f => acc ++ checkFn fns f) #[]

end Quill
