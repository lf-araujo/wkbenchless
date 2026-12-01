## test_cite_context -- cite-context's prose and Zotero lookups:
##   * versions of one paragraph (a backup, an edited draft, text reused in
##     another paper) show once, as the newest, with the others counted;
##   * unrelated paragraphs citing the same key stay separate;
##   * the Zotero data folder named in Zotero's own prefs.js is found.
##   nim c -r --hints:off src/test_cite_context.nim
import std/[os, strutils, times]
import wkbref

let root = getTempDir() / "wkb_test_cite_context"
removeDir(root)
createDir(root / "paper" / "backups")

const draft = "The closest prior study is Smith and colleagues, who applied the " &
  "model to initiation and progression of alcohol use in adolescent twins " &
  "and found a large shared environmental component [cite:@smith2020]."
const edited = draft.replace("[cite:@smith2020].",
  "[cite:@smith2020]. Our design extends it with a longer follow-up window.")
const other = "Unrelated finding about heritability of smoking in adult " &
  "samples, again from the same group [cite:@smith2020]."

writeFile(root / "paper" / "backups" / "paper.old.org", draft & "\n")
writeFile(root / "other.org", "* Other paper\n\n" & draft & "\n")   # reused text
writeFile(root / "paper" / "paper.org", "* Paper\n\n" & edited & "\n\n" & other & "\n")
let past = getTime() - initDuration(days = 2)
setLastModificationTime(root / "paper" / "backups" / "paper.old.org", past)
setLastModificationTime(root / "other.org", past)

gCorpusRoots = @[root]
let occs = citeProse("", "smith2020")
doAssert occs.len == 2, "edited draft + unrelated paragraph, got " & $occs.len
var main = occs[0]
for o in occs:
  if "longer follow-up" in o.para: main = o
doAssert "longer follow-up" in main.para, "the newest version is shown"
doAssert main.file.endsWith("paper.org")
doAssert main.older.len == 2, "backup and reused copy counted: " & $main.older
let txt = formatProse("smith2020", occs, root & "/")
doAssert "(+2 earlier versions:" in txt, txt
doAssert txt.count("closest prior study") == 1, "the paragraph is not repeated"
echo "drafts collapse ok"

# -- Zotero's data folder from its prefs.js -------------------------------------
let home = root / "home"
let data = root / "synced" / "Zotero"
createDir(data)
writeFile(data / "zotero.sqlite", "")
let prof = when defined(macosx): home / "Library/Application Support/Zotero/Profiles/ab.default"
           elif defined(windows): root / "appdata" / "Zotero" / "Zotero" / "Profiles" / "ab.default"
           else: home / ".zotero" / "zotero" / "ab.default"
createDir(prof)
writeFile(prof / "prefs.js",
  "user_pref(\"extensions.zotero.dataDir\", \"" & data.replace("\\", "\\\\") & "\");\n" &
  "user_pref(\"extensions.zotero.useDataDir\", true);\n")
putEnv("HOME", home)
when defined(windows): putEnv("APPDATA", root / "appdata")
delEnv("ZOTERO_DIR")
gZoteroDir = ""
doAssert zoteroDir() == data, zoteroDir()
putEnv("ZOTERO_DIR", root / "explicit")
doAssert zoteroDir() == root / "explicit", "ZOTERO_DIR still wins"
echo "zotero dir ok"

removeDir(root)
echo "ALL OK"
