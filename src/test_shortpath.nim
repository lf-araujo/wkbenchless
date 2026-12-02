## test_shortpath -- the status bar's file location, fish/nicy style.
##   nim c -r --hints:off src/test_shortpath.nim
import wkbcore

block home_relative:
  doAssert shortPath("/home/me/Documents/OneDrive/Coding/wkbenchless/README.org", "/home/me") ==
    "~/D/O/C/wkbenchless/README.org"
  doAssert shortPath("/home/me/Documents/OneDrive/Coding/wkbenchless/src/x.nim", "/home/me/") ==
    "~/D/O/C/w/src/x.nim"
block dot_folders_keep_their_dot:
  doAssert shortPath("/home/me/.config/wkbenchless/config.nim", "/home/me") ==
    "~/.c/wkbenchless/config.nim"
block outside_home:
  doAssert shortPath("/tmp/notes/a.org", "/home/me") == "/t/notes/a.org"
  doAssert shortPath("/var/lib/x/y/z.txt", "/home/me") == "/v/l/x/y/z.txt"
block file_in_home:
  doAssert shortPath("/home/me/todo.org", "/home/me") == "~/todo.org"
block unicode_first_letter:
  doAssert shortPath("/home/me/Área/Ébauche/notas/n.org", "/home/me") == "~/Á/É/notas/n.org"
block windows_separators:
  doAssert shortPath("C:\\Users\\me\\Docs\\Proj\\a.org", "C:\\Users\\me") == "~/D/Proj/a.org"
block empty:
  doAssert shortPath("", "/home/me") == ""
echo "shortpath ok"
