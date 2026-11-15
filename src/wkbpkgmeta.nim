## Package metadata: what a package folder declares, and the load order that
## follows from it. Pure code with no I/O beyond what the caller passes in, so
## the same procs run at compile time (the extension loader's macro, in the
## Nim VM) and at runtime (the package manager, the tests).
##
## A package is a folder in the extensions dir:
##   <dir>/package.json   optional: {"name", "version", "description",
##                        "kind": "native", "entry", "requires": [names]}
##   <dir>/<entry>        the module with `proc extend*(app: var App)`;
##                        default `<dir>.nim`, with `-` in the dir name read
##                        as `_` (wkb-collab -> wkb_collab.nim)
## Without package.json the folder is a package named after the folder, with
## no requirements.

import std/[json, strutils, algorithm]

type
  PkgMeta* = object
    name*: string          ## the name other packages require it by
    dir*: string           ## folder name in the extensions dir
    entry*: string         ## entry module file, relative to the folder
    version*: string
    description*: string
    kind*: string          ## "native" (compiled in); "script" is reserved
    requires*: seq[string]

  PkgMetaError* = object of ValueError

proc defaultEntry*(dir: string): string =
  ## `wkb-collab` -> `wkb_collab.nim`: a module name must be a Nim identifier.
  dir.replace('-', '_') & ".nim"

proc parsePkgMeta*(dir, manifest: string): PkgMeta =
  ## Read a package's metadata from its package.json text ("" = no file).
  ## Raises PkgMetaError on malformed JSON or wrongly typed fields.
  result = PkgMeta(name: dir, dir: dir, entry: defaultEntry(dir), kind: "native")
  if manifest.strip.len == 0: return
  let j = try: parseJson(manifest)
          except JsonParsingError, ValueError:
            raise newException(PkgMetaError, dir & "/package.json: " &
                               getCurrentExceptionMsg())
  if j.kind != JObject:
    raise newException(PkgMetaError, dir & "/package.json: not a JSON object")
  proc str(key: string; into: var string) =
    if j.hasKey(key):
      if j[key].kind != JString:
        raise newException(PkgMetaError, dir & "/package.json: \"" & key &
                           "\" must be a string")
      into = j[key].getStr
  str("name", result.name)
  str("entry", result.entry)
  str("version", result.version)
  str("description", result.description)
  str("kind", result.kind)
  if j.hasKey("requires"):
    if j["requires"].kind != JArray:
      raise newException(PkgMetaError, dir & "/package.json: \"requires\" must be a list")
    for r in j["requires"]:
      if r.kind != JString:
        raise newException(PkgMetaError, dir & "/package.json: \"requires\" holds names")
      result.requires.add r.getStr

proc loadOrder*(pkgs: seq[PkgMeta]): seq[PkgMeta] =
  ## Order packages so each comes after everything it requires (a stable
  ## topological sort: ties keep name order). Raises PkgMetaError on a
  ## missing requirement, a duplicate name, or a cycle.
  var byName: seq[PkgMeta] = pkgs
  byName.sort(proc (a, b: PkgMeta): int = cmp(a.name, b.name))
  for i in 1 ..< byName.len:
    if byName[i].name == byName[i - 1].name:
      raise newException(PkgMetaError, "two packages named " & byName[i].name &
        " (" & byName[i - 1].dir & ", " & byName[i].dir & ")")
  proc find(name: string): int =
    for i, p in byName:
      if p.name == name: return i
    -1
  for p in byName:
    for r in p.requires:
      if find(r) < 0:
        raise newException(PkgMetaError, p.name & " requires " & r &
                           ", which is not installed")
  # depth-first, marking 0 = new, 1 = on the current path, 2 = placed
  var mark = newSeq[int](byName.len)
  var order: seq[PkgMeta]
  proc visit(i: int; path: seq[string]) =
    if mark[i] == 2: return
    if mark[i] == 1:
      raise newException(PkgMetaError, "requirement cycle: " &
                         (path & byName[i].name).join(" -> "))
    mark[i] = 1
    for r in byName[i].requires:
      visit(find(r), path & byName[i].name)
    mark[i] = 2
    order.add byName[i]
  for i in 0 ..< byName.len: visit(i, @[])
  order

proc dependents*(pkgs: seq[PkgMeta]; name: string): seq[string] =
  ## Names of the packages that require `name` directly.
  for p in pkgs:
    if name in p.requires: result.add p.name
