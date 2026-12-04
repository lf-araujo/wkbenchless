## The menu bar's model, shared by the platforms (see wkbmenubar).

type
  MenuEntry* = object
    label*: string            ## "-" for a separator
    cmd*: string              ## the command it runs ("" for a menu)
    keys*: seq[string]        ## its key chord(s), shown next to the label
    children*: seq[MenuEntry] ## a menu's items

proc chordParts*(chord: string): seq[string] =
  ## A single Emacs-style chord ("C-S-s", "M-x") as dbusmenu's shortcut
  ## parts (["Control", "Shift", "s"]); empty for a sequence ("C-x C-s"),
  ## which a menu cannot show as a shortcut.
  if chord.len == 0 or ' ' in chord: return
  var rest = chord
  while rest.len > 2 and rest[1] == '-':
    case rest[0]
    of 'C': result.add "Control"
    of 'M': result.add "Alt"
    of 'S': result.add "Shift"
    of 's': result.add "Super"
    else: return @[]
    rest = rest[2 .. ^1]
  result.add rest
