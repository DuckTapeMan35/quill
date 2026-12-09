namespace Quill

inductive Heap where
  | live
  | freed
  | moved
  deriving Repr, BEq

-- Every state a value might be in at one program point: after an `if` that
-- frees `x` in one branch only, `x` is {Live, Freed}.
structure HeapSet where
  live  : Bool := false
  freed : Bool := false
  moved : Bool := false
  deriving Repr, BEq

namespace HeapSet

def just : Heap → HeapSet
  | .live  => { live := true }
  | .freed => { freed := true }
  | .moved => { moved := true }

def union (a b : HeapSet) : HeapSet :=
  { live  := a.live  || b.live
    freed := a.freed || b.freed
    moved := a.moved || b.moved }

def isExactly (s : HeapSet) (h : Heap) : Bool :=
  s == just h

instance : ToString HeapSet where
  toString s :=
    let names := (if s.live then ["Live"] else [])
              ++ (if s.freed then ["Freed"] else [])
              ++ (if s.moved then ["Moved"] else [])
    "{" ++ ", ".intercalate names ++ "}"

end HeapSet

#guard (HeapSet.just .live).isExactly .live
#guard !((HeapSet.just .live).union (HeapSet.just .freed)).isExactly .live
#guard (HeapSet.just .freed).union (HeapSet.just .freed) == HeapSet.just .freed
#guard toString ((HeapSet.just .live).union (HeapSet.just .freed)) == "{Live, Freed}"

end Quill
