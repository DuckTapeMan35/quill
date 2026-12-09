namespace Quill

-- `own<Foo>`, `i64`, `keeps<x>` and `fails` are all an `EffectApp`. The syntax
-- tree gives them no meaning; each checker system claims the names it handles.
structure EffectApp where
  name : String
  args : List String := []
  deriving Repr, BEq

def eff (name : String) (args : List String := []) : EffectApp :=
  { name, args }

structure Param where
  name    : String
  effects : List EffectApp  -- bar: [own<Bar>, frees]; `&Foo` is `ref<Foo>`, `&mut Foo` is `refmut<Foo>`
  deriving Repr

inductive Arg where
  | value  (x : String)  -- f(x)
  | ref    (x : String)  -- f(&x)
  | refMut (x : String)  -- f(&mut x)
  deriving Repr, BEq

instance : Coe String Arg := ⟨.value⟩

def Arg.name : Arg → String
  | .value x | .ref x | .refMut x => x

mutual
  inductive Stmt where
    | create  (x : String) (struct : String)     -- let x = create Foo;   x gets own<Foo>
    | destroy (x : String)
    | use     (x : String)                       -- any read or write of x's fields
    | borrow  (r : String) (x : String) (exclusive : Bool)  -- let r = &x;   let r = &mut x;
    | call    (f : String) (args : List Arg) (onError : OnError)
    | letCall (x : String) (f : String) (args : List Arg) (onError : OnError)  -- let x = f(args);
    | ifElse  (thenB : List Stmt) (elseB : List Stmt)
    | ret
    | retError (err : String)                     -- return error.Err;

  inductive OnError where
    | cannotFail                    -- f(x);
    | propagate                     -- try f(x);
    | handle (handler : List Stmt)  -- f(x) catch { ... }
end

structure FnDecl where
  name    : String
  params  : List Param     := []
  returns : List EffectApp := []  -- on the returned value; empty = void, `?` adds `nullable`
  effects : List EffectApp := []  -- on the call itself: `-> [fails, io]: T`, `!` adds `fails`
  body    : List Stmt

def FnDecl.canFail (f : FnDecl) : Bool :=
  f.effects.any (·.name == "fails")

mutual
  partial def Stmt.mentions : Stmt → List String
    | .create x _ | .destroy x | .use x => [x]
    | .borrow r x _ => [r, x]
    | .call _ args onError => args.map (·.name) ++ onError.mentions
    | .letCall x _ args onError => x :: args.map (·.name) ++ onError.mentions
    | .ifElse thenB elseB => thenB.flatMap Stmt.mentions ++ elseB.flatMap Stmt.mentions
    | .ret | .retError _ => []

  partial def OnError.mentions : OnError → List String
    | .handle handler => handler.flatMap Stmt.mentions
    | _ => []
end

end Quill
