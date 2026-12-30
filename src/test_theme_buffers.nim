## test_theme_buffers -- every buffer takes the active theme whole, the
## src-block shading included: files opened later and info buffers (*agenda*,
## *help*) drew their code blocks on the default dark band in a light theme.
##   nim c -r --hints:off src/test_theme_buffers.nim
import std/os
let root = getTempDir() / ("wkb-theme-test-" & $getCurrentProcessId())
putEnv("XDG_CACHE_HOME", root / "cache")
import wkbcore

var light: Base16
for i in 0 .. 15: light[i] = rgb(0xf4f1ea)
light[5] = rgb(0x222222)
registerTheme(base16Theme("light-test", light))
var app = App()
app.ed = createSynEdit(Font(0))
applyThemeByName(app, "light-test")
let want = app.theme.srcBlockBg
doAssert app.ed.srcBlockBg == want

createDir(root)
writeFile(root / "a.org", "#+begin_src R\nx\n#+end_src\n")
openFile(app, root / "a.org")
doAssert app.filePath == root / "a.org", app.msg
doAssert app.ed.srcBlockBg == want, "a file opened later: " & $app.ed.srcBlockBg & " vs " & $want

showInfoBuffer(app, "help", "#+begin_src R\nx\n#+end_src\n")
doAssert app.ed.srcBlockBg == want, "an info buffer: " & $app.ed.srcBlockBg
removeDir(root)
echo "theme buffers ok"
