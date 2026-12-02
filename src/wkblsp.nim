## A small, dependency-light LSP *client*: JSON-RPC (Content-Length framed) over
## a language server's stdio, using std/json. Two ways to talk: `request`
## blocks until its reply (sign-in, an explicit command); `sendRequest` + `poll`
## never wait (completion as you type) -- poll from the editor's tick.
##
## The server's output is read from its pipe into the client's own buffer, not
## through osproc's stream: on POSIX that stream is a buffered FILE, whose
## buffer `select` cannot see, and osproc's hasData blocks until data comes.
## Both ways share the buffer, so they can be mixed. No chronos / heavy deps.

import std/[osproc, json, streams, os, strutils, tables, sets]
when defined(windows): import std/winlean
else: import std/posix

type
  LspClient* = ref object
    process: Process
    nextId: int
    initialized*: bool
    initId: int                     ## the initialize request of startLspAsync (0 = none)
    opened: HashSet[string]         ## uris we've sent didOpen for
    version: Table[string, int]     ## uri -> document version
    rbuf: string                    ## bytes read from the server, not yet a whole message
    eof: bool                       ## the server closed its output

proc send(c: LspClient; msg: JsonNode) =
  let body = $msg
  c.process.inputStream.write("Content-Length: " & $body.len & "\r\n\r\n" & body)
  c.process.inputStream.flush()

proc fill(c: LspClient; wait: bool): bool =
  ## Append what the server has written to `rbuf`. With `wait`, block until at
  ## least one byte comes; without, take only what is there now. False once the
  ## server has closed its output.
  if c.eof: return false
  var buf: array[65536, char]
  when defined(windows):
    var avail: int32
    let p = c.process
    if not wait and not (peekNamedPipe(p.outputHandle.Handle, lpTotalBytesAvail = addr avail) and avail > 0):
      return true
    let n = p.outputStream.readData(addr buf, (if wait: buf.len else: min(int(avail), buf.len)))
  else:
    let fd = cint(c.process.outputHandle)
    if not wait:
      var rd: TFdSet
      FD_ZERO(rd); FD_SET(fd, rd)
      var tv = Timeval(tv_sec: posix.Time(0), tv_usec: 0)
      if select(fd + 1, addr rd, nil, nil, addr tv) != 1: return true
    let n = posix.read(fd, addr buf, buf.len)
  if n <= 0:
    c.eof = true
    return false
  let old = c.rbuf.len
  c.rbuf.setLen(old + n)
  copyMem(addr c.rbuf[old], addr buf, n)
  true

proc takeMessage(c: LspClient): JsonNode =
  ## One whole message from `rbuf`, or nil when it has not all arrived yet.
  let headerEnd = c.rbuf.find("\r\n\r\n")
  if headerEnd < 0: return nil
  var length = -1
  for line in c.rbuf[0 ..< headerEnd].split("\r\n"):
    if line.toLowerAscii.startsWith("content-length:"):
      try: length = parseInt(line.split(':')[1].strip()) except ValueError: discard
  let bodyStart = headerEnd + 4
  if length < 0:                         # a frame without a length: drop its header
    c.rbuf = c.rbuf[bodyStart .. ^1]
    return nil
  if c.rbuf.len < bodyStart + length: return nil
  let body = c.rbuf[bodyStart ..< bodyStart + length]
  c.rbuf = c.rbuf[bodyStart + length .. ^1]
  try: parseJson(body)
  except CatchableError: newJObject()    # a garbled message: skipped, not fatal

proc readMessage(c: LspClient): JsonNode =
  ## The next whole message, waiting for it; nil when the server has closed.
  while true:
    let m = c.takeMessage()
    if m != nil: return m
    if not c.fill(wait = true): return nil

proc awaitResponse(c: LspClient; id: int): JsonNode =
  ## Read until the reply with `id`; skip notifications/other-id messages.
  for _ in 0 ..< 1000:
    let m = c.readMessage()
    if m == nil: return nil
    if m.hasKey("id") and m["id"].kind == JInt and m["id"].getInt == id:
      return m
  nil

proc request*(c: LspClient; meth: string; params: JsonNode): JsonNode =
  ## Send a JSON-RPC request and block for its reply (public so extensions can
  ## drive server-specific methods, e.g. Copilot's signIn / inlineCompletion).
  inc c.nextId
  let id = c.nextId
  c.send(%*{"jsonrpc": "2.0", "id": id, "method": meth, "params": params})
  c.awaitResponse(id)

proc notify*(c: LspClient; meth: string; params: JsonNode) =
  c.send(%*{"jsonrpc": "2.0", "method": meth, "params": params})

proc sendRequest*(c: LspClient; meth: string; params: JsonNode): int =
  ## Send a request without waiting: returns its id, for `poll`. For work that
  ## must not hold up typing (Copilot's suggestions, completion as you type).
  inc c.nextId
  result = c.nextId
  c.send(%*{"jsonrpc": "2.0", "id": result, "method": meth, "params": params})

proc poll*(c: LspClient): seq[JsonNode] =
  ## Every whole message the server has already sent, without blocking:
  ## replies to sendRequest have an "id"; notifications have none. A message
  ## still arriving stays buffered for the next call. Call from the editor's
  ## "tick" hook.
  if c == nil or c.process == nil: return
  while true:                              # everything there now, never waiting
    let before = c.rbuf.len
    if not c.fill(wait = false) or c.rbuf.len == before: break
  while true:
    let m = c.takeMessage()
    if m == nil: break
    if c.initId > 0 and m{"id"} != nil and m{"id"}.kind == JInt and m{"id"}.getInt == c.initId:
      c.initId = 0                      # startLspAsync's handshake, completed here
      if m.hasKey("result"):
        c.notify("initialized", %*{})
        c.initialized = true
    else:
      result.add m

proc uriOf*(path: string): string = "file://" & path

proc spawnServer(command: string): Process =
  ## Start the server: through /bin/sh on POSIX (so a snap, whose /snap/bin
  ## entry is a symlink to /usr/bin/snap, resolves); directly off PATH on
  ## Windows. Nil when it cannot be started.
  let parts = command.splitWhitespace()
  if parts.len == 0: return nil
  try:
    when defined(windows):
      result = startProcess(parts[0], args = parts[1 .. ^1],
                            options = {poUsePath, poStdErrToStdOut})
    else:
      # stderr goes to /dev/null, not into stdout: stdout carries the JSON-RPC
      # stream, which a server's own messages (R prints startup notes) would
      # corrupt -- and an unread stderr pipe would fill and hang the server.
      result = startProcess("/bin/sh", args = ["-c", "exec 2>/dev/null; " & command],
                            options = {})
  except OSError:
    result = nil

proc initParams(rootUri: string; initOptions: JsonNode): JsonNode =
  result = %*{
    "processId": getCurrentProcessId(),
    "rootUri": rootUri,
    "capabilities": {"textDocument": {
      "synchronization": {"didSave": true},
      "completion": {"completionItem": {"snippetSupport": false}}}}}
  if initOptions != nil: result["initializationOptions"] = initOptions

proc startLspAsync*(command, rootUri: string; initOptions: JsonNode = nil): LspClient =
  ## Spawn the server and send `initialize` without waiting: `poll` finishes
  ## the handshake when the reply comes, and `initialized` turns true -- a slow
  ## server (R loading its packages) never freezes the editor. Nil when the
  ## command cannot be started; `failed` reports one that died while starting.
  let p = spawnServer(command)
  if p == nil: return nil
  result = LspClient(process: p, nextId: 0, initialized: false,
                     opened: initHashSet[string](), version: initTable[string, int]())
  result.initId = result.sendRequest("initialize", initParams(rootUri, initOptions))

proc failed*(c: LspClient): bool =
  ## The server process has exited (a missing package, a crash).
  c == nil or c.process == nil or not c.process.running

proc startLsp*(command, rootUri: string; initOptions: JsonNode = nil): LspClient =
  ## Spawn `command` and run the initialize handshake, waiting for it.
  ## `initOptions` (if given) is passed as `initializationOptions` -- Copilot
  ## needs editorInfo there. Returns nil if the server isn't found / handshake
  ## fails. Use startLspAsync where the wait would hold up the editor.
  let p = spawnServer(command)
  if p == nil: return nil
  result = LspClient(process: p, nextId: 0, initialized: false,
                     opened: initHashSet[string](), version: initTable[string, int]())
  let resp = result.request("initialize", initParams(rootUri, initOptions))
  if resp != nil and resp.hasKey("result"):
    result.notify("initialized", %*{})
    result.initialized = true
  else:
    try: p.terminate() except CatchableError: discard
    return nil

proc syncDoc*(c: LspClient; uri, langId, text: string) =
  ## didOpen the first time, didChange (full-text) after -- keeps the server's
  ## copy current before a request.
  if uri notin c.opened:
    c.opened.incl uri
    c.version[uri] = 1
    c.notify("textDocument/didOpen", %*{"textDocument":
      {"uri": uri, "languageId": langId, "version": 1, "text": text}})
  else:
    let v = c.version.getOrDefault(uri, 1) + 1
    c.version[uri] = v
    c.notify("textDocument/didChange", %*{
      "textDocument": {"uri": uri, "version": v},
      "contentChanges": [{"text": text}]})

proc completion*(c: LspClient; uri: string; line, character: int): seq[string] =
  ## Completion labels at a 0-based (line, character) position.
  let resp = c.request("textDocument/completion",
    %*{"textDocument": {"uri": uri}, "position": {"line": line, "character": character}})
  if resp == nil or not resp.hasKey("result"): return
  let r = resp["result"]
  let items = if r.kind == JArray: r
              elif r.kind == JObject: r{"items"}
              else: newJNull()
  if items != nil and items.kind == JArray:
    for it in items:
      let label = it{"label"}.getStr
      if label.len > 0: result.add label

proc stop*(c: LspClient) =
  ## End the server process at once (no shutdown handshake to wait for).
  if c != nil and c.process != nil:
    try:
      c.process.terminate()
      discard c.process.waitForExit(2000)
    except CatchableError: discard

proc shutdownLsp*(c: LspClient) =
  if c == nil or c.process == nil: return
  try:
    discard c.request("shutdown", newJNull())
    c.notify("exit", %*{})
  except CatchableError: discard
  try: c.process.terminate() except CatchableError: discard
  discard c.process.waitForExit()
