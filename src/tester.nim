## Central test runner: builds and runs every self-contained test in
## src/test_*.nim, then every installed package's tests/test_*.nim, and
## reports a PASS/FAIL line per test.
## Exits non-zero if any test fails, so `nimble test` works in CI.
##
##   nim c -r --hints:off -o:build/tester src/tester.nim
##
## Package tests: each enabled package in the extensions dir (WKB_EXTENSIONS_DIR,
## else ~/.config/wkbenchless/extensions) with a tests/ folder. A test is built
## through a wrapper in build/ that includes it, so it gets the editor's build
## settings (config.nims) and the packages' module paths, like the editor,
## plus the package's own src/ on the path and the package dir as the working
## dir -- what a test's `nim c -r --path:src tests/test_x.nim` header expects.
## WKB_TEST_PACKAGES=0 skips them.
##
## Not run here (needs arguments or an external host):
##   test_highlight_perf  -- takes a .org file path
##   test_tmux_remote    -- needs an authenticated ssh master
##   test_async_session   -- needs R on PATH (run by hand when R matters)
import std/[os, osproc, strutils, terminal, algorithm]

const skipped = ["test_highlight_perf", "test_tmux_remote", "test_async_session",
                 "tester"]

proc testSource(wrapper: string): string =
  ## A package test's own text (its wrapper is `include "<file>"`).
  let w = readFile(wrapper)
  let q1 = w.find('"')
  let q2 = w.rfind('"')
  if q1 >= 0 and q2 > q1: (try: readFile(w[q1 + 1 ..< q2]) except IOError: "") else: w

proc main() =
  var tests: seq[tuple[name, src, pkg: string]]   # pkg: "" for core tests
  var core: seq[string]
  for t in walkFiles(getAppDir() / "../src/test_*.nim"):
    let name = t.splitFile.name
    if name notin skipped: core.add name
  core.sort()
  for name in core: tests.add (name, getAppDir() / "../src" / (name & ".nim"), "")

  if getEnv("WKB_TEST_PACKAGES") != "0":
    let extDir = if getEnv("WKB_EXTENSIONS_DIR").len > 0: getEnv("WKB_EXTENSIONS_DIR")
                 else: getConfigDir() / "wkbenchless" / "extensions"
    var pkgTests: seq[tuple[name, src, pkg: string]]
    if dirExists(extDir):
      for kind, pkg in walkDir(extDir):
        let leaf = pkg.lastPathPart
        if kind notin {pcDir, pcLinkToDir} or leaf.startsWith("_") or leaf.startsWith("."):
          continue
        for t in walkFiles(pkg / "tests" / "test_*.nim"):
          let wrapperName = "pkgtest_" & leaf.replace('-', '_') & "_" & t.splitFile.name
          writeFile(getAppDir() / (wrapperName & ".nim"),
                    "include " & escape(t) & "\n")
          pkgTests.add (leaf & "/" & t.splitFile.name, getAppDir() / (wrapperName & ".nim"), pkg)
    pkgTests.sort(proc (a, b: tuple[name, src, pkg: string]): int = cmp(a.name, b.name))
    tests.add pkgTests

  var names: seq[string]
  for t in tests: names.add t.name
  var failed: seq[string]
  for i, (name, src, pkg) in tests:
    styledWriteLine stdout, styleBright, "[$#/$#] " % [$(i + 1), $names.len],
      resetStyle, name, " ... ", fgYellow, "building", resetStyle
    flushFile stdout
    let exe = getAppDir() / src.splitFile.name
    var paths = ""
    if pkg.len > 0:
      # the package's src/ and root, plus any --path:<dir> its header comment
      # documents (e.g. wkb-org-tracked's `--path:core`), relative to the package
      var dirs = @[pkg / "src", pkg]
      for line in testSource(src).splitLines:
        if not line.startsWith("##"): continue
        for tok in line.splitWhitespace:
          if tok.startsWith("--path:") and tok.len > 7: dirs.add pkg / tok[7 .. ^1]
      for d in dirs:
        if dirExists(d) and (" --path:" & quoteShell(d)) notin paths:
          paths.add " --path:" & quoteShell(d)
    let (outp, code) = execCmdEx("nim c --hints:off" & paths & " -o:" & exe & " " &
                                 quoteShell(src), options = {poStdErrToStdOut})
    if code != 0:
      failed.add name
      echo outp
      styledWriteLine stdout, fgRed, "FAIL (build)", resetStyle
      continue
    let (runOut, rcode) = execCmdEx(exe, options = {poStdErrToStdOut},
                                    workingDir = (if pkg.len > 0: pkg else: ""))
    if rcode != 0:
      failed.add name
      echo runOut
      styledWriteLine stdout, fgRed, "FAIL", resetStyle
    else:
      styledWriteLine stdout, fgGreen, "PASS", resetStyle

  echo ""
  if failed.len == 0:
    styledWriteLine stdout, fgGreen, "all ", $names.len, " tests passed", resetStyle
  else:
    styledWriteLine stdout, fgRed, $failed.len, "/", $names.len,
      " tests failed: ", failed.join(", "), resetStyle
    quit 1

main()
