## wkbenchless config: real Nim, compiled by the editor into a cached library.
##
## Press C-c r (M-x reload-config) to apply changes in the running editor:
## sessions keep running. If this file has an error, the status bar shows it
## and the previous config stays active.
##
## Deep changes that need the editor model (App) directly go in a package:
## ~/.config/wkbenchless/extensions/<name>/ with a `proc extend*(app: var App)`.
import wkbhost
# Imports cost nothing at startup when the editor compiles this file (libtcc or
# `nim` available). Without either it runs in a VM that recompiles every import
# at each start (std/strutils alone adds ~4 s), so keep imports few.

# Key bindings.
# bindkey("C-c d", "insert-date")

# Remote session methods, for org `:dir` headers.
# defineRemoteMethod("gpu", "env SHELL=/bin/sh qsub -I -q gpu -l ncpus=8")

# Settings.
# setOpt("gRemoteLaunchTimeout", 600)
# setOpt("gBufferTabs", true)
# setOpt("gClaudeCmd", "claude --continue || claude")   # with the claude package

# A command is an exported proc, registered by name.
proc showFileName*() =
  status("editing " & currentFile())
defcommand("show-file-name", "Show the current file's name", "showFileName")

proc insertDate*() =
  insertText(formatNow("yyyy-MM-dd"))
defcommand("insert-today", "Insert today's date", "insertDate")
