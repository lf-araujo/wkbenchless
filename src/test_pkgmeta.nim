## Package metadata and load order (wkbpkgmeta).
import wkbpkgmeta
import std/strutils

proc names(ps: seq[PkgMeta]): seq[string] =
  for p in ps: result.add p.name

proc raisesWith(body: proc (); fragment: string) =
  try:
    body()
    doAssert false, "expected PkgMetaError containing: " & fragment
  except PkgMetaError as e:
    doAssert fragment in e.msg, "message `" & e.msg & "` lacks `" & fragment & "`"

block defaults:
  let m = parsePkgMeta("wkb-collab", "")
  doAssert m.name == "wkb-collab"
  doAssert m.entry == "wkb_collab.nim"
  doAssert m.kind == "native"
  doAssert m.requires.len == 0

block manifest:
  let m = parsePkgMeta("wkb-dag-ledger", """{"name": "dag", "entry": "dag_ledger.nim",
    "version": "0.1.0", "requires": ["wkb-collab"]}""")
  doAssert m.name == "dag" and m.dir == "wkb-dag-ledger"
  doAssert m.entry == "dag_ledger.nim" and m.version == "0.1.0"
  doAssert m.requires == @["wkb-collab"]

block badManifest:
  raisesWith(proc () = discard parsePkgMeta("x", "{not json"), "x/package.json")
  raisesWith(proc () = discard parsePkgMeta("x", "[1]"), "not a JSON object")
  raisesWith(proc () = discard parsePkgMeta("x", """{"requires": "y"}"""), "must be a list")
  raisesWith(proc () = discard parsePkgMeta("x", """{"name": 3}"""), "must be a string")

proc pkg(name: string; requires: seq[string] = @[]): PkgMeta =
  PkgMeta(name: name, dir: name, entry: name & ".nim", kind: "native", requires: requires)

block order:
  # dependencies first; otherwise name order
  let o = loadOrder(@[pkg("zeta"), pkg("dag", @["collab"]), pkg("collab"),
                      pkg("tracked", @["export"]), pkg("export")])
  doAssert o.names == @["collab", "dag", "export", "tracked", "zeta"], $o.names
  let chain = loadOrder(@[pkg("a", @["b"]), pkg("b", @["c"]), pkg("c")])
  doAssert chain.names == @["c", "b", "a"], $chain.names
  doAssert loadOrder(@[]).len == 0

block orderErrors:
  raisesWith(proc () = discard loadOrder(@[pkg("dag", @["collab"])]),
             "dag requires collab, which is not installed")
  raisesWith(proc () = discard loadOrder(@[pkg("a", @["b"]), pkg("b", @["a"])]),
             "requirement cycle: a -> b -> a")
  raisesWith(proc () = discard loadOrder(@[pkg("a"), pkg("a")]), "two packages named a")

block deps:
  let all = @[pkg("collab"), pkg("dag", @["collab"]), pkg("chat", @["collab"])]
  doAssert dependents(all, "collab") == @["dag", "chat"]
  doAssert dependents(all, "dag").len == 0

block compileTime:
  # the loader's macro runs these in the VM
  const o = loadOrder(@[pkg("b", @["a"]), pkg("a")]).names
  doAssert o == @["a", "b"]
  const m = parsePkgMeta("p", """{"requires": ["q"]}""").requires
  doAssert m == @["q"]

echo "pkgmeta ok"
