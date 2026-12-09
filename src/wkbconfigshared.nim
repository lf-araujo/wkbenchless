## The transaction both user-config loaders share (the compiled config.nim,
## wkbnativeconfig, and the VM fallback for config.nims, wkbvmconfig): what the
## built-in defaults and packages set is the baseline; a config's requests are
## queued while it loads and only a clean load commits them, on top of a
## restored baseline -- so a deleted line really goes away and a broken config
## leaves the previous one active.

import wkbcore
import wkbpkg               # gChannels / addChannel
import std/[os, tables, strutils]

type
  Baseline = object
    ## Everything a config can change, as the compiled config left it.
    commands: OrderedTable[string, wkbcore.Command]
    keymap: Table[string, string]
    hooks: Table[string, seq[Hook]]
    remoteMethods: Table[string, string]
    extraPaths: seq[string]
    margins: Table[string, int]
    corpusRoots: seq[string]
    terminalDir, zoteroDir, agendaDir, agendaExclude: string
    remoteTimeout, latexDpi: int
    bufferTabs: bool
    channels: seq[string]
    optionRestores: seq[proc()]   ## package options (registerOption), as they were

var
  gBase: Baseline
  gLoading* = false             ## queue requests instead of applying them
  gOps*: seq[Hook]              ## requests queued by the config being loaded
  gLiveApp*: ptr App            ## the editor, while a config proc runs

proc captureBaseline*() =
  ## Snapshot everything a config can change, as the built-in defaults and
  ## packages left it. Called once, before the first config load.
  gBase = Baseline(commands: gCommands, keymap: gKeymap, hooks: gHooks,
    remoteMethods: gRemoteMethods, extraPaths: gExtraPaths,
    margins: gReadingMargins, corpusRoots: gCorpusRoots,
    terminalDir: gTerminalDir, zoteroDir: gZoteroDir, agendaDir: gAgendaDir,
    agendaExclude: gAgendaExclude,
    remoteTimeout: gRemoteLaunchTimeout, latexDpi: gLatexDpi,
    bufferTabs: gBufferTabs, channels: gChannels)
  for _, o in gOptions: gBase.optionRestores.add o.save()

proc restoreBaseline*() =
  ## Put back the snapshot, so a config is applied on a clean slate and a
  ## line deleted from it really goes away.
  gCommands = gBase.commands
  gKeymap = gBase.keymap
  gHooks = gBase.hooks
  gRemoteMethods = gBase.remoteMethods
  gExtraPaths = gBase.extraPaths
  gReadingMargins = gBase.margins
  gCorpusRoots = gBase.corpusRoots
  gTerminalDir = gBase.terminalDir
  gZoteroDir = gBase.zoteroDir
  gAgendaDir = gBase.agendaDir
  gAgendaExclude = gBase.agendaExclude
  gRemoteLaunchTimeout = gBase.remoteTimeout
  gLatexDpi = gBase.latexDpi
  gBufferTabs = gBase.bufferTabs
  gChannels = gBase.channels
  for restore in gBase.optionRestores: restore()

proc whenLoaded*(op: Hook) =
  ## Queue a request while a config loads; apply it at once from a config proc.
  {.cast(gcsafe).}:
    if gLoading: gOps.add op
    elif gLiveApp != nil: op(gLiveApp[])

proc packageOption(name: string; kind: OptionKind): bool =
  ## A setting a package registered (registerOption) with this type.
  gOptions.hasKey(name) and gOptions[name].kind == kind

proc optionSaver*(name: string): proc() =
  ## Snapshot a package option before a trial set; nil if it is not one.
  if gOptions.hasKey(name): gOptions[name].save() else: nil

proc setStringOption*(name, value: string): bool =
  ## Set a string setting (built in or registered by a package); false when
  ## no such string setting exists.
  result = true
  case name
  of "gTerminalDir": gTerminalDir = value
  of "gZoteroDir": gZoteroDir = value
  of "gAgendaDir": gAgendaDir = value
  of "gAgendaExclude": gAgendaExclude = value
  else:
    if packageOption(name, okString): gOptions[name].setStr(value)
    else: result = false

proc setIntOption*(name: string; value: int): bool =
  ## Set an integer setting; false when no such integer setting exists.
  result = true
  case name
  of "gRemoteLaunchTimeout": gRemoteLaunchTimeout = value
  of "gLatexDpi": gLatexDpi = value
  else:
    if packageOption(name, okInt): gOptions[name].setInt(value)
    else: result = false

proc setBoolOption*(name: string; value: bool): bool =
  ## Set a boolean setting; false when no such boolean setting exists.
  result = true
  case name
  of "gBufferTabs": gBufferTabs = value
  else:
    if packageOption(name, okBool): gOptions[name].setBool(value)
    else: result = false

proc applyNewExecPaths*() =
  ## addExecPath after startup: setupExecPath has already run, so extend PATH.
  let current = getEnv("PATH").split(PathSep)
  var added: seq[string]
  for dir in gExtraPaths:
    let full = if dir.startsWith("~"): expandTilde(dir) else: dir
    if full notin current and full notin added: added.add full
  if added.len > 0: putEnv("PATH", (added & current).join($PathSep))
