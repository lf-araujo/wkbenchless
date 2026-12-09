## wkbenchless host API for the compiled config (config.nim). The editor writes
## this file as `wkbhost.nim` beside its cache of the compiled config, so a
## config's `import wkbhost` finds it; the same names as the interpreted
## config's API (src/wkbhost.nim), so one config works either way.
##
## The config is compiled to a shared library (--app:lib --noMain). The editor
## loads it, hands it a table of C functions (wkbConfigSetApi), then runs its
## top-level code (NimMain): every call below goes through that table. Only
## plain C values cross -- strings as cstrings, copied on each side -- so the
## library and the editor never share Nim memory. Commands and hooks are
## registered by number and run through wkbConfigCall, which catches errors.
##
## Every import is compiled with the config: it costs time only when the config
## changes, not at each start.

import std/macros
from wkbdoc import docOf     # a command's help: its proc's ## comment

type
  Fn = proc() {.nimcall.}
  HostApi = object
    ## The order and types must match HostApi in wkbnativeconfig.nim.
    bindkey: proc(chord, command: cstring) {.cdecl.}
    unbindkey: proc(chord: cstring) {.cdecl.}
    defcommand: proc(name, label, doc: cstring; id: cint) {.cdecl.}
    addHook: proc(event: cstring; id: cint) {.cdecl.}
    defineRemoteMethod: proc(name, loginCmd: cstring) {.cdecl.}
    addExecPath: proc(dir: cstring) {.cdecl.}
    setReadingMargin: proc(ext: cstring; px: cint) {.cdecl.}
    addCorpusRoot: proc(dir: cstring) {.cdecl.}
    applyTheme: proc(name: cstring) {.cdecl.}
    addChannel: proc(url: cstring) {.cdecl.}
    setStringOpt: proc(name, value: cstring) {.cdecl.}
    setIntOpt: proc(name: cstring; value: int64) {.cdecl.}
    setBoolOpt: proc(name: cstring; value: cint) {.cdecl.}
    status: proc(msg: cstring) {.cdecl.}
    insertText: proc(text: cstring) {.cdecl.}
    runCommand: proc(name: cstring) {.cdecl.}
    currentFile: proc(): cstring {.cdecl.}
    envVar: proc(name: cstring): cstring {.cdecl.}
    formatNow: proc(format: cstring): cstring {.cdecl.}

var
  api: ptr HostApi
  procs: seq[Fn]          ## commands and hooks, by the number the editor holds
  lastError: string

proc wkbConfigSetApi(p: pointer) {.exportc, dynlib, cdecl.} =
  ## Called by the editor before NimMain, so the top-level code can register.
  api = cast[ptr HostApi](p)

proc wkbConfigCall(id: cint): cstring {.exportc, dynlib, cdecl.} =
  ## Run a command or hook; nil when it went well, else the error message.
  ## Catches Exception, Defects included, on purpose: this is a C boundary,
  ## and nothing may unwind into the editor's frames -- a config bug such as
  ## an IndexDefect is reported in the status bar instead.
  lastError = ""
  try:
    procs[id]()
  except Exception as e:
    lastError = (if e.msg.len > 0: e.msg else: $e.name)
  if lastError.len == 0: nil else: lastError.cstring

proc register(fn: Fn): cint =
  procs.add fn
  cint(procs.high)

proc str(c: cstring): string = (if c == nil: "" else: $c)

# -- applied when the config loads -------------------------------------------
proc bindkey*(chord, command: string) = api.bindkey(chord, command)
  ## Bind a chord ("C-c d", "M-x") to a command name.
proc unbindkey*(chord: string) = api.unbindkey(chord)
  ## Remove a binding, including a built-in one.
proc registerConfigCommand*(name, label: string; fn: proc() {.nimcall.}; doc = "") =
  ## Register a palette command that runs `fn`, with its documentation.
  api.defcommand(name, label, doc, register(fn))
macro defcommand*(name, label: string; fn: typed): untyped =
  ## Register a palette command that runs `fn` (a proc with no arguments); the
  ## `##` comment at the top of `fn` is its help (M-x, C-h on it). `fn` may
  ## also be the proc's name as a string, the interpreted config's spelling.
  if fn.kind in {nnkStrLit .. nnkTripleStrLit}:
    return newCall(ident("defcommand"), name, label, ident(fn.strVal))
  newCall(bindSym("registerConfigCommand"), name, label, fn, newLit(docOf(fn)))
proc addHook*(event: string; fn: proc() {.nimcall.}) =
  ## Run `fn` at an editor event ("startup", "after-babel", ...). "startup"
  ## fires once per launch, so a reload does not run it again.
  api.addHook(event, register(fn))
macro addHook*(event: string; procName: static[string]): untyped =
  newCall(bindSym("addHook", brOpen), event, ident(procName))
proc defineRemoteMethod*(name, loginCmd: string) = api.defineRemoteMethod(name, loginCmd)
  ## A TRAMP-style method for `:dir "/ssh:host|NAME:user@host:/path"`.
proc addExecPath*(dir: string) = api.addExecPath(dir)
  ## Prepend a directory to PATH for sessions and terminals (~ expanded).
proc setReadingMargin*(ext: string; px: int) = api.setReadingMargin(ext, cint(px))
  ## Side margin in pixels for files with this extension (no dot).
proc addCorpusRoot*(dir: string) = api.addCorpusRoot(dir)
  ## A folder of manuscripts to index for citation context.
proc applyTheme*(name: string) = api.applyTheme(name)
  ## Switch to a registered theme by name.
proc addChannel*(url: string) = api.addChannel(url)
  ## A package channel: a git repo (or local folder) with a channel.json.
proc setOpt*(name: string; value: string) = api.setStringOpt(name, value)
  ## String settings: gTerminalDir, gZoteroDir, gAgendaDir (the
  ## agenda's project folder), gAgendaExclude (folders it skips, e.g.
  ## "vendor node_modules"), and any a package registers.
proc setOpt*(name: string; value: int) = api.setIntOpt(name, int64(value))
  ## Integer settings: gRemoteLaunchTimeout, gLatexDpi.
proc setOpt*(name: string; value: bool) = api.setBoolOpt(name, cint(ord(value)))
  ## Boolean settings: gBufferTabs, and any a package registers.

# -- editor operations, for commands and hooks -------------------------------
proc status*(msg: string) = api.status(msg)
  ## Show a message in the status bar.
proc insertText*(text: string) = api.insertText(text)
  ## Insert text at the cursor.
proc runCommand*(name: string) = api.runCommand(name)
  ## Run any M-x command by name.
proc currentFile*(): string = str(api.currentFile())
  ## The path of the current buffer ("" for a scratch buffer).
proc envVar*(name: string): string = str(api.envVar(name))
  ## An environment variable ("" if unset).
proc formatNow*(format: string): string = str(api.formatNow(format))
  ## The current local time, as in std/times.format: formatNow("yyyy-MM-dd").
