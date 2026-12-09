## test_nim_engines -- the built-in Nim of `nimteractive` blocks: the editor's
## compiler + libtcc (`nim-build`), and Nim's VM where libtcc is missing
## (`nim-vm`). This binary answers those subcommands itself, as the editor
## does, so the session's child processes run the real code.
##   nim c -r --hints:off src/test_nim_engines.nim
## The libtcc part is skipped where none is found (WKB_LIBTCC, beside the
## binary, ~/.local/lib, the system's).

import std/[os, strutils, json]
import nimsession

when defined(wkbNimc): import wkbnimc
when defined(wkbVmConfig): import wkbnimvm

let params = commandLineParams()
when defined(wkbNimc):
  if params.len > 0 and params[0] == "nim-build":
    quit(runConfigBuild(params[1 .. ^1], session = true))
when defined(wkbVmConfig):
  if params.len > 0 and params[0] == "nim-vm":
    quit(runNimVm(params[1 .. ^1]))

var fails = 0
template check(name: string; cond: bool) =
  if cond: echo "ok   ", name
  else: echo "FAIL ", name; inc fails

when not (defined(wkbNimc) and defined(wkbVmConfig)):
  echo "test_nim_engines: built without the Nim compiler sources -- skipped"
  quit(0)

block c_flags:
  # what {.passC.} / {.passL.} leave in Nim's build file reaches tcc
  let build = %*{
    "compile": [["a.c", "gcc -c -w -fPIC -DMAGIC=42 -I/opt/inc -I /opt/two -O2 -o a.o a.c"],
                ["b.c", "gcc -c -w -DMAGIC=42 -UNDEBUG -o b.o b.c"]],
    "linkcmd": "gcc -shared -o x.so a.o b.o -pthread -lz -L/opt/lib -lm -Wl,-rpath,/x -ldl"}
  let f = cFlags(build)
  check "compile flags: -D / -U / -I, once each",
    f.compile == @["-DMAGIC=42", "-I/opt/inc", "-I/opt/two", "-UNDEBUG"]
  check "library folders", f.libDirs == @["/opt/lib"]
  check "libraries", f.libs == @["z", "m", "dl"]

proc run(s: Session; code: string): string =
  let (o, e) = s.evalBlock(code)
  if e.len > 0: "ERR " & e else: o.strip

proc session(key: string): Session =
  gEngine = enBuiltin
  result = newSession()
  result.key = cacheKey(@[key])

block builtin_with_libtcc:
  if not loadTcc():
    echo "skip libtcc: none found"
  else:
    let s = session("test-tcc")
    check "a block runs", s.run("import std/math\nlet x = sqrt(16.0)\necho x") == "4.0"
    check "the session keeps its values", s.run("echo x * 2") == "8.0"
    check "no notice: libtcc was used", takeNotice() == ""
    check "C through a header",
      s.run("proc strlen(c: cstring): csize_t {.importc, header: \"<string.h>\".}\n" &
            "echo strlen(\"hello\")") == "5"
    check "a compile error is reported", "undeclared identifier" in s.run("echo nope")
    check "a runtime error is reported", "index 5 not in" in s.run("let q = @[1]\necho q[5]")

block vm_fallback:
  putEnv("WKB_NO_TCC", "1")
  let s = session("test-vm")
  check "a block runs in the VM", s.run("import std/[math, strutils]\n" &
    "let y = sqrt(9.0)\necho \"y=\", y, \" \", \"ab\".toUpperAscii") == "y=3.0 AB"
  check "the VM says so once", "Nim's VM" in takeNotice()
  check "and not again", takeNotice() == ""
  check "the session keeps its values", s.run("echo y + 1") == "4.0"
  check "std/os works as in NimScript", s.run("import std/os\necho dirExists(\"/\") or dirExists(\"C:\\\\\")") == "true"
  check "C is refused, clearly", "importc" in s.run(
    "proc strlen(c: cstring): csize_t {.importc, header: \"<string.h>\".}\necho strlen(\"x\")")
  check "a runtime error is reported", "index 5 not in" in s.run("let q = @[1]\necho q[5]")
  # a :cache block's values, saved by one session and loaded by the next
  let k = "wkbtest" & $getCurrentProcessId()
  check "a :cache block runs and saves",
    s.run(cacheDirective & k & " run\nlet saved = 6 * 7\necho saved") == "42"
  let s2 = session("test-vm")
  discard s2.run(cacheDirective & k & "\nlet saved = 6 * 7\necho saved")
  check "a new session loads its values", s2.run("echo saved") == "42"
  delEnv("WKB_NO_TCC")

if fails > 0:
  echo "test_nim_engines: ", fails, " FAILED"
  quit(1)
echo "test_nim_engines: all assertions passed"
