# Review Ryker's behavior

Read this before selecting improvements. The unit of review is a request and what Ryker
actually did for it, including later corrections. A completed turn, accepted response or
delivered message is not proof that the request was handled well.

## Inspect the trajectory

Start with explicit corrections, repeated questions, unfinished commitments, unnecessary
approval requests and costly or slow work. Also inspect ordinary delivered answers and
apparently successful requests: error logs cannot reveal a confident but unhelpful answer.
For a small window, review every retained trajectory. Otherwise describe the sample and
include distinct work types and outcomes; do not select only failures or only the latest reply.

For each reviewed case, establish from retained evidence:

- What the person wanted, their constraints and the authority they had already given.
- What Ryker knew at that point: the frozen submission, available tools and recalled memory.
- What it actually did: routing, calls and results, attempts, waits and corrections.
- What reached the person and what outcome it established; distinguish a draft from delivery.
- What the person had to repeat, correct, approve or fetch afterward, and whether that was
  necessary. Later knowledge must not be treated as something Ryker already knew.

Use these questions to look for improvement, not to manufacture scores:

| Dimension | What to examine | Possible change in Ryker |
|---|---|---|
| Understanding | Did it preserve the request and followups, distinguish questions from actions, and honor constraints? | Context selection, routing, instruction wording |
| Evidence and tools | Did it retrieve available facts, use the right tools, verify claims and state uncertainty? | Tool discovery/integration, retrieval, evidence presentation |
| Follow-through | Did it finish authorized work, respect a real human block, and resume after the awaited event? | Host state handling, prompts, scheduling or delivery |
| Communication | Was the answer useful and concise? Did status and next steps reflect reality? | Response instructions, UI or status handling |
| Learning | Did it repeat a corrected mistake, miss relevant memory or use stale advice? | Recall, memory review, provenance or instructions |
| Efficiency | Did repeated calls, oversized context, retries or model choice add cost without improving the result? | Context budgets, tool design, model/settings changes |

Keep raw case notes private and temporary. Save pseudonymized findings and source identities
through the existing ledger. Do not write automated judgments as human feedback or ratings.
Missing frozen inputs or tool traces are unknowns; record a gap rather than attributing blame.

## Review learned memory

Page through Learned. On the first pass inventory existing topics. On later passes inspect
new, revised or recalled topics and revisit older ones implicated by a miss or correction.
Read the exact revision, its directly supporting messages and, when it was recalled, the
frozen briefing where it appeared.
Check later requests for missed recall, including requests where no topic appeared. Ask what
a future answer could do better with this knowledge. Shipped behavior, the reason for a
decision, a correction and a proven diagnostic procedure are good candidates. A deploy hash
or run ID on its own belongs in searchable history. Preserve a receipt that supplies evidence
for a useful conclusion. Check dates, scope, contradictions and duplicate topics.

Measure recall against real questions.

- **Exposure.** Report saved briefings containing a topic over saved briefings inspected.
  The Memory usage page covers the last 14 days. Label that window if it differs from the pass.
- **Relevant recall.** Among reviewed questions with a known relevant topic available at the
  time, count how many received it. Inspect irrelevant inclusions as well as misses. Give
  counts, denominators and sampling limits.
- **Usefulness.** Read the delivered answer and any correction. Give an example when there
  is evidence that memory helped or misled Ryker. If a useful topic was missing, explain
  what it could have supplied. For a retrieval change, compare answers with and without
  automatic topics using the [matched evaluation](../../../../docs/memory-evaluation.md#measure-recall-and-compare-the-answers).

Choose a concrete improvement when evidence warrants it. For a bad topic, identify the
revision and a supported correction such as relearning from direct evidence or keeping a
reviewed receipt in history. For recurring noise or misses, fix how Ryker learns, ranks or
selects topics and replay an affected question. In suggest mode record the proposal. In auto
mode carry out selected changes within authority, respecting human review requirements. Check
the resulting revision or retrieval on a fresh briefing and preserve the original briefing.
When the review finds no change worth making, give the evidence for keeping the memory.

## Trace every failure and recover pending work

Review every distinct retained failure in the period, including ones that recovered, plus
every failure still open when the pass starts. Link retries of the same failure to one case.
Several cases can share one engineering fix. Answer these questions for each affected case.

| Question | What the answer must contain |
|---|---|
| What stopped? | Failure identity, original task or episode, intended result and last confirmed step. Note when nobody is waiting. |
| Why did it stop? | The first failing decision, operation or unmet prerequisite, supported by the recorded input, result or receipt. Follow the chain past the final error label. Where evidence ends, name the missing fact and the next check that could settle it. |
| What would prevent it? | The smallest lasting change at the cause and how to verify it. Prefer an existing recovery path or configuration fix when sufficient. If a valid permission boundary stopped work, name the real prerequisite. Explain when existing behavior already handled the case and needs no change. |
| How does the original task proceed? | Check its current state and whether the earlier operation took effect. Give the exact supported action for this item, its owner and prerequisite, and the next observable sign of progress. For completed or superseded work, cite the outcome. |

For example, when delivery times out after a service accepts a message, look for the remote
receipt before retrying. If it exists, a lasting fix can reconcile that receipt after a lost
acknowledgement. The recovery for the pending task is to reconcile the existing delivery and
verify that the original request advanced with one message. If the effect is still unknown,
keep the task waiting and identify who can check it.

In suggest mode give the recovery instructions. If a safe recovery is available before
the lasting fix ships, include it so the task can proceed. In auto mode, after its prerequisites are
met and within the original task's authority, perform the supported recovery on that task.
Verify its next milestone or final delivery. A retry request, dismissed failure or shipped
fix alone does not establish that the user got their result. Record the state as recovered,
already resolved, still waiting (with owner and next check), or no pending task. Carry waiting
items into the next pass. For each proposed fix, put prevention and recovery in the existing
`change` field and the expected result in `verification`. Keep every case identifiable in
the report even when the original task has already finished.

## Trace the cause and choose a change

Separate three cases. A valid result mishandled by the host needs a deterministic code
regression. Poor decisions despite adequate instructions, context and tools need a prompt,
settings or model investigation and an appropriate eval. Missing evidence or capabilities
may need context selection, retrieval, an integration or a concrete operator prerequisite.
Do not add a new control loop merely because a prompt was weak; do not try to prompt around
a host bug. Follow `AGENTS.md` for the actual validation boundary.

Each proposal must connect its existing fields to the behavior:

- `example`: the observed behavior and consequence, with a real source identity.
- `baseline`: affected requests over reviewed eligible requests, or an explicit small-sample
  limitation; distinguish repeated log lines from distinct user outcomes.
- `change`: the specific Ryker code, prompt, tool, setting or workflow to change and why it
  could address the cause. Identify uncertainty as an investigation.
- `verification`: replay or eval the recorded case, then compare eligible subsequent traffic
  for the desired behavior and regressions. Include user effort, useful completion, latency
  or cost as appropriate; do not treat fewer visible errors as better work.

Preserve genuine approval boundaries. Fewer interruptions must not mean bypassing required
human decisions. Better completion must not mean forcing replies or retries while blocked.

Before selecting work, state which dimensions have actual trace evidence and which remain
unreviewed. Fix urgent Ryker outages when needed; record partial behavioral coverage if that
consumes the pass. Do not describe an operations-only pass as a completed behavioral review.

## Coverage after a rubric change

Older inventory receipts do not prove this trajectory review happened. When adopting this
rubric after an inventory-only pass, register a distinct staged source such as
`ryker-behavior-review-v1` at run start and backfill the retained interval. Stage only compact
case identities, versions, reviewed dimensions and evidence-availability facts through the
existing external-source protocol. Keep the original work/feedback evidence linked to each
finding. Explicitly mark sampling or missing trajectories as partial coverage; do not relabel
the old receipts or reset an active pass to evade its limits.

The closing report should explain what Ryker could do better, the proposed changes, and what
is proven versus still unmeasured. List Ryker reliability repairs separately. Recommendations
for systems Ryker monitors belong to the separately requested operational review.
