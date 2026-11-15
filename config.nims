## Builds of files outside src/ (extensions, scripts) take the same settings
## as the editor; src/config.nims applies them to everything under src/, so
## they are not applied twice there. See src/wkbbuild.nims.
import std/[os, strutils]
if not projectDir().startsWith(thisDir() & "/src"):
  include "src/wkbbuild.nims"
