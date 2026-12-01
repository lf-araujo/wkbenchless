## Org src blocks as a dependency graph. The parser, content hashes and
## dependency order live in wkb-babel (shared with Cartouche's Reproduce);
## this module adds the editor's R dependency inference.
##
## A block names itself with `#+name:` (org's affiliated keyword) and lists what
## it needs with `:depends a b ...` (our header arg; Emacs ignores unknown ones)
## or org's own `:var x=otherblock`. Each block gets a content hash over its
## language, session, header args, body AND the hashes of its dependencies, so
## editing a block makes everything downstream stale -- make-style. The hash is
## stored org-style in `#+RESULTS[<hash>]:`.

import std/[strutils, tables, osproc, os, tempfiles, sets, algorithm, sequtils]
import wkbproc                # runCmd: a missing tool is exit 127, never a crash
import wkbbabel/blocks        # the parser, hashes and order: shared with Cartouche
export blocks

# -- dependency inference (R) ---------------------------------------------------
# Static, from R's own parser: which top-level names a block assigns (not inside
# function bodies) and which free names it reads (codetools::findGlobals, both
# variables and functions). A block depends on the LATEST earlier block in the
# same session that assigns a name it reads. NSE column names (dplyr) can
# create false edges when they coincide with an assigned name; `assign()` with a
# computed name or `get()` are invisible -- the header stays editable.

const rAssignedFn* = """
lhs_name <- function(l) { while (is.call(l)) l <- l[[2]]; if (is.name(l)) as.character(l) else if (is.character(l)) l else NULL }
assigned <- function(ex) {
  out <- character()
  walk <- function(e) {
    if (!is.call(e)) return(invisible())
    fn <- if (is.name(e[[1]])) as.character(e[[1]]) else ""
    if (fn == "function") return(invisible())
    if (fn %in% c("<-", "=", "<<-") && length(e) >= 2) out <<- c(out, lhs_name(e[[2]]))
    if (fn == "assign" && length(e) >= 2 && is.character(e[[2]])) out <<- c(out, e[[2]])
    if (length(e) >= 2) for (i in 2:length(e)) tryCatch(walk(e[[i]]), error = function(err) NULL)
  }
  for (e in ex) walk(e)
  unique(out)
}
"""

const inferScript = rAssignedFn & """
used <- function(ex) {
  f <- function() NULL
  body(f) <- as.call(c(as.name("{"), as.list(ex)))
  g <- codetools::findGlobals(f, merge = FALSE)
  unique(c(g$variables, g$functions))
}
for (p in commandArgs(trailingOnly = TRUE)) {
  ex <- tryCatch(parse(p, keep.source = FALSE), error = function(e) NULL)
  if (is.null(ex)) { cat(basename(p), "\tPARSE-ERROR\t\n", sep = ""); next }
  cat(basename(p), "\t", paste(assigned(ex), collapse = ","), "\t",
      paste(used(ex), collapse = ","), "\n", sep = "")
}
"""

type SymInfo* = tuple[assigned, used: seq[string]; ok: bool]

proc rSymbols*(bodies: seq[string]; err: var string): seq[SymInfo] =
  ## Assigned/used names of each R body, via one Rscript call.
  result = newSeq[SymInfo](bodies.len)
  let dir = createTempDir("wkbdeps-", "")
  defer: removeDir(dir)
  var files: seq[string]
  for i, b in bodies:
    let f = dir / ("b" & $i & ".R")
    writeFile(f, b)
    files.add quoteShell(f)
  writeFile(dir / "infer.R", inferScript)
  let (outp, code) = runCmd("Rscript --vanilla " & quoteShell(dir / "infer.R") & " " &
                               files.join(" "))
  if code != 0:
    err = "Rscript failed: " & outp.strip()
    return
  for ln in outp.splitLines():
    let f = ln.split('\t')
    if f.len < 3 or not f[0].startsWith("b"): continue
    let i = try: parseInt(f[0][1 .. ^3]) except ValueError: -1   # "b12.R"
    if i < 0 or i >= bodies.len: continue
    if f[1] == "PARSE-ERROR": continue
    result[i] = (f[1].split(',').filterIt(it.len > 0), f[2].split(',').filterIt(it.len > 0), true)

proc inferDepends*(blocks: seq[BlockInfo]; syms: seq[SymInfo]; langs: openArray[string]): seq[seq[int]] =
  ## For each block, the indices of the earlier blocks (same language + session)
  ## that last assigned a name it reads. `syms` is indexed like `blocks`.
  result = newSeq[seq[int]](blocks.len)
  var lastDef: Table[string, int]            # session-key & "\0" & name -> block
  for i, b in blocks:
    if b.lang notin langs or not syms[i].ok: continue
    let sk = b.lang & "/" & b.session & "\0"
    var deps: seq[int]
    for s in syms[i].used:
      if lastDef.hasKey(sk & s):
        let j = lastDef[sk & s]
        if j != i and j notin deps: deps.add j
    deps.sort()
    result[i] = deps
    for s in syms[i].assigned: lastDef[sk & s] = i

proc suggestName*(b: BlockInfo; sym: SymInfo; taken: HashSet[string]): string =
  ## A readable, unique `#+name:` for an unnamed block: its first assigned
  ## symbol, else "block-<n>".
  var base = ""
  for s in sym.assigned:
    var c = ""
    for ch in s:
      c.add(if ch.isAlphaNumeric or ch in {'_', '-'}: ch else: '-')
    if c.len > 0 and c[0] != '.': base = c; break
  if base.len == 0: base = "block-" & $(b.idx + 1)
  result = base
  var n = 2
  while result in taken:
    result = base & "-" & $n
    inc n
