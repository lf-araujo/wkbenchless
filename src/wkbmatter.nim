## wkbmatter -- Matter (TextMate grammars, pure Nim) as SynEdit's code styler.
##
## On by default (config.nims); `-d:wkbNoMatter` leaves it out. It only adds
## entries to an editor's `markdownLangs`, so a code block in a language with no
## grammar here, and every build without the flag, keeps SynEdit's own
## tokenizers.
##
## Built-in grammars (src/vendor/grammars, MIT, see its README): R, Python,
## Julia, bash and Nim. More, with no rebuild: any `.tmLanguage.json` or
## `.tmLanguage` (plist) file in ~/.config/wkbenchless/grammars/ -- read once at
## startup, named by its file types, its name and its scope's last part; one
## there replaces a built-in grammar for the same name. All grammars share one
## registry, so a grammar that embeds another (Julia's sql"" strings, Nim's
## emit blocks) finds it when it is there and leaves that text plain when not.

import std/[os, strutils, tables, json]
import matter/[engine, rawgrammar]
import widgets/synedit
import widgets/theme

type
  CachedLine = object
    before, after: StateStack
    runs: seq[StyleRun]
  LangGrammar = object
    scope: string               ## the grammar's scopeName
    raw: string                 ## its source, parsed on first use
    file: string                ## for error messages and the plist/JSON choice

const
  MaxCachedLines = 100_000      ## per language: a bigger cache starts over
  builtIn = [
    ("r.tmLanguage.json", "source.r", staticRead("vendor/grammars/r.tmLanguage.json"),
     @["r"]),
    ("python.tmLanguage.json", "source.python",
     staticRead("vendor/grammars/python.tmLanguage.json"),
     @["python", "py", "python3", "ipython"]),
    ("julia.tmLanguage.json", "source.julia",
     staticRead("vendor/grammars/julia.tmLanguage.json"), @["julia", "jl"]),
    ("shell.tmLanguage.json", "source.shell",
     staticRead("vendor/grammars/shell.tmLanguage.json"),
     @["bash", "sh", "shell", "zsh"]),
    ("nim.tmLanguage.json", "source.nim",
     staticRead("vendor/grammars/nim.tmLanguage.json"),
     @["nim", "nims", "nimteractive"])]

var
  langs: Table[string, LangGrammar]       ## block language (lowercase) -> grammar
  registry: Registry                      ## every grammar, so they can embed each other
  compiled: Table[string, Grammar]        ## scope -> compiled grammar
  caches: Table[string, Table[string, seq[CachedLine]]]   ## scope -> line cache
  ready = false

proc userGrammarDir*(): string =
  ## Where extra grammars go: ~/.config/wkbenchless/grammars (XDG_CONFIG_HOME,
  ## %APPDATA% on Windows).
  getConfigDir() / "wkbenchless" / "grammars"

proc namesOf(raw, file, scope: string): seq[string] =
  ## The block languages a user grammar answers to: its file types, its name
  ## and the last part of its scope (source.stan -> stan).
  result.add scope.split('.')[^1].toLowerAscii
  if file.toLowerAscii.endsWith(".json"):
    try:
      let j = parseJson(raw)
      for ft in j{"fileTypes"}.getElems: result.add ft.getStr.toLowerAscii.strip(chars = {'.'})
      if j{"name"}.getStr.len > 0: result.add j{"name"}.getStr.toLowerAscii
    except CatchableError: discard
  else:                                   # plist: take the scope's name only
    discard

proc register(names: openArray[string]; g: LangGrammar) =
  for n in names:
    if n.len > 0: langs[n] = g

proc setup() =
  ## Register the built-in grammars, then the user's (which win on a clash).
  ## Only the raw text is kept: parsing and compiling wait for first use.
  if ready: return
  ready = true
  registry = newRegistry()
  for (file, scope, text, names) in builtIn:
    register(names, LangGrammar(scope: scope, raw: text, file: file))
  let dir = userGrammarDir()
  if dirExists(dir):
    for kind, path in walkDir(dir):
      let low = path.toLowerAscii
      if kind in {pcFile, pcLinkToFile} and
         (low.endsWith(".tmlanguage.json") or low.endsWith(".tmlanguage")):
        try:
          let text = readFile(path)
          let scope = parseRawGrammar(text, path).scopeName
          if scope.len > 0:
            register(namesOf(text, path, scope),
                     LangGrammar(scope: scope, raw: text, file: path))
        except CatchableError:
          discard                         # a bad file is skipped, not fatal

proc grammarFor(g: LangGrammar): Grammar =
  ## Compile on first use. Every known grammar joins the registry first, so a
  ## grammar can include another; an include of one that is missing resolves to
  ## nothing in Matter and leaves that span unstyled.
  if g.scope in compiled: return compiled[g.scope]
  if compiled.len == 0:
    var added: seq[string]
    for _, lg in langs:
      if lg.scope notin added:
        added.add lg.scope
        try: registry.addGrammar(parseRawGrammar(lg.raw, lg.file))
        except CatchableError: discard
  result = registry.loadGrammar(g.scope)
  compiled[g.scope] = result

proc classOf(scopes: seq[string]): TokenClass =
  ## The innermost scope that means something to the theme. Comments and strings
  ## win from any depth: the `#` and the quotes are punctuation inside them.
  for s in scopes:
    if s.startsWith("comment"): return TokenClass.Comment
    if s.startsWith("string"): return TokenClass.StringLit
  for i in countdown(scopes.high, 0):
    let s = scopes[i]
    if s.startsWith("constant.numeric"): return TokenClass.DecNumber
    if s.startsWith("keyword.operator"): return TokenClass.Operator
    if s.startsWith("keyword") or s.startsWith("storage.type.function") or
       s.startsWith("storage.type") or s.startsWith("storage.modifier") or
       s.startsWith("constant.language"): return TokenClass.Keyword
    if s.startsWith("entity.name.function") or s.startsWith("support.function"):
      return TokenClass.Command
    if s.startsWith("punctuation"): return TokenClass.Punctuation
  TokenClass.None

proc tokenized(g: Grammar; line: string; state: StateStack): CachedLine =
  let r = g.tokenizeLine(line, state)
  result = CachedLine(before: state, after: r.ruleStack)
  for t in r.tokens:
    if t.endIndex > t.startIndex:
      result.runs.add StyleRun(first: t.startIndex, last: t.endIndex - 1,
                              tc: classOf(t.scopes))

proc lookup(cache: var Table[string, seq[CachedLine]]; g: Grammar; line: string;
            state: StateStack): CachedLine =
  ## A line's tokens depend only on its text and the state it starts in, so a
  ## document re-styled after one keystroke tokenizes only what really changed.
  ## One cache per grammar: the same text styles differently in each language.
  let hits = addr cache.mgetOrPut(line, @[])
  for c in hits[]:
    if c.before == state: return c
  result = tokenized(g, line, state)
  hits[].add result

proc styleWith(lg: LangGrammar; code: string; runs: var seq[StyleRun]) =
  let g = try: grammarFor(lg) except CatchableError: nil
  if g == nil: return                     # a grammar Matter cannot compile: plain
  let cache = addr caches.mgetOrPut(lg.scope, initTable[string, seq[CachedLine]]())
  if cache[].len > MaxCachedLines: cache[].clear()
  var state: StateStack = nil
  var offset = 0
  for line in code.split('\n'):
    try:
      let c = lookup(cache[], g, line, state)
      state = c.after
      for r in c.runs:
        runs.add StyleRun(first: r.first + offset, last: r.last + offset, tc: r.tc)
    except MatterError:
      discard                            # this line stays unstyled
    offset += line.len + 1

proc matterLanguages*(): seq[string] =
  ## The block languages Matter styles (built-in and from the grammars folder).
  setup()
  for name in langs.keys: result.add name

proc stylerFor(lg: LangGrammar): proc (code: string; runs: var seq[StyleRun]) =
  ## One closure per language. (Closures made directly in install's loop would
  ## share the loop's variables, so every language would style with the last.)
  result = proc (code: string; runs: var seq[StyleRun]) = styleWith(lg, code, runs)

proc install*(s: var SynEdit) =
  ## Style every known language's code blocks in this editor with Matter.
  setup()
  for name, lg in langs:
    s.markdownLangs[name] = stylerFor(lg)
