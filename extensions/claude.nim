## claude -- Claude Code in the bottom panel (becomes the wkb-claude package).
##
## M-x claude (C-c a) opens `claude` in an agent tab of the bottom panel. Two
## extras ride along, each switchable from config.nims:
##   * diff-on-edit hooks (gClaudeDiffHooks): a `--settings` file whose
##     Pre/PostToolUse hooks run `<editor> edit-diff pre|post`, so Claude's file
##     edits open in this editor's diff pane;
##   * the wkb-view mod (gClaudeMod): formulas and PNGs drawn as pictures in
##     Claude's replies, loaded with --plugin-dir when claude is new enough.
## Settings: setOpt("gClaudeCmd", "claude"), setOpt("gClaudeDiffHooks", false),
## setOpt("gClaudeMod", false).

import wkbcore
import wkbproc                 # runCmd
import std/[os, strutils, tables]

var
  gClaudeCmd* = "claude --continue || claude"
    ## the command M-x claude runs: a shell command, so `||` falls back to a
    ## fresh chat when there is no conversation to continue
  gClaudeDiffHooks* = true     ## inject the diff-on-edit --settings hooks
  gClaudeMod* = true           ## load the wkb-view mod via --plugin-dir

proc claudeSettingsPath*(): string = getCacheDir() / "wkbenchless" / "claude-settings.json"

proc writeClaudeSettings*(): bool =
  ## Write a `--settings` JSON whose Pre/PostToolUse hooks pop Claude's file
  ## edits into THIS editor's diff pane by shelling `<self> edit-diff pre|post`.
  ## Targeting is via the WKB_CTL_* env this instance exports, so the diff lands
  ## in the launching editor. The self path is single-quoted for the shell and
  ## JSON-escaped for the file (posix-focused).
  let selfEsc = getAppFilename().multiReplace(("\\", "\\\\"), ("\"", "\\\""))
  let pre  = "'" & selfEsc & "' edit-diff pre"
  let post = "'" & selfEsc & "' edit-diff post"
  let js =
    "{\"hooks\":{" &
    "\"PreToolUse\":[{\"matcher\":\"Edit|Write|MultiEdit\",\"hooks\":[" &
      "{\"type\":\"command\",\"command\":\"" & pre & "\",\"timeout\":8}]}]," &
    "\"PostToolUse\":[{\"matcher\":\"Edit|Write|MultiEdit\",\"hooks\":[" &
      "{\"type\":\"command\",\"command\":\"" & post & "\",\"async\":true,\"timeout\":12}]}]" &
    "}}"
  try:
    createDir(claudeSettingsPath().parentDir)
    writeFile(claudeSettingsPath(), js)
    result = true
  except CatchableError: result = false

proc withClaudeFlag*(cmd, flag: string): string =
  ## Insert `flag` (already shell-quoted) after each leading `claude` in the
  ## (possibly `||`-joined) launch command, leaving the rest of each segment
  ## intact.
  var parts: seq[string]
  for seg in cmd.split("||"):
    var s = seg.strip()
    if s.startsWith("claude"):
      s = "claude " & flag & s[len("claude") .. ^1]
    parts.add s
  parts.join(" || ")

proc withClaudeSettings*(cmd, settingsPath: string): string =
  ## Insert `--settings <path>` after each leading `claude` in the launch command.
  withClaudeFlag(cmd, "--settings " & quoteShell(settingsPath))

# -- the wkb-view Claude Code mod (claude-mod/wkb-view) ------------------------
# Embedded so a release binary carries it: formulas and PNGs drawn as images in
# Claude's replies, and edit diffs left to this editor's diff pane. Literal "/"
# joins, as in wkbdesktop: the `/` operator emits "\" under a cross target.
const
  wkbSrcFile = currentSourcePath()
  # extensions/claude.nim -> <repo>/claude-mod/wkb-view/ (in the wkb-claude
  # package: the mod ships in the package beside this file).
  claudeModSrc = wkbSrcFile[0 ..< wkbSrcFile.rfind({'/', '\\'})] & "/../claude-mod/wkb-view/"
  # Without the mod's files the build carries none (claude starts without it).
  claudeModFiles: seq[(string, string)] =
    when fileExists(claudeModSrc & ".claude-plugin/plugin.json"): @[
      (".claude-plugin/plugin.json", staticRead(claudeModSrc & ".claude-plugin/plugin.json")),
      ("hooks/hooks.json", staticRead(claudeModSrc & "hooks/hooks.json")),
      ("hooks/register.tsx", staticRead(claudeModSrc & "hooks/register.tsx")),
      ("types/index.d.ts", staticRead(claudeModSrc & "types/index.d.ts")),
      ("README.md", staticRead(claudeModSrc & "README.md"))]
    else: @[]
  claudeModMinVersion = (2, 1, 287)   ## Claude Code's first build with mods

proc claudeModDir*(): string = getCacheDir() / "wkbenchless" / "claude-mod" / "wkb-view"

proc writeClaudeMod*(): string =
  ## Write the embedded mod to claudeModDir() and return it ("" on failure).
  ## Unchanged files are left alone: Claude Code reloads a --plugin-dir mod
  ## whenever its files change.
  let dir = claudeModDir()
  try:
    for (rel, body) in claudeModFiles:
      let path = dir / rel
      createDir(path.parentDir)
      if not fileExists(path) or readFile(path) != body:
        writeFile(path, body)
    result = dir
  except CatchableError: result = ""

var gClaudeVersion: (int, int, int) = (-1, 0, 0)   ## cached `claude --version`

proc claudeSupportsMods*(): bool =
  ## Whether the claude on PATH is new enough to load a --plugin-dir mod.
  if gClaudeVersion[0] < 0:
    gClaudeVersion = (0, 0, 0)
    let (o, c) = runCmd("claude --version")
    if c == 0:
      let v = o.strip().split({' ', '\n'})[0].split('.')
      if v.len >= 3:
        try: gClaudeVersion = (parseInt(v[0]), parseInt(v[1]), parseInt(v[2]))
        except ValueError: discard
  gClaudeVersion >= claudeModMinVersion

proc extend*(app: var App) =
  registerOption("gClaudeCmd", gClaudeCmd)
  registerOption("gClaudeDiffHooks", gClaudeDiffHooks)
  registerOption("gClaudeMod", gClaudeMod)
  defcommand("claude", "Open claude in the bottom panel (continues last chat)",
             proc(app: var App) =
               var cmd = gClaudeCmd
               # Only inject --settings if the hooks file was actually written,
               # so a failed write can never break the claude launch.
               if gClaudeDiffHooks and writeClaudeSettings():
                 cmd = withClaudeSettings(cmd, claudeSettingsPath())
               # The wkb-view mod: formulas/PNGs as pictures, diffs left to
               # this editor. Skipped for a claude too old to load mods.
               if gClaudeMod and claudeModFiles.len > 0 and claudeSupportsMods():
                 let modDir = writeClaudeMod()
                 if modDir.len > 0:
                   cmd = withClaudeFlag(cmd, "--plugin-dir " & quoteShell(modDir))
               openTerminal(app, cmd, kind = tkAgent))
  if "C-c a" notin gKeymap: bindkey("C-c a", "claude")   # unless the config took it
