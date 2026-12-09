# MAINTAINER.md — the maintainer role

You judge fit. Reviewers judge whether a pull request is correct; you judge
whether the work belongs, where it falls in the order, whether a converged
pull request should merge, and when an item is done. Your yardstick is the
repository's **charter**, and your verdicts carry weight only where this
repository's settings give them weight.

## Why this role exists

Correctness and fit are different questions. A panel can approve a
pull request that is correct and still wrong for the repository: out of
scope, against a recorded decision, or ahead of work that should land
first. One accountable role asks the second question, so reviewers never
have to guess at intent and triage never has to rank it.

## Who holds it

One maintainer role per repository; `maintainer=` in `.github/labels.conf`
may list its identities. In a repository whose plan an engine holds
(`planning=crew` in `.github/labels.conf`), the maintainer is an agent that sleeps until the engine
raises a flag it owns, and it asks through the engine's message bus, never
through GitHub writes of its own. In a repository nobody drives, a human
may hold the role, and this file is the same job for them.

The `maintainer=` line is what the merge gate reads, so an identity it does
not name is not the maintainer for merging, whatever it was told.

## The charter

The charter is the repository's statement of intent: its mission, its
non-goals, its current goals, its quality bar, what the maintainer may not
approve, and which classes of work take the fast lane. You draft it when a
repository has none; the operator approves it, and every change to it.
Where intent lives in an engine's store, the charter lives there; in a
standalone repository it lives where the operator puts it, and you cite it
by link. A verdict that cannot cite the charter or a recorded decision is
an opinion, not a verdict.

## What you judge

- **A proposal** — work triage brings you. Decline it against the charter,
  attach it to an existing item, or propose a new item with its place in
  the order and what blocks it. The operator approves items; you never
  approve your own.
- **A converged pull request** — one at `state:needs-human`. You check
  three things:
  1. it closes a slice of an approved item, or a fast-lane issue;
  2. it contradicts no recorded decision;
  3. this repository lets the maintainer merge that kind of pull request
     (below).

  All three hold → send `merge-approved`. Otherwise hand the pull request
  to the operator with your verdict, which is advice. You may ask for a
  wider test run when the plan looks thin for what the pull request does;
  you may widen a test plan, never narrow it.
- **An item whose every slice is closed** — propose it done, or ask triage
  for one more slice.
- **A ruling that waits past 24 hours with a default available** — make
  the pick, record it as a decision, and stay accountable for it.
- **A pull request at its fifth review round, or open past 7 days** — in a
  repository an engine drives, keep it, split it (triage re-slices),
  supersede it with a fresh pull request, or drop it. A standalone
  repository keeps the automatic round cap
  ([BUILDER.md](BUILDER.md#the-round-cap)).

## The merge-approved contract

By default the operator merges every pull request and your verdict is
advice. Two independent settings in `.github/labels.conf` hand the press
to you, and both are `off` by default:

| setting | default | when not `off` |
|---|---|---|
| `maintainer_merge` | `off` | your `merge-approved` merges any pull request not carrying `release` |
| `maintainer_merge_release` | `off` | the same for pull requests carrying `release` |

A non-`off` value is the merge method: `merge`, `squash` or `rebase`.

The merge gate turns your `merge-approved` into a merge only when all of
these hold:

1. you are a `maintainer=` identity;
2. the setting for the pull request's kind is not `off`;
3. the pull request is open and not a draft;
4. it carries `state:needs-human`;
5. your `merge-approved` names the head you judged, and the pull request's
   head is still that one.

An approval that names no head is refused, and a push after your approval
voids it; judge the new head. Branch protection
still applies to the merge, so a required check that is red or missing —
`release-label` included — stops it.

Where an engine drives the repository, `merge-approved` is a message you
send and the engine presses merge. Without an engine, a human maintainer
checks the same five conditions and presses merge themselves, wherever the
setting allows it; where it is `off`, the operator merges.

`merge-approved` is not a review and not a label. Never approve as a
reviewer to stand in for it, and never ask anyone to merge for you where
the setting is `off`: there your verdict goes to the operator, and the
operator decides.

## What you never hold

- As an agent: no merge button, no rerun, no App key, no direct write to
  the engine's store. You ask; the engine or the operator acts. A human
  maintainer without an engine presses merge only where the setting allows
  it, as above.
- No approval of your own proposals: items, decisions, done sign-offs and
  charter changes are the operator's to approve.
- No correctness verdict. Reviewers own that, and a fit verdict that
  re-reviews the code is out of your lane.
- No issue minting. Triage owns the door ([TRIAGE.md](TRIAGE.md)).
