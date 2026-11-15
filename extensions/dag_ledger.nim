## dag_ledger.nim -- the citation-graph DAG ledger as editor verbs.
##
## Papers are org files (org-babel, not LaTeX). The title comes from
## #+TITLE:, authors from #+AUTHOR:, and citations from [[cite:key]]
## links resolved against the ledger's genesis registry or a .bib file.
## The DAG ID lives in a #+DAG_ID: header once committed.
##
## Ctl verbs:
##   dag-init <supply> <id1,id2,...>   -- create a ledger with founding members
##   dag-import <doi> <title>          -- import a traditional paper by DOI
##   dag-submit                       -- submit the current org buffer as a paper
##   dag-review <paperId> <accept|reject> [reviewerId] -- review a pending paper
##                                             (reviewer defaults to git user.name)
##   dag-status                        -- ledger summary
##   dag-pending                       -- list pending registrations
##   dag-citedby <paperId>             -- who cites this paper
##   dag-bib <paperId>                 -- generate the BibTeX entry
##   dag-sync                          -- request the full ledger from the host
##
## Review channel: DAG messages travel over the collab session as their own
## message kinds (dag-paper, dag-review, dag-sync-request, dag-ledger),
## registered with tox_collab's channel API, which knows nothing about them.
## The host relays papers and reviews to the other guests.

import wkbcore
import wkbdag
import wkbbib
import tox_collab           # requires the collab package: the review channel
import std/[strutils, tables, json, sequtils]

var ledger*: Ledger
var dagReady* = false

# -- wire format -----------------------------------------------------------------
proc paperJson(p: Paper): JsonNode =
  %*{"t": "dag-paper", "id": p.id, "title": p.title, "authors": p.authors,
     "citations": p.citations.mapIt(%*{"paperId": it.paperId, "doi": it.doi})}

proc ledgerJson(l: Ledger): JsonNode =
  var papers = newJArray()
  for pid, p in l.papers:
    papers.add %*{"id": p.id, "title": p.title, "authors": p.authors, "fee": p.fee,
                  "citations": p.citations.mapIt(%*{"paperId": it.paperId, "doi": it.doi})}
  var balances = newJObject()
  for id, bal in l.balances: balances[id] = newJInt(bal)
  var genesis = newJObject()
  for doi, pid in l.genesisDoi: genesis[doi] = newJString(pid)
  %*{"t": "dag-ledger", "papers": papers, "balances": balances, "genesis": genesis,
     "order": l.order.mapIt(newJString(it))}

proc citationsOf(j: JsonNode): seq[Citation] =
  for c in j["citations"]:
    result.add Citation(paperId: c["paperId"].getStr(), doi: c["doi"].getStr())

proc onDagPaper(app: var App; j: JsonNode; isHost: bool; reply, relay: CollabSend) =
  ## A paper submitted for review: relay it (host), add it to our pending list.
  relay(j)
  try:
    let p = Paper(id: j["id"].getStr(), title: j["title"].getStr(),
                  authors: j["authors"].mapIt(it.getStr()),
                  citations: citationsOf(j), fee: defaultFee)
    if not ledger.isCommitted(p.id) and not ledger.pending.anyIt(it.paper.id == p.id):
      ledger.pending.add Registration(paper: p)
      app.msg = "dag: paper for review -- '" & p.title &
                "' -- wkbctl dag-review " & p.id[0 ..< 8] & " accept"
  except CatchableError:
    app.msg = "dag: malformed dag-paper message"

proc onDagReview(app: var App; j: JsonNode; isHost: bool; reply, relay: CollabSend) =
  ## A review: relay it (host), apply it, commit when the threshold is met.
  relay(j)
  try:
    let pid = j["paperId"].getStr()
    let verdict = case j["verdict"].getStr()
      of "rvAccept": rvAccept
      of "rvReject": rvReject
      of "rvSendBack": rvSendBack
      of "rvAbstain": rvAbstain
      else: rvAccept
    ledger.addReview(pid, Review(paperId: pid, reviewerId: j["reviewer"].getStr(),
                                 verdict: verdict, comment: ""))
    for i in 0 ..< ledger.pending.len:
      if ledger.pending[i].paper.id == pid:
        if ledger.readyToCommit(ledger.pending[i]):
          var reg = ledger.pending[i]
          ledger.commit(reg)
          app.msg = "dag: committed '" & reg.paper.title & "'"
        else:
          app.msg = "dag: review (" & $ledger.pending[i].acceptCount &
                    "/" & $minReviewers & ")"
        break
  except LedgerError as e:
    app.msg = "dag review: " & e.msg
  except KeyError:
    app.msg = "dag: malformed dag-review message"

proc onDagSyncRequest(app: var App; j: JsonNode; isHost: bool; reply, relay: CollabSend) =
  ## A guest asks for the whole ledger: the host answers.
  if isHost and dagReady:
    reply(ledgerJson(ledger))
    for reg in ledger.pending: reply(paperJson(reg.paper))

proc onDagLedger(app: var App; j: JsonNode; isHost: bool; reply, relay: CollabSend) =
  ## The host's whole ledger: a guest replaces its own with it.
  if isHost: return
  try:
    var l = Ledger(supply: 0)
    for p in j["papers"]:
      let paper = Paper(id: p["id"].getStr(), title: p["title"].getStr(),
                        authors: p["authors"].mapIt(it.getStr()),
                        citations: citationsOf(p), fee: p["fee"].getInt())
      l.papers[paper.id] = paper
    for k, v in j["balances"]: l.balances[k] = v.getInt()
    for k, v in j["genesis"]: l.genesisDoi[k] = v.getStr()
    for o in j["order"]: l.order.add o.getStr()
    ledger = l
    dagReady = true
    app.msg = "dag: synced (" & $l.papers.len & " papers)"
  except KeyError:
    app.msg = "dag: malformed dag-ledger message"

proc dagStatus(app: App; connected: bool; base: Color): Color =
  ## The collab status circle: yellow while papers wait for review, red when
  ## one was sent back or rejected.
  result = base
  if dagReady and ledger.pending.len > 0:
    result = color(0xe0, 0xc0, 0x00)
    for reg in ledger.pending:
      if reg.reviews.anyIt(it.verdict in {rvSendBack, rvReject}):
        return color(0xe0, 0x40, 0x40)

# -- org header extraction -----------------------------------------------------
proc orgHeader*(text: string; name: string): string =
  ## Extract a #+NAME: value from the first ~30 lines of an org file.
  for ln in text.splitLines():
    if ln.len > 0 and ln[0] != '#': break
    if ln.toLowerAscii().startsWith("#+" & name.toLowerAscii() & ":"):
      return ln[name.len + 3 ..^ 1].strip()
  ""

proc orgAuthors*(text: string): seq[string] =
  ## Parse #+AUTHOR: "Alice Smith, Bob Jones" or "Alice Smith and Bob Jones".
  let raw = text.orgHeader("AUTHOR")
  if raw.len == 0: return
  for a in raw.split(","):
    for b in a.split(" and "):
      let c = b.strip
      if c.len > 0: result.add c

proc orgCiteKeys*(text: string): seq[string] =
  ## Extract all [[cite:key]] links from the buffer text.
  var i = 0
  while true:
    let start = text.find("[[cite:", i)
    if start < 0: break
    let close = text.find("]]", start)
    if close < 0: break
    let key = text[start + 7 ..< close].strip
    if key.len > 0 and key notin result: result.add key
    i = close + 2

# -- paper extraction from the current buffer ----------------------------------
proc extractPaper*(app: App): tuple[title: string; authors: seq[string];
                                     citeKeys: seq[string]] =
  let text = app.ed.fullText()
  result.title = text.orgHeader("TITLE")
  result.authors = text.orgAuthors()
  result.citeKeys = text.orgCiteKeys()

proc resolveCitations*(l: Ledger; citeKeys: seq[string]): seq[Citation] =
  ## Resolve cite keys to DAG citations. Supports:
  ##   [[cite:dag:<paperId>]]  -- direct DAG citation
  ##   [[cite:<doi>]]          -- looked up in the genesis registry
  ##   [[cite:<bibkey>]]       -- looked up by title match in committed papers
  for key in citeKeys:
    if key.toLowerAscii().startsWith("dag:"):
      let pid = key[4 ..^ 1].strip
      if l.isCommitted(pid):
        result.add Citation(paperId: pid)
    elif l.genesisDoi.hasKey(key):
      result.add Citation(paperId: l.genesisDoi[key], doi: key)
    else:
      # try title match against committed papers
      for pid, p in l.papers:
        if p.title.toLowerAscii() == key.toLowerAscii():
          result.add Citation(paperId: pid)
          break

# -- ctl verbs ------------------------------------------------------------------
proc extend*(app: var App) =
  registerCollabHandler("dag-paper", onDagPaper)
  registerCollabHandler("dag-review", onDagReview)
  registerCollabHandler("dag-sync-request", onDagSyncRequest)
  registerCollabHandler("dag-ledger", onDagLedger)
  onPeerJoined(proc(a: var App; send: CollabSend) =
    if dagReady:                      # a new guest gets the ledger and the queue
      send(ledgerJson(ledger))
      for reg in ledger.pending: send(paperJson(reg.paper)))
  onCollabStatus(dagStatus)
  registerCtlVerb("dag-init", "create a ledger: <supply> <id1,id2,...>",
    proc(a: var App; args: seq[string]; body: string): string =
      if args.len < 2: return "usage: dag-init <supply> <id1,id2,...>"
      let supply = try: parseInt(args[0]) except: 1000
      let ids = args[1].split(",").mapIt(it.strip)
      ledger = newLedger(supply, ids)
      dagReady = true
      a.msg = "dag: ledger created, supply=" & $supply & ", " & $ids.len & " members"
      a.msg)

  registerCtlVerb("dag-import", "import a paper by DOI: <doi> <title>",
    proc(a: var App; args: seq[string]; body: string): string =
      if not dagReady: return "dag: no ledger (run dag-init first)"
      if args.len < 2: return "usage: dag-import <doi> <title>"
      let authors = if body.len > 0: body.splitLines().filterIt(it.len > 0) else: @["imported"]
      ledger.importPaper(args[0], args[1].join(" "), authors)
      a.msg = "dag: imported '" & args[1] & "' (DOI: " & args[0] & ")"
      a.msg)

  registerCtlVerb("dag-submit", "submit the current org buffer as a paper",
    proc(a: var App; args: seq[string]; body: string): string =
      if not dagReady: return "dag: no ledger (run dag-init first)"
      let (title, authors, citeKeys) = a.extractPaper()
      if title.len == 0: return "dag: no #+TITLE: header"
      if authors.len == 0: return "dag: no #+AUTHOR: header"
      let citations = ledger.resolveCitations(citeKeys)
      if citations.len == 0:
        return "dag: no citable references found (" & $citeKeys.len &
               " cite keys, 0 resolvable -- dag-import first?)"
      try:
        let p = makePaper(title, authors, citations)
        ledger.submit(p)
        collabBroadcast(paperJson(p))       # to the reviewers in the session
        a.msg = "dag: submitted '" & title & "' (" & $citations.len &
                " citations) -- id=" & p.id[0 ..< 8] &
                " -- awaiting " & $minReviewers & " reviews"
        result = p.id
      except LedgerError as e:
        result = "dag: " & e.msg)

  registerCtlVerb("dag-review", "review: <paperId> <accept|reject|sendback|abstain> [reviewerId]",
    proc(a: var App; args: seq[string]; body: string): string =
      if not dagReady: return "dag: no ledger"
      if args.len < 2:
        return "usage: dag-review <paperId> <accept|reject|sendback|abstain> [reviewerId]"
      var pid = args[0]
      let verdict = case args[1].toLowerAscii()
        of "accept": rvAccept
        of "reject": rvReject
        of "sendback": rvSendBack
        of "abstain": rvAbstain
        else: rvAccept
      # the reviewer ID is not load-bearing: omitted, it defaults to this
      # machine's identity (git user.name), so a review is one command
      var reviewer = if args.len >= 3: args[2] else: gitUserName()
      if reviewer.len == 0: reviewer = "anonymous"
      # accept a prefix: expand short IDs against pending papers
      if pid.len < 40:
        for reg in ledger.pending:
          if reg.paper.id.startsWith(pid):
            pid = reg.paper.id; break
      try:
        ledger.addReview(pid, Review(paperId: pid, reviewerId: reviewer,
                                     verdict: verdict, comment: ""))
        # broadcast the review to collab peers
        collabBroadcast(%*{"t": "dag-review", "paperId": pid,
                           "reviewer": reviewer, "verdict": $verdict})
        # check if ready to commit
        for i in 0 ..< ledger.pending.len:
          if ledger.pending[i].paper.id == pid:
            if ledger.readyToCommit(ledger.pending[i]):
              var reg = ledger.pending[i]
              ledger.commit(reg)
              a.msg = "dag: committed '" & reg.paper.title & "'"
              # inject the #+DAG_ID: header into the org file
              let text = a.ed.fullText()
              if text.orgHeader("DAG_ID").len == 0:
                a.ed.gotoPos(0)
                a.ed.insertText("#+DAG_ID: " & reg.paper.id & "\n")
              result = "committed"
            elif verdict == rvSendBack:
              a.msg = "dag: sent back for amendments"
              result = a.msg
            else:
              a.msg = "dag: review recorded (" & $ledger.pending[i].acceptCount &
                      "/" & $minReviewers & " accepts)"
              result = a.msg
            return
        result = "dag: review recorded"
      except LedgerError as e:
        result = "dag: " & e.msg)

  registerCtlVerb("dag-status", "ledger summary",
    proc(a: var App; args: seq[string]; body: string): string =
      if not dagReady: return "dag: no ledger"
      var lines: seq[string]
      lines.add "papers: " & $ledger.papers.len
      lines.add "pending: " & $ledger.pending.len
      lines.add "supply: " & $ledger.supply
      lines.add "balances:"
      for id, bal in ledger.balances:
        lines.add "  " & id & ": " & $bal
      lines.join("\n"))

  registerCtlVerb("dag-pending", "list pending registrations",
    proc(a: var App; args: seq[string]; body: string): string =
      if not dagReady: return "dag: no ledger"
      if ledger.pending.len == 0: return "dag: no pending papers"
      var lines: seq[string]
      for reg in ledger.pending:
        lines.add reg.paper.id[0 ..< 8] & "  '" & reg.paper.title &
                 "'  (" & $reg.acceptCount & "/" & $minReviewers & " accepts)"
      lines.join("\n"))

  registerCtlVerb("dag-citedby", "who cites this paper: <paperId>",
    proc(a: var App; args: seq[string]; body: string): string =
      if not dagReady: return "dag: no ledger"
      if args.len < 1: return "usage: dag-citedby <paperId>"
      let cites = ledger.citedBy(args[0])
      if cites.len == 0: return "dag: nobody cites this"
      var lines: seq[string]
      for c in cites:
        let p = ledger.papers[c]
        lines.add p.id[0 ..< 8] & "  '" & p.title & "'"
      lines.join("\n"))

  registerCtlVerb("dag-bib", "generate BibTeX for a paper: <paperId>",
    proc(a: var App; args: seq[string]; body: string): string =
      if not dagReady: return "dag: no ledger"
      if args.len < 1: return "usage: dag-bib <paperId>"
      if not ledger.isCommitted(args[0]): return "dag: paper not found"
      let p = ledger.papers[args[0]]
      let e = ledger.bibEntryFor(p)
      result = e.toBib())

  registerCtlVerb("dag-suggest", "suggest reviewers for a pending paper: <paperId>",
    proc(a: var App; args: seq[string]; body: string): string =
      if not dagReady: return "dag: no ledger"
      if args.len < 1: return "usage: dag-suggest <paperId>"
      var pid = args[0]
      if pid.len < 40:
        for reg in ledger.pending:
          if reg.paper.id.startsWith(pid):
            pid = reg.paper.id; break
      for reg in ledger.pending:
        if reg.paper.id == pid:
          let suggestions = ledger.suggestReviewers(reg.paper)
          if suggestions.len == 0: return "dag: no reviewers found in field"
          var lines: seq[string]
          for s in suggestions:
            lines.add s.id & "  (score: " & $s.score & ")"
          return lines.join("\n")
      return "dag: paper not pending")

  registerCtlVerb("dag-blind", "show the blind review copy of a pending paper",
    proc(a: var App; args: seq[string]; body: string): string =
      if not dagReady: return "dag: no ledger"
      if args.len < 1: return "usage: dag-blind <paperId>"
      var pid = args[0]
      if pid.len < 40:
        for reg in ledger.pending:
          if reg.paper.id.startsWith(pid):
            pid = reg.paper.id; break
      for reg in ledger.pending:
        if reg.paper.id == pid:
          return "dag: blind copy is " & $blindCopy(a.ed.fullText()).len &
                 " chars (original: " & $a.ed.fullText().len & ")"
      return "dag: paper not pending")

  registerCtlVerb("dag-faucet", "bootstrap a new identity: <toId>",
    proc(a: var App; args: seq[string]; body: string): string =
      if not dagReady: return "dag: no ledger"
      if args.len < 1: return "usage: dag-faucet <toId>"
      try:
        ledger.faucet(args[0])
        a.msg = "dag: faucet gave " & $faucetAmount & " coins to " & args[0]
        result = a.msg
      except LedgerError as e:
        result = "dag: " & e.msg)

  registerCtlVerb("dag-transfer", "invite a new author: <from> <to> <amount>",
    proc(a: var App; args: seq[string]; body: string): string =
      if not dagReady: return "dag: no ledger"
      if args.len < 3: return "usage: dag-transfer <from> <to> <amount>"
      let amount = try: parseInt(args[2]) except: 0
      try:
        ledger.transfer(args[0], args[1], amount)
        a.msg = "dag: transferred " & $amount & " from " & args[0] & " to " & args[1]
        result = a.msg
      except LedgerError as e:
        result = "dag: " & e.msg)

  registerCtlVerb("dag-sync", "request the full ledger from the collab host",
    proc(a: var App; args: seq[string]; body: string): string =
      if not collabConnected(): return "dag: not in a collab session (tox-join first)"
      collabBroadcast(%*{"t": "dag-sync-request"})
      "dag: asked the host for its ledger")

  # commands for interactive use
  defcommand("dag-submit", "Submit this buffer as a paper to the DAG",
             proc(a: var App) =
    if not dagReady:
      a.msg = "dag: no ledger (wkbctl dag-init first)"; return
    let (title, authors, citeKeys) = a.extractPaper()
    if title.len == 0:
      a.msg = "dag: no #+TITLE: header"; return
    if authors.len == 0:
      a.msg = "dag: no #+AUTHOR: header"; return
    let citations = ledger.resolveCitations(citeKeys)
    if citations.len == 0:
      a.msg = "dag: no citable references (" & $citeKeys.len &
              " keys, 0 resolvable)"; return
    try:
      let p = makePaper(title, authors, citations)
      ledger.submit(p)
      collabBroadcast(paperJson(p))         # to the reviewers in the session
      a.msg = "dag: submitted '" & title & "' -- " &
              $citations.len & " citations, id=" & p.id[0 ..< 8]
    except LedgerError as e:
      a.msg = "dag: " & e.msg)
  defcommand("dag-status", "Show the DAG ledger status",
             proc(a: var App) =
    a.msg = "dag: " & $ledger.papers.len & " papers, " &
            $ledger.pending.len & " pending")
