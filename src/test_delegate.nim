## test_delegate -- `ctl delegate` and agenda dispatch: option limits, the
## claude command line, reports, ledger sums, packets and status parsing.
##   nim c -r --hints:off src/test_delegate.nim

import wkbdelegate
import std/[os, strutils]

block options:
  var o: DelegateOpts
  doAssert parseDelegateArgs("/r", @[], o) == ""
  doAssert o.model == DefaultModel and o.turns == DefaultTurns and o.budget == DefaultBudget
  doAssert o.turns == 0 and o.budget == 0                     # no caps: the subscription
  doAssert parseDelegateArgs("/r", @["--turns", "99", "--budget", "$9"], o) == ""
  doAssert o.turns == 99 and o.budget == 9.0                  # as asked, no ceiling
  doAssert parseDelegateArgs("/r", @["--model", "haiku", "--check", "nim c -r t.nim"], o) == ""
  doAssert o.model == "haiku" and o.check == "nim c -r t.nim"
  doAssert parseDelegateArgs("", @[], o).len > 0               # no directory
  doAssert parseDelegateArgs("rel", @[], o).len > 0            # not absolute
  doAssert parseDelegateArgs("/r", @["--model", "x; rm -rf ~"], o).len > 0
  doAssert parseDelegateArgs("/r", @["--resume", "not a session"], o).len > 0
  doAssert parseDelegateArgs("/r", @["--check", "a) b"], o).len > 0
  doAssert parseDelegateArgs("/r", @["--turns"], o).len > 0
  doAssert parseDelegateArgs("/r", @["--budget", "0"], o).len > 0
  doAssert parseDelegateArgs("/r", @["--bogus"], o).len > 0

block commandLine:
  var o: DelegateOpts
  doAssert parseDelegateArgs("/r", @["--check", "make test", "--resume", "0b7c-12"], o) == ""
  let a = claudeArgs(o)
  doAssert a[0] == "-p" and "--max-turns" notin a and "--max-budget-usd" notin a
  var capped: DelegateOpts
  doAssert parseDelegateArgs("/r", @["--turns", "12", "--budget", "0.5"], capped) == ""
  let c = claudeArgs(capped)
  doAssert c[c.find("--max-turns") + 1] == "12" and c[c.find("--max-budget-usd") + 1] == "0.50"
  doAssert a[a.find("--resume") + 1] == "0b7c-12"
  let t = a.find("--allowedTools")
  doAssert t > 0 and a[t + 1 .. ^1] == @["Read", "Glob", "Grep", "Edit", "Write", "Bash(make test)"]
  let s = delegateScript("/bin/wkb", "/bin/claude", o, "/c/b.md", "/c/o.json", "/c/e.err")
  doAssert s.startsWith("( unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN; cd '/r' && '/bin/claude' '-p'")
  doAssert s.endsWith(" )")
  doAssert "< '/c/b.md' > '/c/o.json' 2> '/c/e.err'; '/bin/wkb' delegate-report" in s
  doAssert shq("it's") == "'it'\\''s'"

block report:
  let ok = readOutcome("""{"type":"result","subtype":"success","is_error":false,
    "result":"changed foo","session_id":"ab-12","total_cost_usd":0.2134,"num_turns":5,
    "permission_denials":[]}""", "")
  doAssert ok.status == "ok" and ok.session == "ab-12" and ok.turns == 5
  let r = formatReport(ok, 0.5, " M src/a.nim\n")
  doAssert r.startsWith("delegate: ok\n") and "cost:     $0.21 of $0.50" in r
  doAssert "  M src/a.nim" in r and "result:\n  changed foo" in r
  doAssert "cost:     $0.21   turns: 5" in formatReport(ok, 0, "")   # no cap: no "of $"
  let maxed = readOutcome("""{"subtype":"error_max_turns","is_error":true,"session_id":"x",
    "total_cost_usd":0.4,"num_turns":8,"permission_denials":[{"tool_name":"Bash"}]}""", "")
  doAssert maxed.status == "failed (error_max_turns); denied: Bash"
  let none = readOutcome("", "claude: not logged in\n")
  doAssert none.status == "failed (no output)" and "not logged in" in none.text
  doAssert formatReport(none, 0.5, "").contains("changed:  (nothing)")
  doAssert shorten("a\nb\nc\nd", 2) == "a\nb\n... (2 more lines)"

block ledger:
  let l = "t\t/r/.wkb-agents/a\tsonnet\ts1\t0.2000\t3\tok\n" &
          "t\t/r/.wkb-agents/a/src\tsonnet\ts2\t0.1000\t2\tok\n" &
          "t\t/r/.wkb-agents/ab\tsonnet\ts3\t0.4000\t2\tok\n" &
          "garbage line\n"
  doAssert abs(spentUnder(l, "/r/.wkb-agents/a") - 0.3) < 1e-9    # not .../ab
  doAssert abs(spentUnder(l, "/r/.wkb-agents/a/") - 0.3) < 1e-9
  doAssert spentUnder(l, "/elsewhere") == 0.0

block dispatchHelpers:
  let s = slugify("Header bar: double-click [[x][does]] NOT maximize!", 12, "/r/a.org")
  doAssert s.startsWith("header-bar-double-click-x-does-not-maxim")
  doAssert s != slugify("Header bar: double-click [[x][does]] NOT maximize!", 13, "/r/a.org")
  doAssert slugify("???", 1, "f").startsWith("item-")
  let text = "* TODO one\n:PROPERTIES:\n:CHECK: make test\n:BUDGET: 0.25\n:END:\n" &
             "Body text.\n** TODO child\nnot mine\n"
  let body = headingBody(text, 1)
  doAssert body.endsWith("Body text.") and "child" notin body
  doAssert bodyProperty(body, "check") == "make test"
  doAssert bodyProperty(body, "BUDGET") == "0.25" and bodyProperty(body, "AGENT") == ""
  doAssert headingBody("* TODO a\n* TODO b\n", 1) == ""
  doAssert headingBody("## TODO a\nmd body\n### b\nnot mine\n", 1) == "md body"
  doAssert headingBody("* TODO a\n#+begin_src r\nx\n#+end_src\n", 1).endsWith("#+end_src")
  let it = DispatchItem(file: "/r/a.org", line: 1, headline: "* TODO one", title: "one",
                        body: body, root: "/r", worktree: "/r/.wkb-agents/one-1",
                        branch: "agenda/one-1", check: "make test", budget: 0.25)
  let p = dispatchPacket(it)
  doAssert "task-agenda-item.md" in p and "file:     /r/a.org:1" in p
  doAssert "check:    make test\n" in p                         # 3code reads it here
  doAssert "wkbenchless ctl delegate --check 'make test' < brief.md" in p
  doAssert checkUsable("make test") and not checkUsable("a) b") and not checkUsable("a\nb")
  doAssert "at most $0.25" in p and "  Body text." in p
  var free = it
  free.budget = 0
  doAssert "no turn or dollar cap" in dispatchPacket(free)
  let sc = dispatchScript("/bin/wkb", "/bin/3code", "m.x", it, "/c/p", "/r/.wkb-agents/one-1.log",
                          "/r/.wkb-agents/log.org")
  doAssert sc.startsWith("( cd '/r'") and sc.endsWith("\n)")
  doAssert "'/bin/3code' -x --no-sandbox -m 'm.x' \"$(cat '/c/p')\" < /dev/null" in sc
  doAssert "< /dev/null 2>&1 | tee '/r/.wkb-agents/one-1.log'" in sc
  let si = dispatchScript("/bin/wkb", "/bin/3code", "", it, "/c/p", "/r/.wkb-agents/one-1.log",
                          "/r/.wkb-agents/log.org", interactive = true)
  doAssert "'/bin/3code' -x --no-sandbox -i \"$(cat '/c/p')\" 2>&1 | tee" in si, si
  doAssert "< /dev/null" notin si and ":q or Ctrl-D" in si
  doAssert "worktree add -q -b 'agenda/one-1' '/r/.wkb-agents/one-1' HEAD" in sc

block agentStatus:
  doAssert stripAnsi("\e[36m\e[1mhi\e[0m\r\nthere\rTHERE\n") == "hi\nTHERE\n"
  # 3code's reasoning ticker quotes the format before the answer: the last wins
  let run = "\e[2mthinking: reply STATUS: done and SUMMARY:\e[0m\r\n" &
            "\e[1mSTATUS: review\e[0m\r\nSUMMARY: fixed it\r\nDELEGATED: 0b7c-1\r\n"
  let st = parseAgentStatus(run)
  doAssert st.status == "review" and st.summary == "fixed it" and st.delegated == "0b7c-1"
  let md = parseAgentStatus("**STATUS: done**\n`SUMMARY: ok`\n")
  doAssert md.status == "done" and md.summary == "ok" and md.delegated == "none"
  # a real 3code run: a bullet before STATUS, the answer redrawn as it
  # streams, the summary wrapped onto an indented line, spinner lines between
  let real = "\xe2\x97\x8f STATUS: done\n\n  SUMMARY: Added `proc\n" &
    "\xe2\xa0\x8b \xe2\x97\x8b3% \xe2\x86\x9315 0\n" &
    "  SUMMARY: Added proc triple*(x: int): int = x * 3 to mathx.nim, exported like\n" &
    "  double. Test passes.\n  \xe2\x97\x8b3% \xe2\x86\x9338\n\n  DELEGATED: none\n"
  let rs = parseAgentStatus(real)
  doAssert rs.status == "done", rs.status
  doAssert rs.summary == "Added proc triple*(x: int): int = x * 3 to mathx.nim, exported like double. Test passes.", rs.summary
  doAssert rs.delegated == "none"
  let crashed = parseAgentStatus("404 page not found (code 404)\n")
  doAssert crashed.status == "blocked" and "without a STATUS" in crashed.summary
  let e = logEntry(st, "one", "/r/a.org", 1, "/r/w", "agenda/one", "/r/w.log",
                   " M a.nim\n", "2026-12-09 Wed 10:14")
  doAssert e.startsWith("* REVIEW one\n:PROPERTIES:\n:ITEM: [[file:/r/a.org::1]]\n")
  doAssert ":DELEGATED: 0b7c-1\n" in e and "[2026-12-09 Wed 10:14] fixed it\n" in e
  doAssert "#+begin_example\n M a.nim\n#+end_example\n" in e

echo "delegate ok"

block sandbox:
  let tmp = getTempDir() / "wkb-test-sandbox-" & $getCurrentProcessId()
  createDir(tmp)
  writeFile(tmp / ".sandbox", "# extra paths\nreadonly ~/lib/pkgs\nallow ./out\nallow api.example.com\n" &
                              "readonly /opt/tools/\ndeny /etc\n")
  let pol = repoPolicy(tmp, "/w/t")
  doAssert pol.ro == @[expandTilde("~/lib/pkgs"), "/opt/tools"]
  doAssert pol.rw == @["/w/t/out"]                          # hosts and deny are 3code's
  doAssert repoPolicy(tmp / "none", "/w").rw.len == 0
  let sb = agentSandbox("/bin/3code", tmp, "/w/t", @["/bin/sh"], @["/home/x/.claude"], @[])
  doAssert sb.startsWith("'/bin/3code' sandbox restrict '/w/t' '/tmp' '/var/tmp' '/home/x/.claude' '/w/t/out' \"$gd\" --ro '" & tmp & "'")
  doAssert sb.endsWith(" --") and "'/opt/tools'" in sb and "'" & expandTilde("~/.nimble") & "'" in sb
  let ms = mirrorScript("/r", "/r/.wkb-agents/x")
  doAssert "for e in '/r/deps'/*; do ln -s \"$e\" '/r/.wkb-agents/x/deps'/; done" in ms
  doAssert "cp '/r/nim.cfg' '/r/.wkb-agents/x/nim.cfg'" in ms
  doAssert "ls-files --error-unmatch 'deps'" in ms                # tracked folders are left alone
  var o: DelegateOpts
  doAssert parseDelegateArgs("/r", @[], o) == ""
  let ds = delegateScript("/bin/wkb", "/bin/claude", o, "/c/b.md", "/c/o.json", "/c/e.err", sb)
  doAssert "cd '/r' && gd=$(git -C '/r' rev-parse --absolute-git-dir 2>/dev/null) || gd=/nonexistent; '/bin/3code' sandbox restrict" in ds
  doAssert " -- '/bin/claude' '-p'" in ds
  removeDir(tmp)
