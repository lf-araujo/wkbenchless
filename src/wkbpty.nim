## Thread-free PTY primitive: spawn a program on a pseudo-terminal / pseudo-
## console we own and poll it from the main loop (NO Nim thread -- a background
## thread floods input with phantom Esc under labwc/XWayland).
##
## `Pty` is the shared low-level object used by BOTH the in-pane terminal and the
## interactive REPL sessions (wkbsession): spawn, a non-blocking master, a
## rolling output buffer / screen grid, feed/size/close. Sessions layer a
## marker-driven `runBlock` on top of the same primitive.
##
## POSIX uses openpt/fork/exec + a non-blocking fd; Windows uses a ConPTY
## (CreatePseudoConsole) + pipes. The high-level API (`spawnPty`, `feed`,
## `drain`, `readUntil`, `setPtySize`, `closePty`, `alive`, `startPty`) is the
## same on both; the `wkbvterm` screen emulator is pure Nim and platform-free.

import std/[strutils, os]
from wkbbabel/results import stripAnsi   # the one copy (wkb-babel): #+RESULTS are cleaned the same
export stripAnsi
import wkbvterm
export wkbvterm
from uirelays import Color, color

when defined(windows): import std/winlean   # Handle, WINBOOL, ...
else:                   import std/posix     # Pid, fork, ...

type
  Pty* = object
    outbuf*: string       ## raw output log (REPL sessions; terminals keep none)
    vt*: VTerm            ## screen-grid emulator the pane draws (terminals and sessions)
    driverView*: bool     ## REPL session: `vt` shows the output minus the run
                          ## driver's own lines (see `showOutput`)
    viewLine: string      ## driverView: the output line not yet ended
    viewShown: int        ## driverView: bytes of `viewLine` already on screen
    tapping*: bool        ## an async session job is in flight: `drain` also feeds `tap`
    tap*: string          ## raw output since the in-flight job started (wkbsession)
    muted*: bool          ## output goes to `tap` only, not the pane (a quiet query,
                          ## code being staged on a remote host)
    tmuxTarget*: string   ## non-empty: the child is `tmux -CC` and this names the
                          ## session to type into (see the control-mode adapter)
    ctlActive*: bool      ## control mode has started (its DCS was seen)
    ctlScan, ctlLine, ctlOut, ctlPreIn: string
    when defined(windows):
      hpc: Handle         ## pseudo-console
      hproc: Handle       ## child process
      inw, outr: Handle   ## our write end (child stdin) / read end (child stdout)
      running: bool
    else:
      master*: cint       ## -1 when not running
      pid*: Pid
      wpend*: string      ## input written but not yet taken by the child
  PtyTerm* = Pty          ## the in-pane terminal is a bare Pty (name kept for the host)

# ============================ platform primitives ============================
# Each branch defines: ptSpawn, ptSetSize, ptAlive, ptWrite, ptReadAvail
# (>0 bytes / 0 none-now / -1 dead), and ptClose. The rest is shared.

when defined(windows):

  type
    COORD {.pure, bycopy.} = object
      x, y: int16
  const
    PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE = 0x00020016
    EXTENDED_STARTUPINFO_PRESENT = 0x00080000'u32
    WAIT_OBJECT_0 = 0'i32

  proc createPipe(hRead, hWrite: ptr Handle; sa: ptr SECURITY_ATTRIBUTES;
                  size: int32): WINBOOL {.stdcall, dynlib: "kernel32", importc: "CreatePipe".}
  proc readFile(h: Handle; buf: pointer; n: int32; got: ptr int32;
                ov: pointer): WINBOOL {.stdcall, dynlib: "kernel32", importc: "ReadFile".}
  proc writeFile(h: Handle; buf: pointer; n: int32; put: ptr int32;
                 ov: pointer): WINBOOL {.stdcall, dynlib: "kernel32", importc: "WriteFile".}
  proc peekNamedPipe(h: Handle; buf: pointer; n: int32; read, avail, left: ptr int32):
                WINBOOL {.stdcall, dynlib: "kernel32", importc: "PeekNamedPipe".}
  proc waitForSingleObject(h: Handle; ms: int32): int32 {.stdcall, dynlib: "kernel32",
                importc: "WaitForSingleObject".}
  proc terminateProcess(h: Handle; code: uint32): WINBOOL {.stdcall, dynlib: "kernel32",
                importc: "TerminateProcess".}
  proc createPseudoConsole(size: COORD; hIn, hOut: Handle; flags: int32;
                phc: ptr Handle): int32 {.stdcall, dynlib: "kernel32", importc: "CreatePseudoConsole".}
  proc resizePseudoConsole(hc: Handle; size: COORD): int32 {.stdcall, dynlib: "kernel32",
                importc: "ResizePseudoConsole".}
  proc closePseudoConsole(hc: Handle) {.stdcall, dynlib: "kernel32", importc: "ClosePseudoConsole".}
  proc initProcThreadAttrList(lst: pointer; count, flags: int32;
                size: ptr int): WINBOOL {.stdcall, dynlib: "kernel32",
                importc: "InitializeProcThreadAttributeList".}
  proc updateProcThreadAttr(lst: pointer; flags: int32; attr: int; val: pointer;
                cb: int; prev, ret: pointer): WINBOOL {.stdcall, dynlib: "kernel32",
                importc: "UpdateProcThreadAttribute".}
  proc deleteProcThreadAttrList(lst: pointer) {.stdcall, dynlib: "kernel32",
                importc: "DeleteProcThreadAttributeList".}

  type
    STARTUPINFOEX = object
      si: STARTUPINFO
      attrList: pointer
  proc createProcessExW(appName: pointer; cmdLine: WideCString; pa, ta: pointer;
                inherit: WINBOOL; flags: uint32; env: pointer; cwd: WideCString;
                si: pointer; pi: ptr PROCESS_INFORMATION): WINBOOL {.stdcall,
                dynlib: "kernel32", importc: "CreateProcessW".}

  proc coord(cols, rows: int): COORD = COORD(x: int16(max(1, cols)), y: int16(max(1, rows)))

  proc ptSpawn(argv: openArray[string]; dir: string;
               env: openArray[(string, string)]; rows, cols: int): Pty =
    result.running = false
    if argv.len == 0: return
    let exe = findExe(argv[0])
    if exe.len == 0: return
    var sa = SECURITY_ATTRIBUTES(nLength: int32(sizeof(SECURITY_ATTRIBUTES)),
                                 lpSecurityDescriptor: nil, bInheritHandle: 1)
    var inR, inW, outR, outW: Handle
    if createPipe(addr inR, addr inW, addr sa, 0) == 0: return
    if createPipe(addr outR, addr outW, addr sa, 0) == 0: return
    var hpc: Handle
    if createPseudoConsole(coord(cols, rows), inR, outW, 0, addr hpc) != 0: return
    discard closeHandle(inR); discard closeHandle(outW)     # owned by the console now
    # attribute list carrying the pseudo-console
    var sz: int
    discard initProcThreadAttrList(nil, 1, 0, addr sz)
    let attr = alloc(sz)
    if initProcThreadAttrList(attr, 1, 0, addr sz) == 0: return
    discard updateProcThreadAttr(attr, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                                 addr hpc, sizeof(Handle), nil, nil)
    var six: STARTUPINFOEX
    six.si.cb = int32(sizeof(STARTUPINFOEX))
    six.attrList = attr
    # command line: quote args containing spaces
    var cmd = ""
    for i, a in argv:
      if i > 0: cmd.add ' '
      cmd.add (if ' ' in a: "\"" & a & "\"" else: a)
    var pi: PROCESS_INFORMATION
    let cwd = newWideCString(if dir.len > 0: dir else: getCurrentDir())
    let ok = createProcessExW(nil, newWideCString(cmd), nil, nil, 1,
                              EXTENDED_STARTUPINFO_PRESENT, nil, cwd, addr six, addr pi)
    deleteProcThreadAttrList(attr); dealloc(attr)
    if ok == 0: (discard closeHandle(inW); discard closeHandle(outR); closePseudoConsole(hpc); return)
    discard closeHandle(pi.hThread)
    result.hpc = hpc; result.hproc = pi.hProcess
    result.inw = inW; result.outr = outR; result.running = true

  proc ptAlive(t: Pty): bool = t.running
  proc ptSetSize(t: var Pty; rows, cols: int) =
    if t.running: discard resizePseudoConsole(t.hpc, coord(cols, rows))
  proc ptWrite(t: var Pty; s: string) =
    if t.running and s.len > 0:
      var put: int32
      discard writeFile(t.inw, unsafeAddr s[0], int32(s.len), addr put, nil)
  proc ptReadAvail(t: var Pty; b: var array[8192, char]): int =
    if not t.running: return -1
    var avail: int32
    if peekNamedPipe(t.outr, nil, 0, nil, addr avail, nil) == 0:
      t.running = false; return -1                 # pipe broken -> child gone
    if avail <= 0:
      if waitForSingleObject(t.hproc, 0) == WAIT_OBJECT_0: t.running = false; return -1
      return 0
    var got: int32
    if readFile(t.outr, addr b[0], int32(min(avail.int, b.len)), addr got, nil) == 0 or got == 0:
      t.running = false; return -1
    got.int
  proc ptClose(t: var Pty) =
    if not t.running: return
    closePseudoConsole(t.hpc)
    discard terminateProcess(t.hproc, 0)
    discard closeHandle(t.inw); discard closeHandle(t.outr); discard closeHandle(t.hproc)
    t.running = false

  proc adoptTerminal*(master: cint; pid: int; fg, bg: Color): Pty =
    discard   # hot-reload fd handoff is POSIX-only; returns a not-running Pty

else:

  when not declared(posix_openpt):
    proc posix_openpt(flags: cint): cint {.importc, header: "<stdlib.h>".}
    proc grantpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
    proc unlockpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
    proc ptsname(fd: cint): cstring {.importc, header: "<stdlib.h>".}
  when not declared(SIGWINCH):
    const SIGWINCH = cint(28)   # Linux/macOS/BSD: window-size-change signal

  type WinSz = object
    ws_row, ws_col, ws_xpixel, ws_ypixel: cushort
  proc ioctl(fd: cint; request: culong; argp: pointer): cint {.importc, header: "<sys/ioctl.h>", varargs.}
  # From the header: the number differs by platform (Linux 0x5414, macOS
  # 0x80087467), and a wrong one fails silently, leaving the child at 80 columns.
  var TIOCSWINSZ {.importc, header: "<sys/ioctl.h>", nodecl.}: culong

  proc setSizeFd(master: cint; rows, cols: int) =
    if master < 0: return
    var ws = WinSz(ws_row: cushort(max(1, rows)), ws_col: cushort(max(1, cols)))
    discard ioctl(master, TIOCSWINSZ, addr ws)

  when defined(macosx):
    ## fork() is unsafe here: this is a Cocoa/AppKit process, and code between
    ## fork() and execv() can deadlock on an Objective-C runtime / malloc lock
    ## held by a thread that doesn't exist in the child -- observed as
    ## multi-second to indefinite hangs spawning R/python/bash sessions, with
    ## the eventual output sometimes scrambled. posix_spawn is Apple's
    ## documented fork-safe alternative for GUI apps (also why CPython's
    ## `subprocess` prefers it on Darwin). std/posix has the portable spawn.h
    ## bindings already; only SETSID and the chdir file-action are Darwin
    ## extensions std/posix doesn't expose, so those two are declared here.
    proc posix_spawn_file_actions_addchdir_np(a1: var Tposix_spawn_file_actions,
      a2: cstring): cint {.importc, header: "<spawn.h>".}
    var POSIX_SPAWN_SETSID {.importc: "POSIX_SPAWN_SETSID", header: "<spawn.h>".}: cint

    proc buildEnvp(extra: openArray[(string, string)]): seq[string] =
      ## Parent's environment plus `extra` and TERM, with those two winning
      ## (drop any parent var they'll replace, then append them).
      var overridden: seq[string]
      for (k, v) in extra: overridden.add k
      overridden.add "TERM"
      for k, v in envPairs():
        if k notin overridden: result.add(k & "=" & v)
      for (k, v) in extra: result.add(k & "=" & v)
      result.add "TERM=xterm-256color"

    proc ptSpawn(argv: openArray[string]; dir: string;
                 env: openArray[(string, string)]; rows, cols: int): Pty =
      result.master = -1
      if argv.len == 0: return
      let exe = findExe(argv[0])
      if exe.len == 0: return
      let master = posix_openpt(O_RDWR or O_NOCTTY)
      if master < 0: return
      discard grantpt(master); discard unlockpt(master)
      discard fcntl(master, F_SETFD, FD_CLOEXEC)   # never inherited by the spawned child
      let sname = $ptsname(master)
      let cargv = allocCStringArray(@argv)
      let cenvp = allocCStringArray(buildEnvp(env))

      var attr: Tposix_spawnattr
      discard posix_spawnattr_init(attr)
      discard posix_spawnattr_setflags(attr, POSIX_SPAWN_SETSID)
      var acts: Tposix_spawn_file_actions
      discard posix_spawn_file_actions_init(acts)
      # slave becomes fd 0/1/2; SETSID (applied before file actions run) makes
      # it this child's controlling terminal, same as the open-after-setsid
      # trick the fork()-based path below uses on other platforms.
      discard posix_spawn_file_actions_addopen(acts, 0, sname.cstring, O_RDWR, Mode(0))
      discard posix_spawn_file_actions_adddup2(acts, 0, 1)
      discard posix_spawn_file_actions_adddup2(acts, 0, 2)
      if dir.len > 0:
        discard posix_spawn_file_actions_addchdir_np(acts, dir.cstring)

      var pid: Pid
      let rc = posix_spawn(pid, exe.cstring, acts, attr, cargv, cenvp)
      discard posix_spawnattr_destroy(attr)
      discard posix_spawn_file_actions_destroy(acts)
      deallocCStringArray(cargv)
      deallocCStringArray(cenvp)
      if rc != 0:
        discard close(master)
        return
      discard fcntl(master, F_SETFL, O_NONBLOCK)
      setSizeFd(master, rows, cols)
      result.master = master
      result.pid = pid

  else:
    proc ptSpawn(argv: openArray[string]; dir: string;
                 env: openArray[(string, string)]; rows, cols: int): Pty =
      result.master = -1
      if argv.len == 0: return
      let exe = findExe(argv[0])
      if exe.len == 0: return
      let master = posix_openpt(O_RDWR or O_NOCTTY)
      if master < 0: return
      discard grantpt(master); discard unlockpt(master)
      let sname = $ptsname(master)
      let cargv = allocCStringArray(@argv)
      let pid = fork()
      if pid == 0:
        discard setsid()
        for (k, v) in env: putEnv(k, v)
        let slave = posix.open(sname.cstring, O_RDWR)
        discard dup2(slave, 0); discard dup2(slave, 1); discard dup2(slave, 2)
        if slave > 2: discard close(slave)
        discard close(master)
        if dir.len > 0: discard chdir(dir.cstring)
        putEnv("TERM", "xterm-256color")
        discard execv(exe.cstring, cargv)
        quit(127)
      discard fcntl(master, F_SETFL, O_NONBLOCK)
      discard fcntl(master, F_SETFD, FD_CLOEXEC)   # don't leak into later forks
      setSizeFd(master, rows, cols)
      result.master = master
      result.pid = pid

  proc ptAlive(t: Pty): bool = t.master >= 0
  proc ptSetSize(t: var Pty; rows, cols: int) = setSizeFd(t.master, rows, cols)
  proc flushPending(t: var Pty) =
    ## Write what the child has room for now; the rest waits in `wpend`.
    var off = 0
    while off < t.wpend.len:
      let w = write(t.master, unsafeAddr t.wpend[off], t.wpend.len - off)
      if w > 0: off += w
      elif w < 0 and errno == EINTR: continue
      else: break                               # EAGAIN (full) or an error
    if off > 0: t.wpend = t.wpend[off .. ^1]
  proc ptWrite(t: var Pty; s: string) =
    # The master is non-blocking and a macOS pty buffers only ~1 KB: a single
    # write() of a large chunk (staged code) is routinely partial. What does
    # not fit is kept, in order, and written as the child reads -- every read
    # flushes it. Never wait here: a child that stops reading (an ssh link that
    # stalled, a REPL busy for an hour) used to hold the whole editor in this
    # loop for up to ten seconds per write.
    if t.master < 0 or s.len == 0: return
    t.wpend.add s
    flushPending(t)
  proc ptReadAvail(t: var Pty; b: var array[8192, char]): int =
    if t.master < 0: return -1
    if t.wpend.len > 0: flushPending(t)
    let n = read(t.master, addr b[0], b.len)
    if n > 0: return n
    elif n == 0: (t.master = -1; return -1)     # EOF: child exited
    else: return 0                              # EAGAIN: nothing right now
  proc ptClose(t: var Pty) =
    if t.master < 0: return
    discard close(t.master)
    discard kill(t.pid, SIGTERM)
    var status: cint
    discard waitpid(t.pid, status, 0)
    t.master = -1

  # -- POSIX-only extras: hot-reload fd handoff needs the raw fd/pid ----------
  proc adoptTerminal*(master: cint; pid: int; fg, bg: Color): Pty =
    ## Rebuild a terminal Pty from an fd/pid inherited across a hot reload.
    result = Pty(master: master, pid: Pid(pid), vt: newVTerm(24, 80, fg, bg))
    discard fcntl(master, F_SETFL, O_NONBLOCK)
    discard fcntl(master, F_SETFD, FD_CLOEXEC)
    setSizeFd(master, 2, 2)   # tiny now, so the first real resize forces a repaint

# ============================ shared high-level ==============================

proc spawnPty*(argv: openArray[string]; dir = "";
               env: openArray[(string, string)] = @[]; rows = 24; cols = 80): Pty =
  ## Spawn `argv` on a PTY/ConPTY. Returns a not-running Pty on any failure.
  ## `env` is applied in the POSIX child before exec; on Windows the child
  ## inherits our environment (per-child env vars are future work there).
  ptSpawn(argv, dir, env, rows, cols)

proc setPtySize*(t: Pty; rows, cols: int) =
  var t = t
  ptSetSize(t, rows, cols)
  if t.vt != nil: t.vt.resize(rows, cols)

proc setVtColors*(t: Pty; fg, bg: Color) =
  if t.vt != nil:
    if t.vt.defFg != fg or t.vt.defBg != bg:
      # Theme changed: repaint cells that used the old defaults so the terminal
      # follows the buffer above (explicit SGR colours are left alone).
      t.vt.recolorDefaults(t.vt.defFg, t.vt.defBg, fg, bg)
      t.vt.defFg = fg; t.vt.defBg = bg

proc notRunningPty*(): Pty =
  ## A Pty in the not-running state (POSIX master defaults to 0, a valid fd, so
  ## it must be set to -1; Windows defaults to running=false already).
  when not defined(windows): result.master = -1

proc alive*(t: Pty): bool = ptAlive(t)

# ======================== tmux control-mode adapter =========================
# A remote session can live in a tmux session on the host, so it survives the
# ssh connection (or this app) going away and is reattached on reconnect. The
# child is then `tmux -CC` -- a line protocol, not a terminal: input is tmux
# commands, output arrives as `%output %<pane> <octal-escaped bytes>` lines.
# With `tmuxTarget` set, `feed` and the readers below translate both ways, so
# everything above the Pty (markers, jobs, staging, the session pane) sees the
# same plain byte stream a directly-attached REPL would give it.

const ctlDcs = "\eP1000p"   ## what `tmux -CC` prints when control mode starts

proc tmuxQuote(s: string): string =
  ## One tmux-parser argument: single-quoted, a literal ' spliced in as "'".
  result = "'"
  for c in s:
    if c == '\'': result.add "'\"'\"'"
    else: result.add c
  result.add "'"

proc tmuxKeys(target, s: string): string =
  ## Control-mode commands that type `s` into the target pane: printable runs
  ## literally (send-keys -l), the rest as tmux key names. `s` comes from two
  ## writers -- the session driver ("\n" line ends) and the session pane's
  ## keyboard (terminal bytes: "\r" Enter, "\b"/DEL backspace, CSI arrows) --
  ## so both conventions must map to the keys a terminal would have sent.
  let pre = "send-keys -t " & target & " "
  var run = ""
  template flush() =
    if run.len > 0:
      result.add pre & "-l -- " & tmuxQuote(run) & "\n"
      run.setLen(0)
  template key(name: string) =
    flush(); result.add pre & name & "\n"
  var i = 0
  while i < s.len:
    let c = s[i]
    case c
    of '\r':
      key("Enter")
      if i + 1 < s.len and s[i + 1] == '\n': inc i   # "\r\n" is one Enter
    of '\n': key("Enter")
    of '\b', '\x7f': key("BSpace")       # tmux sends the pane's erase char
    of '\e':
      let rest = s[i + 1 .. min(i + 6, s.high)]
      if rest.startsWith("[A"): key("Up"); i += 2
      elif rest.startsWith("[B"): key("Down"); i += 2
      elif rest.startsWith("[C"): key("Right"); i += 2
      elif rest.startsWith("[D"): key("Left"); i += 2
      elif rest.startsWith("[200~") or rest.startsWith("[201~"):
        flush(); i += 5                 # bracketed-paste markers: text goes -l
      else: key("Escape")
    of '\0', '\x1c'..'\x1f': discard
    of '\x01'..'\x07', '\x0b', '\x0c', '\x0e'..'\x1a':
      key("C-" & chr(ord(c) + 96))
    else:
      run.add c
      if run.len >= 1024 and ord(c) < 128: flush()   # never split a UTF-8 char
    inc i
  flush()

proc tmuxCommand*(t: var Pty; cmd: string) =
  ## Send a raw control-mode command (queued until control mode is up).
  if t.ctlActive: ptWrite(t, cmd & "\n") else: t.ctlPreIn.add cmd & "\n"

proc feed*(t: var Pty; s: string) =
  if t.tmuxTarget.len == 0: ptWrite(t, s)
  elif t.ctlActive: ptWrite(t, tmuxKeys(t.tmuxTarget, s))
  else: t.ctlPreIn.add tmuxKeys(t.tmuxTarget, s)

proc ctlUnescape(s: string; dst: var string) =
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 3 < s.len and s[i+1] in {'0'..'7'} and s[i+2] in {'0'..'7'} and s[i+3] in {'0'..'7'}:
      dst.add chr((ord(s[i+1]) - 48) * 64 + (ord(s[i+2]) - 48) * 8 + (ord(s[i+3]) - 48))
      i += 4
    else:
      dst.add s[i]; inc i

proc ctlTranslate(t: var Pty; raw: openArray[char]) =
  ## Raw bytes from `tmux -CC` -> the pane's output, appended to `ctlOut`.
  ## Before control mode starts, text passes through a line at a time (the
  ## remote command's own banner, e.g. the attach/new probe).
  for c in raw:
    if not t.ctlActive:
      t.ctlScan.add c
      if t.ctlScan.endsWith(ctlDcs):
        t.ctlOut.add t.ctlScan[0 ..< t.ctlScan.len - ctlDcs.len]
        t.ctlScan = ""
        t.ctlActive = true
        if t.ctlPreIn.len > 0:
          ptWrite(t, t.ctlPreIn); t.ctlPreIn = ""
      elif c == '\n':
        t.ctlOut.add t.ctlScan; t.ctlScan = ""
    elif c == '\n':
      var line = t.ctlLine
      t.ctlLine = ""
      if line.len > 0 and line[^1] == '\r': line.setLen(line.len - 1)
      if line.startsWith("%output "):
        let sp = line.find(' ', 8)          # after "%output %<pane>"
        if sp > 0: ctlUnescape(line[sp + 1 .. ^1], t.ctlOut)
      # %begin/%end/%exit/%window-* ...: protocol chatter, not pane output
    else:
      t.ctlLine.add c

proc readAvail(t: var Pty; b: var array[8192, char]): int =
  ## `ptReadAvail`, through the control-mode adapter when there is one.
  if t.tmuxTarget.len == 0: return ptReadAvail(t, b)
  var raw {.noinit.}: array[8192, char]
  let n = ptReadAvail(t, raw)
  if n > 0: ctlTranslate(t, raw.toOpenArray(0, n - 1))
  if t.ctlOut.len > 0:
    let m = min(t.ctlOut.len, b.len)
    copyMem(addr b[0], addr t.ctlOut[0], m)
    t.ctlOut = t.ctlOut[m .. ^1]
    return m
  if n < 0: -1 else: 0

proc driverLine(s: string): bool =
  ## A session driver's own output: the run call's echo, the BEGIN/END markers,
  ## the ready ping. Every one carries "wkbdrv" (split in the driver's source,
  ## so a definition's echo can't match by accident).
  "wkbdrv" in s.toLowerAscii

proc showOutput(t: var Pty; chunk: string) =
  ## Put new output on the screen grid. A terminal gets it as is; a REPL
  ## session (`driverView`) has its driver lines dropped here, before the
  ## emulator, one line at a time: the unfinished line is shown as it grows
  ## (prompts, progress bars) unless it already looks like a driver line, and
  ## erased if it turns out to be one when it ends -- a prompt the echo of a
  ## run call is typed after goes with it.
  if t.vt == nil: return
  if not t.driverView:
    t.vt.write(chunk); return
  var start = 0
  for i, c in chunk:
    if c != '\n': continue
    t.viewLine.add chunk[start .. i]
    start = i + 1
    if not driverLine(t.viewLine):
      t.vt.write(t.viewLine[t.viewShown .. ^1])
    elif t.viewShown > 0:
      let w = stripAnsi(t.viewLine[0 ..< t.viewShown]).len
      t.vt.write("\r\e[2K")
      for _ in 0 ..< max(0, w - 1) div max(1, t.vt.cols):
        t.vt.write("\e[A\e[2K")                # rows it wrapped onto
    t.viewLine.setLen(0); t.viewShown = 0
  t.viewLine.add chunk[start .. ^1]
  if t.viewLine.len > t.viewShown and not driverLine(t.viewLine):
    t.vt.write(t.viewLine[t.viewShown .. ^1])
    t.viewShown = t.viewLine.len
  if t.viewShown > 16_384 and t.viewShown == t.viewLine.len:
    t.viewLine.setLen(0); t.viewShown = 0      # a \r progress bar that never ends

proc recordOutput(t: var Pty; chunk: string) =
  ## A session's output also goes to `outbuf`; a terminal's only to the grid.
  if t.vt == nil or t.driverView: t.outbuf.add chunk
  showOutput(t, chunk)

proc drain*(t: var Pty): int =
  ## Non-blocking: consume everything available into the screen grid (and a
  ## session's `outbuf`). Returns the number of bytes consumed this call, or -1
  ## if the child is gone.
  var b {.noinit.}: array[8192, char]
  var total = 0
  while true:
    let n = readAvail(t, b)
    if n > 0:
      total += n
      var chunk = newString(n)
      copyMem(addr chunk[0], addr b[0], n)
      if not t.muted: recordOutput(t, chunk)
      # Whoever drains (the live pane's pump or the job poller), the in-flight
      # async job sees every byte -- a single reader, no race for the output.
      if t.tapping: t.tap.add chunk
    elif n < 0: return -1                        # dead
    else: break                                 # nothing more right now
  total

proc pump*(t: var Pty): bool =
  ## Drain the pty; returns true if any new output was consumed (so the pane may
  ## have changed on screen and the caller should redraw).
  let n = drain(t)
  if t.outbuf.len > 200_000:
    t.outbuf = t.outbuf[^120_000 .. ^1]
  n > 0

proc pollOnce*(t: var Pty; acc: var string; mirror = true): int =
  ## One non-blocking read: appends whatever is available right now to `acc`
  ## (and `outbuf` if `mirror`). Returns bytes read (>0), 0 if nothing is
  ## available this instant, or -1 if the child is gone. Never sleeps -- the
  ## shared primitive behind the blocking `readUntil` below and an async,
  ## per-frame waiter (a session's login handshake) that must not block the
  ## single-threaded host while it waits.
  var b {.noinit.}: array[8192, char]
  let n = readAvail(t, b)
  if n > 0:
    var chunk = newString(n)
    copyMem(addr chunk[0], addr b[0], n)
    acc.add chunk
    if mirror: recordOutput(t, chunk)
    return n
  elif n < 0: return -1
  else: return 0

proc readUntil*(t: var Pty; token: string; timeoutMs = 15_000; mirror = true): string =
  ## Block until `token` appears or we time out (poll, so it works on both the
  ## non-blocking fd and the Windows pipe). `mirror` also feeds `outbuf`.
  var waited = 0
  while token notin result:
    let n = pollOnce(t, result, mirror)
    if n > 0: waited = 0
    elif n < 0: break                           # child gone
    else:
      if waited >= timeoutMs: break
      sleep(2); waited += 2

proc closePty*(t: var Pty; quit = "") =
  if not alive(t): return
  if quit.len > 0: feed(t, quit)
  ptClose(t)

proc startPty*(cmd, dir: string; fg, bg: Color): Pty =
  ## Run `cmd` through a real shell (so `||`, pipes, quoting work -- e.g. the
  ## `claude` action's fallback to a fresh chat when `--continue` finds none),
  ## backed by a screen grid.
  result = spawnPty(["/bin/sh", "-c", cmd], dir)
  if result.alive: result.vt = newVTerm(24, 80, fg, bg)

proc useSessionView*(t: var Pty) =
  ## Give a REPL session's Pty the same screen grid a terminal has, shown
  ## through the driver-line filter. The pane sets the theme colours and the
  ## size when it first draws it (`setVtColors`, `setPtySize`).
  if t.vt == nil:
    t.vt = newVTerm(24, 80, color(220, 220, 220), color(0, 0, 0))
  t.driverView = true

proc snapToTail*(t: Pty) =
  ## Scroll the pane's view back to the live output.
  if t.vt != nil: t.vt.viewOffset = 0

proc nudgeRepaint*(t: Pty) =
  ## Ask a full-screen TUI to repaint (used after a hot reload). POSIX SIGWINCHes;
  ## the grid snapshot handles this on all platforms so this is best-effort.
  when not defined(windows):
    if t.master >= 0: discard kill(t.pid, cint(28))

