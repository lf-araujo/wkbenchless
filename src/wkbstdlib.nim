## Nim's standard library, embedded in the binary as source, and unpacked to the
## cache directory on first use: the in-process compiler (wkbnimc) and the VM
## fallback (wkbvmconfig) compile a config against it, so no Nim installation
## is needed. Includes the C headers the generated code needs (nimbase.h).

import std/[os, strutils, hashes, compilesettings]

const nimLibRoot = querySetting(libPath)   ## the stdlib this editor is built with

proc collectStdlib(): seq[tuple[rel, text: string]] {.compileTime.} =
  ## (path relative to lib/, contents): the lib root's .nim/.h files and the
  ## subtrees a config can reach.
  for kind, f in walkDir(nimLibRoot):
    # stdlib.nimble too: it makes these modules package `stdlib`, which is how
    # the VM finds its native helpers (vmops: stdlib.math.sqrt, stdlib.os...)
    if kind == pcFile and (f.endsWith(".nim") or f.endsWith(".h") or
                           f.endsWith(".nimble")):
      result.add (f.extractFilename, staticRead(f))
  for sub in ["system", "core", "pure", "std", "posix", "windows", "wrappers"]:
    if dirExists(nimLibRoot / sub):
      for f in walkDirRec(nimLibRoot / sub):
        if f.endsWith(".nim") or f.endsWith(".h"):
          result.add (f[nimLibRoot.len + 1 .. ^1].replace('\\', '/'), staticRead(f))

const embeddedLib = collectStdlib()
const libStamp* = NimVersion & "-" & toHex(hash(embeddedLib.len) !& hash(embeddedLib[^1].text), 8)

proc stdlibDir*(): string =
  ## The unpacked lib/ directory (created on first use; the stamp changes with
  ## the Nim version this editor was built with).
  let root = getCacheDir() / "wkbenchless" / ("stdlib-" & libStamp)
  result = root / "lib"
  if fileExists(root / ".complete"): return
  for (rel, text) in embeddedLib:
    let dest = result / rel
    createDir(dest.parentDir)
    writeFile(dest, text)
  writeFile(root / ".complete", libStamp)
