## The menu bar on macOS: the editor's menus in the system menu bar, after
## the app menu (wkbmacmenu.m). Items carry no key equivalents -- the
## editor's own bindings keep the keys.

import std/strutils
import wkbmenumodel

{.compile("wkbmacmenu.m", "-fobjc-arc").}
{.passL: "-framework Cocoa".}

proc wkbMacMenuSet(spec: cstring) {.importc, cdecl.}
proc wkbMacMenuPoll(): cint {.importc, cdecl.}

var
  cmds: seq[string]     # an item's tag: its index here
  lastSpec: string

proc specOf(menus: seq[MenuEntry]): (string, seq[string]) =
  var lines: seq[string]
  var tags: seq[string]
  for m in menus:
    lines.add "0\t0\t" & m.label.replace("\t", " ")
    for it in m.children:
      lines.add "1\t" & $tags.len & "\t" & it.label.replace("\t", " ")
      tags.add it.cmd
  (lines.join("\n"), tags)

proc macMenuUpdate*(menus: seq[MenuEntry]) =
  let (spec, tags) = specOf(menus)
  if spec == lastSpec: return
  lastSpec = spec
  cmds = tags
  wkbMacMenuSet(spec.cstring)

proc macMenuStart*(menus: seq[MenuEntry]): bool =
  macMenuUpdate(menus)
  true

proc macMenuActive*(): bool = true   ## the system menu bar always shows them

proc macMenuClicks*(): seq[string] =
  ## The commands chosen since the last call (installs the menus when the
  ## menu bar is ready).
  while true:
    let tag = wkbMacMenuPoll()
    if tag < 0: break
    if tag < cmds.len and cmds[tag].len > 0: result.add cmds[tag]
