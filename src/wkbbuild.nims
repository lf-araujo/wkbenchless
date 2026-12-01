## wkbenchless build settings, shared by both layouts it is built from:
##   * a checkout: <repo>/src holds the sources (read via src/config.nims, or
##     via the root config.nims for files outside src/, e.g. extensions);
##   * a `nimble install`: nimble flattens src/ into ~/.nimble/pkgs2/<pkg>/, and
##     this file lands beside wkbenchless.nim there, so M-x rebuild can build
##     the installed package in place (src/config.nims comes along too).
## Paths are relative to the dir holding wkbenchless.nim; literal "/" joins
## (the `/` operator emits "\" under a cross target such as --os:windows).
## Included, not imported: the includer imports std/[os, strutils].
let wkbSrc = currentSourcePath().parentDir
let wkbRoot = if fileExists(wkbSrc.parentDir & "/wkbenchless.nimble"): wkbSrc.parentDir
              else: wkbSrc                  # nimble install: the package dir

## Put the sources on the module path so extensions can `import wkbcore` by name.
switch("path", wkbSrc)

## uirelays is vendored in-tree (src/vendor/uirelays) -- patched for inline
## images and so releases build with no external UI dependency. This path makes
## `import uirelays`, `import uirelays/…`, and `import widgets/…` resolve to it.
switch("path", wkbSrc & "/vendor/uirelays")

## wkb-babel (blocks, hashes, drivers, #+RESULTS): shared with Cartouche. The
## local clone in WKB_PACKAGES wins, as `nimble develop` would; a vendored
## copy (src/vendor/wkb-babel) is what a release from a fresh checkout uses.
block:
  let packages = getEnv("WKB_PACKAGES", getEnv("HOME") & "/Documents/OneDrive/Coding/wkb-packages")
  if dirExists(packages & "/wkb-babel/src"): switch("path", packages & "/wkb-babel/src")
  elif dirExists(wkbSrc & "/vendor/wkb-babel/src"): switch("path", wkbSrc & "/vendor/wkb-babel/src")

## Packages (folders in the user's extensions dir, see src/wkbextensions.nim):
## each folder and its src/ go on the module path, so a package imports its own
## modules and the packages it requires by name. Keep the dir rule in step with
## userExtensionsDir() in wkbextensions.nim.
##
## A package that needs build settings (a C library found by pkg-config, a
## define) ships a `build.nims`. It is run here with `nim e`, with
## WKB_PKG_DIR (its folder) and WKB_ROOT (this editor's root) in the
## environment, and prints one directive per line:
##   wkb-build: path <dir>        wkb-build: define <name>
##   wkb-build: passC <flag>      wkb-build: passL <flag>
##   wkb-build: env <KEY>=<value> (for tools the compile runs, e.g. pkg-config)
##   wkb-build: error <message>   (stop the build with this message)
## Other output is ignored. Only enabled packages (no leading `_`) run.
block:
  var extDir = getEnv("WKB_EXTENSIONS_DIR")
  if extDir.len == 0:
    let base =
      if defined(windows): getEnv("APPDATA")
      elif getEnv("XDG_CONFIG_HOME").len > 0: getEnv("XDG_CONFIG_HOME")
      else: getEnv("HOME") & "/.config"
    if base.len > 0: extDir = base & "/wkbenchless/extensions"
  if extDir.len > 0 and dirExists(extDir):
    # `ls`, not listDirs: listDirs skips symlinked folders, and a symlinked
    # working copy is how a package is developed in place
    for raw in gorge("ls -1 " & quoteShell(extDir) & " 2>/dev/null").splitLines:
      let leaf = raw.strip
      if leaf.len == 0 or leaf.startsWith("_") or leaf.startsWith("."): continue
      let pkg = extDir & "/" & leaf
      if not dirExists(pkg): continue
      switch("path", pkg)
      if dirExists(pkg & "/src"): switch("path", pkg & "/src")
      if fileExists(pkg & "/build.nims"):
        putEnv("WKB_PKG_DIR", pkg)
        putEnv("WKB_ROOT", wkbRoot)
        let (outp, code) = gorgeEx(quoteShell(getCurrentCompilerExe()) &
          " e --hints:off --verbosity:0 " & quoteShell(pkg & "/build.nims"))
        if code != 0:
          raise newException(OSError, leaf & "/build.nims failed:\n" & outp)
        for line in outp.splitLines:
          if not line.startsWith("wkb-build: "): continue
          let d = line["wkb-build: ".len .. ^1].strip
          let sp = d.find(' ')
          let (kind, value) = if sp < 0: (d, "") else: (d[0 ..< sp], d[sp + 1 .. ^1].strip)
          case kind
          of "path": switch("path", value)
          of "define": switch("define", value)
          of "passC": switch("passC", value)
          of "passL": switch("passL", value)
          of "env":
            let eq = value.find('=')
            if eq > 0: putEnv(value[0 ..< eq], value[eq + 1 .. ^1])
          of "error": raise newException(OSError, leaf & ": " & value)
          else: echo "wkbenchless: ", leaf, "/build.nims: unknown directive: ", d

## Linux renders on the GPU by default: FigDraw (OpenGL) drawing into a siwin
## window -- native Wayland on a Wayland session, X11 otherwise -- with text
## through pixie, so no HarfBuzz library is needed at runtime. Needs
## `nimble install figdraw siwin`, and Nim >= 2.4: 2.2.x rejects siwin's
## exception effects. With an older Nim, or `-d:wkbX11`, the build uses the CPU
## X11 + Xft driver instead (also the fallback if the GPU build misbehaves).
## macOS and Windows keep their native drivers.
when defined(linux) and not defined(wkbX11) and
     not defined(features.uirelays.figDrawWindy) and not defined(figDrawWindy):
  when (NimMajor, NimMinor) >= (2, 4):
    switch("define", "features.uirelays.figDrawSiwinGpu")
    switch("define", "figdrawTextBackend=pixie")
  else:
    echo "wkbenchless: Nim " & NimVersion & " < 2.4 -- building the CPU X11 " &
         "driver; use Nim >= 2.4 for GPU rendering (or -d:wkbX11 to silence this)"

## Matter (TextMate grammars, pure Nim) highlights R blocks; see src/wkbmatter.nim.
## `-d:wkbNoMatter` leaves SynEdit's own tokenizers.
when not defined(wkbNoMatter):
  switch("define", "wkbMatter")

## User config: ~/.config/wkbenchless/wkbconfig.nim (XDG_CONFIG_HOME, or
## %APPDATA% on Windows) is compiled in place of src/wkbconfig.nim when it exists,
## so a nimble-installed build can be configured without touching its package
## dir. M-x edit-compiled-config seeds it from the default; M-x rebuild compiles it.
## WKB_USER_CONFIG=<file> overrides the location; WKB_NO_USER_CONFIG=1 skips it
## (`nimble release` sets that, so a shared binary carries the default config).
block:
  var userCfg = getEnv("WKB_USER_CONFIG")
  if userCfg.len == 0:
    let base =
      if defined(windows): getEnv("APPDATA")
      elif getEnv("XDG_CONFIG_HOME").len > 0: getEnv("XDG_CONFIG_HOME")
      else: getEnv("HOME") & "/.config"
    if base.len > 0: userCfg = base & "/wkbenchless/wkbconfig.nim"
  if getEnv("WKB_NO_USER_CONFIG").len == 0 and userCfg.len > 0 and fileExists(userCfg):
    switch("define", "wkbUserConfig=" & userCfg)

## Interpreted config (M-x reload-config): wkbvmconfig.nim embeds Nim's VM, which
## needs the compiler sources, including their dist/ directory. That directory
## is not in Nim's git repo, so `requires "compiler"` cannot supply it. Official
## installs have it, but Homebrew's strips it, so a missing copy is fetched once
## from the matching source tarball and cached. WKB_NIM_SRC=<dir> overrides this.
## With no sources the build still succeeds: config changes then go through
## M-x rebuild. WKB_NO_VM_CONFIG=1 opts out.
block:
  proc hasCompilerSrc(dir: string): bool =
    fileExists(dir & "/compiler/nimeval.nim") and dirExists(dir & "/dist/checksums")
  if getEnv("WKB_NO_VM_CONFIG").len == 0:
    var nimSrc = getEnv("WKB_NIM_SRC")
    if nimSrc.len == 0: nimSrc = getCurrentCompilerExe().parentDir.parentDir
    if not hasCompilerSrc(nimSrc) and not defined(windows) and getEnv("WKB_NIM_SRC").len == 0:
      nimSrc = getEnv("HOME") & "/.cache/wkbenchless/nim-src/" & NimVersion
      if not hasCompilerSrc(nimSrc):
        echo "note: fetching Nim " & NimVersion & " compiler sources for the interpreted config"
        let tmp = nimSrc & ".tmp"
        discard gorgeEx("rm -rf '" & tmp & "' '" & nimSrc & "' && mkdir -p '" & tmp &
          "' && curl -fsSL -m 300 https://nim-lang.org/download/nim-" & NimVersion &
          ".tar.xz | tar -xJ -C '" & tmp & "' --strip-components=1 nim-" & NimVersion &
          "/compiler nim-" & NimVersion & "/dist && mv '" & tmp & "' '" & nimSrc & "'")
    if hasCompilerSrc(nimSrc):
      switch("path", nimSrc)
      switch("define", "wkbVmConfig")
    else:
      echo "note: no Nim compiler sources at " & nimSrc &
        "; building without the interpreted config (set WKB_NIM_SRC)"

## pixie (pure-Nim 2D graphics) is a nimble dependency ("pixie == 6.1.0" in
## wkbenchless.nimble), fetched with `nimble install` -- it was vendored only
## to be self-contained and was never edited locally. synedit's toLoadableBmp
## reads with pixie and writes a 24-bit BMP the drivers already decode (no
## ImageMagick shell-out). Nimble's pkgs dir goes on the path so plain `nim c`
## (and M-x rebuild, which does not go through nimble) still resolve pixie
## after one `nimble install`; a toolchain bundled by `nimble bundle` carries
## its own copy under toolchain/nim-pkgs (scripts/bundle-toolchain.sh).
## NB: use a literal "/" here, not the `/` os-path operator -- under a cross
## target (`--os:windows`) that operator emits the target separator ("\"), which
## is not a valid path on the Linux build host, so pixie would fail to resolve.
for pkgsDir in [getHomeDir() & ".nimble/pkgs2", getHomeDir() & ".nimble/pkgs",
                getCurrentDir() & "/toolchain/nim-pkgs"]:
  if dirExists(pkgsDir): switch("path", pkgsDir)

## GTK4/libadwaita here come from a conda-forge env (this network's Zscaler
## proxy blocks gnu.org, which brew's from-source build of these needs --
## see DESIGN.md). Their dylibs use @rpath install names, so the binary
## needs this embedded or dyld can't find them at runtime.
let condaPrefix = getEnv("CONDA_PREFIX")
if condaPrefix.len > 0:
  switch("passL", "-Wl,-rpath," & condaPrefix / "lib")
