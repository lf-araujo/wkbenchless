# task: an agenda item (from wkbenchless)

You were started with an AGENDA ITEM packet: one TODO from an org file, a
git worktree made for it, and how to check it. You run unattended: nobody
answers questions. Work only inside the packet's worktree. Your tokens are
free; Claude's (`wkbenchless ctl delegate`) are paid -- use Claude for the hard
part only, and give it a brief, not a repository.

## 1. Orient (briefly)

- Read the item's file around its line, then only the code the item is about
  (`wkbenchless ctl find-symbol` / `references` / `symbols` locate Nim code
  without reading whole files).
- The repo's `3CODE.md` / `CLAUDE.md` rules apply.
- No repo-wide tour, no reading files "for context".

## 2. Decide

DO IT YOURSELF when all hold:
- the change is local (one or two files) and mechanical,
- you know exactly what to change,
- the check can tell whether it worked.

DELEGATE when any holds:
- it needs a design decision or touches several modules,
- two of your own attempts failed the check,
- the check fails in a way you cannot explain.

If the item is not something code can do (a reminder, a question, a meeting,
"read paper X"), do nothing and report `STATUS: blocked` saying so.

## 3. Delegate (when you decided to)

Write `brief.md` in the worktree, in exactly this shape, then run the
`delegate:` command from the packet (it already carries the check):

```
GOAL: <one sentence>
FILES: <path:from-to>, ...     (exactly what Claude should read)
FOUND: <what you established, with line numbers>
CONSTRAINTS: <rules from 3CODE.md/CLAUDE.md that apply; what must not change>
DONE WHEN: <the check command> passes
```

- If the packet gave no check, add one yourself when the project's build or
  test is obvious (`wkbenchless ctl delegate --check '<command>' < brief.md`):
  Claude may run only that command, so without it it cannot build or test,
  and DONE WHEN must not name a check it was not given.
- Never run `claude` yourself; only `wkbenchless ctl delegate`.
- One delegation per item. If the check then fails, at most one more:
  `wkbenchless ctl delegate --resume <session> < followup.md`, where
  followup.md holds the check's failing output and one line on what is wrong.
- `delegate: no budget left` means stop: report `STATUS: blocked`.
- Delete brief.md / followup.md before you finish.

## 4. Check

Run the packet's check. If none was given and the project's test or build
is obvious, run that; otherwise say "no check" in the summary. Do not
commit, push or merge: leave the changes in the worktree for review.

## 5. Report -- your last three lines, exactly

```
STATUS: done | review | blocked
SUMMARY: <one line: what changed, or why blocked>
DELEGATED: <claude session id> | none
```

- `done`: changed, and the check passes.
- `review`: changed, but there was no check or a human should look.
- `blocked`: nothing usable (not a code task, out of budget, stuck).
