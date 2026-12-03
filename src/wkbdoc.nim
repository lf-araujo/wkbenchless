## wkbdoc -- a command's documentation, read from its code at compile time.
##
## `defcommand(name, label, run)` registers a palette verb together with the
## `##` doc comment at the top of `run`, so a verb's help lives next to its
## code (the editor's own, a package's) and `describe` shows it. A one-line
## wrapper without a comment of its own (`proc runStaleCmd(app) = discard
## runStale(app)`) gets the comment of the proc it hands `app` to.
##
## The macro expands to `registerCommand(name, label, run, doc)` -- wkbcore's
## runtime registration, which config files and anything registering commands
## from values (not procs written in code) call directly.

import std/[macros, strutils]

proc unwrapConv(n: NimNode): NimNode =
  result = n
  while result.kind in {nnkHiddenStdConv, nnkConv, nnkHiddenSubConv, nnkHiddenDeref,
                        nnkHiddenAddr, nnkHiddenCallConv}:
    result = result[^1]

proc routineOf(n: NimNode): NimNode =
  ## The definition of the routine `n` names, or nil: a proc symbol (one of
  ## an overload set: the one taking a single argument), or a lambda itself.
  let n = unwrapConv(n)
  case n.kind
  of nnkSym:
    if n.symKind notin {nskProc, nskFunc}: return nil
    result = n.getImpl
  of nnkClosedSymChoice, nnkOpenSymChoice:
    for c in n:
      let impl = c.getImpl
      if impl != nil and impl.kind in {nnkProcDef, nnkFuncDef} and impl.params.len == 2:
        return impl
  of nnkLambda, nnkProcDef, nnkFuncDef:
    result = n
  else: discard
  if result != nil and result.kind notin {nnkProcDef, nnkFuncDef, nnkLambda}: result = nil

proc bodyStatements(impl: NimNode): NimNode =
  ## The routine's top-level statements. An expression-bodied proc is typed as
  ## `result = (comment; ...)`: its statements are inside that.
  result = impl.body
  while true:
    if result.kind == nnkAsgn and result[1].kind in {nnkStmtListExpr, nnkStmtList}:
      result = result[1]
    elif result.kind in {nnkStmtList, nnkStmtListExpr} and result.len > 0 and
         (result[0].kind in {nnkStmtList, nnkStmtListExpr} or
          (result[0].kind == nnkAsgn and result[0][1].kind in {nnkStmtListExpr, nnkStmtList})):
      result = result[0]
    else: break
  if result.kind notin {nnkStmtList, nnkStmtListExpr}: result = newStmtList(result)

proc docOf*(run: NimNode; depth = 0): string =
  ## The doc comment of the routine `run` names: the `##` lines at the top of
  ## its body. Without one, a body that is a single call passing on the
  ## routine's own parameters (a wrapper) gives the doc of what it calls.
  ## "" if none.
  let impl = routineOf(run)
  if impl == nil: return ""
  let body = bodyStatements(impl)
  var parts: seq[string]
  for st in body:
    if st.kind == nnkCommentStmt: parts.add st.strVal
    else: break
  if parts.len > 0: return parts.join("\n").strip
  if depth >= 2 or impl.params.len < 2 or body.len != 1: return ""
  # a wrapper: its whole body is one call that passes on its own parameters
  # and nothing else (`discard runStale(app)`); a call adding its own
  # arguments (`openTerminal(app, "claude")`) is a different verb
  var params: seq[NimNode]
  for i in 1 ..< impl.params.len:
    for j in 0 ..< impl.params[i].len - 2: params.add impl.params[i][j]
  var c = body[0]
  if c.kind == nnkDiscardStmt: c = c[0]
  if c.kind notin {nnkCall, nnkCommand} or c.len < 2: return ""
  let callee = routineOf(c[0])
  if callee == nil: return ""
  var defaults: seq[NimNode]             # the callee's default per argument
  for i in 1 ..< callee.params.len:
    for j in 0 ..< callee.params[i].len - 2: defaults.add callee.params[i][^1]
  for k in 1 ..< c.len:
    let arg = unwrapConv(c[k])
    var ok = false
    for p in params:
      if arg.kind == nnkSym and p.kind == nnkSym and arg == p: ok = true
    # an argument left out arrives typed as the default's value
    if not ok and k - 1 < defaults.len and defaults[k - 1].kind != nnkEmpty and
       unwrapConv(defaults[k - 1]).repr == arg.repr: ok = true
    if not ok: return ""
  docOf(c[0], depth + 1)

macro defcommand*(name, label: string; run: typed): untyped =
  ## Register a palette command (M-x): `name`, its one-line `label`, the proc
  ## that runs it, and -- read from that proc -- its documentation.
  let doc = docOf(run)
  result = newCall(ident("registerCommand"), name, label, run, newLit(doc))
