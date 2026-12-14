## wkbdelegate -- `wkbenchless ctl delegate`: a front agent (3code on a free
## model) hands the hard part of a task to `claude -p`, inside limits the
## editor sets. See docs/agenda-agents.org.
##
##   wkbenchless ctl delegate [--model M] [--turns N] [--budget USD]
##                            [--check CMD] [--resume ID] < brief.md
##
## The editor queues the run in the `delegate` bash session (visible in the
## panel) and the client waits for it, like `ctl sh`. The job ends with
## `wkbenchless delegate-report`, which turns Claude's JSON into a short
## report -- the only thing the front agent reads back -- and appends a line
## to the cost ledger (<cache>/wkbenchless/delegate/ledger.tsv).
##
## No turn or dollar cap unless one is asked for (`--turns`, `--budget`, an
## item's :BUDGET:): delegation always runs on the subscription (the API key
## variables are cleared), where a cap only cuts work short. Claude may only
## read, edit, and run the `--check` command.

import std/[json, os, osproc, strutils, times, sequtils]

const
  DefaultModel* = "sonnet"
  DefaultTurns* = 0              ## 0 = no cap (the subscription)
  DefaultBudget* = 0.0           ## dollars per call; 0 = no cap
  ReportResultLines* = 40        ## Claude's final text, shortened to this
  BaseTools* = ["Read", "Glob", "Grep", "Edit", "Write"]
  ClaudeBillingEnv* = ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]
    ## cleared for every delegation: either would bill the API instead of
    ## using the subscription login
  BriefPrompt* = "You were handed a brief by another agent. Work from it: " &
    "read only the files it names unless that proves impossible, and say so " &
    "if it does. Do not commit. End with a short summary of what you changed " &
    "and whether the brief's DONE WHEN check passes."

type
  DelegateOpts* = object
    dir*: string                 ## where Claude runs (the caller's directory)
    model*: string
    turns*: int
    budget*: float
    check*: string               ## the command Claude may run ("" = none)
    resume*: string              ## a Claude session id to continue

proc validModel(m: string): bool =
  ## An alias (haiku / sonnet / opus) or a full model id: letters, digits,
  ## '-', '.', '_' only.
  m.len > 0 and m.len <= 64 and m.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '-', '.', '_'})

proc validSession(s: string): bool =
  s.len > 0 and s.len <= 64 and s.allCharsInSet({'a'..'f', 'A'..'F', '0'..'9', '-'})

proc checkUsable*(c: string): bool =
  ## A check delegate accepts: one command line, no ')'.  The agenda marks the
  ## others and dispatch drops them, by this one rule.
  c.len > 0 and '\n' notin c and ')' notin c

proc parseDelegateArgs*(dir: string; args: seq[string]; o: var DelegateOpts): string =
  ## Fill `o` from the verb's arguments; "" on success, else the error.
  o = DelegateOpts(dir: dir, model: DefaultModel, turns: DefaultTurns,
                   budget: DefaultBudget)
  if dir.len == 0 or not dir.isAbsolute: return "delegate: no working directory"
  var i = 0
  proc value(i: var int; flag: string; v: var string): string =
    if i + 1 >= args.len or args[i + 1].len == 0: return "delegate: " & flag & " needs a value"
    inc i
    v = args[i]
    ""
  while i < args.len:
    let a = args[i]
    var v = ""
    case a
    of "": discard
    of "--model":
      let e = value(i, a, v)
      if e.len > 0: return e
      if not validModel(v): return "delegate: bad model: " & v
      o.model = v
    of "--turns":
      let e = value(i, a, v)
      if e.len > 0: return e
      try: o.turns = parseInt(v) except ValueError: return "delegate: --turns takes a number"
      if o.turns < 1: return "delegate: --turns must be at least 1"
    of "--budget":
      let e = value(i, a, v)
      if e.len > 0: return e
      try: o.budget = parseFloat(v.strip(chars = {'$', ' '}))
      except ValueError: return "delegate: --budget takes dollars, e.g. 0.50"
      if o.budget <= 0: return "delegate: --budget must be above 0"
    of "--check":
      let e = value(i, a, v)
      if e.len > 0: return e
      if not checkUsable(v): return "delegate: --check must be one command line without ')'"
      o.check = v.strip()
    of "--resume":
      let e = value(i, a, v)
      if e.len > 0: return e
      if not validSession(v): return "delegate: bad session id: " & v
      o.resume = v
    else:
      return "delegate: unknown option " & a
    inc i
  ""

proc allowedTools*(o: DelegateOpts): seq[string] =
  result = @BaseTools
  if o.check.len > 0: result.add "Bash(" & o.check & ")"

proc claudeArgs*(o: DelegateOpts): seq[string] =
  ## `claude` arguments for one delegation (the brief goes on stdin).
  result = @["-p", "--output-format", "json", "--model", o.model]
  if o.turns > 0: result.add ["--max-turns", $o.turns]
  if o.budget > 0: result.add ["--max-budget-usd", formatFloat(o.budget, ffDecimal, 2)]
  result.add ["--permission-mode", "acceptEdits",
               "--append-system-prompt", BriefPrompt]
  if o.resume.len > 0: result.add ["--resume", o.resume]
  result.add "--allowedTools"            # variadic: last, so nothing follows it
  result.add allowedTools(o)

proc shq*(s: string): string =
  "'" & s.replace("'", "'\\''") & "'"

# -- the sandbox ----------------------------------------------------------------
# Agents (3code, and Claude for a delegation) run inside `3code sandbox
# restrict` (Landlock, through sandwall): they may write only to their
# folder (the worktree), its git dir, /tmp and their own state, and read
# only the system, the repository, the toolchains and what the project's
# .sandbox adds -- not the rest of the home folder, whose keys a free
# model's provider should never see. The network stays open: the models
# and `wkbenchless ctl delegate` need it.

const
  SandboxWritable* = ["/tmp", "/var/tmp"]
  SandboxReadOnly* = ["~/.choosenim", "~/.nimble", "~/.gitconfig", "~/.config/git",
                      "~/.cache/wkbenchless"]
  PolicyFile* = ".sandbox"          ## the project's additions, 3code's words
  WorktreeMirrorDirs* = ["deps", "nimbledeps", "node_modules"]
    ## untracked dependency folders: a worktree gets one link per entry
    ## (its own folder, so build caches inside stay in the worktree)
  WorktreeCopyFiles* = ["nim.cfg"]  ## untracked build settings, copied

type SandboxPaths* = object
  rw*, ro*: seq[string]

proc repoPolicy*(root, workdir: string): SandboxPaths =
  ## The project's .sandbox (at the repository root), in 3code's words:
  ## `allow PATH` writable, `readonly PATH` read-only; ~ is the home folder,
  ## ./ the agent's folder. Hosts (a bare word) and `deny` are 3code's own.
  let p = root / PolicyFile
  if not fileExists(p): return
  for raw in readFile(p).splitLines:
    let line = raw.strip()
    if line.len == 0 or line.startsWith("#"): continue
    let parts = line.splitWhitespace(maxsplit = 1)
    if parts.len < 2: continue
    var path = parts[1].strip()
    if path.startsWith("~"): path = expandTilde(path)
    elif path == "." or path.startsWith("./"): path = workdir / path.substr(min(2, path.len))
    elif not path.startsWith("/"): continue
    case parts[0]
    of "allow": result.rw.add path.strip(leading = false, chars = {'/'})
    of "readonly": result.ro.add path.strip(leading = false, chars = {'/'})
    else: discard

proc realPath(p: string): string =
  try: expandFilename(p) except OSError: p

proc agentSandbox*(threecode, root, workdir: string; tools: seq[string];
                   ownRw, ownRo: seq[string]): string =
  ## The `3code sandbox restrict ... --` prefix for an agent in `workdir`
  ## (a worktree of `root`). `tools`: the programs it runs (read-only, by
  ## their real paths); `ownRw` / `ownRo`: the agent's own state. The
  ## worktree's git dir is the shell's $gd (set by the script).
  let pol = repoPolicy(root, workdir)
  var rw = @[workdir] & @SandboxWritable & ownRw & pol.rw
  var ro = @[root] & ownRo & pol.ro
  for t in tools: ro.add realPath(t)
  for p in SandboxReadOnly: ro.add expandTilde(p)
  result = shq(threecode) & " sandbox restrict"
  for p in rw: result.add " " & shq(p)
  result.add " \"$gd\" --ro"
  for p in ro: result.add " " & shq(p)
  result.add " --"

proc gitDirLine*(dir: string): string =
  ## Sets $gd to `dir`'s git dir (a worktree's lives under the main repo),
  ## for the sandbox's writable list; a path that exists nowhere otherwise.
  "gd=$(git -C " & shq(dir) & " rev-parse --absolute-git-dir 2>/dev/null) || gd=/nonexistent"

proc mirrorScript*(root, worktree: string): string =
  ## Bash that gives a new worktree what an untracked build needs: one link
  ## per entry of each untracked dependency folder, the untracked build
  ## settings copied. Idempotent: what the worktree has is left alone.
  for d in WorktreeMirrorDirs:
    result.add "  if [ -d " & shq(root / d) & " ] && [ ! -e " & shq(worktree / d) & " ] &&" &
      " ! git -C " & shq(root) & " ls-files --error-unmatch " & shq(d) & " >/dev/null 2>&1; then\n" &
      "    mkdir " & shq(worktree / d) & " && for e in " & shq(root / d) & "/*; do ln -s \"$e\" " &
      shq(worktree / d) & "/; done\n  fi\n"
  for f in WorktreeCopyFiles:
    result.add "  if [ -f " & shq(root / f) & " ] && [ ! -e " & shq(worktree / f) & " ] &&" &
      " ! git -C " & shq(root) & " ls-files --error-unmatch " & shq(f) & " >/dev/null 2>&1; then\n" &
      "    cp " & shq(root / f) & " " & shq(worktree / f) & "\n  fi\n"

proc delegateScript*(self, claude: string; o: DelegateOpts;
                     brief, outPath, errPath: string; sandbox = ""): string =
  ## The bash the `delegate` session runs: Claude in `o.dir` (inside
  ## `sandbox`, an `agentSandbox` prefix), then the report.
  var cmd = (if sandbox.len > 0: sandbox & " " else: "") & shq(claude)
  for a in claudeArgs(o): cmd.add " " & shq(a)
  # A subshell: the session's own shell keeps its directory and environment,
  # and survives. Without an API key or token in the environment, Claude Code
  # uses the claude.ai login -- the subscription -- never per-token billing.
  "( unset " & ClaudeBillingEnv.join(" ") & "; cd " & shq(o.dir) & " && " &
    (if sandbox.len > 0: gitDirLine(o.dir) & "; " else: "") & cmd &
    " < " & shq(brief) & " > " & shq(outPath) &
    " 2> " & shq(errPath) & "; " &
    shq(self) & " delegate-report " & shq(outPath) & " " & shq(errPath) & " " &
    shq(o.dir) & " " & shq(o.model) & " " & shq(formatFloat(o.budget, ffDecimal, 2)) & " )"

# -- the report -------------------------------------------------------------

proc shorten*(s: string; maxLines: int): string =
  let ls = s.strip().splitLines()
  if ls.len <= maxLines: return ls.join("\n")
  ls[0 ..< maxLines].join("\n") & "\n... (" & $(ls.len - maxLines) & " more lines)"

proc indent2(s: string): string =
  for i, ln in s.splitLines.toSeq:
    if i > 0: result.add "\n"
    result.add "  " & ln

type DelegateOutcome* = object
  status*: string                ## ok | failed (<why>)
  session*: string
  cost*: float
  turns*: int
  text*: string                  ## Claude's result, or the error output

proc readOutcome*(output, errText: string): DelegateOutcome =
  ## Claude's `--output-format json` result (or its absence) -> the outcome.
  var j: JsonNode
  try: j = parseJson(output)
  except CatchableError: j = nil
  if j.isNil or j.kind != JObject:
    let why = if output.strip().len == 0: "no output" else: "unreadable output"
    return DelegateOutcome(status: "failed (" & why & ")",
                           text: shorten(errText & "\n" & output, 15))
  result.session = j{"session_id"}.getStr("")
  result.cost = j{"total_cost_usd"}.getFloat(0.0)
  result.turns = j{"num_turns"}.getInt(0)
  result.text = j{"result"}.getStr("")
  let subtype = j{"subtype"}.getStr("")
  let denied = j{"permission_denials"}
  if j{"is_error"}.getBool(false) or (subtype.len > 0 and subtype != "success"):
    result.status = "failed (" & (if subtype.len > 0: subtype else: "error") & ")"
    if result.text.len == 0: result.text = shorten(errText, 15)
  else:
    result.status = "ok"
  if not denied.isNil and denied.kind == JArray and denied.len > 0:
    var names: seq[string]
    for d in denied: names.add d{"tool_name"}.getStr("?")
    result.status.add "; denied: " & names.join(", ")

proc formatReport*(o: DelegateOutcome; budget: float; changed: string): string =
  result = "delegate: " & o.status & "\n"
  if o.session.len > 0: result.add "session:  " & o.session & "\n"
  result.add "cost:     $" & formatFloat(o.cost, ffDecimal, 2) &
             (if budget > 0: " of $" & formatFloat(budget, ffDecimal, 2) else: "") &
             "   turns: " & $o.turns & "\n"
  result.add "changed:" & (if changed.strip().len == 0: "  (nothing)\n"
                           else: "\n" & indent2(changed.strip(chars = Newlines)) & "\n")
  if o.text.strip().len > 0:
    result.add "result:\n" & indent2(shorten(o.text, ReportResultLines)) & "\n"

proc changedFiles(dir: string): string =
  ## `git status --short` in the run's directory ("" outside a repository).
  try:
    let (o, code) = execCmdEx("git -C " & quoteShell(dir) & " status --short")
    if code == 0: o else: ""
  except CatchableError: ""

proc ledgerPath*(): string = getCacheDir() / "wkbenchless" / "delegate" / "ledger.tsv"

proc delegateReport*(args: seq[string]): int =
  ## `wkbenchless delegate-report <out.json> <err> <dir> <model> <budget>`:
  ## the last step of a delegation job. Prints the report; records the call.
  if args.len < 5:
    stderr.writeLine "usage: delegate-report <out.json> <err> <dir> <model> <budget>"
    return 2
  let output = try: readFile(args[0]) except CatchableError: ""
  let errText = try: readFile(args[1]) except CatchableError: ""
  let budget = try: parseFloat(args[4]) except ValueError: 0.0
  let o = readOutcome(output, errText)
  stdout.write formatReport(o, budget, changedFiles(args[2]))
  try:
    createDir(ledgerPath().parentDir)
    let f = open(ledgerPath(), fmAppend)
    f.writeLine [now().format("yyyy-MM-dd'T'HH:mm:ss"), args[2], args[3],
                 (if o.session.len > 0: o.session else: "-"),
                 formatFloat(o.cost, ffDecimal, 4), $o.turns,
                 o.status.replace("\t", " ")].join("\t")
    f.close()
  except CatchableError: discard
  for p in [args[0], args[1]]:           # the brief stays, for the record
    try: removeFile(p) except CatchableError: discard
  0

proc spentUnder*(ledger, dir: string): float =
  ## Dollars the ledger records for delegations run in `dir` or below it.
  let d = dir.strip(leading = false, chars = {'/'})
  for ln in ledger.splitLines():
    let f = ln.split('\t')
    if f.len < 5: continue
    if f[1] == d or f[1].startsWith(d & "/"):
      try: result += parseFloat(f[4]) except ValueError: discard

# -- dispatching agenda items to the front agent (3code) ---------------------

const
  DispatchKeywords* = ["TODO", "NEXT"]   ## open items an agent may take
  NoAgentTag* = "noagent"                 ## a heading tagged so is never dispatched
  AgentsDir* = ".wkb-agents"              ## worktrees + log, under the repo root
  BodyLines* = 60
  DefaultBatchBudget* = 0.0               ## dollars for all items of one dispatch; 0 = no cap
  MaxBatchItems* = 20                     ## more needs --max N

proc slugify*(title: string; line: int; file: string): string =
  ## A branch- and path-safe name for an item: its title, lowercased, plus a
  ## short hash of its place so two items with one title do not collide.
  var last = '-'
  for c in title.toLowerAscii:
    if result.len >= 40: break
    if c in {'a'..'z', '0'..'9'}:
      result.add c; last = c
    elif last != '-':
      result.add '-'; last = '-'
  result = result.strip(chars = {'-'})
  if result.len == 0: result = "item"
  var h = 5381'u32
  for c in file & ":" & $line: h = h * 33 + uint32(ord(c))
  result.add "-" & toHex(h and 0xffff'u32, 4).toLowerAscii

proc isHeading*(ln: string): bool =
  ## An org (`* `) or Markdown (`# `) heading.
  if ln.len == 0 or ln[0] notin {'*', '#'}: return false
  var i = 0
  while i < ln.len and ln[i] == ln[0]: inc i
  i < ln.len and ln[i] == ' '

proc headingBody*(text: string; line: int; maxLines = BodyLines): string =
  ## The text under the heading at 1-based `line`, up to the next heading.
  let ls = text.splitLines()
  var i = line                           # the line after the heading (0-based)
  var n = 0
  while i < ls.len and not isHeading(ls[i]) and n < maxLines:
    result.add ls[i] & "\n"
    inc i; inc n
  if i < ls.len and not isHeading(ls[i]) and n >= maxLines:
    result.add "... (body shortened)\n"
  result = result.strip(leading = false)

proc bodyProperty*(body, name: string): string =
  ## `:NAME: value` from the heading's property drawer ("" if absent).
  let key = ":" & name.toUpperAscii & ":"
  for ln in body.splitLines():
    let s = ln.strip()
    if s.toUpperAscii.startsWith(key): return s[key.len .. ^1].strip()

type DispatchItem* = object
  file*: string
  line*: int
  headline*: string                     ## the heading line as written
  title*: string
  body*: string
  root*, worktree*, branch*: string
  check*: string
  budget*: float                        ## the item's delegation dollars

proc dispatchPacket*(it: DispatchItem): string =
  ## What 3code is given: everything it needs, so it starts on the task.
  let budget = formatFloat(it.budget, ffDecimal, 2)
  var delegate = "wkbenchless ctl delegate"
  if it.check.len > 0: delegate.add " --check " & shq(it.check)
  delegate.add " < brief.md"
  result = "AGENDA ITEM -- first `cat` the skill task-agenda-item.md and follow it.\n\n" &
    "item:     " & it.headline.strip() & "\n" &
    "file:     " & it.file & ":" & $it.line & "\n" &
    "repo:     " & it.root & "\n" &
    "worktree: " & it.worktree & "   (you are here; work only here)\n" &
    "branch:   " & it.branch & "\n" &
    "check:    " & (if it.check.len > 0: it.check
                    else: "(none given: use the project's test or build if it is obvious, else say so)") & "\n" &
    "delegate: " & delegate &
    (if it.budget > 0: "   (Claude; at most $" & budget & " for this item, the editor enforces it)\n"
     else: "   (Claude, on the subscription: no turn or dollar cap)\n")
  if it.body.len > 0:
    result.add "body:\n"
    for ln in it.body.splitLines(): result.add "  " & ln & "\n"

proc stripAnsi*(s: string): string =
  ## Terminal styling and carriage-return redraws out of a captured run.
  var i = 0
  var line = ""
  while i < s.len:
    let c = s[i]
    if c == '\e':
      inc i
      if i < s.len and s[i] == '[':      # CSI: up to its final byte
        inc i
        while i < s.len and s[i] notin {'@'..'~'}: inc i
        inc i
      elif i < s.len and s[i] == ']':    # OSC: up to BEL or ESC
        while i < s.len and s[i] != '\a' and s[i] != '\e': inc i
        inc i
      else: inc i
      continue
    if c == '\r':
      if not (i + 1 < s.len and s[i + 1] == '\n'):
        line.setLen(0)                   # a redraw: the line starts over
      inc i; continue
    if c == '\n':
      result.add line & "\n"; line.setLen(0)
    elif ord(c) >= 32 or c == '\t': line.add c
    inc i
  result.add line

type AgentStatus* = object
  status*, summary*, delegated*: string

proc keyStart(raw: string): string =
  ## The line from its first letter: drops indentation, markdown and 3code's
  ## bullets / spinners (any non-letter bytes) in front of a key.
  var i = 0
  while i < raw.len and raw[i] notin {'a'..'z', 'A'..'Z'}: inc i
  raw[i .. ^1].strip(chars = {' ', '\t', '*', '`'})

proc continuation(raw: string): bool =
  ## A wrapped line of the previous value: indented plain text, not a key.
  if raw.len < 2 or raw[0] notin {' ', '\t'}: return false
  let t = raw.strip()
  if t.len == 0 or t[0] notin {'!'..'~'}: return false    # spinners are not ASCII
  let up = t.toUpperAscii
  not (up.startsWith("STATUS:") or up.startsWith("SUMMARY:") or up.startsWith("DELEGATED:"))

proc parseAgentStatus*(output: string): AgentStatus =
  ## The front agent's closing lines; no STATUS line means it did not finish.
  ## 3code streams its answer and redraws it, so a key can appear several
  ## times as it grows, and wraps long values onto indented lines: the last
  ## occurrence wins, with its continuation lines.
  result = AgentStatus(status: "blocked", summary: "", delegated: "none")
  var seen = false
  let ls = stripAnsi(output).splitLines()
  for i, raw in ls:
    let ln = keyStart(raw)
    let up = ln.toUpperAscii
    if up.startsWith("STATUS:"):
      let v = ln[7 .. ^1].strip().toLowerAscii
      for s in ["done", "review", "blocked"]:
        if v.startsWith(s): result.status = s; seen = true
    elif up.startsWith("SUMMARY:"):
      var v = ln[8 .. ^1].strip()
      var j = i + 1
      while j < ls.len and continuation(ls[j]):
        v.add " " & ls[j].strip()
        inc j
      result.summary = v.strip(chars = {' ', '`', '*'})
    elif up.startsWith("DELEGATED:"):
      result.delegated = ln[10 .. ^1].strip(chars = {' ', '`', '*'})
  if not seen:
    result.status = "blocked"
    if result.summary.len == 0: result.summary = "the agent ended without a STATUS line"

proc logEntry*(st: AgentStatus; title, file: string; line: int;
               worktree, branch, logPath, changed, stamp: string): string =
  ## One org entry for <repo>/.wkb-agents/log.org.
  result = "* " & st.status.toUpperAscii & " " & title & "\n" &
    ":PROPERTIES:\n" &
    ":ITEM: [[file:" & file & "::" & $line & "]]\n" &
    ":WORKTREE: " & worktree & "\n" &
    ":BRANCH: " & branch & "\n" &
    ":DELEGATED: " & st.delegated & "\n" &
    ":RUN_LOG: [[file:" & logPath & "]]\n" &
    ":END:\n" &
    "[" & stamp & "] " & (if st.summary.len > 0: st.summary else: "(no summary)") & "\n"
  if changed.strip().len > 0:
    result.add "#+begin_example\n" & changed.strip(chars = Newlines) & "\n#+end_example\n"

proc dispatchScript*(self, threecode, model: string; it: DispatchItem;
                     packetPath, runLog, logOrg: string; sandbox = "";
                     interactive = false): string =
  ## The bash for one item, in its repo's agent session: make the worktree
  ## (once) with what an untracked build needs, run 3code in it (inside
  ## `sandbox`, an `agentSandbox` prefix), then record the outcome. A
  ## subshell, so a failure cannot end the session's own shell.
  ##
  ## `interactive`: 3code reads the session's terminal (`-i`), so what is
  ## typed in its tab reaches it -- during a turn (queued) and after its
  ## report, to go on with the same session; `:q` or Ctrl-D ends the run and
  ## records it. Otherwise (a batch: no one is there to answer) its input is
  ## /dev/null -- the tab only shows the run, and keys typed there would pile
  ## up for the session's bash.
  # -x: free models are rarely on 3code's known-good list. --no-sandbox: its
  # own per-command sandbox walls off $HOME, toolchain and `wkbenchless ctl
  # delegate` included; `sandbox` confines the whole run instead.
  let m = " -x --no-sandbox" & (if interactive: " -i" else: "") &
          (if model.len > 0: " -m " & shq(model) else: "")
  # The script is sourced from a file (the session's driver), so 3code reading
  # the terminal cannot swallow the rest of it.
  let input = if interactive: "" else: " < /dev/null"
  let note = if interactive: " -- type here to steer it; :q or Ctrl-D ends the run"
             else: " -- a batch run: read-only here, `3code -r` in the worktree continues it"
  let vcs = "git"
  "( cd " & shq(it.root) & " || exit 1\n" &
  "  ex=$(" & vcs & " rev-parse --git-path info/exclude); mkdir -p \"$(dirname \"$ex\")\"\n" &
  "  grep -qxF '/" & AgentsDir & "/' \"$ex\" 2>/dev/null || echo '/" & AgentsDir & "/' >> \"$ex\"\n" &
  "  if [ ! -d " & shq(it.worktree) & " ]; then\n" &
  "    " & vcs & " worktree add -q -b " & shq(it.branch) & " " & shq(it.worktree) & " HEAD 2>/dev/null ||\n" &
  "    " & vcs & " worktree add -q " & shq(it.worktree) & " " & shq(it.branch) & " ||\n" &
  "    { echo 'dispatch: cannot create the worktree'; exit 1; }\n" &
  "  fi\n" &
  mirrorScript(it.root, it.worktree) &
  "  cd " & shq(it.worktree) & " || exit 1\n" &
  (if sandbox.len > 0: "  " & gitDirLine(it.worktree) & "\n" else: "") &
  # Through tee: 3code streams into this session's tab (a terminal, so the
  # user can follow the run live) and into the run log dispatch-report reads.
  # 3code only checks stdin for a tty, and it flushes as it streams.
  "  echo " & shq("dispatch: 3code on " & it.title & note) & "\n" &
  "  echo " & shq("  log " & runLog) & "\n" &
  "  " & (if sandbox.len > 0: sandbox & " " else: "") & shq(threecode) & m &
    " \"$(cat " & shq(packetPath) & ")\"" & input & " 2>&1 | tee " & shq(runLog) & "\n" &
  "  " & shq(self) & " dispatch-report " & shq(runLog) & " " & shq(logOrg) & " " &
    shq(it.file) & " " & shq($it.line) & " " & shq(it.title) & " " &
    shq(it.worktree) & " " & shq(it.branch) & "\n)"

proc dispatchReport*(args: seq[string]): int =
  ## `wkbenchless dispatch-report <run.log> <log.org> <file> <line> <title>
  ## <worktree> <branch>`: the last step of a dispatch job. Cleans the run log,
  ## appends the outcome to the repo's agent log, prints it.
  if args.len < 7:
    stderr.writeLine "usage: dispatch-report <run.log> <log.org> <file> <line> <title> <worktree> <branch>"
    return 2
  let raw = try: readFile(args[0]) except CatchableError: ""
  let clean = stripAnsi(raw)
  try: writeFile(args[0], clean) except CatchableError: discard
  let st = parseAgentStatus(clean)
  let line = try: parseInt(args[3]) except ValueError: 0
  let entry = logEntry(st, args[4], args[2], line, args[5], args[6], args[0],
                       changedFiles(args[5]), now().format("yyyy-MM-dd ddd HH:mm"))
  try:
    let f = open(args[1], fmAppend)
    f.write entry
    f.close()
  except CatchableError: discard
  stdout.write "dispatch: " & st.status & " -- " & args[4] & "\n" &
    "  " & st.summary & "\n" &
    "  worktree " & args[5] & " (branch " & args[6] & "), log " & args[1] & "\n" &
    "  continue the 3code session: cd " & quoteShell(args[5]) & " && 3code -r\n"
  0
