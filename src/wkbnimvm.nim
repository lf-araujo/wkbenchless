## `wkbenchless nim-vm <file.nim>`: run a Nim program in Nim's VM, against the
## embedded stdlib (wkbstdlib) -- what a `nimteractive` block falls back to
## when libtcc cannot be used. Nothing to install; no C either: `importc`,
## `{.compile.}` and `dynlib` need the built-in compiler (libtcc) or a `nim`
## block. Its own process, so a block's `quit` or a runaway loop only takes
## this down, and the compiler's global state starts fresh every time.
##
## The program runs the way a .nims file does (scriptconfig's VM: `nimscript`
## and `nimconfig` defined, the os / env / file callbacks registered), so
## std/os, std/math and the rest work as far as NimScript has them. The plain
## nimeval interpreter has neither: its getEnv / fileExists quietly answer ""
## and false.
##
## The program's output goes to stdout; an error ends it with `VmErrorMarker`
## and the message, for nimsession to split off.

import compiler/[ast, modules, condsyms, options, llstream, lineinfos, vm,
                 vmdef, modulegraphs, idents, pathutils, scriptconfig, msgs,
                 pipelines]
import std/[os, strutils]
import wkbstdlib
from nimsession import VmErrorMarker

type VmBlockError = object of CatchableError

proc evalAsNims(path: string; searchPaths: openArray[string]) =
  ## nimeval's createInterpreter + evalScript, with scriptconfig's VM.
  let conf = newConfigRef()
  let cache = newIdentCache()
  let graph = newModuleGraph(cache, conf)
  connectPipelineCallbacks(graph)
  initDefines(conf.symbols)
  defineSymbol(conf.symbols, "nimscript")
  defineSymbol(conf.symbols, "nimconfig")   # system/nimscript: cmpic, ...
  for p in searchPaths:
    conf.searchPaths.add(AbsoluteDir p)
    if conf.libpath.isEmpty: conf.libpath = AbsoluteDir p
  conf.structuredErrorHook = proc(config: ConfigRef; info: TLineInfo; msg: string;
                                  sev: Severity) {.gcsafe.} =
    # speculative `compiles(...)` checks fail with output silenced: quietly
    if sev == Severity.Error and config.m.errorOutputs != {}:
      raise newException(VmBlockError, toFileLineCol(config, info) & ": " & msg)
  let m = graph.makeModule(path)
  when (NimMajor, NimMinor) >= (2, 4): incl(m, sfMainModule)   # 2.4: flags behind accessors
  else: incl(m.flags, sfMainModule)
  let idgen = idGeneratorFromModule(m)
  let vm = setupVM(m, cache, path, graph, idgen)
  vm.mode = emRepl
  graph.vm = vm
  setPipeLinePass(graph, EvalPass)
  graph.compilePipelineSystemModule()
  discard processPipelineModule(graph, m, idgen, llStreamOpen(readFile(path)))

proc runNimVm*(params: seq[string]): int =
  if params.len < 1:
    stderr.writeLine "usage: nim-vm <file.nim>"
    return 2
  let path = params[0]
  try:
    let lib = stdlibDir()
    evalAsNims(path, [lib, lib / "pure", lib / "core", lib / "pure" / "collections",
                      lib / "std", path.parentDir])
    stdout.flushFile()
    0
  except CatchableError as e:
    stdout.flushFile()
    stdout.write "\n" & VmErrorMarker & e.msg.strip & "\n"
    stdout.flushFile()
    1
