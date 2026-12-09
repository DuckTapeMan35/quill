import Quill

open Quill

def mentions (haystack needle : String) : Bool :=
  (haystack.splitOn needle).length > 1

def runTest (t : Test) : IO Bool := do
  let diagnostics := (checkProgram t.program).map toString
  let pass := match t.expect with
    | none        => diagnostics.isEmpty
    | some needle => diagnostics.any (mentions · needle)
  IO.println s!"{if pass then "PASS" else "FAIL"}  {t.name}"
  if !pass then
    IO.println s!"  expected: {t.expect.getD "no errors"}"
  for d in diagnostics do
    IO.println d
  IO.println ""
  return pass

def main : IO UInt32 := do
  let mut failed := 0
  for t in tests do
    unless ← runTest t do
      failed := failed + 1
  IO.println s!"{tests.length - failed}/{tests.length} passed"
  return if failed == 0 then 0 else 1
