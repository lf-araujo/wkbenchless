## warmnim -- the warm Nim compiler for nimteractive sessions (Stage 1 of
## docs/warm-nim-session.org). A long-lived process holding one compiler graph:
## a session's imports are analysed once, and every later program (the
## session's replay, a new file each time) is analysed alone, as a NEW main
## module -- nothing of an earlier main's symbols, mangled names or hooks is
## reused. Codegen runs fresh for every build: each imported module's C is
## generated again from its kept top-level statements (no re-analysis), and
## unchanged C files keep their objects, so a block costs its own analysis
## plus the C compiler -- not the size of its imports.
##
## Not part of the editor: nimsession builds this file on demand (warmnimbuild)
## against the Nim the session compiles with, from a copy of that Nim's own
## compiler sources with one patch (pipelines.nim keeps each module's analysed
## top-level statements), so the compiler always matches the session's Nim.
##
##   warmnim [nim options...]          then, one request per line on stdin:
##   BUILD <source.nim> <output>       compile it; the compiler's messages,
##                                     then "@@WARMNIM OK" or "@@WARMNIM ERR"
##   QUIT
##
## After an error in a request's own module the graph is still good and the
## host goes on; an error in a module it imported for the first time leaves
## that module half-analysed, so the host replies "@@WARMNIM ERR RESTART" and
## exits (the session starts a fresh one).

import std/[os, parseopt, strutils, tables]
import compiler/[options, commands, msgs, condsyms, idents, modulegraphs, lineinfos,
                 cmdlinehelper, pathutils, pipelines, extccomp, cgen, cgendata, ast]

const
  okLine = "@@WARMNIM OK"
  errLine = "@@WARMNIM ERR"

proc processCmdLine(pass: TCmdLinePass, cmd: string; config: ConfigRef) =
  ## nim.nim's, minus the extras: options, then (here) no project file.
  var p = parseopt.initOptParser(cmd)
  var argsCount = 0
  while true:
    parseopt.next(p)
    case p.kind
    of cmdEnd: break
    of cmdLongOption, cmdShortOption: processSwitch(pass, p, config)
    of cmdArgument:
      if processArgument(pass, p, argsCount, config): break

type Host = object
  graph: ModuleGraph
  conf: ConfigRef
  built: bool                 ## a first (cold) build went through
  closedOrder: seq[PSym]      ## imported modules, in codegen's closing (init) order
  external: CfileList         ## {.compile.} files the imports brought in
  mains: seq[int]             ## module positions of every program built so far
  mainSyms: seq[PSym]         ## ... and their modules
  renamed: int                ## sources compiled under a fresh name (seen before)
  idgenSnap: Table[int, IdGenerator]
    ## each imported module's id generator as it was when first kept: every
    ## replay starts from a copy, so the symbols codegen makes (rttiDestroy_u0,
    ## hooks...) get the same names each build and unchanged C stays unchanged

proc compileMain(h: var Host; idx: FileIndex; output: string): bool =
  ## Analyse `idx` as the main module (its new imports too) and build `output`.
  let conf = h.conf
  conf.projectMainIdx = idx
  conf.outFile = RelativeFile(output.extractFilename)
  conf.outDir = AbsoluteDir(output.parentDir)
  setPipeLinePass(h.graph, CgenPass)
  compilePipelineProject(h.graph, idx)
  if conf.errorCounter > 0: return false
  # code that belongs to an EARLIER program's module -- a generic instance or
  # its hooks, made while analysing it and reused from the instance caches --
  # lands in a codegen module created on demand: write those too
  let g = BModuleList(h.graph.backend)
  for m in g.mods:
    if m != nil and m notin g.modulesClosed:
      g.modulesClosed.add m
  cgenWriteModules(h.graph.backend, conf)
  for c in h.external:                      # carried over: the imports are not re-analysed
    var found = false
    for x in conf.toCompile:
      if x.cname == c.cname: found = true
    if not found: conf.toCompile.add c
  if getEnv("WKB_WARMNIM_LOG").len > 0:      # what the C compiler gets this time
    var fresh: seq[string]
    for c in conf.toCompile:
      if CfileFlag.Cached notin c.flags: fresh.add c.cname.string.extractFilename
    echo "warmnim: C to compile: ", fresh.len, " of ", conf.toCompile.len, ": ", fresh.join(" ")
  extccomp.callCCompiler(conf)
  result = conf.errorCounter == 0

proc noteBuilt(h: var Host; idx: FileIndex) =
  ## After a good build: the order to replay imports in, and what they compile.
  h.mains.add idx.int
  for m in BModuleList(h.graph.backend).modulesClosed:
    if m.module.position == idx.int:
      h.mainSyms.add m.module
      excl m.module.flagsImpl, sfMainModule   # from now on an earlier program, not THE main
  h.closedOrder.setLen 0
  for m in BModuleList(h.graph.backend).modulesClosed:
    if m.module.position notin h.mains:
      h.closedOrder.add m.module
      let pos = m.module.position
      if pos notin h.idgenSnap and keptIdgen.hasKey(pos):
        var snap = new IdGenerator
        snap[] = keptIdgen[pos][]
        h.idgenSnap[pos] = snap
  for c in h.conf.toCompile:
    if CfileFlag.External in c.flags:
      var found = false
      for x in h.external:
        if x.cname == c.cname: found = true
      if not found: h.external.add c

proc build(h: var Host; source, output: string): tuple[ok, restart: bool] =
  let conf = h.conf
  var source = source
  if h.built and h.graph.getModule(fileInfoIdx(conf, AbsoluteFile source)) != nil:
    # a path compiled before (a new session numbering its blocks from 1 again):
    # it is a module the graph already holds, so this program gets a new name
    inc h.renamed
    let fresh = source.changeFileExt("") & "_w" & $h.renamed & ".nim"
    copyFile(source, fresh)
    source = fresh
  let idx = fileInfoIdx(conf, AbsoluteFile source)
  conf.errorCounter = 0
  if not h.built:
    conf.projectFull = AbsoluteFile source
    conf.projectPath = AbsoluteDir source.parentDir
    conf.projectName = source.splitFile.name
    if not compileMain(h, idx, output): return (false, true)   # no graph to keep
    h.built = true
    noteBuilt(h, idx)
    return (true, false)
  # warm: a fresh codegen state, the imports' code generated again from what
  # was kept, then the new program analysed alone
  h.graph.backend = nil
  h.graph.globalDestructors.setLen 0
  conf.toCompile.setLen 0
  for module in h.closedOrder:
    var ig = new IdGenerator
    ig[] = h.idgenSnap.getOrDefault(module.position, keptIdgen[module.position])[]
    let bm = BModule(setupCgen(h.graph, module, ig))
    for n in keptTopLevel.getOrDefault(module.position): genTopLevelStmt(bm, copyTree(n))
    let fin = keptFinal.getOrDefault(module.position)
    finalCodegenActions(h.graph, bm, (if fin == nil: newNode(nkStmtList) else: copyTree(fin)))
  # an earlier program's module owns what was made while analysing it --
  # generic instances and their hooks, reused from the caches by later
  # programs: an empty codegen module for each receives what is demanded of it
  # (its own top-level code is not run again)
  for module in h.mainSyms:
    discard setupCgen(h.graph, module, idGeneratorForBackend(module))
  if compileMain(h, idx, output):
    noteBuilt(h, idx)
    return (true, false)
  # an error: harmless if only the program itself is at fault; a module it
  # imported for the first time may be half-analysed -- start afresh
  var newImports = false
  if h.graph.backend != nil:
    for m in BModuleList(h.graph.backend).modulesClosed:
      if m.module.position != idx.int and m.module notin h.closedOrder: newImports = true
  (false, newImports)

when isMainModule:
  keepTopLevel = true
  let cache = newIdentCache()
  let conf = newConfigRef()
  let self = NimProg(supportsStdinFile: false, processCmdLine: processCmdLine)
  self.initDefinesProg(conf, "nim_compiler")
  var args: seq[string]
  for a in commandLineParams(): args.add quoteShell(a)
  # only `c`: a config script that runs "the current compiler" (`nim e` for a
  # package's build.nims) must not start another warmnim, which would load
  # the same config and start another...
  if commandLineParams().len == 0 or commandLineParams()[0] != "c":
    stderr.writeLine "warmnim: only `c` (the warm compiler of a nimteractive session)"
    quit 2
  self.processCmdLine(passCmd1, args.join(" "), conf)
  conf.projectPath = AbsoluteDir getCurrentDir()   # the sources' folder (the client starts us there)
  var graph = newModuleGraph(cache, conf)
  if not self.loadConfigsAndProcessCmdLine(cache, conf, graph):
    echo errLine, " RESTART config"
    quit 1
  if conf.selectedGC == gcUnselected: initOrcDefines(conf)
  conf.globalOptions.excl optSpawnCodegen       # in this process: the point of it
  conf.errorMax = high(int)     # an error is reported, not the end of the process (as nimsuggest)
  extccomp.initVars(conf)
  var h = Host(graph: graph, conf: conf)
  echo "@@WARMNIM READY"
  flushFile(stdout)
  for line in stdin.lines:
    let parts = line.strip.split(' ')
    if parts.len == 0 or parts[0] == "QUIT": break
    if parts[0] != "BUILD" or parts.len < 3:
      echo errLine, " bad request: ", line
      flushFile(stdout)
      continue
    let (ok, restart) = try: h.build(parts[1], parts[2])
                        except CatchableError as e:
                          echo "warmnim: ", e.msg
                          (false, true)
    echo (if ok: okLine elif restart: errLine & " RESTART" else: errLine)
    flushFile(stdout)
    if restart: quit 1
