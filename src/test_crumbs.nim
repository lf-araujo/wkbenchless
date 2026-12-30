## test_crumbs -- the breadcrumb strip's content: folders, file, headings,
## and how it gives way when the window is narrow.
##   nim c -r --hints:off src/test_crumbs.nim
import std/[sequtils, strutils, unicode]
import wkbcrumbs

proc texts(cs: seq[Crumb]): string = cs.mapIt(it.text).join(" > ")

let p = pathCrumbs("/home/me/Documents/OneDrive/Projetos/2024-VETSA/2025-CLPM-Z-ptau217.org", "/home/me")
doAssert p.texts == "~ > D > O > P > 2024-VETSA > 2025-CLPM-Z-ptau217.org", p.texts
doAssert p[0].target == "/home/me" and p[2].target == "/home/me/Documents/OneDrive"
doAssert p[4].target == "/home/me/Documents/OneDrive/Projetos/2024-VETSA"
doAssert p[5].kind == ckFile and p[5].target.endsWith("ptau217.org")
let r = pathCrumbs("/tmp/notes/a.org", "/home/me")
doAssert r.texts == "/ > t > notes > a.org" and r[1].target == "/tmp" and r[2].target == "/tmp/notes", $r
doAssert pathCrumbs("/home/me/.config/x/c.nim", "/home/me/").texts == "~ > .c > x > c.nim"
doAssert pathCrumbs("/home/me/todo.org", "/home/me").texts == "~ > todo.org"
doAssert pathCrumbs("/home/me/Área/Ébauche/n/n.org", "/home/me").texts == "~ > Á > É > n > n.org"

doAssert headingTitle("** TODO Fix the [[file:a.org][parser]] now   :gpu:x:") == "TODO Fix the parser now"
doAssert headingTitle("### Methods") == "Methods"
doAssert headingTitle("* Time: 10:30") == "Time: 10:30"
doAssert shortenMiddle("ptau217.org") == "ptau217.org"
doAssert shortenMiddle("2025-CLPM-Z-ptau217.org") == "2025-CLPM\xE2\x80\xA6217.org", shortenMiddle("2025-CLPM-Z-ptau217.org")
doAssert shortenMiddle("2025-CLPM-Z-ptau217-final.org").endsWith(".org") and
         "\xE2\x80\xA6" in shortenMiddle("2025-CLPM-Z-ptau217-final.org")

# fitting: one unit a character, no padding
let m = proc(s: string): int = s.runeLen
var cs = p
for h in ["Methods", "Biometric models", "Cholesky decomposition"]:
  cs.add Crumb(kind: ckHeading, text: h)
let full = crumbsWidth(cs, m, 0)
doAssert fitCrumbs(cs, full, m, 0) == cs
let a = fitCrumbs(cs, full - 5, m, 0)
doAssert "\xE2\x80\xA6" in a[5].text and a.len == cs.len, a.texts          # the file name first
let b = fitCrumbs(cs, 80, m, 0)
doAssert b.texts.startsWith("~ > \xE2\x80\xA6 > 2024-VETSA > "), b.texts     # folders folded
doAssert crumbsWidth(b, m, 0) <= 80
let c = fitCrumbs(cs, 45, m, 0)
doAssert c[^1].text == "Cholesky decomposition", c.texts                    # the innermost stays whole
doAssert crumbsWidth(c, m, 0) <= 45, c.texts
echo "crumbs ok"
